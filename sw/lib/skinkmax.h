// Skink Max bring-up: the hardware the test programs touch.
// See rtl/skinkmax_io.sv, rtl/skinkmax_clint.sv, rtl/skinkmax_video.sv and
// rtl/skinkmax_spi.sv.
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

// The card's SPI controller (rtl/skinkmax_spi.sv), SiFive's registers
#define SPI_BASE      0x10002000ul
#define SPI_SCKDIV    ((volatile uint32_t *)(SPI_BASE + 0x00))
#define SPI_SCKMODE   ((volatile uint32_t *)(SPI_BASE + 0x04))
#define SPI_CSDEF     ((volatile uint32_t *)(SPI_BASE + 0x14))
#define SPI_CSMODE    ((volatile uint32_t *)(SPI_BASE + 0x18))
#define SPI_FMT       ((volatile uint32_t *)(SPI_BASE + 0x40))
#define SPI_TXDATA    ((volatile uint32_t *)(SPI_BASE + 0x48))
#define SPI_RXDATA    ((volatile uint32_t *)(SPI_BASE + 0x4C))
#define SPI_TXMARK    ((volatile uint32_t *)(SPI_BASE + 0x50))
#define SPI_RXMARK    ((volatile uint32_t *)(SPI_BASE + 0x54))
#define SPI_IE        ((volatile uint32_t *)(SPI_BASE + 0x70))
#define SPI_IP        ((volatile uint32_t *)(SPI_BASE + 0x74))
#define SPI_CSMODE_AUTO 0u
#define SPI_CSMODE_HOLD 2u
#define SPI_CSMODE_OFF  3u
#define SPI_RX_EMPTY    (1u << 31)
#define SPI_TX_FULL     (1u << 31)

// The card engine, in the same controller (rtl/skinkmax_spi.sv)
#define ENG_CMD       ((volatile uint64_t *)(SPI_BASE + 0x80))
#define ENG_BLKLEN    ((volatile uint64_t *)(SPI_BASE + 0x88))
#define ENG_TIMEOUT   ((volatile uint64_t *)(SPI_BASE + 0x90))
#define ENG_STATUS    ((volatile uint64_t *)(SPI_BASE + 0x98))
#define ENG_BUFDONE   ((volatile uint64_t *)(SPI_BASE + 0xA0))
#define ENG_IE        ((volatile uint64_t *)(SPI_BASE + 0xA8))
#define ENG_COUNT     ((volatile uint64_t *)(SPI_BASE + 0xB0))
#define ENG_BUF(i)    ((volatile uint64_t *)(SPI_BASE + 0x400 + 0x200 * (i)))
#define ENG_ABORT     0ull
#define ENG_COMMAND   1ull
#define ENG_READ      2ull
#define ENG_WRITE     3ull
#define ENG_R1B       (1ull << 3)
#define ENG_MORE1     (1ull << 4)   // R2
#define ENG_MORE4     (2ull << 4)   // R3, R7
#define ENG_MULTI     (1ull << 6)
#define ENG_CHECK     (1ull << 7)
#define ENG_INDEX(n)  ((uint64_t)(n) << 8)
#define ENG_BLOCKS(n) ((uint64_t)(n) << 16)
#define ENG_ARG(a)    ((uint64_t)(uint32_t)(a) << 32)
#define ENG_RUNNING   1ull
#define ENG_READY     2ull
#define ENG_FINISHED  4ull
#define ENG_CPU_BUF(s) ((int)((s) >> 3) & 1)
#define ENG_ERR(s)    ((int)((s) >> 4) & 7)
#define ENG_R1(s)     ((uint8_t)((s) >> 8))
#define ENG_R2(s)     ((uint8_t)((s) >> 16))
#define ENG_R3(s)     ((uint32_t)((s) >> 32))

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
