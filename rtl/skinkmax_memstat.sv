// SPDX-License-Identifier: GPL-3.0-or-later
// Skink Max: counters on the DDR3 port, for measuring what the caches' misses
// cost and so what a second-level cache could save. skinkmax_ddr says what
// it's doing each clock; this counts it. All count from power-up and never
// stop or clear (64 bits at 70 MHz last 8,000 years): software reads them
// before and after, and takes the differences.
//
// A refill is a whole cache line, 64 bytes in 8 beats. The waits count from
// the clock a cache asks for a line (its command valid) to the clock its last
// beat arrives, the time spent queued behind other transfers included. Only
// one transfer runs at a time, so time the CPU spends waiting on misses is at
// most REFILL_WAIT; part of DATA_WAIT may overlap work, as the data cache can
// go on with other loads while a refill runs.
//
// The registers, 64-bit, read-only (a write, or a read past them, answers
// an error). Reading CYCLES takes all the others at that same clock, and
// they read as taken then, so a set read CYCLES first agrees with itself:
//
//   +0x00 CYCLES          clocks of clk_sys
//   +0x08 FETCH_REFILLS   instruction-cache refills
//   +0x10 FETCH_WAIT      clocks the instruction cache waited on a refill
//   +0x18 DATA_REFILLS    data-cache refills
//   +0x20 DATA_WAIT       clocks the data cache waited on a refill
//   +0x28 WRITEBACKS      data-cache write-backs
//   +0x30 WRITEBACK_WAIT  clocks a write-back waited or ran
//   +0x38 REFILL_WAIT     clocks either cache waited on a refill
//   +0x40 BUSY            clocks the DDR3 port was doing anything, the
//                         loader's and the log's writes included

module skinkmax_memstat
(
	input             clk,

	input             sel,
	input             write,
	input       [6:0] offset,    // 8-aligned
	output reg [63:0] rdata,     // valid the cycle after sel
	output reg        rerror,

	// From skinkmax_ddr, each a clock
	input             fetch_refill,
	input             data_refill,
	input             writeback,
	input             fetch_wait,
	input             data_wait,
	input             wb_wait,
	input             busy
);

localparam N = 9;

reg [63:0] count [N];
reg [63:0] taken [N];   // as at the last read of CYCLES
initial for (int i = 0; i < N; i++) begin
	count[i] = 0;
	taken[i] = 0;
end

wire [N-1:0] event_now = {busy, fetch_wait || data_wait, wb_wait, writeback, data_wait,
                          data_refill, fetch_wait, fetch_refill, 1'b1};

always @(posedge clk) begin
	for (int i = 0; i < N; i++) if (event_now[i]) count[i] <= count[i] + 1'd1;

	rerror <= sel && (write || offset[6:3] >= N);
	if (sel && !write) begin
		if (offset[6:3] == 0) begin
			rdata <= count[0];
			for (int i = 1; i < N; i++) taken[i] <= count[i];
		end else
			rdata <= offset[6:3] < N ? taken[offset[6:3]] : 64'd0;
	end
end

endmodule
