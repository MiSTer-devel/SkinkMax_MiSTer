// Skink Max's boot loader (docs/skink-max.md, "Booting"), the boot1.rom
// MiSTer loads: it reads SKINKMAX.BIN from the root of the card's first
// partition (FAT32) into the bottom of RAM and jumps to it. SKINKMAX.BIN is
// OpenSBI with the device tree and the kernel (sw/linux), so updating the
// system is copying one file onto the card, from any computer.
//
// What it does goes on the screen (8x8 text, as OpenSBI's console) and into
// the bring-up log. SKINKMAX.PIC, by it on the card (tools/mkpic.py), is a
// picture to show under the text, if it's there; a bar under that shows
// SKINKMAX.BIN loading.
#include <stddef.h>
#include <stdint.h>
#include "../lib/font8x8_basic.h"
#include "log.h"
#include "sd.h"
#include "skinkmax.h"

#define LOAD_ADDR  0x80000000ul
#define LOAD_MAX   0x0F000000ul   // up to the loader itself, 0x8F800000

void boot_jump(uint64_t addr);

// ---- The screen: 80x60 characters on 640x480 RGB565 ----

#define SCREEN  SKINKMAX_SDRAM
#define PITCH   1280
#define COLS    80
#define ROWS    60
static int row, col;

static uint64_t four(unsigned bits, uint64_t fg)
{
	uint64_t w = 0;
	for (int i = 0; i < 4; i++)
		if (bits >> i & 1) w |= fg << (16 * i);
	return w;
}

// A character at pixel (x, y), x a multiple of 4, on black
static void glyph(unsigned x, unsigned y, char ch, uint64_t fg)
{
	const char *g = font8x8_basic[(unsigned char)ch & 0x7F];
	volatile uint64_t *p = (volatile uint64_t *)(SCREEN + (uint64_t)y * PITCH + x * 2);
	for (int r = 0; r < 8; r++) {
		unsigned bits = (unsigned char)g[r];
		p[0] = four(bits, fg);
		p[1] = four(bits >> 4, fg);
		p += PITCH / 8;
	}
}

static void draw(char ch, uint64_t fg) { glyph(col * 8, row * 8, ch, fg); }

// A rectangle of one colour; x and w multiples of 4
static void fill(unsigned x, unsigned y, unsigned w, unsigned h, uint64_t c)
{
	uint64_t c4 = c | c << 16 | c << 32 | c << 48;
	for (unsigned j = 0; j < h; j++) {
		volatile uint64_t *p = (volatile uint64_t *)(SCREEN + (uint64_t)(y + j) * PITCH + x * 2);
		for (unsigned i = 0; i < w / 4; i++) p[i] = c4;
	}
}

// Text in a colour, to the screen (no scrolling: the loader says little)
// and the log
static void say_in(uint64_t fg, const char *s)
{
	for (; *s; s++) {
		log_printf("%c", *s);
		if (*s == '\n' || col == COLS) {
			col = 0;
			if (row < ROWS - 1) row++;
			if (*s == '\n') continue;
		}
		draw(*s, fg);
		col++;
	}
}

#define GREY  0xAD55ull   // VGA's light grey
#define RED   0xF800ull
#define GREEN 0x07E0ull
#define SAND  0xE50Eull   // the bar, the lizard's colour (0xE0A070)
#define DARK  0x52AAull   // VGA's dark grey

static char line[128];

static void fmt_u(char **p, uint64_t v)
{
	char d[24];
	int n = 0;
	do d[n++] = (char)('0' + v % 10); while (v /= 10);
	while (n) *(*p)++ = d[--n];
}

// "%s" and "%u" only, enough for the loader's lines
static const char *fmt(const char *f, uint64_t a, uint64_t b, uint64_t c)
{
	uint64_t args[3] = {a, b, c};
	int k = 0;
	char *p = line;
	for (; *f && p < line + sizeof line - 24; f++) {
		if (*f == '%' && f[1] == 'u') {
			fmt_u(&p, args[k++]);
			f++;
		} else if (*f == '%' && f[1] == 's') {
			for (const char *s = (const char *)args[k++]; *s; s++) *p++ = *s;
			f++;
		} else
			*p++ = *f;
	}
	*p = 0;
	return line;
}

// Text at a row and column, to the screen only
static void text_at(int r, int c, const char *s, uint64_t fg)
{
	for (; *s && c < COLS; s++, c++) glyph(c * 8, r * 8, *s, fg);
}

