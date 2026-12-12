// SPDX-License-Identifier: GPL-3.0-or-later
// Skink Max: the sound, 48 kHz stereo 16-bit out through MiSTer's audio.
// Frames go into a FIFO of 2048, which plays at exactly 48,000 frames a
// second (counted out from clk). They come either from the CPU, written
// into the FIFO, or by DMA (skinkmax_dma) from a ring buffer in RAM, a
// 64-byte line (16 frames) at a time, which is how Linux's driver
// (skinkmax-os's linux/kernel/skinkmax_sound.c) plays: an ALSA card whose
// buffer is the ring.
//
// The registers, 64-bit:
//
//   +0x00 data     write, all 8 bytes: two frames, [15:0] left and [31:16]
//                  right of the first, [47:32] and [63:48] of the second,
//                  signed; a write to a full FIFO is dropped
//   +0x08 status   read: [10:0] pairs of frames waiting (0 to 1024), [32]
//                  it ran dry while playing since the last read, [33] DMA
//                  has passed the end of a period since [33] was cleared;
//                  write: [33] 1 clears it
//   +0x10 control  [0] play, [1] interrupt while no more than mark pairs
//                  are waiting, [2] DMA, [3] interrupt while [33] is set;
//                  writing play as 0 empties the FIFO, zeroes the count of
//                  frames played, and starts DMA again at the ring's start
//   +0x18 mark     [10:0] see control
//   +0x20 played   read: frames played since play was last 0
//   +0x28 dbase    [31:6] the ring's physical address, 64-byte aligned
//   +0x30 dsize    [19:6] the ring's size in bytes, a multiple of 64
//   +0x38 dperiod  [19:6] a period in bytes, a multiple of 64
//   +0x40 dpos     read: [19:0] where in the ring the next line comes from
//   +0x48 ddepth   [10:0] DMA keeps the FIFO this many pairs full (a line is
//                  8 pairs): enough to ride out the DDR3's waits, not so
//                  many that what plays is far behind dpos
//
// With DMA, the device fetches lines in turn round the ring, from dpos,
// while play is on and the FIFO is fewer than ddepth - 7 pairs full: so
// it never runs further ahead than ddepth pairs, whatever's in the ring.
// Each time dpos crosses the end of a period, [33] is set.
//
// Stopped, or run dry, it plays silence.

module skinkmax_sound
#(
	parameter integer CLK_HZ = 70_000_000
)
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

	// DMA (skinkmax_dma): reads only, a line in 8 beats
	output reg        dma_req = 0,
	output     [28:0] dma_addr,
	input             dma_rvalid,
	input      [63:0] dma_rdata,
	input             dma_done,

	output reg [15:0] left = 0,
	output reg [15:0] right = 0
);

localparam integer RATE = 48_000;

// ---- The FIFO, in block RAM: pairs of frames ----
(* ramstyle = "no_rw_check" *) reg [63:0] mem [1024];
reg  [9:0] wr_ptr, rd_ptr;
reg [10:0] level, level_was;
reg [63:0] head;            // mem[rd_ptr], a cycle behind any change to it
wire       full = level == 11'd1024;

always @(posedge clk) begin
	head      <= mem[rd_ptr];
	level_was <= level;
end

// ---- Registers ----
reg        play, ie, dry;
reg        dma, pie, period_hit;
reg [10:0] mark;
reg [31:0] played;
reg [25:0] dbase;           // [31:6] of the address
reg [19:6] dsize, dperiod;
reg [19:6] dpos;            // the next line
reg [19:6] dleft;           // lines left in this period
reg [10:0] ddepth;
// A line asked for is always taken to its end, as the DDR3's burst can't
// be cut short; one that stopping (or a reset) overtook is thrown away
reg        discard = 0;

assign irq = (ie && level <= mark) || (pie && period_hit);

