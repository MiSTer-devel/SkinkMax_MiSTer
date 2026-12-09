/* Skink Max bring-up: a program loaded at the bottom of RAM (the DDR3 window
   at 0x80000000). Code and data take the first 8M with the stack at its top;
   programs keep their big buffers from 0x81000000 up. The window's last 64K
   is the log's. */
OUTPUT_ARCH("riscv")
ENTRY(_start)

MEMORY
{
	ram (wxa) : ORIGIN = 0x80000000, LENGTH = 8M
}

SECTIONS
{
	.text : {
		KEEP(*(.init))
		*(.text .text.*)
	} > ram
	.rodata : ALIGN(8) {
		*(.rodata .rodata.* .srodata .srodata.*)
	} > ram
	.data : ALIGN(8) {
		*(.data .data.*)
		__global_pointer$ = . + 0x800;
		*(.sdata .sdata.*)
	} > ram
	.bss (NOLOAD) : ALIGN(8) {
		_bss_start = .;
		*(.sbss .sbss.* .bss .bss.* COMMON)
		. = ALIGN(8);
		_bss_end = .;
	} > ram
	_stack_top = ORIGIN(ram) + LENGTH(ram);
	/DISCARD/ : { *(.comment) *(.riscv.attributes) }
}
