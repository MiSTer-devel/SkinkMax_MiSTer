// Skink Max bring-up step 2: the framebuffer in the SDRAM (docs/skink-max.md).
//
// Results go to the log (tools/readlog.sh); the screens go to the screen.
//
// 1. The SDRAM: every 64-bit word written with a pattern made from its
//    address, then read back and checked, timed both ways. Then stores of
//    each size (byte, half, word) in one word, read back as a whole word.
// 2. The frame rate: vblanks counted against mtime.
// 3. A test card in each mode: XRGB8888, RGB565 and 8-bit indexed at
//    640x480, then indexed at 320x240 and 320x200, doubled. Each is drawn in
//    RAM and copied to the SDRAM (that copy timed), then shown.
// 4. Page flipping: a square bouncing round a 320x240 indexed screen, drawn
//    into the hidden one of two buffers each frame and flipped at vblank.
//
// Then "Done." and, on hardware, the screens again and again.
//
// The test card, for W x H pixels: a dark grey ground; eight colour bars
// across from H/8 to H/2 (white, yellow, cyan, green, magenta, red, blue,
// black); four ramps from 0 to 255 across the width (red, green, blue, grey),
// ramp r from 9H/16 + rH/12, H/16 high; a patch of single pixels in a
// checkerboard, white and black, in the bottom right corner (W-64 to W-8,
// H-40 to H-8); the mode's name at the top left; and a one-pixel white
// border round the edge. sim/check_frames.py checks the simulation's frames
// against this description.
#include <stddef.h>
#include <stdint.h>
#include "font8x8_basic.h"
#include "log.h"
#include "skinkmax.h"

#ifdef FBTEST_SIM
#define HOLD_MS    0      // each screen shown for one frame
#define FLIPS      3
#define RATE_VBL   2
#else
#define HOLD_MS    3000
#define FLIPS      300
#define RATE_VBL   120
#endif

#define DRAW_BUF   ((uint8_t *)0x81000000)    // the picture, drawn in RAM
#define SCREEN_A   (SKINKMAX_SDRAM)
#define SCREEN_B   (SKINKMAX_SDRAM + (2ul << 20))

static uint64_t timebase;

// ---- Time ----
static uint64_t now(void) { return skinkmax_mtime(); }

// Microseconds since t0
static uint64_t us_since(uint64_t t0) { return (now() - t0) * 1000000 / timebase; }

// "123.45"
static void print_fixed2(uint64_t hundredths)
{
	log_printf("%lu.%02lu", hundredths / 100, hundredths % 100);
}

// MB/s (2^20 bytes), to two places
static void print_rate(uint64_t bytes, uint64_t us)
{
	if (us == 0) us = 1;
	print_fixed2(bytes * 100 * 1000000 / us / (1u << 20));
	log_printf(" MB/s");
}

// ---- 1. The SDRAM ----

static uint64_t pattern(uint64_t a, uint64_t seed)
{
	uint64_t z = a + seed * 0x9E3779B97F4A7C15ull;
	z = (z ^ (z >> 30)) * 0xBF58476D1CE4E5B9ull;
	z = (z ^ (z >> 27)) * 0x94D049BB133111EBull;
	return z ^ (z >> 31);
}

struct span {
	uint64_t start, len;
};

static const struct span spans[] = {
#ifdef FBTEST_SIM
	// The simulation's: each chip's ends, and across from one to the other
	{0, 16u << 10},
	{(64u << 20) - (16u << 10), 32u << 10},
	{(128u << 20) - (16u << 10), 16u << 10},
#else
	{0, SKINKMAX_SDRAM_SIZE},
#endif
};
#define NSPANS (sizeof spans / sizeof spans[0])

