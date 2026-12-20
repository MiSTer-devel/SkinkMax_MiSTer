/*
 * Copyright (c) 2014, Aleksander Osman
 * All rights reserved.
 * 
 * Fixes and Sound Blaster 16 support (C) 2017-2020 Alexey Melnikov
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

// Skink Max: from ao486_MiSTer's rtl/soc/sound/sound_dsp.v. This is the
// SB16's own (DSP 4.xx) playing and recording: the Bxh and Cxh commands, the
// sample rate, pause and go on, and the version. Left out are what nothing
// here uses: the DSP 1.xx-3.xx's, ADPCM, the test and identification commands
// and MIDI. Those commands still take their bytes, and do nothing.
//
// The 16-bit transfers (Bxh, D5h, D6h, D9h, 47h) and the 8-bit ones (Cxh,
// D0h, D4h, DAh, 45h) run apart, each on its own DMA channel, so one can play
// while the other records, as on the card. Both go at the one sample rate.
module sound_dsp
(
	input             clk,
	input             rst_n,

	// Skink Max: the sample clock is skinkmax_sb16_rate's
	output reg [15:0] sample_rate,
	input             ce_smp,

	output            irq8,
	output            irq16,

	//io slave 0-Fh
	input       [3:0] io_address,
	input             io_read,
	output      [7:0] io_readdata,
	input             io_write,
	input       [7:0] io_writedata,

	//dma
	output            dma_req8,
	output            dma_req16,
	input             dma_ack8,
	input             dma_ack16,
	input       [7:0] dma_readdata8,
	input      [15:0] dma_readdata16,
	output      [7:0] dma_writedata8,
	output     [15:0] dma_writedata16,

	//the input mixer's, signed, at the ADC
	input      [15:0] adc_l,
	input      [15:0] adc_r,

	//audio
	output reg [15:0] sample_value_l,
	output reg [15:0] sample_value_r
);

//------------------------------------------------------------------------------

reg io_read_last;
always @(posedge clk) begin
	if (!rst_n)            io_read_last <= 1'b0;
	else if (io_read_last) io_read_last <= 1'b0;
	else                   io_read_last <= io_read;
end
wire io_read_valid = io_read && io_read_last == 1'b0;

//------------------------------------------------------------------------------

assign io_readdata =
	  (io_address == 4'hA) ? read_buffer[15:8] :
	  (io_address == 4'hC) ? 8'h7F : // a command is taken at once, so never busy
	  (io_address == 4'hE) ? {read_ready, 7'h7F } :
	                         8'hFF;

//------------------------------------------------------------------------------

reg reset_reg;
always @(posedge clk) begin
	if(!rst_n)                              reset_reg <= 1'b0;
	else if(io_write && io_address == 4'h6) reset_reg <= io_writedata[0];
end

wire sw_reset = io_write && io_address == 4'h6 && reset_reg && ~io_writedata[0];

//------------------------------------------------------------------------------

localparam [511:0] dsp_cmd_len = {
	2'd0, 2'd0, 2'd0, 2'd0,  2'd0, 2'd2, 2'd1, 2'd0,  2'd0, 2'd0, 2'd0, 2'd0,  2'd0, 2'd0, 2'd0, 2'd0,  // 0xf0
	2'd0, 2'd0, 2'd0, 2'd0,  2'd0, 2'd0, 2'd0, 2'd0,  2'd0, 2'd0, 2'd0, 2'd1,  2'd0, 2'd1, 2'd0, 2'd1,  // 0xe0
	2'd0, 2'd0, 2'd0, 2'd0,  2'd0, 2'd0, 2'd0, 2'd0,  2'd0, 2'd0, 2'd0, 2'd0,  2'd0, 2'd0, 2'd0, 2'd0,  // 0xd0
	2'd3, 2'd3, 2'd3, 2'd3,  2'd3, 2'd3, 2'd3, 2'd3,  2'd3, 2'd3, 2'd3, 2'd3,  2'd3, 2'd3, 2'd3, 2'd3,  // 0xc0
	2'd3, 2'd3, 2'd3, 2'd3,  2'd3, 2'd3, 2'd3, 2'd3,  2'd3, 2'd3, 2'd3, 2'd3,  2'd3, 2'd3, 2'd3, 2'd3,  // 0xb0
	2'd0, 2'd0, 2'd0, 2'd0,  2'd0, 2'd0, 2'd0, 2'd0,  2'd0, 2'd0, 2'd0, 2'd0,  2'd0, 2'd0, 2'd0, 2'd0,  // 0xa0
	2'd0, 2'd0, 2'd0, 2'd0,  2'd0, 2'd0, 2'd0, 2'd0,  2'd0, 2'd0, 2'd0, 2'd0,  2'd0, 2'd0, 2'd0, 2'd0,  // 0x90
	2'd0, 2'd0, 2'd0, 2'd0,  2'd0, 2'd0, 2'd0, 2'd0,  2'd0, 2'd0, 2'd0, 2'd0,  2'd0, 2'd0, 2'd0, 2'd2,  // 0x80
	2'd0, 2'd0, 2'd0, 2'd0,  2'd0, 2'd0, 2'd0, 2'd0,  2'd2, 2'd2, 2'd2, 2'd2,  2'd0, 2'd0, 2'd0, 2'd0,  // 0x70
	2'd0, 2'd0, 2'd0, 2'd0,  2'd0, 2'd0, 2'd0, 2'd0,  2'd0, 2'd0, 2'd0, 2'd0,  2'd0, 2'd0, 2'd0, 2'd0,  // 0x60
	2'd0, 2'd0, 2'd0, 2'd0,  2'd0, 2'd0, 2'd0, 2'd0,  2'd0, 2'd0, 2'd0, 2'd0,  2'd0, 2'd0, 2'd0, 2'd0,  // 0x50
	2'd0, 2'd0, 2'd0, 2'd0,  2'd0, 2'd0, 2'd0, 2'd2,  2'd0, 2'd0, 2'd0, 2'd0,  2'd0, 2'd2, 2'd2, 2'd1,  // 0x40
	2'd0, 2'd0, 2'd0, 2'd0,  2'd0, 2'd0, 2'd0, 2'd1,  2'd0, 2'd0, 2'd0, 2'd0,  2'd0, 2'd0, 2'd0, 2'd0,  // 0x30
	2'd0, 2'd0, 2'd0, 2'd0,  2'd0, 2'd0, 2'd0, 2'd0,  2'd0, 2'd0, 2'd0, 2'd2,  2'd0, 2'd0, 2'd0, 2'd0,  // 0x20
	2'd0, 2'd0, 2'd0, 2'd0,  2'd0, 2'd0, 2'd0, 2'd0,  2'd2, 2'd2, 2'd2, 2'd2,  2'd0, 2'd0, 2'd0, 2'd1,  // 0x10
	2'd1, 2'd2, 2'd0, 2'd0,  2'd0, 2'd0, 2'd0, 2'd1,  2'd0, 2'd0, 2'd2, 2'd1,  2'd0, 2'd0, 2'd0, 2'd0   // 0x00
};

wire [1:0] cmd_len    = dsp_cmd_len[(io_writedata*2) +:2];

wire       cmd_start  = !write_left && io_write && io_address == 4'hC;
wire       cmd_cont   =  write_left && io_write && io_address == 4'hC;
wire       cmd_finish = cmd_recv_d & ~cmd_recv;

wire [7:0] cmd        = cmd_finish ? cmd_curr : 8'h00;

reg cmd_recv;
always @(posedge clk) begin
	if(!rst_n)               cmd_recv <= 1'd0;
	else if(sw_reset)        cmd_recv <= 1'd0;
	else if(cmd_start)       cmd_recv <= 1'd1;
	else if(!write_left)     cmd_recv <= 1'd0;
end

reg cmd_recv_d;
always @(posedge clk) begin
	if(!rst_n)               cmd_recv_d <= 1'd0;
	else if(sw_reset)        cmd_recv_d <= 1'd0;
	else                     cmd_recv_d <= cmd_recv;
end

reg [1:0] write_left;
always @(posedge clk) begin
	if(!rst_n)               write_left <= 2'd0;
	else if(sw_reset)        write_left <= 2'd0;
	else if(cmd_start)       write_left <= cmd_len;
	else if(cmd_cont)        write_left <= write_left - 2'd1;
end

reg [7:0] cmd_curr;
always @(posedge clk) begin
	if(!rst_n)               cmd_curr <= 8'd0;
	else if(sw_reset)        cmd_curr <= 8'd0;
	else if(cmd_start)       cmd_curr <= io_writedata;
end

reg [23:0] write_buffer;
always @(posedge clk) begin
	if(!rst_n)               write_buffer <= 24'd0;
	else if(sw_reset)        write_buffer <= 24'd0;
	else if(cmd_start)       write_buffer <= 24'd0;
	else if(cmd_cont)        write_buffer <= { write_buffer[15:0], io_writedata };
end

//------------------------------------------------------------------------------

// Group 4: DSP configuration
wire cmd_set_sample_rate        =(cmd == 8'h41 || cmd == 8'h42);

// Group B: SB16 16-bit DMA mode (DSP v4.xx only)
// Group C: SB16  8-bit DMA mode (DSP v4.xx only)
// Group D: Miscellaneous
wire cmd_new16      = cmd[7:4] == 4'hB;
wire cmd_new8       = cmd[7:4] == 4'hC;
wire cmd_pause16    = cmd == 8'hD5;
wire cmd_pause8     = cmd == 8'hD0;
wire cmd_go_on16    = cmd == 8'hD6;
wire cmd_go_on8     = cmd == 8'hD4;
wire cmd_exit16     = cmd == 8'hD9;
wire cmd_exit8      = cmd == 8'hDA;
wire cmd_auto16     = cmd == 8'h47;
wire cmd_auto8      = cmd == 8'h45;

// Group E: DSP identification
wire cmd_dsp_version            = cmd == 8'hE1;

/*
 Cx/Bx - Program 8/16-bit DMA mode digitized sound I/O
         Command sequence:  Command, Mode, Lo(Length-1), Hi(Length-1)
         Command:
         ╔════╤════╤════╤══════╤═══════╤══════╤═══════╤════╗
         ║ D7 │ D6 │ D5 │  D4  │  D3   │  D2  │  D1   │ D0 ║
         ╠════╪════╪════╪══════╪═══════╪══════╪═══════╪════╣
         ║  1 │  * │  * │ 16/8 │  A/D  │  A/I │ FIFO  │  0 ║
         ╚════╧════╧════┼──────┼───────┼──────┼───────┼════╝
                        │ 0=8  │ 0=D/A │ 0=SC │ 0=off │
                        │ 1=16 │ 1=A/D │ 1=AI │ 1=on  │
                        └──────┴───────┴──────┴───────┘
         Common commands:
           C8/B8 - single-cycle input
           C0/B0 - single-cycle output
           CE/BE - auto-initialized input
           C6/B6 - auto-initialized output

         Mode:
         ╔════╤════╤══════════╤════════════╤════╤════╤════╤════╗
         ║ D7 │ D6 │    D5    │     D4     │ D3 │ D2 │ D1 │ D0 ║
         ╠════╪════╪══════════╪════════════╪════╪════╪════╪════╣
         ║  0 │  0 │  Stereo  │   Signed   │  0 │  0 │  0 │  0 ║
         ╚════╧════┼──────────┼────────────┼════╧════╧════╧════╝
                   │ 0=Mono   │ 0=unsigned │
                   │ 1=Stereo │ 1=signed   │
                   └──────────┴────────────┘
*/

