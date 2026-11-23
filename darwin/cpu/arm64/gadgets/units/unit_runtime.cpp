// SPDX-License-Identifier: GPL-2.0-or-later
#include "unit_runtime.hpp"

#include "unit_check.hpp"

#include "cpu/arm64/cpu_state.hpp"
#include "cpu/arm64/detail/floating_exception.hpp"
#include "memory/guest_address_space.hpp"
#include "memory/static_guest_memory.hpp"
#include "memory/tlb.hpp"

#include <algorithm>
#include <atomic>
#include <cstddef>
#include <cstdlib>
#include <cstring>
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

/* What a physical code page, at a code-page version, matched. */
struct Identified final {
	std::uint64_t version;
	const uml_unit_page *unit;
};

std::mutex identities_mutex;
std::unordered_map<std::uint64_t, Identified> identities;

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
		auto *host = c->shadow != nullptr ?
			::uml::cpu::arm64::gadgets::units::shadow_translate(
				c->shadow, tlb, current, access) :
			tlb.translate(current, access);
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

extern "C" void uml_unit_register_pack(const uml_unit_pack *pack)
{
	registered_pack.store(pack, std::memory_order_release);
}

extern "C" uml_unit_block uml_unit_find_target(uml_unit_context *c,
	std::uint64_t pc, std::uint64_t *base)
{
	return static_cast<::uml::cpu::arm64::gadgets::units::UnitRuntime *>(
		c->runtime)->find_target(pc, *base);
}

extern "C" void uml_unit_access_fp(uml_unit_context *c)
{
	reinterpret_cast<CpuState *>(c->cpu)->access_fp_state();
}

extern "C" std::uint64_t uml_unit_exclusive_load_address(uml_unit_context *c,
	std::uint64_t address)
{
	auto &tlb = *static_cast<::uml::memory::Tlb *>(c->tlb_object);
	if (c->shadow != nullptr)
		return reinterpret_cast<std::uint64_t>(
			::uml::cpu::arm64::gadgets::units::shadow_translate_exclusive_load(
				c->shadow, tlb, address));
	return reinterpret_cast<std::uint64_t>(tlb.translate_exclusive_load(address));
}

extern "C" std::uint64_t uml_unit_store_address(uml_unit_context *c,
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
extern "C" std::uint32_t uml_unit_exclusive_complete(uml_unit_context *c,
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

extern "C" void uml_unit_activate_fp(uml_unit_context *c)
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

extern "C" int uml_unit_load(uml_unit_context *c, std::uint64_t address,
	unsigned size, void *out)
{
	return transfer(c, address, size, ::uml::memory::Access::read,
		[out](std::byte *host, unsigned offset, unsigned length) {
			std::memcpy(static_cast<std::byte *>(out) + offset, host, length);
		});
}

extern "C" int uml_unit_store(uml_unit_context *c, std::uint64_t address,
	unsigned size, const void *in)
{
	return transfer(c, address, size, ::uml::memory::Access::write,
		[in](std::byte *host, unsigned offset, unsigned length) {
			std::memcpy(host, static_cast<const std::byte *>(in) + offset, length);
		});
}

namespace uml::cpu::arm64::gadgets::units {

UnitRuntime::UnitRuntime()
{
	if (!units_disabled())
		pack_ = registered_pack.load(std::memory_order_acquire);
}

const uml_unit_page *UnitRuntime::identify(std::uint64_t page,
	::uml::memory::StaticGuestMemory &memory, ::uml::memory::Tlb &tlb,
	void *context) const
{
	::uml::memory::CodePageStamp stamp{};
	if (!memory.code_page_stamp(page, context, stamp))
		return nullptr;
	{
		const std::scoped_lock lock{identities_mutex};
		if (const auto found = identities.find(stamp.identity);
		    found != identities.end() && found->second.version == stamp.version)
			return found->second.unit;
	}
	const auto *bytes = tlb.translate(page, ::uml::memory::Access::execute);
	tlb.fault_address = 0;
	const uml_unit_page *unit = nullptr;
	if (bytes != nullptr) {
		const auto hash = uml_unit_page_hash(bytes);
		const auto *begin = pack_->pages;
		const auto *end = begin + pack_->page_count;
		for (auto *candidate = std::lower_bound(begin, end, hash,
			     [](const uml_unit_page &page_record, std::uint64_t value) {
				     return page_record.hash < value;
			     });
		     candidate != end && candidate->hash == hash; ++candidate) {
			if (std::memcmp(candidate->bytes, bytes, UML_UNIT_PAGE_SIZE) == 0) {
				if (candidate->module_offset + UML_UNIT_PAGE_SIZE > enabled_range.first &&
				    candidate->module_offset < enabled_range.end)
					unit = candidate;
				break;
			}
		}
	}
	const std::scoped_lock lock{identities_mutex};
	identities[stamp.identity] = {stamp.version, unit};
	return unit;
}

void UnitRuntime::enter(::uml::memory::StaticGuestMemory &memory,
	::uml::memory::Tlb &tlb, void *context, unsigned long generation,
	std::uint64_t mapping_changes, std::uint64_t code_changes) noexcept
{
	if (generation != generation_ || mapping_changes != mapping_changes_ ||
	    code_changes != code_changes_) {
		for (auto &target : targets_)
			target = {~std::uint64_t{0}, nullptr, 0};
		generation_ = generation;
		mapping_changes_ = mapping_changes;
		code_changes_ = code_changes;
	}
	memory_ = &memory;
	tlb_ = &tlb;
	context_ = context;
}

const uml_unit_page *UnitRuntime::page_unit(std::uint64_t page)
{
	auto &slot = cache_[(page >> UML_UNIT_PAGE_SHIFT) % cache_.size()];
	if (slot.page != page || slot.generation != generation_ ||
	    slot.mapping_changes != mapping_changes_ ||
	    slot.code_changes != code_changes_)
		slot = {page, generation_, mapping_changes_, code_changes_,
			identify(page, *memory_, *tlb_, context_)};
	return slot.unit;
}

std::optional<UnitRuntime::Location> UnitRuntime::locate(std::uint64_t pc)
{
	const auto page = pc & ~std::uint64_t{UML_UNIT_PAGE_SIZE - 1U};
	const auto *unit = page_unit(page);
	if (unit == nullptr)
		return std::nullopt;
	return Location{pack_->modules[unit->module], unit->module_offset + (pc - page)};
}

std::optional<UnitBlock> UnitRuntime::find(std::uint64_t pc)
{
	const auto page = pc & ~std::uint64_t{UML_UNIT_PAGE_SIZE - 1U};
	const auto *unit = page_unit(page);
	if (unit == nullptr)
		return std::nullopt;
	const auto offset = static_cast<std::uint32_t>(pc - page);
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

uml_unit_block UnitRuntime::find_target(std::uint64_t pc, std::uint64_t &base)
{
	const auto found = (pc & 3U) == 0 ? find(pc) : std::nullopt;
	auto &target = targets_[(pc >> 2) & (UML_UNIT_TARGETS - 1U)];
	target = {pc, found ? found->block : nullptr, found ? found->base : 0};
	base = target.base;
	return target.block;
}

} // namespace uml::cpu::arm64::gadgets::units
