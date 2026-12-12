// SPDX-License-Identifier: GPL-3.0-or-later
// MiSTer's Main with an image mounted in the OSD's S0 entry, as hps_io
// (sys/hps_io.sv) has Main talk to it: io_enable high for a command, a
// strobe a word, the first word the command. Simulation only; after
// Skink2_MiSTer's sim/sdwc/tb_sdwc.sv, whose Main the hardware agreed with.
//
//   * mounting: 0x1d, the image's size in four words, low first; then
//     0x1c, the disk's index (0), read-only in bit 7
//   * polling: 0x16, its answer {1, blk_cnt, BLKSZ, disk, wr, rd}, then the
//     sector's two halves
//   * a read: a while later (Main reads the file), 0x17 and the sectors'
//     bytes, one a strobe
//   * a write: 0x18, then a strobe a byte, each answered with the byte at
//     the address the strobe before moved to; then busy, as Main writes
//     the image O_SYNC (3-9 ms, as Skink 2 measured)
//
// Strobes are 6 to 20 clocks apart, as sys_top's handshake with the ARM
// has them. The image is a file loaded at the start; writes change only the
// copy here.

module main_sd
#(
	parameter int CLK_KHZ = 70000
)
(
	input             clk,
	inout      [45:0] HPS_BUS
);

reg [15:0] io_din = 0;
reg        io_strobe = 0, io_enable = 0;
assign HPS_BUS[31:16] = io_din;
assign HPS_BUS[33]    = io_strobe;
assign HPS_BUS[34]    = io_enable;
assign HPS_BUS[35]    = 1'b0;

byte unsigned img [];
longint       size = 0;
bit           mounted = 0;
int           reads = 0, writes = 0, requests = 0, outside = 0;

task automatic load(input string path);
	int f;
	f = $fopen(path, "rb");
	if (f == 0) begin $display("[MAIN] can't open %s", path); $finish; end
	void'($fseek(f, 0, 2));
	size = $ftell(f);
	void'($fseek(f, 0, 0));
	img = new[size];
	for (longint i = 0; i < size; i++) img[i] = 8'($fgetc(f));
	$fclose(f);
	$display("[MAIN] %s mounted, %0d sectors", path, size / 512);
endtask

task automatic strobe(input logic [15:0] w, output logic [15:0] r);
	@(posedge clk) begin io_din <= w; io_strobe <= 1; end
	@(posedge clk) io_strobe <= 0;
	repeat ($urandom_range(6, 20)) @(posedge clk);
	r = HPS_BUS[15:0];
endtask

task automatic mount;
	logic [15:0] x;
	io_enable <= 1;
	strobe(16'h1d, x);
	for (int i = 0; i < 4; i++) strobe(16'(size >> (16 * i)), x);
	io_enable <= 0;
	repeat (4) @(posedge clk);
	io_enable <= 1;
	strobe(16'h1c, x);
	strobe(16'h0000, x);
	io_enable <= 0;
	mounted = 1;
endtask

function automatic byte unsigned img_byte(longint a);
	return a < size ? img[a] : 8'h00;
endfunction

initial begin : serve
	logic [15:0] st, lo, hi, x;
	wait (mounted);
	forever begin
		repeat ($urandom_range(20, 300)) @(posedge clk);
		io_enable <= 1;
		strobe(16'h16, st); strobe(0, x); strobe(0, lo); strobe(0, hi);
		io_enable <= 0;
		repeat (4) @(posedge clk);
		if (st[15] && (st[1] || st[0])) begin
			automatic longint lba = {hi, lo};
			automatic int n = int'(st[14:9]) + 1;
			requests++;
			if (lba + n > size / 512) begin
				outside++;
				$display("[MAIN] %s of sectors %0d-%0d, past the image's end", st[0] ? "a read" : "a write", lba, lba + n - 1);
			end
			if (st[0]) begin
				repeat ($urandom_range(200, 3000)) @(posedge clk);
				io_enable <= 1;
				strobe(16'h0017, x);
				for (int s = 0; s < n; s++)
					for (int i = 0; i < 512; i++) strobe(16'(img_byte((lba + s) * 512 + i)), x);
				io_enable <= 0;
				reads += n;
			end else begin
				io_enable <= 1;
				strobe(16'h0018, x);
				for (int s = 0; s < n; s++)
					for (int i = 0; i < 512; i++) begin
						strobe(0, x);
						if ((lba + s) * 512 + i < size) img[(lba + s) * 512 + i] = x[7:0];
					end
				io_enable <= 0;
				writes += n;
				repeat ($urandom_range(3 * CLK_KHZ, 9 * CLK_KHZ)) @(posedge clk);
			end
		end
	end
end

endmodule
