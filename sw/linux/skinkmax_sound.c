// SPDX-License-Identifier: GPL-2.0
/*
 * Skink Max's sound: 48 kHz, stereo, 16-bit, out through MiSTer's audio,
 * from the FIFO in rtl/skinkmax_sound.sv in the core. One ALSA card, one
 * playback stream, no mixer.
 *
 * The FIFO holds 2048 frames, as pairs. The driver copies into it, with the
 * CPU, what the program has written to the ALSA buffer and the FIFO has room
 * for: when the stream starts, whenever the program writes more (the ack
 * callback), and on the FIFO's interrupt, which is set to come once a
 * period has played. The stream's position is what has played, from the
 * FIFO's count of frames played; what's in the FIFO is the delay.
 */
#include <linux/interrupt.h>
#include <linux/io.h>
#include <linux/module.h>
#include <linux/of.h>
#include <linux/platform_device.h>
#include <sound/core.h>
#include <sound/initval.h>
#include <sound/pcm.h>

#define DATA		0x00
#define STATUS		0x08
#define CONTROL		0x10
#define MARK		0x18
#define PLAYED		0x20

#define ST_LEVEL	GENMASK_ULL(10, 0)	/* pairs waiting */
#define CTL_PLAY	BIT_ULL(0)
#define CTL_IE		BIT_ULL(1)

#define FIFO_FRAMES	2048
#define FRAME_BYTES	4

struct skinkmax_snd {
	void __iomem *base;
	struct snd_card *card;
	struct snd_pcm_substream *substream;	/* while it plays */
	spinlock_t lock;
	/* Frames, counted as ALSA counts appl_ptr (wrapping at its boundary) */
	snd_pcm_uframes_t fed;			/* copied into the FIFO */
	snd_pcm_uframes_t played;		/* played */
	u32 played_hw;				/* the FIFO's count at the last look */
};

static const struct snd_pcm_hardware skinkmax_pcm_hw = {
	.info = SNDRV_PCM_INFO_INTERLEAVED | SNDRV_PCM_INFO_BLOCK_TRANSFER |
		SNDRV_PCM_INFO_MMAP | SNDRV_PCM_INFO_MMAP_VALID,
	.formats = SNDRV_PCM_FMTBIT_S16_LE,
	.rates = SNDRV_PCM_RATE_48000,
	.rate_min = 48000,
	.rate_max = 48000,
	.channels_min = 2,
	.channels_max = 2,
	.buffer_bytes_max = 128 * 1024,
	/* From 5.3 ms to 21.3 ms, at most half the FIFO */
	.period_bytes_min = 256 * FRAME_BYTES,
	.period_bytes_max = FIFO_FRAMES / 2 * FRAME_BYTES,
	.periods_min = 2,
	.periods_max = 128,
};

/* b - a, counting as ALSA does, wrapping at the boundary */
static snd_pcm_uframes_t frames_since(struct snd_pcm_runtime *rt, snd_pcm_uframes_t a,
				      snd_pcm_uframes_t b)
{
	return b >= a ? b - a : b + rt->boundary - a;
}

static snd_pcm_uframes_t frames_add(struct snd_pcm_runtime *rt, snd_pcm_uframes_t a,
				    snd_pcm_uframes_t n)
{
	a += n;
	return a >= rt->boundary ? a - rt->boundary : a;
}

/* Brings snd->played up to date from the FIFO's count; with snd->lock held */
static void update_played(struct skinkmax_snd *snd)
{
	struct snd_pcm_runtime *rt = snd->substream->runtime;
	u32 now = (u32)readq(snd->base + PLAYED);
	snd_pcm_uframes_t n = now - snd->played_hw;

	snd->played_hw = now;
	/* A frame of silence padding the last odd one counts as played too */
	n = min(n, frames_since(rt, snd->played, snd->fed));
	snd->played = frames_add(rt, snd->played, n);
}

/*
 * Copies what's been written and fits into the FIFO, then sets its
 * interrupt for once another period has played; with snd->lock held
 */
