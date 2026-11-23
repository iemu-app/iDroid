// SPDX-License-Identifier: GPL-2.0-or-later
#pragma once

#include "unit_runtime.hpp"

#include "cpu/execution_types.hpp"
#include "memory/tlb.hpp"

#include <cstddef>
#include <cstdint>
#include <functional>

namespace uml::cpu::arm64 {
struct CpuState;
} // namespace uml::cpu::arm64

/*
 * The lockstep checker of lifted units (README.md).
 *
 * Set DARWIN_UML_UNITS_CHECK to PATH and every unit entry is checked against
 * the gadgets: the unit runs first on copies of the pages it touches, then
 * the gadgets run the same number of instructions from the same state on the
 * guest's own memory, and the two are compared: the event, the instruction
 * count, the registers, the exclusive record and every page the unit
 * touched. A difference is narrowed to the first stretch between the unit's
 * own stopping points (back edges and calls) that shows it, and appended to
 * PATH. The guest always continues with what the gadgets did.
 *
 * The comparison is exact only while nothing else writes the pages
 * concerned, so run the guest on one vCPU. A store the gadgets make to a
 * page the unit never touched is not seen. A runtime built with
 * UML_APP_STORE_RUNTIME checks nothing (unit_check_disabled.cpp).
 */
namespace uml::cpu::arm64::gadgets::units {

struct CheckedRun final {
	::uml::cpu::EngineEvent event;
	std::size_t retired;
};

/* Runs the gadgets from a CpuState for exactly `count` instructions, or to
 * the first event that ends a run sooner, on the guest's memory. */
using GadgetReplay = std::function<CheckedRun(CpuState &cpu, std::size_t count)>;

/* Whether DARWIN_UML_UNITS_CHECK is set; read once. */
[[nodiscard]] bool check_enabled() noexcept;

/* Checks one entry of `unit` at cpu.pc as above. Leaves CpuState and memory
 * as the gadgets left them, and returns their event and count. `tlb` is the
 * executor's, which the runs fault through. */
[[nodiscard]] CheckedRun check(const UnitBlock &unit, CpuState &cpu,
	::uml::memory::Tlb &tlb, UnitRuntime &runtime, const GadgetReplay &replay);

/* The slow paths of a unit whose context has a shadow: the host address in
 * the shadow's copy of the page, or null with the fault recorded in `tlb`
 * as Tlb::translate records it. */
[[nodiscard]] std::byte *shadow_translate(void *shadow, ::uml::memory::Tlb &tlb,
	std::uint64_t address, ::uml::memory::Access access);
[[nodiscard]] std::byte *shadow_translate_exclusive_load(void *shadow,
	::uml::memory::Tlb &tlb, std::uint64_t address);

} // namespace uml::cpu::arm64::gadgets::units
