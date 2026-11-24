// SPDX-License-Identifier: GPL-2.0-or-later
#pragma once

#include "uml_unit_pack.h"

#include <array>
#include <cstdint>
#include <optional>

#include "memory/guest_address_space.hpp"

namespace uml::memory {
class StaticGuestMemory;
struct Tlb;
} // namespace uml::memory

namespace uml::cpu::arm64::gadgets::units {

/* A block of the registered pack that begins at a guest PC, and the load
 * address of its module in the running address space. */
struct UnitBlock final {
	uml_unit_block block;
	std::uint64_t base;
};

/* Runs a unit from CpuState until it leaves (uml_units.h), after `budget`
 * back edges and indirect transfers at most; the asm stubs' slow paths
 * reach `context` meanwhile. */
[[nodiscard]] int enter(const UnitBlock &unit, uml_unit_context &context,
	std::int64_t budget) noexcept;

/* A page of the pack as the runtime looks blocks up in it: the page, and a
 * bit for every instruction slot a block begins at, so that a PC no block
 * begins at is refused without a search. */
struct IndexedPage final {
	const uml_unit_page *unit;
	std::array<std::uint64_t, UML_UNIT_PAGE_SIZE / 4 / 64> starts;
};

/* One executor's view of the registered unit pack (README.md). A guest code
 * page runs units only after its bytes matched a pack page whole; the match
 * is kept per physical page and code-page version for every executor, and
 * per guest page here until the address space's mappings or code change. */
class UnitRuntime final {
public:
	UnitRuntime();

	[[nodiscard]] bool enabled() const noexcept
	{
		return pack_ != nullptr;
	}

	/* The pack's blocks count what they retire (lift_a64.py --counted). */
	[[nodiscard]] bool counted() const noexcept
	{
		return pack_ != nullptr && pack_->counted != 0;
	}

	/* Where the next finds look, until the next enter: the address space
	 * as the executor's run sees it. Indirect targets kept for another
	 * address space, mapping or code are forgotten. */
	void enter(::uml::memory::StaticGuestMemory &memory, ::uml::memory::Tlb &tlb,
		void *context, unsigned long generation,
		std::uint64_t mapping_changes, std::uint64_t code_changes) noexcept;

	[[nodiscard]] std::optional<UnitBlock> find(std::uint64_t pc);

	/* How many of the `count` instructions from `pc` come before the next
	 * block a unit begins at, after `pc` itself: a stream translated on a
	 * page of the pack stops there, so that its link exits to the units
	 * instead of running lifted code itself. */
	[[nodiscard]] std::size_t instructions_before_unit(std::uint64_t pc,
		std::size_t count);

	/* The module and module offset of a guest PC on a page the pack
	 * holds, for reports. */
	struct Location final {
		const char *module;
		std::uint64_t offset;
	};
	[[nodiscard]] std::optional<Location> locate(std::uint64_t pc);

	[[nodiscard]] uml_unit_target *targets() noexcept
	{
		return targets_.data();
	}

	/* A miss of the indirect target cache: looks `pc` up and keeps the
	 * answer, a block or none. */
	[[nodiscard]] uml_unit_block find_target(std::uint64_t pc, std::uint64_t &base);

private:
	/* What a guest page matched, with the code page and version it
	 * matched at: when the address space's mappings or code change, a
	 * page whose stamp has not moved keeps its match. */
	struct CachedPage final {
		std::uint64_t page{~std::uint64_t{0}};
		unsigned long generation{};
		std::uint64_t mapping_changes{};
		std::uint64_t code_changes{};
		::uml::memory::CodePageStamp stamp{};
		bool stamped{};
		const IndexedPage *index{};
	};

	[[nodiscard]] const IndexedPage *page_unit(std::uint64_t page);
	[[nodiscard]] const IndexedPage *identify(std::uint64_t page,
		::uml::memory::StaticGuestMemory &memory, ::uml::memory::Tlb &tlb,
		void *context, ::uml::memory::CodePageStamp &stamp, bool &stamped) const;

	const uml_unit_pack *pack_{};
	std::array<CachedPage, 512> cache_{};
	std::array<uml_unit_target, UML_UNIT_TARGETS> targets_{};
	/* The targets filled since they were last emptied, so that emptying
	 * them for a change of the address space costs what was used. */
	std::array<std::uint16_t, UML_UNIT_TARGETS> filled_{};
	std::size_t filled_count_{};
	::uml::memory::StaticGuestMemory *memory_{};
	::uml::memory::Tlb *tlb_{};
	void *context_{};
	unsigned long generation_{};
	std::uint64_t mapping_changes_{};
	std::uint64_t code_changes_{};
};

} // namespace uml::cpu::arm64::gadgets::units
