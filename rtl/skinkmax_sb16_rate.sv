// SPDX-License-Identifier: GPL-3.0-or-later
// Skink Max: the SB16's sample clock, and its samples brought to 48 kHz,
// the rate MiSTer's audio takes them at.
//
// A count of 48,000ths moves on by the DSP's rate at each 48 kHz tick; each
// time it passes 48,000 the DSP is told to take its next sample (next). So
// the DSP takes exactly its rate, in step with the output: at 48 kHz each
// sample goes out once, none dropped or doubled. At the rates below, each
// output sample is on the straight line between the two samples either side
// of it, at the count's place between them. Rates above 48,000, which the
// ALS100 doesn't have, play at 48,000.
//
// One multiplier, three products after each tick.

module skinkmax_sb16_rate #(parameter integer CLK_HZ = 70_000_000)
(
	input             clk,
	input             reset,

	input      [15:0] rate,      // the DSP's, in Hz
	output reg        next = 0,  // take a sample; it's in by the next next
	input      [15:0] in_l,      // the last sample taken
	input      [15:0] in_r,

	output reg [15:0] left = 0,
	output reg [15:0] right = 0
);

// ---- 48 kHz, exactly: a tick each time 48 adds up past CLK_HZ / 1000 ----
localparam [17:0] CLK_KHZ = 18'(CLK_HZ / 1000);
reg  [17:0] acc = 0;
wire [17:0] acc_next = acc + 18'd48;
wire        tick = acc_next >= CLK_KHZ;
always @(posedge clk) acc <= tick ? acc_next - CLK_KHZ : acc_next;

// ---- The count: how far the output is from sample a to sample b ----
reg         [15:0] inc = 0;
reg         [15:0] phase = 0;
wire        [16:0] phase_next = {1'b0, phase} + {1'b0, inc};
wire               advance    = phase_next >= 17'd48000;
reg  signed [15:0] a_l, a_r, b_l, b_r;

// ---- The line: a + (b - a) x f, f = phase / 48,000 in 17 bits ----
// 178,957 is 2^33 / 48,000, rounded. Each product is in prod two cycles
// after its operands are set.
reg         [2:0]  step = 0;
reg  signed [15:0] i_al, i_ar;
reg  signed [16:0] i_dl, i_dr;
reg         [15:0] i_ph;
reg  signed [18:0] mul_x, mul_y;
reg  signed [37:0] prod;
wire signed [37:0] rounded = (prod + 38'sd65536) >>> 17;

always @(posedge clk) begin
	prod <= mul_x * mul_y;
	inc  <= rate > 16'd48000 ? 16'd48000 : rate;
	next <= 0;

	if (tick) begin
		i_al <= a_l;
		i_ar <= a_r;
		i_dl <= {b_l[15], b_l} - {a_l[15], a_l};
		i_dr <= {b_r[15], b_r} - {a_r[15], a_r};
		i_ph <= phase;
		step <= 1;
		phase <= phase_next[15:0];
		if (advance) begin
			phase <= 16'(phase_next - 17'd48000);
			{a_l, a_r} <= {b_l, b_r};
			{b_l, b_r} <= {in_l, in_r};
			next  <= 1;
		end
	end

	case (step)
		3'd1: begin mul_x <= {3'b000, i_ph}; mul_y <= 19'sd178957; step <= 2; end
		3'd2: step <= 3;
		3'd3: begin
			mul_x <= {{2{i_dl[16]}}, i_dl};
			mul_y <= {2'b00, prod[32:16]};
			step  <= 4;
		end
		3'd4: begin mul_x <= {{2{i_dr[16]}}, i_dr}; step <= 5; end
		3'd5: begin left <= i_al + rounded[15:0]; step <= 6; end
		3'd6: begin right <= i_ar + rounded[15:0]; step <= 0; end
		default: ;
	endcase

	if (reset) begin
		phase <= 0;
		step  <= 0;
		next  <= 0;
		left  <= 0;
		right <= 0;
		{a_l, a_r, b_l, b_r} <= 0;
	end
end

endmodule
