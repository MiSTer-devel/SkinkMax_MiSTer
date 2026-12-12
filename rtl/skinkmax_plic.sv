// SPDX-License-Identifier: GPL-3.0-or-later
// Skink Max: the PLIC, RISC-V's standard device interrupt controller, laid
// out as in the RISC-V PLIC Specification (riscv-plic-spec 1.0.0, the layout
// of SiFive's "sifive,plic-1.0.0" that Linux's and OpenSBI's drivers run):
//
//   +0x000000 + 4n             source n's priority, 0 (never) to 7
//   +0x001000                  pending bits, sources 0-31
//   +0x002000 + 0x80c          context c's enable bits, sources 0-31
//   +0x200000 + 0x1000c        context c's priority threshold
//   +0x200004 + 0x1000c        context c's claim (read) and complete (write)
//
// Two contexts, the one hart's machine mode (0) and supervisor mode (1).
// Sources 1 to NSRC are level-triggered: a source high becomes pending, a
// claim takes it out of pending until its complete, and a source still high
// at the complete is pending again. Source 0 doesn't exist.
//
// Accesses come from skinkmax_io already decoded: 64-bit words, a byte mask.
// The registers are 32-bit, two to a word; the mask says which are meant, so
// a read of a threshold alone doesn't claim.

module skinkmax_plic
#(
	parameter int NSRC = 31   // sources 1 to NSRC, up to 31
)
(
	input             clk,
	input             reset,

	input             sel,       // an access to the PLIC this cycle
	input             write,
	input      [25:0] offset,    // byte offset in the PLIC, 8-aligned
	input      [63:0] wdata,
	input       [7:0] mask,
	output reg [63:0] rdata,     // valid the cycle after sel
	output reg        rerror,    // nothing at that offset

	input  [NSRC:1]   src,
	output reg  [1:0] eip        // an interrupt for context 0 (M) and 1 (S)
);

localparam int NCTX = 2;

reg  [2:0] prio [1:NSRC];
reg [31:0] pending;            // bit n is source n; bit 0 and those past NSRC stay 0
reg [31:0] in_service;         // claimed, not yet completed
reg [31:0] enable [NCTX];
reg  [2:0] threshold [NCTX];

// Each context's best: the pending, enabled source of the highest priority
// above its threshold, the lowest-numbered of those tied; 0 for none
logic [4:0] best    [NCTX];
logic [2:0] best_pr [NCTX];
always_comb begin
	for (int c = 0; c < NCTX; c++) begin
		best[c]    = 0;
		best_pr[c] = threshold[c];
		for (int n = 1; n <= NSRC; n++)
			if (pending[n] && enable[c][n] && prio[n] > best_pr[c]) begin
				best[c]    = 5'(n);
				best_pr[c] = prio[n];
			end
	end
end

// Which register a word holds: the low half's and the high half's
wire        is_prio   = offset < 26'h00_1000;
wire        is_pend   = offset == 26'h00_1000;
wire        is_enable = offset[25:12] == 14'h2 && offset[11:7] < NCTX && offset[6:0] == 0;
wire        is_ctx    = offset[25:21] == 5'h1 && offset[20:12] < NCTX && offset[11:0] == 0;
wire        ectx      = offset[7];      // which context, for is_enable
wire        cctx      = offset[12];     // which context, for is_ctx
wire  [4:0] plo       = {offset[6:3], 1'b0};   // is_prio: the low half's source
wire  [4:0] phi       = {offset[6:3], 1'b1};
wire        lo        = mask[0];
wire        hi        = mask[4];
wire        in_prio   = is_prio && offset[11:7] == 0;  // sources 0-31 only

wire        claim     = sel && !write && is_ctx && hi;
wire  [4:0] claim_id  = best[cctx];
wire  [4:0] done_id   = wdata[36:32];
wire        complete  = sel && write && is_ctx && hi && wdata[63:37] == 0
                     && done_id != 0 && enable[cctx][done_id];

always @(posedge clk) begin
	if (reset) begin
		for (int n = 1; n <= NSRC; n++) prio[n] <= 0;
		pending    <= 0;
		in_service <= 0;
		for (int c = 0; c < NCTX; c++) begin
			enable[c]    <= 0;
			threshold[c] <= 0;
		end
		eip <= 0;
	end else begin
		// The gateways
		for (int n = 1; n <= NSRC; n++)
			if (src[n] && !in_service[n]) pending[n] <= 1;
		if (claim && claim_id != 0) begin
			pending[claim_id]    <= 0;
			in_service[claim_id] <= 1;
		end
		if (complete) in_service[done_id] <= 0;

		if (sel && write) begin
			if (in_prio) begin
				if (lo && plo != 0 && plo <= NSRC) prio[plo] <= wdata[2:0];
				if (hi && phi <= NSRC)             prio[phi] <= wdata[34:32];
			end
			if (is_enable && lo)
				for (int n = 1; n <= NSRC; n++) enable[ectx][n] <= wdata[n];
			if (is_ctx && lo) threshold[cctx] <= wdata[2:0];
		end

		for (int c = 0; c < NCTX; c++) eip[c] <= best[c] != 0;
	end

	rerror <= 0;
	rdata  <= 0;
	if (in_prio) begin
		if (plo != 0 && plo <= NSRC) rdata[2:0]   <= prio[plo];
		if (phi <= NSRC)             rdata[34:32] <= prio[phi];
	end else if (is_prio) begin
		// Sources past 31: none, read as 0
	end else if (is_pend)
		rdata[31:0] <= pending;
	else if (is_enable)
		rdata[31:0] <= enable[ectx];
	else if (is_ctx) begin
		rdata[2:0]   <= threshold[cctx];
		rdata[36:32] <= claim ? claim_id : 5'd0;
	end else
		rerror <= sel;
end

endmodule
