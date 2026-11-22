// SPDX-License-Identifier: GPL-2.0-or-later

/* Position-independent A64 translations (cpu/arm64/jit, the form
 * ahead-of-time translation takes): a block compiled for one PC holds no
 * value its PC gives, so the same code is the same words wherever a guest
 * maps the image at a page-aligned slide, and run at another PC it computes
 * what the instructions mean there: ADR, ADRP, BL's link, the branch targets
 * an exit stores and a conditional branch's two exits. An ordinary
 * translation differs, which shows the test sees a PC the code holds. Its
 * host routines come from the chain state's table, so a block that loads,
 * stores and synchronizes code holds no host address either. */

#include "cpu/arm64/cpu_state.hpp"
#include "cpu/arm64/jit/jit_test_api.hpp"
#include "memory/tlb.hpp"
#include "require.hpp"

#include <array>
#include <cstdint>
#include <cstdlib>
#include <cstring>

namespace {

namespace arm64 = uml::cpu::arm64;
namespace jit_test = uml::cpu::arm64::jit::testing;
using uml::testing::require;
using Event = ::uml::cpu::EngineEvent;

constexpr std::uint64_t compiled_at = 0x0000'7f12'3456'1a40ULL;
/* A slide of whole pages, as the guest's ASLR moves an image, and far
 * enough that no immediate reaches. */
constexpr std::uint64_t run_at = compiled_at + 0x0000'0012'3450'0000ULL;

constexpr std::uint32_t adr(unsigned rd, std::int32_t offset) {
  const auto value = static_cast<std::uint32_t>(offset) & 0x1f'ffffU;
  return 0x1000'0000U | ((value & 3U) << 29) | ((value >> 2) << 5) | rd;
}

constexpr std::uint32_t adrp(unsigned rd, std::int32_t pages) {
  const auto value = static_cast<std::uint32_t>(pages) & 0x1f'ffffU;
  return 0x9000'0000U | ((value & 3U) << 29) | ((value >> 2) << 5) | rd;
}

constexpr std::uint32_t bl(std::int32_t offset) {
  return 0x9400'0000U | ((static_cast<std::uint32_t>(offset) >> 2) & 0x3ff'ffffU);
}

constexpr std::uint32_t cbz(unsigned rt, std::int32_t offset) {
  return 0xb400'0000U | (((static_cast<std::uint32_t>(offset) >> 2) & 0x7'ffffU) << 5) | rt;
}

constexpr std::array<std::uint32_t, 3> linking{
    adr(0, 8),         // x0 = pc + 8
    adrp(1, 3),        // x1 = page(pc + 4) + 3 pages
    bl(0x1'2340),      // x30 = pc + 12; pc = pc + 8 + 0x12340
};

constexpr std::array<std::uint32_t, 2> conditional{
    adr(2, -16),       // x2 = pc - 16
    cbz(3, 0x200),     // pc = x3 == 0 ? pc + 4 + 0x200 : pc + 8
};

void theWordsAreTheSameWhereverTheImageLands() {
  for (const auto block : {std::span<const std::uint32_t>{linking},
                           std::span<const std::uint32_t>{conditional}}) {
    const auto here = jit_test::compile_position_independent_block(compiled_at, block);
    const auto there = jit_test::compile_position_independent_block(run_at, block);
    require(!here.words.empty() && here.words == there.words,
            "a position-independent translation differs at another slide");
    /* With UML_JIT_POSITION_INDEPENDENT=1 every translation is. */
    const char *every = std::getenv("UML_JIT_POSITION_INDEPENDENT");
    if (every != nullptr && std::strcmp(every, "1") == 0)
      continue;
    const auto plain_here = jit_test::compile_block(compiled_at, block);
    const auto plain_there = jit_test::compile_block(run_at, block);
    require(plain_here.words != plain_there.words,
            "an ordinary translation was the same at another slide");
  }
}

void theHostRoutinesComeFromTheChainState() {
  constexpr std::array<std::uint32_t, 4> memory{
      0xf940'0020U,  // ldr x0, [x1]
      0xf900'0022U,  // str x2, [x1]
      0xd50b'7520U,  // ic ivau, x0
      0xd65f'03c0U,  // ret
  };
  const auto independent = jit_test::compile_position_independent_block(compiled_at, memory);
  /* The instruction cache maintenance ends the block. */
  require(independent.guest_instructions == 3,
          "the memory block did not reach its code synchronization");
  require(!independent.holds_host_address,
          "a position-independent translation holds a host routine's address");
}

void aBlockComputesWhatItsInstructionsMeanWhereItRuns() {
  arm64::CpuState cpu{};
  ::uml::memory::Tlb tlb{};
  cpu.pc = run_at;
  require(jit_test::run_position_independent_block_on_tlb_for_testing(
              compiled_at, linking, cpu, tlb) == Event::continued,
          "the linking block did not run");
  require(cpu.registers[0] == run_at + 8, "ADR took the PC it was compiled at");
  require(cpu.registers[1] == ((run_at + 4) & ~std::uint64_t{0xfff}) + 3 * 0x1000,
          "ADRP took the page it was compiled at");
  require(cpu.registers[30] == run_at + 12, "BL's link was the PC it was compiled at");
  require(cpu.pc == run_at + 8 + 0x1'2340, "the branch went where it was compiled to");

  for (const bool taken : {true, false}) {
    arm64::CpuState state{};
    state.pc = run_at;
    state.registers[3] = taken ? 0 : 1;
    require(jit_test::run_position_independent_block_on_tlb_for_testing(
                compiled_at, conditional, state, tlb) == Event::continued,
            "the conditional block did not run");
    require(state.registers[2] == run_at - 16, "a negative ADR took its own PC");
    require(state.pc == (taken ? run_at + 4 + 0x200 : run_at + 8),
            "a conditional exit went where it was compiled to");
  }
}

} // namespace

int main() {
  theWordsAreTheSameWhereverTheImageLands();
  theHostRoutinesComeFromTheChainState();
  aBlockComputesWhatItsInstructionsMeanWhereItRuns();
  return 0;
}
