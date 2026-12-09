// Skink Max bring-up step 5: the clock, the keyboard, the mouse and pads,
// and the sound (rtl/skinkmax_rtc.sv, skinkmax_ps2.sv, skinkmax_input.sv,
// skinkmax_sound.sv). Results go to the log.
//
// In the simulator (DEVTEST_SIM), against sim/tb_soc.sv's MiSTer:
//  1. The clock: MiSTer's time taken, nanoseconds counted at the rate of
//     mtime, the time and an alarm set the way rtc-goldfish does, and the
//     alarm's interrupt.
//  2. The keyboard, as atkbd starts one: reset (FF: FA AA), its ID (F2:
//     FA AB 83), the LEDs (ED 02: FA FA), then the key typed (1C F0 1C),
//     three bytes waiting at once, and the interrupt.
//  3. The mouse and the pads: the testbench's patterns, read-to-clear, the
//     change flags and the interrupt.
//  4. The sound: the FIFO's level, a write to a full FIFO dropped, and
//     4096 frames played in order (the testbench checks each) at 48 kHz by
//     mtime, fed on the interrupt.
//  5. The DDR3 port's counters (rtl/skinkmax_memstat.sv), against what
//     the data cache must do: DCACHE bytes, 64-byte lines, write-back
//     (rtl/vexii/generate.sh). Reading 64 KB a word a line while the cache
//     is full of dirty lines refills 1024 lines and writes back all the
//     cache's (256 lines at 16 KB); then writing 64 KB refills 1024 more
//     and writes back the written lines that don't fit (768 at 16 KB). Which line a set gives up isn't fixed, so a
//     line or two may stay longer than it would by age: the counts are
//     allowed a few either way. CYCLES against the CPU's own mcycle.
//
// On the board: the time as MiSTer sent it, the keyboard's start-up with
// Main_MiSTer answering, the sound's rate over 10 s, the counters' test
// (with the DDR3's real wait per refill), a tone, then 30 s of whatever is
// typed, moved or pressed, printed.
#include <stdint.h>
#include "log.h"
#include "skinkmax.h"

#ifdef DEVTEST_SIM
#define SOUND_FRAMES 4096
#else
#define SOUND_FRAMES (48000 * 10)
#endif

#define TIMESTAMP 1765000000ull   // sim/tb_soc.sv's

// ---- The PLIC (riscv-plic-spec 1.0.0), machine mode's context ----
#define PLIC         0x0C000000ul
#define PRIORITY(n)  ((volatile uint32_t *)(PLIC + 4 * (n)))
#define ENABLE       ((volatile uint32_t *)(PLIC + 0x2000))
#define THRESHOLD    ((volatile uint32_t *)(PLIC + 0x200000))
#define CLAIM        ((volatile uint32_t *)(PLIC + 0x200004))
#define PENDING      ((volatile uint32_t *)(PLIC + 0x1000))
#define SRC_RTC   3
#define SRC_KBD   4
#define SRC_INPUT 5
#define SRC_SOUND 6

// ---- The devices ----
#define RTC        0x10003000ul
#define RTC_TIME   ((volatile uint64_t *)(RTC + 0x00))
#define RTC_LOW    ((volatile uint32_t *)(RTC + 0x00))
#define RTC_HIGH   ((volatile uint32_t *)(RTC + 0x04))
#define RTC_ALOW   ((volatile uint32_t *)(RTC + 0x08))
#define RTC_AHIGH  ((volatile uint32_t *)(RTC + 0x0C))
#define RTC_IRQEN  ((volatile uint32_t *)(RTC + 0x10))
#define RTC_CLRAL  ((volatile uint32_t *)(RTC + 0x14))
#define RTC_ALSTAT ((volatile uint32_t *)(RTC + 0x18))
#define RTC_CLRIRQ ((volatile uint32_t *)(RTC + 0x1C))

#define KBD        0x10004000ul
#define KBD_DATA   ((volatile uint32_t *)(KBD + 0x00))
#define KBD_CTRL   ((volatile uint32_t *)(KBD + 0x04))

