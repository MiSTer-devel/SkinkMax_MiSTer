// SPDX-License-Identifier: GPL-3.0-or-later
// Skink Max: the random number generator. The noise is ring oscillators
// (skinkmax_rng_noise), one bit a clock; this checks it with the two health
// tests of NIST SP 800-90B (section 4.4) and folds it into 64-bit words in a
// queue. Linux's driver is ours (skinkmax-os's
// linux/kernel/skinkmax_rng.c), under the kernel's hw_random, which seeds
// and keeps feeding the kernel's own generator; the kernel's generator,
// not this, is what programs get.
//
// The registers, 64-bit:
//
//   +0x00 data     read: the next word from the queue, which the read takes;
//                  0 when the queue is empty
//   +0x08 status   read: [9:0] the words in the queue, up to 512;
//                  [16] a health test has failed, so no words are made;
//                  [17] the repetition count test failed, [18] the
//                  adaptive proportion test; [19] the start-up tests are
//                  still running; [20] raw, as in control
//   +0x10 control  [0] raw: each word is 64 samples of the noise as they
//                  came, the newest in bit 0, made whatever the tests say
//                  (for measuring the noise). Any write empties the queue,
//                  clears the failure and starts the start-up tests again.
//
// The tests (SP 800-90B 4.4.1 and 4.4.2, the binary extension of 4.4.2
// included) run on every sample. RCT_C and APT_C are their cutoffs, from
// tools/rng_cutoffs.py for the noise's measured entropy. The start-up tests
// (4.3) are the same two over the first 1024 samples, before any word is
// made. A failure empties the queue and stops the words until a write to
// control.
//
// A word, unless raw, is 64 x FOLD samples: it starts at 0, and each
// sample is XORed into bit 0 as the word turns left a bit, so each bit is the XOR of FOLD
// samples 64 apart. The noise is sampled only while the queue has room,
// so a full queue costs nothing and adds no false alarms.

module skinkmax_rng
#(
	parameter RCT_C = 63,    // H 0.65, alpha 2^-40: the noise measured 0.654
	parameter APT_C = 759,   // (NIST's ea_non_iid on the board's raw samples)
	parameter FOLD  = 16
)
(
	input             clk,
	input             reset,

	input             sel,
	input             write,
	input       [4:0] offset,    // 8-aligned
	input      [63:0] wdata,
	input       [7:0] mask,
	output     [63:0] rdata,     // valid the cycle after sel
	output reg        rerror,

	input             noise      // a sample a clock, already on clk
);

localparam DEPTH = 512;
localparam WORD_SAMPLES = 64 * FOLD;

// ---- The queue, in block RAM ----

reg [63:0] mem [DEPTH];
reg  [8:0] wptr, rptr;
reg  [9:0] level;
reg [63:0] q;

wire full = level == DEPTH;
wire take = !full;           // a sample is used this clock

// ---- The state ----

reg        raw, failed, rct_fail, apt_fail, starting;
reg [63:0] acc;
reg [15:0] nword;            // samples in the word so far
reg [10:0] nstart;           // start-up samples so far
// Repetition count: the last sample and how many in a row
reg        rct_last;
reg  [8:0] rct_b;
// Adaptive proportion: the window's position and its count of ones
reg  [9:0] apt_i;
reg [10:0] apt_ones;

