// SPDX-License-Identifier: GPL-2.0-or-later
/* The lockstep checker's stand-in for a runtime that checks nothing
 * (unit_check.hpp). */
#include "unit_check.hpp"

namespace uml::cpu::arm64::gadgets::units {

bool check_enabled() noexcept
{
	return false;
}

CheckedRun check(const UnitBlock &, CpuState &, ::uml::memory::Tlb &, UnitRuntime &,
	const GadgetReplay &)
{
	return {::uml::cpu::EngineEvent::fatal, 0};
}

std::byte *shadow_translate(void *, ::uml::memory::Tlb &, std::uint64_t,
	::uml::memory::Access)
{
	return nullptr;
}

std::byte *shadow_translate_exclusive_load(void *, ::uml::memory::Tlb &, std::uint64_t)
{
	return nullptr;
}

} // namespace uml::cpu::arm64::gadgets::units