#define IN         0x10005000ul
#define IN_MOUSE   ((volatile uint64_t *)(IN + 0x00))
#define IN_STATUS  ((volatile uint64_t *)(IN + 0x08))
#define IN_IE      ((volatile uint64_t *)(IN + 0x10))
#define IN_PAD(i)  ((volatile uint64_t *)(IN + 0x40 + 8 * (i)))

#define SND        0x10006000ul
#define SND_DATA   ((volatile uint64_t *)(SND + 0x00))
#define SND_STATUS ((volatile uint64_t *)(SND + 0x08))
#define SND_CTRL   ((volatile uint64_t *)(SND + 0x10))
#define SND_MARK   ((volatile uint64_t *)(SND + 0x18))
#define SND_PLAYED ((volatile uint64_t *)(SND + 0x20))

#define MEMSTAT    0x10009000ul
#define MS(i)      (*(volatile uint64_t *)(MEMSTAT + 8 * (i)))
enum { CYCLES, FETCH_REFILLS, FETCH_WAIT, DATA_REFILLS, DATA_WAIT, WRITEBACKS, WRITEBACK_WAIT,
       REFILL_WAIT, BUSY, NSTAT };

static int failures;
static uint64_t hz;

static void check(const char *what, int ok)
{
	log_printf("  %s: %s\n", what, ok ? "right" : "WRONG");
	if (!ok) failures++;
}

static void wait_us(uint64_t us)
{
	uint64_t end = skinkmax_mtime() + us * hz / 1000000;
	while (skinkmax_mtime() < end) {
	}
}

// Whether a device's interrupt line is up now. The PLIC's gateway keeps a
// request pending from when it was raised until it's claimed, and raises it
// again on completion if the line is still up; so: claim and complete
// whatever's pending, give the gateway a few cycles, and look again.
static int irq_line(uint32_t src)
{
	*PRIORITY(src) = 1;
	*ENABLE = 1u << src;
	*THRESHOLD = 0;
	for (volatile int i = 0; i < 8; i++) {
	}
	uint32_t id = *CLAIM;
	if (id) *CLAIM = id;
	for (volatile int i = 0; i < 8; i++) {
	}
	*ENABLE = 0;
	return (*PENDING >> src) & 1;
}

// ---- 1. The clock ----

static void test_rtc(void)
{
	log_printf("The clock\n");
	uint64_t t = *RTC_TIME;
	log_printf("  MiSTer's time: %llu.%09llu s\n", (unsigned long long)(t / 1000000000),
	           (unsigned long long)(t % 1000000000));
#ifdef DEVTEST_SIM
	check("taken from hps_io's TIMESTAMP", t / 1000000000 == TIMESTAMP);
#endif

	// Its rate, against mtime, over 1 ms: each read of it between two of
	// mtime, so the time between the two reads is known within those
	uint64_t m0a = skinkmax_mtime(), t0 = *RTC_TIME, m0b = skinkmax_mtime();
	wait_us(1000);
	uint64_t m1a = skinkmax_mtime(), t1 = *RTC_TIME, m1b = skinkmax_mtime();
	uint64_t least = (m1a - m0b) * 1000000000ull / hz, most = (m1b - m0a) * 1000000000ull / hz;
	log_printf("  %llu ns counted; by mtime, between %llu and %llu\n", (unsigned long long)(t1 - t0),
	           (unsigned long long)least, (unsigned long long)most);
	check("counting at mtime's rate", t1 - t0 + 15 >= least && t1 - t0 <= most + 15);

	// A time set, rtc-goldfish's way: the high half, then the low
	*RTC_HIGH = 0x12;
	*RTC_LOW = 0x34567890;
	uint32_t lo = *RTC_LOW, hi = *RTC_HIGH;
	check("the time set, read back the driver's way",
	      hi == 0x12 && lo - 0x34567890u < 100000);
	// Back to MiSTer's, near enough
	*RTC_HIGH = (uint32_t)(t1 >> 32);
	*RTC_LOW = (uint32_t)t1;

	// An alarm 20 us ahead, rtc-goldfish's way
	uint64_t a = *RTC_TIME + 20000;
	*RTC_AHIGH = (uint32_t)(a >> 32);
	*RTC_ALOW = (uint32_t)a;
	*RTC_IRQEN = 1;
	check("the alarm set", *RTC_ALSTAT == 1);
	check("no interrupt before it", !irq_line(SRC_RTC));
	uint64_t end = skinkmax_mtime() + hz / 1000;
	while (*RTC_ALSTAT && skinkmax_mtime() < end) {
	}
	uint64_t now = *RTC_TIME;
	check("it went off, on time", *RTC_ALSTAT == 0 && now >= a && now - a < 20000);
	check("its interrupt", irq_line(SRC_RTC));
	*RTC_CLRIRQ = 1;
	check("cleared", !irq_line(SRC_RTC));

	// An alarm in the past goes off at once; one cancelled doesn't
	*RTC_AHIGH = 0;
	*RTC_ALOW = 1;
	check("an alarm in the past goes off at once", *RTC_ALSTAT == 0 && irq_line(SRC_RTC));
	*RTC_CLRIRQ = 1;
	a = *RTC_TIME + 10000;
	*RTC_AHIGH = (uint32_t)(a >> 32);
	*RTC_ALOW = (uint32_t)a;
	*RTC_CLRAL = 1;
	wait_us(30);
	check("a cancelled alarm doesn't", *RTC_ALSTAT == 0 && !irq_line(SRC_RTC));
	*RTC_IRQEN = 0;
}

