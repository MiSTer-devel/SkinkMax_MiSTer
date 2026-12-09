// Skink Max bring-up: the program starts here, at 0x80000000, in machine
// mode, straight out of reset.
	.section .init, "ax"
	.globl _start
_start:
	// No interrupts, and the FPU on (mstatus.FS = initial)
	csrw mie, zero
	li t0, 1 << 13
	csrs mstatus, t0
	csrw fcsr, zero

	.option push
	.option norelax
	la gp, __global_pointer$
	.option pop
	la sp, _stack_top

	// The .bss
	la t0, _bss_start
	la t1, _bss_end
1:	bgeu t0, t1, 2f
	sd zero, 0(t0)
	addi t0, t0, 8
	j 1b
2:
	call main

	// Done: sleep
3:	wfi
	j 3b
