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
// SB16's own (DSP 4.xx) playback: the Bxh and Cxh commands, the sample rate,
// pause and go on, and the version. Left out are what nothing here uses: the
// DSP 1.xx-3.xx playback, ADPCM, the test and identification commands, MIDI
// and the sound input. Those commands still take their bytes, and do
// nothing. An input command runs its DMA and interrupts, and stores nothing.
module sound_dsp
(
	input             clk,
	input             rst_n,

	// Skink Max: the sample clock is skinkmax_sb16_rate's
	output reg [15:0] sample_rate,
	input             ce_smp,

	output reg        irq8,
	output reg        irq16,

	//io slave 0-Fh
	input       [3:0] io_address,
	input             io_read,
	output      [7:0] io_readdata,
	input             io_write,
	input       [7:0] io_writedata,

	//dma
	output            dma_req8,
	output            dma_req16,
	input             dma_ack,
	input      [15:0] dma_readdata,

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
wire cmd_auto_dma_continue      =(cmd == 8'h45 || cmd == 8'h47);

// Group B: SB16 16-bit DMA mode (DSP v4.xx only)
// Group C: SB16  8-bit DMA mode (DSP v4.xx only)
wire cmd_new_dma                =(cmd[7:4] == 4'hB || cmd[7:4] == 4'hC);

// Group D: Miscellaneous
wire cmd_dma_pause_start        = cmd == 8'hD0 || (cmd == 8'hD5);
wire cmd_dma_pause_end          = cmd == 8'hD4 || (cmd == 8'hD6);
wire cmd_auto_dma_exit          = cmd == 8'hDA || (cmd == 8'hD9);

// Group E: DSP identification
wire cmd_dsp_version            = cmd == 8'hE1;

wire cmd_new_single_output      = cmd_new_dma & ~cmd[2] & ~cmd[3];
wire cmd_new_auto_output        = cmd_new_dma &  cmd[2] & ~cmd[3];
wire cmd_new_single_input       = cmd_new_dma & ~cmd[2] &  cmd[3];
wire cmd_new_auto_input         = cmd_new_dma &  cmd[2] &  cmd[3];
wire cmd_new_block_size         = cmd_new_dma;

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

//------------------------------------------------------------------------------

reg [15:0] block_size;
always @(posedge clk) begin
	if(!rst_n)                  block_size <= 16'h07ff;
	else if(sw_reset)           block_size <= 16'd0;
	else if(cmd_new_block_size) block_size <= { write_buffer[7:0], write_buffer[15:8] };
end

//------------------------------------------------------------------------------ sample rate

always @(posedge clk) begin
	if(!rst_n || sw_reset)       sample_rate <= 10000; // the cold boot rate
	else if(cmd_set_sample_rate) sample_rate <= write_buffer[15:0];
end

//------------------------------------------------------------------------------ irq

