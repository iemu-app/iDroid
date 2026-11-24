// SPDX-License-Identifier: GPL-2.0-or-later
// The units differential test: units_guest_functions.cpp built for the guest,
// lifted by lift_a64.py and linked here as a unit pack, against the same
// source built natively. The pack runs on a flat guest memory of its own
// through the slow paths this file defines (and the asm stubs over them), as
// the gadget executor's TLB would serve it; every function must return to its
// return address with what the native build returns, leave the stack pointer
// and the callee-saved registers as they were, and write the same bytes.
#include "cpu/arm64/gadgets/units/uml_unit_pack.h"

#include <algorithm>
#include <array>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <fstream>
#include <iterator>
#include <memory>
#include <string_view>
#include <vector>

#define F extern "C"
F uint64_t f_arith(uint64_t, uint64_t, uint64_t);
F uint32_t f_arith32(uint32_t, uint32_t, uint32_t);
F int64_t f_div(int64_t, int64_t);
F uint64_t f_udiv(uint64_t, uint64_t);
F int32_t f_div32(int32_t, int32_t);
F uint64_t f_mulh(uint64_t, uint64_t);
F int64_t f_widen(int32_t, int32_t, int64_t);
F uint64_t f_bits(uint64_t);
F uint32_t f_bits32(uint32_t);
F int64_t f_sext(int64_t);
F uint64_t f_field(uint64_t, uint64_t);
F uint64_t f_bfi(uint64_t, uint64_t);
F int f_cmp(int64_t, int64_t);
F int64_t f_select(int64_t, int64_t, int64_t);
F uint64_t f_ccmp(uint64_t, uint64_t, uint64_t);
F uint64_t f_carry(uint64_t, uint64_t, uint64_t, uint64_t);
F uint64_t f_rot(uint64_t, unsigned);
F uint32_t f_rot32(uint32_t, unsigned);
F uint64_t f_loop(uint64_t);
F uint64_t f_sum8(const uint8_t *, size_t);
F int64_t f_sum16(const int16_t *, size_t);
F uint64_t f_sum32(const uint32_t *, const int32_t *, size_t);
F void f_copy(uint64_t *, const uint64_t *, size_t);
F void f_bytes(uint8_t *, const uint8_t *, size_t);
F uint64_t f_index(const uint64_t *, const uint32_t *, size_t);
F uint64_t f_switch(uint64_t);
F uint64_t f_calls(uint64_t, uint64_t);
F uint64_t f_fib(uint64_t);
F uint64_t f_stack(uint64_t, uint64_t);
F uint64_t f_struct(const uint8_t *);
F int f_strlen(const char *);
F uint64_t f_mix(uint64_t, uint64_t);
F void f_dcopy(double *, const double *, size_t);
F void f_fcopy(float *, const float *, size_t);
F void f_qcopy(uint8_t *, const uint8_t *, size_t);
F uint64_t f_ordered(uint64_t *, uint32_t *, uint64_t);
F uint64_t f_fmath(uint64_t, uint64_t);
F uint32_t f_fmath32(uint32_t, uint32_t);
F int64_t f_fconv(int64_t, uint64_t);
F int f_fcmp(uint64_t, uint64_t);
F uint64_t f_fsel(uint64_t, uint64_t, uint64_t);
F uint64_t f_neon(const uint8_t *, size_t);
F void f_fma4(float *, const float *, const float *, size_t);
F uint64_t f_tbl(const uint8_t *, uint64_t);
F uint64_t f_jump(uint64_t);
F uint64_t f_callptr(uint64_t, uint64_t);
F uint64_t f_atomic(uint64_t *, uint32_t *, uint8_t *, uint64_t);
F uint64_t f_lse(uint64_t *, uint32_t *, uint8_t *, uint16_t *, uint64_t, uint64_t);
F uint64_t f_crc(uint64_t, uint64_t);
F uint64_t f_flags_through(uint64_t, uint64_t, uint64_t);
F uint64_t f_vstruct(uint8_t *, const uint8_t *, uint64_t);
#undef F