// ---- DMA: a line when there's room ----
assign dma_addr = {dbase[22:0], 6'd0} + {9'd0, dpos, 6'd0};
wire   dma_go   = play && dma && !dma_req && dsize != 0 && {1'b0, level} + 12'd8 <= {1'b0, ddepth};

// ---- 48 kHz, exactly: a tick each time RATE adds up past CLK_HZ ----
reg [31:0] acc = 0;
wire       tick = acc + RATE >= CLK_HZ;
always @(posedge clk) acc <= tick ? acc + RATE - CLK_HZ : acc + RATE;

reg        second;          // the pair's second frame is next
reg [31:0] held;            // and this is it

wire cpu_push = sel && write && offset == 7'h00 && mask == 8'hFF && !full;
// A DMA line's beats go in as they come; ddepth keeps room for them
wire push = cpu_push || (dma_rvalid && !discard);
wire [63:0] push_data = dma_rvalid ? dma_rdata : wdata;
// A pair just written into an empty FIFO is in head a cycle later
wire pop  = tick && play && !second && level != 0 && level_was != 0;

always @(posedge clk) begin
	rerror <= 0;

	if (push) begin
		mem[wr_ptr] <= push_data;
		wr_ptr      <= wr_ptr + 1'd1;
	end

	// DMA: ask for the line at dpos; when it's in, move on round the ring
	if (dma_go) dma_req <= 1;
	if (dma_done) begin
		dma_req <= 0;
		discard <= 0;
		if (!discard) begin
			dpos <= dpos + 1'd1 == dsize ? 14'd0 : dpos + 1'd1;
			if (dleft == 14'd1) begin
				period_hit <= 1;
				dleft      <= dperiod;
			end else
				dleft <= dleft - 1'd1;
		end
	end
	if (pop) rd_ptr <= rd_ptr + 1'd1;
	level <= level + push - pop;

	// Playing
	if (tick) begin
		if (play && second) begin
			{right, left} <= held;
			second        <= 0;
			played        <= played + 1'd1;
		end else if (pop) begin
			{right, left} <= head[31:0];
			held          <= head[63:32];
			second        <= 1;
			played        <= played + 1'd1;
		end else begin
			{right, left} <= 0;
			if (play) dry <= 1;
		end
	end

	// The registers
	if (sel && !write) begin
		rdata <= 0;
		case (offset)
			7'h08: begin
				rdata <= {30'd0, period_hit, dry, 21'd0, level};
				dry   <= 0;
			end
			7'h10: rdata <= {60'd0, pie, dma, ie, play};
			7'h18: rdata <= {53'd0, mark};
			7'h20: rdata <= {32'd0, played};
			7'h28: rdata <= {32'd0, dbase, 6'd0};
			7'h30: rdata <= {44'd0, dsize, 6'd0};
			7'h38: rdata <= {44'd0, dperiod, 6'd0};
			7'h40: rdata <= {44'd0, dpos, 6'd0};
			7'h48: rdata <= {53'd0, ddepth};
			default: rerror <= 1;
		endcase
	end
	if (sel && write) begin
		case (offset)
			7'h00: if (mask != 8'hFF) rerror <= 1;
			7'h08: if (mask[4] && wdata[33]) period_hit <= 0;
			7'h10: if (mask[0]) begin
				play <= wdata[0];
				ie   <= wdata[1];
				dma  <= wdata[2];
				pie  <= wdata[3];
				if (!wdata[0]) begin
					if (dma_req && !dma_done) discard <= 1;
					wr_ptr <= 0;
					rd_ptr <= 0;
					level  <= 0;
					second <= 0;
					played <= 0;
					dpos   <= 0;
					dleft  <= dperiod;
					period_hit <= 0;
				end
			end
			7'h18: if (mask[1:0] != 0) mark <= wdata[10:0];
			7'h28: if (mask[3:0] != 0) dbase <= wdata[31:6];
			7'h30: if (mask[2:0] != 0) dsize <= wdata[19:6];
			7'h38: if (mask[2:0] != 0) begin
				dperiod <= wdata[19:6];
				dleft   <= wdata[19:6];
			end
			7'h48: if (mask[1:0] != 0) ddepth <= wdata[10:0];
			default: rerror <= 1;
		endcase
	end

	if (reset) begin
		if (dma_req && !dma_done) discard <= 1;
		play   <= 0;
		ie     <= 0;
		dry    <= 0;
		dma    <= 0;
		pie    <= 0;
		period_hit <= 0;
		dbase  <= 0;
		dsize  <= 0;
		dperiod <= 0;
		dpos   <= 0;
		dleft  <= 0;
		ddepth <= 0;
		mark   <= 0;
		wr_ptr <= 0;
		rd_ptr <= 0;
		level  <= 0;
		second <= 0;
		played <= 0;
		left   <= 0;
		right  <= 0;
	end
end

endmodule
