// SPDX-License-Identifier: GPL-3.0-or-later
// The block RAM gf1.v holds its voices' registers in, as ao486's spram
// (its rtl/common/bram.vhd) makes it: single-port, the address registered,
// the output not, a read during a write giving the new data.
module spram #(parameter addr_width = 8, parameter data_width = 8)
(
	input                       clock,
	input      [addr_width-1:0] address,
	input      [data_width-1:0] data,
	input                       wren,
	output     [data_width-1:0] q
);
reg [data_width-1:0] mem [0:2**addr_width-1];
reg [addr_width-1:0] address_q;
always @(posedge clock) begin
	if (wren) mem[address] <= data;
	address_q <= address;
end
assign q = mem[address_q];
endmodule
