// SPDX-License-Identifier: GPL-2.0-or-later
#include "guest_sampler.hpp"

#include "cpu/arm64/aot/aot_runtime.hpp"

#include <dlfcn.h>
#include <mach/mach.h>
#include <mach/mach_vm.h>
#include <pthread.h>
#include <signal.h>

#include <algorithm>
#include <array>
#include <atomic>
#include <chrono>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <memory>
#include <mutex>
#include <string>
#include <thread>
#include <unordered_map>
#include <utility>
#include <vector>

/* Zero-size labels around each section the gadget bank (engine.S) emits
 * code into: the bank itself, the sections its gadgets push forwarding
 * variants, cold paths and FEAT_AFP twins into, the SME part, the AArch32
 * part's bank and cold paths, and the run heads. */
extern "C" const char uml_arm64_gadget_bank_begin[];
extern "C" const char uml_arm64_gadget_bank_end[];
extern "C" const char uml_arm64_gadget_forward_section_begin[];
extern "C" const char uml_arm64_gadget_forward_section_end[];
extern "C" const char uml_arm64_gadget_vector_forward_section_begin[];
extern "C" const char uml_arm64_gadget_vector_forward_section_end[];
extern "C" const char uml_arm64_gadget_cold_section_begin[];
extern "C" const char uml_arm64_gadget_cold_section_end[];
extern "C" const char uml_arm64_gadget_afp_section_begin[];
extern "C" const char uml_arm64_gadget_afp_section_end[];
extern "C" const char uml_arm64_gadget_sme_section_begin[];
extern "C" const char uml_arm64_gadget_sme_section_end[];
extern "C" const char uml_arm64_gadget_a32_bank_section_begin[];
extern "C" const char uml_arm64_gadget_a32_bank_section_end[];
extern "C" const char uml_arm64_gadget_a32_cold_section_begin[];
extern "C" const char uml_arm64_gadget_a32_cold_section_end[];
extern "C" const char uml_arm64_gadget_runs_section_begin[];
extern "C" const char uml_arm64_gadget_runs_section_end[];

namespace uml::cpu::arm64::gadgets::diagnostics {

struct GuestSamplingSlot final {
	const SampledExecutor *executor{};
	/* A send right held for as long as the slot names the thread, so the
	 * port name cannot be reused by another thread meanwhile. Written by the
	 * executing thread under the sampler mutex; read by the sampler under it
	 * and by the executing thread itself. */
	thread_act_t thread{MACH_PORT_NULL};
	/* Set while the executor runs guest code on that thread. Only then may a
	 * PC in the bank be resolved through this executor's cache. */
	std::atomic_bool active{};
	/* The guest thread pointer (TPIDR_EL0) of the CPU state the executor
	 * runs, published once per execution and cleared on leaving it. A
	 * carrier suspended while active is inside that execution, so the
	 * state it points at is live while the sampler reads it. */
	std::atomic<const std::uint64_t *> guest_thread{};
	/* The MMU generation of the address space the execution runs in. */
	std::atomic<unsigned long> space{};
};

namespace {

[[nodiscard]] bool in_gadget_code(std::uintptr_t pc) noexcept
{
	static constexpr std::pair<const char *, const char *> sections[] = {
		{uml_arm64_gadget_bank_begin, uml_arm64_gadget_bank_end},
		{uml_arm64_gadget_forward_section_begin,
			uml_arm64_gadget_forward_section_end},
		{uml_arm64_gadget_vector_forward_section_begin,
			uml_arm64_gadget_vector_forward_section_end},
		{uml_arm64_gadget_cold_section_begin,
			uml_arm64_gadget_cold_section_end},
		{uml_arm64_gadget_afp_section_begin,
			uml_arm64_gadget_afp_section_end},
		{uml_arm64_gadget_sme_section_begin,
			uml_arm64_gadget_sme_section_end},
		{uml_arm64_gadget_a32_bank_section_begin,
			uml_arm64_gadget_a32_bank_section_end},
		{uml_arm64_gadget_a32_cold_section_begin,
			uml_arm64_gadget_a32_cold_section_end},
		{uml_arm64_gadget_runs_section_begin,
			uml_arm64_gadget_runs_section_end},
	};
	return std::ranges::any_of(sections, [pc](const auto &section) {
		return pc >= reinterpret_cast<std::uintptr_t>(section.first) &&
			pc < reinterpret_cast<std::uintptr_t>(section.second);
	});
}

/* The interval every sample is counted in. */
constexpr std::chrono::milliseconds bucket_width{100};

/* Whom a sample worked for and when it was taken: samples are kept apart
 * per guest thread, address space and interval, so a profile of a phase can
 * be narrowed to the thread and process doing it. Thread and space are 0 for
 * a carrier outside guest code. */
struct Origin final {
	std::uint64_t thread{};
	unsigned long space{};
	std::uint32_t bucket{};

