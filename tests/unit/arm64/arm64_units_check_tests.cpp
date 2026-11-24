// SPDX-License-Identifier: GPL-2.0-or-later
/* Lifted units in the gadget executor (cpu/arm64/gadgets/units), with a pack
 * of hand-written blocks over one guest code page:
 * - the lockstep checker finds a unit that computes something else than the
 *   gadgets, reports where and what, and the guest goes on with what the
 *   gadgets computed;
 * - a unit that leaves before its first instruction hands it to the gadgets,
 *   so the executor does not enter it again at the same PC forever. */
#include "arm64_gadget_runtime_test_support.hpp"
#include "jit_test_support.hpp"
#include "runtime_test_route.hpp"
#include "scratch_directory.hpp"

#include "cpu/arm64/gadgets/units/uml_unit_pack.h"

#include <array>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <fstream>
#include <memory>
#include <sstream>
#include <string>
#include <unistd.h>

using uml::emulator::tests::JitBacking;
using uml::emulator::tests::JitMapping;
using uml::emulator::tests::require;
using namespace uml::emulator::tests::gadget_runtime;

namespace {

constexpr unsigned long generation = 1400;
/* `add x2, x2, #1` and `add x3, x3, #1`. */
constexpr std::uint32_t add_x2 = 0x9100'0442U;
constexpr std::uint32_t add_x3 = 0x9100'0463U;
/* Where the second program begins. */
constexpr std::uint32_t stalled_offset = 0x100;

/* The pinned registers a hand-written block leaves alone are in CpuState
 * already, as a lifted block's exit would store them. */
#define LEAVE_PINNED_ALONE() ((void)tlb, (void)budget, (void)X0, (void)X1, (void)X8, \
	(void)X9, (void)X10, (void)X19, (void)X20, (void)X21, (void)X22, (void)X23, \
	(void)X30, (void)SP, (void)aux, (void)X2, (void)X24)

/* Two additions to x2 and a system call, which this unit counts as three
 * additions. */
extern "C" UML_UNIT_CC int wrong_block(UML_UNIT_PARAMS)
{
	LEAVE_PINNED_ALONE();
	c->cpu->x[2] += 3;
	c->retired += 3;
	c->cpu->pc = base + 0xc;
	return UML_UNIT_SYSCALL;
}

/* Leaves before its first instruction, as a block does whose first
 * instruction the lifter leaves to the gadgets. */
extern "C" UML_UNIT_CC int stalled_block(UML_UNIT_PARAMS)
{
	LEAVE_PINNED_ALONE();
	c->cpu->pc = base + stalled_offset;
	return UML_UNIT_CONTINUE;
}

std::array<std::uint8_t, UML_UNIT_PAGE_SIZE> page_bytes{};
const std::array<uml_unit_entry, 2> entries{{
	{0, 0, wrong_block},
	{stalled_offset, 0, stalled_block},
}};
const char *const modules[] = {"test"};
std::array<uml_unit_page, 1> pages{};
uml_unit_pack pack{};

void put_word(JitBacking &backing, std::uint32_t offset, std::uint32_t word)
{
	backing.put32(offset, word);
	std::memcpy(page_bytes.data() + offset, &word, sizeof(word));
}

[[nodiscard]] std::string read_report(const std::string &path)
{
	std::ifstream file{path};
	std::stringstream text;
	text << file.rdbuf();
	return text.str();
}

} // namespace

int main()
{
	const uml::testing::RuntimeTestRoute runtime_route;
	auto report = uml::testing::scratch_template("uml-units-check.XXXXXX");
	const int descriptor = mkstemp(report.data());
	require(descriptor >= 0);
	(void)close(descriptor);
	require(setenv("DARWIN_UML_UNITS_CHECK", report.c_str(), 1) == 0);

	JitBacking backing{1};
	put_word(backing, 0, add_x2);
	put_word(backing, 4, add_x2);
	put_word(backing, 8, system_call);
	put_word(backing, stalled_offset, add_x3);
	put_word(backing, stalled_offset + 4, system_call);
	pages[0].module_offset = 0;
	pages[0].entries = entries.data();
	pages[0].entry_count = static_cast<std::uint32_t>(entries.size());
	pages[0].module = 0;
	uml_unit_page_digest(page_bytes.data(), pages[0].digest);
	pack = {pages.data(), pages.size(), modules, 1, nullptr, 0, 1};
	uml_unit_register_pack(&pack);
	const JitMapping mapping{generation, code_base, backing, 1};
	const auto vcpu = std::make_unique<Vcpu>();

	/* The checker runs the unit, then the gadgets, and keeps theirs. */
	auto &cpu = vcpu->cpu;
	cpu = {};
	cpu.tbi_enabled = true;
	cpu.pc = code_base;
	cpu.registers[2] = 10;
	auto outcome = run_once(vcpu->executor, vcpu->memory, generation, cpu);
	require(outcome.event == EngineEvent::system_call);
	require(outcome.executed == 3);
	require(cpu.registers[2] == 12);
	require(cpu.pc == code_base + 0xc);
	const auto text = read_report(report);
	std::printf("%s", text.c_str());
	require(text.find("unit entry test+0 ") != std::string::npos);
	require(text.find("x2: unit 0xd, gadgets 0xc") != std::string::npos);

	/* The stalled unit's instruction runs on the gadgets. */
	cpu = {};
	cpu.tbi_enabled = true;
	cpu.pc = code_base + stalled_offset;
	cpu.registers[3] = 5;
	outcome = run_once(vcpu->executor, vcpu->memory, generation, cpu);
	require(outcome.event == EngineEvent::system_call);
	require(outcome.executed == 2);
	require(cpu.registers[3] == 6);
	(void)unlink(report.c_str());
	return 0;
}
