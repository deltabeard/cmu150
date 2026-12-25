/* SPDX-License-Identifier: GPL-2.0-only */
/*
 * U-Boot handoff trampoline.
 *
 * C ABI:
 *   void f(unsigned long src, unsigned long dst,
 *          unsigned long len, unsigned long stack);
 *   r0 = src   physical address of the staged payload
 *   r1 = dst   final physical entry address
 *   r2 = len   bytes to copy (0 = enter dst directly)
 *   r3 = stack physical, identity-mapped stack top
 *
 * Runs from the identity-mapped staging page with the MMU and caches on.
 * Masks IRQ/FIQ, switches to the physical stack, turns the MMU, D-cache,
 * I-cache and alignment check off, invalidates the TLB/branch predictor,
 * copies the payload to its final address (when len != 0), and branches to
 * dst. Never returns.
 */
	.syntax unified
	.arch armv7-a
	.arm

	.section .text.startup, "ax", %progbits
	.global _start
	.type _start, %function
_start:
	mov	r4, r0                  @ copy source
	mov	r5, r1                  @ copy destination cursor
	mov	r7, r1                  @ final branch address
	mov	r6, r2                  @ bytes remaining
	mov	sp, r3                  @ identity-mapped physical stack
	cpsid	if                      @ mask IRQ/FIQ
	dsb
	isb

	@ Clear SCTLR M/A/C/I. Core and outer state were already flushed by
	@ the module before this page was entered.
	mrc	p15, 0, r0, c1, c0, 0
	bic	r0, r0, #0x0001         @ MMU enable
	bic	r0, r0, #0x0002         @ alignment check
	bic	r0, r0, #0x0004         @ D-cache enable
	bic	r0, r0, #0x1000         @ I-cache enable
	mcr	p15, 0, r0, c1, c0, 0
	mov	r0, #0
	mcr	p15, 0, r0, c8, c7, 0   @ invalidate TLB
	mcr	p15, 0, r0, c7, c5, 6   @ invalidate branch predictor
	dsb
	isb

	cmp	r6, #0
	beq	2f
1:
	ldrb	r0, [r4], #1
	strb	r0, [r5], #1
	subs	r6, r6, #1
	bne	1b

2:
	dsb
	isb
	mov	r0, #0
	mov	r1, #0
	mov	r2, #0
	mov	r3, #0
	mov	pc, r7                  @ enter the payload at its final address
	.size _start, .-_start
