/* SPDX-License-Identifier: GPL-2.0-or-later */
/*
 * The tables of a unit pack (README.md): which guest code pages it lifted and
 * the blocks that begin in each. Only a pack's pages.cpp and the runtime
 * include this header, so a change to the tables leaves the blocks as they
 * were compiled.
 */
#ifndef UML_ARM64_UNIT_PACK_H
#define UML_ARM64_UNIT_PACK_H

#include "uml_units.h"

#ifdef __cplusplus
extern "C" {
#endif

/* A block that begins in a page, by its offset in that page. */
typedef struct uml_unit_entry {
	uint32_t offset;
	uint32_t pad0;
	uml_unit_block block;
} uml_unit_entry;

#define UML_UNIT_DIGEST_SIZE 32

/* A guest code page the pack translated: the SHA-256 of its bytes, which a
 * guest page must have before the executor runs any of its blocks, its
 * offset in its module, and its blocks sorted by offset. */
typedef struct uml_unit_page {
	uint8_t digest[UML_UNIT_DIGEST_SIZE];
	uint64_t module_offset;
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

/* Pages sorted by digest, as bytes. */
typedef struct uml_unit_pack {
	const uml_unit_page *pages;
	size_t page_count;
	const char *const *modules;
	size_t module_count;
	const uml_unit_symbol *symbols;
	size_t symbol_count;
	/* Lifted with --counted: blocks count what they retire. */
	int counted;
} uml_unit_pack;

/* A linked pack registers itself from a constructor. */
void uml_unit_register_pack(const uml_unit_pack *pack);

/* The SHA-256 of one guest page, as lift_a64.py computes it. */
void uml_unit_page_digest(const void *page, uint8_t digest[UML_UNIT_DIGEST_SIZE]);

#ifdef __cplusplus
}
#endif

#endif
