// Skink Max bring-up step 4: the card engine (rtl/skinkmax_spi.sv) against
// the card, in SPI mode (SD Physical Layer Simplified Specification,
// chapter 7). Results go to the log.
//
// What's right comes from outside the engine: the card itself (it checks
// CMD0's and CMD8's CRC7 always, every command's and written block's once
// CMD59 turns checking on, and answers R7 with the pattern sent), and the
// boot loader's byte-by-byte reads through the SiFive registers (../boot,
// sd.c), which load the system on the board.
//  1. Start-up through the engine: CMD0, CMD8 (R7), ACMD41, CMD58 (R3).
//  2. CMD9: the 16-byte CSD as a data block, its CRC16 checked; CMD13 (R2).
//  3. Single blocks (CMD17), and blocks in a row (CMD18, then CMD12, R1b),
//     the same as the byte path reads them.
//  4. Aborting a read the CPU stops taking, then reading again.
//  5. In the simulator: a block with a wrong CRC16 stops the read.
//  6. With the card checking CRCs: a block written (CMD24), blocks written
//     (CMD25, the stop token), each read back through the byte path.
//  7. The interrupt: the PLIC's source 2, pending, claimed and completed.
//  8. Speed: blocks in a row, read and written.
#include <stdint.h>
#include "log.h"
#include "sd.h"
#include "skinkmax.h"

#ifdef SDTEST_SIM
#define ROW      12        // blocks in a row
#define SPEED    16        // blocks for the speed check
#define SCRATCH  80000u    // blocks written here (inside the image)
#define BAD_CRC  3000u     // the block the card sends with a wrong CRC16
#else
#define ROW      64
#define SPEED    2048
#define SCRATCH  4194304u  // 2 GiB in, past Skink Max's partitions
#endif

// The PLIC, machine mode's context (rtl/skinkmax_plic.sv)
#define PLIC         0x0C000000ul
#define PRIORITY(n)  (*(volatile uint32_t *)(PLIC + 4 * (n)))
#define PENDING      (*(volatile uint32_t *)(PLIC + 0x1000))
#define ENABLE_M     (*(volatile uint32_t *)(PLIC + 0x2000))
#define THRESHOLD_M  (*(volatile uint32_t *)(PLIC + 0x200000))
#define CLAIM_M      (*(volatile uint32_t *)(PLIC + 0x200004))
#define SRC_SPI 2

static int failures;

static void check(const char *what, int ok)
{
	log_printf("%s: %s\n", what, ok ? "right" : "WRONG");
	if (!ok) failures++;
}

// ---- The byte path, for the chip select ----

static void byte_out(uint8_t b)
{
	*SPI_TXDATA = b;
	while (*SPI_RXDATA & SPI_RX_EMPTY) {
	}
}

static void select(void) { *SPI_CSMODE = SPI_CSMODE_HOLD; }

static void deselect(void)
{
	*SPI_CSMODE = SPI_CSMODE_OFF;
	byte_out(0xFF);
}

// ---- The engine ----

static uint64_t wait_done(void)
{
	uint64_t s;
	while ((s = *ENG_STATUS) & ENG_RUNNING) {
	}
	return s;
}

static uint64_t command(int index, uint32_t arg, uint64_t flags)
{
	*ENG_CMD = ENG_COMMAND | ENG_INDEX(index) | ENG_ARG(arg) | flags;
	return wait_done();
}

static int block_addressed;
static uint32_t addr(uint32_t lba) { return block_addressed ? lba : lba * 512; }

// n blocks from lba through the engine; the engine's error, or -1 if the
// command wasn't taken
static int eng_read(uint32_t lba, unsigned n, uint8_t *dst)
{
	select();
	uint64_t s = command(n > 1 ? 18 : 17, addr(lba), 0);
	if (ENG_ERR(s) || ENG_R1(s)) {
		deselect();
		return -1;
	}
	*ENG_BLKLEN = 512;
	*ENG_CMD = ENG_READ | ENG_CHECK | ENG_BLOCKS(n);
	int err = 0;
	for (unsigned i = 0; i < n; i++) {
		while (!((s = *ENG_STATUS) & ENG_READY) && (s & ENG_RUNNING)) {
		}
		if (!(s & ENG_READY)) {
			err = ENG_ERR(s);
			break;
		}
		volatile uint64_t *b = ENG_BUF(ENG_CPU_BUF(s));
		uint64_t *d = (uint64_t *)(dst + 512 * i);
		for (int w = 0; w < 64; w++) d[w] = b[w];
		*ENG_BUFDONE = 1;
	}
	s = wait_done();
	if (!err) err = ENG_ERR(s);
	if (n > 1) command(12, 0, ENG_R1B);
	deselect();
	return err;
}

