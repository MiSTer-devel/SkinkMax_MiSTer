// SPDX-License-Identifier: GPL-3.0-or-later
// Skink Max: the keyboard, a PS/2 port with the registers of Intel's
// (Altera's) University Program PS/2 core, so Linux's own altera_ps2
// ("altr,ps2-1.0") and atkbd run it. On the other end of the wires is the
// keyboard MiSTer emulates in hps_io (its ps2_device), which answers the
// commands atkbd sends (reset, ID, LEDs).
//
// The registers, 32-bit:
//
//   +0x00 data     read: [7:0] the oldest byte received, taken; [15] it's
//                  there; [31:16] how many bytes there were, this one
//                  included; write: [7:0] a byte to send
//   +0x04 control  [0] interrupt while bytes are waiting; read: [8] bytes
//                  are waiting, [10] a byte couldn't be sent (the keyboard
//                  didn't clock it or didn't acknowledge it), cleared by
//                  writing control
//
// Received: frames of a start bit, 8 bits LSB first, odd parity and a stop
// bit, read on the clock's falling edges, into a 16-byte FIFO. A frame with
// a bad start, parity or stop bit is dropped, and so are bytes that arrive
// to a full FIFO. A frame that stops partway is dropped after 200 us with no
// clock, two bits at PS/2's slowest: so a receiver that starts partway
// through a byte (out of a reset) is back in step by the gap before the
// next.
//
// Sent, as a PS/2 host does: once no frame is coming in (the clock is
// high, and data hasn't fallen in the last 100 us, as a start bit does half
// a clock before the clock first falls), hold the clock
// low for 100 us, take data low (the start bit), let the clock go; then
// each falling edge of the keyboard's clock puts out the next bit (8 bits,
// odd parity, the stop bit), and the 11th must find data low (the
// keyboard's acknowledgement). It gives up after 20 ms. A byte written
// while one is going waits for it.
//
// The wires are open collector: each end only pulls low, so the line is
// low when either does. hps_io's keyboard leaves its data line at its
// power-up value, low on the FPGA, until it first sends; so data held low
// on its own means nothing.

module skinkmax_ps2
#(
	parameter integer CLK_HZ = 70_000_000
)
(
	input             clk,
	input             reset,

	input             sel,
	input             write,
	input       [2:0] offset,    // 8-aligned
	input      [63:0] wdata,
	input       [7:0] mask,
	output reg [63:0] rdata,     // valid the cycle after sel
	output reg        rerror,

	output            irq,

	// hps_io's emulated keyboard: its pulls in, ours out
	input             kbd_clk_in,
	input             kbd_dat_in,
	output reg        clk_out = 1,
	output reg        dat_out = 1
);

localparam integer T_INHIBIT = CLK_HZ / 10_000;    // 100 us
localparam integer T_START   = CLK_HZ / 50_000;    // 20 us, data low before the clock goes
localparam integer T_QUIET   = CLK_HZ / 10_000;    // 100 us
localparam integer T_FRAME   = CLK_HZ / 5_000;     // 200 us
localparam integer T_SEND    = CLK_HZ / 50;        // 20 ms

// ---- The lines ----
reg [2:0] clk_s = '1, dat_s = '1;
always @(posedge clk) begin
	clk_s <= {clk_s[1:0], kbd_clk_in & clk_out};
	dat_s <= {dat_s[1:0], kbd_dat_in & dat_out};
end
wire line_dat = dat_s[1];
wire fall     = clk_s[2] && !clk_s[1];

// How long since data last fell, up to T_QUIET
reg [15:0] since_dat_fell = 0;
always @(posedge clk)
	if (dat_s[2] && !dat_s[1]) since_dat_fell <= 0;
	else if (since_dat_fell != T_QUIET) since_dat_fell <= since_dat_fell + 1'd1;

// ---- The FIFO ----
reg [7:0] fifo [16];
reg [3:0] f_rd, f_wr;
reg [4:0] f_count;
wire      f_full = f_count == 16;