// ---- 2. The keyboard ----

// The next byte from the keyboard, or -1 after ms
static int kbd_get(int ms)
{
	uint64_t end = skinkmax_mtime() + (uint64_t)ms * hz / 1000;
	do {
		uint32_t d = *KBD_DATA;
		if (d >> 16) return d & 0xFF;
	} while (skinkmax_mtime() < end);
	return -1;
}

static int kbd_expect(const char *what, const int *want, int n)
{
	int got[4], ok = 1;
	for (int i = 0; i < n; i++) {
		got[i] = kbd_get(200);
		if (got[i] != want[i]) ok = 0;
	}
	log_printf("  %s:", what);
	for (int i = 0; i < n; i++) log_printf(" %02x", got[i] & 0xFF);
	log_printf("\n");
	check(what, ok);
	return ok;
}

static void test_kbd(void)
{
	log_printf("The keyboard\n");
	while (*KBD_DATA >> 16) {
	}
	*KBD_CTRL = 0;

	*KBD_DATA = 0xFF;
	kbd_expect("reset, FF: FA AA", (const int[]){0xFA, 0xAA}, 2);
	*KBD_DATA = 0xF2;
	kbd_expect("its ID, F2: FA AB 83", (const int[]){0xFA, 0xAB, 0x83}, 3);
	*KBD_DATA = 0xED;
	kbd_expect("the LEDs, ED: FA", (const int[]){0xFA}, 1);
#ifdef DEVTEST_SIM
	*KBD_CTRL = 1;
	*KBD_DATA = 0x02;
	kbd_expect("Num Lock's LED, 02: FA", (const int[]){0xFA}, 1);

	// The testbench types A: wait for it to start coming, then for all of it
	uint64_t end = skinkmax_mtime() + hz / 20;
	while (!(*KBD_CTRL & 0x100) && skinkmax_mtime() < end) {
	}
	check("bytes waiting (control bit 8)", (*KBD_CTRL & 0x100) != 0);
	check("its interrupt", irq_line(SRC_KBD));
	wait_us(10000);
	uint32_t d0 = *KBD_DATA, d1 = *KBD_DATA, d2 = *KBD_DATA, d3 = *KBD_DATA;
	log_printf("  read: %08x %08x %08x %08x\n", d0, d1, d2, d3);
	check("A typed: 1C F0 1C, three waiting, then two, then one",
	      d0 == 0x0003801C && d1 == 0x000280F0 && d2 == 0x0001801C && d3 >> 16 == 0);
	check("no interrupt once they're read", !irq_line(SRC_KBD));
	check("no send errors (control bit 10)", (*KBD_CTRL & 0x400) == 0);
	*KBD_CTRL = 0;
#else
	*KBD_DATA = 0x00;
	kbd_expect("no LEDs, 00: FA", (const int[]){0xFA}, 1);
	check("no send errors (control bit 10)", (*KBD_CTRL & 0x400) == 0);
#endif
}

#ifdef DEVTEST_SIM
// ---- 3. The mouse and the pads ----

