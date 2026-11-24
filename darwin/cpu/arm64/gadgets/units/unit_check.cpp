// SPDX-License-Identifier: GPL-2.0-or-later
#include "unit_check.hpp"

#include "cpu/arm64/cpu_state.hpp"
#include "cpu/arm64/fp_environment.hpp"

#include <algorithm>
#include <cinttypes>
#include <cstdarg>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <limits>
#include <memory>
#include <mutex>
#include <set>
#include <string>
#include <unordered_map>
#include <utility>
#include <vector>

namespace uml::cpu::arm64::gadgets::units {
namespace {

using ::uml::cpu::EngineEvent;
using ::uml::memory::Access;
using ::uml::memory::Tlb;

constexpr std::size_t page_size = UML_UNIT_PAGE_SIZE;
/* A unit entry's retirement bound, as GadgetExecutor::run_unit's. */
constexpr std::uint64_t entry_budget = 4096;
/* Reports a run writes at most, so a systematic difference cannot fill a
 * disk. */
constexpr std::size_t report_limit = 256;

[[nodiscard]] const char *report_path() noexcept
{
	static const char *const path = [] {
		const char *setting = std::getenv("DARWIN_UML_UNITS_CHECK");
		return setting != nullptr && *setting != '\0' ? setting : nullptr;
	}();
	return path;
}

/* The copies of the guest pages one entry touches: the unit runs on them
 * through a TLB of its own, and each keeps the bytes it was taken with. */
class Shadow final {
public:
	Shadow() : view_(::uml::memory::tlb_entry_count) {}

	[[nodiscard]] uml_unit_tlb_entry *view() noexcept
	{
		return reinterpret_cast<uml_unit_tlb_entry *>(view_.data());
	}

	/* Forgets every page: the next run copies from the guest's memory. */
	void begin()
	{
		clear_view();
		pages_.clear();
		index_.clear();
	}

	/* Puts every copy back to the bytes it was taken with, for another run
	 * of the same entry. */
	void rewind()
	{
		clear_view();
		for (auto &page : pages_)
			std::memcpy(page.copy, page.pristine, page_size);
	}

	/* Puts the guest's pages back as they were when copied. */
	void restore_guest() const
	{
		for (const auto &page : pages_)
			if (std::memcmp(page.guest, page.pristine, page_size) != 0)
				std::memcpy(page.guest, page.pristine, page_size);
	}

	[[nodiscard]] std::byte *translate(Tlb &tlb, std::uint64_t address, Access access)
	{
		auto *host = tlb.translate(address, access);
		if (host == nullptr)
			return nullptr;
		return map(address, host, access != Access::write, access == Access::write);
	}

	/* As Tlb::translate_exclusive_load: a read that also opens the page for
	 * writing when it is writable, without a fault of its own. */
	[[nodiscard]] std::byte *translate_exclusive_load(Tlb &tlb, std::uint64_t address)
	{
		auto *host = tlb.translate(address, Access::read);
		if (host == nullptr)
			return nullptr;
		const auto saved_address = tlb.fault_address;
		const auto saved_access = tlb.fault_access;
		const bool writable = tlb.translate(address, Access::write) != nullptr;
		if (!writable) {
			tlb.fault_address = saved_address;
			tlb.fault_access = saved_access;
		}
		return map(address, host, true, writable);
	}

	/* A host address in a copy as the guest's own, for comparing exclusive
	 * records; any other address unchanged. */
	[[nodiscard]] std::uint64_t guest_host(std::uint64_t host) const noexcept
	{
		for (const auto &page : pages_) {
			const auto copy = reinterpret_cast<std::uint64_t>(page.copy);
			if (host >= copy && host < copy + page_size)
				return reinterpret_cast<std::uint64_t>(page.guest) + (host - copy);
		}
		return host;
	}

