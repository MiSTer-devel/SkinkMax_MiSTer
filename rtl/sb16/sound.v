/*
 * Copyright (c) 2014, Aleksander Osman
 * Copyright (C) 2017-2020 Alexey Melnikov
 * All rights reserved.
 *
 * Redistribution and use in source and binary forms, with or without
 * modification, are permitted provided that the following conditions are met:
 *
 * * Redistributions of source code must retain the above copyright notice, this
 *   list of conditions and the following disclaimer.
 *
 * * Redistributions in binary form must reproduce the above copyright notice,
 *   this list of conditions and the following disclaimer in the documentation
 *   and/or other materials provided with the distribution.
 *
 * THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS AND CONTRIBUTORS "AS IS"
 * AND ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT LIMITED TO, THE
 * IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR A PARTICULAR PURPOSE ARE
 * DISCLAIMED. IN NO EVENT SHALL THE COPYRIGHT HOLDER OR CONTRIBUTORS BE LIABLE
 * FOR ANY DIRECT, INDIRECT, INCIDENTAL, SPECIAL, EXEMPLARY, OR CONSEQUENTIAL
 * DAMAGES (INCLUDING, BUT NOT LIMITED TO, PROCUREMENT OF SUBSTITUTE GOODS OR
 * SERVICES; LOSS OF USE, DATA, OR PROFITS; OR BUSINESS INTERRUPTION) HOWEVER
 * CAUSED AND ON ANY THEORY OF LIABILITY, WHETHER IN CONTRACT, STRICT LIABILITY,
 * OR TORT (INCLUDING NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY OUT OF THE USE
 * OF THIS SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY OF SUCH DAMAGE.
 */

// Skink Max: from ao486_MiSTer's rtl/soc/sound/sound.v, without the OPL3
// (the core's own is the card's) and the C/MS. The mixer has the volumes of
// the sounds that are there: Master, Voice, MIDI (the OPL3), and Line (the
// GUS) with its switch, and the input mixer's switches for MIDI and Line.
// The volumes reset to 0 dB. The other registers read 0.
module sound
(
	input             clk,
	input             rst_n,

	output            irq,
	output            irq_5_en,
	output reg        irq_7_en,
	output reg        irq_10_en,

	input       [3:0] address,
	input             read,
	output reg  [7:0] readdata,
	input             write,
	input       [7:0] writedata,

	input             sb_cs,   //220h-22Fh

	output reg  [4:0] vol_master_l,
	output reg  [4:0] vol_master_r,
	output reg  [4:0] vol_voice_l,
	output reg  [4:0] vol_voice_r,
	output reg  [4:0] vol_midi_l,
	output reg  [4:0] vol_midi_r,
	output reg  [4:0] vol_line_l,
	output reg  [4:0] vol_line_r,
	output reg        vol_line_en_l,
	output reg        vol_line_en_r,

	//dma
	output            dma_req8,
	output            dma_req16,
	input             dma_ack8,
	input             dma_ack16,
	input       [7:0] dma_readdata8,
	input      [15:0] dma_readdata16,
	output      [7:0] dma_writedata8,
	output     [15:0] dma_writedata16,

	//the input mixer: what goes to its left and its right, each MIDI.L,
	//MIDI.R, Line.L, Line.R; and its sums, signed
	output reg  [3:0] rec_sw_l,
	output reg  [3:0] rec_sw_r,
	input      [15:0] adc_l,
	input      [15:0] adc_r,

	//sound output
	output     [15:0] sample_sb_l,
	output     [15:0] sample_sb_r,

	//the sample clock's
	output     [15:0] sample_rate,
	input             ce_smp
);

wire sb_read  = read  & sb_cs;
wire sb_write = write & sb_cs;

always @(posedge clk) readdata <= mixer_rd ? mixer_val : data_from_dsp;

//------------------------------------------------------------------------------ dsp

wire  [7:0] data_from_dsp;
wire [15:0] dsp_value_l, dsp_value_r;
wire        irq8, irq16;

