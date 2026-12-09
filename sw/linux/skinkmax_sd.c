// SPDX-License-Identifier: GPL-2.0
/*
 * Skink Max's card: the SD card in the MiSTer I/O board's slot, in SPI mode,
 * through the card engine in Skink Max's SPI controller (rtl/skinkmax_spi.sv
 * in the core). The engine does whole commands and blocks, its CRCs
 * included, so this works a block at a time where mmc_spi over a plain SPI
 * controller works a byte at a time.
 *
 * What the MMC core gets back is what mmc_spi (drivers/mmc/host/mmc_spi.c)
 * gives it: R1 in resp[0] with its errors mapped the same way, R2's second
 * byte in resp[0] bits 15-8, R3's and R7's four bytes in resp[1], a stop
 * token after a multiple-block write rather than CMD12, and a request whose
 * data comes with a CRC error tried again (CMD12 first), up to 5 times.
 */
#include <linux/clk.h>
#include <linux/completion.h>
#include <linux/delay.h>
#include <linux/interrupt.h>
#include <linux/io.h>
#include <linux/mmc/core.h>
#include <linux/mmc/host.h>
#include <linux/mmc/mmc.h>
#include <linux/module.h>
#include <linux/of.h>
#include <linux/platform_device.h>
#include <linux/scatterlist.h>

/* The byte path (SiFive's registers) */
#define SCKDIV		0x00
#define SCKMODE		0x04
#define CSDEF		0x14
#define CSMODE		0x18
#define FMT		0x40
#define TXDATA		0x48
#define RXDATA		0x4C
#define IE		0x70
#define CSMODE_HOLD	2
#define CSMODE_OFF	3
#define RX_EMPTY	BIT(31)

/* The card engine */
#define ECMD		0x80
#define EBLKLEN		0x88
#define ETIMEOUT	0x90
#define ESTATUS		0x98
#define EBUFDONE	0xA0
#define EIE		0xA8
#define ECOUNT		0xB0
#define EBUF(i)		(0x400 + 0x200 * (i))

#define OP_ABORT	0ull
#define OP_COMMAND	1ull
#define OP_READ		2ull
#define OP_WRITE	3ull
#define F_R1B		BIT_ULL(3)
#define F_MORE1		(1ull << 4)
#define F_MORE4		(2ull << 4)
#define F_MULTI		BIT_ULL(6)
#define F_CHECK		BIT_ULL(7)
#define F_INDEX(n)	((u64)(n) << 8)
#define F_BLOCKS(n)	((u64)(n) << 16)
#define F_ARG(a)	((u64)(u32)(a) << 32)

#define S_RUNNING	BIT_ULL(0)
#define S_READY		BIT_ULL(1)
#define S_FINISHED	BIT_ULL(2)
#define S_CPU_BUF(s)	(((s) >> 3) & 1)
#define S_ERR(s)	(((s) >> 4) & 7)
#define S_R1(s)		((u8)((s) >> 8))
#define S_R2(s)		((u8)((s) >> 16))
#define S_R3(s)		((u32)((s) >> 32))

#define IE_FINISHED	BIT(0)
#define IE_READY	BIT(1)

enum {
	ERR_NONE, ERR_NO_R1, ERR_NO_TOKEN, ERR_TOKEN, ERR_CRC, ERR_REJECTED,
	ERR_BUSY, ERR_ABORTED,
};

/* The data response's codes (SD spec 7.3.3.1) */
#define RESPONSE_CRC_ERR	0x0B
#define RESPONSE_WRITE_ERR	0x0D

#define R1B_TIMEOUT_MS		3000	/* as mmc_spi */
#define BLOCKS_AT_ONCE		2048	/* 1M a request */

struct skinkmax_sd {
	struct mmc_host		*mmc;
	void __iomem		*base;
	unsigned long		rate;		/* the controller's clock */
	unsigned int		clock;		/* SCK */
	unsigned char		power_mode;
	struct completion	done;
	u8			bounce[512] __aligned(8);
};

static u64 status(struct skinkmax_sd *host)
{
	return readq(host->base + ESTATUS);
}