//------------------------------------------------------------------------------ reply

wire read_ready = read_buffer_size != 0;

wire read_reply = io_read_valid && io_address == 4'hA;

reg [1:0] read_buffer_size;
always @(posedge clk) begin
	if(!rst_n)                              read_buffer_size <= 2'd0;
	else if(sw_reset)                       read_buffer_size <= 2'd1;
	else if(cmd_dsp_version)                read_buffer_size <= 2'd2;
	else if(cmd)                            read_buffer_size <= 2'd0; // all other commands

	else if(read_reply && read_buffer_size) read_buffer_size <= read_buffer_size - 2'd1;
end

reg [15:0] read_buffer;
always @(posedge clk) begin
	if(!rst_n)                              read_buffer <= 16'd0;
	else if(sw_reset)                       read_buffer <= { 8'hAA, 8'hAA };
	else if(cmd_dsp_version)                read_buffer <= { 8'h04, 8'h05 }; // DSP Version: v4.05
	else if(read_reply && read_buffer_size) read_buffer[15:8] <= read_buffer[7:0]; // repeat last byte
end

//------------------------------------------------------------------------------ sample rate

always @(posedge clk) begin
	if(!rst_n || sw_reset)       sample_rate <= 10000; // the cold boot rate
	else if(cmd_set_sample_rate) sample_rate <= write_buffer[15:0];
