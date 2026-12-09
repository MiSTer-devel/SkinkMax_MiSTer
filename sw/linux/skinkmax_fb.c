// SPDX-License-Identifier: GPL-2.0
/*
 * Skink Max's framebuffer: rtl/skinkmax_video.sv in the core, scanning out
 * of the 128 MB SDRAM at 0x6000_0000, which is all video memory.
 *
 * The beam's timing is always 640x480 at 60 Hz; the modes are what it shows
 * in that time:
 *
 *   640 wide: 640 pixels a line, up to 480 lines
 *   320 wide: 320 pixels, each shown twice, every line shown twice, up to
 *             240 lines (320x200 too, the way old games draw)
 *
 * each 8-bit indexed (through the 256-entry palette), RGB565 or XRGB8888.
 * Fewer lines than the most are centred, black above and below.
 *
 * MODE, BASE, PITCH and LINES take effect together at the next vblank, so
 * the picture changes only between frames. Panning (BASE) is how a program
 * flips between pages: FBIOPAN_DISPLAY, with FB_ACTIVATE_VBL to return once
 * the flip has happened, and FBIO_WAITFORVSYNC to wait for the next vblank,
 * which the vblank interrupt counts.
 */
#include <linux/fb.h>
#include <linux/interrupt.h>
#include <linux/io.h>
#include <linux/module.h>
#include <linux/of.h>
#include <linux/platform_device.h>
#include <linux/wait.h>

#define MODE		0x000
#define BASE		0x008
#define PITCH		0x010
#define LINES		0x018
#define STATUS		0x020
#define IRQ_EN		0x028
#define PALETTE		0x400

#define MODE_C8		0
#define MODE_RGB565	1
#define MODE_XRGB8888	2
#define MODE_DOUBLED	BIT(2)
#define MODE_ON		BIT(3)

#define ST_VBLANK	BIT_ULL(0)	/* write 1 to clear */
#define ST_PENDING	BIT_ULL(2)

/* The beam's timing, VGA's 640x480 at 60 Hz, from a 25 MHz clock */
#define PIXCLOCK_PS	40000

struct skinkmax_fb {
	void __iomem *regs;
	u32 mode;		/* MODE as last written */
	u32 pseudo_palette[16];
	wait_queue_head_t vblank;
	unsigned long vblanks;	/* counted by the interrupt */
};

static const struct fb_fix_screeninfo skinkmax_fb_fix = {
	.id = "skinkmax",
	.type = FB_TYPE_PACKED_PIXELS,
	.ypanstep = 1,
	.accel = FB_ACCEL_NONE,
};

static irqreturn_t skinkmax_fb_irq(int irq, void *dev_id)
{
	struct skinkmax_fb *fb = dev_id;

	if (!(readq(fb->regs + STATUS) & ST_VBLANK))
		return IRQ_NONE;
	writeq(ST_VBLANK, fb->regs + STATUS);
	WRITE_ONCE(fb->vblanks, fb->vblanks + 1);
	wake_up_all(&fb->vblank);
	return IRQ_HANDLED;
}

/* Waits for the next vblank to start */
static int skinkmax_fb_wait_vblank(struct skinkmax_fb *fb)
{
	unsigned long n = READ_ONCE(fb->vblanks);
	long left;

	left = wait_event_interruptible_timeout(fb->vblank, READ_ONCE(fb->vblanks) != n,
						msecs_to_jiffies(100));
	if (left < 0)
		return left;
	return left ? 0 : -ETIMEDOUT;
}