static irqreturn_t skinkmax_sd_irq(int irq, void *dev_id)
{
	struct skinkmax_sd *host = dev_id;
	u64 ie = readq(host->base + EIE);
	u64 s = status(host);
	u64 ip = (s & S_FINISHED ? IE_FINISHED : 0) | (s & S_READY ? IE_READY : 0);

	if (!(ie & ip))
		return IRQ_NONE;
	writeq(0, host->base + EIE);
	complete(&host->done);
	return IRQ_HANDLED;
}

/*
 * Waits for the engine to have finished, or (ready) for the CPU's buffer
 * to be ready or the engine to have stopped. A short wait is polled, as a
 * command takes microseconds; longer ones sleep until the interrupt.
 */
static u64 wait_for(struct skinkmax_sd *host, bool ready, unsigned int ms)
{
	u64 want = ready ? S_READY | S_FINISHED : S_FINISHED;
	u64 s;
	int i;

	for (i = 0; i < 20; i++) {
		s = status(host);
		if (s & want)
			return s;
		udelay(1);
	}
	reinit_completion(&host->done);
	writeq(ready ? IE_READY | IE_FINISHED : IE_FINISHED, host->base + EIE);
	if (!wait_for_completion_timeout(&host->done, msecs_to_jiffies(ms))) {
		writeq(0, host->base + EIE);
		s = status(host);
		if (s & want)
			return s;
		/* Gone wrong: stop it */
		writeq(OP_ABORT, host->base + ECMD);
		while (status(host) & S_RUNNING)
			cpu_relax();
		return status(host);
	}
	return status(host);
}

/* Bytes of SCK in ms milliseconds, for the engine's timeout */
static u64 bytes_in(struct skinkmax_sd *host, unsigned int ms)
{
	u64 clock = host->clock ? host->clock : host->rate / 4;

	return min_t(u64, clock / 8 * ms / 1000 + 1, U32_MAX);
}

/* Bytes through the byte path, sending 0xFF; the last one in */
static u8 byte_path(struct skinkmax_sd *host, unsigned int n, u8 out)
{
	u32 r = 0xFF;

	while (n--) {
		writel(out, host->base + TXDATA);
		while ((r = readl(host->base + RXDATA)) & RX_EMPTY)
			cpu_relax();
		out = 0xFF;
	}
	return r;
}

static void cs_on(struct skinkmax_sd *host)
{
	writel(CSMODE_HOLD, host->base + CSMODE);
}

/* The chip select off, and a byte so the card lets go of MISO */
static void cs_off(struct skinkmax_sd *host)
{
	writel(CSMODE_OFF, host->base + CSMODE);
	byte_path(host, 1, 0xFF);
}

static int r1_error(u8 r1)
{
	if (r1 & (R1_SPI_PARAMETER | R1_SPI_ADDRESS))
		return -EFAULT;
	if (r1 & R1_SPI_ILLEGAL_COMMAND)
		return -ENOSYS;
	if (r1 & R1_SPI_COM_CRC)
		return -EILSEQ;
	if (r1 & (R1_SPI_ERASE_SEQ | R1_SPI_ERASE_RESET))
		return -EIO;
	return 0;	/* R1_SPI_IDLE: it's starting up */
}

static int send_command(struct skinkmax_sd *host, struct mmc_command *cmd)
{
	u64 op = OP_COMMAND | F_INDEX(cmd->opcode) | F_ARG(cmd->arg);
	unsigned int ms = 100;
	u64 s;

	switch (mmc_spi_resp_type(cmd)) {
	case MMC_RSP_SPI_R1:
		break;
	case MMC_RSP_SPI_R1B:
		op |= F_R1B;
		ms = cmd->busy_timeout ? cmd->busy_timeout : R1B_TIMEOUT_MS;
		break;
	case MMC_RSP_SPI_R2:
		op |= F_MORE1;
		break;
	case MMC_RSP_SPI_R3:
		op |= F_MORE4;
		break;
	default:
		cmd->error = -EINVAL;
		return cmd->error;
	}

	writeq(bytes_in(host, ms), host->base + ETIMEOUT);
	writeq(op, host->base + ECMD);
	s = wait_for(host, false, ms + 1000);

	cmd->error = 0;
	switch (S_ERR(s)) {
	case ERR_NONE:
		break;
	case ERR_BUSY:
	case ERR_ABORTED:
		cmd->error = -ETIMEDOUT;
		break;
	default:	/* no R1 */
		cmd->error = -ETIMEDOUT;
		return cmd->error;
	}
	cmd->resp[0] = S_R1(s);
	if (mmc_spi_resp_type(cmd) == MMC_RSP_SPI_R2)
		cmd->resp[0] |= S_R2(s) << 8;
	if (mmc_spi_resp_type(cmd) == MMC_RSP_SPI_R3)
		cmd->resp[1] = S_R3(s);
	if (!cmd->error)
		cmd->error = r1_error(S_R1(s));
	return cmd->error;
}