namespace {

constexpr uint64_t guest_base = 0x00007a0000000000ULL;
constexpr uint64_t guest_size = 16ULL << 20;
constexpr uint64_t module_base = 0x00007f3400000000ULL;
constexpr uint64_t return_address = 0x00007f99dead0000ULL;
constexpr uint64_t stack_top = guest_base + guest_size - 0x100;

const uml_unit_pack *registered{};
/* The unit running, for the asm stubs' slow paths. */
uml_unit_context *current{};
uint8_t *memory_bytes{};
/* The guest ELF's loadable segments at module_base, which its code reads
 * (jump tables, literals). */
std::vector<uint8_t> module_image;
std::array<uml_unit_tlb_entry, UML_UNIT_TLB_MASK + 1> tlb{};
int failures = 0;
int checks = 0;

[[nodiscard]] bool fill(uint64_t address)
{
	auto &entry = tlb[(address >> UML_UNIT_PAGE_SHIFT) & UML_UNIT_TLB_MASK];
	if (address >= module_base && address < module_base + module_image.size()) {
		entry.read_page = address >> UML_UNIT_PAGE_SHIFT;
		entry.read_delta = reinterpret_cast<uintptr_t>(module_image.data()) - module_base;
		return true;
	}
	if (address < guest_base || address >= guest_base + guest_size)
		return false;
	entry.read_page = entry.write_page = address >> UML_UNIT_PAGE_SHIFT;
	entry.read_delta = entry.write_delta =
		reinterpret_cast<uintptr_t>(memory_bytes) - guest_base;
	return true;
}

/* Lays the ELF's PT_LOAD segments out at their virtual addresses. */
[[nodiscard]] bool load_module(const char *path)
{
	std::ifstream file(path, std::ios::binary);
	const std::vector<uint8_t> elf{std::istreambuf_iterator<char>(file), {}};
	if (elf.size() < 64)
		return false;
	uint64_t phoff = 0;
	uint16_t phentsize = 0, phnum = 0;
	std::memcpy(&phoff, &elf[0x20], 8);
	std::memcpy(&phentsize, &elf[0x36], 2);
	std::memcpy(&phnum, &elf[0x38], 2);
	for (uint16_t i = 0; i < phnum; ++i) {
		const auto *header = &elf[phoff + uint64_t{i} * phentsize];
		uint32_t type = 0;
		uint64_t offset = 0, vaddr = 0, filesz = 0, memsz = 0;
		std::memcpy(&type, header, 4);
		std::memcpy(&offset, header + 8, 8);
		std::memcpy(&vaddr, header + 16, 8);
		std::memcpy(&filesz, header + 32, 8);
		std::memcpy(&memsz, header + 40, 8);
		if (type != 1)
			continue;
		if (module_image.size() < vaddr + memsz)
			module_image.resize(vaddr + memsz);
		std::memcpy(module_image.data() + vaddr, elf.data() + offset, filesz);
	}
	module_image.resize((module_image.size() + UML_UNIT_PAGE_SIZE - 1) & ~uint64_t{UML_UNIT_PAGE_SIZE - 1});
	return !module_image.empty();
}

[[nodiscard]] uint8_t *host(uint64_t offset)
{
	return memory_bytes + offset;
}

[[nodiscard]] uint64_t guest(uint64_t offset)
{
	return guest_base + offset;
}

[[nodiscard]] uml_unit_block block_at(uint64_t offset)
{
	for (size_t i = 0; i < registered->page_count; ++i) {
		const auto &page = registered->pages[i];
		if (offset < page.module_offset ||
		    offset >= page.module_offset + UML_UNIT_PAGE_SIZE)
			continue;
		for (uint32_t e = 0; e < page.entry_count; ++e)
			if (page.module_offset + page.entries[e].offset == offset)
				return page.entries[e].block;
	}
	return nullptr;
}

/* How a lifted function left: its status, where, and whether the stack
 * pointer and the callee-saved registers are as it found them. */
struct Run {
	int result;
	uint64_t pc;
	bool preserved;
	uint64_t x0;
};

Run run_lifted(std::string_view name, uint64_t a0, uint64_t a1 = 0,
	uint64_t a2 = 0, uint64_t a3 = 0, uint64_t a4 = 0, uint64_t a5 = 0)
{
	const uml_unit_symbol *symbol = nullptr;
	for (size_t i = 0; i < registered->symbol_count; ++i)
		if (name == registered->symbols[i].name)
			symbol = &registered->symbols[i];
	if (std::getenv("UNITS_TRACE") != nullptr)
		std::printf("%.*s\n", static_cast<int>(name.size()), name.data());
	const auto block = symbol != nullptr ? block_at(symbol->offset) : nullptr;
	if (block == nullptr) {
		std::printf("FAIL: the pack has no block for %.*s\n",
			static_cast<int>(name.size()), name.data());
		std::exit(1);
	}
	auto cpu = std::make_unique<uml_unit_cpu>();
	for (int i = 0; i < 31; ++i)
		cpu->x[i] = 0x1111111111111111ULL * static_cast<uint64_t>(i % 15 + 1) +
			static_cast<uint64_t>(i);
	std::array<uint64_t, 11> saved{};
	for (int i = 19; i <= 29; ++i)
		saved[static_cast<size_t>(i - 19)] = cpu->x[i];
	cpu->x[0] = a0;
	cpu->x[1] = a1;
	cpu->x[2] = a2;
	cpu->x[3] = a3;
	cpu->x[4] = a4;
	cpu->x[5] = a5;
	cpu->x[30] = return_address;
	cpu->sp = stack_top;
	cpu->pc = module_base + symbol->offset;
	cpu->fp_loaded = 1;
	static std::array<uml_unit_target, UML_UNIT_TARGETS> targets{};
	uml_unit_context context{.cpu = cpu.get(), .tlb = tlb.data(), .retired = 0,
		.budget = 0, .tlb_object = nullptr, .targets = targets.data(),
		.runtime = nullptr, .shadow = nullptr};
	current = &context;
	/* The return address has no block: the unit leaves there. */
	const int result = uml_unit_enter(block, &context, module_base, int64_t{1} << 40);
	bool preserved = cpu->sp == stack_top;
	for (int i = 19; i <= 29; ++i)
		preserved = preserved && cpu->x[i] == saved[static_cast<size_t>(i - 19)];
	return {result, cpu->pc, preserved, cpu->x[0]};
}

uint64_t lifted(std::string_view name, uint64_t a0, uint64_t a1 = 0,
	uint64_t a2 = 0, uint64_t a3 = 0, uint64_t a4 = 0, uint64_t a5 = 0)
{
	const Run run = run_lifted(name, a0, a1, a2, a3, a4, a5);
	if (run.result != UML_UNIT_CONTINUE || run.pc != return_address || !run.preserved) {
		++failures;
		std::printf("FAIL: %.*s left with %d at %#llx, %s\n",
			static_cast<int>(name.size()), name.data(), run.result,
			static_cast<unsigned long long>(run.pc - module_base),
			run.preserved ? "registers kept" : "registers changed");
	}
	return run.x0;
}

/* The guest stack's pages, which the streams' own accesses would have
 * filled; a block's stack window needs them in the TLB. */
void stack_pages(bool present)
{
	for (uint64_t page = stack_top - 0x10000; page <= stack_top; page += UML_UNIT_PAGE_SIZE) {
		auto &entry = tlb[(page >> UML_UNIT_PAGE_SHIFT) & UML_UNIT_TLB_MASK];
		entry.read_page = entry.write_page = ~0ULL;
		if (present && !fill(page))
			std::abort();
	}
}

uint64_t random_value()
{
	static uint64_t state = 0x9e3779b97f4a7c15ULL;
	state ^= state << 13;
	state ^= state >> 7;
	state ^= state << 17;
	static constexpr std::array<uint64_t, 14> special{0, 1, ~0ULL,
		0x8000000000000000ULL, 0x7fffffffffffffffULL, 0x80000000ULL,
		0x7fffffffULL, 0xffffffffULL, 2, 3, 64, 63, 31, 32};
	if ((state & 7U) == 0)
		return special[(state >> 8) % special.size()];
	if ((state & 7U) == 1)
		return state & 0xffU;
	return state;
}

void check(const char *name, uint64_t native, uint64_t guest_value)
{
	++checks;
	if (native == guest_value)
		return;
	if (++failures < 40)
		std::printf("FAIL: %s native %#llx lifted %#llx\n", name,
			static_cast<unsigned long long>(native),
			static_cast<unsigned long long>(guest_value));
}

/* Runs a writer natively on a copy of its destination, then lifted, and
 * compares what each wrote. */
template<typename Native, typename Guest>
void check_writer(const char *name, uint64_t destination, Native native, Guest guest_run)
{
	std::vector<uint8_t> before(host(destination), host(destination) + 4096);
	native();
	std::vector<uint8_t> native_out(host(destination), host(destination) + 4096);
	std::memcpy(host(destination), before.data(), before.size());
	guest_run();
	check(name, 0, std::memcmp(native_out.data(), host(destination), 4096) != 0);
}

} // namespace