static void test_input(void)
{
	log_printf("The mouse and the pads\n");
	(void)*IN_MOUSE;
	uint64_t end = skinkmax_mtime() + hz / 100;
	while (!(*IN_STATUS & 1) && skinkmax_mtime() < end) {
	}
	wait_us(4000);   // about 14 events
	uint64_t m = *IN_MOUSE;
	int16_t dx = (int16_t)m, dy = (int16_t)(m >> 16), dw = (int16_t)(m >> 32);
	uint8_t btn = (uint8_t)(m >> 48), xbtn = (uint8_t)(m >> 56);
	log_printf("  mouse: right %d, up %d, wheel %d, buttons %x, extra %02x\n", dx, dy, dw, btn, xbtn);
	check("the testbench's moves added up (3, -2, 1 each)",
	      dx > 0 && dx % 3 == 0 && dy == -2 * (dx / 3) && dw == dx / 3);
	check("its buttons", btn == (xbtn & 7));
	m = *IN_MOUSE;
	check("cleared by the read", (uint32_t)m == 0 && (uint16_t)(m >> 32) == 0 && !(*IN_STATUS & 1));
	*IN_IE = 1;
	end = skinkmax_mtime() + hz / 100;
	while (!(*IN_STATUS & 1) && skinkmax_mtime() < end) {
	}
	check("its interrupt", irq_line(SRC_INPUT));
	(void)*IN_MOUSE;
	check("none once it's read", !irq_line(SRC_INPUT));
	*IN_IE = 0;

	end = skinkmax_mtime() + hz / 100;
	while (((*IN_STATUS >> 8) & 0x3F) != 0x3F && skinkmax_mtime() < end) {
	}
	int ok = 0;
	for (int tries = 0; tries < 2 && !ok; tries++) {
		uint64_t p[6];
		for (int i = 0; i < 6; i++) p[i] = *IN_PAD(i);
		ok = 1;
		uint32_t n = (uint32_t)p[0] >> 4;
		for (int i = 0; i < 6; i++) {
			uint32_t j = (uint32_t)p[i];
			if (j != (n << 4) * (i + 1) || (uint16_t)(p[i] >> 32) != ((j & 0xFFFF) ^ 0x5A5A) ||
			    (uint16_t)(p[i] >> 48) != (uint16_t)~j)
				ok = 0;
		}
		log_printf("  pads, change %u: pad 0 %016llx, pad 5 %016llx\n", n, (unsigned long long)p[0],
		           (unsigned long long)p[5]);
	}
	check("all six pads, the testbench's pattern", ok);
	check("their change flags cleared by the reads", ((*IN_STATUS >> 8) & 0x3F) != 0x3F);
	*IN_IE = 2;
	end = skinkmax_mtime() + hz / 100;
	while (!((*IN_STATUS >> 8) & 1) && skinkmax_mtime() < end) {
	}
	check("the pads' interrupt", irq_line(SRC_INPUT));
	*IN_IE = 0;
}

#endif

// ---- 4. The sound ----

static uint32_t snd_n;   // the next frame's number: left n, right ~n

static uint64_t snd_pair(void)
{
	uint64_t a = (uint16_t)snd_n | (uint64_t)(uint16_t)~snd_n << 16;
	snd_n++;
	uint64_t b = (uint16_t)snd_n | (uint64_t)(uint16_t)~snd_n << 16;
	snd_n++;
	return a | b << 32;
}

