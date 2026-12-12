// SPDX-License-Identifier: GPL-3.0-or-later
// Skink Max: the devices' way to RAM. The sound (client 0) and the card
// engine (client 1) each move whole 64-byte lines to or from the DDR3, one
// line at a time, through the DDR3 port's DMA requester (skinkmax_ddr).
// This shares it: a client holds req, with the rest, until its done; a
// line once granted is finished before the other gets a turn. The sound
// goes first, as it can't wait long (its FIFO is a few milliseconds deep),
// and the card can.
//
// The devices see RAM by its physical address, 0x80000000 up; the DDR3
// port takes the offset into its window, the address's low 29 bits.
//
// Linux's DMA code keeps the CPU's data cache out of the way: it cleans
// (cbo.clean) what a device is to read, and invalidates (cbo.inval) what a
// device has written, so nothing here looks at the cache.

module skinkmax_dma
(
	input             clk,

	// The clients: [0] the sound, [1] the card
	input       [1:0] req,
	input       [1:0] write,
	input      [28:0] addr [2],
	input      [63:0] wdata [2],
	output      [2:0] beat,
	output      [1:0] rvalid,
	output     [63:0] rdata,
	output      [1:0] done,

	// The DDR3 port's DMA requester
	output            dma_req,
	output            dma_write,
	output     [28:0] dma_addr,
	output     [63:0] dma_wdata,
	input       [2:0] dma_beat,
	input             dma_rvalid,
	input      [63:0] dma_rdata,
	input             dma_done
);

reg busy = 0;
reg who = 0;      // the client whose line is in progress

// A new line goes to the sound if it asks, else the card
wire pick = req[0] ? 1'b0 : 1'b1;
wire cur  = busy ? who : pick;

always @(posedge clk) begin
	if (!busy && req != 0) begin
		busy <= 1;
		who  <= pick;
	end
	if (dma_done) busy <= 0;
end

assign dma_req   = busy ? req[who] : req != 0;
assign dma_write = write[cur];
assign dma_addr  = addr[cur];
assign dma_wdata = wdata[cur];

assign beat   = dma_beat;
assign rdata  = dma_rdata;
assign rvalid = {dma_rvalid && cur, dma_rvalid && !cur};
assign done   = {dma_done && cur, dma_done && !cur};

endmodule