static int eng_write(uint32_t lba, unsigned n, const uint8_t *src)
{
	select();
	uint64_t s = command(n > 1 ? 25 : 24, addr(lba), 0);
	if (ENG_ERR(s) || ENG_R1(s)) {
		deselect();
		return -1;
	}
	*ENG_BLKLEN = 512;
	*ENG_CMD = ENG_WRITE | (n > 1 ? ENG_MULTI : 0) | ENG_BLOCKS(n);
	int err = 0;
	for (unsigned i = 0; i < n; i++) {
		while (!((s = *ENG_STATUS) & ENG_READY) && (s & ENG_RUNNING)) {
		}
		if (!(s & ENG_READY)) {
			err = ENG_ERR(s);
			break;
		}
		volatile uint64_t *b = ENG_BUF(ENG_CPU_BUF(s));
		const uint64_t *d = (const uint64_t *)(src + 512 * i);
		for (int w = 0; w < 64; w++) b[w] = d[w];
		*ENG_BUFDONE = 1;
	}
	s = wait_done();
	if (!err) err = ENG_ERR(s);
	deselect();
	return err;
}

static int same(const uint8_t *a, const uint8_t *b, unsigned n)
{
	for (unsigned i = 0; i < n; i++)
		if (a[i] != b[i]) return 0;
	return 1;
}

static uint8_t got[SPEED * 512] __attribute__((aligned(8)));
static uint8_t want[ROW * 512] __attribute__((aligned(8)));

// The byte path's copy of blocks, for comparing
static int byte_read(uint32_t lba, unsigned n, uint8_t *dst)
{
	for (unsigned i = 0; i < n; i++)
		if (sd_read(lba + i, dst + 512 * i) != SD_OK) return 0;
	return 1;
}

static void fill(uint8_t *p, unsigned n, uint32_t seed)
{
	for (unsigned i = 0; i < n; i++) {
		seed = seed * 1103515245u + 12345u;
		p[i] = (uint8_t)(seed >> 16);
	}
}

