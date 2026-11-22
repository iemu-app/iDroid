// SPDX-License-Identifier: GPL-2.0-or-later
#include "jit_host_routines.hpp"

#include "cpu/arm64/code_synchronization.hpp"
#include "jit_emitter.hpp"
#include "jit_semantic_memory.hpp"
#include "jit_sme_transition.hpp"

#include <array>
#include <iterator>

namespace uml::cpu::arm64::jit {

namespace {

template <typename Routine>
[[nodiscard]] const void *routine(Routine *pointer) noexcept {
  return reinterpret_cast<const void *>(pointer);
}

} // namespace

/* The order is a translation's ABI: an index names its routine in every
 * position-independent translation compiled against it. Append only. */
const void *const host_routines[] = {
    routine(&uml_arm64_jit_tlb_translate_preserving),
    routine(&uml_arm64_jit_tlb_translate_streaming),
    routine(&uml_arm64_guest_code_synchronize),
    routine(&uml_arm64_jit_alignment_fault),
    routine(&uml_arm64_jit_execute_exclusive),
    routine(&uml_arm64_jit_execute_memory),
    routine(&uml_arm64_jit_execute_mops),
    routine(&uml_arm64_jit_execute_ordered),
    routine(&uml_arm64_jit_execute_pair),
    routine(&uml_arm64_jit_execute_simd_structure),
    routine(&uml_arm64_jit_execute_sm0_spill),
    routine(&uml_arm64_jit_execute_sme),
    routine(&uml_arm64_jit_write_svcr),
    routine(&uml_arm64_jit_sme_enter),
    routine(&uml_arm64_jit_sme_leave),
};

const std::size_t host_routine_count = std::size(host_routines);

std::optional<unsigned> host_routine_index(const void *routine) noexcept {
  const auto wanted = callable_address(routine);
  for (std::size_t index = 0; index < host_routine_count; ++index) {
    if (callable_address(host_routines[index]) == wanted)
      return static_cast<unsigned>(index);
  }
  return std::nullopt;
}

} // namespace uml::cpu::arm64::jit
