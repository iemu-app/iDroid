// SPDX-License-Identifier: GPL-2.0-or-later
#pragma once

#include <cstddef>
#include <optional>

namespace uml::cpu::arm64::jit {

/* The host routines an A64 translation calls, by a fixed index. A
 * position-independent translation reaches one through the table that
 * JitChainState::host_routines points at, so that its code holds no host
 * address and runs in any process that fills the table. */
extern const void *const host_routines[];
extern const std::size_t host_routine_count;

/* Where `routine` is in host_routines, or nothing. */
[[nodiscard]] std::optional<unsigned>
host_routine_index(const void *routine) noexcept;

} // namespace uml::cpu::arm64::jit
