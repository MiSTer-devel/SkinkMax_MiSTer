// SPDX-License-Identifier: GPL-3.0-or-later
// Skink Max: the framebuffer
// (https://bleach86.github.io/skinkmax-os/hardware/video.html).
//
// VGA's two frames, from its 25.175 MHz pixel clock: 640x480 at 60 Hz
// (800x525 a frame, both syncs negative), or the 400-line frame at 70 Hz
// that VGA's 320x200, 640x400 and 640x350 had (800x449, hsync negative,
// vsync positive). MiSTer's scaler takes either to HDMI. The picture is
// read from the SDRAM a line ahead of the beam, into a line buffer of two
// lines.
//
// THE REGISTERS, at 0x1000_1000. MODE, BASE, PITCH and LINES are pending
// until the next vblank starts, so a picture changes only between frames:
// write the lot, and they all take effect together. Reads give the pending
// values.
//
//   0x000  MODE    [1:0] format: 0 8-bit indexed, 1 RGB565, 2 XRGB8888
//                        (3 shows black)
//                  [2]   doubled: 320 pixels wide, each line shown twice
//                  [3]   on (off: the screen is black, or dark blue while
//                        the CPU runs)
//                  [4]   lines once: with [2], each line shown once, for
//                        320x400 and the like
//                  [5]   70 Hz: the 400-line frame (otherwise 640x480's)
//   0x008  BASE    the first line's address, in the SDRAM (0x6000_0000 to
//                  0x67FF_FFFF); a multiple of 4
//   0x010  PITCH   bytes from one line's start to the next's; a multiple of 4
//   0x018  LINES   lines in the picture, up to the frame's 480 or 400 (half
//                  that with each line shown twice); fewer are centred,
//                  black above and below (320x200 doubled in the 480-line
//                  frame: 400 lines, 40 black at the top and bottom)
//   0x020  STATUS  [0]  vblank: set as each vblank starts; write 1 to clear
//                  [1]  in vblank now (read only)
//                  [2]  a change pending till the next vblank (read only)
//                  [63:32] frames: vblanks since the core started
//   0x028  IRQ     [0]  interrupt on STATUS bit 0
//   0x400  PALETTE 256 entries of 32 bits, 0x00RRGGBB, entry n at 0x400 + 4n;
//                  takes effect at once; a store to any of an entry's bytes
//                  writes it whole, so write each with a 32-bit store (or two
//                  with a 64-bit one); reads give 0
//
// A line's bytes: 640 or 320 pixels at 1, 2 or 4 bytes each, little-endian
// (RGB565: blue in bits 4-0; XRGB8888: blue in byte 0).
//
// THE CLOCKS. The registers are clk_sys's, the SDRAM's runs clk_mem's, the
// beam clk_vid's. The pending registers become live when clk_vid's vblank
// reaches clk_sys; clk_vid copies the live ones 20 lines into vblank, when
// they've settled, and asks clk_mem for each line by a toggle, the line's
// address and length held till the next. A change of frame takes the beam
// to the same place in the new frame's vblank, so the frame it happens in
// is whole, with one vsync.

module skinkmax_video
(
	input             clk_sys,
	input             reset,        // the CPU's
	input             running,

	input             reg_sel,      // an access, answered the next cycle
	input             reg_write,
	input      [11:0] reg_offset,   // a multiple of 8
	input      [63:0] reg_wdata,
	input       [7:0] reg_mask,
	output reg [63:0] reg_rdata = 0,
	output reg        reg_error = 0,
	output            irq,

	input             clk_mem,
	output reg        fb_valid = 0,
	output     [25:0] fb_addr,
	output reg  [6:0] fb_len = 0,
	input             fb_take,
	input             fb_dvalid,
	input      [15:0] fb_data,

	input             clk_vid,      // 25.175 MHz, one pixel a clock
	output reg        hblank = 0,
	output reg        vblank = 0,
	output reg        hsync = 1,
	output reg        vsync = 1,
	output reg  [7:0] r = 0,
	output reg  [7:0] g = 0,
	output reg  [7:0] b = 0
);

