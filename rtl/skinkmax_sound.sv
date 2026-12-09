// Skink Max: the sound, 48 kHz stereo 16-bit out through MiSTer's audio. The
// CPU writes frames into a FIFO of 2048, which plays at exactly 48,000
// frames a second (counted out from clk). Linux's driver is ours
// (sw/linux/skinkmax_sound.c), an ALSA card that fills the FIFO a period
// at a time when its interrupt says there's room.
//
// The registers, 64-bit:
//
//   +0x00 data     write, all 8 bytes: two frames, [15:0] left and [31:16]
//                  right of the first, [47:32] and [63:48] of the second,
//                  signed; a write to a full FIFO is dropped
//   +0x08 status   read: [10:0] pairs of frames waiting (0 to 1024), [32]
//                  it ran dry while playing since the last read
//   +0x10 control  [0] play, [1] interrupt while no more than mark pairs
//                  are waiting; writing play as 0 empties the FIFO and the
//                  count of frames played
//   +0x18 mark     [10:0] see control
//   +0x20 played   read: frames played since play was last 0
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
	input       [5:0] offset,    // 8-aligned
	input      [63:0] wdata,
	input       [7:0] mask,
	output reg [63:0] rdata,     // valid the cycle after sel
	output reg        rerror,

	output            irq,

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
reg [10:0] mark;
reg [31:0] played;

assign irq = ie && level <= mark;

// ---- 48 kHz, exactly: a tick each time RATE adds up past CLK_HZ ----
reg [31:0] acc = 0;
wire       tick = acc + RATE >= CLK_HZ;
always @(posedge clk) acc <= tick ? acc + RATE - CLK_HZ : acc + RATE;

reg        second;          // the pair's second frame is next
reg [31:0] held;            // and this is it

wire push = sel && write && offset == 6'h00 && mask == 8'hFF && !full;
// A pair just written into an empty FIFO is in head a cycle later
wire pop  = tick && play && !second && level != 0 && level_was != 0;

always @(posedge clk) begin
	rerror <= 0;

	if (push) begin
		mem[wr_ptr] <= wdata;
		wr_ptr      <= wr_ptr + 1'd1;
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
			6'h08: begin
				rdata <= {31'd0, dry, 21'd0, level};
				dry   <= 0;
			end
			6'h10: rdata <= {62'd0, ie, play};
			6'h18: rdata <= {53'd0, mark};
			6'h20: rdata <= {32'd0, played};
			default: rerror <= 1;
		endcase
	end
	if (sel && write) begin
		case (offset)
			6'h00: if (mask != 8'hFF) rerror <= 1;
			6'h10: if (mask[0]) begin
				play <= wdata[0];
				ie   <= wdata[1];
				if (!wdata[0]) begin
					wr_ptr <= 0;
					rd_ptr <= 0;
					level  <= 0;
					second <= 0;
					played <= 0;
				end
			end
			6'h18: if (mask[1:0] != 0) mark <= wdata[10:0];
			default: rerror <= 1;
		endcase
	end

	if (reset) begin
		play   <= 0;
		ie     <= 0;
		dry    <= 0;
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