// ---- Registers ----
reg       re;
reg       ce;
reg       tx_pending;
reg [7:0] tx_byte;

assign irq = re && f_count != 0;

// ---- Receiving and sending ----
typedef enum logic [2:0] {S_IDLE, S_RX, S_INHIBIT, S_START, S_TX, S_ACK, S_DONE} state_t;
state_t   state;
reg [3:0] bits;        // received or sent so far
reg [9:0] shift;       // receiving: start, data, parity in [0], [8:1], [9];
                       // sending: data, parity, stop
reg [21:0] timer;

wire       push      = state == S_RX && fall && bits == 10;
wire       frame_ok  = !shift[0] && line_dat && (^shift[9:1]);   // start 0, stop 1, odd parity
wire       pop       = sel && !write && offset == 0 && mask[3:0] != 0 && f_count != 0;

always @(posedge clk) begin
	rerror <= 0;
	timer  <= timer + 1'd1;

	case (state)
		S_IDLE: begin
			clk_out <= 1;
			dat_out <= 1;
			bits    <= 0;
			timer   <= 0;
			if (fall) begin
				// The start bit
				shift <= {line_dat, shift[9:1]};
				bits  <= 1;
				state <= S_RX;
			end else if (tx_pending && clk_s[1] && since_dat_fell == T_QUIET) begin
				tx_pending <= 0;
				shift      <= {1'b1, ~^tx_byte, tx_byte};
				clk_out    <= 0;
				state      <= S_INHIBIT;
			end
		end
		S_RX: begin
			if (fall) begin
				timer <= 0;
				if (bits == 10) state <= S_IDLE;
				else begin
					shift <= {line_dat, shift[9:1]};
					bits  <= bits + 1'd1;
				end
			end else if (timer == T_FRAME) state <= S_IDLE;
		end
		S_INHIBIT:
			if (timer == T_INHIBIT) begin
				dat_out <= 0;
				timer   <= 0;
				state   <= S_START;
			end
		S_START:
			if (timer == T_START) begin
				clk_out <= 1;
				timer   <= 0;
				state   <= S_TX;
			end
		S_TX: begin
			if (fall) begin
				dat_out <= shift[0];
				shift   <= {1'b1, shift[9:1]};
				bits    <= bits + 1'd1;
				if (bits == 9) state <= S_ACK;
			end else if (timer == T_SEND) begin
				ce    <= 1;
				state <= S_IDLE;
			end
		end
		S_ACK: begin
			if (fall) begin
				dat_out <= 1;
				if (line_dat) ce <= 1;
				state <= S_DONE;
			end else if (timer == T_SEND) begin
				dat_out <= 1;
				ce      <= 1;
				state   <= S_IDLE;
			end
		end
		S_DONE:
			// The keyboard lets data go after its acknowledgement
			if ((line_dat && clk_s[1]) || timer == T_SEND) state <= S_IDLE;
		default: state <= S_IDLE;
	endcase

	// The FIFO
	if (push && frame_ok && !f_full) begin
		fifo[f_wr] <= shift[8:1];
		f_wr <= f_wr + 1'd1;
	end
	if (pop) f_rd <= f_rd + 1'd1;
	f_count <= f_count + (push && frame_ok && !f_full) - pop;

	// The registers
	if (sel && !write)
		rdata <= {16'd0, 5'd0, ce, 1'b0, f_count != 0, 7'd0, re,
		          11'd0, f_count, f_count != 0, 7'd0, fifo[f_rd]};
	if (sel && write && offset == 0) begin
		if (mask[0]) begin
			tx_byte    <= wdata[7:0];
			tx_pending <= 1;
		end
		if (mask[4]) begin
			re <= wdata[32];
			ce <= 0;
		end
	end

	if (reset) begin
		state      <= S_IDLE;
		clk_out    <= 1;
		dat_out    <= 1;
		re         <= 0;
		ce         <= 0;
		tx_pending <= 0;
		f_rd       <= 0;
		f_wr       <= 0;
		f_count    <= 0;
	end
end

endmodule