static void feed(struct skinkmax_snd *snd)
{
	struct snd_pcm_runtime *rt = snd->substream->runtime;
	snd_pcm_uframes_t written = frames_since(rt, snd->fed, READ_ONCE(rt->control->appl_ptr));
	unsigned int level = readq(snd->base + STATUS) & ST_LEVEL;
	snd_pcm_uframes_t n = min_t(snd_pcm_uframes_t, written, FIFO_FRAMES - 2 * level);
	unsigned int mark;

	update_played(snd);
	n &= ~1ul;
	while (n) {
		snd_pcm_uframes_t off = snd->fed % rt->buffer_size;
		snd_pcm_uframes_t chunk = min(n, rt->buffer_size - off);
		const u64 *p = (const u64 *)(rt->dma_area + off * FRAME_BYTES);
		snd_pcm_uframes_t i;

		/* Two frames a write, the first in the low half */
		for (i = 0; i < chunk / 2; i++)
			writeq(le64_to_cpu(p[i]), snd->base + DATA);
		snd->fed = frames_add(rt, snd->fed, chunk);
		level += chunk / 2;
		written -= chunk;
		n -= chunk;
	}

	/* The last frame of an odd number, once nothing more is coming */
	if (written == 1 && level < FIFO_FRAMES / 2 &&
	    rt->state == SNDRV_PCM_STATE_DRAINING) {
		u32 f = le32_to_cpu(*(const u32 *)(rt->dma_area +
						   (snd->fed % rt->buffer_size) * FRAME_BYTES));

		writeq(f, snd->base + DATA);
		snd->fed = frames_add(rt, snd->fed, 1);
		level++;
	}

	mark = level > rt->period_size / 2 ? level - rt->period_size / 2 : 0;
	writeq(mark, snd->base + MARK);
	/*
	 * The interrupt until all that's been fed has played (the last frame
	 * goes out after the FIFO is empty); then the next write (ack) starts
	 * it again
	 */
	writeq(CTL_PLAY | (level || snd->played != snd->fed ? CTL_IE : 0), snd->base + CONTROL);
}

static irqreturn_t skinkmax_snd_irq(int irq, void *data)
{
	struct skinkmax_snd *snd = data;
	struct snd_pcm_substream *ss;

	spin_lock(&snd->lock);
	ss = snd->substream;
	if (!ss) {
		writeq(0, snd->base + CONTROL);
		spin_unlock(&snd->lock);
		return IRQ_HANDLED;
	}
	feed(snd);
	spin_unlock(&snd->lock);
	snd_pcm_period_elapsed(ss);
	return IRQ_HANDLED;
}

static int skinkmax_pcm_open(struct snd_pcm_substream *ss)
{
	struct snd_pcm_runtime *rt = ss->runtime;
	int err;

	rt->hw = skinkmax_pcm_hw;
	/* The FIFO takes pairs of frames */
	err = snd_pcm_hw_constraint_step(rt, 0, SNDRV_PCM_HW_PARAM_PERIOD_SIZE, 2);
	if (err < 0)
		return err;
	return snd_pcm_hw_constraint_integer(rt, SNDRV_PCM_HW_PARAM_PERIODS);
}

static int skinkmax_pcm_close(struct snd_pcm_substream *ss)
{
	return 0;
}

static int skinkmax_pcm_prepare(struct snd_pcm_substream *ss)
{
	struct skinkmax_snd *snd = snd_pcm_substream_chip(ss);
	unsigned long flags;

	spin_lock_irqsave(&snd->lock, flags);
	/* Stopped: the FIFO empty, its count of frames played 0 */
	writeq(0, snd->base + CONTROL);
	snd->fed = ss->runtime->status->hw_ptr;
	snd->played = snd->fed;
	snd->played_hw = 0;
	spin_unlock_irqrestore(&snd->lock, flags);
	return 0;
}

static int skinkmax_pcm_trigger(struct snd_pcm_substream *ss, int cmd)
{
	struct skinkmax_snd *snd = snd_pcm_substream_chip(ss);

	switch (cmd) {
	case SNDRV_PCM_TRIGGER_START:
		spin_lock(&snd->lock);
		snd->substream = ss;
		feed(snd);
		spin_unlock(&snd->lock);
		return 0;
	case SNDRV_PCM_TRIGGER_STOP:
		spin_lock(&snd->lock);
		writeq(0, snd->base + CONTROL);
		snd->substream = NULL;
		spin_unlock(&snd->lock);
		return 0;
	default:
		return -EINVAL;
	}
}