static int skinkmax_fb_check_var(struct fb_var_screeninfo *var, struct fb_info *info)
{
	u32 most_lines, pitch;

	/* The nearest mode at least as big, as fbdev asks */
	if (var->xres > 640)
		return -EINVAL;
	var->xres = var->xres <= 320 ? 320 : 640;
	most_lines = var->xres == 320 ? 240 : 480;
	if (var->yres > most_lines)
		return -EINVAL;
	if (!var->yres)
		var->yres = most_lines;

	if (var->bits_per_pixel > 32)
		return -EINVAL;
	var->bits_per_pixel = var->bits_per_pixel <= 8 ? 8 : var->bits_per_pixel <= 16 ? 16 : 32;

	/* Pages one above the other; no panning sideways */
	var->xres_virtual = var->xres;
	var->xoffset = 0;
	pitch = var->xres * var->bits_per_pixel / 8;
	if (var->yres_virtual < var->yres)
		var->yres_virtual = var->yres;
	if ((u64)var->yres_virtual * pitch > info->fix.smem_len)
		return -ENOMEM;
	if (var->yoffset > var->yres_virtual - var->yres)
		return -EINVAL;

	var->grayscale = 0;
	var->nonstd = 0;
	var->transp = (struct fb_bitfield){ 0, 0, 0 };
	switch (var->bits_per_pixel) {
	case 8:
		var->red = (struct fb_bitfield){ 0, 8, 0 };
		var->green = var->red;
		var->blue = var->red;
		break;
	case 16:
		var->red = (struct fb_bitfield){ 11, 5, 0 };
		var->green = (struct fb_bitfield){ 5, 6, 0 };
		var->blue = (struct fb_bitfield){ 0, 5, 0 };
		break;
	default:
		var->red = (struct fb_bitfield){ 16, 8, 0 };
		var->green = (struct fb_bitfield){ 8, 8, 0 };
		var->blue = (struct fb_bitfield){ 0, 8, 0 };
		break;
	}

	/* The beam's timing, the same in every mode */
	var->pixclock = PIXCLOCK_PS;
	var->left_margin = 48;
	var->right_margin = 16;
	var->upper_margin = 33;
	var->lower_margin = 10;
	var->hsync_len = 96;
	var->vsync_len = 2;
	var->sync = 0;
	var->vmode = FB_VMODE_NONINTERLACED;
	var->height = -1;
	var->width = -1;
	return 0;
}

static void skinkmax_fb_set_base(struct fb_info *info, const struct fb_var_screeninfo *var)
{
	struct skinkmax_fb *fb = info->par;

	writeq(info->fix.smem_start + (u64)var->yoffset * info->fix.line_length,
	       fb->regs + BASE);
}

static int skinkmax_fb_set_par(struct fb_info *info)
{
	struct skinkmax_fb *fb = info->par;
	struct fb_var_screeninfo *var = &info->var;
	u32 format;

	info->fix.line_length = var->xres_virtual * var->bits_per_pixel / 8;
	info->fix.visual = var->bits_per_pixel == 8 ? FB_VISUAL_PSEUDOCOLOR : FB_VISUAL_TRUECOLOR;
	format = var->bits_per_pixel == 8 ? MODE_C8 : var->bits_per_pixel == 16 ? MODE_RGB565 :
		 MODE_XRGB8888;
	fb->mode = format | (var->xres == 320 ? MODE_DOUBLED : 0) | (fb->mode & MODE_ON);

	writeq(fb->mode, fb->regs + MODE);
	writeq(info->fix.line_length, fb->regs + PITCH);
	writeq(var->yres, fb->regs + LINES);
	skinkmax_fb_set_base(info, var);
	return 0;
}

static int skinkmax_fb_pan_display(struct fb_var_screeninfo *var, struct fb_info *info)
{
	struct skinkmax_fb *fb = info->par;

	if (var->xoffset || var->yoffset > info->var.yres_virtual - info->var.yres)
		return -EINVAL;
	skinkmax_fb_set_base(info, var);
	/* Back once it's on the screen: the change lands as a vblank starts */
	if (var->activate & FB_ACTIVATE_VBL)
		while (readq(fb->regs + STATUS) & ST_PENDING) {
			int err = skinkmax_fb_wait_vblank(fb);

			if (err)
				return err;
		}
	return 0;
}

static int skinkmax_fb_setcolreg(unsigned int regno, unsigned int red, unsigned int green,
				 unsigned int blue, unsigned int transp, struct fb_info *info)
{
	struct skinkmax_fb *fb = info->par;
	struct fb_var_screeninfo *var = &info->var;

	if (var->bits_per_pixel == 8) {
		if (regno >= 256)
			return -EINVAL;
		writel((red >> 8) << 16 | (green >> 8) << 8 | blue >> 8,
		       fb->regs + PALETTE + 4 * regno);
		return 0;
	}
	/* The console's 16 colours, packed for the truecolor modes */
	if (regno >= 16)
		return -EINVAL;
	fb->pseudo_palette[regno] = (red >> (16 - var->red.length)) << var->red.offset |
				    (green >> (16 - var->green.length)) << var->green.offset |
				    (blue >> (16 - var->blue.length)) << var->blue.offset;
	return 0;
}

static int skinkmax_fb_blank(int blank, struct fb_info *info)
{
	struct skinkmax_fb *fb = info->par;

	if (blank == FB_BLANK_UNBLANK)
		fb->mode |= MODE_ON;
	else
		fb->mode &= ~MODE_ON;
	writeq(fb->mode, fb->regs + MODE);
	return 0;
}