int main(void)
{
	uint64_t s;
	*ENG_TIMEOUT = 2000000;   // about a second at 17.5 MHz

	log_printf("1. Start-up through the engine\n");
	*SPI_SCKDIV = 87;   // 398 kHz
	*SPI_CSMODE = SPI_CSMODE_OFF;
	for (int i = 0; i < 10; i++) byte_out(0xFF);
	select();
	s = command(0, 0, 0);
	check("CMD0: R1 idle", !ENG_ERR(s) && ENG_R1(s) == 0x01);
	s = command(8, 0x1AA, ENG_MORE4);
	check("CMD8: R7 echoes 0x1AA", !ENG_ERR(s) && ENG_R1(s) == 0x01 && (ENG_R3(s) & 0xFFF) == 0x1AA);
	int tries = 0;
	do {
		command(55, 0, 0);
		s = command(41, 1u << 30, 0);
	} while (ENG_R1(s) == 0x01 && ++tries < 2000);
	check("ACMD41: ready", !ENG_ERR(s) && ENG_R1(s) == 0x00);
	s = command(58, 0, ENG_MORE4);
	check("CMD58: R3, powered up", !ENG_ERR(s) && ENG_R1(s) == 0 && (ENG_R3(s) >> 31));
	block_addressed = (int)(ENG_R3(s) >> 30) & 1;
	log_printf("  OCR %08x, %s\n", ENG_R3(s), block_addressed ? "SDHC/SDXC" : "SDSC");
	deselect();

	// The byte path starts it again its own way, and leaves it at 17.5 MHz
	struct sd_info info;
	check("the byte path's start-up", sd_init(&info) == SD_OK && info.block_addressed == block_addressed);

	log_printf("2. Registers\n");
	select();
	s = command(9, 0, 0);
	*ENG_BLKLEN = 16;
	*ENG_CMD = ENG_READ | ENG_CHECK | ENG_BLOCKS(1);
	while (!((s = *ENG_STATUS) & ENG_READY) && (s & ENG_RUNNING)) {
	}
	uint8_t csd[16];
	for (int i = 0; i < 16; i++) csd[i] = ((volatile uint8_t *)ENG_BUF(ENG_CPU_BUF(s)))[i];
	*ENG_BUFDONE = 1;
	s = wait_done();
	deselect();
	check("CMD9: the CSD, CRC16 right", !ENG_ERR(s) && (csd[0] >> 6) == (block_addressed ? 1 : 0));
	select();
	s = command(13, 0, ENG_MORE1);
	deselect();
	check("CMD13: R2 all clear", !ENG_ERR(s) && ENG_R1(s) == 0 && ENG_R2(s) == 0);

	log_printf("3. Reading\n");
	static const uint32_t singles[] = {0, 1, 2048, 2049, 4097, 12345};
	int ok = 1;
	for (unsigned i = 0; i < sizeof singles / sizeof singles[0]; i++) {
		ok &= eng_read(singles[i], 1, got) == 0;
		ok &= byte_read(singles[i], 1, want) && same(got, want, 512);
	}
	check("single blocks, as the byte path reads them", ok);
	ok = eng_read(2048, ROW, got) == 0 && byte_read(2048, ROW, want) && same(got, want, ROW * 512);
	check("blocks in a row, as the byte path reads them", ok);

	log_printf("4. Aborting\n");
	select();
	s = command(18, addr(2048), 0);
	*ENG_BLKLEN = 512;
	*ENG_CMD = ENG_READ | ENG_CHECK | ENG_BLOCKS(100);
	while ((*ENG_COUNT & 0xFFFF) < 2) {
	}
	for (int i = 0; i < 1000; i++) (void)*ENG_STATUS;
	check("both buffers full, the engine waits", (*ENG_COUNT & 0xFFFF) == 2 && (*ENG_STATUS & ENG_RUNNING));
	*ENG_CMD = ENG_ABORT;
	s = wait_done();
	check("aborted", ENG_ERR(s) == 7 && (s & ENG_FINISHED));
	s = command(12, 0, ENG_R1B);
	deselect();
	check("CMD12 after it", !ENG_ERR(s) && ENG_R1(s) == 0);
	ok = eng_read(12345, 1, got) == 0 && byte_read(12345, 1, want) && same(got, want, 512);
	check("reading again", ok);

#ifdef SDTEST_SIM
	log_printf("5. A wrong CRC16\n");
	check("the read stops with a CRC error", eng_read(BAD_CRC, 1, got) == 4);
	ok = eng_read(BAD_CRC, 1, got) == 0 && byte_read(BAD_CRC, 1, want) && same(got, want, 512);
	check("read again, right", ok);
#endif

	log_printf("6. Writing, the card checking CRCs\n");
	select();
	s = command(59, 1, 0);
	deselect();
	check("CMD59: CRCs on", !ENG_ERR(s) && ENG_R1(s) == 0);
	fill(want, ROW * 512, SCRATCH ^ (uint32_t)skinkmax_cycles());
	check("a block written", eng_write(SCRATCH, 1, want) == 0);
	check("blocks written in a row", eng_write(SCRATCH + 1, ROW - 1, want + 512) == 0);
	select();
	s = command(13, 0, ENG_MORE1);
	deselect();
	check("CMD13 after: R2 all clear", !ENG_ERR(s) && ENG_R1(s) == 0 && ENG_R2(s) == 0);
	ok = eng_read(SCRATCH, ROW, got) == 0 && same(got, want, ROW * 512);
	check("read back through the engine", ok);
	select();
	s = command(59, 0, 0);
	deselect();
	ok = !ENG_ERR(s) && byte_read(SCRATCH, ROW, got) && same(got, want, ROW * 512);
	check("read back through the byte path", ok);

	log_printf("7. The interrupt\n");
	select();
	command(13, 0, ENG_MORE1);
	deselect();
	*ENG_IE = 0;
	check("finished, not enabled: not pending", !(PENDING & (1u << SRC_SPI)));
	*ENG_IE = 1;
	check("enabled: pending", PENDING & (1u << SRC_SPI));
	// Taken as a handler would: claimed, the engine's interrupt off,
	// completed
	PRIORITY(SRC_SPI) = 1;
	ENABLE_M = 1u << SRC_SPI;
	THRESHOLD_M = 0;
	uint32_t id = CLAIM_M;
	*ENG_IE = 0;
	CLAIM_M = id;
	check("claimed and completed: no longer pending", id == SRC_SPI && !(PENDING & (1u << SRC_SPI)));
	ENABLE_M = 0;

	log_printf("8. Speed\n");
	uint64_t t0 = skinkmax_mtime();
	int e = eng_read(4096, SPEED, got);
	uint64_t us = (skinkmax_mtime() - t0) * 1000000 / skinkmax_timebase();
	check("reading", e == 0);
	log_printf("  %u blocks read in %u us, %u KB/s\n", SPEED, (unsigned)us, (unsigned)((uint64_t)SPEED * 512 * 1000000 / 1024 / us));
	t0 = skinkmax_mtime();
	e = eng_write(SCRATCH, SPEED, got);
	us = (skinkmax_mtime() - t0) * 1000000 / skinkmax_timebase();
	check("writing", e == 0);
	log_printf("  %u blocks written in %u us, %u KB/s\n", SPEED, (unsigned)us, (unsigned)((uint64_t)SPEED * 512 * 1000000 / 1024 / us));

	log_printf(failures ? "\n%d WRONG.\n" : "\nAll right.\n", failures);
	log_printf("Done.\n");
	for (;;) __asm__ volatile("wfi");
}
