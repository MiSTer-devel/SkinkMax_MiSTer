// Skink Max: the test of starting again (rtl/skinkmax_soc.sv's copy of the
// loaded program, and the reset register in rtl/skinkmax_io.sv). Results go
// to the log.
//
// The program runs several times. A count of the runs and the clock's time
// are kept in RAM outside the program, so they live through a reset. Each
// run but the last overwrites a variable in its own image, a register of a
// device, and the count, pushes them out of the data cache into the DDR3,
// and has itself reset:
//  run 1: 0x7777 written to the reset register
//  run 2: (simulator only, RESETTEST_SIM) the OSD's reset, asked of
//         sim/tb_soc.sv by a line in the log
// A run after a reset checks that the variable has its first value again
// (so the copy went back into RAM), that the device was reset, and that the
// clock kept counting through it.
#include <stdint.h>
#include "log.h"
#include "skinkmax.h"

#define RESET       ((volatile uint64_t *)0x10000010)
#define RTC_TIME    ((volatile uint64_t *)0x10003000)
#define IN_IE       ((volatile uint64_t *)0x10005010)

// Outside the program and its stack (link.ld: 8M with the stack at the top)
#define KEPT        ((volatile uint64_t *)0x80900000)
#define KEPT_MAGIC  0x534B4D5852455354ull   // "SKMXREST"
#define K_MAGIC     0
#define K_RUNS      1
#define K_TIME      2

#ifdef RESETTEST_SIM
#define RUNS 3
#else
#define RUNS 2
#endif

static int failures;
static volatile uint64_t marker = 0x5EED5EED;   // in the image's .data

// Read past the 16K data cache to push what's dirty out to the DDR3
static volatile uint64_t evict[64 * 1024 / 8];

static void check(const char *what, int ok)
{
	log_printf("  %s: %s\n", what, ok ? "right" : "WRONG");
	if (!ok) failures++;
}

static void flush(void)
{
	uint64_t sum = 0;
	for (unsigned i = 0; i < sizeof evict / sizeof evict[0]; i++)
		sum += evict[i];
	(void)sum;
	__asm__ volatile("fence" ::: "memory");
}

int main(void)
{
	uint64_t runs;
	if (KEPT[K_MAGIC] != KEPT_MAGIC) {
		KEPT[K_MAGIC] = KEPT_MAGIC;
		runs = 1;
	} else
		runs = KEPT[K_RUNS] + 1;
	KEPT[K_RUNS] = runs;

	uint64_t now = *RTC_TIME;
	log_printf("Skink Max: starting again, run %u\n", (unsigned)runs);
	if (runs == 1) {
		check("the variable has its first value", marker == 0x5EED5EED);
	} else {
		check("the variable has its first value again: the copy went back", marker == 0x5EED5EED);
		check("the device was reset", *IN_IE == 0);
		check("the clock kept counting", now > KEPT[K_TIME]);
		log_printf("  %u us from the reset's request to this run\n",
			(unsigned)((now - KEPT[K_TIME]) / 1000));
	}

	if (runs >= RUNS || failures) {
		KEPT[K_MAGIC] = 0;   // the next load starts from run 1
		flush();
		log_printf("%d wrong\nDone.\n", failures);
		return 0;
	}

	marker = 0;
	*IN_IE = 3;
	KEPT[K_TIME] = *RTC_TIME;
	flush();
	if (runs == 1) {
		log_printf("  resetting through the register\n");
		*RESET = 0x7777;
	} else {
		log_printf("  asking for the OSD's reset\n<RST>\n");
	}
	uint64_t end = skinkmax_mtime() + skinkmax_timebase();
	while (skinkmax_mtime() < end) {
	}
	log_printf("  no reset after 1 s: WRONG\n1 wrong\nDone.\n");
	return 0;
}