static void test_sdram(void)
{
	uint64_t bytes = 0, errors = 0;
	for (unsigned s = 0; s < NSPANS; s++) bytes += spans[s].len;

	uint64_t t0 = now();
	for (unsigned s = 0; s < NSPANS; s++) {
		volatile uint64_t *p = (volatile uint64_t *)(SKINKMAX_SDRAM + spans[s].start);
		for (uint64_t i = 0; i < spans[s].len / 8; i++) p[i] = pattern(spans[s].start + 8 * i, 1);
	}
	uint64_t wr_us = us_since(t0);

	t0 = now();
	for (unsigned s = 0; s < NSPANS; s++) {
		volatile uint64_t *p = (volatile uint64_t *)(SKINKMAX_SDRAM + spans[s].start);
		for (uint64_t i = 0; i < spans[s].len / 8; i++) {
			uint64_t a = spans[s].start + 8 * i;
			uint64_t got = p[i], want = pattern(a, 1);
			if (got != want) {
				if (errors < 8)
					log_printf("  bad at %08lx: %016lx, not %016lx\n", (unsigned long)(SKINKMAX_SDRAM + a),
					           got, want);
				errors++;
			}
		}
	}
	uint64_t rd_us = us_since(t0);

	log_printf("SDRAM, %luK: %lu errors\n", bytes >> 10, errors);
	log_printf("  write ");
	print_rate(bytes, wr_us);
	log_printf("\n  read  ");
	print_rate(bytes, rd_us);
	log_printf("\n");

	// Stores of each size into one word
	volatile uint64_t *w = (volatile uint64_t *)SKINKMAX_SDRAM;
	volatile uint8_t *b = (volatile uint8_t *)SKINKMAX_SDRAM;
	volatile uint16_t *h = (volatile uint16_t *)SKINKMAX_SDRAM;
	volatile uint32_t *x = (volatile uint32_t *)SKINKMAX_SDRAM;
	int bad = 0;
	*w = 0;
	for (int i = 0; i < 8; i++) b[i] = (uint8_t)(0x11 * (i + 1));
	bad |= *w != 0x8877665544332211ull;
	h[1] = 0xBEEF;
	bad |= *w != 0x88776655BEEF2211ull;
	x[1] = 0xCAFEF00D;
	bad |= *w != 0xCAFEF00DBEEF2211ull;
	bad |= b[5] != 0xF0 || h[3] != 0xCAFE || x[0] != 0xBEEF2211;
	log_printf("  byte, half and word stores: %s\n", bad ? "WRONG" : "right");
}

// ---- 2. The frame rate ----

static void clear_vblank(void) { *VIDEO_STATUS = VIDEO_STATUS_VBLANK; }

static void wait_vblank(void)
{
	clear_vblank();
	while (!(*VIDEO_STATUS & VIDEO_STATUS_VBLANK)) {
	}
}

static void frame_rate(void)
{
	wait_vblank();
	uint64_t t0 = now();
	for (int i = 0; i < RATE_VBL; i++) wait_vblank();
	uint64_t ticks = now() - t0;
	log_printf("Frame rate: ");
	print_fixed2(RATE_VBL * timebase * 100 / ticks);
	log_printf(" Hz (%d vblanks)\n", RATE_VBL);
}

// ---- 3. The test card ----

enum { C_GROUND, C_BORDER, C_TEXT, C_BAR = 8 };
static const uint32_t named[] = {
	[C_GROUND] = 0x202020,
	[C_BORDER] = 0xFFFFFF,
	[C_TEXT] = 0xFFC000,
	[C_BAR + 0] = 0xFFFFFF,
	[C_BAR + 1] = 0xFFFF00,
	[C_BAR + 2] = 0x00FFFF,
	[C_BAR + 3] = 0x00FF00,
	[C_BAR + 4] = 0xFF00FF,
	[C_BAR + 5] = 0xFF0000,
	[C_BAR + 6] = 0x0000FF,
	[C_BAR + 7] = 0x000000,
};
#define NNAMED (sizeof named / sizeof named[0])
// 8-bit indexed: the named colours at their own indices, then each ramp in
// 48 steps from index 64 (red, green, blue, grey)
#define RAMP_STEPS 48
#define RAMP_BASE  64

struct surface {
	unsigned fmt, w, h, pitch;
	uint8_t *mem;
};

static uint32_t rgb565(uint32_t rgb)
{
	return ((rgb >> 8) & 0xF800) | ((rgb >> 5) & 0x07E0) | ((rgb >> 3) & 0x001F);
}

static void put(const struct surface *s, unsigned x, unsigned y, uint32_t index, uint32_t rgb)
{
	uint8_t *row = s->mem + (size_t)y * s->pitch;
	switch (s->fmt) {
	case VIDEO_C8: row[x] = (uint8_t)index; break;
	case VIDEO_RGB565: ((uint16_t *)row)[x] = (uint16_t)rgb565(rgb); break;
	default: ((uint32_t *)row)[x] = rgb; break;
	}
}