/* A multiple-block write stopped early still needs its stop token */
static void stop_tran(struct skinkmax_sd *host)
{
	int i;

	byte_path(host, 1, 0xFD);
	byte_path(host, 1, 0xFF);	/* N(BR) */
	for (i = 0; i < 1000000; i++)
		if (byte_path(host, 1, 0xFF) != 0)
			break;
}

static void do_data(struct skinkmax_sd *host, struct mmc_data *data)
{
	bool write = data->flags & MMC_DATA_WRITE;
	unsigned int blksz = data->blksz;
	unsigned int ms, i, taken = 0;
	u64 op, s;

	ms = data->timeout_ns / NSEC_PER_MSEC
	   + DIV_ROUND_UP((u64)data->timeout_clks * 1000, max(host->clock, 1u)) + 100;

	writeq(blksz, host->base + EBLKLEN);
	writeq(bytes_in(host, ms), host->base + ETIMEOUT);
	if (write)
		op = OP_WRITE | (data->blocks > 1 ? F_MULTI : 0);
	else
		op = OP_READ | (host->mmc->use_spi_crc ? F_CHECK : 0);
	writeq(op | F_BLOCKS(data->blocks), host->base + ECMD);

	for (i = 0; i < data->blocks; i++) {
		void __iomem *buf;

		s = wait_for(host, true, ms + 1000);
		if (!(s & S_READY))
			break;
		buf = host->base + EBUF(S_CPU_BUF(s));
		if (write) {
			sg_pcopy_to_buffer(data->sg, data->sg_len, host->bounce,
					   blksz, (size_t)i * blksz);
			memcpy_toio(buf, host->bounce, blksz);
			writeq(1, host->base + EBUFDONE);
		} else {
			memcpy_fromio(host->bounce, buf, blksz);
			writeq(1, host->base + EBUFDONE);
			sg_pcopy_from_buffer(data->sg, data->sg_len, host->bounce,
					     blksz, (size_t)i * blksz);
			taken++;
		}
	}
	s = wait_for(host, false, ms + 1000);

	if (write)
		data->bytes_xfered = (readq(host->base + ECOUNT) & 0xFFFF) * blksz;
	else
		data->bytes_xfered = taken * blksz;

	switch (S_ERR(s)) {
	case ERR_NONE:
		data->error = 0;
		break;
	case ERR_CRC:
		data->error = -EILSEQ;
		break;
	case ERR_REJECTED:
		data->error = S_R2(s) == RESPONSE_CRC_ERR ? -EILSEQ
			    : S_R2(s) == RESPONSE_WRITE_ERR ? -EIO : -EPROTO;
		break;
	case ERR_TOKEN:
		data->error = -EIO;
		break;
	default:	/* no token, busy, aborted */
		data->error = -ETIMEDOUT;
		break;
	}
	if (data->error && write && data->blocks > 1)
		stop_tran(host);
}

static void skinkmax_sd_request(struct mmc_host *mmc, struct mmc_request *mrq)
{
	struct skinkmax_sd *host = mmc_priv(mmc);
	int crc_retry = 5;

	cs_on(host);
again:
	if (send_command(host, mrq->cmd) == 0 && mrq->data) {
		do_data(host, mrq->data);
		if (mrq->data->error == -EILSEQ && crc_retry) {
			struct mmc_command stop = {
				.opcode = MMC_STOP_TRANSMISSION,
				.flags = MMC_RSP_SPI_R1B | MMC_RSP_R1B | MMC_CMD_AC,
			};

			send_command(host, &stop);
			crc_retry--;
			mrq->data->error = 0;
			mrq->data->bytes_xfered = 0;
			goto again;
		}
		if (mrq->stop)
			send_command(host, mrq->stop);
	}
	cs_off(host);
	mmc_request_done(mmc, mrq);
}

