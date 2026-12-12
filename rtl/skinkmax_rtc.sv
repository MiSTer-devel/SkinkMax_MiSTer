// SPDX-License-Identifier: GPL-3.0-or-later
// Skink Max: the clock, in the register layout of Google's Goldfish RTC
// (Android's emulator; Linux's rtc-goldfish, "google,goldfish-rtc"), so
// the kernel's own driver runs it. It counts nanoseconds since 1970 on clk,
// and takes MiSTer's time (hps_io's TIMESTAMP, seconds) whenever MiSTer
// sends it, which is once, as the core is loaded.
//
// The registers, 32-bit:
//
//   +0x00 time_low     read: the time's low half, and the high half is kept
//                      for time_high; write: the time's low half
//   +0x04 time_high    read: the high half kept by the last time_low read;
//                      write: the time's high half
//   +0x08 alarm_low    write: the alarm's low half, and the alarm is set
//   +0x0C alarm_high   write: the alarm's high half, for the next alarm_low
//   +0x10 irq_enabled  bit 0: interrupt when the alarm goes off
//   +0x14 clear_alarm  write: the alarm is cancelled
//   +0x18 alarm_status read: 1 while the alarm is set and hasn't gone off
//   +0x1C clear_irq    write: the interrupt is cleared
//
// A 64-bit read at +0x00 gives the whole time at once. The alarm goes off
// once the time reaches it, at once if it's already past. A reset leaves
// the time alone, so it keeps running through the OSD's reset.

module skinkmax_rtc
#(
	parameter [63:0] CLK_HZ = 64'd70_000_000
)
(
	input             clk,
	input             reset,

	input             sel,
	input             write,
	input       [4:0] offset,    // 8-aligned
	input      [63:0] wdata,
	input       [7:0] mask,
	output reg [63:0] rdata,     // valid the cycle after sel
	output reg        rerror,

	output            irq,

	input      [32:0] timestamp  // hps_io's: seconds, bit 32 toggles when sent
);

// Each clock adds NS_INT ns, and NS_REM / CLK_HZ ns more, kept as a fraction
localparam [63:0] NS_INT = 64'd1_000_000_000 / CLK_HZ;
localparam [63:0] NS_REM = 64'd1_000_000_000 % CLK_HZ;

reg [63:0] time_ns = 0;
reg [31:0] frac = 0;
reg [31:0] high_kept;
reg [31:0] alarm_high;
reg [63:0] alarm;
reg        alarm_set, irq_pending, irq_enabled;

// MiSTer's time, in ns: the multiply is a register stage ahead of its use
reg        ts_old = 0;
reg  [1:0] ts_new = 0;
reg [63:0] ts_ns;

assign irq = irq_pending && irq_enabled;

wire [63:0] rollover = (frac + NS_REM[31:0] >= CLK_HZ[31:0]) ? 64'd1 : 64'd0;

wire word0 = offset[4:3] == 2'd0;
wire word1 = offset[4:3] == 2'd1;
wire word2 = offset[4:3] == 2'd2;
wire word3 = offset[4:3] == 2'd3;
wire lo    = mask[3:0] != 0;
wire hi    = mask[7:4] != 0;

always @(posedge clk) begin
	// The time
	frac    <= (rollover != 0) ? frac + NS_REM[31:0] - CLK_HZ[31:0] : frac + NS_REM[31:0];
	time_ns <= time_ns + NS_INT + rollover;

	ts_old <= timestamp[32];
	ts_ns  <= timestamp[31:0] * 64'd1_000_000_000;
	ts_new <= {ts_new[0], timestamp[32] != ts_old};
	if (ts_new[1]) begin
		time_ns <= ts_ns;
		frac    <= 0;
	end

	// The alarm
	if (alarm_set && time_ns >= alarm) begin
		alarm_set   <= 0;
		irq_pending <= 1;
	end

	// The registers
	rerror <= 0;
	if (sel && !write) begin
		case (offset[4:3])
			2'd0: begin
				rdata <= {lo ? time_ns[63:32] : high_kept, time_ns[31:0]};
				if (lo) high_kept <= time_ns[63:32];
			end
			2'd1: rdata <= {alarm[63:32], alarm[31:0]};
			2'd2: rdata <= {32'd0, 31'd0, irq_enabled};
			2'd3: rdata <= {32'd0, 31'd0, alarm_set};
		endcase
	end
	if (sel && write) begin
		if (word0) begin
			if (lo) time_ns[31:0]  <= wdata[31:0];
			if (hi) time_ns[63:32] <= wdata[63:32];
			if (lo || hi) frac <= 0;
		end
		if (word1) begin
			if (hi) alarm_high <= wdata[63:32];
			if (lo) begin
				alarm     <= {hi ? wdata[63:32] : alarm_high, wdata[31:0]};
				alarm_set <= 1;
			end
		end
		if (word2) begin
			if (lo) irq_enabled <= wdata[0];
			if (hi) alarm_set   <= 0;
		end
		if (word3 && hi) irq_pending <= 0;
	end

	if (reset) begin
		alarm_set   <= 0;
		irq_pending <= 0;
		irq_enabled <= 0;
	end
end

endmodule