static void test_sound(void)
{
	log_printf("The sound\n");
	*SND_CTRL = 0;
	snd_n = 0;
	check("empty", (*SND_STATUS & 0x7FF) == 0);
	for (int i = 0; i < 1024; i++) *SND_DATA = snd_pair();
	check("full: 1024 pairs waiting", (*SND_STATUS & 0x7FF) == 1024);
	*SND_DATA = 0x1234123412341234ull;   // dropped
	check("a pair more is dropped", (*SND_STATUS & 0x7FF) == 1024);

	*SND_MARK = 512;
	*SND_CTRL = 3;
	uint64_t m0 = skinkmax_mtime();
	uint32_t feeds = 0;
	while (snd_n < SOUND_FRAMES) {
		if (!irq_line(SRC_SOUND)) continue;
		uint32_t room = 1024 - (uint32_t)(*SND_STATUS & 0x7FF);
		for (uint32_t i = 0; i < room && snd_n < SOUND_FRAMES; i++) *SND_DATA = snd_pair();
		feeds++;
	}
	uint64_t st = *SND_STATUS;
	check("never ran dry while fed", !(st >> 32 & 1));
	// Till it's all played: the frames left, at 48 kHz, and a bit
	uint64_t end = skinkmax_mtime() + (uint64_t)(2048 + 100) * hz / 48000;
	while (*SND_PLAYED < SOUND_FRAMES && skinkmax_mtime() < end) {
	}
	uint64_t m1 = skinkmax_mtime();
	uint64_t played = *SND_PLAYED;
	check("all played", played == SOUND_FRAMES);
	// The first frame went at the first 48 kHz tick after play, the last at
	// the tick that made played reach SOUND_FRAMES
	uint64_t want = (uint64_t)SOUND_FRAMES * hz / 48000;
	log_printf("  %u frames in %llu mtime ticks, %llu at 48 kHz exactly; fed %u times\n", SOUND_FRAMES,
	           (unsigned long long)(m1 - m0), (unsigned long long)want, feeds);
	check("at 48 kHz (within 2 frames)", m1 - m0 + 2 * hz / 48000 >= want && m1 - m0 <= want + 2 * hz / 48000);
	wait_us(100);
	check("then ran dry", (*SND_STATUS >> 32) & 1);
	*SND_CTRL = 0;
	check("stopping empties it", (*SND_STATUS & 0x7FF) == 0 && *SND_PLAYED == 0);
}

#ifndef DEVTEST_SIM
// ---- On the board: a tone, then whatever's typed, moved or pressed ----

// A 750 Hz square wave (64 frames a period), quarter volume, for 2 s
static void tone(void)
{
	log_printf("A 750 Hz tone, 2 s\n");
	*SND_CTRL = 0;
	*SND_MARK = 512;
	*SND_CTRL = 1;
	for (uint32_t f = 0; f < 96000; f += 2) {
		while ((*SND_STATUS & 0x7FF) == 1024) {
		}
		uint16_t v = (f & 32) ? 0x2000 : 0xE000;
		uint64_t fr = v | (uint64_t)v << 16;
		*SND_DATA = fr | fr << 32;
	}
	while (*SND_PLAYED < 96000) {
	}
	*SND_CTRL = 0;
}

static void watch(void)
{
	log_printf("30 s: type, move the mouse, press pad buttons\n");
	uint64_t p[6];
	for (int i = 0; i < 6; i++) p[i] = *IN_PAD(i);
	(void)*IN_MOUSE;
	uint64_t end = skinkmax_mtime() + 30 * hz;
	while (skinkmax_mtime() < end) {
		uint32_t d = *KBD_DATA;
		if (d >> 16) log_printf("  key byte %02x\n", d & 0xFF);
		if (*IN_STATUS & 1) {
			uint64_t m = *IN_MOUSE;
			log_printf("  mouse: right %d, up %d, wheel %d, buttons %x, extra %02x\n", (int16_t)m,
			           (int16_t)(m >> 16), (int16_t)(m >> 32), (unsigned)(m >> 48) & 0xFF,
			           (unsigned)(m >> 56));
		}
		uint64_t s = *IN_STATUS >> 8;
		for (int i = 0; i < 6; i++)
			if (s >> i & 1) {
				uint64_t v = *IN_PAD(i);
				if (v != p[i]) log_printf("  pad %d: %016llx\n", i, (unsigned long long)v);
				p[i] = v;
			}
		wait_us(10000);
	}
}
#endif

// ---- 5. The DDR3 port's counters ----

#define LINE   64
#define SWEEP  65536
#define DCACHE (16 * 1024)   // the data cache's size, as rtl/vexii/generate.sh makes it
#define SWEEP_LINES  (SWEEP / LINE)
#define DCACHE_LINES (DCACHE / LINE)
static uint8_t sweep_a[SWEEP] __attribute__((aligned(LINE)));
static uint8_t sweep_b[SWEEP] __attribute__((aligned(LINE)));
static uint8_t sweep_c[SWEEP] __attribute__((aligned(LINE)));

static void stats(uint64_t *s)
{
	for (int i = 0; i < NSTAT; i++) s[i] = MS(i);
}

