// Skink Max: the test of the random number generator (rtl/skinkmax_rng.sv).
// Results go to the log.
//
// Both builds:
//  1. A write to control: the queue empty, no failure, the start-up tests
//     running; then over, and words coming. An empty queue reads 0.
//  2. Raw words, made during the start-up tests too.
//
// In the simulator (RNGTEST_SIM) the noise is Verilator's $urandom, so only
// the registers are tested here; the health tests are sim/rng.sh's.
//
// On the board, also:
//  3. The rate words come at, over 1 s (70 MHz / 1024 samples a word:
//     68,359 a second).
//  4. 16,384 raw words (1,048,576 samples) and 16,384 words, each read
//     out as they come, into RAM where the ARM side can copy them for
//     analysis (tools/rngdump.sh); the log says where. It says too whether
//     the raw queue ever filled, which would put a gap in the samples.
//  5. 30 s of words read as fast as they come, with any failure counted.
#include <stdint.h>
#include "log.h"
#include "skinkmax.h"

#define RNG         0x10007000ul
#define RNG_DATA    ((volatile uint64_t *)(RNG + 0x00))
#define RNG_STATUS  ((volatile uint64_t *)(RNG + 0x08))
#define RNG_CONTROL ((volatile uint64_t *)(RNG + 0x10))

#define ST_LEVEL(s)  ((s) & 0x3FF)
#define ST_FAILED    (1ull << 16)
#define ST_RCT       (1ull << 17)
#define ST_APT       (1ull << 18)
#define ST_STARTING  (1ull << 19)
#define ST_RAW       (1ull << 20)

#ifdef RNGTEST_SIM
#define WORDS 64
#else
#define WORDS 16384
#endif

static int failures;
static uint64_t hz;

static uint64_t raw_words[WORDS];
#ifndef RNGTEST_SIM
static uint64_t words[WORDS];
// Read after the dumps to push them out of the 16K data cache to the DDR3;
// volatile, or the compiler, seeing it never written, reads none of it
static volatile uint64_t evict[64 * 1024 / 8];
#endif

static void check(const char *what, int ok)
{
	log_printf("  %s: %s\n", what, ok ? "right" : "WRONG");
	if (!ok) failures++;
}

static void show_status(const char *what, uint64_t s)
{
	log_printf("  %s: %u queued%s%s%s%s%s\n", what, (unsigned)ST_LEVEL(s),
		s & ST_FAILED ? ", failed" : "", s & ST_RCT ? " (repetition count)" : "",
		s & ST_APT ? " (adaptive proportion)" : "", s & ST_STARTING ? ", starting" : "",
		s & ST_RAW ? ", raw" : "");
}

// Waits for the start-up tests to end; 0 if they don't in a second
static int started(void)
{
	uint64_t end = skinkmax_mtime() + hz;
	while (*RNG_STATUS & ST_STARTING)
		if (skinkmax_mtime() > end) return 0;
	return 1;
}

// Reads n words as they come into buf. Returns how many times the queue was
// found full, or -1 on a failure (unless raw) or 2 s without a word.
static int64_t collect(uint64_t *buf, int n, int raw)
{
	int64_t fulls = 0;
	int got = 0;
	uint64_t last = skinkmax_mtime();
	while (got < n) {
		uint64_t s = *RNG_STATUS;
		if ((s & ST_FAILED) && !raw) {
			show_status("failed while collecting", s);
			return -1;
		}
		unsigned level = ST_LEVEL(s);
		if (level == 512) fulls++;
		if (level) last = skinkmax_mtime();
		else if (skinkmax_mtime() - last > 2 * hz) {
			log_printf("  no word for 2 s\n");
			return -1;
		}
		while (level-- && got < n)
			buf[got++] = *RNG_DATA;
	}
	return fulls;
}

