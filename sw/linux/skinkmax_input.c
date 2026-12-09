// SPDX-License-Identifier: GPL-2.0
/*
 * Skink Max's mouse and pads, as MiSTer hands them to the core (hps_io's
 * ps2_mouse, ps2_mouse_ext, joystick_N and the analog sticks), through
 * rtl/skinkmax_input.sv in the core. The keyboard is a PS/2 port of its
 * own, run by altera_ps2 and atkbd.
 *
 * The pads follow the kernel's gamepad layout (Documentation/input/
 * gamepad.rst) by position: the core names its buttons as a SNES pad does
 * (its OSD's J1 line), so A, the right face button, is BTN_EAST, B the
 * bottom one BTN_SOUTH, X the top one BTN_NORTH and Y the left one
 * BTN_WEST. The d-pad is ABS_HAT0X and ABS_HAT0Y; the sticks ABS_X, ABS_Y
 * and ABS_RX, ABS_RY. All six of MiSTer's players have a pad, connected or
 * not, so player 1 is always the first.
 */
#include <linux/input.h>
#include <linux/interrupt.h>
#include <linux/io.h>
#include <linux/module.h>
#include <linux/of.h>
#include <linux/platform_device.h>

#define MOUSE		0x00
#define STATUS		0x08
#define IE		0x10
#define PAD(i)		(0x40 + 8 * (i))

#define NPADS		6
#define ST_MOUSE	BIT_ULL(0)
#define ST_PAD(i)	BIT_ULL(8 + (i))
#define IE_MOUSE	BIT_ULL(0)
#define IE_PADS		BIT_ULL(1)

/* The pad's buttons as the core's J1 line numbers them, after the d-pad */
static const unsigned short pad_buttons[] = {
	BTN_EAST,	/* 4  A */
	BTN_SOUTH,	/* 5  B */
	BTN_NORTH,	/* 6  X */
	BTN_WEST,	/* 7  Y */
	BTN_TL,		/* 8  L */
	BTN_TR,		/* 9  R */
	BTN_SELECT,	/* 10 Select */
	BTN_START,	/* 11 Start */
};

/* The mouse's buttons: the first three, then the extra ones */
static const unsigned short mouse_buttons[] = {
	BTN_LEFT, BTN_RIGHT, BTN_MIDDLE,
	BTN_SIDE, BTN_EXTRA, BTN_FORWARD, BTN_BACK, BTN_TASK,
};

struct skinkmax_input {
	void __iomem *base;
	struct input_dev *mouse;
	struct input_dev *pad[NPADS];
};

static void report_mouse(struct skinkmax_input *in)
{
	u64 m = readq(in->base + MOUSE);
	unsigned int buttons = ((m >> 48) & 7) | ((m >> 56) & 0x1f) << 3;
	int i;

	input_report_rel(in->mouse, REL_X, (s16)m);
	/* The core counts up as positive, as PS/2 does; Linux counts down */
	input_report_rel(in->mouse, REL_Y, -(s16)(m >> 16));
	/* PS/2's wheel counts towards the user as positive; Linux away */
	input_report_rel(in->mouse, REL_WHEEL, -(s16)(m >> 32));
	for (i = 0; i < ARRAY_SIZE(mouse_buttons); i++)
		input_report_key(in->mouse, mouse_buttons[i], buttons >> i & 1);
	input_sync(in->mouse);
}

static void report_pad(struct skinkmax_input *in, int n)
{
	struct input_dev *pad = in->pad[n];
	u64 p = readq(in->base + PAD(n));
	u32 b = (u32)p;
	int i;

	/* Bits 0-3: right, left, down, up */
	input_report_abs(pad, ABS_HAT0X, (int)(b & 1) - (int)(b >> 1 & 1));
	input_report_abs(pad, ABS_HAT0Y, (int)(b >> 2 & 1) - (int)(b >> 3 & 1));
	for (i = 0; i < ARRAY_SIZE(pad_buttons); i++)
		input_report_key(pad, pad_buttons[i], b >> (4 + i) & 1);
	/* Each stick: X in its low byte, Y in its high byte, signed */
	input_report_abs(pad, ABS_X, (s8)(p >> 32));
	input_report_abs(pad, ABS_Y, (s8)(p >> 40));
	input_report_abs(pad, ABS_RX, (s8)(p >> 48));
	input_report_abs(pad, ABS_RY, (s8)(p >> 56));
	input_sync(pad);
}

