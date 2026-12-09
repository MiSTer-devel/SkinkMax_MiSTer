/*
 * SPDX-License-Identifier: BSD-2-Clause
 *
 * Skink Max's OpenSBI platform (docs/skink-max.md in cpu_emu), from
 * OpenSBI's platform/template: one hart, the CLINT and PLIC laid out as
 * SiFive's (rtl/skinkmax_clint.sv, rtl/skinkmax_plic.sv), mtime counting at
 * the CPU's 70 MHz, and the console on the framebuffer (console.c). The
 * device tree is built in; OpenSBI's own fixups go into it before the
 * kernel gets it (its memory reserved, the PLIC's M-mode context hidden).
 */

#include <sbi/sbi_platform.h>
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

static int skinkmax_early_init(bool cold_boot)
{
	if (!cold_boot)
		return 0;
	skinkmax_console_init();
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
