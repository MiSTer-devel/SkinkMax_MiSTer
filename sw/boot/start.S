// Skink Max's boot loader starts here, at 0x80000000 where MiSTer's loader
// put it, in machine mode. It's linked to run at 0x8F800000 (link.ld), out
// of the way of what it loads, so first it copies itself there: this part
// uses only PC-relative addresses, which are right wherever it runs.
	.section .init, "ax"
	// and no linker relaxation: it would make addresses relative to gp,
	// which isn't set yet
	.option norelax
	.globl _start
_start:
	csrw mie, zero
	lla t0, _start          // where it is now
	lla t1, _image_end
	li t2, 0x8F800000       // where it's linked
1:	ld t3, 0(t0)
	sd t3, 0(t2)
	addi t0, t0, 8
	addi t2, t2, 8
	bltu t0, t1, 1b
	fence.i
	lla t0, _start
	lla t1, linked
	sub t1, t1, t0
	li t2, 0x8F800000
	add t1, t1, t2
	jr t1

linked:
	// From here on it runs where it's linked
	li t0, 1 << 13          // the FPU on (mstatus.FS = initial)
	csrs mstatus, t0
	csrw fcsr, zero
	la gp, __global_pointer$
	la sp, _stack_top
	la t0, _bss_start
	la t1, _bss_end
1:	bgeu t0, t1, 2f
	sd zero, 0(t0)
	addi t0, t0, 8
	j 1b
2:	call main
3:	wfi
	j 3b

// Into what was loaded: fence.i, then jump to a0 with a0 = the hart's ID
// (0) and a1 = 0, as OpenSBI's fw_payload starts
	.text
	.globl boot_jump
boot_jump:
	fence.i
	mv t0, a0
	li a0, 0
	li a1, 0
	jr t0
