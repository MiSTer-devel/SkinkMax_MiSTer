// SPDX-License-Identifier: GPL-3.0-or-later
// Skink Max: the SD card, either the one in the I/O board's slot or an
// image file mounted in the OSD (its S0 entry), which is MiSTer's emulated
// SD card (sys/sd_card.sv) on the same SPI lines. The card engine
// (skinkmax_spi), Linux's driver and the boot loader can't tell them apart.
//
// A mounted image wins, as mounting it is the choice made; ejecting it in
// the OSD (Backspace in its file browser) gives the slot back.
//
// Linux finds its card once, at boot, so a change of card restarts the
// machine: remount is high for 2^24 clocks (a quarter of a second) when an
// image is mounted or ejected, and, with none mounted, when the slot's card
// detect (SD_CD, high with no card) changes, once it has held its new level
// 2^20 clocks (15 ms at 70 MHz), past a card's contacts bouncing.
//
// The image's sectors go to and from Main through rtl/sd_wcache.sv: Main
// takes a written sector to the image O_SYNC, milliseconds each, so writes
// are held there and sent behind; reads are asked of Main WSEC sectors at
// a time. Writes held there are lost if the power goes or another core is
// loaded before they're sent, which takes milliseconds.

module skinkmax_imgcard
(
	input             clk,             // hps_io's
	input             reset,
	output            remount,

	// the card engine's lines
	input             spi_sck,
	input             spi_mosi,
	input             spi_cs,          // low: selected
	output            spi_miso,

	// the I/O board's slot
	output            SD_SCK,
	output            SD_MOSI,
	output            SD_CS,
	input             SD_MISO,
	input             SD_CD,

	// hps_io's disk 0
	input             img_mounted,
	input      [63:0] img_size,
	output     [31:0] sd_lba,
	output      [5:0] sd_blk_cnt,
	output            sd_rd,
	output            sd_wr,
	input             sd_ack,
	input      [13:0] sd_buff_addr,
	input       [7:0] sd_buff_dout,
	output      [7:0] sd_buff_din,
	input             sd_buff_wr
);

// ---- which card ----
reg  [1:0] cd_sync = 2'b00;
reg [19:0] cd_cnt = 0;
reg        slot_card = 0;
wire       slot_change = &cd_cnt;
always @(posedge clk) begin
	cd_sync <= {cd_sync[0], ~SD_CD};
	if (cd_sync[1] == slot_card) cd_cnt <= 0;
	else                         cd_cnt <= cd_cnt + 1'd1;
	if (slot_change) slot_card <= cd_sync[1];
end

reg img = 0;                           // an image mounted
always @(posedge clk) if (img_mounted) img <= |img_size;
wire use_img = img;

reg [23:0] remount_cnt = 0;
always @(posedge clk) begin
	if (img_mounted || (slot_change && !img)) remount_cnt <= '1;
	else if (remount_cnt != 0) remount_cnt <= remount_cnt - 1'd1;
end
assign remount = remount_cnt != 0;

// ---- the slot ----
assign SD_SCK  = spi_sck;
assign SD_MOSI = spi_mosi;
assign SD_CS   = spi_cs | use_img;

// ---- the image ----
wire [31:0] g_lba;
wire        g_rd, g_wr, g_ack, g_buff_wr;
wire  [8:0] g_buff_addr;
wire  [7:0] g_buff_dout, g_buff_din;
wire        img_miso;

sd_card card
(
	.clk_sys(clk),
	.reset(reset),
	.sdhc(1'b1),
	.img_mounted(img_mounted),
	.img_size(img_size),
	.sd_lba(g_lba),
	.sd_rd(g_rd),
	.sd_wr(g_wr),
	.sd_ack(g_ack),
	.sd_buff_addr(g_buff_addr),
	.sd_buff_dout(g_buff_dout),
	.sd_buff_din(g_buff_din),
	.sd_buff_wr(g_buff_wr),
	.clk_spi(clk),
	// deselected without an image: it answers the start-up commands
	// whether there's one or not
	.ss(spi_cs | ~use_img),
	.sck(spi_sck),
	.mosi(spi_mosi),
	.miso(img_miso)
);

// 32 sectors held for writing, sent to Main up to 32 at a time (16K, the
// most it takes in one go: each costs a write to the image file), and two
// windows of 16 read ahead
sd_wcache #(.SLOTS(32), .WINS(2), .WSEC(16)) wcache
(
	.clk(clk),
	.img_mounted(img_mounted),
	.g_lba(g_lba),
	.g_rd(g_rd),
	.g_wr(g_wr),
	.g_ack(g_ack),
	.g_buff_addr(g_buff_addr),
	.g_buff_dout(g_buff_dout),
	.g_buff_din(g_buff_din),
	.g_buff_wr(g_buff_wr),
	.h_lba(sd_lba),
	.h_rd(sd_rd),
	.h_wr(sd_wr),
	.h_blk_cnt(sd_blk_cnt),
	.h_ack(sd_ack),
	.h_buff_addr(sd_buff_addr),
	.h_buff_dout(sd_buff_dout),
	.h_buff_din(sd_buff_din),
	.h_buff_wr(sd_buff_wr)
);

assign spi_miso = use_img ? img_miso : SD_MISO;

endmodule