static int skinkmax_fb_ioctl(struct fb_info *info, unsigned int cmd, unsigned long arg)
{
	u32 crtc;

	switch (cmd) {
	case FBIO_WAITFORVSYNC:
		if (get_user(crtc, (u32 __user *)arg))
			return -EFAULT;
		if (crtc)
			return -ENODEV;
		return skinkmax_fb_wait_vblank(info->par);
	}
	return -ENOTTY;
}

static const struct fb_ops skinkmax_fb_ops = {
	.owner = THIS_MODULE,
	FB_DEFAULT_IOMEM_OPS,
	.fb_check_var = skinkmax_fb_check_var,
	.fb_set_par = skinkmax_fb_set_par,
	.fb_pan_display = skinkmax_fb_pan_display,
	.fb_setcolreg = skinkmax_fb_setcolreg,
	.fb_blank = skinkmax_fb_blank,
	.fb_ioctl = skinkmax_fb_ioctl,
};

static void skinkmax_fb_release(void *info)
{
	framebuffer_release(info);
}

static void skinkmax_fb_free_cmap(void *info)
{
	fb_dealloc_cmap(&((struct fb_info *)info)->cmap);
}

static void skinkmax_fb_irq_off(void *fb)
{
	writeq(0, ((struct skinkmax_fb *)fb)->regs + IRQ_EN);
}

static void skinkmax_fb_unregister(void *info)
{
	unregister_framebuffer(info);
}

static int skinkmax_fb_probe(struct platform_device *pdev)
{
	struct device *dev = &pdev->dev;
	struct fb_info *info;
	struct skinkmax_fb *fb;
	struct resource *mem;
	int irq, err;

	info = framebuffer_alloc(sizeof(*fb), dev);
	if (!info)
		return -ENOMEM;
	err = devm_add_action_or_reset(dev, skinkmax_fb_release, info);
	if (err)
		return err;
	fb = info->par;
	init_waitqueue_head(&fb->vblank);

	fb->regs = devm_platform_ioremap_resource(pdev, 0);
	if (IS_ERR(fb->regs))
		return PTR_ERR(fb->regs);
	info->screen_base = devm_platform_get_and_ioremap_resource(pdev, 1, &mem);
	if (IS_ERR(info->screen_base))
		return PTR_ERR(info->screen_base);

	info->fix = skinkmax_fb_fix;
	info->fix.smem_start = mem->start;
	info->fix.smem_len = resource_size(mem);
	info->screen_size = info->fix.smem_len;
	info->fbops = &skinkmax_fb_ops;
	info->pseudo_palette = fb->pseudo_palette;

	/* What OpenSBI's console left on: 640x480 RGB565, the first page */
	info->var = (struct fb_var_screeninfo){
		.xres = 640, .yres = 480, .bits_per_pixel = 16,
		.activate = FB_ACTIVATE_NOW,
	};
	err = skinkmax_fb_check_var(&info->var, info);
	if (err)
		return err;
	fb->mode = MODE_ON;
	skinkmax_fb_set_par(info);

	err = fb_alloc_cmap(&info->cmap, 256, 0);
	if (err)
		return err;
	err = devm_add_action_or_reset(dev, skinkmax_fb_free_cmap, info);
	if (err)
		return err;

	irq = platform_get_irq(pdev, 0);
	if (irq < 0)
		return irq;
	writeq(ST_VBLANK, fb->regs + STATUS);
	err = devm_request_irq(dev, irq, skinkmax_fb_irq, 0, dev_name(dev), fb);
	if (err)
		return err;
	writeq(1, fb->regs + IRQ_EN);
	err = devm_add_action_or_reset(dev, skinkmax_fb_irq_off, fb);
	if (err)
		return err;

	err = register_framebuffer(info);
	if (err)
		return err;
	return devm_add_action_or_reset(dev, skinkmax_fb_unregister, info);
}

static const struct of_device_id skinkmax_fb_of_match[] = {
	{ .compatible = "skinkmax,video" },
	{ }
};
MODULE_DEVICE_TABLE(of, skinkmax_fb_of_match);

static struct platform_driver skinkmax_fb_driver = {
	.probe = skinkmax_fb_probe,
	.driver = {
		.name = "skinkmax-fb",
		.of_match_table = skinkmax_fb_of_match,
	},
};
module_platform_driver(skinkmax_fb_driver);

MODULE_DESCRIPTION("Skink Max's framebuffer");
MODULE_LICENSE("GPL");
