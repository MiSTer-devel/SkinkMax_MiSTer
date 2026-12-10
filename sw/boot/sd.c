// Skink Max's boot loader: the card in the I/O board's slot, in SPI mode,
// through the SPI controller (rtl/skinkmax_spi.sv), polled.
//
// The steps are ChaN's ("How to Use MMC/SDC", elm-chan.org/docs/mmc/mmc_e.html):
// 74 or more clocks with the card deselected, CMD0 into SPI mode, CMD8 to
// tell a version 2 card, ACMD41 until it's initialised, CMD58 for the OCR's
// CCS bit (block addressing, SDHC/SDXC), CMD16 for 512-byte blocks on older
// cards. That much goes byte by byte, through the controller's FIFOs.
//
// Reads go through its card engine instead, as Linux's driver's do: whole
// blocks, the engine checking each one's CRC16, into its two buffers in
// turn while the loader copies the other out. CMD17 reads a block, CMD18
// a run of them, which CMD12 then stops; a run costs the card's access
// time once, not once a block.
#include <stdint.h>
#include "sd.h"
#include "skinkmax.h"

#define DIV_INIT 87   // 70 MHz / (2 * 88): 398 kHz, under the 400 kHz limit
#define DIV_FAST 1    // 70 MHz / 4: 17.5 MHz, the controller's fastest

// The card's limits for the engine's waits (SD Physical Layer Simplified
// Specification 4.6.2): a read's data within 100 ms, a busy card within
// 250 ms; doubled
#define READ_MS 200
#define BUSY_MS 500

static int block_addressed;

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
	*SPI_IE = 0;
	*ENG_IE = 0;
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

// SCK bytes in ms milliseconds, for the engine's timeout. The controller
// runs at the CPU's clock, which mtime counts at.
static uint64_t bytes_in(unsigned ms)
{
	return skinkmax_timebase() / (2 * (DIV_FAST + 1)) / 8 * ms / 1000;
}

// The engine's operation, once it's finished
static uint64_t eng_finished(void)
{
	uint64_t s;
	while (!((s = *ENG_STATUS) & ENG_FINISHED)) {
	}
	return s;
}

static uint64_t eng_command(uint8_t index, uint32_t arg, uint64_t flags, unsigned ms)
{
	*ENG_TIMEOUT = bytes_in(ms);
	*ENG_CMD = ENG_COMMAND | flags | ENG_INDEX(index) | ENG_ARG(arg);
	return eng_finished();
}

// One try at n blocks (1-65535) into buf, which is 8-aligned
static int read_once(uint32_t lba, uint32_t n, uint8_t *buf, void (*each)(uint32_t done))
{
	uint32_t addr = block_addressed ? lba : lba * 512;
	select();
	uint64_t s = eng_command(n == 1 ? 17 : 18, addr, 0, READ_MS);
	if (ENG_ERR(s) || ENG_R1(s)) {
		deselect();
		return SD_READ_ERROR;
	}

	*ENG_BLKLEN = 512;
	*ENG_TIMEOUT = bytes_in(READ_MS);
	*ENG_CMD = ENG_READ | ENG_CHECK | ENG_BLOCKS(n);
	uint64_t *dst = (uint64_t *)buf;
	uint32_t got = 0;
	for (;;) {
		while (!((s = *ENG_STATUS) & (ENG_READY | ENG_FINISHED))) {
		}
		if (!(s & ENG_READY)) break;
		volatile uint64_t *src = ENG_BUF(ENG_CPU_BUF(s));
		for (int i = 0; i < 64; i++) *dst++ = src[i];
		*ENG_BUFDONE = 1;
		got++;
		if (each) each(got);
	}
	int e = ENG_ERR(s) == 0 && got == n ? SD_OK
	      : ENG_ERR(s) == 4 ? SD_CRC_ERROR : SD_READ_ERROR;

	// The data's good by its CRCs; the stop only has to leave the card
	// ready for the next command
	if (n > 1 && ENG_ERR(eng_command(12, 0, ENG_R1B, BUSY_MS)) && e == SD_OK)
		e = SD_READ_ERROR;
	deselect();
	return e;
}

unsigned sd_retries;

int sd_read_blocks(uint32_t lba, uint32_t n, uint8_t *buf, void (*each)(uint32_t done))
{
	int e = SD_OK;
	for (int i = 0; i < 4; i++) {
		e = read_once(lba, n, buf, each);
		if (e == SD_OK) return SD_OK;
		sd_retries++;
	}
	return e;
}

int sd_read(uint32_t lba, uint8_t *buf)
{
	return sd_read_blocks(lba, 1, buf, 0);
}
