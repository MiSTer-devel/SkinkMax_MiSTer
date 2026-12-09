// Skink Max's boot loader: the card in the I/O board's slot, in SPI mode,
// through the SPI controller (rtl/skinkmax_spi.sv), polled.
//
// The steps are ChaN's ("How to Use MMC/SDC", elm-chan.org/docs/mmc/mmc_e.html):
// 74 or more clocks with the card deselected, CMD0 into SPI mode, CMD8 to
// tell a version 2 card, ACMD41 until it's initialised, CMD58 for the OCR's
// CCS bit (block addressing, SDHC/SDXC), CMD16 for 512-byte blocks on older
// cards. A read is CMD17, the data token 0xFE, 512 bytes and their CRC16,
// which is checked.
#include <stdint.h>
#include "sd.h"
#include "skinkmax.h"

#define DIV_INIT 87   // 70 MHz / (2 * 88): 398 kHz, under the 400 kHz limit
#define DIV_FAST 1    // 70 MHz / 4: 17.5 MHz, the controller's fastest

static int block_addressed;
static uint16_t crc_table[256];

static void crc_init(void)
{
	for (int i = 0; i < 256; i++) {
		uint16_t c = (uint16_t)(i << 8);
		for (int b = 0; b < 8; b++) c = (c & 0x8000) ? (uint16_t)((c << 1) ^ 0x1021) : (uint16_t)(c << 1);
		crc_table[i] = c;
	}
}

static uint16_t crc16(const uint8_t *p, int n)
{
	uint16_t c = 0;
	while (n--) c = (uint16_t)((c << 8) ^ crc_table[(c >> 8) ^ *p++]);
	return c;
}

static uint8_t xfer(uint8_t b)
{
	uint32_t r;
	*SPI_TXDATA = b;
	while ((r = *SPI_RXDATA) & SPI_RX_EMPTY) {
	}
	return (uint8_t)r;
}

// n bytes in, sending 0xFF, eight at a time through the FIFOs
static void read_bytes(uint8_t *p, int n)
{
	while (n > 0) {
		int k = n < 8 ? n : 8;
		for (int i = 0; i < k; i++) *SPI_TXDATA = 0xFF;
		for (int i = 0; i < k; i++) {
			uint32_t r;
			while ((r = *SPI_RXDATA) & SPI_RX_EMPTY) {
			}
			*p++ = (uint8_t)r;
		}
		n -= k;
	}
}

static void select(void) { *SPI_CSMODE = SPI_CSMODE_HOLD; }

// Deselected, then a byte with the card deselected so it lets go of MISO
static void deselect(void)
{
	*SPI_CSMODE = SPI_CSMODE_OFF;
	xfer(0xFF);
}

// A command; its R1, or 0xFF if none came
static uint8_t cmd(uint8_t c, uint32_t arg, uint8_t crc)
{
	xfer(0xFF);
	xfer(0x40 | c);
	xfer((uint8_t)(arg >> 24));
	xfer((uint8_t)(arg >> 16));
	xfer((uint8_t)(arg >> 8));
	xfer((uint8_t)arg);
	xfer(crc);
	for (int i = 0; i < 10; i++) {
		uint8_t r = xfer(0xFF);
		if (!(r & 0x80)) return r;
	}
	return 0xFF;
}

static uint64_t now_us(void)
{
	return skinkmax_mtime() * 1000000 / skinkmax_timebase();
}

int sd_init(struct sd_info *info)
{
	crc_init();
	*SPI_IE = 0;
	*SPI_SCKDIV = DIV_INIT;
	*SPI_SCKMODE = 0;
	*SPI_CSDEF = 1;
	*SPI_FMT = 8u << 16;
	*SPI_CSMODE = SPI_CSMODE_OFF;
	for (int i = 0; i < 10; i++) xfer(0xFF);

	uint8_t r = 0xFF;
	for (int i = 0; i < 10 && r != 0x01; i++) {
		select();
		r = cmd(0, 0, 0x95);
		deselect();
	}
	if (r != 0x01) return SD_NO_CARD;

	select();
	r = cmd(8, 0x1AA, 0x87);
	uint8_t r7[4];
	read_bytes(r7, 4);
	deselect();
	int v2 = r == 0x01 && (r7[2] & 0x0F) == 0x01 && r7[3] == 0xAA;
	if (r == 0x01 && !v2) return SD_UNUSABLE;

	uint64_t t0 = now_us();
	do {
		select();
		cmd(55, 0, 0x01);
		r = cmd(41, v2 ? 1u << 30 : 0, 0x01);
		deselect();
	} while (r == 0x01 && now_us() - t0 < 1000000);
	if (r != 0x00) return SD_NO_INIT;

	block_addressed = 0;
	if (v2) {
		uint8_t ocr[4];
		select();
		r = cmd(58, 0, 0x01);
		read_bytes(ocr, 4);
		deselect();
		if (r != 0x00) return SD_NO_INIT;
		block_addressed = (ocr[0] & 0x40) != 0;
	}
	if (!block_addressed) {
		select();
		r = cmd(16, 512, 0x01);
		deselect();
		if (r != 0x00) return SD_NO_INIT;
	}
	info->v2 = v2;
	info->block_addressed = block_addressed;
	*SPI_SCKDIV = DIV_FAST;
	return SD_OK;
}

// One try at a block
static int read_once(uint32_t lba, uint8_t *buf)
{
	select();
	uint8_t r = cmd(17, block_addressed ? lba : lba * 512, 0x01);
	if (r != 0x00) {
		deselect();
		return SD_READ_ERROR;
	}
	uint8_t t = 0xFF;
	for (int i = 0; i < 100000 && t == 0xFF; i++) t = xfer(0xFF);
	if (t != 0xFE) {
		deselect();
		return SD_READ_ERROR;
	}
	uint8_t crc[2];
	read_bytes(buf, 512);
	read_bytes(crc, 2);
	deselect();
	return crc16(buf, 512) == (uint16_t)(crc[0] << 8 | crc[1]) ? SD_OK : SD_CRC_ERROR;
}

unsigned sd_retries;

int sd_read(uint32_t lba, uint8_t *buf)
{
	int e = SD_OK;
	for (int i = 0; i < 4; i++) {
		e = read_once(lba, buf);
		if (e == SD_OK) return SD_OK;
		sd_retries++;
	}
	return e;
}