static void put_named(const struct surface *s, unsigned x, unsigned y, unsigned c)
{
	put(s, x, y, c, named[c]);
}

static void rect(const struct surface *s, unsigned x0, unsigned y0, unsigned x1, unsigned y1, unsigned c)
{
	uint32_t rgb = named[c], v565 = rgb565(rgb);
	for (unsigned y = y0; y < y1; y++) {
		uint8_t *row = s->mem + (size_t)y * s->pitch;
		switch (s->fmt) {
		case VIDEO_C8:
			for (unsigned x = x0; x < x1; x++) row[x] = (uint8_t)c;
			break;
		case VIDEO_RGB565:
			for (unsigned x = x0; x < x1; x++) ((uint16_t *)row)[x] = (uint16_t)v565;
			break;
		default:
			for (unsigned x = x0; x < x1; x++) ((uint32_t *)row)[x] = rgb;
			break;
		}
	}
}

static void text(const struct surface *s, unsigned x0, unsigned y0, unsigned scale, const char *str)
{
	for (; *str; str++, x0 += 8 * scale)
		for (unsigned r = 0; r < 8 * scale; r++)
			for (unsigned c = 0; c < 8 * scale; c++)
				if (font8x8_basic[(unsigned char)*str & 0x7F][r / scale] >> (c / scale) & 1)
					put_named(s, x0 + c, y0 + r, C_TEXT);
}

static void set_palette(void)
{
	for (unsigned i = 0; i < NNAMED; i++) VIDEO_PALETTE[i] = named[i];
	for (unsigned r = 0; r < 4; r++)
		for (unsigned i = 0; i < RAMP_STEPS; i++) {
			uint32_t v = i * 255 / (RAMP_STEPS - 1);
			uint32_t rgb = r == 0 ? v << 16 : r == 1 ? v << 8 : r == 2 ? v : v * 0x010101;
			VIDEO_PALETTE[RAMP_BASE + r * RAMP_STEPS + i] = rgb;
		}
}

static void draw_card(const struct surface *s, const char *name)
{
	unsigned w = s->w, h = s->h;
	rect(s, 0, 0, w, h, C_GROUND);
	for (unsigned k = 0; k < 8; k++) rect(s, k * w / 8, h / 8, (k + 1) * w / 8, h / 2, C_BAR + k);
	for (unsigned r = 0; r < 4; r++) {
		unsigned y0 = 9 * h / 16 + r * h / 12;
		for (unsigned x = 0; x < w; x++) {
			uint32_t level = x * 256 / w;
			uint32_t rgb = r == 0 ? level << 16 : r == 1 ? level << 8 : r == 2 ? level : level * 0x010101;
			uint32_t index = RAMP_BASE + r * RAMP_STEPS + level * RAMP_STEPS / 256;
			for (unsigned y = y0; y < y0 + h / 16; y++) put(s, x, y, index, rgb);
		}
	}
	for (unsigned y = h - 40; y < h - 8; y++)
		for (unsigned x = w - 64; x < w - 8; x++) put_named(s, x, y, (x ^ y) & 1 ? C_BORDER : C_BAR + 7);
	text(s, 4, 4, w >= 640 ? 2 : 1, name);
	rect(s, 0, 0, w, 1, C_BORDER);
	rect(s, 0, h - 1, w, h, C_BORDER);
	rect(s, 0, 0, 1, h, C_BORDER);
	rect(s, w - 1, 0, w, h, C_BORDER);
}

// RAM to the SDRAM, 64 bits at a time
static void copy_out(uint64_t to, const uint8_t *from, size_t bytes)
{
	volatile uint64_t *d = (volatile uint64_t *)to;
	const uint64_t *s = (const uint64_t *)from;
	for (size_t i = 0; i < bytes / 8; i++) d[i] = s[i];
}

// The buffer on the screen; pictures are drawn into the other
static uint64_t on_screen = SCREEN_B;
static uint64_t back_buffer(void) { return on_screen == SCREEN_A ? SCREEN_B : SCREEN_A; }

// The registers take effect at the next vblank; wait for it
static void show(unsigned mode, uint64_t base, unsigned pitch, unsigned lines)
{
	on_screen = base;
	*VIDEO_BASE = base;
	*VIDEO_PITCH = pitch;
	*VIDEO_LINES = lines;
	*VIDEO_MODE = mode | VIDEO_ON;
	while (*VIDEO_STATUS & VIDEO_STATUS_PENDING) {
	}
}

