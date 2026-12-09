// Skink Max bring-up step 3: the PLIC (rtl/skinkmax_plic.sv), with the
// video's vblank (source 1) as the interrupt. Results go to the log.
//
// Each check against the RISC-V PLIC Specification (riscv-plic-spec 1.0.0):
//  1. Nothing enabled: no interrupt for either context, and a claim gets 0.
//  2. The vblank pending, priority 0: still none ("never interrupt").
//  3. Priority 1, threshold 1: none ("priority greater than the threshold").
//     Threshold 0: machine mode's external interrupt (mip.MEIP).
//  4. A 32-bit read of the threshold doesn't claim; reading the claim
//     register gets 1, clears pending and the interrupt, and the source
//     stays out of pending until the complete.
//  5. Supervisor mode's context: mip.SEIP, and its own claim.
//  6. Interrupts taken: a trap handler claims, clears the vblank and
//     completes, one interrupt per frame (the frame counter agrees).
#include <stdint.h>
#include "log.h"
#include "skinkmax.h"

#ifdef PLICTEST_SIM
#define TAKEN 3
#else
#define TAKEN 60
#endif

#define PLIC           0x0C000000ul
#define PRIORITY(n)    ((volatile uint32_t *)(PLIC + 4 * (n)))
#define PENDING        ((volatile uint32_t *)(PLIC + 0x1000))
#define ENABLE(c)      ((volatile uint32_t *)(PLIC + 0x2000 + 0x80 * (c)))
#define THRESHOLD(c)   ((volatile uint32_t *)(PLIC + 0x200000 + 0x1000 * (c)))
#define CLAIM(c)       ((volatile uint32_t *)(PLIC + 0x200004 + 0x1000 * (c)))
#define CTX_M 0
#define CTX_S 1
#define SRC_VIDEO 1

#define MIP_SEIP (1ul << 9)
#define MIP_MEIP (1ul << 11)

static int failures;

static void check(const char *what, int ok)
{
	log_printf("  %s: %s\n", what, ok ? "right" : "WRONG");
	if (!ok) failures++;
}

static uint64_t mip(void)
{
	uint64_t v;
	__asm__ volatile("csrr %0, mip" : "=r"(v));
	return v;
}

// A few cycles for the PLIC's registered outputs to follow
static void settle(void)
{
	for (volatile int i = 0; i < 8; i++) {
	}
}

static void wait_vblank_flag(void)
{
	while (!(*VIDEO_STATUS & VIDEO_STATUS_VBLANK)) {
	}
}

static volatile unsigned taken, bad_claims;

__attribute__((interrupt("machine"), aligned(4))) static void trap(void)
{
	uint32_t id = *CLAIM(CTX_M);
	if (id == SRC_VIDEO) {
		*VIDEO_STATUS = VIDEO_STATUS_VBLANK;
		taken++;
	} else
		bad_claims++;
	if (id) *CLAIM(CTX_M) = id;
}

int main(void)
{
	log_printf("Skink Max bring-up 3: the PLIC\n\n");

	*VIDEO_IRQ = 0;
	*VIDEO_STATUS = VIDEO_STATUS_VBLANK;
	for (int c = 0; c < 2; c++) {
		*ENABLE(c) = 0;
		*THRESHOLD(c) = 0;
	}
	*PRIORITY(SRC_VIDEO) = 0;

	log_printf("1. Nothing enabled\n");
	settle();
	check("no MEIP or SEIP", !(mip() & (MIP_MEIP | MIP_SEIP)));
	check("claim gets 0", *CLAIM(CTX_M) == 0);

	log_printf("2. Vblank pending, priority 0\n");
	*VIDEO_IRQ = 1;
	wait_vblank_flag();
	settle();
	check("pending bit 1", (*PENDING & 0xFFFFFFFFu) == 1u << SRC_VIDEO);
	*ENABLE(CTX_M) = 1u << SRC_VIDEO;
	settle();
	check("no MEIP", !(mip() & MIP_MEIP));
	check("claim gets 0", *CLAIM(CTX_M) == 0);

	log_printf("3. Priority against threshold\n");
	*PRIORITY(SRC_VIDEO) = 1;
	*THRESHOLD(CTX_M) = 1;
	settle();
	check("priority reads back 1", *PRIORITY(SRC_VIDEO) == 1);
	check("threshold 1: no MEIP", !(mip() & MIP_MEIP));
	*THRESHOLD(CTX_M) = 0;
	settle();
	check("threshold 0: MEIP", (mip() & MIP_MEIP) != 0);

	log_printf("4. Claim and complete\n");
	check("threshold read alone", *THRESHOLD(CTX_M) == 0);
	check("still pending after it", *PENDING == 1u << SRC_VIDEO);
	uint32_t id = *CLAIM(CTX_M);
	settle();
	check("claim gets 1", id == SRC_VIDEO);
	check("not pending once claimed", *PENDING == 0);
	check("no MEIP once claimed", !(mip() & MIP_MEIP));
	check("source still high, still not pending", (*PENDING == 0) && (*VIDEO_STATUS & VIDEO_STATUS_VBLANK));
	*CLAIM(CTX_M) = id;
	settle();
	check("complete with the source high: pending again", *PENDING == 1u << SRC_VIDEO);
	id = *CLAIM(CTX_M);
	*VIDEO_STATUS = VIDEO_STATUS_VBLANK;
	*CLAIM(CTX_M) = id;
	settle();
	check("source low, completed: not pending", *PENDING == 0);
	*ENABLE(CTX_M) = 0;

	log_printf("5. Supervisor mode's context\n");
	*ENABLE(CTX_S) = 1u << SRC_VIDEO;
	check("enable reads back", *ENABLE(CTX_S) == 1u << SRC_VIDEO);
	wait_vblank_flag();
	settle();
	check("SEIP, not MEIP", (mip() & (MIP_MEIP | MIP_SEIP)) == MIP_SEIP);
	check("M's claim gets 0", *CLAIM(CTX_M) == 0);
	id = *CLAIM(CTX_S);
	check("S's claim gets 1", id == SRC_VIDEO);
	*VIDEO_STATUS = VIDEO_STATUS_VBLANK;
	*CLAIM(CTX_S) = id;
	settle();
	check("no SEIP after", !(mip() & MIP_SEIP));
	*ENABLE(CTX_S) = 0;

	log_printf("6. Interrupts taken, %d frames\n", TAKEN);
	*VIDEO_STATUS = VIDEO_STATUS_VBLANK;
	__asm__ volatile("csrw mtvec, %0" ::"r"(trap));
	*ENABLE(CTX_M) = 1u << SRC_VIDEO;
	__asm__ volatile("csrs mie, %0" ::"r"(MIP_MEIP));
	uint32_t f0 = VIDEO_FRAMES(*VIDEO_STATUS);
	__asm__ volatile("csrsi mstatus, 8");
	while (taken < TAKEN) __asm__ volatile("wfi");
	__asm__ volatile("csrci mstatus, 8");
	uint32_t frames = VIDEO_FRAMES(*VIDEO_STATUS) - f0;
	log_printf("  %u interrupts in %u frames\n", taken, frames);
	check("one a frame", frames == TAKEN || frames == TAKEN + 1);
	check("every claim the video's", bad_claims == 0);

	log_printf("\n%s\nDone.\n", failures ? "FAILED" : "All right.");
	return 0;
}