end

//------------------------------------------------------------------------------ the two transfers

wire       in8, in16;             // it records
wire       lr8, lr16;             // the side it's moving, 1 the right
wire       stereo8, stereo16, signed8, signed16;
wire       played8, played16;     // a sample to play is in, both sides

sound_dsp_dma dma8
(
	.clk(clk), .rst_n(rst_n), .sw_reset(sw_reset), .ce_smp(ce_smp),
	.cmd_new(cmd_new8), .cmd(cmd[3:2]), .params(write_buffer),
	.cmd_pause(cmd_pause8), .cmd_go_on(cmd_go_on8), .cmd_exit(cmd_exit8), .cmd_auto(cmd_auto8),
	.irq(irq8), .irq_ack(io_read_valid && io_address == 4'hE),
	.dma_req(dma_req8), .dma_ack(dma_ack8),
	.is_input(in8), .stereo(stereo8), .is_signed(signed8), .lr(lr8), .played(played8)
);

sound_dsp_dma dma16
(
	.clk(clk), .rst_n(rst_n), .sw_reset(sw_reset), .ce_smp(ce_smp),
	.cmd_new(cmd_new16), .cmd(cmd[3:2]), .params(write_buffer),
	.cmd_pause(cmd_pause16), .cmd_go_on(cmd_go_on16), .cmd_exit(cmd_exit16), .cmd_auto(cmd_auto16),
	.irq(irq16), .irq_ack(io_read_valid && io_address == 4'hF),
	.dma_req(dma_req16), .dma_ack(dma_ack16),
	.is_input(in16), .stereo(stereo16), .is_signed(signed16), .lr(lr16), .played(played16)
);

//------------------------------------------------------------------------------ recording

// Both sides of the moment the sample clock ticks. Mono is the left's alone
reg [15:0] in_l, in_r;
always @(posedge clk) if(ce_smp) {in_l, in_r} <= {adc_l, adc_r};

wire [15:0] rec16 = lr16 ? in_r : in_l;
wire  [7:0] rec8  = lr8  ? in_r[15:8] : in_l[15:8];
assign dma_writedata16 = {rec16[15] ^ ~signed16, rec16[14:0]};
assign dma_writedata8  = {rec8[7]   ^ ~signed8,  rec8[6:0]};

//------------------------------------------------------------------------------ playing

reg [15:0] sample_dma[2];
always @(posedge clk) begin
	if(dma_ack16 && !in16)    sample_dma[lr16] <= dma_readdata16;
	else if(dma_ack8 && !in8) sample_dma[lr8]  <= {dma_readdata8, 8'd0};
end

reg sample_output, sample_stereo, sample_signed;
always @(posedge clk) begin
	sample_output <= played8 | played16;
	sample_stereo <= played16 ? stereo16 : stereo8;
	sample_signed <= played16 ? signed16 : signed8;
end

// Signed samples
wire [15:0] sample_dma_r = sample_dma[sample_stereo];

always @(posedge clk) begin
	if(!rst_n) begin
		sample_value_l <= 0;
		sample_value_r <= 0;
	end
	else if(sample_output) begin
		sample_value_l <= {sample_dma[0][15] ^ ~sample_signed, sample_dma[0][14:0]};
		sample_value_r <= {sample_dma_r[15]  ^ ~sample_signed, sample_dma_r[14:0]};
	end
end

endmodule

//------------------------------------------------------------------------------

// Skink Max: one of the DSP's transfers, the 8-bit or the 16-bit: what its
// commands set, its DMA requests at the sample clock, a block's length and
// the interrupt at its end. From sound_dsp, which had one for both.
module sound_dsp_dma
(
	input             clk,
	input             rst_n,
	input             sw_reset,
	input             ce_smp,

	input             cmd_new,
	input       [1:0] cmd,       // its bits 3 (input) and 2 (auto-init)
	input      [23:0] params,    // the mode, then the length less 1, low byte first
	input             cmd_pause,
	input             cmd_go_on,
	input             cmd_exit,
	input             cmd_auto,

	output reg        irq,
	input             irq_ack,

	output reg        dma_req,
	input             dma_ack,

	output reg        is_input,
	output reg        stereo,
	output reg        is_signed,
	output reg        lr,
	output            played
);

// A new command waits for the block in progress to end, or for a pause
reg        waiting, new_input, new_auto, new_stereo, new_signed;
reg [15:0] block_size;
reg        running, autoinit;
reg [15:0] len_left;

wire xfer     = dma_req && dma_ack;                // a sample, of one side
wire done     = xfer && (!stereo || lr);           // both sides
wire ends     = running && xfer && !len_left;
wire finished = ends && !autoinit;
wire restart  = ends &&  autoinit;
wire start    = waiting && (!running || restart);

assign played = done && !is_input;

always @(posedge clk) begin
	if(!rst_n || sw_reset) begin
		waiting    <= 1'b0;
		block_size <= 16'd0;
	end
	else if(cmd_new) begin
		waiting                  <= 1'b1;
		{new_input, new_auto}    <= cmd;
		{new_stereo, new_signed} <= params[21:20];
		block_size               <= {params[7:0], params[15:8]};
	end
	else if(start)               waiting <= 1'b0;
end

always @(posedge clk) begin
	if(!rst_n || sw_reset)       len_left <= 16'd0;
	else if(start || restart)    len_left <= block_size;
	else if(xfer && |len_left)   len_left <= len_left - 1'd1;
end

always @(posedge clk) begin
	if(!rst_n || sw_reset)             running <= 1'b0;
	else if(cmd_pause || finished)     running <= 1'b0;
	else if(cmd_go_on || start)        running <= 1'b1;
end

always @(posedge clk) begin
	if(!rst_n || sw_reset) {autoinit, is_input, stereo, is_signed} <= 4'd0;
	else if(start)         {autoinit, is_input, stereo, is_signed} <= {new_auto, new_input, new_stereo, new_signed};
	else if(cmd_exit)      autoinit <= 1'b0;
	else if(cmd_auto)      autoinit <= 1'b1;
end

always @(posedge clk) begin
	if(!rst_n || sw_reset)      dma_req <= 1'b0;
	else if(done)               dma_req <= 1'b0;
	else if(running && ce_smp)  dma_req <= 1'b1;
end

always @(posedge clk) lr <= dma_req & (lr ^ (dma_ack & stereo));

always @(posedge clk) begin
	if(!rst_n || sw_reset)      irq <= 1'b0;
	else if(ends)               irq <= 1'b1;
	else if(irq_ack)            irq <= 1'b0;
end

endmodule
