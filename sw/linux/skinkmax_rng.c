// SPDX-License-Identifier: GPL-2.0
/*
 * Skink Max's random number generator (rtl/skinkmax_rng.sv in the core):
 * ring oscillators checked by NIST SP 800-90B's health tests and folded
 * into 64-bit words in a queue of 512. Under hw_random, the kernel reads it
 * to seed its own generator and keeps mixing it in; /dev/hwrng reads it
 * directly.
 *
 * A word comes every 1024 samples, 14.6 us at 70 MHz. A failed health test
 * empties the queue and stops the words until the driver starts the tests
 * again; a source that keeps failing is an error.
 */
#include <linux/delay.h>
#include <linux/hw_random.h>
#include <linux/io.h>
#include <linux/module.h>
#include <linux/of.h>
#include <linux/platform_device.h>

#define DATA		0x00
#define STATUS		0x08
#define CONTROL		0x10

#define ST_LEVEL	GENMASK_ULL(9, 0)
#define ST_FAILED	BIT_ULL(16)
#define ST_RCT		BIT_ULL(17)
#define ST_APT		BIT_ULL(18)

/* Failures in a row, with no word between them, before it's an error */
#define MAX_RESTARTS	3

/*
 * Bits of entropy the kernel counts in each 1024 bits read: SP 800-90B's
 * rule for a conditioner it doesn't list (3.1.5.2), the least of what the
 * noise supplies (1024 samples at 0.654 bits, far over 64), 0.999 of each
 * bit, and NIST's ea_non_iid on the words themselves. That last decides:
 * 0.833 a bit, the lower of two runs on the board (0.833 and 0.837), so
 * 852 of 1024.
 */
#define QUALITY		852

struct skinkmax_rng {
	struct hwrng rng;
	struct device *dev;
	void __iomem *base;
	int restarts;
};

static int skinkmax_rng_read(struct hwrng *hwrng, void *buf, size_t max, bool wait)
{
	struct skinkmax_rng *r = container_of(hwrng, struct skinkmax_rng, rng);
	size_t got = 0;

	while (got < max) {
		u64 st = readq(r->base + STATUS);
		unsigned int level = st & ST_LEVEL;

		if (st & ST_FAILED) {
			dev_warn_ratelimited(r->dev, "health test failed:%s%s\n",
					     st & ST_RCT ? " repetition count" : "",
					     st & ST_APT ? " adaptive proportion" : "");
			if (++r->restarts > MAX_RESTARTS)
				return got ? got : -EIO;
			writeq(0, r->base + CONTROL);
			level = 0;
		}
		if (!level) {
			if (!wait || got)
				break;
			usleep_range(15, 30);
			continue;
		}
		r->restarts = 0;
		while (level-- && got < max) {
			u64 v = readq(r->base + DATA);
			size_t n = min_t(size_t, sizeof(v), max - got);

			memcpy(buf + got, &v, n);
			got += n;
		}
	}
	return got;
}

static int skinkmax_rng_probe(struct platform_device *pdev)
{
	struct device *dev = &pdev->dev;
	struct skinkmax_rng *r;

	r = devm_kzalloc(dev, sizeof(*r), GFP_KERNEL);
	if (!r)
		return -ENOMEM;
	r->dev = dev;
	r->base = devm_platform_ioremap_resource(pdev, 0);
	if (IS_ERR(r->base))
		return PTR_ERR(r->base);

	/* Start the health tests over, whatever ran before */
	writeq(0, r->base + CONTROL);

	r->rng.name = "skinkmax";
	r->rng.read = skinkmax_rng_read;
	r->rng.quality = QUALITY;
	return devm_hwrng_register(dev, &r->rng);
}

static const struct of_device_id skinkmax_rng_of_match[] = {
	{ .compatible = "skinkmax,rng" },
	{ }
};
MODULE_DEVICE_TABLE(of, skinkmax_rng_of_match);

static struct platform_driver skinkmax_rng_driver = {
	.probe = skinkmax_rng_probe,
	.driver = {
		.name = "skinkmax-rng",
		.of_match_table = skinkmax_rng_of_match,
	},
};
module_platform_driver(skinkmax_rng_driver);

MODULE_DESCRIPTION("Skink Max's random number generator");
MODULE_LICENSE("GPL");
