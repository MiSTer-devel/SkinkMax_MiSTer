// SPDX-License-Identifier: GPL-3.0-or-later
// Skink Max: the OPL3, Yamaha's YMF262 FM synthesiser, as gtaylormb's
// opl3_fpga (rtl/opl3, LGPL-3.0; see rtl/opl3/README.md). It runs from its
// own clock, clk_opl, 12.727 MHz (700 MHz / 55), and makes a stereo sample
// every 256 of those, 49.716 kHz, as the chip's 14.318 MHz / 288 makes
// 49.716 kHz. Its samples are summed with the sound's (skinkmax_soc).
//
// The chip's four ports are the first four bytes of the page, written and
// read a byte at a time, as an ISA card has them at 0x388:
//
//   +0x0  write: the address of a register in bank 0; read: the status
//   +0x1  write: data, to the register last addressed
//   +0x2  write: the address of a register in bank 1; read: 0xFF
//   +0x3  write: data, as +0x1; read: 0xFF
//
// and one 64-bit register, read only, counting samples held at the ends of
// 16 bits, from power-on, wrapping:
//
//   +0x8  [31:0] by the chip's own sum of its channels; [63:32] where its
//         sample is summed with the SB16's and the GUS's (mix_cut, from
//         skinkmax_mix)
//
// Every other access answers an error. The chip's timers and its IRQ are
// there (the status register's bits, and the PLIC's source 8). No write
// waits are needed: writes go into a FIFO of 64 and the bus holds a write
// while the FIFO is full, so none is lost however fast they come.

module skinkmax_opl3
(
	input             clk,       // clk_sys
	input             clk_opl,
	input             reset,

	input             sel,
	input             write,
	input      [11:0] offset,    // 8-aligned
	input      [63:0] wdata,
	input       [7:0] mask,
	output     [63:0] rdata,     // valid the cycle after sel
	output reg        rerror,
	output            busy,      // the bus mustn't take an access now

	output            irq,

	output reg [15:0] left = 0,
	output reg [15:0] right = 0,
	input             mix_cut    // left or right, summed with the others, is held at an end
);

// The port an access is for: a single byte among the first four
wire       port_ok = offset == 0 && (mask == 8'h01 || mask == 8'h02 || mask == 8'h04 || mask == 8'h08);
wire       cuts_ok = offset == 8 && !write && mask == 8'hFF;
wire [1:0] port    = mask[1] ? 2'd1 : mask[2] ? 2'd2 : mask[3] ? 2'd3 : 2'd0;
wire [7:0] byte_in = wdata[8 * port +: 8];

// opl3_fpga's host side takes its strobes a cycle late and counts each
// from its edge, so accesses come at least two cycles apart; and its FIFO's
// full flag shows a write two cycles after it's taken.
reg  took = 0;
wire wr_full;
assign busy = took || wr_full;

wire       go    = sel && port_ok;
wire [7:0] dout;
wire       irq_n, sample_valid, chip_cut;
wire signed [15:0] sample_l, sample_r;

opl3 opl3
(
	.clk(clk_opl),
	.clk_host(clk),
	.clk_dac(clk),
	.ic_n(!reset),
	.cs_n(!go),
	.rd_n(!(go && !write)),
	.wr_n(!(go && write)),
	.address(go ? port : 2'd0),
	.din(byte_in),
	.dout(dout),
	.sample_valid(sample_valid),
	.sample_l(sample_l),
	.sample_r(sample_r),
	.led(),
	.irq_n(irq_n),
	.wr_full(wr_full),
	.channel_clamped(chip_cut)
);

// dout is the port read the cycle before, so it's the answer now
reg  [31:0] chip_cuts = 0, mix_cuts = 0;
reg  [63:0] cuts_read;
reg         was_cuts = 0;
assign rdata = was_cuts ? cuts_read : {8{dout}};

always @(posedge clk) begin
	took      <= sel;
	rerror    <= sel && !port_ok && !cuts_ok;
	was_cuts  <= sel && cuts_ok;
	cuts_read <= {mix_cuts, chip_cuts};
end

// ---- Into clk: a toggle for each sample; the sample holds 256 clk_opl
// cycles, so it's steady long after the toggle crosses ----
reg sample_toggle = 0;
always @(posedge clk_opl) if (sample_valid) sample_toggle <= !sample_toggle;

reg [2:0] toggle_sync = 0;
reg [1:0] irq_sync = 2'b11;
reg       new_sample = 0;    // left and right took a sample last cycle
always @(posedge clk) begin
	toggle_sync <= {toggle_sync[1:0], sample_toggle};
	irq_sync    <= {irq_sync[0], irq_n};
	new_sample  <= toggle_sync[2] != toggle_sync[1];
	if (toggle_sync[2] != toggle_sync[1]) begin
		left  <= sample_l;
		right <= sample_r;
		if (chip_cut)
			chip_cuts <= chip_cuts + 1'd1;
	end
	// Once a sample, with the others' samples of the moment
	if (new_sample && mix_cut)
		mix_cuts <= mix_cuts + 1'd1;
	if (reset) begin
		left  <= 0;
		right <= 0;
	end
end

assign irq = !irq_sync[1];

endmodule