static void test_registers(void)
{
	log_printf("1. The registers\n");
	// Read at once: the first word comes 2048 samples after the write,
	// sooner than a line of the log is written
	*RNG_CONTROL = 0;
	uint64_t s = *RNG_STATUS;
	uint64_t empty = *RNG_DATA;
	show_status("after a write to control", s);
	check("empty, no failure, starting", ST_LEVEL(s) == 0 && !(s & ST_FAILED) && (s & ST_STARTING));
	check("an empty queue reads 0", empty == 0);
	check("the start-up tests end", started());
	uint64_t end = skinkmax_mtime() + hz / 10;
	while (ST_LEVEL(*RNG_STATUS) == 0 && skinkmax_mtime() < end) {
	}
	s = *RNG_STATUS;
	show_status("after the start-up tests", s);
	check("words come, no failure", ST_LEVEL(s) > 0 && !(s & ST_FAILED));
	uint64_t a = *RNG_DATA, b = *RNG_DATA;
	log_printf("  two words: %016llx %016llx\n", (unsigned long long)a, (unsigned long long)b);
	check("they differ", a != b && a != 0 && b != 0);
}

static void test_raw(void)
{
	log_printf("2. Raw\n");
	*RNG_CONTROL = 1;
	uint64_t s = *RNG_STATUS;
	check("raw, starting", (s & ST_RAW) && (s & ST_STARTING));
	int64_t fulls = collect(raw_words, WORDS, 1);
	s = *RNG_STATUS;
	show_status("after the raw words", s);
	int64_t ones = 0;
	for (int i = 0; i < WORDS; i++)
		ones += __builtin_popcountll(raw_words[i]);
	log_printf("  %d raw words at %llx, ones %lld of %lld, queue found full %lld times\n", WORDS,
		(unsigned long long)(uintptr_t)raw_words, (long long)ones, (long long)WORDS * 64,
		(long long)fulls);
	check("raw words read", fulls >= 0);
}

#ifndef RNGTEST_SIM
static void test_rate(void)
{
	log_printf("3. The rate\n");
	*RNG_CONTROL = 0;
	check("the start-up tests end", started());
	// Empty the queue, then count what comes in a second
	for (unsigned n = ST_LEVEL(*RNG_STATUS); n; n--)
		(void)*RNG_DATA;
	uint64_t start = skinkmax_mtime(), end = start + hz, count = 0;
	while (skinkmax_mtime() < end) {
		unsigned n = ST_LEVEL(*RNG_STATUS);
		count += n;
		while (n--)
			(void)*RNG_DATA;
	}
	log_printf("  %llu words in 1 s (68,359 expected)\n", (unsigned long long)count);
	check("68,359 a second, give or take one", count >= 68358 && count <= 68360);
}

static void test_dump(void)
{
	log_printf("4. Words for analysis\n");
	*RNG_CONTROL = 0;
	check("the start-up tests end", started());
	int64_t fulls = collect(words, WORDS, 0);
	check("words read", fulls >= 0);
	uint64_t sum = 0;
	for (unsigned i = 0; i < sizeof evict / sizeof evict[0]; i++)
		sum += evict[i];
	log_printf("  %d words at %llx (evicted %llx)\n", WORDS, (unsigned long long)(uintptr_t)words,
		(unsigned long long)sum);
	log_printf("  dump: raw %llx words %llx count %d\n", (unsigned long long)(uintptr_t)raw_words,
		(unsigned long long)(uintptr_t)words, WORDS);
}

static void test_long(void)
{
	log_printf("5. 30 s of words\n");
	*RNG_CONTROL = 0;
	check("the start-up tests end", started());
	uint64_t end = skinkmax_mtime() + 30 * hz, count = 0, fails = 0;
	while (skinkmax_mtime() < end) {
		uint64_t s = *RNG_STATUS;
		if (s & ST_FAILED) {
			fails++;
			show_status("failure", s);
			*RNG_CONTROL = 0;
			started();
			continue;
		}
		unsigned n = ST_LEVEL(s);
		count += n;
		while (n--)
			(void)*RNG_DATA;
	}
	log_printf("  %llu words (%llu samples), %llu failures\n", (unsigned long long)count,
		(unsigned long long)count * 1024, (unsigned long long)fails);
	check("no failure", fails == 0);
}
#endif

int main(void)
{
	hz = skinkmax_timebase();
	log_printf("Skink Max: the random number generator\n");
	test_registers();
	test_raw();
#ifndef RNGTEST_SIM
	test_rate();
	test_dump();
	test_long();
#endif
	log_printf("%d wrong\nDone.\n", failures);
	return 0;
}
