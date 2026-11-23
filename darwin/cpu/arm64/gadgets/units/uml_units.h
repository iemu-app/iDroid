/* SPDX-License-Identifier: GPL-2.0-or-later */
/*
 * The C interface between lifted A64 units and the gadget executor that runs
 * them (README.md). Generated unit sources include this header alone; the
 * executor checks every layout here against CpuState and memory::Tlb.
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

/* Blocks keep no register for their caller: a block's frame is at most its
 * frame record, and a chain of them saves nothing. Its caller saves what it
 * needs, once per entry. */
#define UML_UNIT_CC __attribute__((preserve_none))

struct uml_unit_context;
typedef int (UML_UNIT_CC *uml_unit_block)(struct uml_unit_context *c, uint64_t base, uint64_t ret);

/* An indirect branch's target: the block that begins at a guest PC and its
 * module's load address, or no block. The executor keeps these for the
 * address space as it is; uml_unit_find_target fills a miss. */
typedef struct uml_unit_target {
	uint64_t pc;
	uml_unit_block block;
	uint64_t base;
} uml_unit_target;

#define UML_UNIT_TARGETS 1024

typedef struct uml_unit_context {
	uml_unit_cpu *cpu;
	uml_unit_tlb_entry *tlb;
	/* Instructions retired in this entry, and where a back edge or a call
	 * leaves so the executor can take interrupts, as a gadget chain does. */
	uint64_t retired;
	uint64_t budget;
	uint32_t depth;
	uint32_t reserved;
	/* The executor's memory::Tlb, for the slow paths. */
	void *tlb_object;
	uml_unit_target *targets;
	/* The executor's unit runtime, for a target the cache lacks. */
	void *runtime;
	/* The lockstep checker's copies of the pages this entry touches
	 * (unit_check.hpp), which the slow paths translate to, or null. */
	void *shadow;
} uml_unit_context;

/* What a block returns. RETURNED: a RET reached the return address its caller
 * passed. Every other value leaves with CpuState complete and pc set. */
enum {
	UML_UNIT_RETURNED = -1,
	UML_UNIT_CONTINUE = 0,
	UML_UNIT_SYSCALL = 1,
	UML_UNIT_FAULT = 2,
};

/* Native calls a unit nests before it leaves to the executor instead. */
#define UML_UNIT_DEPTH_LIMIT 256

/* A block that begins in a page, by its offset in that page. */
typedef struct uml_unit_entry {
	uint32_t offset;
	uint32_t pad0;
	uml_unit_block block;
} uml_unit_entry;

/* A guest code page the pack translated: its bytes, which the executor
 * compares whole before it runs any of its blocks, its offset in its module,
 * and its blocks sorted by offset. */
typedef struct uml_unit_page {
	uint64_t hash;
	uint64_t module_offset;
	const uint8_t *bytes;
	const uml_unit_entry *entries;
	uint32_t entry_count;
	uint32_t module;
} uml_unit_page;

/* A function the pack lifted, by its module's symbol. */
typedef struct uml_unit_symbol {
	const char *name;
	uint64_t offset;
	uint32_t module;
	uint32_t pad0;
} uml_unit_symbol;

/* Pages sorted by hash. */
typedef struct uml_unit_pack {
	const uml_unit_page *pages;
	size_t page_count;
	const char *const *modules;
	size_t module_count;
	const uml_unit_symbol *symbols;
	size_t symbol_count;
} uml_unit_pack;

/* A linked pack registers itself from a constructor. */
void uml_unit_register_pack(const uml_unit_pack *pack);

/* The slow paths: a miss, a crossing or a fault. Nonzero on success; a fault
 * is recorded in the executor's TLB as a gadget's would be. */
int uml_unit_load(uml_unit_context *c, uint64_t address, unsigned size, void *out);
int uml_unit_store(uml_unit_context *c, uint64_t address, unsigned size, const void *in);

/* Loads a deferred vector register file into CpuState. */
void uml_unit_access_fp(uml_unit_context *c);
/* The block an indirect branch to `pc` runs, after the cache missed. */
uml_unit_block uml_unit_find_target(uml_unit_context *c, uint64_t pc, uint64_t *base);

/* The exclusive monitor's slow paths: the host address of a load-exclusive
 * (filling the page's write entry when it is writable), the host address of
 * a store, and the software completion of a store-exclusive the host's
 * monitor lost: 0 when it stored. */
uint64_t uml_unit_exclusive_load_address(uml_unit_context *c, uint64_t address);
uint64_t uml_unit_store_address(uml_unit_context *c, uint64_t address);
uint32_t uml_unit_exclusive_complete(uml_unit_context *c, uint64_t host, uint64_t value,
	unsigned size, int release);

/* Installs the guest's FP environment on the host. */
void uml_unit_activate_fp(uml_unit_context *c);

/* An Advanced SIMD and FP register as an asm operand. */
typedef unsigned char uml_unit_v16 __attribute__((vector_size(16)));

/* The hash a pack's pages are sorted by; lift_a64.py computes the same. */
static inline uint64_t uml_unit_page_hash(const void *page)
{
	const uint8_t *bytes = (const uint8_t *)page;
	uint64_t h = 0x9e3779b97f4a7c15ULL;
	for (int i = 0; i < UML_UNIT_PAGE_SIZE; i += 8) {
		uint64_t w;
		memcpy(&w, bytes + i, 8);
		h ^= w;
		h *= 0xff51afd7ed558ccdULL;
		h ^= h >> 32;
	}
	return h;
}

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
	return uml_unit_find_target(c, pc, base);
}

static inline void *uml_unit_write_hit(const uml_unit_context *c, uint64_t a, unsigned size)
{
	const uml_unit_tlb_entry *e = &c->tlb[(a >> UML_UNIT_PAGE_SHIFT) & UML_UNIT_TLB_MASK];
	if (UML_LIKELY(e->write_page == ((a + size - 1) >> UML_UNIT_PAGE_SHIFT)))
		return (void *)(uintptr_t)(a + e->write_delta);
	return 0;
}

#ifdef __cplusplus
}
#endif

#endif
