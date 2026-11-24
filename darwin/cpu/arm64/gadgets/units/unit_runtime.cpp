// SPDX-License-Identifier: GPL-2.0-or-later
#include "unit_runtime.hpp"

#include "unit_check.hpp"

#include "cpu/arm64/cpu_state.hpp"
#include "cpu/arm64/detail/floating_exception.hpp"
#include "cpu/arm64/detail/memory_copy_set.hpp"
#include "memory/guest_address_space.hpp"
#include "memory/static_guest_memory.hpp"
#include "memory/tlb.hpp"

#include <CommonCrypto/CommonDigest.h>

#include <algorithm>
#include <atomic>
#include <cstddef>
#include <cstdlib>
#include <cstring>
#include <memory>
#include <mutex>
#include <unordered_map>
#include <utility>

namespace {

using ::uml::cpu::arm64::CpuState;

static_assert(offsetof(CpuState, registers) == offsetof(uml_unit_cpu, x));
static_assert(offsetof(CpuState, sp) == offsetof(uml_unit_cpu, sp));
static_assert(offsetof(CpuState, pc) == offsetof(uml_unit_cpu, pc));
static_assert(offsetof(CpuState, nzcv) == offsetof(uml_unit_cpu, nzcv));
static_assert(offsetof(CpuState, vectors) == offsetof(uml_unit_cpu, v));
static_assert(offsetof(CpuState, fpcr) == offsetof(uml_unit_cpu, fpcr));
static_assert(offsetof(CpuState, fpsr) == offsetof(uml_unit_cpu, fpsr));
static_assert(offsetof(CpuState, tls) == offsetof(uml_unit_cpu, tls));
static_assert(offsetof(CpuState, tbi_enabled) == offsetof(uml_unit_cpu, tbi));
static_assert(offsetof(CpuState, exclusive_address) == offsetof(uml_unit_cpu, exclusive_address));
static_assert(offsetof(CpuState, exclusive_key) == offsetof(uml_unit_cpu, exclusive_key));
static_assert(offsetof(CpuState, exclusive_value) == offsetof(uml_unit_cpu, exclusive_value));
static_assert(offsetof(CpuState, fp_loaded) == offsetof(uml_unit_cpu, fp_loaded));
static_assert(offsetof(CpuState, fp_dirty) == offsetof(uml_unit_cpu, fp_dirty));
static_assert(offsetof(CpuState, gadget_host_fpcr) == offsetof(uml_unit_cpu, host_fpcr));
static_assert(offsetof(CpuState, gadget_host_fpsr) == offsetof(uml_unit_cpu, host_fpsr));
static_assert(offsetof(CpuState, gadget_fp_active) == offsetof(uml_unit_cpu, fp_active));
static_assert(sizeof(::uml::memory::TlbEntry) == sizeof(uml_unit_tlb_entry));
static_assert(offsetof(::uml::memory::TlbEntry, read_page) ==
	offsetof(uml_unit_tlb_entry, read_page));
static_assert(offsetof(::uml::memory::TlbEntry, read_data_minus_address) ==
	offsetof(uml_unit_tlb_entry, read_delta));
static_assert(offsetof(::uml::memory::TlbEntry, write_page) ==
	offsetof(uml_unit_tlb_entry, write_page));
static_assert(offsetof(::uml::memory::TlbEntry, write_data_minus_address) ==
	offsetof(uml_unit_tlb_entry, write_delta));
static_assert(::uml::memory::tlb_entry_count - 1U == UML_UNIT_TLB_MASK);
static_assert(DARWIN_UML_GUEST_PAGE_SIZE == UML_UNIT_PAGE_SIZE);

std::atomic<const uml_unit_pack *> registered_pack{nullptr};

using ::uml::cpu::arm64::gadgets::units::IndexedPage;

/* What a physical code page, at a code-page version, matched. */
struct Identified final {
	std::uint64_t version;
	const IndexedPage *index;
};

std::mutex identities_mutex;
std::unordered_map<std::uint64_t, Identified> identities;
/* Each pack page's index, made when a guest page first matches it. */
std::unordered_map<const uml_unit_page *, std::unique_ptr<IndexedPage>> indexed_pages;

/* Under identities_mutex. */
[[nodiscard]] const IndexedPage *indexed(const uml_unit_page *unit)
{
	auto &slot = indexed_pages[unit];
	if (!slot) {
		slot = std::make_unique<IndexedPage>();
		slot->unit = unit;
		slot->starts = {};
		for (std::uint32_t i = 0; i < unit->entry_count; ++i) {
			const auto bit = unit->entries[i].offset / 4U;
			slot->starts[bit / 64U] |= std::uint64_t{1} << (bit % 64U);
		}
	}
	return slot.get();
}

[[nodiscard]] bool units_disabled()
{
	const char *setting = std::getenv("DARWIN_UML_UNITS");
	return setting != nullptr && std::strcmp(setting, "0") == 0;
}

/* DARWIN_UML_UNITS_RANGE=FIRST-END (hexadecimal module offsets) runs only the
 * pages in that range, to bisect a pack. */
struct PageRange final {
	std::uint64_t first{0};
	std::uint64_t end{~std::uint64_t{0}};
};

[[nodiscard]] PageRange page_range()
{
	PageRange range;
	if (const char *setting = std::getenv("DARWIN_UML_UNITS_RANGE")) {
		char *rest = nullptr;
		range.first = std::strtoull(setting, &rest, 16);
		if (rest != nullptr && *rest == '-')
			range.end = std::strtoull(rest + 1, nullptr, 16);
	}
	return range;
}

const PageRange enabled_range = page_range();

/* Every page a transfer touches is translated before any byte moves, so a
 * fault leaves memory as it was. */
template<typename Copy>
[[nodiscard]] int transfer(uml_unit_context *c, std::uint64_t address,
	unsigned size, ::uml::memory::Access access, Copy copy)
{
	auto &tlb = *static_cast<::uml::memory::Tlb *>(c->tlb_object);
	std::array<std::byte *, 2> hosts{};
	std::array<unsigned, 2> lengths{};
	unsigned done = 0;
	std::size_t parts = 0;
	while (done < size) {
		const auto current = address + done;
		const auto length = std::min<unsigned>(size - done,
			UML_UNIT_PAGE_SIZE - static_cast<unsigned>(
				current & (UML_UNIT_PAGE_SIZE - 1U)));
		/* A block probes with the tag the guest's address carries, as the
		 * gadgets do, so a miss keys the entry the same way. */
		constexpr std::uint64_t untagged = 0x00ff'ffff'ffff'ffffULL;
		auto *host = c->shadow != nullptr ?
			::uml::cpu::arm64::gadgets::units::shadow_translate(
				c->shadow, tlb, current & untagged, access) :
			tlb.translate_tagged(current, access);
		if (host == nullptr || parts == hosts.size())
			return 0;
		hosts[parts] = host;
		lengths[parts] = length;
		++parts;
		done += length;
	}
	unsigned offset = 0;
	for (std::size_t part = 0; part < parts; ++part) {
		copy(hosts[part], offset, lengths[part]);
		offset += lengths[part];
	}
	return 1;
}

} // namespace

