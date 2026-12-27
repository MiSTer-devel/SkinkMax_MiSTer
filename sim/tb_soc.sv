// SPDX-License-Identifier: GPL-3.0-or-later
`timescale 1ns/1ps
// Skink Max: skinkmax_soc in Verilator (--timing), with its four clocks,
// against models of what's outside it:
//
//   * MiSTer's DDRAM port: an Avalon-MM slave that's deliberately awkward,
//     raising waitrequest (DDRAM_BUSY) on a random third of cycles and
//     answering a read burst 20 cycles late.
//   * Main_MiSTer's network bridge, in the mailbox (0x1FF00000): it answers
//     a driver that starts, and sends every frame back.
//   * MiSTer's loader: the program a byte at a time, honouring ioctl_wait,
//     with the core held in reset (status bit 0) until it's in, as Main does.
//   * The SDRAM board: two chips (sdram_chip.sv, from Skink2_MiSTer's sim:
//     Alliance's AS4C32M16SB by its datasheet, every rule it breaks counted),
//     the second selected by nCS high, as the board's inverter does; DQM
//     from A12/A11, as the board wires it; the board's delays D_CLK (the
//     chip's clock), D_OUT (our pins to the chip) and D_IN (back). BOARD_MB
//     64 leaves the second chip out, and 32 makes the first a 16M x 16.
//   * The screen: every frame that differs from the last is written to
//     FRAMES/frame_NNN.ppm, and each frame's size is checked, and each
//     vblank's timing against VGA's: 640x480's (45 lines, vsync negative,
//     10 lines in) or the 400-line frame's (49 lines, vsync positive, 12
//     lines in), vsync 2 lines long either way, the frame after it with
//     the 480 or 400 lines it says.
//   * The I/O board's SD slot: an SD card in SPI mode (sd_slot_card.sv) holding
//     the image +sd names, or none (MISO pulled up), with D_SD each way.
//   * An image mounted in the OSD: +img's file, served by Main (main_sd.sv)
//     through hps_io to the core's emulated card (skinkmax_imgcard.sv, as
//     SkinkMax.sv has it), used in place of the slot's. It's mounted at
//     the start, before the program is loaded, and imgcard's restart on a
//     mount isn't wired: the loader's reset stands in for it.
//   * MiSTer's inputs, as hps_io hands them over: the time (sent before the
//     program, as Main does); the keyboard, hps_io's own PS/2 device
//     (ps2_device in sys/hps_io.sv) at the core's PS2DIV, answering the
//     host's commands as Main_MiSTer does (user_io.cpp), and once the LEDs
//     are set, typing A (1C F0 1C); a mouse event every 20,000 cycles and a
//     pad change every 30,000, in patterns the test checks.
//
// The clocks drift against each other (their periods rounded to 1 ps), as
// the design treats them as unrelated.
//
// The log's bytes are printed as they land in the DDR3. The run ends at
// "Done.", at +cycles=N (clk_sys), or at an SDRAM error, which fails it. A
// line "<RST>" in the log is answered with the OSD's reset, 100 cycles of
// it, as the program would get from someone pressing it.
//
//   +rom=FILE      the program (sim/run.sh's first argument)
//   +frames=DIR    where frames go (default sim/frames)
//   +cycles=N      the most clk_sys cycles to run
//   +sd=FILE       the card's image, if there's a card
//   +img=FILE      an image mounted in the OSD
//   +sd_bad_crc=N  the card sends block N with a wrong CRC16, once

module tb_soc
#(
	parameter real D_CLK = 4.0,
	parameter real D_OUT = 4.0,
	parameter real D_IN  = 1.5,
	parameter real D_SD  = 3.0,
	parameter integer BOARD_MB = 128   // the SDRAM board: 128, 64 or 32
);

// ---- Clocks: 70 MHz, 116.67 MHz, 25 MHz, the OPL3's 12.727 MHz, and ----
// ---- 140 MHz, rising with each of clk_sys's edges as the PLL's does  ----
reg clk_sys = 0, clk_mem = 0, clk_vid = 0, clk_opl = 0, clk_sd = 0;
initial forever begin
	#3.571 clk_sd  = 0;
	#3.572 clk_sys = ~clk_sys;
	       clk_sd  = 1;
end
always #4.286  clk_mem = ~clk_mem;
always #20.0   clk_vid = ~clk_vid;
always #39.286 clk_opl = ~clk_opl;

// ---- The SoC ----
reg         reset = 1;
reg         ioctl_download = 0, ioctl_wr = 0;
reg  [26:0] ioctl_addr = 0;
reg   [7:0] ioctl_dout = 0;
wire        ioctl_wait, running;

reg         DDRAM_BUSY = 0, DDRAM_DOUT_READY = 0;
reg  [63:0] DDRAM_DOUT = 0;
wire  [7:0] DDRAM_BURSTCNT, DDRAM_BE;
wire [28:0] DDRAM_ADDR;
wire        DDRAM_RD, DDRAM_WE;
wire [63:0] DDRAM_DIN;

wire        SDRAM_nCS, SDRAM_nRAS, SDRAM_nCAS, SDRAM_nWE, SDRAM_DQML, SDRAM_DQMH, SDRAM_DQ_OE;
wire  [1:0] SDRAM_BA;
wire [12:0] SDRAM_A;
wire [15:0] SDRAM_DQ_O;
wire [15:0] SDRAM_DQ;

wire        spi_sck, spi_mosi, spi_cs_n, spi_miso; // the card engine's
wire        SD_SCK, SD_MOSI, SD_CS, SD_MISO;       // the slot's

wire        HBlank, VBlank, HSync, VSync;
wire  [7:0] R, G, B;

reg  [32:0] timestamp = 0;
wire        kbd_clk_in, kbd_dat_in, kbd_clk_out, kbd_dat_out;
// The serial port, its pins joined to each other: TX to RX, RTS to CTS,
// DTR to DSR (skinkmax-os's uarttest)
wire        uart_txd, uart_rts_n, uart_dtr_n;
reg  [24:0] ps2_mouse = 0;
reg  [15:0] ps2_mouse_ext = 0;
reg  [31:0] joystick [6];
reg  [15:0] analog_l [6];
reg  [15:0] analog_r [6];
wire [15:0] audio_l, audio_r;
initial for (int i = 0; i < 6; i++) begin joystick[i] = 0; analog_l[i] = 0; analog_r[i] = 0; end

// The watchdog's intervals are 2^14 clocks here, not 2^30
skinkmax_soc #(.WDT_INTERVAL(14)) soc
(
	.clk(clk_sys), .clk_mem(clk_mem), .clk_vid(clk_vid), .clk_opl(clk_opl), .clk_sd(clk_sd), .reset(reset),
	.ioctl_download(ioctl_download), .ioctl_wr(ioctl_wr), .ioctl_addr(ioctl_addr),
	.ioctl_dout(ioctl_dout), .ioctl_wait(ioctl_wait),
	.running(running),
	.DDRAM_BUSY(DDRAM_BUSY), .DDRAM_BURSTCNT(DDRAM_BURSTCNT), .DDRAM_ADDR(DDRAM_ADDR),
	.DDRAM_DOUT(DDRAM_DOUT), .DDRAM_DOUT_READY(DDRAM_DOUT_READY), .DDRAM_RD(DDRAM_RD),
	.DDRAM_DIN(DDRAM_DIN), .DDRAM_BE(DDRAM_BE), .DDRAM_WE(DDRAM_WE),
	.SDRAM_nCS(SDRAM_nCS), .SDRAM_nRAS(SDRAM_nRAS), .SDRAM_nCAS(SDRAM_nCAS), .SDRAM_nWE(SDRAM_nWE),
	.SDRAM_BA(SDRAM_BA), .SDRAM_A(SDRAM_A), .SDRAM_DQML(SDRAM_DQML), .SDRAM_DQMH(SDRAM_DQMH),
	.SDRAM_DQ_O(SDRAM_DQ_O), .SDRAM_DQ_OE(SDRAM_DQ_OE), .SDRAM_DQ_I(SDRAM_DQ),
	.SD_SCK(spi_sck), .SD_MOSI(spi_mosi), .SD_CS(spi_cs_n), .SD_MISO(spi_miso),
	.timestamp(timestamp),
	.kbd_clk_in(kbd_clk_in), .kbd_dat_in(kbd_dat_in), .kbd_clk_out(kbd_clk_out), .kbd_dat_out(kbd_dat_out),
	.uart_rxd(uart_txd), .uart_cts_n(uart_rts_n), .uart_dsr_n(uart_dtr_n),
	.uart_txd(uart_txd), .uart_rts_n(uart_rts_n), .uart_dtr_n(uart_dtr_n),
	.ps2_mouse(ps2_mouse), .ps2_mouse_ext(ps2_mouse_ext),
	.joystick(joystick), .analog_l(analog_l), .analog_r(analog_r),
	.audio_l(audio_l), .audio_r(audio_r),
	.HBlank(HBlank), .VBlank(VBlank), .HSync(HSync), .VSync(VSync), .R(R), .G(G), .B(B)
);

// ---- The SDRAM board ----
reg         chip_clk = 0;
reg  [18:0] chip_in = {19{1'b1}};     // {nCS, nRAS, nCAS, nWE, BA, A}
reg  [15:0] chip_dq_i = 0, chip_dq_back = 0;
reg         host_oe = 0, chip_oe_back = 0;
wire [15:0] chip0_dq, chip1_dq;
wire        chip0_oe, chip1_oe;
wire [18:0] pins_out = {SDRAM_nCS, SDRAM_nRAS, SDRAM_nCAS, SDRAM_nWE, SDRAM_BA, SDRAM_A};
wire [15:0] host_dq = SDRAM_DQ_OE ? SDRAM_DQ_O : 16'hZZZZ;

always @(clk_mem)     chip_clk     <= #(D_CLK) ~clk_mem;
always @(pins_out)    chip_in      <= #(D_OUT) pins_out;
always @(host_dq)     chip_dq_i    <= #(D_OUT) host_dq;
always @(SDRAM_DQ_OE) host_oe      <= #(D_OUT) SDRAM_DQ_OE;
always @(chip0_dq or chip1_dq or chip0_oe)
	chip_dq_back <= #(D_IN) chip0_oe ? chip0_dq : chip1_dq;
always @(chip0_oe or chip1_oe) chip_oe_back <= #(D_IN) chip0_oe || chip1_oe;
assign SDRAM_DQ = SDRAM_DQ_OE ? SDRAM_DQ_O : chip_oe_back ? chip_dq_back : 16'hZZZZ;

integer bus_fights = 0;
always @(chip0_oe or chip1_oe)
	if (chip0_oe && chip1_oe) begin
		bus_fights = bus_fights + 1;
		$display("[BOARD] %.1f ns: both chips drive the bus", $realtime);
	end

sdram_chip #(.COLS(BOARD_MB == 32 ? 9 : 10)) chip0
(
	.clk(chip_clk), .cke(1'b1),
	.cs_n(chip_in[18]), .ras_n(chip_in[17]), .cas_n(chip_in[16]), .we_n(chip_in[15]),
	.ba(chip_in[14:13]), .a(chip_in[12:0]), .dqml(chip_in[11]), .dqmh(chip_in[12]),
	.dq_i(chip_dq_i), .host_oe(host_oe), .dq_o(chip0_dq), .dq_oe(chip0_oe)
);
sdram_chip chip1
(
	.clk(chip_clk), .cke(1'b1),
	.cs_n(BOARD_MB == 128 ? !chip_in[18] : 1'b1), .ras_n(chip_in[17]), .cas_n(chip_in[16]), .we_n(chip_in[15]),
	.ba(chip_in[14:13]), .a(chip_in[12:0]), .dqml(chip_in[11]), .dqmh(chip_in[12]),
	.dq_i(chip_dq_i), .host_oe(host_oe), .dq_o(chip1_dq), .dq_oe(chip1_oe)
);

// ---- The SD slot ----
string sd_path;
bit    sd_present = 0;
reg    card_sck = 0, card_mosi = 1, card_cs_n = 1, card_miso_back = 1;
wire   card_miso;
always @(SD_SCK)    card_sck  <= #(D_SD) SD_SCK;
always @(SD_MOSI)   card_mosi <= #(D_SD) SD_MOSI;
always @(SD_CS)     card_cs_n <= #(D_SD) SD_CS;
always @(card_miso) card_miso_back <= #(D_SD) card_miso;
assign SD_MISO = sd_present ? card_miso_back : 1'b1;

sd_slot_card card(.sck(card_sck), .cs_n(card_cs_n || !sd_present), .mosi(card_mosi), .miso(card_miso));

initial if ($value$plusargs("sd=%s", sd_path)) begin
	longint bad;
	sd_present = 1;
	card.load(sd_path);
	if ($value$plusargs("sd_bad_crc=%d", bad)) card.bad_crc_block = bad;
end

// ---- An image mounted in the OSD ----
wire [45:0] hps_bus;
wire        img_mounted, img_remount;
wire [63:0] img_size;
wire [31:0] img_lba [1];
wire  [5:0] img_blk_cnt [1];
wire  [7:0] img_buff_din [1];
wire  [0:0] img_rd, img_wr, img_ack;
wire [13:0] img_buff_addr;
wire  [7:0] img_buff_dout;
wire        img_buff_wr;

hps_io #(.CONF_STR("TB;;"), .VDNUM(1)) hps
(
	.clk_sys(clk_sys), .HPS_BUS(hps_bus),
	.img_mounted(img_mounted), .img_size(img_size),
	.sd_lba(img_lba), .sd_blk_cnt(img_blk_cnt), .sd_rd(img_rd), .sd_wr(img_wr), .sd_ack(img_ack),
	.sd_buff_addr(img_buff_addr), .sd_buff_dout(img_buff_dout), .sd_buff_din(img_buff_din),
	.sd_buff_wr(img_buff_wr),
	.ioctl_wait(1'b0)
);

main_sd main(.clk(clk_sys), .HPS_BUS(hps_bus));

// hps_io's mount notice starts at 0 on the FPGA, but at random here, which
// would mount an image that isn't there: it's taken only once Main has
// started talking to hps_io, as it must before mounting anything
reg hps_used = 0;
always @(posedge clk_sys) if (hps_bus[34]) hps_used <= 1;

skinkmax_imgcard imgcard
(
	.clk(clk_sys), .reset(reset), .remount(img_remount),
	.spi_sck(spi_sck), .spi_mosi(spi_mosi), .spi_cs_n(spi_cs_n), .spi_miso(spi_miso),
	.SD_SCK(SD_SCK), .SD_MOSI(SD_MOSI), .SD_CS(SD_CS), .SD_MISO(SD_MISO), .SD_CD(!sd_present),
	.img_mounted(img_mounted && hps_used), .img_size(img_size),
	.sd_lba(img_lba[0]), .sd_blk_cnt(img_blk_cnt[0]), .sd_rd(img_rd[0]), .sd_wr(img_wr[0]),
	.sd_ack(img_ack[0]), .sd_buff_addr(img_buff_addr), .sd_buff_dout(img_buff_dout),
	.sd_buff_din(img_buff_din[0]), .sd_buff_wr(img_buff_wr)
);

string img_path;
initial if ($value$plusargs("img=%s", img_path)) begin
	main.load(img_path);
	main.mount();
end

// ---- The DDR3 ----
localparam longint WINDOW_BASE  = 64'h2380_0000 / 8;   // DDRAM_ADDR of the window's start
localparam longint WINDOW_WORDS = (256 << 20) / 8;     // its first 256M of 456: the tests' RAM
localparam longint LOG_HEADER   = 64'h1C7F_0000 / 8;   // the log, a window word index
localparam int     LOG_WORDS    = 'h10000 / 8;
localparam int     READ_LATENCY = 20;
localparam longint MAILBOX      = 64'h1FF0_0000 / 8;   // the network bridge's, outside the window
localparam int     MB_WORDS     = 'h10000 / 8;

typedef enum {RAM, LOG, MBOX} where_t;

reg [63:0] ddr [0:WINDOW_WORDS-1];
reg [63:0] logm [0:LOG_WORDS-1];
reg [63:0] mbox [0:MB_WORDS-1];
initial begin
	for (longint i = 0; i < WINDOW_WORDS; i++) ddr[i] = 64'hDEAD_BEEF_DEAD_BEEF;
	for (int i = 0; i < LOG_WORDS; i++) logm[i] = 0;
	for (int i = 0; i < MB_WORDS; i++) mbox[i] = 64'hDEAD_BEEF_DEAD_BEEF;
end

typedef struct { longint addr; int left; longint ready_at; } burst_t;
burst_t reads[$];
longint waddr = 0;
int     wleft = 0;
longint cycle = 0;
int     outside = 0;
bit     seen_running = 0;
always @(posedge clk_sys) if (running) seen_running <= 1;

function automatic longint widx(input longint ddram_addr, output where_t where);
	longint a;
	a = ddram_addr - WINDOW_BASE;
	where = RAM;
	if (ddram_addr >= MAILBOX && ddram_addr < MAILBOX + MB_WORDS) begin where = MBOX; return ddram_addr - MAILBOX; end
	if (a >= LOG_HEADER && a < LOG_HEADER + LOG_WORDS) begin where = LOG; return a - LOG_HEADER; end
	if (a < 0 || a >= WINDOW_WORDS) begin
		// Before the CPU's first reset lands, its random state can ask for
		// anything; after that, nothing should be outside
		if (seen_running) begin
			$display("[DDR3] access outside the model: word %h, cycle %0d", ddram_addr, cycle);
			outside = outside + 1;
		end
		return 0;
	end
	return a;
endfunction

always @(posedge clk_sys) begin
	where_t l;
	longint i;
	cycle <= cycle + 1;
	// What the core asked of the DDR3 at this edge
	if (!DDRAM_BUSY) begin
		if (DDRAM_RD) reads.push_back('{DDRAM_ADDR, DDRAM_BURSTCNT, cycle + READ_LATENCY});
		if (DDRAM_WE) begin
			// A beat with no bytes enabled writes nothing, wherever it is
			// (skinkmax_ddr ends a burst cut off by a CPU reset that way)
			longint a;
			reg [63:0] w;
			a = wleft == 0 ? longint'(DDRAM_ADDR) : waddr;
			if (DDRAM_BE != 0) begin
				i = widx(a, l);
				w = l == MBOX ? mbox[i] : l == LOG ? logm[i] : ddr[i];
				for (int k = 0; k < 8; k++) if (DDRAM_BE[k]) w[8*k +: 8] = DDRAM_DIN[8*k +: 8];
				if (l == MBOX) mbox[i] = w; else if (l == LOG) logm[i] = w; else ddr[i] = w;
			end
			if (wleft == 0) wleft = DDRAM_BURSTCNT;
			waddr = a + 1;
			wleft = wleft - 1;
		end
	end
	if (cycle % 1000 == 0) bridge();
	// Its answers for the next cycle
	DDRAM_BUSY <= $urandom % 3 == 0;
	DDRAM_DOUT_READY <= 0;
	if (reads.size() != 0 && reads[0].ready_at <= cycle) begin
		i = widx(reads[0].addr, l);
		DDRAM_DOUT <= l == MBOX ? mbox[i] : l == LOG ? logm[i] : ddr[i];
		DDRAM_DOUT_READY <= 1;
		reads[0].addr = reads[0].addr + 1;
		reads[0].left = reads[0].left - 1;
		if (reads[0].left == 0) void'(reads.pop_front());
	end
end

// ---- The network bridge ----
// Main_MiSTer's support/skinkmax/skinkmax_enet.cpp, with a wire that sends
// every frame back: the mailbox's words and slots are described there
localparam reg [63:0] MB_MAGIC = "SKMETH01";
task bridge;
	if (mbox[0] == MB_MAGIC) begin
		if (mbox[7][31:0] != mbox[1][31:0]) begin
			mbox[8] = {1'b1, 15'd0, 48'h02_11_22_33_44_55};
			mbox[7] = {31'd0, 1'b1, mbox[1][31:0]};
			$display("[BRIDGE] answered generation %08x", mbox[1][31:0]);
		end
		while (mbox[3] != mbox[2] && mbox[4] - mbox[5] < 16) begin
			for (int i = 0; i < 256; i++)
				mbox['hA00 + 256 * (mbox[4] % 16) + i] = mbox['h200 + 256 * (mbox[3] % 8) + i];
			mbox[3] = mbox[3] + 1;
			mbox[4] = mbox[4] + 1;
		end
	end
endtask

// ---- MiSTer's inputs ----
localparam longint TIMESTAMP = 1_765_000_000;   // 2025-12-06 05:46:40 UTC
localparam int     PS2DIV    = 2500;            // SkinkMax.sv's

reg clk_ps2 = 0;
int ps2_cnt = 0;
always @(posedge clk_sys) begin
	ps2_cnt <= ps2_cnt + 1;
	if (ps2_cnt == PS2DIV) begin clk_ps2 <= ~clk_ps2; ps2_cnt <= 0; end
end

reg  [7:0] kbd_wdata = 0;
reg        kbd_we = 0, kbd_rd = 0;
wire [8:0] kbd_host;
ps2_device keyboard
(
	.clk_sys(clk_sys), .wdata(kbd_wdata), .we(kbd_we),
	.ps2_clk(clk_ps2), .ps2_clk_out(kbd_clk_in), .ps2_dat_out(kbd_dat_in), .tx_empty(),
	// Data held high for its first cycles: its registers start random here,
	// at 0 on the FPGA, and random ones can look like a start bit
	.ps2_clk_in(kbd_clk_out), .ps2_dat_in(kbd_dat_out || cycle < 10),
	.rdata(kbd_host), .rd(kbd_rd)
);

// Its registers start at 0 on the FPGA; here they'd start random
initial begin
	keyboard.wptr     = 0;
	keyboard.rptr     = 0;
	keyboard.has_data = 0;
end

// Main_MiSTer's answers to the host's commands
byte kbd_out [$];
bit  kbd_arg = 0;
byte kbd_last = 0;
int  kbd_cmds = 0;
always @(posedge clk_sys) begin
	kbd_we <= 0;
	kbd_rd <= 0;
	if (kbd_host[8] && !kbd_rd) begin
		byte b;
		b = kbd_host[7:0];
		kbd_rd   <= 1;
		kbd_cmds <= kbd_cmds + 1;
		$display("[KBD] host sent %02x", b);
		if (kbd_arg) begin
			kbd_arg = 0;
			kbd_out.push_back(8'hFA);
			if (kbd_last == 8'hF0 && b == 0) kbd_out.push_back(8'h02);
			// The LEDs are set: a key, as typed
			if (kbd_last == 8'hED) begin
				kbd_out.push_back(8'h1C);
				kbd_out.push_back(8'hF0);
				kbd_out.push_back(8'h1C);
			end
		end else case (b)
			8'hFF: begin kbd_out.push_back(8'hFA); kbd_out.push_back(8'hAA); end
			8'hF2: begin kbd_out.push_back(8'hFA); kbd_out.push_back(8'hAB); kbd_out.push_back(8'h83); end
			8'hED, 8'hF3, 8'hF0: begin kbd_out.push_back(8'hFA); kbd_arg = 1; end
			8'hF4, 8'hF5, 8'hF6, 8'hFA: kbd_out.push_back(8'hFA);
			8'hEE: kbd_out.push_back(8'hEE);
			default: kbd_out.push_back(8'hFE);
		endcase
		kbd_last = b;
	end else if (kbd_out.size() != 0 && !kbd_host[8]) begin
		kbd_wdata <= kbd_out.pop_front();
		kbd_we    <= 1;
	end
end

// The time, before the program; a mouse event every 20,000 cycles: right 3,
// down 2, the wheel 1, buttons n % 8 and extra buttons n; a pad change
// every 30,000: pad i's buttons (n << 4) * (i + 1), its left stick their
// low half ^ 0x5A5A, its right stick their low half inverted
int mouse_count = 0, pad_count = 0;
always @(posedge clk_sys) begin
	if (cycle == 50) timestamp <= {~timestamp[32], 32'(TIMESTAMP)};
	if (cycle > 0 && cycle % 20_000 == 0) begin
		mouse_count   <= mouse_count + 1;
		ps2_mouse     <= {~ps2_mouse[24], 8'hFE, 8'h03, 2'b00, 1'b1, 1'b0, 1'b1, 3'(mouse_count % 8)};
		ps2_mouse_ext <= {8'(mouse_count), 8'h01};
	end
	if (cycle > 0 && cycle % 30_000 == 0) begin
		pad_count <= pad_count + 1;
		for (int i = 0; i < 6; i++) begin
			reg [31:0] j;
			j = (32'(pad_count) << 4) * 32'(i + 1);
			joystick[i] <= j;
			analog_l[i] <= j[15:0] ^ 16'h5A5A;
			analog_r[i] <= ~j[15:0];
		end
	end
end

// ---- The loader, and Main's reset ----
string  rom, frames_dir;
longint max_cycles;
byte    prog [$];
longint sent = 0, loaded_at = 0;
longint osd_reset_until = 0;   // the OSD's reset, asked for by "<RST>" in the log
int     phase = 0;     // 0 waiting, 1 sending, 2 done

initial begin
	int f, c;
	if (!$value$plusargs("rom=%s", rom)) begin $display("no +rom=FILE"); $finish; end
	if (!$value$plusargs("frames=%s", frames_dir)) frames_dir = "sim/frames";
	if (!$value$plusargs("cycles=%d", max_cycles)) max_cycles = 400_000_000;
	f = $fopen(rom, "rb");
	if (f == 0) begin $display("can't open %s", rom); $finish; end
	while ((c = $fgetc(f)) != -1) prog.push_back(byte'(c));
	$fclose(f);
end

always @(posedge clk_sys) begin
	ioctl_wr <= 0;
	if (phase == 0 && cycle == 100) begin phase <= 1; ioctl_download <= 1; end
	if (phase == 1 && cycle % 4 == 0 && !ioctl_wait) begin
		if (sent < prog.size()) begin
			ioctl_wr   <= 1;
			ioctl_addr <= 27'(sent);
			ioctl_dout <= prog[sent];
			sent <= sent + 1;
		end else begin
			ioctl_download <= 0;
			phase <= 2;
			loaded_at <= cycle;
			$display("loaded %0d bytes by cycle %0d", sent, cycle);
		end
	end
	reset <= !(phase == 2 && cycle > loaded_at + 50) || cycle < osd_reset_until;
	if (cycle >= max_cycles) begin
		$display("stopped at cycle %0d", cycle);
		finish();
	end
end

// ---- The log ----
longint logged = 0;
string  tail = "";
always @(posedge clk_sys) begin
	// A reset starts the log again from its first byte
	if (logm[0] < logged) begin
		$display("\n[log restarted]");
		logged = 0;
	end
	while (logged < logm[0] && logged < 'hFFF8) begin
		longint i;
		byte ch;
		i  = 8 + logged;
		ch = byte'(logm[i / 8] >> (8 * (i % 8)));
		$write("%c", ch);
		tail = {tail, string'(ch)};
		if (tail.len() > 6) tail = tail.substr(tail.len() - 6, tail.len() - 1);
		logged = logged + 1;
	end
	$fflush();
	if (tail == "Done.\n") finish();
	if (tail == "<RST>\n") begin
		osd_reset_until = cycle + 100;
		tail = "";
	end
end

// ---- The screen ----
reg [23:0] frame [0:640*480-1];
reg [23:0] last  [0:640*480-1];
int x = 0, y = 0, nframes = 0, ndumped = 0, bad_frames = 0, last_lines = 0;
int want_lines = 0;               // what the last vblank said the frame has
int nblanks = 0, nblanks70 = 0;
reg was_vblank = 0, was_hblank = 0, was_vsync = 0;
longint vclk = 0, vb_at = 0;
longint vs_edge_at [0:7];          // vsync's edges in this vblank
reg     vs_edge_to [0:7];
int     vs_edges = 0;
initial for (int i = 0; i < 640*480; i++) last[i] = 24'hFFFFFF;

always @(posedge clk_vid) begin
	vclk = vclk + 1;
	if (!HBlank && !VBlank) begin
		if (x < 640 && y < 480) frame[y * 640 + x] = {R, G, B};
		x = x + 1;
	end
	if (HBlank && !was_hblank && !VBlank) begin
		if (x != 640 && nframes > 0) bad_line(x);
		x = 0;
		y = y + 1;
	end
	if (VBlank && !was_vblank) begin
		if (y != 480 && y != 400 || want_lines != 0 && y != want_lines) begin
			if (nframes > 0) begin bad_frames = bad_frames + 1; $display("[SCREEN] frame %0d has %0d lines, not %0d", nframes, y, want_lines); end
		end else begin
			bit same;
			same = y == last_lines;
			for (int i = 0; i < 640*y && same; i++) if (frame[i] != last[i]) same = 0;
			if (!same) dump(y);
		end
		nframes = nframes + 1;
		x = 0;
		y = 0;
		vb_at = vclk;
		vs_edges = 0;
	end
	if (VBlank && VSync != was_vsync && vs_edges < 8) begin
		vs_edge_at[vs_edges] = vclk;
		vs_edge_to[vs_edges] = VSync;
		vs_edges = vs_edges + 1;
	end
	if (!VBlank && was_vblank && nframes > 1) begin
		// vsync's level as the frame starts is the one it rests at: high,
		// negative pulses, 640x480's; low, positive, the 400-line frame's.
		// (A change of frame flips it once in the vblank, toward that.)
		int lines, at, vs_pulses;
		longint vs_on, vs_off;
		reg vs_idle;
		vs_idle = VSync;
		vs_pulses = 0;
		vs_on = 0;
		vs_off = 0;
		for (int i = 0; i < vs_edges; i++)
			if (vs_edge_to[i] != vs_idle) begin
				vs_pulses = vs_pulses + 1;
				vs_on = vs_edge_at[i];
				vs_off = i + 1 < vs_edges ? vs_edge_at[i + 1] : 0;
			end
		lines = vs_idle ? 45 : 49;
		at    = vs_idle ? 10 : 12;
		nblanks = nblanks + 1;
		if (!vs_idle) nblanks70 = nblanks70 + 1;
		if (vclk - vb_at != 800 * lines || vs_pulses != 1 || vs_on - vb_at != 800 * at || vs_off - vs_on != 800 * 2) begin
			bad_frames = bad_frames + 1;
			$display("[SCREEN] vblank after frame %0d: %0d clocks, %0d vsyncs, %0d clocks in, %0d long, %s",
			         nframes, vclk - vb_at, vs_pulses, vs_on - vb_at, vs_off - vs_on, vs_idle ? "negative" : "positive");
		end
		want_lines = vs_idle ? 480 : 400;
	end
	was_vblank = VBlank;
	was_hblank = HBlank;
	was_vsync = VSync;
end

task bad_line(input int n);
	bad_frames = bad_frames + 1;
	$display("[SCREEN] frame %0d line %0d has %0d pixels", nframes, y, n);
endtask

task dump(input int lines);
	int f;
	string name;
	name = $sformatf("%s/frame_%03d.ppm", frames_dir, ndumped);
	f = $fopen(name, "wb");
	$fwrite(f, "P6\n640 %0d\n255\n", lines);
	for (int i = 0; i < 640*lines; i++) begin
		$fwrite(f, "%c%c%c", frame[i][23:16], frame[i][15:8], frame[i][7:0]);
		last[i] = frame[i];
	end
	last_lines = lines;
	$fclose(f);
	$display("[SCREEN] frame %0d (cycle %0d) written to %s", nframes, cycle, name);
	ndumped = ndumped + 1;
endtask

// ---- The end ----
task finish;
	int errs;
	errs = chip0.errors + chip1.errors + bus_fights + bad_frames + outside + card.errors + main.outside;
	$display("SDRAM: chip 0 %0d errors, %0d refreshes, %0d activates; chip 1 %0d errors, %0d refreshes, %0d activates",
	         chip0.errors, chip0.refreshes, chip0.acts, chip1.errors, chip1.refreshes, chip1.acts);
	$display("screen: %0d frames, %0d written, %0d bad; %0d vblanks checked, %0d of them 70 Hz",
	         nframes, ndumped, bad_frames, nblanks, nblanks70);
	if (sd_present) $display("card: %0d errors", card.errors);
	if (main.mounted) $display("image: %0d requests, %0d sectors read, %0d written, %0d past its end",
		main.requests, main.reads, main.writes, main.outside);
	$display("the core's card: %s", imgcard.img ? "the image" : "the slot's");
	if (kbd_cmds != 0) $display("keyboard: %0d bytes from the host", kbd_cmds);
	$display("%s at cycle %0d", errs == 0 ? "PASS" : "FAIL", cycle);
	$finish;
endtask

always @(posedge clk_sys)
	if (chip0.errors + chip1.errors + bus_fights != 0) finish();

endmodule
