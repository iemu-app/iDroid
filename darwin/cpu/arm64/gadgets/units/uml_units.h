/* SPDX-License-Identifier: GPL-2.0-or-later */
/*
 * The C interface between lifted A64 units and the gadget executor that runs
 * them (README.md). Generated blocks include this header alone, and a pack's
 * tables uml_unit_pack.h as well; the executor checks every layout here
 * against CpuState and memory::Tlb.
 */
#ifndef UML_ARM64_UNITS_H
#define UML_ARM64_UNITS_H

#include <stddef.h>
#include <stdint.h>
#include <string.h>

#ifdef __cplusplus
extern "C" {
#endif

/* The prefix of CpuState a unit reads and writes. */
typedef struct uml_unit_cpu {
	uint64_t x[31];
	uint64_t sp;
	uint64_t pc;
	uint32_t nzcv;
	uint32_t pad0;
	uint8_t v[32][16];
	uint32_t fpcr;
	uint32_t fpsr;
	uint64_t tls;
	uint8_t tbi;
	uint8_t pad1[7];
	/* CpuState's software exclusive monitor (gadgets/engine/exclusive.inc):
	 * the host address a load-exclusive read, with the re-entry mark in bit
	 * 63, and the value it read. */
	uint64_t exclusive_address;
	uint64_t exclusive_key;
	uint64_t exclusive_value;
	uint8_t pad3[40];
	/* CpuState::fp_loaded and fp_dirty: a block that touches a vector
	 * register loads a deferred register file first (uml_unit_access_fp)
	 * and marks it dirty, as a stream's FP entry word does. */
	uint8_t fp_loaded;
	uint8_t fp_dirty;
	uint8_t pad2[14];
	/* CpuState::gadget_host_fpcr, gadget_host_fpsr and gadget_fp_active: a
	 * block that runs a floating-point or Advanced SIMD instruction installs
	 * the guest's FPCR and FPSR first (uml_unit_activate_fp), as a gadget's
	 * ensure_fp_environment does; the run loop's boundary restores the host. */
	uint64_t host_fpcr;
	uint64_t host_fpsr;
	uint8_t fp_active;
} uml_unit_cpu;

/* memory::TlbEntry: indexed by the guest page of a transfer's first byte and
 * keyed by the page of its last byte, so a crossing transfer can only miss. */
typedef struct uml_unit_tlb_entry {
	uint64_t read_page;
	uint64_t read_delta;
	uint64_t write_page;
	uint64_t write_delta;
} uml_unit_tlb_entry;

#define UML_UNIT_PAGE_SHIFT 12
#define UML_UNIT_PAGE_SIZE 4096
#define UML_UNIT_TLB_MASK 0x3fffULL

/* Blocks keep no register for their caller, and a chain of them passes its
 * arguments on in the same registers: the context, the TLB, the module's
 * load address, the back edges left before the unit must leave, the guest
 * registers lift_a64.py pins (PINNED, in this order) and one word an exit
 * reads. The other guest registers live in CpuState. */
#define UML_UNIT_CC __attribute__((preserve_none))

/* The slow paths keep every register of the caller's, so that a block that
 * calls one keeps its pinned registers where they are. */
#define UML_UNIT_SLOW __attribute__((preserve_all))

struct uml_unit_context;
#define UML_UNIT_PARAMS struct uml_unit_context *__restrict c, \
	const uml_unit_tlb_entry *__restrict tlb, uint64_t base, int64_t budget, \
	uint64_t X0, uint64_t X1, uint64_t X8, uint64_t X9, uint64_t X10, uint64_t X19, \
	uint64_t X20, uint64_t X21, uint64_t X22, uint64_t X23, uint64_t X30, uint64_t SP, \
	uint64_t aux, uint64_t X2, uint64_t X24
#define UML_UNIT_ARGS c, tlb, base, budget, X0, X1, X8, X9, X10, X19, X20, X21, X22, \
	X23, X30, SP, aux, X2, X24
typedef int (UML_UNIT_CC *uml_unit_block)(UML_UNIT_PARAMS);

/* An indirect branch's target: the block that begins at a guest PC and its
 * module's load address, or no block. The executor keeps these for the
 * address space as it is; uml_unit_slow_find_target fills a miss. */
typedef struct uml_unit_target {
	uint64_t pc;
	uml_unit_block block;
	uint64_t base;
	uint64_t pad0;
} uml_unit_target;

#define UML_UNIT_TARGETS 4096

typedef struct uml_unit_context {
	uml_unit_cpu *cpu;
	uml_unit_tlb_entry *tlb;
	/* A counted pack's instructions retired in this entry and where they
	 * leave (lift_a64.py --counted), for the lockstep checker. */
	uint64_t retired;
	uint64_t budget;
	/* The executor's memory::Tlb, for the slow paths. */
	void *tlb_object;
	uml_unit_target *targets;
	/* The executor's unit runtime, for a target the cache lacks. */
	void *runtime;
	/* The lockstep checker's copies of the pages this entry touches
	 * (unit_check.hpp), which the slow paths translate to, or null. */
	void *shadow;
} uml_unit_context;

/* What a unit returns, with CpuState complete and pc set. */
enum {
	UML_UNIT_CONTINUE = 0,
	UML_UNIT_SYSCALL = 1,
	UML_UNIT_FAULT = 2,
};

/* The slow paths: a miss, a crossing or a fault. Nonzero on success; a fault
 * is recorded in the executor's TLB as a gadget's would be. */
UML_UNIT_SLOW int uml_unit_load(uml_unit_context *c, uint64_t address, unsigned size, void *out);
UML_UNIT_SLOW int uml_unit_store(uml_unit_context *c, uint64_t address, unsigned size, const void *in);

/* An access of 1 to 8 or of 16 bytes misses to an asm stub instead, and an
 * indirect branch the cache lacks goes to one (unit_stubs.S), which keeps
 * every other register, so a block makes no call. The stubs call these, for
 * the context that is running on the thread, and its executor defines them;
 * the bytes forms move 16 bytes through `bytes`. */
typedef struct uml_unit_loaded {
	uint64_t value;
	uint64_t ok;
} uml_unit_loaded;
uml_unit_loaded uml_unit_slow_load(uint64_t address, unsigned size);
int uml_unit_slow_store(uint64_t address, unsigned size, uint64_t value);
int uml_unit_slow_load_bytes(uint64_t address, unsigned size, void *bytes);
int uml_unit_slow_store_bytes(uint64_t address, unsigned size, const void *bytes);
/* The block an indirect branch to `pc` runs, and its module's load address,
 * after the cache missed. */
typedef struct uml_unit_found {
	uml_unit_block block;
	uint64_t base;
} uml_unit_found;
uml_unit_found uml_unit_slow_find_target(uint64_t pc);

/* A CPY, CPYF or SET stage (FEAT_MOPS) on CpuState, as the gadgets run it
 * (cpu/arm64/detail/memory_copy_set.hpp): 1 when it completed, 0 for a fault
 * recorded as a gadget's would be, with the registers at its last commit, and
 * 2 for one the streams run instead. */
UML_UNIT_SLOW int uml_unit_mops(uml_unit_context *c, uint32_t word);

/* Loads a deferred vector register file into CpuState. */
UML_UNIT_SLOW void uml_unit_access_fp(uml_unit_context *c);

/* The exclusive monitor's slow paths: the host address of a load-exclusive
 * (filling the page's write entry when it is writable), the host address of
 * a store, and the software completion of a store-exclusive the host's
 * monitor lost: 0 when it stored. */
UML_UNIT_SLOW uint64_t uml_unit_exclusive_load_address(uml_unit_context *c, uint64_t address);
UML_UNIT_SLOW uint64_t uml_unit_store_address(uml_unit_context *c, uint64_t address);
UML_UNIT_SLOW uint32_t uml_unit_exclusive_complete(uml_unit_context *c, uint64_t host, uint64_t value,
	unsigned size, int release);

/* Installs the guest's FP environment on the host. */
UML_UNIT_SLOW void uml_unit_activate_fp(uml_unit_context *c);

/* An Advanced SIMD and FP register as an asm operand. */
typedef unsigned char uml_unit_v16 __attribute__((vector_size(16)));

#define UML_LIKELY(x) __builtin_expect(!!(x), 1)
#define UML_UNLIKELY(x) __builtin_expect(!!(x), 0)

/* Units are translated for top-byte ignore, as Android runs its tasks. */
#define UML_UNIT_ADDR(a) ((a) & 0x00ffffffffffffffULL)

static inline const void *uml_unit_read_hit(const uml_unit_context *c, uint64_t a, unsigned size)
{
	const uml_unit_tlb_entry *e = &c->tlb[(a >> UML_UNIT_PAGE_SHIFT) & UML_UNIT_TLB_MASK];
	if (UML_LIKELY(e->read_page == ((a + size - 1) >> UML_UNIT_PAGE_SHIFT)))
		return (const void *)(uintptr_t)(a + e->read_delta);
	return 0;
}

static inline uml_unit_block uml_unit_target_block(uml_unit_context *c, uint64_t pc, uint64_t *base)
{
	const uml_unit_target *e = &c->targets[(pc >> 2) & (UML_UNIT_TARGETS - 1)];
	if (UML_LIKELY(e->pc == pc)) {
		*base = e->base;
		return e->block;
	}
	register uint64_t block __asm__("x16") = pc;
	register uint64_t found_base __asm__("x15");
	__asm__ volatile("adr x17, 1f\n\tb _uml_unit_slow_target\n1:"
		: "+r"(block), "=r"(found_base) : : "x17", "memory", "cc");
	*base = found_base;
	return (uml_unit_block)(uintptr_t)block;
}

static inline void *uml_unit_write_hit(const uml_unit_context *c, uint64_t a, unsigned size)
{
	const uml_unit_tlb_entry *e = &c->tlb[(a >> UML_UNIT_PAGE_SHIFT) & UML_UNIT_TLB_MASK];
	if (UML_LIKELY(e->write_page == ((a + size - 1) >> UML_UNIT_PAGE_SHIFT)))
		return (void *)(uintptr_t)(a + e->write_delta);
	return 0;
}

/* The exits: they store the pinned registers in CpuState and return with
 * pc at aux, or at the module offset in aux. The other registers and the
 * flags a block wrote are in CpuState already. */
#define UML_UNIT_STORE_PINNED() do { \
	uml_unit_cpu *s_ = c->cpu; \
	s_->x[0] = X0; s_->x[1] = X1; s_->x[8] = X8; s_->x[9] = X9; s_->x[10] = X10; \
	s_->x[19] = X19; s_->x[20] = X20; s_->x[21] = X21; s_->x[22] = X22; \
	s_->x[23] = X23; s_->x[30] = X30; s_->sp = SP; s_->x[2] = X2; s_->x[24] = X24; \
	(void)tlb; (void)base; (void)budget; \
} while (0)

