// SPDX-License-Identifier: GPL-3.0-or-later
// The random number generator (rtl/skinkmax_rng.sv) on its own, with the
// noise chosen here: random, stuck, or biased. Every sample the generator
// takes is kept and run through a model of NIST SP 800-90B's two health
// tests, written from the standard's own steps (4.4.1 and 4.4.2), which says
// on which sample each test must fail; the words are checked against the
// samples they came from. sim/rng.sh builds and runs it.

module tb_rng;

localparam RCT_C = 63, APT_C = 759;   // tools/rng_cutoffs.py 0.65
localparam W = 1024;

reg clk = 0;
always #5 clk = ~clk;

reg         reset = 1;
reg         sel = 0, write = 0;
reg   [4:0] offset = 0;
reg  [63:0] wdata = 0;
reg   [7:0] mask = 0;
wire [63:0] rdata;
wire        rerror;
reg         noise = 0;

skinkmax_rng #(.RCT_C(RCT_C), .APT_C(APT_C), .FOLD(16)) dut
(
	.clk(clk), .reset(reset), .sel(sel), .write(write), .offset(offset),
	.wdata(wdata), .mask(mask), .rdata(rdata), .rerror(rerror), .noise(noise)
);

integer errors = 0;
task automatic check(input string what, input bit ok);
	if (!ok) begin
		$display("FAIL %s", what);
		errors = errors + 1;
	end else
		$display("ok   %s", what);
endtask

// ---- The noise, set on the falling edge ----

integer mode = 0;        // 0 random, 1 stuck at 1, 2 the pattern below
integer pat_len = 4, pat_ones = 3;   // pat_ones ones, then zeros, repeated
integer pat_i = 0;
always @(negedge clk) begin
	case (mode)
		0: noise <= 1'($urandom);
		1: noise <= 1;
		default: begin
			noise <= pat_i < pat_ones;
			pat_i = (pat_i + 1) % pat_len;
		end
	endcase
end

// ---- The samples taken, and the standard's tests on them ----

bit     samples [$];     // since the last restart
integer rct_at = -1, apt_at = -1;   // the sample each test failed on
integer dut_rct_at = -1, dut_apt_at = -1;   // ... and where the generator's own went up
bit     rct_a;  integer rct_b;
bit     apt_a;  integer apt_b, apt_count;

task automatic model_restart();
	samples.delete();
	rct_at = -1; apt_at = -1;
	dut_rct_at = -1; dut_apt_at = -1;
	apt_count = 0;
endtask

always @(posedge clk) begin
	if (!reset && dut.take) begin
		integer n;
		n = samples.size();
		samples.push_back(noise);
		if (dut.rct_bad && !dut.rct_fail && dut_rct_at < 0) dut_rct_at = n;
		if (dut.apt_bad && !dut.apt_fail && dut_apt_at < 0) dut_apt_at = n;
		// 4.4.1: A = the first sample, B = 1; for each next X, B = B + 1
		// if X = A, else A = X, B = 1; failure when B >= C
		if (n == 0 || noise != rct_a) begin
			rct_a = noise; rct_b = 1;
		end else
			rct_b = rct_b + 1;
		if (rct_b >= RCT_C && rct_at < 0) rct_at = n;
		// 4.4.2: A = the window's first sample, B = 1; B = B + 1 for each
		// of the next W-1 equal to A; failure when B >= C. The binary
		// extension: also when the other value reaches C (W - B >= C).
		if (apt_count == 0) begin
			apt_a = noise; apt_b = 1;
		end else if (noise == apt_a)
			apt_b = apt_b + 1;
		apt_count = apt_count + 1;
		if ((apt_b >= APT_C || apt_count - apt_b >= APT_C) && apt_at < 0) apt_at = n;
		if (apt_count == W) apt_count = 0;
	end
end

// ---- The bus ----

task automatic rd(input [4:0] off, output [63:0] v);
	@(posedge clk); #1;
	sel = 1; write = 0; offset = off;
	@(posedge clk); #1;
	sel = 0;
	v = rdata;
endtask

task automatic wr(input [4:0] off, input [63:0] v);
	@(posedge clk); #1;
	sel = 1; write = 1; offset = off; wdata = v; mask = 8'hFF;
	@(posedge clk); #1;
	sel = 0; write = 0; mask = 0;
	model_restart();
endtask

task automatic wait_samples(input integer n);
	while (samples.size() < n) @(posedge clk);
	@(posedge clk);
endtask

// The fold: a word starts at 0; each sample turns it left a bit and is
// XORed into bit 0
function automatic [63:0] folded(input integer first, input integer count);
	reg [63:0] acc;
	acc = 0;
	for (integer i = 0; i < count; i = i + 1)
		acc = {acc[62:0], acc[63] ^ samples[first + i]};
	return acc;
endfunction