extern "C" void uml_unit_page_digest(const void *page, std::uint8_t digest[UML_UNIT_DIGEST_SIZE])
{
	static_assert(CC_SHA256_DIGEST_LENGTH == UML_UNIT_DIGEST_SIZE);
	CC_SHA256(page, UML_UNIT_PAGE_SIZE, digest);
}

extern "C" void uml_unit_register_pack(const uml_unit_pack *pack)
{
	registered_pack.store(pack, std::memory_order_release);
}

extern "C" UML_UNIT_SLOW void uml_unit_access_fp(uml_unit_context *c)
{
	reinterpret_cast<CpuState *>(c->cpu)->access_fp_state();
}

extern "C" UML_UNIT_SLOW std::uint64_t uml_unit_exclusive_load_address(uml_unit_context *c,
	std::uint64_t address)
{
	auto &tlb = *static_cast<::uml::memory::Tlb *>(c->tlb_object);
	if (c->shadow != nullptr)
		return reinterpret_cast<std::uint64_t>(
			::uml::cpu::arm64::gadgets::units::shadow_translate_exclusive_load(
				c->shadow, tlb, address));
	return reinterpret_cast<std::uint64_t>(tlb.translate_exclusive_load(address));
}

extern "C" UML_UNIT_SLOW std::uint64_t uml_unit_store_address(uml_unit_context *c,
	std::uint64_t address)
{
	auto &tlb = *static_cast<::uml::memory::Tlb *>(c->tlb_object);
	if (c->shadow != nullptr)
		return reinterpret_cast<std::uint64_t>(
			::uml::cpu::arm64::gadgets::units::shadow_translate(
				c->shadow, tlb, address, ::uml::memory::Access::write));
	return reinterpret_cast<std::uint64_t>(
		tlb.translate(address, ::uml::memory::Access::write));
}

