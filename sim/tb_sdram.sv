// SPDX-License-Identifier: GPL-3.0-or-later
`timescale 1ns/1ps
// Skink Max: rtl/skinkmax_sdram.sv alone, on each of MiSTer's SDRAM boards
// (BOARD_MB 128, 64 or 32; sim/sdram_chip.sv's chips, wired and delayed as
// sim/tb_soc.sv has them). Its three users at random, together: the CPU
// writing (any bytes) and reading 64-bit words, the GUS writing words and
// reading lines, the scanout reading runs. Every word read is checked
// against a copy kept by the address its user gave, so two addresses that
// land on the same memory, or one user finding another's words elsewhere,
// show as wrong words. The addresses are those the board has: the first
// 31 MB and the last of the 128 (the GUS's) on all, the first 64 MB but one
// on a 64 MB board (skinkmax_sdram.sv says which), all on a 128 MB one.
//
//   +n=N   rounds (default 30000)

module tb_sdram #(
	parameter integer BOARD_MB = 128,
	parameter real D_CLK = 4.0, D_OUT = 4.0, D_IN = 1.5
);

reg clk = 0;
always #4.286 clk = ~clk;

reg         fb_valid = 0, cpu_valid = 0, cpu_write = 0, gus_valid = 0, gus_write = 0;
reg  [25:0] fb_addr = 0, gus_addr = 0;
reg   [6:0] fb_len = 1;
reg  [23:0] cpu_addr = 0;
reg  [63:0] cpu_wdata = 0;
reg   [7:0] cpu_mask = 0;
reg  [15:0] gus_wdata = 0;
reg   [1:0] gus_mask = 0;
wire        fb_take, fb_dvalid, cpu_pop, rsp_push, gus_take, gus_rvalid;
wire [15:0] fb_data, gus_rdata;
wire [63:0] rsp_data;
wire        cs_n, ras_n, cas_n, we_n, dq_oe;
wire  [1:0] ba, dqm;
wire [12:0] a;
wire [15:0] dq_o;
reg  [15:0] chip_dq_back = 0;     // the board's words, at our pins

skinkmax_sdram dut (
	.clk, .fb_valid, .fb_addr, .fb_len, .fb_take, .fb_dvalid, .fb_data,
	.cpu_valid, .cpu_write, .cpu_addr, .cpu_wdata, .cpu_mask, .cpu_pop, .rsp_push, .rsp_data,
	.gus_valid, .gus_write, .gus_addr, .gus_wdata, .gus_mask, .gus_take, .gus_rvalid, .gus_rdata,
	.sd_cs_n(cs_n), .sd_ras_n(ras_n), .sd_cas_n(cas_n), .sd_we_n(we_n), .sd_ba(ba), .sd_a(a),
	.sd_dqm(dqm), .sd_dq_o(dq_o), .sd_dq_oe(dq_oe), .sd_dq_i(chip_dq_back)
);

// ---- The board ----
reg         chip_clk = 0;
reg  [18:0] in = {19{1'b1}};
reg  [15:0] chip_dq_i = 0;
reg         host_oe = 0;
wire [15:0] dq0, dq1;
wire        oe0, oe1;
always @(clk) chip_clk <= #(D_CLK) ~clk;
always @(cs_n, ras_n, cas_n, we_n, ba, a) in <= #(D_OUT) {cs_n, ras_n, cas_n, we_n, ba, a};
always @(dq_o)  chip_dq_i <= #(D_OUT) dq_o;
always @(dq_oe) host_oe   <= #(D_OUT) dq_oe;
always @(dq0 or dq1 or oe0) chip_dq_back <= #(D_IN) oe0 ? dq0 : dq1;
sdram_chip #(.COLS(BOARD_MB == 32 ? 9 : 10)) chip0 (
	.clk(chip_clk), .cke(1'b1), .cs_n(in[18]), .ras_n(in[17]), .cas_n(in[16]), .we_n(in[15]),
	.ba(in[14:13]), .a(in[12:0]), .dqml(in[11]), .dqmh(in[12]),
	.dq_i(chip_dq_i), .host_oe(host_oe), .dq_o(dq0), .dq_oe(oe0));
sdram_chip chip1 (
	.clk(chip_clk), .cke(1'b1), .cs_n(BOARD_MB == 128 ? !in[18] : 1'b1),
	.ras_n(in[17]), .cas_n(in[16]), .we_n(in[15]),
	.ba(in[14:13]), .a(in[12:0]), .dqml(in[11]), .dqmh(in[12]),
	.dq_i(chip_dq_i), .host_oe(host_oe), .dq_o(dq1), .dq_oe(oe1));

// ---- What each word should hold, by the address its user gives ----
logic [15:0] want [logic [25:0]];
integer wrong = 0, checked = 0, n = 30000;

task automatic check(input string who, input logic [25:0] w, input logic [15:0] got);
	if (want.exists(w)) begin
		checked++;
		if (got !== want[w]) begin
			wrong++;
			if (wrong <= 10) $display("%s: word %h (byte %h) is %h, not %h", who, w, {5'd0, w, 1'b0}, got, want[w]);
		end
	end
endtask

// A megabyte the board has; few places in each, the ends among them, so
// that words are met again
function automatic logic [6:0] mb();
	int k = $urandom_range(0, 9);
	if (k < 2) return 7'd127;
	if (k < 4) return 7'd30;
	if (k < 6 || BOARD_MB == 32) return 7'($urandom_range(0, 30));
	if (BOARD_MB == 64) return 7'($urandom_range(32, 63));
	return k < 8 ? 7'd31 : 7'($urandom_range(32, 126));
endfunction
function automatic logic [18:0] place();   // a word in the megabyte
	int k = $urandom_range(0, 2);
	return k == 0 ? 19'($urandom_range(0, 63)) : k == 1 ? 19'h7FFFF - 19'($urandom_range(0, 63))
	     : 19'h40000 + 19'($urandom_range(0, 2047));
endfunction

task automatic cpu(input bit w, input logic [23:0] ad);
	@(posedge clk); #1;
	cpu_write = w; cpu_addr = ad; cpu_wdata = {$urandom, $urandom};
	cpu_mask = $urandom_range(0, 3) == 0 ? 8'($urandom) : 8'hFF; cpu_valid = 1;
	do @(negedge clk); while (!cpu_pop);
	@(posedge clk); #1 cpu_valid = 0;
	if (w) for (int i = 0; i < 4; i++) begin
		automatic logic [25:0] k = {ad, 2'(i)};
		if (cpu_mask[2*i +: 2] == 2'b11 || want.exists(k)) begin
			automatic logic [15:0] v = want.exists(k) ? want[k] : 16'd0;
			if (cpu_mask[2*i])     v[7:0]  = cpu_wdata[16*i +: 8];
			if (cpu_mask[2*i + 1]) v[15:8] = cpu_wdata[16*i + 8 +: 8];
			want[k] = v;
		end
	end else begin
		do @(negedge clk); while (!rsp_push);
		for (int i = 0; i < 4; i++) check("CPU", {ad, 2'(i)}, rsp_data[16*i +: 16]);
	end
endtask

task automatic gus(input bit w, input logic [18:0] ad);
	automatic logic [25:0] k = {7'h7F, ad};
	@(posedge clk); #1;
	if (!w) k[2:0] = 0;
	gus_write = w; gus_addr = k; gus_wdata = 16'($urandom); gus_mask = 2'($urandom_range(1, 3)); gus_valid = 1;
	do @(negedge clk); while (!gus_take);
	@(posedge clk); #1 gus_valid = 0;
	if (w) begin
		if (gus_mask == 2'b11 || want.exists(k)) begin
			automatic logic [15:0] v = want.exists(k) ? want[k] : 16'd0;
			if (gus_mask[0]) v[7:0]  = gus_wdata[7:0];
			if (gus_mask[1]) v[15:8] = gus_wdata[15:8];
			want[k] = v;
		end
	end else
		for (int i = 0; i < 8; i++) begin
			do @(negedge clk); while (!gus_rvalid);
			check("GUS", k + 26'(i), gus_rdata);
		end
endtask

task automatic fb(input logic [25:0] ad, input int len);
	automatic int l = len;
	if (l > 512 - int'(ad[8:0])) l = 512 - int'(ad[8:0]);
	@(posedge clk); #1;
	fb_addr = ad; fb_len = 7'(l); fb_valid = 1;
	do @(negedge clk); while (!fb_take);
	@(posedge clk); #1 fb_valid = 0;
	for (int i = 0; i < l; i++) begin
		do @(negedge clk); while (!fb_dvalid);
		check("scanout", ad + 26'(i), fb_data);
	end
endtask

initial begin
	void'($value$plusargs("n=%d", n));
	wait (dut.ready);
	for (int t = 0; t < n; t++) begin
		// Readers may run together; a writer has the round to itself, but
		// for a scanout in another megabyte
		automatic logic [6:0]  m = mb(), f = mb();
		automatic logic [18:0] p = place(), q = place(), r = place();
		automatic int k = $urandom_range(0, 9);
		if (f == m || f == 7'd127) f = m == 7'd0 ? 7'd1 : 7'd0;
		if (k < 4)      fork cpu(1, {m, p[18:2]}); fb({f, r}, $urandom_range(1, 64)); join
		else if (k < 6) fork gus(1, q); fb({f, r}, $urandom_range(1, 64)); join
		else            fork cpu(0, {m, p[18:2]}); gus(0, q); fb({mb(), r}, $urandom_range(1, 64)); join
		// what was written is on its way out of the pins
		repeat (12) @(posedge clk);
	end
	$display("%0d MB board: %0d words checked, %0d wrong; chip errors %0d, %0d; %0d refreshes",
	         BOARD_MB, checked, wrong, chip0.errors, chip1.errors, chip0.refreshes);
	if (wrong == 0 && chip0.errors + chip1.errors == 0 && checked > n) $display("PASS");
	else $display("FAIL");
	$finish;
end
endmodule