	bool operator==(const Origin &) const noexcept = default;
};

[[nodiscard]] std::uint64_t origin_hash(const Origin &origin) noexcept
{
	return origin.thread * 0xc2b2'ae3d'27d4'eb4fULL ^
		origin.space * 0x1656'67b1'9e37'79f9ULL ^
		std::uint64_t{origin.bucket} * 0x27d4'eb2f'1656'67c5ULL;
}

struct BlockKey final {
	std::uint64_t address{};
	std::uint64_t words{};
	Origin origin;

	bool operator==(const BlockKey &) const noexcept = default;
};

struct BlockKeyHash final {
	[[nodiscard]] std::size_t operator()(const BlockKey &key) const noexcept
	{
		return static_cast<std::size_t>(
			key.address * 0x9e37'79b9'7f4a'7c15ULL ^ key.words ^
			origin_hash(key.origin));
	}
};

struct BlockEntry final {
	SampledBlock block;
	Origin origin;
	std::uint64_t count{};
};

/* A host PC (an offset in the AOT blob, or a host address) for an origin. */
struct PlaceKey final {
	std::uintptr_t place{};
	Origin origin;

	bool operator==(const PlaceKey &) const noexcept = default;
};

struct PlaceKeyHash final {
	[[nodiscard]] std::size_t operator()(const PlaceKey &key) const noexcept
	{
		return static_cast<std::size_t>(
			key.place * 0x9e37'79b9'7f4a'7c15ULL ^ origin_hash(key.origin));
	}
};

[[nodiscard]] std::uint64_t hash_words(const SampledBlock &block) noexcept
{
	std::uint64_t value = 0xcbf2'9ce4'8422'2325ULL;
	for (std::uint32_t i = 0; i < block.word_count; ++i) {
		value ^= block.words[i];
		value *= 0x100'0000'01b3ULL;
	}
	return value;
}

[[nodiscard]] std::string host_symbol(std::uintptr_t pc)
{
	Dl_info info{};
	/* Code no image holds (the guest kernel runs from an alias of its ELF)
	 * keeps its address and the instruction words there, which place it in
	 * the ELF without knowing the alias. */
	if (dladdr(reinterpret_cast<const void *>(pc), &info) == 0) {
		std::uint32_t words[8]{};
		mach_vm_size_t read = 0;
		const auto start = pc & ~std::uintptr_t{3};
		if (mach_vm_read_overwrite(mach_task_self(), start, sizeof(words),
			    reinterpret_cast<mach_vm_address_t>(words), &read) !=
		    KERN_SUCCESS)
			read = 0;
		char text[24 + 9 * 8];
		auto used = std::snprintf(text, sizeof(text), "%#llx",
			static_cast<unsigned long long>(pc));
		for (std::size_t i = 0; i < read / sizeof(words[0]); ++i)
			used += std::snprintf(text + used, sizeof(text) - used,
				"%c%08x", i == 0 ? '/' : ',', words[i]);
		return text;
	}
	if (info.dli_sname != nullptr) {
		std::string name = info.dli_sname;
		if (!name.empty() && name.front() == '_')
			name.erase(name.begin());
		return name;
	}
	std::string image = info.dli_fname != nullptr ? info.dli_fname : "??";
	if (const auto slash = image.rfind('/'); slash != std::string::npos)
		image.erase(0, slash + 1);
	return image + " (no symbol)";
}

class Sampler final {
public:
	Sampler(std::string path, unsigned hz) : path_{std::move(path)},
		period_{std::chrono::nanoseconds{1'000'000'000 / std::max(hz, 1U)}},
		start_{std::chrono::steady_clock::now()},
		start_unix_{std::chrono::duration_cast<std::chrono::nanoseconds>(
			std::chrono::system_clock::now().time_since_epoch())}
	{
		const auto blob = aot::blob_range();
		blob_begin_ = reinterpret_cast<std::uintptr_t>(blob.begin);
		blob_end_ = reinterpret_cast<std::uintptr_t>(blob.end);
		targets_.reserve(256);
		/* Host signals are the guest's interrupts and must never be
		 * delivered to this thread; it inherits the blocked mask. */
		sigset_t all;
		sigset_t previous;
		sigfillset(&all);
		pthread_sigmask(SIG_BLOCK, &all, &previous);
		worker_ = std::thread{[this] { run(); }};
		pthread_sigmask(SIG_SETMASK, &previous, nullptr);
	}

	GuestSamplingSlot *add(const SampledExecutor &executor)
	{
		auto slot = std::make_unique<GuestSamplingSlot>();
		slot->executor = &executor;
		const std::scoped_lock lock{mutex_};
		slots_.push_back(std::move(slot));
		return slots_.back().get();
	}

	void bind(GuestSamplingSlot &slot, unsigned long space) noexcept
	{
		slot.space.store(space, std::memory_order_relaxed);
		const auto self = pthread_mach_thread_np(pthread_self());
		if (slot.thread != self) {
			const std::scoped_lock lock{mutex_};
			if (slot.thread != MACH_PORT_NULL)
				mach_port_deallocate(mach_task_self(), slot.thread);
			slot.thread = mach_thread_self();
		}
		slot.active.store(true, std::memory_order_release);
	}

	void remove(GuestSamplingSlot &slot) noexcept
	{
		bool last = false;
		{
			const std::scoped_lock lock{mutex_};
			if (slot.thread != MACH_PORT_NULL)
				mach_port_deallocate(mach_task_self(), slot.thread);
			std::erase_if(slots_, [&](const auto &held) {
				return held.get() == &slot;
			});
			last = slots_.empty();
		}
		/* The emulator leaves through _Exit(), which skips atexit(), but
		 * the end of a run retires every executor first. Writing the
		 * profile when the last one goes keeps the samples taken since
		 * the previous periodic dump, all of a run shorter than one. */
		if (last)
			dump();
	}

	void finish() noexcept
	{
		stop_.store(true, std::memory_order_relaxed);
		if (worker_.joinable())
			worker_.join();
		dump();
	}

private:
	/* A carrier and the slots of the executors it runs. Which of them
	 * runs guest code is read once the carrier is suspended: read before,
	 * it can change while the pass samples the carriers ahead of it. */
	struct Target final {
		thread_act_t thread{MACH_PORT_NULL};
		std::array<const GuestSamplingSlot *, 4> slots{};
		std::size_t slot_count{};
	};

	void run()
	{
		auto next = std::chrono::steady_clock::now();
		auto next_dump = next + std::chrono::seconds{2};
		while (!stop_.load(std::memory_order_relaxed)) {
			pass();
			next += period_;
			const auto now = std::chrono::steady_clock::now();
			if (now >= next_dump) {
				dump();
				next_dump = now + std::chrono::seconds{2};
			}
			if (next < now)
				next = now;
			std::this_thread::sleep_until(next);
		}
	}

	void pass()
	{
		const std::scoped_lock lock{mutex_};
		++passes_;
		/* One sample per carrier thread, attributed to the executor running
		 * guest code on it if there is one. */
		targets_.clear();
		for (const auto &slot : slots_) {
			if (slot->thread == MACH_PORT_NULL)
				continue;
			auto target = std::find_if(targets_.begin(), targets_.end(),
				[&](const Target &held) {
					return held.thread == slot->thread;
				});
			if (target == targets_.end()) {
				if (targets_.size() == targets_.capacity())
					continue;
				targets_.push_back({slot->thread, {}, 0});
				target = targets_.end() - 1;
			}
			if (target->slot_count < target->slots.size())
				target->slots[target->slot_count++] = slot.get();
		}
		const auto bucket = static_cast<std::uint32_t>(
			(std::chrono::steady_clock::now() - start_) / bucket_width);
		for (const auto &target : targets_)
			sample(target, bucket);
	}

	void sample(const Target &target, std::uint32_t bucket)
	{
		/* Between suspend and resume nothing may lock or allocate: the
		 * suspended thread can hold any lock, the allocator's included. */
		if (thread_suspend(target.thread) != KERN_SUCCESS)
			return;
		arm_thread_state64_t state{};
		mach_msg_type_number_t count = ARM_THREAD_STATE64_COUNT;
		const bool read = thread_get_state(target.thread,
			ARM_THREAD_STATE64, reinterpret_cast<thread_state_t>(&state),
			&count) == KERN_SUCCESS;
		const auto pc = read ?
			static_cast<std::uintptr_t>(arm_thread_state64_get_pc(state)) : 0;
		const GuestSamplingSlot *active = nullptr;
		for (std::size_t i = 0; i < target.slot_count; ++i)
			if (target.slots[i]->active.load(std::memory_order_acquire)) {
				active = target.slots[i];
				break;
			}
		const bool in_bank = in_gadget_code(pc);
		SampledBlock block;
		/* x28 has already advanced past the dispatched gadget's word. */
		const bool resolved = in_bank && active != nullptr &&
			active->executor->sample_block(
				reinterpret_cast<const void *>(state.__x[28] - 8), block);
		Origin origin{0, 0, bucket};
		if (active != nullptr) {
			const auto *thread_pointer = active->guest_thread.load(
				std::memory_order_relaxed);
			if (thread_pointer != nullptr)
				origin.thread = *thread_pointer;
			origin.space = active->space.load(std::memory_order_relaxed);
		}
		thread_resume(target.thread);

		if (!read)
			return;
		++samples_;
		try {
			if (resolved) {
				auto &entry = blocks_[{block.guest_address,
					hash_words(block), origin}];
				if (entry.count++ == 0) {
					entry.block = block;
					entry.origin = origin;
				}
				++gadgets_[pc];
			} else if (in_bank) {
				++unresolved_;
			} else if (active != nullptr && pc >= blob_begin_ &&
				   pc < blob_end_) {
				++aot_[{pc - blob_begin_, origin}];
			} else {
				/* Host code serving guest code, with its origin, or
				 * (outside guest code) the guest kernel or an idle
				 * wait, by interval alone. */
				++host_[pc];
				++origins_[{pc, origin}];
			}
		} catch (...) {
			++dropped_;
		}
	}

	/* A host PC's symbol never changes, and dladdr walks the image's symbol
	 * table on every call: resolving each PC once keeps a periodic dump from
	 * costing the host a core. Only dump() uses it, under dump_mutex_. */
	const std::string &cached_host_symbol(std::uintptr_t pc)
	{
		auto [entry, inserted] = host_symbols_.try_emplace(pc);
		if (inserted)
			entry->second = host_symbol(pc);
		return entry->second;
	}

	void dump() noexcept
	{
		try {
			const std::scoped_lock dump_lock{dump_mutex_};
			std::vector<BlockEntry> blocks;
			std::vector<std::pair<std::uintptr_t, std::uint64_t>> host;
			std::vector<std::pair<std::uintptr_t, std::uint64_t>> gadgets;
			std::vector<std::pair<PlaceKey, std::uint64_t>> aot;
			std::vector<std::pair<PlaceKey, std::uint64_t>> origins;
			std::uint64_t passes = 0;
			std::uint64_t samples = 0;
			std::uint64_t unresolved = 0;
			std::uint64_t dropped = 0;
			{
				const std::scoped_lock lock{mutex_};
				blocks.reserve(blocks_.size());
				for (const auto &[key, entry] : blocks_)
					blocks.push_back(entry);
				host.assign(host_.begin(), host_.end());
				gadgets.assign(gadgets_.begin(), gadgets_.end());
				aot.assign(aot_.begin(), aot_.end());
				origins.assign(origins_.begin(), origins_.end());
				passes = passes_;
				samples = samples_;
				unresolved = unresolved_;
				dropped = dropped_;
			}
			std::unordered_map<std::string, std::uint64_t> symbols;
			std::uint64_t host_total = 0;
			for (const auto &[pc, count] : host) {
				symbols[cached_host_symbol(pc)] += count;
				host_total += count;
			}
			std::vector<std::pair<std::uint64_t, std::string>> ranked;
			for (auto &[name, count] : symbols)
				ranked.emplace_back(count, name);
			std::ranges::sort(ranked, std::greater{});
			/* The same samples by the gadget they stopped in, which says
			 * what the translated code spent its time on where the block
			 * lines say which guest code it was. */
			std::unordered_map<std::string, std::uint64_t> gadget_symbols;
			for (const auto &[pc, count] : gadgets)
				gadget_symbols[cached_host_symbol(pc)] += count;
			std::vector<std::pair<std::uint64_t, std::string>> gadget_ranked;
			for (auto &[name, count] : gadget_symbols)
				gadget_ranked.emplace_back(count, name);
			std::ranges::sort(gadget_ranked, std::greater{});
			std::ranges::sort(blocks, [](const auto &a, const auto &b) {
				return a.count > b.count;
			});
			std::uint64_t guest_total = 0;
			for (const auto &entry : blocks)
				guest_total += entry.count;
			std::uint64_t aot_total = 0;
			for (const auto &[key, count] : aot)
				aot_total += count;
			std::ranges::sort(aot, [](const auto &a, const auto &b) {
				return a.second > b.second;
			});
			/* Host work, by symbol and origin: for a guest thread, or
			 * (thread and space 0) the guest kernel and idle carriers. */
			struct OriginKey final {
				const std::string *symbol;
				Origin origin;

				bool operator==(const OriginKey &) const noexcept = default;
			};
			struct OriginKeyHash final {
				[[nodiscard]] std::size_t operator()(
					const OriginKey &key) const noexcept
				{
					return std::hash<const std::string *>{}(key.symbol) ^
						static_cast<std::size_t>(origin_hash(key.origin));
				}
			};
			std::unordered_map<OriginKey, std::uint64_t, OriginKeyHash>
				origin_symbols;
			for (const auto &[key, count] : origins)
				origin_symbols[{&cached_host_symbol(key.place),
					key.origin}] += count;
			std::vector<std::pair<OriginKey, std::uint64_t>> origin_ranked(
				origin_symbols.begin(), origin_symbols.end());
			std::ranges::sort(origin_ranked, [](const auto &a, const auto &b) {
				return a.second > b.second;
			});

			const auto temporary = path_ + ".tmp";
			std::FILE *out = std::fopen(temporary.c_str(), "we");
			if (out == nullptr)
				return;
			std::fprintf(out,
				"# guest code samples\tpasses %llu\tsamples %llu\t"
				"guest %llu\tunresolved %llu\thost %llu\tdropped %llu\t"
				"aot %llu\tbucket_ms %lld\tstart_unix_ns %lld\n",
				static_cast<unsigned long long>(passes),
				static_cast<unsigned long long>(samples),
				static_cast<unsigned long long>(guest_total),
				static_cast<unsigned long long>(unresolved),
				static_cast<unsigned long long>(host_total),
				static_cast<unsigned long long>(dropped),
				static_cast<unsigned long long>(aot_total),
				static_cast<long long>(bucket_width.count()),
				static_cast<long long>(start_unix_.count()));
			std::fprintf(out, "# guest\tcount\taddress\tinstructions\twords\t"
				"thread\tspace\tbucket\n");
			for (const auto &entry : blocks) {
				const auto &block = entry.block;
				std::fprintf(out, "guest\t%llu\t%#llx\t%u\t",
					static_cast<unsigned long long>(entry.count),
					static_cast<unsigned long long>(block.guest_address),
					block.instruction_count);
				for (std::uint32_t i = 0; i < block.word_count; ++i)
					std::fprintf(out, "%s%08x", i == 0 ? "" : ",",
						block.words[i]);
				std::fprintf(out, "\t%#llx\t%lu\t%u\n",
					static_cast<unsigned long long>(entry.origin.thread),
					entry.origin.space, entry.origin.bucket);
			}
			std::fprintf(out, "# aot\tcount\toffset\tthread\tspace\tbucket\n");
			for (const auto &[key, count] : aot)
				std::fprintf(out, "aot\t%llu\t%#llx\t%#llx\t%lu\t%u\n",
					static_cast<unsigned long long>(count),
					static_cast<unsigned long long>(key.place),
					static_cast<unsigned long long>(key.origin.thread),
					key.origin.space, key.origin.bucket);
			std::fprintf(out, "# host\tcount\tsymbol\n");
			for (const auto &[count, name] : ranked)
				std::fprintf(out, "host\t%llu\t%s\n",
					static_cast<unsigned long long>(count),
					name.c_str());
			std::fprintf(out, "# origin\tcount\tsymbol\tthread\tspace\tbucket\n");
			for (const auto &[key, count] : origin_ranked)
				std::fprintf(out, "origin\t%llu\t%s\t%#llx\t%lu\t%u\n",
					static_cast<unsigned long long>(count),
					key.symbol->c_str(),
					static_cast<unsigned long long>(key.origin.thread),
					key.origin.space, key.origin.bucket);
			std::fprintf(out, "# gadget\tcount\tsymbol\n");
			for (const auto &[count, name] : gadget_ranked)
				std::fprintf(out, "gadget\t%llu\t%s\n",
					static_cast<unsigned long long>(count),
					name.c_str());
			std::fclose(out);
			std::rename(temporary.c_str(), path_.c_str());
		} catch (...) {
		}
	}

	std::string path_;
	std::chrono::nanoseconds period_;
	std::chrono::steady_clock::time_point start_;
	std::chrono::nanoseconds start_unix_;
	std::uintptr_t blob_begin_{};
	std::uintptr_t blob_end_{};
	std::mutex dump_mutex_;
	std::unordered_map<std::uintptr_t, std::string> host_symbols_;
	std::mutex mutex_;
	std::vector<std::unique_ptr<GuestSamplingSlot>> slots_;
	std::vector<Target> targets_;
	std::unordered_map<BlockKey, BlockEntry, BlockKeyHash> blocks_;
	std::unordered_map<std::uintptr_t, std::uint64_t> host_;
	std::unordered_map<std::uintptr_t, std::uint64_t> gadgets_;
	std::unordered_map<PlaceKey, std::uint64_t, PlaceKeyHash> aot_;
	std::unordered_map<PlaceKey, std::uint64_t, PlaceKeyHash> origins_;
	std::uint64_t passes_{};
	std::uint64_t samples_{};
	std::uint64_t unresolved_{};
	std::uint64_t dropped_{};
	std::atomic_bool stop_{};
	std::thread worker_;
};

/* Never destroyed: carriers may still enter and leave while the process
 * exits, and their slots live in the sampler. */
Sampler *sampler() noexcept
{
	static Sampler *const instance = []() -> Sampler * {
		const char *setting = std::getenv("DARWIN_UML_GUEST_SAMPLES");
		if (setting == nullptr || *setting == '\0')
			return nullptr;
		std::string path = setting;
		unsigned hz = 1000;
		if (const auto colon = path.rfind(':'); colon != std::string::npos) {
			hz = static_cast<unsigned>(
				std::strtoul(path.c_str() + colon + 1, nullptr, 10));
			path.erase(colon);
		}
		try {
			auto *created = new Sampler{std::move(path), hz};
			std::atexit([] { sampler()->finish(); });
			return created;
		} catch (...) {
			return nullptr;
		}
	}();
	return instance;
}

} // namespace

GuestSamplingSlot *guest_sampling_register(
	const SampledExecutor &executor) noexcept
{
	auto *instance = sampler();
	if (instance == nullptr)
		return nullptr;
	try {
		return instance->add(executor);
	} catch (...) {
		return nullptr;
	}
}

void guest_sampling_enter(GuestSamplingSlot &slot, unsigned long space) noexcept
{
	sampler()->bind(slot, space);
}

void guest_sampling_leave(GuestSamplingSlot &slot) noexcept
{
	slot.guest_thread.store(nullptr, std::memory_order_relaxed);
	slot.active.store(false, std::memory_order_release);
}

void guest_sampling_thread(
	GuestSamplingSlot &slot, const std::uint64_t *thread) noexcept
{
	slot.guest_thread.store(thread, std::memory_order_relaxed);
}

void guest_sampling_unregister(GuestSamplingSlot &slot) noexcept
{
	sampler()->remove(slot);
}

} // namespace uml::cpu::arm64::gadgets::diagnostics