	/* Each page whose copy differs from the guest's, by its first difference. */
	struct Difference final {
		std::uint64_t address;
		const std::byte *unit;
		const std::byte *gadgets;
		std::size_t length;
	};
	[[nodiscard]] std::vector<Difference> differences() const
	{
		std::vector<Difference> found;
		for (const auto &page : pages_) {
			if (std::memcmp(page.copy, page.guest, page_size) == 0)
				continue;
			std::size_t first = 0;
			while (page.copy[first] == page.guest[first])
				++first;
			first &= ~std::size_t{7};
			found.push_back({page.address + first, page.copy + first,
				page.guest + first, std::min<std::size_t>(16, page_size - first)});
		}
		return found;
	}

private:
	struct Page final {
		std::uint64_t address;
		std::byte *guest;
		std::byte *copy;
		std::byte *pristine;
	};

	/* Pages are kept by their host page, so two guest mappings of one page
	 * share its copy as they share the page. */
	[[nodiscard]] std::byte *map(std::uint64_t address, std::byte *host, bool read, bool write)
	{
		const auto offset = address & (page_size - 1U);
		const auto page_address = address - offset;
		auto *guest = host - offset;
		const auto key_host = reinterpret_cast<std::uintptr_t>(guest);
		std::size_t at = 0;
		if (const auto found = index_.find(key_host); found != index_.end()) {
			at = found->second;
		} else {
			at = pages_.size();
			if (buffers_.size() == at)
				buffers_.push_back(std::make_unique<std::byte[]>(2 * page_size));
			auto *copy = buffers_[at].get();
			std::memcpy(copy, guest, page_size);
			std::memcpy(copy + page_size, guest, page_size);
			pages_.push_back({page_address, guest, copy, copy + page_size});
			index_.emplace(key_host, at);
		}
		const auto &page = pages_[at];
		const auto key = page_address >> UML_UNIT_PAGE_SHIFT;
		const auto index = static_cast<std::size_t>(key & UML_UNIT_TLB_MASK);
		auto &entry = view_[index];
		const auto delta = reinterpret_cast<std::uintptr_t>(page.copy) - page_address;
		if (read) {
			entry.read_page = key;
			entry.read_data_minus_address = delta;
		}
		if (write) {
			entry.write_page = key;
			entry.write_data_minus_address = delta;
		}
		filled_.push_back(index);
		return page.copy + offset;
	}

	void clear_view() noexcept
	{
		for (const auto index : filled_)
			view_[index] = {};
		filled_.clear();
	}