localparam [1:0] F_C8 = 2'd0, F_RGB565 = 2'd1, F_XRGB8888 = 2'd2;

// ===================================================================
// clk_sys: the registers
// ===================================================================

reg  [5:0] mode_n = 0,  mode_l = 0;
reg [31:0] base_n = 0,  base_l = 0;
reg [15:0] pitch_n = 0, pitch_l = 0;
reg  [8:0] lines_n = 0, lines_l = 0;
reg        pending = 0, vbl_flag = 0, irq_en = 0;
reg [31:0] frames = 0;

wire vbl_t_s, in_vbl_s;
reg  vbl_t_d = 0;
wire vbl_start = vbl_t_s != vbl_t_d;

assign irq = vbl_flag && irq_en;

function automatic [63:0] merge(input [63:0] old, input [63:0] d, input [7:0] mask);
	for (int i = 0; i < 8; i++) merge[8*i +: 8] = mask[i] ? d[8*i +: 8] : old[8*i +: 8];
endfunction

wire is_pal = reg_offset[11:10] == 2'b01;   // 0x400-0x7FF
wire pal_we = reg_sel && reg_write && is_pal;

always @(posedge clk_sys) begin
	vbl_t_d <= vbl_t_s;
	if (reset) begin
		mode_n <= 0; base_n <= 32'h6000_0000; pitch_n <= 0; lines_n <= 0;
		mode_l <= 0; base_l <= 32'h6000_0000; pitch_l <= 0; lines_l <= 0;
		pending <= 0; vbl_flag <= 0; irq_en <= 0;
	end else begin
		if (vbl_start) begin
			mode_l   <= mode_n;
			base_l   <= base_n;
			pitch_l  <= pitch_n;
			lines_l  <= lines_n;
			pending  <= 0;
			vbl_flag <= 1;
		end
		if (reg_sel && reg_write)
			case (reg_offset)
				12'h000: begin mode_n  <= 6'(merge(64'(mode_n), reg_wdata, reg_mask));   pending <= 1; end
				12'h008: begin base_n  <= 32'(merge(64'(base_n), reg_wdata, reg_mask));  pending <= 1; end
				12'h010: begin pitch_n <= 16'(merge(64'(pitch_n), reg_wdata, reg_mask)); pending <= 1; end
				12'h018: begin lines_n <= 9'(merge(64'(lines_n), reg_wdata, reg_mask));  pending <= 1; end
				12'h020: if (reg_mask[0] && reg_wdata[0] && !vbl_start) vbl_flag <= 0;
				12'h028: if (reg_mask[0]) irq_en <= reg_wdata[0];
				default: ;
			endcase
	end
	if (vbl_start) frames <= frames + 1'd1;

	reg_error <= 0;
	reg_rdata <= 0;
	if (reg_sel)
		case (reg_offset)
			12'h000: reg_rdata <= 64'(mode_n);
			12'h008: reg_rdata <= 64'(base_n);
			12'h010: reg_rdata <= 64'(pitch_n);
			12'h018: reg_rdata <= 64'(lines_n);
			12'h020: reg_rdata <= {frames, 29'd0, pending, in_vbl_s, vbl_flag};
			12'h028: reg_rdata <= 64'(irq_en);
			default: reg_error <= !is_pal;
		endcase
end

// The palette: the even entries and the odd, so a 64-bit store writes two
reg [23:0] pal_even [0:127];
reg [23:0] pal_odd  [0:127];
always @(posedge clk_sys) begin
	if (pal_we && reg_mask[3:0] != 0) pal_even[reg_offset[9:3]] <= reg_wdata[23:0];
	if (pal_we && reg_mask[7:4] != 0) pal_odd[reg_offset[9:3]]  <= reg_wdata[55:32];
end

// ===================================================================
// clk_vid: the beam
// ===================================================================

reg  [9:0] h = 0, v = 0;
reg        vbl_t = 0;

// The live registers, copied early in vblank, before the vsync
reg  [1:0] fmt = 0;
reg        dbl = 0, dbl_lines = 0, on = 0, hz70 = 0;
reg [26:0] base = 0;
reg [15:0] pitch = 0;
reg  [9:0] height = 0;     // output lines in the picture
reg  [9:0] top = 0;        // its first
reg [10:0] words = 0;      // 16-bit words in a line

wire running_v;
skinkmax_sync sync_running (.clk(clk_vid), .d(running), .q(running_v));

// Each output line's source line is worked out at the start of the line
// before, as it's fetched, and becomes the current one as that line ends
reg        cur_vis = 0, cur_half = 0;
reg        nxt_vis = 0, nxt_half = 0;
reg [26:0] line_addr = 0;
reg        req_t = 0;
reg [26:0] req_addr = 0;
reg        req_half = 0;
reg [10:0] req_words = 0;

// The frame: its lines shown, its last line, its first and last of vsync
wire [9:0] shown = hz70 ? 10'd400 : 10'd480;
wire [9:0] last  = hz70 ? 10'd448 : 10'd524;
wire [9:0] vs_at = hz70 ? 10'd412 : 10'd490;
wire [9:0] settle = shown + 10'd8;    // where the live registers are copied

wire [9:0] y1   = v >= last ? 10'd0 : v + 1'd1;
wire [9:0] row1 = y1 - top;
wire       vis1 = on && y1 < shown && y1 >= top && row1 < height;
wire       new1 = vis1 && !(dbl_lines && row1[0]);
wire [8:0] src1 = dbl_lines ? row1[9:1] : row1[8:0];

// The next frame's, from the registers being copied
wire       hz70_c   = mode_l[5];
wire [9:0] shown_c  = hz70_c ? 10'd400 : 10'd480;
wire       dbll_c   = mode_l[2] && !mode_l[4];
wire [9:0] lines_c  = {1'b0, lines_l} > shown_c ? shown_c : {1'b0, lines_l};
wire [9:0] height_c = dbll_c ? (lines_c > (shown_c >> 1) ? shown_c : {lines_c[8:0], 1'b0}) : lines_c;

always @(posedge clk_vid) begin
	h <= h == 10'd799 ? 10'd0 : h + 1'd1;
	if (h == 10'd799) v <= v >= last ? 10'd0 : v + 1'd1;

	if (h == 10'd0 && v == shown) vbl_t <= ~vbl_t;

	// The live registers, settled since vblank began; a new frame goes on
	// from the same place in its own vblank, ahead of its vsync
	if (h == 10'd0 && v == settle) begin
		fmt    <= mode_l[1:0];
		dbl    <= mode_l[2];
		dbl_lines <= dbll_c;
		on     <= mode_l[3];
		hz70   <= hz70_c;
		if (hz70_c != hz70) v <= shown_c + 10'd8;
		base   <= base_l[26:0];
		pitch  <= pitch_l;
		height <= height_c;
		top    <= (shown_c - height_c) >> 1;
		words  <= (mode_l[2] ? 11'd160 : 11'd320) << (mode_l[1:0] == F_C8 ? 0 : mode_l[1:0] == F_RGB565 ? 1 : 2);
	end

	if (h == 10'd0) begin
		nxt_vis  <= vis1;
		nxt_half <= src1[0];
		if (new1) begin
			line_addr <= row1 == 0 ? base : line_addr + pitch;
			req_addr  <= row1 == 0 ? base : line_addr + pitch;
			req_half  <= src1[0];
			req_words <= words;
			req_t     <= ~req_t;
		end
	end
	if (h == 10'd799) begin
		cur_vis  <= nxt_vis;
		cur_half <= nxt_half;
	end
end

// ---- The pixels: the line buffer, the palette, out ----
wire [9:0] px   = dbl ? {1'b0, h[9:1]} : h;
wire [9:0] widx = fmt == F_C8 ? {2'b0, px[9:2]} : fmt == F_RGB565 ? {1'b0, px[9:1]} : px;

reg [31:0] lb [0:2047];
reg [31:0] lb_q = 0;
reg  [1:0] p1_sub = 0;
reg  [3:0] s1 = 0, s2 = 0;    // {hblank, vblank, hsync, vsync}
reg        p1_show = 0, p2_show = 0;
reg        p1_on = 0, p2_on = 0;
reg [23:0] pal_q_even = 0, pal_q_odd = 0;
reg        p2_hi = 0;
reg [23:0] p2_rgb = 0;
reg  [1:0] p2_fmt = 0;

wire [7:0]  idx = lb_q[8 * p1_sub +: 8];
wire [15:0] hw  = p1_sub[0] ? lb_q[31:16] : lb_q[15:0];

always @(posedge clk_vid) begin
	// 1: the line buffer
	lb_q    <= lb[{cur_half, widx}];
	p1_sub  <= px[1:0];
	p1_show <= h < 10'd640 && cur_vis;
	p1_on   <= on;
	s1      <= {h >= 10'd640, v >= shown,
	            !(h >= 10'd656 && h < 10'd752), (v >= vs_at && v < vs_at + 10'd2) == hz70};

	// 2: the palette, or the colour itself
	pal_q_even <= pal_even[idx[7:1]];
	pal_q_odd  <= pal_odd[idx[7:1]];
	p2_hi   <= idx[0];
	p2_rgb  <= fmt == F_RGB565 ? {hw[15:11], hw[15:13], hw[10:5], hw[10:9], hw[4:0], hw[4:2]}
	                           : lb_q[23:0];
	p2_fmt  <= fmt;
	p2_show <= p1_show;
	p2_on   <= p1_on;
	s2      <= s1;

	// 3: out
	{hblank, vblank, hsync, vsync} <= s2;
	if (!p2_on)
		{r, g, b} <= s2[3] || s2[2] ? 24'd0 : {16'd0, running_v ? 8'd96 : 8'd0};
	else if (!p2_show || p2_fmt == 2'd3)
		{r, g, b} <= 0;
	else if (p2_fmt == F_C8)
		{r, g, b} <= p2_hi ? pal_q_odd : pal_q_even;
	else
		{r, g, b} <= p2_rgb;
end

// ===================================================================
// clk_mem: fetching each line
// ===================================================================

wire req_t_m;
reg  req_t_d = 0;
reg [25:0] f_addr = 0;     // the next word to ask for
reg [10:0] f_left = 0;     // words still to ask for
reg        d_half = 0;     // where the words go
reg  [9:0] d_pos = 0;
reg        d_odd = 0;
reg [15:0] d_lo = 0;

skinkmax_sync sync_req (.clk(clk_mem), .d(req_t), .q(req_t_m));

// A run: up to 64 words, not past the row's end. fb_valid and fb_len are
// an edge behind f_addr and f_left, which is fine: skinkmax_sdram starts
// nothing new for at least 8 edges after taking a run.
wire [10:0] room = 11'd1024 - {1'b0, f_addr[9:0]};
wire [10:0] run  = f_left < room ? f_left : room;
assign fb_addr = f_addr;

always @(posedge clk_mem) begin
	fb_valid <= f_left != 0 && !fb_take;
	fb_len   <= run > 11'd64 ? 7'd64 : run[6:0];
	req_t_d  <= req_t_m;
	if (req_t_m != req_t_d) begin
		f_addr <= {req_addr[26:2], 1'b0};       // a multiple of 4 bytes
		f_left <= req_words;
		d_half <= req_half;
		d_pos  <= 0;
		d_odd  <= 0;
	end else if (fb_take) begin
		f_addr <= f_addr + fb_len;
		f_left <= f_left - fb_len;
	end
	if (fb_dvalid) begin
		d_odd <= !d_odd;
		if (!d_odd) d_lo <= fb_data;
		else begin
			lb[{d_half, d_pos}] <= {fb_data, d_lo};
			d_pos <= d_pos + 1'd1;
		end
	end
end

// ===================================================================
// Into clk_sys
// ===================================================================

skinkmax_sync sync_vbl_t (.clk(clk_sys), .d(vbl_t), .q(vbl_t_s));
skinkmax_sync sync_in_vbl (.clk(clk_sys), .d(vblank), .q(in_vbl_s));

endmodule
