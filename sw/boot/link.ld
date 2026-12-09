/* Skink Max's boot loader. MiSTer's loader puts it at the bottom of RAM
   (0x80000000), where what it loads has to go, so it runs from 0x8F800000:
   start.S copies it there first. Its stack is the 1M above it; the window's
   last 64K, from 0x8FFF0000, is the log's. */
OUTPUT_ARCH("riscv")
ENTRY(_start)

MEMORY
{
	ram (wxa) : ORIGIN = 0x8F800000, LENGTH = 1M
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
		. = ALIGN(8);
	} > ram
	_image_end = .;
	.bss (NOLOAD) : ALIGN(8) {
		_bss_start = .;
		*(.sbss .sbss.* .bss .bss.* COMMON)
		. = ALIGN(8);
		_bss_end = .;
	} > ram
	_stack_top = ORIGIN(ram) + LENGTH(ram);
	/DISCARD/ : { *(.comment) *(.riscv.attributes) }
}
