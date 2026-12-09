/*
 * SPDX-License-Identifier: BSD-2-Clause
 *
 * Skink Max's OpenSBI console: text on the framebuffer, and each character
 * into the bring-up log as well (rtl/skinkmax_io.sv). There's no serial
 * port. Linux prints through it with earlycon=sbi until its own framebuffer
 * console takes the screen.
 *
 * The screen: 640x480 RGB565 at the bottom of the SDRAM, 80 columns by 60
 * rows of 8x8 characters. The SDRAM is uncached and slow to read, so the
 * console keeps its own copy of the text and never reads the screen back:
 * a scroll redraws each row from the copy, as far along as the old or new
 * text reaches.
 */

#include <sbi/sbi_console.h>
#include <sbi/sbi_types.h>

#include "../../lib/font8x8_basic.h"	/* public domain, see sw/fbtest/Makefile */

#define LOG		((volatile u8 *)0x10000000)

#define VIDEO_MODE	((volatile u64 *)0x10001000)
#define VIDEO_BASE	((volatile u64 *)0x10001008)
#define VIDEO_PITCH	((volatile u64 *)0x10001010)
#define VIDEO_LINES	((volatile u64 *)0x10001018)
#define VIDEO_RGB565	1
#define VIDEO_ON	8

#define SCREEN		0x60000000UL
#define WIDTH		640
#define HEIGHT		480
#define PITCH		(WIDTH * 2)
#define COLS		(WIDTH / 8)
#define ROWS		(HEIGHT / 8)

#define FG		0xAD55UL	/* VGA's light grey, 0xAAAAAA */
#define BG		0x0000UL

static char text[ROWS][COLS];
static int len[ROWS];		/* how far each row's text reaches */
static int row, col;

/* Four pixels, bits 0-3 of bits (bit 0 leftmost), as one 64-bit word */
static u64 four(unsigned bits)
{
	u64 w = 0;
	for (int i = 0; i < 4; i++)
		w |= (bits >> i & 1 ? FG : BG) << (16 * i);
	return w;
}

static void draw(int r, int c, char ch)
{
	const char *glyph = font8x8_basic[(unsigned char)ch & 0x7F];
	volatile u64 *p = (volatile u64 *)(SCREEN + (unsigned long)r * 8 * PITCH + c * 16);
	for (int y = 0; y < 8; y++) {
		unsigned bits = (unsigned char)glyph[y];
		p[0] = four(bits);
		p[1] = four(bits >> 4);
		p += PITCH / 8;
	}
}

static void scroll(void)
{
	for (int r = 0; r < ROWS; r++) {
		int old = len[r];
		int now = r + 1 < ROWS ? len[r + 1] : 0;
		for (int c = 0; c < COLS; c++)
			text[r][c] = r + 1 < ROWS ? text[r + 1][c] : ' ';
		for (int c = 0; c < (old > now ? old : now); c++)
			draw(r, c, text[r][c]);
		len[r] = now;
	}
}

static void newline(void)
{
	col = 0;
	if (row + 1 < ROWS)
		row++;
	else
		scroll();
}

static void skinkmax_putc(char ch)
{
	*LOG = (u8)ch;

	switch (ch) {
	case '\n':
		newline();
		return;
	case '\r':
		col = 0;
		return;
	case '\t':
		do
			skinkmax_putc(' ');
		while (col % 8);
		return;
	}
	if ((unsigned char)ch < 0x20 || (unsigned char)ch > 0x7E)
		return;
	if (col == COLS)
		newline();
	text[row][col] = ch;
	draw(row, col, ch);
	col++;
	if (col > len[row])
		len[row] = col;
}

static struct sbi_console_device skinkmax_console = {
	.name = "skinkmax",
	.console_putc = skinkmax_putc,
};

void skinkmax_console_init(void)
{
	volatile u64 *p = (volatile u64 *)SCREEN;
	for (unsigned long i = 0; i < (unsigned long)PITCH * HEIGHT / 8; i++)
		p[i] = 0;
	for (int r = 0; r < ROWS; r++)
		for (int c = 0; c < COLS; c++)
			text[r][c] = ' ';

	*VIDEO_BASE = SCREEN;
	*VIDEO_PITCH = PITCH;
	*VIDEO_LINES = HEIGHT;
	*VIDEO_MODE = VIDEO_RGB565 | VIDEO_ON;

	sbi_console_set_device(&skinkmax_console);
}