// After this sample: the run's length, the window's ones and position
wire [8:0]  rct_next = (noise == rct_last) ? rct_b + 9'd1 : 9'd1;
wire [10:0] ones_next = (apt_i == 0 ? 11'd0 : apt_ones) + {10'd0, noise};
wire [10:0] zeros_next = {1'b0, apt_i} + 11'd1 - ones_next;
wire rct_bad = rct_next >= RCT_C;
wire apt_bad = ones_next >= APT_C || zeros_next >= APT_C;
wire word_done = raw ? nword == 63 : nword == WORD_SAMPLES - 1;
wire [63:0] acc_cur = nword == 0 ? 64'd0 : acc;   // each word starts empty
wire [63:0] acc_next = raw ? {acc_cur[62:0], noise} : {acc_cur[62:0], acc_cur[63] ^ noise};

// ---- The registers ----

reg [63:0] reg_rdata;
reg        read_data;        // the last read was of data
reg        read_empty;       // ... and the queue was empty
assign rdata = read_data ? (read_empty ? 64'd0 : q) : reg_rdata;

wire pop      = sel && !write && offset[4:3] == 2'd0 && level != 0;
wire ctrl_wr  = sel && write && offset[4:3] == 2'd2 && mask != 0;
wire restart  = reset || ctrl_wr;

reg push;
reg [63:0] push_data;

always @(posedge clk) begin
	q <= mem[rptr];
	if (push) mem[wptr] <= push_data;
end

always @(posedge clk) begin
	push <= 0;

	// A sample
	if (take) begin
		rct_last <= noise;
		rct_b    <= rct_next;
		apt_ones <= ones_next;
		apt_i    <= apt_i + 10'd1;   // 1023 wraps to 0: a new window

		if (rct_bad) rct_fail <= 1;
		if (apt_bad) apt_fail <= 1;
		if (rct_bad || apt_bad) failed <= 1;

		acc   <= acc_next;
		nword <= word_done ? 16'd0 : nword + 16'd1;
		if (word_done && (raw || (!starting && !failed && !rct_bad && !apt_bad))) begin
			push      <= 1;
			push_data <= acc_next;
		end

		if (starting) begin
			nstart <= nstart + 11'd1;
			if (nstart == 1023) begin
				starting <= 0;
				if (!raw) nword <= 0;   // the first word starts after the tests
			end
		end
	end

	// The queue's ends
	if (push) wptr <= wptr + 9'd1;
	if (pop)  rptr <= rptr + 9'd1;
	level <= level + {9'd0, push} - {9'd0, pop};

	// A failure takes back what's queued, unless raw
	if (failed && !raw) begin
		wptr  <= 0;
		rptr  <= 0;
		level <= 0;
		push  <= 0;
	end

	// The registers
	rerror    <= 0;
	read_data <= sel && !write && offset[4:3] == 2'd0;
	read_empty <= level == 0;
	if (sel && !write) begin
		case (offset[4:3])
			2'd1: reg_rdata <= {43'd0, raw, starting, apt_fail, rct_fail, failed, 6'd0, level};
			2'd2: reg_rdata <= {63'd0, raw};
			default: reg_rdata <= 64'd0;
		endcase
	end
	if (ctrl_wr && mask[0]) raw <= wdata[0];

	if (restart) begin
		if (reset) raw <= 0;
		failed   <= 0;
		rct_fail <= 0;
		apt_fail <= 0;
		starting <= 1;
		nstart   <= 0;
		nword    <= 0;
		rct_b    <= 0;
		apt_i    <= 0;
		apt_ones <= 0;
		wptr     <= 0;
		rptr     <= 0;
		level    <= 0;
		push     <= 0;
	end
end

endmodule

// The noise: ring oscillators of 3, 5 and 7 cells, each a free-running
// loop with one inversion, XORed together and sampled on clk, then once
// more against metastability. Each cell is an LCELL, which Quartus keeps
// as a cell of its own, so the loops survive synthesis. The lengths
// differ so the rings don't lock to each other. Quartus drops LCELLs by
// default (Ignore LCELL Buffers), which left each ring a single cell
// looped on itself, so the setting is off here and the rings' wires are
// kept. In Verilator, which can't run a loop of gates, the noise is
// $urandom's.

(* altera_attribute = "-name IGNORE_LCELL_BUFFERS OFF" *)
module skinkmax_rng_noise
#(
	parameter RINGS = 24
)
(
	input      clk,
	output reg noise
);

`ifdef VERILATOR

always @(posedge clk) noise <= 1'($urandom);

`else

wire [RINGS-1:0] tap;

genvar i, j;
generate
	for (i = 0; i < RINGS; i = i + 1) begin : ring
		localparam N = 3 + 2 * (i % 3);
		(* keep *) wire [N-1:0] node;
		lcell inv (.in(~node[N-1]), .out(node[0]));
		for (j = 1; j < N; j = j + 1) begin : stage
			lcell c (.in(node[j-1]), .out(node[j]));
		end
		assign tap[i] = node[N-1];
	end
endgenerate

reg sampled;
always @(posedge clk) begin
	sampled <= ^tap;
	noise   <= sampled;
end

`endif

endmodule
