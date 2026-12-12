// SPDX-License-Identifier: GPL-3.0-or-later
// Skink Max: the CLINT, RISC-V's standard timer and software interrupt
// block, laid out as SiFive's (the layout Linux and OpenSBI expect for
// "riscv,clint0"), one hart:
//   +0x0000  msip      bit 0: the machine software interrupt
//   +0x4000  mtimecmp  64-bit: the machine timer interrupt is
//                      pending while mtime >= mtimecmp
//   +0xBFF8  mtime     64-bit, counts every clock
// Accesses come from skinkmax_io already decoded: 64-bit lanes, a byte mask.

module skinkmax_clint
(
	input             clk,
	input             reset,

	input             sel,       // an access to the CLINT this cycle
	input             write,
	input      [15:0] offset,    // byte offset in the CLINT, 8-aligned
	input      [63:0] wdata,
	input       [7:0] mask,
	output reg [63:0] rdata,     // valid the cycle after sel
	output reg        rerror,    // nothing at that offset

	output reg [63:0] mtime,
	output            m_timer,
	output            m_software
);

reg        msip;
reg [63:0] mtimecmp;

function [63:0] merge(input [63:0] old, input [63:0] new_, input [7:0] m);
	for (int i = 0; i < 8; i++) merge[i*8 +: 8] = m[i] ? new_[i*8 +: 8] : old[i*8 +: 8];
endfunction

always @(posedge clk) begin
	if (reset) begin
		msip     <= 0;
		mtimecmp <= '1;
		mtime    <= 0;
	end else begin
		mtime <= mtime + 1'd1;
		if (sel && write) case (offset)
			16'h0000: if (mask[0]) msip <= wdata[0];
			16'h4000: mtimecmp <= merge(mtimecmp, wdata, mask);
			16'hBFF8: mtime    <= merge(mtime, wdata, mask);
			default: ;
		endcase
	end
	rerror <= 0;
	case (offset)
		16'h0000: rdata <= {63'd0, msip};
		16'h4000: rdata <= mtimecmp;
		16'hBFF8: rdata <= mtime;
		default: begin rdata <= 0; rerror <= sel; end
	endcase
end

assign m_timer    = mtime >= mtimecmp;
assign m_software = msip;

endmodule