static void skinkmax_sd_set_ios(struct mmc_host *mmc, struct mmc_ios *ios)
{
	struct skinkmax_sd *host = mmc_priv(mmc);

	if (ios->clock && ios->clock != host->clock) {
		unsigned long div = DIV_ROUND_UP(host->rate / 2, ios->clock);

		div = clamp(div, 2ul, 4096ul) - 1;
		writel(div, host->base + SCKDIV);
		host->clock = host->rate / (2 * (div + 1));
		mmc->actual_clock = host->clock;
	}

	/*
	 * Powered on: at least 74 clocks with the chip select and MOSI high
	 * before CMD0 (SD spec 6.4.1); the slot's power isn't switched
	 */
	if (ios->power_mode != host->power_mode) {
		if (ios->power_mode == MMC_POWER_ON) {
			writel(CSMODE_OFF, host->base + CSMODE);
			byte_path(host, 28, 0xFF);
		}
		host->power_mode = ios->power_mode;
	}
}

static const struct mmc_host_ops skinkmax_sd_ops = {
	.request	= skinkmax_sd_request,
	.set_ios	= skinkmax_sd_set_ios,
};

static int skinkmax_sd_probe(struct platform_device *pdev)
{
	struct device *dev = &pdev->dev;
	struct skinkmax_sd *host;
	struct mmc_host *mmc;
	struct clk *clk;
	int irq, ret;

	mmc = devm_mmc_alloc_host(dev, sizeof(*host));
	if (!mmc)
		return -ENOMEM;
	host = mmc_priv(mmc);
	host->mmc = mmc;
	init_completion(&host->done);

	host->base = devm_platform_ioremap_resource(pdev, 0);
	if (IS_ERR(host->base))
		return PTR_ERR(host->base);
	clk = devm_clk_get_enabled(dev, NULL);
	if (IS_ERR(clk))
		return dev_err_probe(dev, PTR_ERR(clk), "no clock\n");
	host->rate = clk_get_rate(clk);
	irq = platform_get_irq(pdev, 0);
	if (irq < 0)
		return irq;

	/* Nothing running, nothing selected, SPI mode 0, 8-bit frames */
	writeq(OP_ABORT, host->base + ECMD);
	while (status(host) & S_RUNNING)
		cpu_relax();
	writeq(0, host->base + EIE);
	writel(0, host->base + IE);
	writel(1, host->base + CSDEF);
	writel(CSMODE_OFF, host->base + CSMODE);
	writel(0, host->base + SCKMODE);
	writel(8 << 16, host->base + FMT);

	ret = devm_request_irq(dev, irq, skinkmax_sd_irq, 0, dev_name(dev), host);
	if (ret)
		return ret;

	mmc->ops = &skinkmax_sd_ops;
	mmc->caps = MMC_CAP_SPI;
	mmc->ocr_avail = MMC_VDD_32_33 | MMC_VDD_33_34;
	mmc->f_min = 400000;
	mmc->f_max = host->rate / 4;
	mmc->max_blk_size = 512;
	mmc->max_blk_count = BLOCKS_AT_ONCE;
	mmc->max_req_size = BLOCKS_AT_ONCE * 512;
	mmc->max_seg_size = mmc->max_req_size;
	mmc->max_segs = 128;
	ret = mmc_of_parse(mmc);	/* max-frequency, broken-cd, disable-wp */
	if (ret)
		return ret;

	platform_set_drvdata(pdev, mmc);
	ret = mmc_add_host(mmc);
	if (ret)
		return ret;
	dev_info(dev, "card engine, SCK up to %u Hz\n", mmc->f_max);
	return 0;
}

static void skinkmax_sd_remove(struct platform_device *pdev)
{
	mmc_remove_host(platform_get_drvdata(pdev));
}

static const struct of_device_id skinkmax_sd_of_match[] = {
	{ .compatible = "skinkmax,sd" },
	{ }
};
MODULE_DEVICE_TABLE(of, skinkmax_sd_of_match);

static struct platform_driver skinkmax_sd_driver = {
	.probe	= skinkmax_sd_probe,
	.remove	= skinkmax_sd_remove,
	.driver	= {
		.name		= "skinkmax-sd",
		.of_match_table	= skinkmax_sd_of_match,
	},
};
module_platform_driver(skinkmax_sd_driver);

MODULE_DESCRIPTION("Skink Max's SD card, through its card engine");
MODULE_LICENSE("GPL");
