// Skink Max's boot loader (docs/skink-max.md, "Booting"), the boot1.rom
// MiSTer loads: it reads SKINKMAX.BIN from the root of the card's first
// partition (FAT32) into the bottom of RAM and jumps to it. SKINKMAX.BIN is
// OpenSBI with the device tree and the kernel (sw/linux), so updating the
// system is copying one file onto the card, from any computer.
//
// What it does goes on the screen (8x8 text, as OpenSBI's console) and into
// the bring-up log.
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

static void draw(char ch, uint64_t fg)
{
	const char *g = font8x8_basic[(unsigned char)ch & 0x7F];
	volatile uint64_t *p = (volatile uint64_t *)(SCREEN + (uint64_t)row * 8 * PITCH + col * 16);
	for (int y = 0; y < 8; y++) {
		unsigned bits = (unsigned char)g[y];
		p[0] = four(bits, fg);
		p[1] = four(bits >> 4, fg);
		p += PITCH / 8;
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

static uint8_t sec[512];
static uint8_t fat_sec[512];
static uint32_t fat_sec_lba = ~0u;
static uint32_t fat_lba, data_lba, spc;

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
	uint32_t dir = le32(sec + 44);

	// SKINKMAX.BIN in the root directory
	uint32_t first = 0, size = 0;
	int found = 0;
	for (uint32_t c = dir; !is_end(c) && !found; c = next_cluster(c)) {
		for (uint32_t s = 0; s < spc && !found; s++) {
			read_or_fail(cluster_lba(c) + s, sec);
			for (int e = 0; e < 16; e++) {
				const uint8_t *d = sec + e * 32;
				if (d[0] == 0) goto searched;
				if (d[0] == 0xE5 || (d[11] & 0x0F) == 0x0F || (d[11] & 0x18)) continue;
				int same = 1;
				for (int i = 0; i < 11; i++) same &= d[i] == (uint8_t)"SKINKMAXBIN"[i];
				if (same) {
					first = (uint32_t)le16(d + 20) << 16 | le16(d + 26);
					size = le32(d + 28);
					found = 1;
					break;
				}
			}
		}
	}
searched:
	if (!found) fail("SKINKMAX.BIN isn't on the card's first partition.");
	if (size == 0 || size > LOAD_MAX) fail("SKINKMAX.BIN is empty or too big.");

	// Into RAM, a cluster at a time
	say_in(GREY, fmt("Loading SKINKMAX.BIN, %u KB\n", (size + 1023) / 1024, 0, 0));
	uint64_t t0 = skinkmax_mtime();
	uint8_t *dst = (uint8_t *)LOAD_ADDR;
	uint32_t left = size;
	for (uint32_t c = first; left; c = next_cluster(c)) {
		if (is_end(c)) fail("SKINKMAX.BIN ends early on the card.");
		for (uint32_t s = 0; s < spc && left; s++) {
			if (left >= 512) {
				read_or_fail(cluster_lba(c) + s, dst);
				dst += 512;
				left -= 512;
			} else {
				read_or_fail(cluster_lba(c) + s, sec);
				for (uint32_t i = 0; i < left; i++) *dst++ = sec[i];
				left = 0;
			}
		}
	}
	uint64_t us = (skinkmax_mtime() - t0) * 1000000 / skinkmax_timebase();
	if (us == 0) us = 1;
	say_in(GREY, fmt("Loaded in %u ms, %u KB/s", us / 1000, (uint64_t)size * 1000000 / 1024 / us, 0));
	if (sd_retries) say_in(GREY, fmt(", %u blocks read again", sd_retries, 0, 0));
	say_in(GREEN, "\nStarting it.\n");

	boot_jump(LOAD_ADDR);
	return 0;
}