	std::vector<::uml::memory::TlbEntry> view_;
	std::vector<std::size_t> filled_;
	std::vector<Page> pages_;
	std::unordered_map<std::uintptr_t, std::size_t> index_;
	std::vector<std::unique_ptr<std::byte[]>> buffers_;
};

struct UnitRun final {
	EngineEvent event;
	std::uint64_t retired;
	std::uint64_t fault_address;
};

[[nodiscard]] EngineEvent unit_event(int result) noexcept
{
	switch (result) {
	case UML_UNIT_CONTINUE:
		return EngineEvent::continued;
	case UML_UNIT_SYSCALL:
		return EngineEvent::system_call;
	case UML_UNIT_FAULT:
		return EngineEvent::memory_fault;
	default:
		return EngineEvent::fatal;
	}
}

[[nodiscard]] const char *event_name(EngineEvent event) noexcept
{
	switch (event) {
	case EngineEvent::continued:
		return "continued";
	case EngineEvent::system_call:
		return "system call";
	case EngineEvent::memory_fault:
		return "memory fault";
	case EngineEvent::illegal_instruction:
		return "illegal instruction";
	case EngineEvent::fatal:
		return "fatal";
	default:
		return "other event";
	}
}

/* One entry of the unit on the shadow's copies, as GadgetExecutor::run_unit
 * runs it, with the FP state materialized afterwards for comparing. */
[[nodiscard]] UnitRun run_on_shadow(const UnitBlock &unit, CpuState &cpu, Tlb &tlb,
	UnitRuntime &runtime, Shadow &shadow, std::uint64_t budget)
{
	uml_unit_context context{
		.cpu = reinterpret_cast<uml_unit_cpu *>(&cpu),
		.tlb = shadow.view(),
		.retired = 0,
		.budget = budget,
		.tlb_object = &tlb,
		.targets = runtime.targets(),
		.runtime = &runtime,
		.shadow = &shadow,
	};
	const bool marked = cpu.exclusive_key != 0U &&
		(cpu.exclusive_key & exclusive_key_reentered) == 0U;
	if (marked)
		cpu.exclusive_key |= exclusive_key_reentered;
	tlb.fault_address = 0;
	const auto result = enter(unit, context, std::numeric_limits<std::int64_t>::max());
	if (marked)
		cpu.exclusive_key &= ~exclusive_key_reentered;
	restore_native_fp_environment(cpu);
	cpu.access_fp_state();
	return {unit_event(result), context.retired, tlb.fault_address};
}

struct GadgetRun final {
	CheckedRun run;
	std::uint64_t fault_address;
	/* The gadgets stopped short at a code page the guest has not mapped
	 * yet, which the unit ran from its pack: nothing past it compares. */
	bool unmapped_code;
};

/* The gadgets for as many instructions as the unit retired, and the one it
 * faulted on, which they must reach to fault too. */
[[nodiscard]] GadgetRun replay_on_guest(CpuState &cpu, Tlb &tlb, const GadgetReplay &replay,
	const UnitRun &unit)
{
	tlb.fault_address = 0;
	const auto count = unit.retired + (unit.event == EngineEvent::memory_fault ? 1U : 0U);
	const auto run = replay(cpu, count);
	const bool unmapped_code = run.event == EngineEvent::memory_fault &&
		tlb.fault_access == Access::execute && run.retired < count;
	const auto fault_address = tlb.fault_address;
	restore_native_fp_environment(cpu);
	cpu.access_fp_state();
	return {run, fault_address, unmapped_code};
}

void add_line(std::string &text, const char *format, ...) __attribute__((format(printf, 2, 3)));
void add_line(std::string &text, const char *format, ...)
{
	char line[256];
	va_list arguments;
	va_start(arguments, format);
	std::vsnprintf(line, sizeof(line), format, arguments);
	va_end(arguments);
	text += "  ";
	text += line;
	text += '\n';
}

[[nodiscard]] std::string hex_bytes(const std::byte *bytes, std::size_t length)
{
	std::string text;
	char digits[4];
	for (std::size_t i = 0; i < length; ++i) {
		std::snprintf(digits, sizeof(digits), "%02x", static_cast<unsigned>(bytes[i]));
		text += digits;
	}
	return text;
}

/* What differs between the unit's run and the gadgets', a line each. */
[[nodiscard]] std::string differences(const UnitRun &unit_run, const CpuState &unit,
	const GadgetRun &gadget_run, const CpuState &gadgets, const Shadow &shadow)
{
	std::string text;
	if (unit_run.event != gadget_run.run.event || unit_run.retired != gadget_run.run.retired)
		add_line(text, "event: unit %s after %" PRIu64 ", gadgets %s after %zu",
			event_name(unit_run.event), unit_run.retired,
			event_name(gadget_run.run.event), gadget_run.run.retired);
	if (unit_run.event == EngineEvent::memory_fault &&
	    gadget_run.run.event == EngineEvent::memory_fault &&
	    unit_run.fault_address != gadget_run.fault_address)
		add_line(text, "fault address: unit %#" PRIx64 ", gadgets %#" PRIx64,
			unit_run.fault_address, gadget_run.fault_address);
	for (std::size_t r = 0; r < unit.registers.size(); ++r)
		if (unit.registers[r] != gadgets.registers[r])
			add_line(text, "x%zu: unit %#" PRIx64 ", gadgets %#" PRIx64, r,
				unit.registers[r], gadgets.registers[r]);
	if (unit.sp != gadgets.sp)
		add_line(text, "sp: unit %#" PRIx64 ", gadgets %#" PRIx64, unit.sp, gadgets.sp);
	if (unit.pc != gadgets.pc)
		add_line(text, "pc: unit %#" PRIx64 ", gadgets %#" PRIx64, unit.pc, gadgets.pc);
	if (unit.nzcv != gadgets.nzcv)
		add_line(text, "nzcv: unit %#x, gadgets %#x", unit.nzcv, gadgets.nzcv);
	for (std::size_t v = 0; v < unit.vectors.size(); ++v)
		if (unit.vectors[v].bytes != gadgets.vectors[v].bytes)
			add_line(text, "v%zu: unit %s, gadgets %s", v,
				hex_bytes(unit.vectors[v].bytes.data(), 16).c_str(),
				hex_bytes(gadgets.vectors[v].bytes.data(), 16).c_str());
	if (unit.fpcr != gadgets.fpcr || unit.fpsr != gadgets.fpsr)
		add_line(text, "fpcr/fpsr: unit %#x/%#x, gadgets %#x/%#x",
			unit.fpcr, unit.fpsr, gadgets.fpcr, gadgets.fpsr);
	if (unit.tls != gadgets.tls)
		add_line(text, "tpidr_el0: unit %#" PRIx64 ", gadgets %#" PRIx64, unit.tls, gadgets.tls);
	const auto unit_key = shadow.guest_host(unit.exclusive_key & ~exclusive_key_reentered);
	const std::uint64_t gadget_key = gadgets.exclusive_key & ~exclusive_key_reentered;
	if (unit_key != gadget_key ||
	    (unit_key != 0U && unit.exclusive_value != gadgets.exclusive_value))
		add_line(text, "exclusive record: unit %#" PRIx64 "=%#" PRIx64
			", gadgets %#" PRIx64 "=%#" PRIx64,
			unit_key, unit.exclusive_value, gadget_key, gadgets.exclusive_value);
	for (const auto &difference : shadow.differences())
		add_line(text, "memory %#" PRIx64 ": unit %s, gadgets %s", difference.address,
			hex_bytes(difference.unit, difference.length).c_str(),
			hex_bytes(difference.gadgets, difference.length).c_str());
	return text;
}

[[nodiscard]] std::string place(UnitRuntime &runtime, std::uint64_t pc)
{
	char text[256];
	if (const auto location = runtime.locate(pc)) {
		const char *name = std::strrchr(location->module, '/');
		std::snprintf(text, sizeof(text), "%s+%#" PRIx64 " (%#" PRIx64 ")",
			name != nullptr ? name + 1 : location->module, location->offset, pc);
	} else {
		std::snprintf(text, sizeof(text), "%#" PRIx64, pc);
	}
	return text;
}

struct Reports final {
	std::mutex mutex;
	std::FILE *file{};
	std::set<std::pair<std::uint64_t, std::uint64_t>> seen;
	std::uint64_t checks{};
	std::uint64_t differing{};
	std::uint64_t unmapped_code{};
};

Reports &reports()
{
	static Reports *const shared = new Reports;
	return *shared;
}

void write_report(std::uint64_t entry, std::uint64_t start, const std::string &text, bool counted)
{
	auto &shared = reports();
	const std::scoped_lock lock{shared.mutex};
	if (counted)
		++shared.differing;
	if (shared.seen.size() >= report_limit || !shared.seen.emplace(entry, start).second)
		return;
	if (shared.file == nullptr)
		shared.file = std::fopen(report_path(), "a");
	if (shared.file == nullptr)
		return;
	std::fputs(text.c_str(), shared.file);
	std::fflush(shared.file);
}

void count_check(bool unmapped_code)
{
	auto &shared = reports();
	const std::scoped_lock lock{shared.mutex};
	if (unmapped_code)
		++shared.unmapped_code;
	/* A line at every power of two from 65,536 checks. */
	++shared.checks;
	if (shared.checks < 0x10000U || (shared.checks & (shared.checks - 1U)) != 0U)
		return;
	if (shared.file == nullptr)
		shared.file = std::fopen(report_path(), "a");
	if (shared.file == nullptr)
		return;
	std::fprintf(shared.file, "checked %" PRIu64 " unit entries: %" PRIu64
		" differed, %" PRIu64 " ran into code the guest had not mapped\n",
		shared.checks, shared.differing, shared.unmapped_code);
	std::fflush(shared.file);
}

Shadow &thread_shadow()
{
	static thread_local Shadow shadow;
	return shadow;
}

} // namespace

bool check_enabled() noexcept
{
	return report_path() != nullptr;
}

CheckedRun check(const UnitBlock &unit, CpuState &cpu, Tlb &tlb, UnitRuntime &runtime,
	const GadgetReplay &replay)
{
	/* Only a counted pack says how many instructions the gadgets replay:
	 * without one the unit is left alone, and the streams run its code. */
	if (!runtime.counted()) {
		write_report(0, 0, "the checker needs a pack lifted with --counted\n", false);
		return {EngineEvent::continued, 0};
	}
	auto &shadow = thread_shadow();
	restore_native_fp_environment(cpu);
	cpu.access_fp_state();
	const CpuState entry = cpu;
	shadow.begin();
	const auto unit_run = run_on_shadow(unit, cpu, tlb, runtime, shadow, entry_budget);
	const CpuState unit_state = cpu;
	cpu = entry;
	const auto gadget_run = replay_on_guest(cpu, tlb, replay, unit_run);
	count_check(gadget_run.unmapped_code);
	if (gadget_run.unmapped_code)
		return gadget_run.run;
	const auto first = differences(unit_run, unit_state, gadget_run, cpu, shadow);
	if (first.empty())
		return gadget_run.run;

	/* Narrow the difference to the first stretch between the unit's own
	 * stopping points that shows it: each run starts from the entry again,
	 * with a bound one past the last stretch that agreed. */
	std::uint64_t agreed = 0;
	std::uint64_t agreed_pc = entry.pc;
	std::string text;
	for (std::uint64_t budget = 0;; ) {
		shadow.rewind();
		shadow.restore_guest();
		cpu = entry;
		const auto partial = run_on_shadow(unit, cpu, tlb, runtime, shadow, budget);
		const CpuState partial_state = cpu;
		shadow.restore_guest();
		cpu = entry;
		const auto partial_gadgets = replay_on_guest(cpu, tlb, replay, partial);
		auto found = differences(partial, partial_state, partial_gadgets, cpu, shadow);
		if (!found.empty() || partial.retired >= unit_run.retired) {
			text = "unit entry " + place(runtime, entry.pc) + ": " +
				std::to_string(unit_run.retired) + " instructions\n";
			if (found.empty()) {
				/* Run again, the entry agreed: what differed the first
				 * time is all there is to report, likely another
				 * writer's (unit_check.hpp). */
				text += "  differed once, not when run again\n";
				found = first;
			} else {
				text += "  first differs in instructions " + std::to_string(agreed) + ".." +
					std::to_string(partial.retired) + ", from " + place(runtime, agreed_pc) +
					" to " + place(runtime, partial_state.pc) + "\n";
			}
			text += found;
			break;
		}
		agreed = partial.retired;
		agreed_pc = cpu.pc;
		budget = partial.retired + 1U;
	}
	write_report(entry.pc, agreed_pc, text, true);
	/* The guest goes on as the gadgets ran it. */
	shadow.restore_guest();
	cpu = entry;
	return replay_on_guest(cpu, tlb, replay, unit_run).run;
}

std::byte *shadow_translate(void *shadow, Tlb &tlb, std::uint64_t address, Access access)
{
	return static_cast<Shadow *>(shadow)->translate(tlb, address, access);
}

std::byte *shadow_translate_exclusive_load(void *shadow, Tlb &tlb, std::uint64_t address)
{
	return static_cast<Shadow *>(shadow)->translate_exclusive_load(tlb, address);
}

} // namespace uml::cpu::arm64::gadgets::units