/* As exclusive_store_complete: one host CAS of the recorded value, when the
 * record is the store's address. */
extern "C" UML_UNIT_SLOW std::uint32_t uml_unit_exclusive_complete(uml_unit_context *c,
	std::uint64_t host, std::uint64_t value, unsigned size, int release)
{
	constexpr std::uint64_t reentered = std::uint64_t{1} << 63;
	auto &cpu = *c->cpu;
	if ((cpu.exclusive_key & ~reentered) != host)
		return 1;
	const auto order = release ? __ATOMIC_RELEASE : __ATOMIC_RELAXED;
	const auto expected = cpu.exclusive_value;
	const auto cas = [&](auto *pointer, auto recorded, auto replacement) {
		auto observed = recorded;
		return __atomic_compare_exchange_n(pointer, &observed, replacement,
			false, order, __ATOMIC_RELAXED) ? 0U : 1U;
	};
	switch (size) {
	case 1:
		return cas(reinterpret_cast<std::uint8_t *>(host),
			static_cast<std::uint8_t>(expected), static_cast<std::uint8_t>(value));
	case 2:
		return cas(reinterpret_cast<std::uint16_t *>(host),
			static_cast<std::uint16_t>(expected), static_cast<std::uint16_t>(value));
	case 4:
		return cas(reinterpret_cast<std::uint32_t *>(host),
			static_cast<std::uint32_t>(expected), static_cast<std::uint32_t>(value));
	default:
		return cas(reinterpret_cast<std::uint64_t *>(host), expected, value);
	}
}

extern "C" UML_UNIT_SLOW void uml_unit_activate_fp(uml_unit_context *c)
{
	auto &cpu = *reinterpret_cast<CpuState *>(c->cpu);
	cpu.access_fp_state();
	std::uint64_t host_fpcr = 0;
	std::uint64_t host_fpsr = 0;
	asm volatile("mrs %0, fpcr" : "=r"(host_fpcr));
	asm volatile("mrs %0, fpsr" : "=r"(host_fpsr));
	cpu.gadget_host_fpcr = host_fpcr;
	cpu.gadget_host_fpsr = host_fpsr;
	cpu.gadget_fp_active = true;
	const std::uint64_t guest_fpcr =
		cpu.fpcr & ~::uml::cpu::arm64::detail::fpcr_exception_enable_mask;
	const std::uint64_t guest_fpsr = cpu.fpsr;
	asm volatile("msr fpcr, %0" : : "r"(guest_fpcr));
	asm volatile("msr fpsr, %0" : : "r"(guest_fpsr));
}

extern "C" UML_UNIT_SLOW int uml_unit_load(uml_unit_context *c, std::uint64_t address,
	unsigned size, void *out)
{
	return transfer(c, address, size, ::uml::memory::Access::read,
		[out](std::byte *host, unsigned offset, unsigned length) {
			std::memcpy(static_cast<std::byte *>(out) + offset, host, length);
		});
}

