/* SPDX-License-Identifier: GPL-2.0-or-later */
/*
 * The slow paths of a lifted unit's accesses and indirect branches
 * (uml_units.h). A block enters an access's with `adr x17, 1f; b stub;
 * b fault; 1:`, the address in x16, and makes no call: the stub keeps every
 * register but x16 and x17 (and a 16-byte load's x14 and x15), the flags and
 * FPSR, and returns to x17, or to x17 - 4 for a fault. An access of at most
 * 8 bytes moves its value in x16 for a load and x15 for a store, one of 16
 * bytes in x14 (low half) and x15. The target stub, entered with
 * `adr x17, 1f; b stub; 1:` and the guest PC in x16, returns the block in
 * x16 (or 0) and its module's load address in x15.
 */

#define CSYM(symbol) _##symbol

/* x0-x15, x17 and x30, NZCV and FPSR, then the 32 vector registers. */
#define STATUS_AT (16 * 9)
#define V_AT (16 * 10)
#define FRAME (16 * 10 + 16 * 32)

.macro SAVE
	sub sp, sp, #FRAME
	stp x0, x1, [sp, #0]
	stp x2, x3, [sp, #16]
	stp x4, x5, [sp, #32]
	stp x6, x7, [sp, #48]
	stp x8, x9, [sp, #64]
	stp x10, x11, [sp, #80]
	stp x12, x13, [sp, #96]
	stp x14, x15, [sp, #112]
	stp x17, x30, [sp, #128]
	add x9, sp, #V_AT
	stp q0, q1, [x9, #0]
	stp q2, q3, [x9, #32]
	stp q4, q5, [x9, #64]
	stp q6, q7, [x9, #96]
	stp q8, q9, [x9, #128]
	stp q10, q11, [x9, #160]
	stp q12, q13, [x9, #192]
	stp q14, q15, [x9, #224]
	stp q16, q17, [x9, #256]
	stp q18, q19, [x9, #288]
	stp q20, q21, [x9, #320]
	stp q22, q23, [x9, #352]
	stp q24, q25, [x9, #384]
	stp q26, q27, [x9, #416]
	stp q28, q29, [x9, #448]
	stp q30, q31, [x9, #480]
	mrs x9, nzcv
	mrs x10, fpsr
	stp x9, x10, [sp, #STATUS_AT]
.endm

.macro RESTORE
	ldp x9, x10, [sp, #STATUS_AT]
	msr nzcv, x9
	msr fpsr, x10
	add x9, sp, #V_AT
	ldp q0, q1, [x9, #0]
	ldp q2, q3, [x9, #32]
	ldp q4, q5, [x9, #64]
	ldp q6, q7, [x9, #96]
	ldp q8, q9, [x9, #128]
	ldp q10, q11, [x9, #160]
	ldp q12, q13, [x9, #192]
	ldp q14, q15, [x9, #224]
	ldp q16, q17, [x9, #256]
	ldp q18, q19, [x9, #288]
	ldp q20, q21, [x9, #320]
	ldp q22, q23, [x9, #352]
	ldp q24, q25, [x9, #384]
	ldp q26, q27, [x9, #416]
	ldp q28, q29, [x9, #448]
	ldp q30, q31, [x9, #480]
	ldp x17, x30, [sp, #128]
	ldp x14, x15, [sp, #112]
	ldp x12, x13, [sp, #96]
	ldp x10, x11, [sp, #80]
	ldp x8, x9, [sp, #64]
	ldp x6, x7, [sp, #48]
	ldp x4, x5, [sp, #32]
	ldp x2, x3, [sp, #16]
	ldp x0, x1, [sp, #0]
	add sp, sp, #FRAME
.endm

/* A fault returns to the branch before the return address. */
.macro FAULT_RETURN
	ldr x9, [sp, #128]
	sub x9, x9, #4
	str x9, [sp, #128]
.endm

.macro LOAD size
.globl CSYM(uml_unit_slow_load\size)
.p2align 2
CSYM(uml_unit_slow_load\size):
	SAVE
	mov x0, x16
	mov w1, #\size
	bl CSYM(uml_unit_slow_load)
	mov x16, x0
	cbnz x1, 1f
	FAULT_RETURN
1:	RESTORE
	br x17
.endm

.macro STORE size
.globl CSYM(uml_unit_slow_store\size)
.p2align 2
CSYM(uml_unit_slow_store\size):
	SAVE
	mov x0, x16
	mov w1, #\size
	mov x2, x15
	bl CSYM(uml_unit_slow_store)
	cbnz w0, 1f
	FAULT_RETURN
1:	RESTORE
	br x17
.endm

/* A 16-byte access moves the bytes through the saved x14 and x15. */
.macro BYTES name, function
.globl CSYM(\name)
.p2align 2
CSYM(\name):
	SAVE
	mov x0, x16
	mov w1, #16
	add x2, sp, #112
	bl CSYM(\function)
	cbnz w0, 1f
	FAULT_RETURN
1:	RESTORE
	br x17
.endm

.text
LOAD 1
LOAD 2
LOAD 4
LOAD 8
STORE 1
STORE 2
STORE 4
STORE 8
BYTES uml_unit_slow_load16, uml_unit_slow_load_bytes
BYTES uml_unit_slow_store16, uml_unit_slow_store_bytes

.globl CSYM(uml_unit_slow_target)
.p2align 2
CSYM(uml_unit_slow_target):
	SAVE
	mov x0, x16
	bl CSYM(uml_unit_slow_find_target)
	mov x16, x0
	str x1, [sp, #120]
	RESTORE
	br x17
