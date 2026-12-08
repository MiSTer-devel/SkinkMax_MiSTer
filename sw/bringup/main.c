// Skink Max bring-up step 1: what the DDR3 costs, then CoreMark.
//
// Everything goes to the log (rtl/skinkmax_io.sv), read on the ARM side with
// tools/readlog.sh.
//
// 1. Latency: a pointer chase through a buffer of each size, one pointer per
//    64-byte cache line, in a random order (Sattolo's shuffle: one cycle
//    through every line), so each load waits for the one before and the
//    caches can't guess the next line. Cycles per load, from mcycle.
// 2. Bandwidth: reading and then writing 64M straight through.
// 3. CoreMark, EEMBC's own code with Skink Max's port (coremark/).
#include <stddef.h>
#include <stdint.h>
#include "skinkmax.h"

int ee_printf(const char *fmt, ...);
int coremark_main(void);

#define TEST_BUF   ((uint8_t *)0x81000000)    // 64M for the tests
#ifdef BRINGUP_SIM
#define TEST_MAX   (256u << 10)  // the simulation's version: small and quick
#else
#define TEST_MAX   (64u << 20)
#endif
#define ORDER_BUF  ((uint32_t *)0x86000000)   // the shuffle, 4 bytes a line
#define LINE       64
#ifdef BRINGUP_SIM
#define CHASES     (1u << 12)
#else
#define CHASES     (1u << 20)
#endif

// GCC may call these itself
void *memset(void *d, int c, size_t n)
{
	uint8_t *p = d;
	while (n--) *p++ = (uint8_t)c;
	return d;
}
void *memcpy(void *d, const void *s, size_t n)
{
	uint8_t *p = d;
	const uint8_t *q = s;
	while (n--) *p++ = *q++;
	return d;
}

static uint64_t rng = 88172645463325252ull;
static uint32_t rand32(void)
{
	rng ^= rng << 13;
	rng ^= rng >> 7;
	rng ^= rng << 17;
	return (uint32_t)rng;
}

static void latency(size_t size)
{
	size_t lines = size / LINE;
	for (size_t i = 0; i < lines; i++) ORDER_BUF[i] = (uint32_t)i;
	for (size_t i = lines - 1; i > 0; i--) {  // Sattolo: j < i
		size_t j = rand32() % i;
		uint32_t t = ORDER_BUF[i];
		ORDER_BUF[i] = ORDER_BUF[j];
		ORDER_BUF[j] = t;
	}
	// Line ORDER_BUF[k] points at line ORDER_BUF[k+1]
	for (size_t k = 0; k < lines; k++) {
		void **from = (void **)(TEST_BUF + (size_t)ORDER_BUF[k] * LINE);
		*from = TEST_BUF + (size_t)ORDER_BUF[(k + 1) % lines] * LINE;
	}

	void **p = (void **)(TEST_BUF + (size_t)ORDER_BUF[0] * LINE);
	for (size_t i = 0; i < lines; i++) p = (void **)*p;  // warm what fits

	uint64_t t0 = skinkmax_cycles();
	for (uint32_t i = 0; i < CHASES; i += 8) {
		p = (void **)*p; p = (void **)*p; p = (void **)*p; p = (void **)*p;
		p = (void **)*p; p = (void **)*p; p = (void **)*p; p = (void **)*p;
	}
	uint64_t cycles = skinkmax_cycles() - t0;
	__asm__ volatile("" : : "r"(p));

	uint64_t x100 = cycles * 100 / CHASES;
	if (size >= (1u << 20))
		ee_printf("  %4luM  %lu.%02lu\n", (unsigned long)(size >> 20),
		          (unsigned long)(x100 / 100), (unsigned long)(x100 % 100));
	else
		ee_printf("  %4luK  %lu.%02lu\n", (unsigned long)(size >> 10),
		          (unsigned long)(x100 / 100), (unsigned long)(x100 % 100));
}

static void mbps(const char *what, uint64_t bytes, uint64_t ticks, uint64_t hz)
{
	uint64_t x10 = bytes * 10 * hz / ticks / 1000000;
	ee_printf("  %s %lu.%lu MB/s\n", what, (unsigned long)(x10 / 10), (unsigned long)(x10 % 10));
}

static void bandwidth(uint64_t hz)
{
	volatile uint64_t *b = (volatile uint64_t *)TEST_BUF;
	size_t n = TEST_MAX / 8;

	uint64_t t0 = skinkmax_mtime();
	uint64_t sum = 0;
	for (size_t i = 0; i < n; i += 8)
		sum += b[i] + b[i + 1] + b[i + 2] + b[i + 3] + b[i + 4] + b[i + 5] + b[i + 6] + b[i + 7];
	uint64_t t1 = skinkmax_mtime();
	__asm__ volatile("" : : "r"(sum));
	mbps("read ", TEST_MAX, t1 - t0, hz);

	t0 = skinkmax_mtime();
	for (size_t i = 0; i < n; i += 8) {
		b[i] = i; b[i + 1] = i; b[i + 2] = i; b[i + 3] = i;
		b[i + 4] = i; b[i + 5] = i; b[i + 6] = i; b[i + 7] = i;
	}
	t1 = skinkmax_mtime();
	mbps("write", TEST_MAX, t1 - t0, hz);
}

int main(void)
{
	uint64_t hz = skinkmax_timebase();
	ee_printf("Skink Max bring-up 1\n");
	ee_printf("clock %lu Hz\n\n", (unsigned long)hz);

	ee_printf("Latency, cycles per load:\n");
	for (size_t size = 4u << 10; size <= TEST_MAX; size *= 2) latency(size);

	ee_printf("\nBandwidth, %luK:\n", (unsigned long)(TEST_MAX >> 10));
	bandwidth(hz);

	ee_printf("\nCoreMark:\n");
	coremark_main();
	ee_printf("\nDone.\n");
	return 0;
}