always @(posedge clk) begin
	if(!rst_n || sw_reset)                                     irq8 <= 1'b0;
	else if((dma_finished || dma_auto_restart) && ~dma_16_req) irq8 <= 1'b1;
	else if(io_read_valid && io_address == 4'hE)               irq8 <= 1'b0;
end

always @(posedge clk) begin
	if(!rst_n || sw_reset)                                    irq16 <= 1'b0;
	else if((dma_finished || dma_auto_restart) && dma_16_req) irq16 <= 1'b1;
	else if(io_read_valid && io_address == 4'hF)              irq16 <= 1'b0;
end

//------------------------------------------------------------------------------ dma commands

localparam [4:0] S_IDLE                 = 5'd0;
localparam [4:0] S_OUT_SINGLE_NEW       = 5'd18;
localparam [4:0] S_OUT_AUTO_NEW         = 5'd19;
localparam [4:0] S_IN_SINGLE_NEW        = 5'd20;
localparam [4:0] S_IN_AUTO_NEW          = 5'd21;

reg [4:0] dma_command;

always @(posedge clk) begin
	if(!rst_n)                                  dma_command <= S_IDLE;
	else if(sw_reset)                           dma_command <= S_IDLE;

	else if(cmd_new_single_output)              dma_command <= S_OUT_SINGLE_NEW;
	else if(cmd_new_auto_output)                dma_command <= S_OUT_AUTO_NEW;
	else if(cmd_new_single_input)               dma_command <= S_IN_SINGLE_NEW;
	else if(cmd_new_auto_input)                 dma_command <= S_IN_AUTO_NEW;

	else if(dma_single_start || dma_auto_start) dma_command <= S_IDLE;
end

//------------------------------------------------------------------------------ dma

wire dma_single_start = dma_restart_possible && (
	dma_command == S_OUT_SINGLE_NEW  || dma_command == S_IN_SINGLE_NEW
);

wire dma_auto_start = dma_restart_possible && (
	dma_command == S_OUT_AUTO_NEW  || dma_command == S_IN_AUTO_NEW
);

wire dma_new_start = dma_restart_possible && (
	dma_command == S_OUT_SINGLE_NEW  || dma_command == S_IN_SINGLE_NEW ||
	dma_command == S_OUT_AUTO_NEW  || dma_command == S_IN_AUTO_NEW
);

reg dma_normal_req;
always @(posedge clk) begin
	if(!rst_n)                         dma_normal_req <= 1'b0;
	else if(sw_reset)                  dma_normal_req <= 1'b0;
	else if(dma_valid)                 dma_normal_req <= 1'b0;
	else if(dma_in_progress && ce_smp) dma_normal_req <= 1'b1;
end

wire dma_valid  = dma_normal_req && dma_ack_w;
wire dma_output = ~dma_is_input && dma_valid;

wire dma_finished = dma_in_progress && ~dma_autoinit && !len_left && (dma_valid|dma_ack_stereo);

wire dma_auto_restart = dma_in_progress && dma_autoinit && !len_left && (dma_valid|dma_ack_stereo);

// After receiving a new DMA command the DSP will finish transferring any bytes for the current output command,
// or if DMA has been paused then a new command can start immediately.
wire dma_restart_possible = ~dma_in_progress || dma_auto_restart;

reg [15:0] len_left;
always @(posedge clk) begin
	if(!rst_n)                                              len_left <= 16'd0;
	else if(sw_reset)                                       len_left <= 16'd0;
	else if(dma_single_start)                               len_left <= { write_buffer[7:0], write_buffer[15:8] };
	else if(dma_auto_start || dma_auto_restart)             len_left <= { block_size };
	else if((dma_valid|dma_ack_stereo) && len_left > 16'd0) len_left <= len_left - 1'd1;
	else if(dma_finished)                                   len_left <= 16'd0;
end

reg dma_in_progress;
always @(posedge clk) begin
	if(!rst_n)                                                       dma_in_progress <= 1'b0;
	else if(sw_reset)                                                dma_in_progress <= 1'b0;
	else if(cmd_dma_pause_start || dma_finished)                     dma_in_progress <= 1'b0;
	else if(cmd_dma_pause_end || dma_single_start || dma_auto_start) dma_in_progress <= 1'b1;
end

reg dma_is_input;
always @(posedge clk) begin
	if(!rst_n)                                                                dma_is_input <= 1'b0;
	else if(sw_reset)                                                         dma_is_input <= 1'b0;
	else if((dma_single_start || dma_auto_start) 
	 && (   dma_command == S_IN_SINGLE_NEW  || dma_command == S_IN_AUTO_NEW)) dma_is_input <= 1'b1;
	else if(dma_single_start || dma_auto_start)                               dma_is_input <= 1'b0;
end

reg dma_autoinit;
always @(posedge clk) begin
	if(!rst_n)                     dma_autoinit <= 1'b0;
	else if(sw_reset)              dma_autoinit <= 1'b0;
	else if(dma_single_start)      dma_autoinit <= 1'b0;
	else if(dma_auto_start)        dma_autoinit <= 1'b1;
	else if(cmd_auto_dma_exit)     dma_autoinit <= 1'b0;
	else if(cmd_auto_dma_continue) dma_autoinit <= 1'b1;
end

//------------------------------------------------------------------------------

reg [3:0] dma_format; // 16/8, 0, stereo/mono, signed/unsigned
always @(posedge clk) begin
	if(!rst_n || sw_reset)                     dma_format <= 0;
	else if(dma_new_start)                     dma_format <= {cmd_curr[4], 1'b0, write_buffer[21:20]};
	else if(dma_single_start | dma_auto_start) dma_format <= 0;
end

wire   dma_16_req = dma_format[3];

wire   dma_req    = dma_normal_req;
assign dma_req8   = dma_req & ~dma_16_req;
assign dma_req16  = dma_req &  dma_16_req;

wire   dma_ack_w      = dma_ack & (~dma_format[1] |  sample_lr);
wire   dma_ack_stereo = dma_ack & ( dma_format[1] & ~sample_lr);

reg        sample_output;
reg        sample_lr;
reg [15:0] sample_dma[2];
always @(posedge clk) begin
	sample_lr <= dma_req & (sample_lr ^ (dma_ack & dma_format[1]));
	sample_output <= dma_output;

	if(dma_ack) begin
		if(~dma_16_req) sample_dma[sample_lr] <= {dma_readdata[7:0],8'd0};
		else            sample_dma[sample_lr] <= dma_readdata;
	end
end

//------------------------------------------------------------------------------

// Signed samples
wire [15:0] sample_dma_l = {            sample_dma[0][15] ^ ~dma_format[0],             sample_dma[0][14:0]};
wire [15:0] sample_dma_r = {sample_dma[dma_format[1]][15] ^ ~dma_format[0], sample_dma[dma_format[1]][14:0]};

// Attenuation should not be needed
//wire [15:0] sample_dma_l_attenuated = {sample_dma_l[15], sample_dma_l[15:1]}; // (-6dB)
//wire [15:0] sample_dma_r_attenuated = {sample_dma_r[15], sample_dma_r[15:1]}; // (-6dB)

always @(posedge clk) begin
	if(!rst_n) begin
		sample_value_l <= 0;
		sample_value_r <= 0;
	end
	else if(sample_output) begin
		sample_value_l <= sample_dma_l;
		sample_value_r <= sample_dma_r;
	end
end

//------------------------------------------------------------------------------

endmodule
