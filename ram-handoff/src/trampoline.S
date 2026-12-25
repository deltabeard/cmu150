/* SPDX-License-Identifier: GPL-2.0-only */
/*
 * Non-returning zImage trampoline.
 *
 * Called with MMU + caches on, executing from an identity-mapped page:
 *   r0 = physical entry address of the target zImage
 *   r1 = physical address of the target DTB
 *   r2 = physical stack address (8-byte aligned, identity-mapped)
 *
 * Masks remaining IRQ/FIQ, switches to the physical stack, turns the MMU,
 * D-cache and I-cache off, invokes the zImage per ARM zImage/DT boot
 * protocol (r0=0, r1=~0, r2=DTB), and never returns.
 */
	.syntax unified
	.arch armv7-a
	.arm

	.section .text.startup, "ax", %progbits
	.global _start
	.type _start, %function
_start:
	mov	r6, r0                  @ target zImage physical entry
	mov	r7, r1                  @ DTB physical address
	mov	sp, r2                  @ identity-mapped physical stack
	cpsid	if                      @ mask IRQ/FIQ
	dsb
	isb

	@ Flush/invalidate core caches? Module already flushed all core and
	@ outer state before calling this page. Clear SCTLR M/C/I/A here.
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

	mov	r0, #0                  @ r0 = 0
	mvn	r1, #0                  @ r1 = ~0 (machine ID ignored with DT)
	mov	r2, r7                  @ r2 = physical DTB
	mov	pc, r6                  @ enter zImage physical entry
	.size _start, .-_start
