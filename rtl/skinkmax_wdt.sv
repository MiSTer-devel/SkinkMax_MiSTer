// SPDX-License-Identifier: GPL-3.0-or-later
// Skink Max: the watchdog, which restarts the machine if the software stops
// looking after it. Its registers are those of Xilinx's XPS Timebase
// Watchdog Timer, so Linux's of_xilinx_wdt runs it as it is
// (xlnx,xps-timebase-wdt-1.00.a, xlnx,wdt-interval INTERVAL).
//
// Enabled, it counts 2^INTERVAL clocks and sets WDS; if WDS is still set
// 2^INTERVAL clocks later, it restarts the machine as the reset register
// does (skinkmax_soc). Software keeps it from that by writing 1 to WDS now
// and then. At 70 MHz and 30, that's 15.3 s and then as much again.
//
// The registers, 32-bit, at 0x1000_6100:
//
//   +0x0 TWCSR0  [3] WRS   the last restart was the watchdog's. Kept
//                          through restarts; write 1 to clear it
//                [2] WDS   the interval has gone by once; write 1 to clear
//                          it
//                [1] EWDT1 enable
//                [0] EWDT2 the other enable, read-only here
//   +0x4 TWCSR1  [0] EWDT2 the other enable, write-only: reads 0
//   +0x8 TBR     clocks since the restart, the low 32 bits, read-only
//   +0xC         reads 0
//
// It runs while either enable is set, and stops with both clear. Unlike
// Xilinx's, whose intervals are its timebase's own, the interval starts
// again when WDS is written, set or not, so the time from the last write to
// a restart is always the whole two intervals.
//
// It's in the version register's page (skinkmax_soc), which on older cores
// reads 0 and ignores writes: there TBR stands still, so of_xilinx_wdt finds
// no watchdog and nothing faults.

module skinkmax_wdt
#(
	parameter integer INTERVAL = 30
)
(
	input             clk,
	input             reset,

	input             sel,
	input             write,
	input             offset,    // the 64-bit word: +0x0 or +0x8
	input      [63:0] wdata,
	input       [7:0] mask,
	output reg [63:0] rdata,     // valid the cycle after sel

	output reg        fire = 0   // a cycle: restart the machine
);

reg                wrs = 0;      // not reset: it says why there was one
reg                wds, ewdt1, ewdt2;
reg         [31:0] tbr;
reg [INTERVAL-1:0] count;

wire on    = ewdt1 || ewdt2;
wire wr0   = sel && write && !offset && mask[0];
wire wr1   = sel && write && !offset && mask[4];
wire clear = wr0 && wdata[2];

always @(posedge clk) begin
	fire <= 0;
	tbr  <= tbr + 1'd1;

	count <= !on || clear ? '0 : count + 1'd1;
	if (on && !clear && &count) begin
		wds <= 1;
		if (wds) begin
			fire <= 1;
			wrs  <= 1;
		end
	end

	if (wr0) begin
		ewdt1 <= wdata[1];
		if (wdata[2]) wds <= 0;
		if (wdata[3]) wrs <= 0;
	end
	if (wr1) ewdt2 <= wdata[32];

	if (sel && !write)
		rdata <= offset ? {32'd0, tbr} : {60'd0, wrs, wds, ewdt1, ewdt2};

	if (reset) begin
		wds   <= 0;
		ewdt1 <= 0;
		ewdt2 <= 0;
		tbr   <= 0;
		count <= '0;
	end
end

endmodule
