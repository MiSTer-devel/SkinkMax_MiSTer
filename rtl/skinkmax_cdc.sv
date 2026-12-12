// SPDX-License-Identifier: GPL-3.0-or-later
// Skink Max: crossing between clocks.
//
// skinkmax_sync: two flops into the receiving clock, for a single bit or a
// Gray-coded count (one bit changing at a time).
//
// skinkmax_afifo: a FIFO between two clocks, its counts crossed in Gray
// code. Its entries are registers, so the reader sees its head (rdata) as
// soon as `empty` falls, and pops it when it's done with it. The writer sees
// `done` when the reader has popped everything written: a reader that pops
// only after acting on an entry tells the writer everything has been acted
// on.
//
// Neither has a reset. Every register starts at 0 (the template allows
// power-up don't-care, so each is given its value).

module skinkmax_sync
#(
	parameter W = 1
)
(
	input          clk,
	input  [W-1:0] d,
	output [W-1:0] q
);

(* altera_attribute = "-name SYNCHRONIZER_IDENTIFICATION FORCED_IF_ASYNCHRONOUS" *)
reg [W-1:0] s1 = 0;
reg [W-1:0] s2 = 0;
always @(posedge clk) begin
	s1 <= d;
	s2 <= s1;
end
assign q = s2;

endmodule

module skinkmax_afifo
#(
	parameter W  = 8,
	parameter AW = 2     // 2^AW entries; at least 2
)
(
	input          wclk,
	input          wr,       // ignored while full
	input  [W-1:0] wdata,
	output         full,
	output         done,     // empty, as the writer sees it

	input          rclk,
	input          rd,       // pop the head; ignored while empty
	output [W-1:0] rdata,    // the head
	output         empty
);

reg [W-1:0] mem [0:(1 << AW) - 1];

reg  [AW:0] wbin = 0, wgray = 0;
reg  [AW:0] rbin = 0, rgray = 0;
wire [AW:0] rgray_w, wgray_r;

skinkmax_sync #(.W(AW + 1)) r2w (.clk(wclk), .d(rgray), .q(rgray_w));
skinkmax_sync #(.W(AW + 1)) w2r (.clk(rclk), .d(wgray), .q(wgray_r));

wire [AW:0] wbin_next = wbin + 1'd1;
wire [AW:0] rbin_next = rbin + 1'd1;

// Full: the reader's count a whole lap behind, the top two Gray bits inverted
assign full  = wgray == {~rgray_w[AW:AW-1], rgray_w[AW-2:0]};
assign done  = wgray == rgray_w;
assign empty = rgray == wgray_r;
assign rdata = mem[rbin[AW-1:0]];

always @(posedge wclk)
	if (wr && !full) begin
		mem[wbin[AW-1:0]] <= wdata;
		wbin  <= wbin_next;
		wgray <= wbin_next ^ (wbin_next >> 1);
	end

always @(posedge rclk)
	if (rd && !empty) begin
		rbin  <= rbin_next;
		rgray <= rbin_next ^ (rbin_next >> 1);
	end

endmodule