static int near(uint64_t got, uint64_t want, uint64_t slack)
{
	return got + slack >= want && got <= want + slack;
}

static void test_memstat(void)
{
	log_printf("5. The DDR3 port's counters\n");
	uint64_t s0[NSTAT], s1[NSTAT], d[NSTAT];
	uint64_t sum = 0;

	// B written a word a line: the data cache ends full of B's lines, all
	// dirty (read again, they'd come back clean)
	for (int i = 0; i < SWEEP; i += LINE) *(volatile uint64_t *)&sweep_b[i] = (uint64_t)i;

	stats(s0);
	uint64_t x0 = MS(CYCLES);
	uint64_t c0 = skinkmax_cycles();
	for (int i = 0; i < SWEEP; i += LINE) sum += *(volatile uint64_t *)&sweep_a[i];
	uint64_t x1 = MS(CYCLES);
	uint64_t c1 = skinkmax_cycles();
	stats(s1);
	for (int i = 0; i < NSTAT; i++) d[i] = s1[i] - s0[i];
	log_printf("  reading 64 KB: %llu data refills, %llu write-backs, %llu cycles\n",
	           (unsigned long long)d[DATA_REFILLS], (unsigned long long)d[WRITEBACKS],
	           (unsigned long long)d[CYCLES]);
	check("a refill a line, a few either way", near(d[DATA_REFILLS], SWEEP_LINES, 6));
	check("the cache's lines written back, a few either way", near(d[WRITEBACKS], DCACHE_LINES, 6));
	// CYCLES read just before mcycle at both ends
	log_printf("  CYCLES counted %llu, mcycle %llu\n", (unsigned long long)(x1 - x0),
	           (unsigned long long)(c1 - c0));
	check("CYCLES counts with mcycle", near(x1 - x0, c1 - c0, 16));
	check("each refill waited at least its 8 beats", d[DATA_WAIT] >= 8 * d[DATA_REFILLS]);
	check("REFILL_WAIT covers both caches' waits, and no more",
	      d[REFILL_WAIT] >= d[DATA_WAIT] && d[REFILL_WAIT] >= d[FETCH_WAIT] &&
	          d[REFILL_WAIT] <= d[DATA_WAIT] + d[FETCH_WAIT]);
	check("BUSY covers the refills' and write-backs' transfers",
	      d[BUSY] >= 8 * (d[DATA_REFILLS] + d[WRITEBACKS]) && d[BUSY] <= d[CYCLES]);
	if (d[DATA_REFILLS])
		log_printf("  a data refill waited %llu.%02llu cycles on average\n",
		           (unsigned long long)(d[DATA_WAIT] / d[DATA_REFILLS]),
		           (unsigned long long)(d[DATA_WAIT] * 100 / d[DATA_REFILLS] % 100));

	// C written a word a line: each write refills its line; A's lines are
	// clean, so only C's own lines, pushed out, are written back
	stats(s0);
	for (int i = 0; i < SWEEP; i += LINE) *(volatile uint64_t *)&sweep_c[i] = (uint64_t)i;
	stats(s1);
	for (int i = 0; i < NSTAT; i++) d[i] = s1[i] - s0[i];
	log_printf("  writing 64 KB: %llu data refills, %llu write-backs\n",
	           (unsigned long long)d[DATA_REFILLS], (unsigned long long)d[WRITEBACKS]);
	check("a refill a line, a few either way", near(d[DATA_REFILLS], SWEEP_LINES, 6));
	check("the written lines that don't fit written back, a few either way",
	      near(d[WRITEBACKS], SWEEP_LINES - DCACHE_LINES, 12));
	check("WRITEBACK_WAIT at least 8 beats each", d[WRITEBACK_WAIT] >= 8 * d[WRITEBACKS]);
	(void)sum;
}

int main(void)
{
	hz = skinkmax_timebase();
	log_printf("Skink Max: the clock, keyboard, mouse, pads and sound\n");
	test_rtc();
	test_kbd();
#ifdef DEVTEST_SIM
	test_input();
#endif
	test_sound();
	test_memstat();
#ifndef DEVTEST_SIM
	tone();
	watch();
#endif
	log_printf("%d wrong\nDone.\n", failures);
	return 0;
}