static irqreturn_t skinkmax_input_irq(int irq, void *data)
{
	struct skinkmax_input *in = data;
	u64 st = readq(in->base + STATUS);
	int i;

	if (!(st & (ST_MOUSE | GENMASK_ULL(8 + NPADS - 1, 8))))
		return IRQ_NONE;
	if (st & ST_MOUSE)
		report_mouse(in);
	for (i = 0; i < NPADS; i++)
		if (st & ST_PAD(i))
			report_pad(in, i);
	return IRQ_HANDLED;
}

static int skinkmax_input_probe(struct platform_device *pdev)
{
	struct device *dev = &pdev->dev;
	struct skinkmax_input *in;
	int irq, err, i, k;

	in = devm_kzalloc(dev, sizeof(*in), GFP_KERNEL);
	if (!in)
		return -ENOMEM;
	in->base = devm_platform_ioremap_resource(pdev, 0);
	if (IS_ERR(in->base))
		return PTR_ERR(in->base);
	irq = platform_get_irq(pdev, 0);
	if (irq < 0)
		return irq;

	in->mouse = devm_input_allocate_device(dev);
	if (!in->mouse)
		return -ENOMEM;
	in->mouse->name = "Skink Max mouse";
	in->mouse->phys = "skinkmax/mouse";
	in->mouse->id.bustype = BUS_HOST;
	input_set_capability(in->mouse, EV_REL, REL_X);
	input_set_capability(in->mouse, EV_REL, REL_Y);
	input_set_capability(in->mouse, EV_REL, REL_WHEEL);
	for (k = 0; k < ARRAY_SIZE(mouse_buttons); k++)
		input_set_capability(in->mouse, EV_KEY, mouse_buttons[k]);
	err = input_register_device(in->mouse);
	if (err)
		return err;

	for (i = 0; i < NPADS; i++) {
		struct input_dev *pad = devm_input_allocate_device(dev);

		if (!pad)
			return -ENOMEM;
		pad->name = devm_kasprintf(dev, GFP_KERNEL, "Skink Max pad %d", i + 1);
		pad->phys = devm_kasprintf(dev, GFP_KERNEL, "skinkmax/pad%d", i + 1);
		if (!pad->name || !pad->phys)
			return -ENOMEM;
		pad->id.bustype = BUS_HOST;
		pad->id.product = i + 1;
		for (k = 0; k < ARRAY_SIZE(pad_buttons); k++)
			input_set_capability(pad, EV_KEY, pad_buttons[k]);
		input_set_abs_params(pad, ABS_HAT0X, -1, 1, 0, 0);
		input_set_abs_params(pad, ABS_HAT0Y, -1, 1, 0, 0);
		input_set_abs_params(pad, ABS_X, -128, 127, 0, 0);
		input_set_abs_params(pad, ABS_Y, -128, 127, 0, 0);
		input_set_abs_params(pad, ABS_RX, -128, 127, 0, 0);
		input_set_abs_params(pad, ABS_RY, -128, 127, 0, 0);
		err = input_register_device(pad);
		if (err)
			return err;
		in->pad[i] = pad;
	}

	err = devm_request_irq(dev, irq, skinkmax_input_irq, 0, dev_name(dev), in);
	if (err)
		return err;

	/* Start from how things are now, then follow the changes */
	readq(in->base + MOUSE);
	for (i = 0; i < NPADS; i++)
		report_pad(in, i);
	writeq(IE_MOUSE | IE_PADS, in->base + IE);
	platform_set_drvdata(pdev, in);
	return 0;
}

static void skinkmax_input_remove(struct platform_device *pdev)
{
	struct skinkmax_input *in = platform_get_drvdata(pdev);

	writeq(0, in->base + IE);
}

static const struct of_device_id skinkmax_input_of_match[] = {
	{ .compatible = "skinkmax,input" },
	{}
};
MODULE_DEVICE_TABLE(of, skinkmax_input_of_match);

static struct platform_driver skinkmax_input_driver = {
	.probe = skinkmax_input_probe,
	.remove = skinkmax_input_remove,
	.driver = {
		.name = "skinkmax-input",
		.of_match_table = skinkmax_input_of_match,
	},
};
module_platform_driver(skinkmax_input_driver);

MODULE_DESCRIPTION("Skink Max's mouse and pads");
MODULE_LICENSE("GPL");