sound_dsp sound_dsp_inst
(
	.clk               (clk),
	.rst_n             (rst_n),

	.sample_rate       (sample_rate),
	.ce_smp            (ce_smp),

	.irq8              (irq8),
	.irq16             (irq16),

	//io slave 220h-22Fh
	.io_address        (address),
	.io_read           (sb_read),
	.io_readdata       (data_from_dsp),
	.io_write          (sb_write),
	.io_writedata      (writedata),

	//dma
	.dma_req8          (dma_req8),
	.dma_req16         (dma_req16),
	.dma_ack8          (dma_ack8),
	.dma_ack16         (dma_ack16),
	.dma_readdata8     (dma_readdata8),
	.dma_readdata16    (dma_readdata16),
	.dma_writedata8    (dma_writedata8),
	.dma_writedata16   (dma_writedata16),
	.adc_l             (adc_l),
	.adc_r             (adc_r),

	//sample
	.sample_value_l    (dsp_value_l),
	.sample_value_r    (dsp_value_r)
);

assign irq    = irq8 | irq16;

//------------------------------------------------------------------------------ output mixer

wire mixer_rd = (address == 4'h5) && sb_cs;

reg [7:0] mixer_reg;
always @(posedge clk) begin
	if(~rst_n)                                 mixer_reg <= 0;
	else if(write && sb_cs && address == 4'h4) mixer_reg <= writedata;
end

always @(posedge clk) begin
	if(~rst_n)                                                      {irq_10_en,irq_7_en} <= 0;
	else if(write && sb_cs && address == 4'h5 && mixer_reg == 'h80)
		{irq_10_en,irq_7_en} <= {writedata[3:2] == 2'b10, writedata[3:2] == 2'b01};
end

assign irq_5_en = ~irq_7_en & ~irq_10_en;

// The SB16's mixer chip is the CT1745. Its volumes are 5 bits, 2 dB a step
// up to 0 dB; after its own volume each sound goes through Master.
always @(posedge clk) begin
	if(~rst_n || (write && sb_cs && address == 4'h5 && mixer_reg == 8'h00)) begin
		{vol_master_l, vol_master_r}   <= {5'd31, 5'd31};
		{vol_voice_l,  vol_voice_r}    <= {5'd31, 5'd31};
		{vol_midi_l,   vol_midi_r}     <= {5'd31, 5'd31};
		{vol_line_l,   vol_line_r}     <= {5'd31, 5'd31};
		{vol_line_en_l, vol_line_en_r} <= 2'b11;
		{rec_sw_l, rec_sw_r}           <= {4'b0010, 4'b0001}; // Line, each side to its own
	end
	else if(write && sb_cs && address == 4'h5) begin
		case (mixer_reg)
			8'h30: vol_master_l  <= writedata[7:3];
			8'h31: vol_master_r  <= writedata[7:3];
			8'h32: vol_voice_l   <= writedata[7:3];
			8'h33: vol_voice_r   <= writedata[7:3];
			8'h34: vol_midi_l    <= writedata[7:3];
			8'h35: vol_midi_r    <= writedata[7:3];
			8'h38: vol_line_l    <= writedata[7:3];
			8'h39: vol_line_r    <= writedata[7:3];
			8'h3C: {vol_line_en_l, vol_line_en_r} <= writedata[4:3];
			8'h3D: rec_sw_l      <= writedata[6:3];
			8'h3E: rec_sw_r      <= writedata[6:3];

			default: ; // no change
		endcase
	end
end

reg [7:0] mixer_val;
always @(posedge clk) begin
	mixer_val <= 8'h00;

	case (mixer_reg)
		8'h30: mixer_val <= {vol_master_l, 3'b000};
		8'h31: mixer_val <= {vol_master_r, 3'b000};
		8'h32: mixer_val <= {vol_voice_l,  3'b000};
		8'h33: mixer_val <= {vol_voice_r,  3'b000};
		8'h34: mixer_val <= {vol_midi_l,   3'b000};
		8'h35: mixer_val <= {vol_midi_r,   3'b000};
		8'h38: mixer_val <= {vol_line_l,   3'b000};
		8'h39: mixer_val <= {vol_line_r,   3'b000};
		8'h3C: mixer_val <= {3'b000, vol_line_en_l, vol_line_en_r, 3'b000};
		8'h3D: mixer_val <= {1'b0, rec_sw_l, 3'b000};
		8'h3E: mixer_val <= {1'b0, rec_sw_r, 3'b000};
		8'h80: mixer_val <= {4'b1111, irq_10_en, irq_7_en, irq_5_en, 1'b0}; // IRQ 10, 7, 5
		8'h81: mixer_val <= 8'h22; // DMA 5 (16-bit), DMA 1 (8-bit)
		8'h82: mixer_val <= {4'b0010, 1'b0, 1'b0, irq16, irq8}; // bits [7:4] = 1h (v4.04), 2h (v4.05), 8h (v4.12)
	endcase