extern "C" void uml_unit_register_pack(const uml_unit_pack *pack)
{
	registered = pack;
}

/* The test's register file is never deferred, and its FP environment is the
 * host's default, which is the guest's. */
extern "C" UML_UNIT_SLOW void uml_unit_access_fp(uml_unit_context *c)
{
	c->cpu->fp_loaded = 1;
}

extern "C" UML_UNIT_SLOW void uml_unit_activate_fp(uml_unit_context *c)
{
	c->cpu->fp_active = 1;
}

/* The exclusive monitor's slow paths on the test's flat memory. */
extern "C" UML_UNIT_SLOW uint64_t uml_unit_exclusive_load_address(uml_unit_context *, uint64_t address)
{
	if (!fill(address))
		return 0;
	return address + tlb[(address >> UML_UNIT_PAGE_SHIFT) & UML_UNIT_TLB_MASK].read_delta;
}

extern "C" UML_UNIT_SLOW uint64_t uml_unit_store_address(uml_unit_context *, uint64_t address)
{
	if (address < guest_base || !fill(address))
		return 0;
	return address + tlb[(address >> UML_UNIT_PAGE_SHIFT) & UML_UNIT_TLB_MASK].write_delta;
}

extern "C" UML_UNIT_SLOW uint32_t uml_unit_exclusive_complete(uml_unit_context *c, uint64_t host,
	uint64_t value, unsigned size, int)
{
	if ((c->cpu->exclusive_key & ~(uint64_t{1} << 63)) != host)
		return 1;
	const uint64_t expected = c->cpu->exclusive_value;
	switch (size) {
	case 1: {
		auto e = static_cast<uint8_t>(expected);
		return __atomic_compare_exchange_n(reinterpret_cast<uint8_t *>(host), &e,
			static_cast<uint8_t>(value), false, __ATOMIC_SEQ_CST, __ATOMIC_SEQ_CST) ? 0 : 1;
	}
	case 4: {
		auto e = static_cast<uint32_t>(expected);
		return __atomic_compare_exchange_n(reinterpret_cast<uint32_t *>(host), &e,
			static_cast<uint32_t>(value), false, __ATOMIC_SEQ_CST, __ATOMIC_SEQ_CST) ? 0 : 1;
	}
	default: {
		auto e = expected;
		return __atomic_compare_exchange_n(reinterpret_cast<uint64_t *>(host), &e,
			value, false, __ATOMIC_SEQ_CST, __ATOMIC_SEQ_CST) ? 0 : 1;
	}
	}
}