__attribute__((unused, noinline, cold)) static UML_UNIT_CC int uml_unit_leave_continue(UML_UNIT_PARAMS)
{
	UML_UNIT_STORE_PINNED();
	c->cpu->pc = aux;
	return UML_UNIT_CONTINUE;
}

__attribute__((unused, noinline, cold)) static UML_UNIT_CC int uml_unit_leave_continue_at(UML_UNIT_PARAMS)
{
	UML_UNIT_STORE_PINNED();
	c->cpu->pc = base + aux;
	return UML_UNIT_CONTINUE;
}

__attribute__((unused, noinline, cold)) static UML_UNIT_CC int uml_unit_leave_syscall_at(UML_UNIT_PARAMS)
{
	UML_UNIT_STORE_PINNED();
	c->cpu->pc = base + aux;
	return UML_UNIT_SYSCALL;
}

__attribute__((unused, noinline, cold)) static UML_UNIT_CC int uml_unit_leave_fault_at(UML_UNIT_PARAMS)
{
	UML_UNIT_STORE_PINNED();
	c->cpu->pc = base + aux;
	return UML_UNIT_FAULT;
}

/* An indirect branch's dispatch, to the guest PC in aux, which a block
 * tail-calls with its registers written back: it spends one of the budget,
 * goes on at the block the target cache (or its stub) finds there, and
 * otherwise leaves for the executor. One copy per pack file keeps it out of
 * every block that ends in a BR, BLR or RET. */
__attribute__((unused, noinline)) static UML_UNIT_CC int uml_unit_dispatch(UML_UNIT_PARAMS)
{
	if (UML_UNLIKELY(--budget <= 0))
		__attribute__((musttail)) return uml_unit_leave_continue(UML_UNIT_ARGS);
	uint64_t next_base;
	const uml_unit_block next = uml_unit_target_block(c, aux, &next_base);
	if (UML_UNLIKELY(next == 0))
		__attribute__((musttail)) return uml_unit_leave_continue(UML_UNIT_ARGS);
	base = next_base;
	__attribute__((musttail)) return next(UML_UNIT_ARGS);
}

/* Runs `block` from CpuState until a unit leaves: `budget` back edges and
 * indirect transfers. */
static inline int uml_unit_enter(uml_unit_block block, uml_unit_context *c, uint64_t base,
	int64_t budget)
{
	const uml_unit_cpu *s = c->cpu;
	return block(c, c->tlb, base, budget, s->x[0], s->x[1], s->x[8], s->x[9], s->x[10],
		s->x[19], s->x[20], s->x[21], s->x[22], s->x[23], s->x[30], s->sp, 0, s->x[2], s->x[24]);
}

#ifdef __cplusplus
}
#endif

#endif