end

// Skink Max: one clock, so no crossing
assign {sample_sb_l, sample_sb_r} = {dsp_value_l, dsp_value_r};

endmodule

//------------------------------------------------------------------------------ SB Volume

module sb_volume
#(
	parameter integer NUM_CH       = 10, // number of channels
	parameter integer SAMPLE_WIDTH = 16  // number of bits per sample
)(
	input                                clk,
	input                 [NUM_CH*5-1:0] volumes_in,  // input volumes (5 bits per channel volume control)
	input      [NUM_CH*SAMPLE_WIDTH-1:0] samples_in,  // input samples (SAMPLE_WIDTH bits per channel sample)
	output reg [NUM_CH*SAMPLE_WIDTH-1:0] samples_out, // output samples (attenuated)
	output reg                           valid        // samples_out valid flag
);

// SB16 gain table (unsigned, 16-bit gain values)
// volume = 0 to 31 (5-bit) => -62 dB to 0 dB, in 2 dB steps
// 32 x 16 = 512 bits packed into one vector
localparam [511:0] sb16_gain_lut = {
	16'hFFFF, //   0 dB (17'h10000 will be used for unity gain)
	16'hCB59, //  –2 dB
	16'hA186, //  –4 dB
	16'h804E, //  –6 dB
	16'h65EA, //  –8 dB
	16'h50F4, // –10 dB
	16'h404E, // –12 dB
	16'h3314, // –14 dB
	16'h2893, // –16 dB
	16'h203A, // –18 dB
	16'h199A, // –20 dB
	16'h1456, // –22 dB
	16'h1027, // –24 dB
	16'h0CD5, // –26 dB
	16'h0A31, // –28 dB
	16'h0818, // –30 dB
	16'h066E, // –32 dB
	16'h051C, // –34 dB
	16'h040F, // –36 dB
	16'h0339, // –38 dB
	16'h028F, // –40 dB
	16'h0209, // –42 dB
	16'h019E, // –44 dB
	16'h0148, // –46 dB
	16'h0105, // –48 dB
	16'h00CF, // –50 dB
	16'h00A5, // –52 dB
	16'h0083, // –54 dB
	16'h0068, // –56 dB
	16'h0053, // –58 dB
	16'h0042, // –60 dB
	16'h0034  // –62 dB
};

reg [$clog2(NUM_CH)-1:0] ch;

wire [4:0] volume_5bit = volumes_in[5*ch +: 5];

reg                    [16:0] gain;
reg signed [SAMPLE_WIDTH-1:0] sample;
always @(posedge clk) begin
	gain   <= (volume_5bit == 5'd31) ? 17'h10000 : sb16_gain_lut[volume_5bit*16 +: 16];
	sample <= samples_in[SAMPLE_WIDTH*ch +: SAMPLE_WIDTH];
end

// DSP-targeted multiply (1 x DSP block shared across all channels)
wire signed [33:0] gain_product = $signed({1'b0, gain}) * sample;

always @(posedge clk) begin
	samples_out       <= {gain_product[31:16], samples_out[NUM_CH*SAMPLE_WIDTH-1:SAMPLE_WIDTH]};
	valid             <= (ch == 0);
	ch                <= (ch == NUM_CH-1) ? 1'b0 : ch + 1'b1;
end

endmodule