extern "C" UML_UNIT_SLOW int uml_unit_load(uml_unit_context *, uint64_t address, unsigned size, void *out)
{
	for (unsigned i = 0; i < size; ++i) {
		if (!fill(address + i))
			return 0;
		const auto &entry = tlb[((address + i) >> UML_UNIT_PAGE_SHIFT) & UML_UNIT_TLB_MASK];
		static_cast<uint8_t *>(out)[i] =
			*reinterpret_cast<const uint8_t *>(address + i + entry.read_delta);
	}
	return 1;
}

extern "C" UML_UNIT_SLOW int uml_unit_store(uml_unit_context *, uint64_t address, unsigned size, const void *in)
{
	for (unsigned i = 0; i < size; ++i) {
		if (address + i < guest_base || !fill(address + i))
			return 0;
		memory_bytes[address + i - guest_base] = static_cast<const uint8_t *>(in)[i];
	}
	return 1;
}

/* The C side of the asm stubs (unit_stubs.S). */
extern "C" uml_unit_loaded uml_unit_slow_load(uint64_t address, unsigned size)
{
	uint64_t value = 0;
	const int ok = uml_unit_load(current, address, size, &value);
	return {value, static_cast<uint64_t>(ok)};
}

extern "C" int uml_unit_slow_store(uint64_t address, unsigned size, uint64_t value)
{
	return uml_unit_store(current, address, size, &value);
}