extern "C" UML_UNIT_SLOW int uml_unit_mops(uml_unit_context *c, std::uint32_t word)
{
	using ::uml::cpu::arm64::detail::MopsFamily;
	using ::uml::cpu::arm64::detail::MopsOutcome;
	const auto decoded = ::uml::cpu::arm64::detail::decode_mops(word);
	if (!decoded.recognized || !decoded.valid)
		return 2;
	auto &cpu = *reinterpret_cast<::uml::cpu::arm64::CpuState *>(c->cpu);
	auto &destination = cpu.registers[decoded.destination];
	auto &count = cpu.registers[decoded.count];
	std::uint64_t zero{};
	auto &source = decoded.source == 31U ? zero : cpu.registers[decoded.source];
	if (decoded.stage == 0U) {
		switch (decoded.family) {
		case MopsFamily::copy_forward:
			::uml::cpu::arm64::detail::mops_prologue<MopsFamily::copy_forward>(
				cpu, destination, count, source);
			break;
		case MopsFamily::copy_general:
			::uml::cpu::arm64::detail::mops_prologue<MopsFamily::copy_general>(
				cpu, destination, count, source);
			break;
		case MopsFamily::set:
			::uml::cpu::arm64::detail::mops_prologue<MopsFamily::set>(
				cpu, destination, count, source);
			break;
		}
		return 1;
	}
	/* The main stage transfers nothing; the epilogue transfers it all. Under
	 * the checker, whose copies the epilogue cannot reach, the streams run
	 * it after the check. */
	if (decoded.stage == 1U)
		return 1;
	if (c->shadow != nullptr)
		return 2;
	auto &tlb = *static_cast<::uml::memory::Tlb *>(c->tlb_object);
	MopsOutcome outcome{};
	switch (decoded.family) {
	case MopsFamily::copy_forward:
		outcome = ::uml::cpu::arm64::detail::mops_epilogue<MopsFamily::copy_forward>(
			cpu, tlb, destination, count, source);
		break;
	case MopsFamily::copy_general:
		outcome = ::uml::cpu::arm64::detail::mops_epilogue<MopsFamily::copy_general>(
			cpu, tlb, destination, count, source);
		break;
	case MopsFamily::set:
		outcome = ::uml::cpu::arm64::detail::mops_epilogue<MopsFamily::set>(
			cpu, tlb, destination, count, source);
		break;
	}
	switch (outcome) {
	case MopsOutcome::complete:
		return 1;
	case MopsOutcome::fault:
		return 0;
	case MopsOutcome::illegal:
		break;
	}
	return 2;
}

extern "C" UML_UNIT_SLOW int uml_unit_store(uml_unit_context *c, std::uint64_t address,
	unsigned size, const void *in)
{
	return transfer(c, address, size, ::uml::memory::Access::write,
		[in](std::byte *host, unsigned offset, unsigned length) {
			std::memcpy(host, static_cast<const std::byte *>(in) + offset, length);
		});
}

namespace {

/* The unit running on this thread, for the asm stubs' slow paths. */
thread_local uml_unit_context *current_unit{};

} // namespace

/* The C side of the asm stubs (unit_stubs.S). */
extern "C" uml_unit_loaded uml_unit_slow_load(std::uint64_t address, unsigned size)
{
	std::uint64_t value = 0;
	const int ok = uml_unit_load(current_unit, address, size, &value);
	return {value, static_cast<std::uint64_t>(ok)};
}

extern "C" int uml_unit_slow_store(std::uint64_t address, unsigned size, std::uint64_t value)
{
	return uml_unit_store(current_unit, address, size, &value);
}

extern "C" int uml_unit_slow_load_bytes(std::uint64_t address, unsigned size, void *bytes)
{
	return uml_unit_load(current_unit, address, size, bytes);
}

extern "C" int uml_unit_slow_store_bytes(std::uint64_t address, unsigned size, const void *bytes)
{
	return uml_unit_store(current_unit, address, size, bytes);
}

extern "C" uml_unit_found uml_unit_slow_find_target(std::uint64_t pc)
{
	uml_unit_found found{};
	found.block = static_cast<::uml::cpu::arm64::gadgets::units::UnitRuntime *>(
		current_unit->runtime)->find_target(pc, found.base);
	return found;
}

