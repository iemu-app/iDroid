// SPDX-License-Identifier: GPL-2.0-or-later

/* Table links (cpu/arm64/jit), the form an ahead-of-time pack links with:
 * with UML_JIT_TABLE_LINKS=1 every A64 translation is position independent
 * and leaves through the executor's link targets instead of a literal link
 * record. Once each block of a direct chain and the target of a register
 * branch has run, one run goes through all of them; the same PCs of another
 * address space, which hold other code, run that code, as an entry trained
 * in one link context never matches in another, and both keep their links. */

#include "jit_test_support.hpp"
#include "runtime_test_route.hpp"
#include "cpu/arm64/jit/jit_executor.hpp"

#include <cstddef>
#include <cstdint>
#include <cstdlib>

using namespace uml::emulator::tests;

namespace {

namespace arm64 = uml::cpu::arm64;
using uml::cpu::arm64::JitExecutor;
using uml::memory::StaticGuestMemory;
using Event = ::uml::cpu::EngineEvent;

constexpr std::uint32_t system_call = 0xd400'0001U;

[[nodiscard]] constexpr std::uint32_t add_x0(unsigned immediate) noexcept {
  return 0x9100'0000U | ((immediate & 0xfffU) << 10);
}

[[nodiscard]] constexpr std::uint32_t branch(std::uint64_t source,
                                             std::uint64_t target) noexcept {
  const auto displacement = (static_cast<std::int64_t>(target) -
                             static_cast<std::int64_t>(source)) /
                            4;
  return 0x1400'0000U |
         (static_cast<std::uint32_t>(displacement) & 0x03ff'ffffU);
}

struct Run final {
  Event event{};
  std::size_t executed{};
};

[[nodiscard]] Run run_block(JitExecutor &executor, StaticGuestMemory &memory,
                            unsigned long generation, arm64::CpuState &cpu) {
  std::size_t executed = 0;
  const auto event = executor.run_block(cpu, memory, generation, executed);
  return {event, executed};
}

constexpr std::uint64_t base = 0xe4'0000;
constexpr std::size_t links = 3;

/* links blocks of `add x0, x0, #step; b next`, 16 bytes apart, then SVC. */
void put_chain(JitBacking &backing, unsigned step) {
  for (std::size_t index = 0; index < links; ++index) {
    const auto pc = base + index * 16U;
    backing.put32(index * 16U, add_x0(step));
    backing.put32(index * 16U + 4U, branch(pc + 4U, pc + 16U));
  }
  backing.put32(links * 16U, system_call);
}

/* Runs every block of the chain once from the last, so each is translated
 * and trained before its predecessor runs. */
void warm(JitExecutor &executor, StaticGuestMemory &memory,
          unsigned long generation, arm64::CpuState &cpu) {
  for (std::size_t index = links + 1; index-- > 0;) {
    cpu.pc = base + index * 16U;
    require(run_block(executor, memory, generation, cpu).event ==
                Event::system_call,
            "a block of the chain did not reach its system call");
  }
}

void aDirectChainRunsThroughItsTable() {
  constexpr unsigned long generation = 8401;
  JitBacking backing{1};
  put_chain(backing, 1);
  JitMapping mapping{generation, base, backing, 1};
  JitExecutor executor;
  StaticGuestMemory memory;
  arm64::CpuState cpu{};
  cpu.pc = base;
  require(executor.begin_execution(generation, cpu.pc));
  warm(executor, memory, generation, cpu);
  cpu.pc = base;
  cpu.registers[0] = 0;
  const auto run = run_block(executor, memory, generation, cpu);
  require(run.event == Event::system_call &&
              run.executed == links * 2U + 1U,
          "the chain returned to the executor between its blocks");
  require(cpu.registers[0] == links, "the chain did not run every block");
  executor.end_execution();
}

void aRegisterBranchRunsThroughItsTable() {
  constexpr unsigned long generation = 8402;
  JitBacking backing{1};
  backing.put32(0, add_x0(1));
  backing.put32(4, 0xd61f'00a0U); // br x5
  backing.put32(0x40, add_x0(2));
  backing.put32(0x44, system_call);
  JitMapping mapping{generation, base, backing, 1};
  JitExecutor executor;
  StaticGuestMemory memory;
  arm64::CpuState cpu{};
  cpu.pc = base + 0x40;
  require(executor.begin_execution(generation, cpu.pc));
  require(run_block(executor, memory, generation, cpu).event ==
              Event::system_call,
          "the branch target did not reach its system call");
  cpu.pc = base;
  cpu.registers[0] = 0;
  cpu.registers[5] = base + 0x40;
  const auto run = run_block(executor, memory, generation, cpu);
  require(run.event == Event::system_call && run.executed == 4,
          "the register branch returned to the executor");
  require(cpu.registers[0] == 3, "the register branch skipped its target");
  executor.end_execution();
}

void anotherAddressSpaceRunsItsOwnCode() {
  constexpr unsigned long first = 8403;
  constexpr unsigned long second = 8404;
  JitBacking one{1};
  JitBacking other{1};
  put_chain(one, 1);
  put_chain(other, 5);
  JitMapping one_mapping{first, base, one, 1};
  JitMapping other_mapping{second, base, other, 1};
  JitExecutor executor;
  StaticGuestMemory memory;
  arm64::CpuState cpu{};
  cpu.pc = base;
  require(executor.begin_execution(first, cpu.pc));
  warm(executor, memory, first, cpu);
  executor.end_execution();
  require(executor.begin_execution(second, cpu.pc));
  for (int pass = 0; pass < 2; ++pass) {
    cpu.pc = base;
    cpu.registers[0] = 0;
    /* Before its own blocks run, the first one's exit finds only the
     * first address space's entries and returns. */
    const auto run = run_block(executor, memory, second, cpu);
    require(run.event == (pass == 0 ? Event::continued : Event::system_call),
            "the other address space's chain ended wrongly");
    require(cpu.registers[0] == (pass == 0 ? 5U : links * 5U),
            "a link reached the code of another address space");
    if (pass == 0)
      warm(executor, memory, second, cpu);
  }
  executor.end_execution();
  /* Each context's entries have their own places, so the first address
   * space's chain still runs whole, through its own blocks. */
  require(executor.begin_execution(first, cpu.pc));
  cpu.pc = base;
  cpu.registers[0] = 0;
  const auto back = run_block(executor, memory, first, cpu);
  require(back.event == Event::system_call &&
              back.executed == links * 2U + 1U && cpu.registers[0] == links,
          "the first address space ran the other's code or lost its links");
  executor.end_execution();
}

} // namespace

int main() {
  /* Before the first translation reads it. */
  setenv("UML_JIT_TABLE_LINKS", "1", 1);
  const uml::testing::RuntimeTestRoute runtime_route;
  require(jit_available() == 1);
  aDirectChainRunsThroughItsTable();
  aRegisterBranchRunsThroughItsTable();
  anotherAddressSpaceRunsItsOwnCode();
  return 0;
}