static void screen_init(void)
{
	volatile uint64_t *p = (volatile uint64_t *)SCREEN;
	for (unsigned i = 0; i < PITCH * 480 / 8; i++) p[i] = 0;
	*VIDEO_BASE = SCREEN;
	*VIDEO_PITCH = PITCH;
	*VIDEO_LINES = 480;
	*VIDEO_MODE = VIDEO_RGB565 | VIDEO_ON;
}

static void fail(const char *why)
{
	say_in(RED, why);
	say_in(RED, "\nBoot failed.\n");
	for (;;) __asm__ volatile("wfi");
}

// ---- The card's FAT32 partition ----

static uint8_t sec[512] __attribute__((aligned(8)));
static uint8_t fat_sec[512] __attribute__((aligned(8)));
static uint32_t fat_sec_lba = ~0u;
static uint32_t fat_lba, data_lba, spc, root_dir;

static uint16_t le16(const uint8_t *p) { return (uint16_t)(p[0] | p[1] << 8); }
static uint32_t le32(const uint8_t *p) { return (uint32_t)p[0] | (uint32_t)p[1] << 8 | (uint32_t)p[2] << 16 | (uint32_t)p[3] << 24; }

static void read_or_fail(uint32_t lba, uint8_t *buf)
{
	if (sd_read(lba, buf) != SD_OK) fail(fmt("Can't read the card's block %u.", lba, 0, 0));
}

static uint32_t next_cluster(uint32_t c)
{
	uint32_t lba = fat_lba + c / 128;
	if (lba != fat_sec_lba) {
		read_or_fail(lba, fat_sec);
		fat_sec_lba = lba;
	}
	return le32(fat_sec + (c % 128) * 4) & 0x0FFFFFFF;
}

static uint32_t cluster_lba(uint32_t c) { return data_lba + (c - 2) * spc; }

static int is_end(uint32_t c) { return c < 2 || c >= 0x0FFFFFF8; }

// A file in the root directory, by its 8.3 name ("SKINKMAXBIN"): its first
// cluster and its size; 0 if it isn't there
static int find(const char *name, uint32_t *first, uint32_t *size)
{
	for (uint32_t c = root_dir; !is_end(c); c = next_cluster(c)) {
		for (uint32_t s = 0; s < spc; s++) {
			read_or_fail(cluster_lba(c) + s, sec);
			for (int e = 0; e < 16; e++) {
				const uint8_t *d = sec + e * 32;
				if (d[0] == 0) return 0;
				if (d[0] == 0xE5 || (d[11] & 0x0F) == 0x0F || (d[11] & 0x18)) continue;
				int same = 1;
				for (int i = 0; i < 11; i++) same &= d[i] == (uint8_t)name[i];
				if (same) {
					*first = (uint32_t)le16(d + 20) << 16 | le16(d + 26);
					*size = le32(d + 28);
					return 1;
				}
			}
		}
	}
	return 0;
}

// A file's first blocks blocks into dst, whole blocks (the last one's
// slack too, past the file's end), a run of clusters that follow each
// other on the card at a time; each, if not null, told how many have come
static uint32_t run_start;
static void (*file_each)(uint32_t done);
static void run_each(uint32_t got) { file_each(run_start + got); }

static void load(const char *name, uint32_t first, uint32_t blocks, uint8_t *dst,
		 void (*each)(uint32_t done))
{
	file_each = each;
	uint32_t done = 0, c = first;
	while (done < blocks) {
		if (is_end(c)) fail(fmt("%s ends early on the card.", (uint64_t)name, 0, 0));
		uint32_t lba = cluster_lba(c), n = spc;
		for (;;) {
			c = next_cluster(c);
			if (done + n >= blocks || n + spc > 65535 || is_end(c) || cluster_lba(c) != lba + n)
				break;
			n += spc;
		}
		if (n > blocks - done) n = blocks - done;
		run_start = done;
		if (sd_read_blocks(lba, n, dst + (uint64_t)done * 512, each ? run_each : 0) != SD_OK)
			fail(fmt("Can't read the card's blocks %u to %u.", lba, lba + n - 1, 0));
		done += n;
	}
}

// ---- The picture, and the bar under it ----

#define PIC_Y   (6 * 8)   // under the text
#define PIC_MAXW 640
#define PIC_MAXH 360

