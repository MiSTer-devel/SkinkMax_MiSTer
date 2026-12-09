// Skink Max bring-up: the hardware the test programs touch.
// See rtl/skinkmax_io.sv, rtl/skinkmax_clint.sv and rtl/skinkmax_video.sv.
#ifndef SKINKMAX_H
#define SKINKMAX_H

#include <stdint.h>

#define SKINKMAX_CLINT_MTIME ((volatile uint64_t *)0x0200BFF8)
#define SKINKMAX_LOG         ((volatile uint8_t *)0x10000000)
#define SKINKMAX_TIMEBASE    ((volatile uint64_t *)0x10000008)

// The SDRAM: 128M, uncached
#define SKINKMAX_SDRAM       0x60000000ul
#define SKINKMAX_SDRAM_SIZE  (128ul << 20)

// The framebuffer's registers (rtl/skinkmax_video.sv)
#define VIDEO_MODE    ((volatile uint64_t *)0x10001000)
#define VIDEO_BASE    ((volatile uint64_t *)0x10001008)
#define VIDEO_PITCH   ((volatile uint64_t *)0x10001010)
#define VIDEO_LINES   ((volatile uint64_t *)0x10001018)
#define VIDEO_STATUS  ((volatile uint64_t *)0x10001020)
#define VIDEO_IRQ     ((volatile uint64_t *)0x10001028)
#define VIDEO_PALETTE ((volatile uint32_t *)0x10001400)

#define VIDEO_C8       0u
#define VIDEO_RGB565   1u
#define VIDEO_XRGB8888 2u
#define VIDEO_DOUBLED  4u
#define VIDEO_ON       8u

#define VIDEO_STATUS_VBLANK   1u    // set as each vblank starts; write 1 to clear
#define VIDEO_STATUS_IN_VBL   2u
#define VIDEO_STATUS_PENDING  4u
#define VIDEO_FRAMES(status)  ((uint32_t)((status) >> 32))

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