static void hold(void)
{
#if HOLD_MS
	uint64_t t0 = now();
	while (now() - t0 < HOLD_MS * timebase / 1000) {
	}
#else
	wait_vblank();   // a whole frame of it
	wait_vblank();
#endif
}

struct card {
	const char *name;
	unsigned fmt, doubled, lines;
};
static const struct card cards[] = {
	{"XRGB8888 640x480", VIDEO_XRGB8888, 0, 480},
	{"RGB565 640x480", VIDEO_RGB565, 0, 480},
	{"Indexed 640x480", VIDEO_C8, 0, 480},
	{"Indexed 320x240", VIDEO_C8, 1, 240},
	{"Indexed 320x200", VIDEO_C8, 1, 200},
};
#define NCARDS (sizeof cards / sizeof cards[0])

static void show_card(const struct card *c, int report)
{
	uint64_t screen = back_buffer();
	unsigned w = c->doubled ? 320 : 640;
	unsigned bpp = c->fmt == VIDEO_C8 ? 1 : c->fmt == VIDEO_RGB565 ? 2 : 4;
	struct surface s = {c->fmt, w, c->lines, w * bpp, DRAW_BUF};
	size_t bytes = (size_t)s.pitch * s.h;
	draw_card(&s, c->name);
	uint64_t t0 = now();
	copy_out(screen, DRAW_BUF, bytes);
	uint64_t us = us_since(t0);
	show(c->fmt | (c->doubled ? VIDEO_DOUBLED : 0), screen, s.pitch, s.h);
	if (report) {
		log_printf("%s: %luK copied in ", c->name, (uint64_t)bytes >> 10);
		print_fixed2(us / 10);
		log_printf(" ms, ");
		print_rate(bytes, us);
		log_printf("\n");
	}
	hold();
}

// ---- 4. Page flipping ----

static void flipping(int report)
{
	struct surface s = {VIDEO_C8, 320, 240, 320, DRAW_BUF};
	int x = 20, y = 30, dx = 3, dy = 2;
	uint32_t f0 = VIDEO_FRAMES(*VIDEO_STATUS);
	uint64_t t0 = now();
	for (int i = 0; i < FLIPS; i++) {
		rect(&s, 0, 0, 320, 240, C_GROUND);
		text(&s, 4, 4, 1, "Page flipping");
		rect(&s, (unsigned)x, (unsigned)y, (unsigned)x + 32, (unsigned)y + 32, C_BAR + 1 + (i / 30) % 6);
		rect(&s, 0, 0, 320, 1, C_BORDER);
		rect(&s, 0, 239, 320, 240, C_BORDER);
		rect(&s, 0, 0, 1, 240, C_BORDER);
		rect(&s, 319, 0, 320, 240, C_BORDER);
		uint64_t screen = back_buffer();
		copy_out(screen, DRAW_BUF, 320 * 240);
		show(VIDEO_C8 | VIDEO_DOUBLED, screen, 320, 240);
		x += dx;
		y += dy;
		if (x <= 1 || x + 32 >= 319) dx = -dx;
		if (y <= 1 || y + 32 >= 239) dy = -dy;
	}
	uint64_t ticks = now() - t0;
	uint32_t vblanks = VIDEO_FRAMES(*VIDEO_STATUS) - f0;
	if (report) {
		log_printf("Page flipping: %d flips in %u vblanks, ", FLIPS, vblanks);
		print_fixed2((uint64_t)FLIPS * timebase * 100 / ticks);
		log_printf(" flips/s\n");
	}
}

int main(void)
{
	timebase = skinkmax_timebase();
	log_printf("Skink Max bring-up 2\n\n");

	test_sdram();
	log_printf("\n");

	set_palette();
	frame_rate();
	log_printf("\n");

	for (unsigned i = 0; i < NCARDS; i++) show_card(&cards[i], 1);
	flipping(1);
	log_printf("\nDone.\n");

#ifndef FBTEST_SIM
	for (;;) {
		for (unsigned i = 0; i < NCARDS; i++) show_card(&cards[i], 0);
		flipping(0);
	}
#endif
	return 0;
}
