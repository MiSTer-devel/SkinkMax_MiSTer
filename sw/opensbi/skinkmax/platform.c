/*
 * SPDX-License-Identifier: BSD-2-Clause
 *
 * Skink Max's OpenSBI platform (docs/skink-max.md in cpu_emu), from
 * OpenSBI's platform/template: one hart, the CLINT and PLIC laid out as
 * SiFive's (rtl/skinkmax_clint.sv, rtl/skinkmax_plic.sv), mtime counting at
 * the CPU's 70 MHz, the console on the framebuffer (console.c), and the
 * reset register for reboots (rtl/skinkmax_io.sv). The
 * device tree is built in; OpenSBI's own fixups go into it before the
 * kernel gets it (its memory reserved, the PLIC's M-mode context hidden).
 */

#include <sbi/riscv_io.h>
#include <sbi/sbi_ecall_interface.h>
#include <sbi/sbi_hart.h>
#include <sbi/sbi_platform.h>
#include <sbi/sbi_system.h>
#include <sbi_utils/fdt/fdt_fixup.h>
#include <sbi_utils/fdt/fdt_helper.h>
#include <sbi_utils/ipi/aclint_mswi.h>
#include <sbi_utils/irqchip/plic.h>
#include <sbi_utils/timer/aclint_mtimer.h>

void skinkmax_console_init(void);

#define CLINT_ADDR		0x2000000
#define PLIC_ADDR		0xc000000
#define PLIC_SIZE		0x4000000
#define PLIC_NUM_SOURCES	31
#define MTIME_FREQ		70000000
#define RESET_ADDR		0x10000010
#define RESET_GO		0x7777	/* as SiFive's test finisher's reset */

static struct plic_data plic = {
	.unique_id = 0,
	.addr = PLIC_ADDR,
	.size = PLIC_SIZE,
	.num_src = PLIC_NUM_SOURCES,
	.context_map = {
		[0] = { PLIC_M_CONTEXT, PLIC_S_CONTEXT },
	},
};

static struct aclint_mswi_data mswi = {
	.addr = CLINT_ADDR + CLINT_MSWI_OFFSET,
	.size = ACLINT_MSWI_SIZE,
	.first_hartid = 0,
	.hart_count = 1,
};

static struct aclint_mtimer_data mtimer = {
	.mtime_freq = MTIME_FREQ,
	.mtime_addr = CLINT_ADDR + CLINT_MTIMER_OFFSET +
		      ACLINT_DEFAULT_MTIME_OFFSET,
	.mtime_size = ACLINT_DEFAULT_MTIME_SIZE,
	.mtimecmp_addr = CLINT_ADDR + CLINT_MTIMER_OFFSET +
			 ACLINT_DEFAULT_MTIMECMP_OFFSET,
	.mtimecmp_size = ACLINT_DEFAULT_MTIMECMP_SIZE,
	.first_hartid = 0,
	.hart_count = 1,
	.has_64bit_mmio = true,
};

/*
 * Reboot: the core holds the CPU, resets the devices, puts the boot loader
 * back into RAM from its copy and starts it. Power-off: a MiSTer core can't
 * switch itself off, so the CPU stops here, with the kernel's last words
 * still on the screen.
 */
static int skinkmax_reset_check(u32 type, u32 reason)
{
	switch (type) {
	case SBI_SRST_RESET_TYPE_SHUTDOWN:
	case SBI_SRST_RESET_TYPE_COLD_REBOOT:
	case SBI_SRST_RESET_TYPE_WARM_REBOOT:
		return 1;
	}
	return 0;
}

static void skinkmax_reset(u32 type, u32 reason)
{
	if (type != SBI_SRST_RESET_TYPE_SHUTDOWN)
		writel(RESET_GO, (void *)RESET_ADDR);
	sbi_hart_hang();
}

static struct sbi_system_reset_device skinkmax_reset_device = {
	.name			= "skinkmax-reset",
	.system_reset_check	= skinkmax_reset_check,
	.system_reset		= skinkmax_reset,
};

static int skinkmax_early_init(bool cold_boot)
{
	if (!cold_boot)
		return 0;
	skinkmax_console_init();
	sbi_system_reset_add_device(&skinkmax_reset_device);
	return aclint_mswi_cold_init(&mswi);
}

static int skinkmax_final_init(bool cold_boot)
{
	if (cold_boot)
		fdt_fixups(fdt_get_address_rw());
	return 0;
}

static int skinkmax_irqchip_init(void)
{
	return plic_cold_irqchip_init(&plic);
}

static int skinkmax_timer_init(void)
{
	return aclint_mtimer_cold_init(&mtimer, NULL);
}

const struct sbi_platform_operations platform_ops = {
	.early_init	= skinkmax_early_init,
	.final_init	= skinkmax_final_init,
	.irqchip_init	= skinkmax_irqchip_init,
	.timer_init	= skinkmax_timer_init,
};

const struct sbi_platform platform = {
	.opensbi_version	= OPENSBI_VERSION,
	.platform_version	= SBI_PLATFORM_VERSION(0x0, 0x01),
	.name			= "Skink Max",
	.features		= SBI_PLATFORM_DEFAULT_FEATURES,
	.hart_count		= 1,
	.hart_stack_size	= SBI_PLATFORM_DEFAULT_HART_STACK_SIZE,
	.heap_size		= SBI_PLATFORM_DEFAULT_HEAP_SIZE(1),
	.platform_ops_addr	= (unsigned long)&platform_ops,
};
