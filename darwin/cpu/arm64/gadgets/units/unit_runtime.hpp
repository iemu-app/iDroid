// SPDX-License-Identifier: GPL-2.0-or-later
#pragma once

#include "uml_units.h"

#include <array>
#include <cstdint>
#include <optional>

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

	/* Where the next finds look, until the next enter: the address space
	 * as the executor's run sees it. Indirect targets kept for another
	 * address space, mapping or code are forgotten. */
	void enter(::uml::memory::StaticGuestMemory &memory, ::uml::memory::Tlb &tlb,
		void *context, unsigned long generation,
		std::uint64_t mapping_changes, std::uint64_t code_changes) noexcept;

	[[nodiscard]] std::optional<UnitBlock> find(std::uint64_t pc);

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
	struct CachedPage final {
		std::uint64_t page{~std::uint64_t{0}};
		unsigned long generation{};
		std::uint64_t mapping_changes{};
		std::uint64_t code_changes{};
		const uml_unit_page *unit{};
	};

	[[nodiscard]] const uml_unit_page *page_unit(std::uint64_t page);
	[[nodiscard]] const uml_unit_page *identify(std::uint64_t page,
		::uml::memory::StaticGuestMemory &memory, ::uml::memory::Tlb &tlb,
		void *context) const;

	const uml_unit_pack *pack_{};
	std::array<CachedPage, 512> cache_{};
	std::array<uml_unit_target, UML_UNIT_TARGETS> targets_{};
	::uml::memory::StaticGuestMemory *memory_{};
	::uml::memory::Tlb *tlb_{};
	void *context_{};
	unsigned long generation_{};
	std::uint64_t mapping_changes_{};
	std::uint64_t code_changes_{};
};

} // namespace uml::cpu::arm64::gadgets::units