/* The program has written more */
static int skinkmax_pcm_ack(struct snd_pcm_substream *ss)
{
	struct skinkmax_snd *snd = snd_pcm_substream_chip(ss);
	unsigned long flags;

	spin_lock_irqsave(&snd->lock, flags);
	if (snd->substream)
		feed(snd);
	spin_unlock_irqrestore(&snd->lock, flags);
	return 0;
}

static snd_pcm_uframes_t skinkmax_pcm_pointer(struct snd_pcm_substream *ss)
{
	struct skinkmax_snd *snd = snd_pcm_substream_chip(ss);
	struct snd_pcm_runtime *rt = ss->runtime;
	snd_pcm_uframes_t pos;
	unsigned long flags;

	spin_lock_irqsave(&snd->lock, flags);
	if (snd->substream)
		update_played(snd);
	rt->delay = frames_since(rt, snd->played, snd->fed);
	pos = snd->played % rt->buffer_size;
	spin_unlock_irqrestore(&snd->lock, flags);
	return pos;
}

static const struct snd_pcm_ops skinkmax_pcm_ops = {
	.open = skinkmax_pcm_open,
	.close = skinkmax_pcm_close,
	.prepare = skinkmax_pcm_prepare,
	.trigger = skinkmax_pcm_trigger,
	.pointer = skinkmax_pcm_pointer,
	.ack = skinkmax_pcm_ack,
};

static int skinkmax_snd_probe(struct platform_device *pdev)
{
	struct device *dev = &pdev->dev;
	struct skinkmax_snd *snd;
	struct snd_card *card;
	struct snd_pcm *pcm;
	int irq, err;

	err = snd_devm_card_new(dev, SNDRV_DEFAULT_IDX1, SNDRV_DEFAULT_STR1, THIS_MODULE,
				sizeof(*snd), &card);
	if (err < 0)
		return err;
	snd = card->private_data;
	snd->card = card;
	spin_lock_init(&snd->lock);

	snd->base = devm_platform_ioremap_resource(pdev, 0);
	if (IS_ERR(snd->base))
		return PTR_ERR(snd->base);
	irq = platform_get_irq(pdev, 0);
	if (irq < 0)
		return irq;
	writeq(0, snd->base + CONTROL);
	err = devm_request_irq(dev, irq, skinkmax_snd_irq, 0, dev_name(dev), snd);
	if (err)
		return err;

	strscpy(card->driver, "SkinkMax", sizeof(card->driver));
	strscpy(card->shortname, "Skink Max", sizeof(card->shortname));
	strscpy(card->longname, "Skink Max, 48 kHz stereo out", sizeof(card->longname));

	err = snd_pcm_new(card, "Skink Max", 0, 1, 0, &pcm);
	if (err < 0)
		return err;
	pcm->private_data = snd;
	strscpy(pcm->name, "Skink Max", sizeof(pcm->name));
	snd_pcm_set_ops(pcm, SNDRV_PCM_STREAM_PLAYBACK, &skinkmax_pcm_ops);
	snd_pcm_set_managed_buffer_all(pcm, SNDRV_DMA_TYPE_VMALLOC, NULL, 0, 0);

	err = snd_card_register(card);
	if (err < 0)
		return err;
	platform_set_drvdata(pdev, snd);
	return 0;
}

static const struct of_device_id skinkmax_snd_of_match[] = {
	{ .compatible = "skinkmax,sound" },
	{}
};
MODULE_DEVICE_TABLE(of, skinkmax_snd_of_match);

static struct platform_driver skinkmax_snd_driver = {
	.probe = skinkmax_snd_probe,
	.driver = {
		.name = "skinkmax-sound",
		.of_match_table = skinkmax_snd_of_match,
	},
};
module_platform_driver(skinkmax_snd_driver);

MODULE_DESCRIPTION("Skink Max's sound");
MODULE_LICENSE("GPL");