function automatic [63:0] raw_word(input integer first);
	reg [63:0] acc;
	acc = 0;
	for (integer i = 0; i < 64; i = i + 1)
		acc = {acc[62:0], samples[first + i]};
	return acc;
endfunction

// ---- The tests ----

reg [63:0] v, st;
integer ok, level_was, taken_was;

initial begin
	repeat (4) @(posedge clk);
	#1 reset = 0;
	model_restart();

	// Start-up: no words until 1024 samples have passed both tests
	rd(5'h08, st);
	check("starting after reset", st[19] && !st[16] && st[9:0] == 0);
	wait_samples(1000);
	rd(5'h08, st);
	check("still starting at 1000 samples", st[19] && st[9:0] == 0);
	wait_samples(1030);
	rd(5'h08, st);
	check("started after 1024 samples", !st[19] && !st[16]);

	// Words: each 1024 samples, folded, from sample 1024 on
	wait_samples(1024 + 4 * 1024 + 10);
	ok = 1;
	for (integer k = 0; k < 4; k = k + 1) begin
		rd(5'h00, v);
		if (v !== folded(1024 + 1024 * k, 1024)) begin
			ok = 0;
			$display("  word %0d: %h, want %h", k, v, folded(1024 + 1024 * k, 1024));
		end
	end
	check("4 words, each the fold of its 1024 samples", ok);

	// The queue fills to 512 and the noise stops being taken
	while (dut.level != 512) @(posedge clk);
	taken_was = samples.size();
	repeat (3000) @(posedge clk);
	rd(5'h08, st);
	check("queue full at 512, sampling stopped", st[9:0] == 512 && samples.size() == taken_was);
	rd(5'h00, v);
	rd(5'h08, st);
	check("a read takes a word", st[9:0] == 511);
	check("no failure on random noise", !st[16] && rct_at < 0 && apt_at < 0);

	// Raw: words are the samples as they came, from the first on
	wr(5'h10, 64'd1);
	wait_samples(64 * 6 + 10);
	rd(5'h08, st);
	check("raw: status says raw, words during start-up", st[20] && st[9:0] >= 6);
	ok = 1;
	for (integer k = 0; k < 6; k = k + 1) begin
		rd(5'h00, v);
		if (v !== raw_word(64 * k)) begin
			ok = 0;
			$display("  raw word %0d: %h, want %h", k, v, raw_word(64 * k));
		end
	end
	check("raw: 6 words, 64 samples each, newest in bit 0", ok);

	// Stuck noise: the repetition count test fails on the sample the
	// standard says, and the queue is emptied
	wr(5'h10, 64'd0);
	wait_samples(3000);
	mode = 1;
	wait (rct_at >= 0);
	repeat (5) @(posedge clk);
	rd(5'h08, st);
	check("stuck: repetition count failed", st[16] && st[17]);
	check($sformatf("stuck: on sample %0d, the model's %0d", dut_rct_at, rct_at), dut_rct_at == rct_at);
	check("stuck: queue emptied", st[9:0] == 0);
	rd(5'h00, v);
	check("stuck: data reads 0", v == 0);

	// A write to control clears it; random noise starts again
	mode = 0;
	wr(5'h10, 64'd0);
	rd(5'h08, st);
	check("cleared by a write to control", !st[16] && !st[17] && st[19]);

	// Biased noise: 5 ones in 7 (at most 732 in a window) is under the
	// cutoff, 15 ones in 16 (960) is over it; runs stay under 63
	wait_samples(2000);
	mode = 2; pat_len = 7; pat_ones = 5; pat_i = 0;
	wait_samples(2000 + 10 * W);
	rd(5'h08, st);
	check("5 in 7: no failure", !st[16] && apt_at < 0 && rct_at < 0);
	pat_len = 16; pat_ones = 15; pat_i = 0;
	wait (apt_at >= 0);
	repeat (5) @(posedge clk);
	rd(5'h08, st);
	check("15 in 16: adaptive proportion failed", st[16] && st[18] && !st[17]);
	check($sformatf("15 in 16: on sample %0d, the model's %0d", dut_apt_at, apt_at), dut_apt_at == apt_at);

	// The extension: mostly zeros fails as well
	mode = 0;
	wr(5'h10, 64'd0);
	wait_samples(2000);
	mode = 2; pat_len = 16; pat_ones = 1; pat_i = 0;
	wait (apt_at >= 0);
	repeat (5) @(posedge clk);
	rd(5'h08, st);
	check("1 in 16: adaptive proportion failed", st[16] && st[18]);
	check($sformatf("1 in 16: on sample %0d, the model's %0d", dut_apt_at, apt_at), dut_apt_at == apt_at);

	$display("%0d errors", errors);
	$finish;
end

initial begin
	#200_000_000;
	$display("FAIL timeout");
	$finish;
end

endmodule
