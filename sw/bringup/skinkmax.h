// Skink Max bring-up: the hardware the test programs touch.
// See rtl/skinkmax_io.sv and rtl/skinkmax_clint.sv.
#ifndef SKINKMAX_H
#define SKINKMAX_H

#include <stdint.h>

#define SKINKMAX_CLINT_MTIME ((volatile uint64_t *)0x0200BFF8)
#define SKINKMAX_LOG         ((volatile uint8_t *)0x10000000)
#define SKINKMAX_TIMEBASE    ((volatile uint64_t *)0x10000008)

static inline void skinkmax_log_putc(char c) { *SKINKMAX_LOG = (uint8_t)c; }

// The CLINT's mtime, counting at timebase Hz
static inline uint64_t skinkmax_mtime(void) { return *SKINKMAX_CLINT_MTIME; }
static inline uint64_t skinkmax_timebase(void) { return *SKINKMAX_TIMEBASE; }

// The CPU's own cycle counter
static inline uint64_t skinkmax_cycles(void)
{
	uint64_t c;
	__asm__ volatile("csrr %0, mcycle" : "=r"(c));
	return c;
}

#endif
