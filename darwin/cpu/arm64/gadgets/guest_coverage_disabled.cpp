// SPDX-License-Identifier: GPL-2.0-or-later
#include "guest_coverage.hpp"

/*
 * The coverage recorder of an App Store runtime: there is none. Coverage is
 * taken on development runs to choose what to translate ahead of time
 * (guest_coverage.hpp); a shipped application writes no such file.
 */
namespace uml::cpu::arm64::gadgets::diagnostics {

bool guest_coverage_enabled() noexcept
{
	return false;
}

void guest_coverage_note(unsigned long, std::uint64_t,
	std::span<const std::uint32_t>) noexcept
{
}

} // namespace uml::cpu::arm64::gadgets::diagnostics
