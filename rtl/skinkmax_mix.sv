// SPDX-License-Identifier: GPL-3.0-or-later
// Skink Max: the sounds summed, as the SB16's mixer chip does it. Voice (the
// DSP), FM (the OPL3) and Line (the GUS, as if cabled to the SB16's line
// input), each by its volume, are summed and go through Master. A sum past 16
// bits is held at the ends.
//
// The input mixer, for recording, takes the FM and the Line after their
// volumes and before Master: each side sums the ones its switches let in,
// held at the ends too.
//
// One multiplier (ao486's sb_volume) takes the 8 volumes in turn, so its
// outputs are only in their places when it says valid, once in 8 clocks;
// they're taken then.

module skinkmax_mix
(
	input             clk,

	input       [4:0] vol_master_l, vol_master_r,
	input       [4:0] vol_voice_l,  vol_voice_r,
	input       [4:0] vol_midi_l,   vol_midi_r,
	input       [4:0] vol_line_l,   vol_line_r,
	input             vol_line_en_l, vol_line_en_r,

	input signed [15:0] dsp_l,  dsp_r,
	input signed [15:0] opl3_l, opl3_r,
	input signed [15:0] gus_l,  gus_r,

	// The input mixer's switches, each {MIDI.L, MIDI.R, Line.L, Line.R}
	input       [3:0] rec_sw_l, rec_sw_r,
	output reg [15:0] rec_l = 0,
	output reg [15:0] rec_r = 0,

	output reg [15:0] left = 0,
	output reg [15:0] right = 0,
	output reg        cut = 0    // the last sum was held at an end
);

function [15:0] clamp(input signed [17:0] s);
	clamp = s > 18'sd32767 ? 16'h7FFF : s < -18'sd32768 ? 16'h8000 : s[15:0];
endfunction

wire signed [15:0] master_l, master_r, voice_l, voice_r, fm_l, fm_r, line_l, line_r;
reg  signed [15:0] pre_l = 0, pre_r = 0;         // before Master
wire               valid;

sb_volume #(.NUM_CH(8), .SAMPLE_WIDTH(16)) volume
(
	.clk(clk),
	.volumes_in({vol_master_l, vol_master_r, vol_voice_l, vol_voice_r,
	             vol_midi_l, vol_midi_r, vol_line_l, vol_line_r}),
	.samples_in({pre_l, pre_r, dsp_l, dsp_r, opl3_l, opl3_r, gus_l, gus_r}),
	.samples_out({master_l, master_r, voice_l, voice_r, fm_l, fm_r, line_l, line_r}),
	.valid(valid)
);

wire signed [17:0] sum_l = voice_l + fm_l + (vol_line_en_l ? line_l : 16'sd0);
wire signed [17:0] sum_r = voice_r + fm_r + (vol_line_en_r ? line_r : 16'sd0);
wire               over  = sum_l > 18'sd32767 || sum_l < -18'sd32768 || sum_r > 18'sd32767 || sum_r < -18'sd32768;

always @(posedge clk) begin
	if (valid) begin
		pre_l <= clamp(sum_l);
		pre_r <= clamp(sum_r);
		cut   <= over;
		left  <= master_l;
		right <= master_r;
	end
end

// The volumes' products come one a clock, each first in master_l's place:
// after valid, Line.R, Line.L, MIDI.R, MIDI.L, the switches' bits 0 to 3
reg         [2:0] turn = 0;
reg  signed [17:0] rec_sum_l = 0, rec_sum_r = 0;

always @(posedge clk) begin
	turn <= valid ? 3'd0 : turn + 1'd1;
	if (valid) begin
		rec_sum_l <= 0;
		rec_sum_r <= 0;
	end else if (!turn[2]) begin
		if (rec_sw_l[turn[1:0]]) rec_sum_l <= rec_sum_l + master_l;
		if (rec_sw_r[turn[1:0]]) rec_sum_r <= rec_sum_r + master_l;
	end else if (turn == 3'd4) begin
		rec_l <= clamp(rec_sum_l);
		rec_r <= clamp(rec_sum_r);
	end
end

endmodule
