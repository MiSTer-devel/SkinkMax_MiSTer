// SPDX-License-Identifier: GPL-3.0-or-later
// Skink Max: the mouse and the pads, as MiSTer hands them over in hps_io
// (ps2_mouse, ps2_mouse_ext, joystick_N and their analog sticks). Linux's
// driver is ours (skinkmax-os's linux/kernel/skinkmax_input.c).
//
// The registers, 64-bit:
//
//   +0x00 mouse    read: [15:0] how far it moved right, [31:16] how far up,
//                  [47:32] the wheel's clicks, signed as MiSTer sends them,
//                  all since the last read, which clears them;
//                  [50:48] the left, right and middle buttons, [63:56] the
//                  extra buttons, as they are now
//   +0x08 status   read: [0] the mouse has moved or a button has changed
//                  since the mouse was read, [13:8] each pad has changed
//                  since it was read
//   +0x10 ie       [0] interrupt for the mouse, [1] for the pads
//   +0x40 pad 0    read: [31:0] the buttons, as the core's J1 line in the
//                  OSD names them, [47:32] the left stick, [63:48] the
//                  right stick (each Y in the high byte, X in the low byte,
//                  -127 to 127)
//   +0x48-0x68     pads 1 to 5, the same
//
// The movement counts saturate at -32768 and 32767 rather than wrap.

module skinkmax_input
(
	input             clk,
	input             reset,

	input             sel,
	input             write,
	input       [6:0] offset,    // 8-aligned
	input      [63:0] wdata,
	input       [7:0] mask,
	output reg [63:0] rdata,     // valid the cycle after sel
	output reg        rerror,

	output            irq,

	input      [24:0] ps2_mouse,
	input      [15:0] ps2_mouse_ext,
	input      [31:0] joystick  [6],
	input      [15:0] analog_l  [6],
	input      [15:0] analog_r  [6]
);

reg  [1:0] ie;
reg        mouse_changed;
reg  [5:0] pad_changed;
reg [15:0] dx, dy, dw;
reg  [7:0] btn, xbtn;
reg        strobe_old = 0;
reg [63:0] pad_old [6];

assign irq = (ie[0] && mouse_changed) || (ie[1] && pad_changed != 0);

// a + b, held at the ends of a signed 16-bit range
function automatic [15:0] sat_add(input [15:0] a, input [15:0] b);
	reg [16:0] s;
	s = {a[15], a} + {b[15], b};
	sat_add = (s[16] != s[15]) ? (s[16] ? 16'h8000 : 16'h7FFF) : s[15:0];
endfunction

// A mouse event: PS/2's movement packet, 9-bit X and Y with their sign bits
// in the first byte; the wheel's 8 bits are signed
wire        event_in = ps2_mouse[24] != strobe_old;
wire [15:0] ev_dx    = {{8{ps2_mouse[4]}}, ps2_mouse[15:8]};
wire [15:0] ev_dy    = {{8{ps2_mouse[5]}}, ps2_mouse[23:16]};
wire [15:0] ev_dw    = {{8{ps2_mouse_ext[7]}}, ps2_mouse_ext[7:0]};
wire        rd_mouse = sel && !write && offset == 7'h00;

wire [63:0] pad_now [6];
genvar g;
generate
	for (g = 0; g < 6; g++) begin : pads
		assign pad_now[g] = {analog_r[g], analog_l[g], joystick[g]};
	end
endgenerate

always @(posedge clk) begin
	rerror     <= 0;
	strobe_old <= ps2_mouse[24];

	// The mouse: a read takes what's been counted, and counting restarts
	// from the event in the same cycle, if there is one
	if (event_in) begin
		dx            <= sat_add(rd_mouse ? 16'd0 : dx, ev_dx);
		dy            <= sat_add(rd_mouse ? 16'd0 : dy, ev_dy);
		dw            <= sat_add(rd_mouse ? 16'd0 : dw, ev_dw);
		btn           <= {5'd0, ps2_mouse[2:0]};
		xbtn          <= ps2_mouse_ext[15:8];
		mouse_changed <= 1;
	end else if (rd_mouse) begin
		dx            <= 0;
		dy            <= 0;
		dw            <= 0;
		mouse_changed <= 0;
	end

	// The pads
	for (int i = 0; i < 6; i++) begin
		pad_old[i] <= pad_now[i];
		if (sel && !write && offset == 7'h40 + 7'(i * 8)) pad_changed[i] <= 0;
		if (pad_now[i] != pad_old[i]) pad_changed[i] <= 1;
	end

	// The registers
	if (sel && !write) begin
		rdata <= 0;
		case (offset)
			7'h00: rdata <= {xbtn, btn, dw, dy, dx};
			7'h08: rdata <= {50'd0, pad_changed, 7'd0, mouse_changed};
			7'h10: rdata <= {62'd0, ie};
			7'h40: rdata <= pad_now[0];
			7'h48: rdata <= pad_now[1];
			7'h50: rdata <= pad_now[2];
			7'h58: rdata <= pad_now[3];
			7'h60: rdata <= pad_now[4];
			7'h68: rdata <= pad_now[5];
			default: rerror <= 1;
		endcase
	end
	if (sel && write) begin
		if (offset == 7'h10 && mask[0]) ie <= wdata[1:0];
		else rerror <= 1;
	end

	if (reset) begin
		ie            <= 0;
		mouse_changed <= 0;
		pad_changed   <= 0;
		dx            <= 0;
		dy            <= 0;
		dw            <= 0;
	end
end

endmodule