extern "C" int uml_unit_slow_load_bytes(uint64_t address, unsigned size, void *bytes)
{
	return uml_unit_load(current, address, size, bytes);
}

extern "C" int uml_unit_slow_store_bytes(uint64_t address, unsigned size, const void *bytes)
{
	return uml_unit_store(current, address, size, bytes);
}

/* Indirect targets: every block the pack holds, at the module's base. */
extern "C" uml_unit_found uml_unit_slow_find_target(uint64_t pc)
{
	auto &target = current->targets[(pc >> 2) & (UML_UNIT_TARGETS - 1)];
	target.pc = pc;
	target.block = pc >= module_base ? block_at(pc - module_base) : nullptr;
	target.base = module_base;
	return {target.block, target.base};
}

int main(int argc, char **argv)
{
	/* A crash in lifted code still shows every failure before it. */
	std::setvbuf(stdout, nullptr, _IONBF, 0);
	if (argc != 2 || !load_module(argv[1])) {
		std::printf("FAIL: usage: %s GUEST_ELF\n", argv[0]);
		return 1;
	}
	if (registered == nullptr) {
		std::printf("FAIL: no unit pack registered\n");
		return 1;
	}
	auto storage = std::make_unique<uint8_t[]>(guest_size);
	memory_bytes = storage.get();
	for (uint64_t i = 0; i < guest_size; ++i)
		memory_bytes[i] = static_cast<uint8_t>((i * 2654435761U) >> 11);
	for (auto &entry : tlb)
		entry.read_page = entry.write_page = ~0ULL;
	stack_pages(true);
	for (int iteration = 0; iteration < 2000; ++iteration) {
		const uint64_t a = random_value(), b = random_value(),
			       c = random_value(), d = random_value();
		check("arith", f_arith(a, b, c), lifted("f_arith", a, b, c));
		check("arith32", f_arith32(static_cast<uint32_t>(a), static_cast<uint32_t>(b),
			static_cast<uint32_t>(c)), static_cast<uint32_t>(lifted("f_arith32", a, b, c)));
		check("div", static_cast<uint64_t>(f_div(static_cast<int64_t>(a), static_cast<int64_t>(b))),
			lifted("f_div", a, b));
		check("udiv", f_udiv(a, b), lifted("f_udiv", a, b));
		if (!(static_cast<int32_t>(a) == INT32_MIN && static_cast<int32_t>(b) == -1))
			check("div32", static_cast<uint32_t>(f_div32(static_cast<int32_t>(a), static_cast<int32_t>(b))),
				static_cast<uint32_t>(lifted("f_div32", a, b)));
		check("mulh", f_mulh(a, b), lifted("f_mulh", a, b));
		check("widen", static_cast<uint64_t>(f_widen(static_cast<int32_t>(a), static_cast<int32_t>(b),
			static_cast<int64_t>(c))), lifted("f_widen", a, b, c));
		check("bits", f_bits(a), lifted("f_bits", a));
		check("bits32", f_bits32(static_cast<uint32_t>(a)), static_cast<uint32_t>(lifted("f_bits32", a)));
		check("sext", static_cast<uint64_t>(f_sext(static_cast<int64_t>(a))), lifted("f_sext", a));
		check("field", f_field(a, b), lifted("f_field", a, b));
		check("bfi", f_bfi(a, b), lifted("f_bfi", a, b));
		check("cmp", static_cast<uint32_t>(f_cmp(static_cast<int64_t>(a), static_cast<int64_t>(b))),
			static_cast<uint32_t>(lifted("f_cmp", a, b)));
		check("select", static_cast<uint64_t>(f_select(static_cast<int64_t>(a), static_cast<int64_t>(b),
			static_cast<int64_t>(c))), lifted("f_select", a, b, c));
		check("ccmp", f_ccmp(a, b, c), lifted("f_ccmp", a, b, c));
		check("carry", f_carry(a, b, c, d), lifted("f_carry", a, b, c, d));
		check("rot", f_rot(a, static_cast<unsigned>(b)), lifted("f_rot", a, b));
		check("rot32", f_rot32(static_cast<uint32_t>(a), static_cast<unsigned>(b)),
			static_cast<uint32_t>(lifted("f_rot32", a, b)));
		check("switch", f_switch(a), lifted("f_switch", a));
		check("jump", f_jump(a), lifted("f_jump", a));
		check("callptr", f_callptr(a, b), lifted("f_callptr", a, b));
		check("calls", f_calls(a, b), lifted("f_calls", a, b));
		check("mix", f_mix(a, b), lifted("f_mix", a, b));
		check("stack", f_stack(a, b), lifted("f_stack", a, b));
		const uint64_t n = (c & 255U) + 1, o = (d & 0xffffU) * 8 + 0x100000;
		check("loop", f_loop(n), lifted("f_loop", n));
		check("sum8", f_sum8(host(o + 3), n), lifted("f_sum8", guest(o + 3), n));
		check("sum16", static_cast<uint64_t>(f_sum16(reinterpret_cast<const int16_t *>(host(o + 2)), n)),
			lifted("f_sum16", guest(o + 2), n));
		check("sum32", f_sum32(reinterpret_cast<const uint32_t *>(host(o)),
			reinterpret_cast<const int32_t *>(host(o + 4096 - 4)), n),
			lifted("f_sum32", guest(o), guest(o + 4096 - 4), n));
		check("index", f_index(reinterpret_cast<const uint64_t *>(host(o)),
			reinterpret_cast<const uint32_t *>(host(o + 1024)), n),
			lifted("f_index", guest(o), guest(o + 1024), n));
		check("struct", f_struct(host(o + 5)), lifted("f_struct", guest(o + 5)));
		host(o + 4000 + (a & 1023U))[0] = 0;
		check("strlen", static_cast<uint32_t>(f_strlen(reinterpret_cast<const char *>(host(o + 4000)))),
			static_cast<uint32_t>(lifted("f_strlen", guest(o + 4000))));
		const uint64_t w = 0x800000 + (a & 0xfffU) * 8, pairs = (n & ~1ULL) + 2;
		check_writer("copy", w,
			[&] { f_copy(reinterpret_cast<uint64_t *>(host(w)), reinterpret_cast<const uint64_t *>(host(o)), pairs); },
			[&] { lifted("f_copy", guest(w), guest(o), pairs); });
		check_writer("dcopy", w,
			[&] { f_dcopy(reinterpret_cast<double *>(host(w)), reinterpret_cast<const double *>(host(o)), n & 63U); },
			[&] { lifted("f_dcopy", guest(w), guest(o), n & 63U); });
		check_writer("fcopy", w + 4,
			[&] { f_fcopy(reinterpret_cast<float *>(host(w + 4)), reinterpret_cast<const float *>(host(o + 4)), n & 127U); },
			[&] { lifted("f_fcopy", guest(w + 4), guest(o + 4), n & 127U); });
		check_writer("qcopy", w + 1,
			[&] { f_qcopy(host(w + 1), host(o + 3), n & 63U); },
			[&] { lifted("f_qcopy", guest(w + 1), guest(o + 3), n & 63U); });
		{
			const uint64_t p = 0x900000 + (b & 0xffU) * 8, q = 0x900800 + (c & 0xffU) * 4;
			std::vector<uint8_t> before(host(0x900000), host(0x900000) + 4096);
			const uint64_t native = f_ordered(reinterpret_cast<uint64_t *>(host(p)),
				reinterpret_cast<uint32_t *>(host(q)), d);
			std::vector<uint8_t> after(host(0x900000), host(0x900000) + 4096);
			std::memcpy(host(0x900000), before.data(), before.size());
			check("ordered", native, lifted("f_ordered", guest(p), guest(q), d));
			check("ordered memory", 0, std::memcmp(after.data(), host(0x900000), 4096) != 0);
		}
		{
			const uint64_t p = 0x900000 + (a & 0xffU) * 8, q = 0x900800 + (b & 0xffU) * 4,
				       r = 0x900c00 + (c & 0xffU);
			if ((c & 3U) == 0)
				host(r)[0] = static_cast<uint8_t>(*reinterpret_cast<uint64_t *>(host(p)));
			std::vector<uint8_t> before(host(0x900000), host(0x900000) + 4096);
			const uint64_t native = f_atomic(reinterpret_cast<uint64_t *>(host(p)),
				reinterpret_cast<uint32_t *>(host(q)), host(r), d);
			std::vector<uint8_t> after(host(0x900000), host(0x900000) + 4096);
			std::memcpy(host(0x900000), before.data(), before.size());
			check("atomic", native, lifted("f_atomic", guest(p), guest(q), guest(r), d));
			check("atomic memory", 0, std::memcmp(after.data(), host(0x900000), 4096) != 0);
		}
		const uint64_t fa = random_value() >> (a & 3U), fb = random_value() >> (b & 3U);
		check("fmath", f_fmath(fa, fb), lifted("f_fmath", fa, fb));
		check("fmath32", f_fmath32(static_cast<uint32_t>(fa), static_cast<uint32_t>(fb)),
			static_cast<uint32_t>(lifted("f_fmath32", fa, fb)));
		const int64_t ci = static_cast<int64_t>(a) >> (b & 31U);
		check("fconv", static_cast<uint64_t>(f_fconv(ci, b)), lifted("f_fconv", static_cast<uint64_t>(ci), b));
		check("fcmp", static_cast<uint32_t>(f_fcmp(fa, fb)), static_cast<uint32_t>(lifted("f_fcmp", fa, fb)));
		check("fcmp equal", static_cast<uint32_t>(f_fcmp(fa, fa)), static_cast<uint32_t>(lifted("f_fcmp", fa, fa)));
		check("fsel", f_fsel(fa, fb, c), lifted("f_fsel", fa, fb, c));
		check("neon", f_neon(host(o + 7), n & 63U), lifted("f_neon", guest(o + 7), n & 63U));
		check("tbl", f_tbl(host(o + 9), a), lifted("f_tbl", guest(o + 9), a));
		check("crc", f_crc(a, b), lifted("f_crc", a, b));
		check("flags through", f_flags_through(a, b, c), lifted("f_flags_through", a, b, c));
		{
			uint64_t native = 0, guest_value = 0;
			check_writer("vstruct", w + 16,
				[&] { native = f_vstruct(host(w + 16), host(o + 5), n & 15U); },
				[&] { guest_value = lifted("f_vstruct", guest(w + 16), guest(o + 5), n & 15U); });
			check("vstruct offsets", native, guest_value);
		}
		check_writer("fma4", w + 8,
			[&] { f_fma4(reinterpret_cast<float *>(host(w + 8)), reinterpret_cast<const float *>(host(o)),
				reinterpret_cast<const float *>(host(o + 2048)), n & 31U); },
			[&] { lifted("f_fma4", guest(w + 8), guest(o), guest(o + 2048), n & 31U); });
		{
			const uint64_t p = 0x900000 + (a & 0xffU) * 8, q = 0x900800 + (b & 0xffU) * 4,
				       r = 0x900c00 + (c & 0xffU), h = 0x900e00 + (d & 0x7fU) * 2;
			/* Half the time CAS finds what it expects. */
			const uint64_t expected = (d & 1U) ? *reinterpret_cast<uint64_t *>(host(p)) : c;
			if ((d & 2U) != 0U)
				host(r)[0] = static_cast<uint8_t>(c);
			std::vector<uint8_t> before(host(0x900000), host(0x900000) + 4096);
			const uint64_t native = f_lse(reinterpret_cast<uint64_t *>(host(p)),
				reinterpret_cast<uint32_t *>(host(q)), host(r),
				reinterpret_cast<uint16_t *>(host(h)), a, expected);
			std::vector<uint8_t> after(host(0x900000), host(0x900000) + 4096);
			std::memcpy(host(0x900000), before.data(), before.size());
			const uint64_t guest_value = lifted("f_lse", guest(p), guest(q), guest(r),
				guest(h), a, expected);
			check("lse", native, guest_value);
			check("lse memory", 0, std::memcmp(after.data(), host(0x900000), 4096) != 0);
		}
		check_writer("bytes", w + 3,
			[&] { f_bytes(host(w + 3), host(o + 1), n); },
			[&] { lifted("f_bytes", guest(w + 3), guest(o + 1), n); });
	}
	for (uint64_t n = 0; n < 20; ++n)
		check("fib", f_fib(n), lifted("f_fib", n));
	/* A block whose stack window the TLB lacks leaves before its first
	 * instruction, having written nothing, for the streams to run. */
	{
		stack_pages(false);
		const uint64_t low = stack_top - guest_base - 0x1000;
		std::vector<uint8_t> before(host(low), host(low) + 0x1100);
		const Run run = run_lifted("f_stack", 3, 5);
		const uml_unit_symbol *symbol = nullptr;
		for (size_t i = 0; i < registered->symbol_count; ++i)
			if (std::string_view{registered->symbols[i].name} == "f_stack")
				symbol = &registered->symbols[i];
		check("stack window leave", 0, run.result != UML_UNIT_CONTINUE || symbol == nullptr ||
			run.pc != module_base + symbol->offset || !run.preserved);
		check("stack window leave memory", 0,
			std::memcmp(before.data(), host(low), before.size()) != 0);
		stack_pages(true);
		check("stack window", f_stack(3, 5), lifted("f_stack", 3, 5));
	}
	/* The block after `b 1f` begins with UDF, which the lifter leaves to the
	 * streams: the function is an entry, that block is not. */
	bool streams_leader = false;
	for (size_t i = 0; i < registered->symbol_count; ++i) {
		if (std::string_view{registered->symbols[i].name} != "f_streams_leader")
			continue;
		streams_leader = true;
		const uint64_t start = registered->symbols[i].offset;
		uint64_t branch = start;
		uint32_t word = 0;
		for (; branch < start + 64; branch += 4) {
			std::memcpy(&word, module_image.data() + branch, sizeof(word));
			if (word == 0x14000001U)
				break;
		}
		check("streams leader branch", 0, branch == start + 64);
		check("streams leader function entry", 0, block_at(start) == nullptr);
		check("streams leader block entry", 0, block_at(branch + 4) != nullptr);
	}
	check("streams leader lifted", 0, !streams_leader);
	std::printf("%d checks, %d failures\n", checks, failures);
	return failures == 0 ? 0 : 1;
}