// SKINKMAX.PIC, if it's there and right, centred under the text; the
// picture's height, or 0
static unsigned picture(void)
{
	uint32_t first, size;
	if (!find("SKINKMAXPIC", &first, &size)) return 0;
	if (size < 16 || size > 16 + PIC_MAXW * PIC_MAXH * 2) {
		log_printf("SKINKMAX.PIC is the wrong size\n");
		return 0;
	}
	const uint8_t *p = (const uint8_t *)LOAD_ADDR;
	load("SKINKMAX.PIC", first, (size + 511) / 512, (uint8_t *)LOAD_ADDR, 0);
	unsigned w = le16(p + 8), h = le16(p + 10);
	int magic = 1;
	for (int i = 0; i < 8; i++) magic &= p[i] == (uint8_t)"SKMXPIC1"[i];
	if (!magic || w == 0 || h == 0 || w > PIC_MAXW || h > PIC_MAXH || size < 16 + w * h * 2) {
		log_printf("SKINKMAX.PIC isn't a picture\n");
		return 0;
	}
	const uint16_t *src = (const uint16_t *)(p + 16);
	unsigned x0 = (640 - w) / 2;
	for (unsigned y = 0; y < h; y++) {
		volatile uint16_t *d = (volatile uint16_t *)(SCREEN + (uint64_t)(PIC_Y + y) * PITCH) + x0;
		for (unsigned x = 0; x < w; x++) d[x] = *src++;
	}
	log_printf("SKINKMAX.PIC, %u x %u\n", w, h);
	return h;
}

// The bar: from x 8 to 631, under the picture (or the text), its numbers
// on the row under it
#define BAR_X 8
#define BAR_W 624
#define BAR_H 6
static unsigned bar_y, bar_text_row, bar_done;
static uint32_t total_blocks;

static void progress(uint32_t done)
{
	unsigned w = (unsigned)((uint64_t)done * BAR_W / total_blocks) & ~3u;
	if (w <= bar_done && done != 0) return;
	if (w > bar_done) {
		fill(BAR_X + bar_done, bar_y, w - bar_done, BAR_H, SAND);
		bar_done = w;
	}
	uint32_t kb = total_blocks / 2;
	text_at(bar_text_row, 1, fmt("%u%   %u / %u KB   ", (uint64_t)done * 100 / total_blocks,
				     done < total_blocks ? done / 2 : kb, kb), GREY);
}

int main(void)
{
	screen_init();
	say_in(GREY, "Skink Max boot loader\n\n");

	struct sd_info card;
	switch (sd_init(&card)) {
	case SD_OK: break;
	case SD_NO_CARD: fail("No card in the I/O board's SD slot.");
	case SD_UNUSABLE: fail("The card won't run at 3.3 V.");
	default: fail("The card wouldn't start.");
	}
	say_in(GREY, fmt("Card: %s\n", (uint64_t)(card.block_addressed ? "SDHC/SDXC" : "SDSC"), 0, 0));

	// The partition table: the first partition, FAT32
	read_or_fail(0, sec);
	if (le16(sec + 510) != 0xAA55) fail("The card has no partition table.");
	uint8_t type = sec[446 + 4];
	uint32_t part = le32(sec + 446 + 8);
	if (type != 0x0B && type != 0x0C) fail("The card's first partition isn't FAT32.");

	read_or_fail(part, sec);
	if (le16(sec + 510) != 0xAA55 || le16(sec + 11) != 512 || le16(sec + 17) != 0)
		fail("The card's first partition isn't FAT32.");
	spc = sec[13];
	fat_lba = part + le16(sec + 14);
	data_lba = fat_lba + sec[16] * le32(sec + 36);
	root_dir = le32(sec + 44);

	uint32_t first, size;
	if (!find("SKINKMAXBIN", &first, &size)) fail("SKINKMAX.BIN isn't on the card's first partition.");
	if (size == 0 || size > LOAD_MAX - 512) fail("SKINKMAX.BIN is empty or too big.");

	say_in(GREY, fmt("Loading SKINKMAX.BIN, %u KB\n", (size + 1023) / 1024, 0, 0));
	unsigned h = picture();
	unsigned bar_row = h ? (PIC_Y + h + 16) / 8 : 5;
	bar_y = bar_row * 8 + 1;
	bar_text_row = bar_row + 1;
	total_blocks = (size + 511) / 512;
	fill(BAR_X, bar_y, BAR_W, BAR_H, DARK);
	progress(0);

	uint64_t t0 = skinkmax_mtime();
	load("SKINKMAX.BIN", first, total_blocks, (uint8_t *)LOAD_ADDR, progress);
	progress(total_blocks);
	row = bar_row + 3;
	col = 0;
	uint64_t us = (skinkmax_mtime() - t0) * 1000000 / skinkmax_timebase();
	if (us == 0) us = 1;
	say_in(GREY, fmt("Loaded in %u ms, %u KB/s", us / 1000, (uint64_t)size * 1000000 / 1024 / us, 0));
	if (sd_retries) say_in(GREY, fmt(", %u blocks read again", sd_retries, 0, 0));
	say_in(GREEN, "\nStarting it.\n");

	boot_jump(LOAD_ADDR);
	return 0;
}