namespace uml::cpu::arm64::gadgets::units {

int enter(const UnitBlock &unit, uml_unit_context &context, std::int64_t budget) noexcept
{
	current_unit = &context;
	const int result = uml_unit_enter(unit.block, &context, unit.base, budget);
	current_unit = nullptr;
	return result;
}

UnitRuntime::UnitRuntime()
{
	if (!units_disabled())
		pack_ = registered_pack.load(std::memory_order_acquire);
}

const IndexedPage *UnitRuntime::identify(std::uint64_t page,
	::uml::memory::StaticGuestMemory &memory, ::uml::memory::Tlb &tlb,
	void *context, ::uml::memory::CodePageStamp &stamp, bool &stamped) const
{
	stamped = memory.code_page_stamp(page, context, stamp);
	if (!stamped)
		return nullptr;
	{
		const std::scoped_lock lock{identities_mutex};
		if (const auto found = identities.find(stamp.identity);
		    found != identities.end() && found->second.version == stamp.version)
			return found->second.index;
	}
	const auto *bytes = tlb.translate(page, ::uml::memory::Access::execute);
	tlb.fault_address = 0;
	const uml_unit_page *unit = nullptr;
	if (bytes != nullptr) {
		std::uint8_t digest[UML_UNIT_DIGEST_SIZE];
		uml_unit_page_digest(bytes, digest);
		const auto *begin = pack_->pages;
		const auto *end = begin + pack_->page_count;
		const auto *candidate = std::lower_bound(begin, end, digest,
			[](const uml_unit_page &page_record, const std::uint8_t *value) {
				return std::memcmp(page_record.digest, value, UML_UNIT_DIGEST_SIZE) < 0;
			});
		if (candidate != end &&
		    std::memcmp(candidate->digest, digest, UML_UNIT_DIGEST_SIZE) == 0 &&
		    candidate->module_offset + UML_UNIT_PAGE_SIZE > enabled_range.first &&
		    candidate->module_offset < enabled_range.end)
			unit = candidate;
	}
	const std::scoped_lock lock{identities_mutex};
	const auto *index = unit != nullptr ? indexed(unit) : nullptr;
	identities[stamp.identity] = {stamp.version, index};
	return index;
}

void UnitRuntime::enter(::uml::memory::StaticGuestMemory &memory,
	::uml::memory::Tlb &tlb, void *context, unsigned long generation,
	std::uint64_t mapping_changes, std::uint64_t code_changes) noexcept
{
	memory_ = &memory;
	tlb_ = &tlb;
	context_ = context;
	if (generation != generation_ || mapping_changes != mapping_changes_) {
		if (filled_count_ > filled_.size()) {
			for (auto &target : targets_)
				target = {~std::uint64_t{0}, nullptr, 0, 0};
		} else {
			for (std::size_t i = 0; i < filled_count_; ++i)
				targets_[filled_[i]] = {~std::uint64_t{0}, nullptr, 0, 0};
		}
		filled_count_ = 0;
		generation_ = generation;
		mapping_changes_ = mapping_changes;
		code_changes_ = code_changes;
	} else if (code_changes != code_changes_) {
		/* Code changed under the same mappings, which a JIT's writes do
		 * all the time: a target keeps its block while its page still
		 * matches the same pack page, and one without a block stays
		 * without (the streams run it either way). */
		code_changes_ = code_changes;
		const auto revalidate = [this](uml_unit_target &target) {
			if (target.block == nullptr)
				return;
			const auto found = find(target.pc);
			if (!found || found->block != target.block || found->base != target.base)
				target = {~std::uint64_t{0}, nullptr, 0, 0};
		};
		if (filled_count_ > filled_.size()) {
			for (auto &target : targets_)
				revalidate(target);
		} else {
			for (std::size_t i = 0; i < filled_count_; ++i)
				revalidate(targets_[filled_[i]]);
		}
	}
}

const IndexedPage *UnitRuntime::page_unit(std::uint64_t page)
{
	auto &slot = cache_[(page >> UML_UNIT_PAGE_SHIFT) % cache_.size()];
	if (slot.page == page && slot.generation == generation_) {
		if (slot.mapping_changes == mapping_changes_ &&
		    slot.code_changes == code_changes_)
			return slot.index;
		/* The address space changed somewhere: the match stands while
		 * the same code page, at the same version, is still mapped here. */
		::uml::memory::CodePageStamp stamp{};
		if (slot.stamped && memory_->code_page_stamp(page, context_, stamp) &&
		    stamp == slot.stamp) {
			slot.mapping_changes = mapping_changes_;
			slot.code_changes = code_changes_;
			return slot.index;
		}
	}
	slot.page = page;
	slot.generation = generation_;
	slot.mapping_changes = mapping_changes_;
	slot.code_changes = code_changes_;
	slot.index = identify(page, *memory_, *tlb_, context_, slot.stamp, slot.stamped);
	return slot.index;
}

std::optional<UnitRuntime::Location> UnitRuntime::locate(std::uint64_t pc)
{
	const auto page = pc & ~std::uint64_t{UML_UNIT_PAGE_SIZE - 1U};
	const auto *index = page_unit(page);
	if (index == nullptr)
		return std::nullopt;
	return Location{pack_->modules[index->unit->module],
		index->unit->module_offset + (pc - page)};
}

std::optional<UnitBlock> UnitRuntime::find(std::uint64_t pc)
{
	const auto page = pc & ~std::uint64_t{UML_UNIT_PAGE_SIZE - 1U};
	const auto *index = page_unit(page);
	if (index == nullptr)
		return std::nullopt;
	const auto offset = static_cast<std::uint32_t>(pc - page);
	const auto bit = offset / 4U;
	if ((offset & 3U) != 0U ||
	    ((index->starts[bit / 64U] >> (bit % 64U)) & 1U) == 0U)
		return std::nullopt;
	const auto *unit = index->unit;
	const auto *begin = unit->entries;
	const auto *end = begin + unit->entry_count;
	const auto *entry = std::lower_bound(begin, end, offset,
		[](const uml_unit_entry &candidate, std::uint32_t value) {
			return candidate.offset < value;
		});
	if (entry == end || entry->offset != offset)
		return std::nullopt;
	const auto module_offset = unit->module_offset + offset;
	if (module_offset < enabled_range.first || module_offset >= enabled_range.end)
		return std::nullopt;
	return UnitBlock{entry->block, page - unit->module_offset};
}

std::size_t UnitRuntime::instructions_before_unit(std::uint64_t pc,
	std::size_t count)
{
	constexpr std::uint64_t slots = UML_UNIT_PAGE_SIZE / 4U;
	std::size_t taken = 1;
	auto address = pc + 4U;
	while (taken < count) {
		const auto page = address & ~std::uint64_t{UML_UNIT_PAGE_SIZE - 1U};
		const auto first = (address - page) / 4U;
		const auto in_page = std::min<std::uint64_t>(slots - first, count - taken);
		if (const auto *index = page_unit(page); index != nullptr) {
			for (auto slot = first; slot < first + in_page; ++slot)
				if (((index->starts[slot / 64U] >> (slot % 64U)) & 1U) != 0U)
					return taken + static_cast<std::size_t>(slot - first);
		}
		taken += static_cast<std::size_t>(in_page);
		address = page + UML_UNIT_PAGE_SIZE;
	}
	return count;
}

uml_unit_block UnitRuntime::find_target(std::uint64_t pc, std::uint64_t &base)
{
	const auto found = (pc & 3U) == 0 ? find(pc) : std::nullopt;
	const auto slot = static_cast<std::uint16_t>((pc >> 2) & (UML_UNIT_TARGETS - 1U));
	auto &target = targets_[slot];
	if (filled_count_ < filled_.size())
		filled_[filled_count_] = slot;
	++filled_count_;
	target = {pc, found ? found->block : nullptr, found ? found->base : 0, 0};
	base = target.base;
	return target.block;
}

} // namespace uml::cpu::arm64::gadgets::units
