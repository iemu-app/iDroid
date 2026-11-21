// SPDX-License-Identifier: GPL-2.0-or-later
#pragma once

#include <cstdint>
#include <span>

/*
 * Coverage of translated guest code, for choosing what to translate ahead of
 * time.
 *
 * Every A64 block the gadget engine translates is recorded by the
 * instruction words it was translated from, once per address space
 * (generation) and guest PC. The words place the code in the guest's ELF files
 * afterwards (tests/perf/locate_guest_coverage.py); a block whose words occur
 * in one place only gives where its file is loaded in that address space,
 * which then places the others by their PC, so code that occurs in many files
 * (an ART prologue, a library several APEXes carry) counts where it ran.
 *
 * Set DARWIN_UML_GUEST_COVERAGE to PATH to have the recording rewritten there
 * every ten seconds while it grows. Format, little-endian: the magic "KGCV",
 * a u32 version (2), a u32 count of distinct blocks and per block a u32 word
 * count and its words, then a u64 count of places and per place a u64
 * generation, a u64 guest PC and the u32 index of its block. A runtime built
 * with UML_APP_STORE_RUNTIME records nothing (guest_coverage_disabled.cpp).
 */
namespace uml::cpu::arm64::gadgets::diagnostics {

/* Whether coverage is recorded; read once. */
[[nodiscard]] bool guest_coverage_enabled() noexcept;
/* Records a block translated at pc in address space generation. */
void guest_coverage_note(unsigned long generation, std::uint64_t pc,
	std::span<const std::uint32_t> words) noexcept;

} // namespace uml::cpu::arm64::gadgets::diagnostics
