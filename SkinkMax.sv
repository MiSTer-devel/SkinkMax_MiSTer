//============================================================================
//
//  This program is free software; you can redistribute it and/or modify it
//  under the terms of the GNU General Public License as published by the Free
//  Software Foundation; either version 2 of the License, or (at your option)
//  any later version.
//
//  This program is distributed in the hope that it will be useful, but WITHOUT
//  ANY WARRANTY; without even the implied warranty of MERCHANTABILITY or
//  FITNESS FOR A PARTICULAR PURPOSE.  See the GNU General Public License for
//  more details.
//
//  You should have received a copy of the GNU General Public License along
//  with this program; if not, write to the Free Software Foundation, Inc.,
//  51 Franklin Street, Fifth Floor, Boston, MA 02110-1301 USA.
//
//============================================================================

module emu
(
	`include "sys/emu_ports.vh"
);

///////// Default values for ports not used in this core /////////

assign ADC_BUS  = 'Z;
assign USER_OUT = '1;

assign VGA_SL = 0;
assign VGA_F1 = 0;
assign VGA_SCALER  = 0;
assign VGA_DISABLE = 0;
assign HDMI_FREEZE = 0;
assign HDMI_BLACKOUT = 0;
assign HDMI_BOB_DEINT = 0;

assign AUDIO_S = 1;
assign AUDIO_MIX = 0;

assign LED_POWER = 0;
assign BUTTONS = 0;

//////////////////////////////////////////////////////////////////

wire [1:0] ar = status[122:121];

assign VIDEO_ARX = (!ar) ? 12'd4 : (ar - 1'd1);
assign VIDEO_ARY = (!ar) ? 12'd3 : 12'd0;

`include "build_id.v" 
localparam CONF_STR = {
	// Field 1, UART: the OSD's UART menu, its PPP mode the link Skink Max's
	// pppd makes (skinkmax-os's linux/packages/skinkmax-base/root/etc/ppp).
	// One speed, so the menu can't pick one Skink Max's pppd isn't at:
	// 3,000,000, which is divisor 2 of the ARM side's 100 MHz at both ends,
	// 3.125 Mbaud. The MiSTer's pppd takes only the standard rates, and
	// none of them comes to divisor 1
	"SkinkMax;UART3000000;",
	"-;",
	"O[122:121],Aspect ratio,Original,Full Screen,[ARC1],[ARC2];",
	"-;",
	"F1,BIN,Load program;",
	// Disk 0: an SD card image, used in place of the slot's card until
	// it's ejected (rtl/skinkmax_imgcard.sv). SC, not S: Main remembers it
	// and mounts it again when the core is loaded
	"SC0,IMG,Mount SD card image;",
	"-;",
	// The port Skink Max's eth0 goes out of: Main reads it, the core
	// doesn't (support/skinkmax in Main_MiSTer), in the order its other
	// cores have them
	"O[23:21],Ethernet,eth0,Off,eth1,MACVLAN,TAP;",
	"-;",
	"T[0],Reset;",
	"R[0],Reset and close OSD;",
	// The J lines after every item the OSD shows: Main's menu doesn't show
	// them but counts them when it works out which item was picked
	// (menu.cpp, MENU_GENERIC_MAIN2), so above the resets they took their
	// place and the OSD's resets did nothing
	"J,A,B,X,Y,L,R,Select,Start,L2,R2,L3,R3;",
	"jn,A,B,X,Y,L,R,Select,Start,L2,R2,L3,R3;",
	"v,0;", // [optional] config version 0-99. 
	        // If CONF_STR options are changed in incompatible way, then change version number too,
			  // so all options will get default values on first start.
	"V,v",`BUILD_DATE 
};

wire   [1:0] buttons;
wire [127:0] status;

wire        img_mounted, img_readonly;
wire [63:0] img_size;
wire [31:0] sd_lba [1];
wire  [5:0] sd_blk_cnt [1];
wire  [0:0] sd_rd, sd_wr, sd_ack;
wire [13:0] sd_buff_addr;
wire  [7:0] sd_buff_dout;
wire  [7:0] sd_buff_din [1];
wire        sd_buff_wr;

wire        ioctl_download;
wire        ioctl_wr;
wire [26:0] ioctl_addr;
wire  [7:0] ioctl_dout;
wire        ioctl_wait;

wire [32:0] timestamp;
wire        kbd_clk_in, kbd_dat_in, kbd_clk_out, kbd_dat_out;
wire [24:0] ps2_mouse;
wire [15:0] ps2_mouse_ext;
wire [31:0] joystick [6];
wire [15:0] analog_l [6];
wire [15:0] analog_r [6];

// The keyboard is MiSTer's emulated PS/2 one, on wires, with commands from
// the core passed on (PS2WE), so atkbd talks to it as to a real one. Its
// clock: 70 MHz / (2 (2500 + 1)), 14 kHz, inside PS/2's 10 to 16.7 kHz.
hps_io #(.CONF_STR(CONF_STR), .PS2DIV(2500), .PS2WE(1)) hps_io
(
	.clk_sys(clk_sys),
	.HPS_BUS(HPS_BUS),
	.EXT_BUS(),
	.gamma_bus(),

	.buttons(buttons),
	.status(status),

	.TIMESTAMP(timestamp),

	// hps_io's names are its own end's: its clk_out is the keyboard's
	.ps2_kbd_clk_out(kbd_clk_in),
	.ps2_kbd_data_out(kbd_dat_in),
	.ps2_kbd_clk_in(kbd_clk_out),
	.ps2_kbd_data_in(kbd_dat_out),
	.ps2_kbd_led_status(3'd0),
	.ps2_kbd_led_use(3'd0),
	.ps2_mouse_clk_in(1'b1),
	.ps2_mouse_data_in(1'b1),
	.ps2_mouse(ps2_mouse),
	.ps2_mouse_ext(ps2_mouse_ext),

	.joystick_0(joystick[0]),
	.joystick_1(joystick[1]),
	.joystick_2(joystick[2]),
	.joystick_3(joystick[3]),
	.joystick_4(joystick[4]),
	.joystick_5(joystick[5]),
	.joystick_l_analog_0(analog_l[0]),
	.joystick_l_analog_1(analog_l[1]),
	.joystick_l_analog_2(analog_l[2]),
	.joystick_l_analog_3(analog_l[3]),
	.joystick_l_analog_4(analog_l[4]),
	.joystick_l_analog_5(analog_l[5]),
	.joystick_r_analog_0(analog_r[0]),
	.joystick_r_analog_1(analog_r[1]),
	.joystick_r_analog_2(analog_r[2]),
	.joystick_r_analog_3(analog_r[3]),
	.joystick_r_analog_4(analog_r[4]),
	.joystick_r_analog_5(analog_r[5]),

	.img_mounted(img_mounted),
	.img_readonly(img_readonly),
	.img_size(img_size),
	.sd_lba(sd_lba),
	.sd_blk_cnt(sd_blk_cnt),
	.sd_rd(sd_rd),
	.sd_wr(sd_wr),
	.sd_ack(sd_ack),
	.sd_buff_addr(sd_buff_addr),
	.sd_buff_dout(sd_buff_dout),
	.sd_buff_din(sd_buff_din),
	.sd_buff_wr(sd_buff_wr),

	.ioctl_download(ioctl_download),
	.ioctl_wr(ioctl_wr),
	.ioctl_addr(ioctl_addr),
	.ioctl_dout(ioctl_dout),
	.ioctl_wait(ioctl_wait)
);

///////////////////////   CLOCKS   ///////////////////////////////

// clk_sys: the CPU and everything on its buses, the DDR3 port included.
// clk_vid: VGA's pixel clock, 25.175 MHz, from a PLL of its own (rtl/pll_vid.v).
// clk_mem: the SDRAM's, 116.67 MHz (skinkmax_sdram's TCK_PS).
// clk_opl: the OPL3's, 12.727 MHz (rtl/opl3's CLK_FREQ).
// clk_sd:  the card's SPI shifter, 140 MHz: twice clk_sys, its edges in step
//          with clk_sys's (rtl/skinkmax_spi.sv).
localparam CLK_HZ = 70_000_000;

wire clk_sys, clk_vid, clk_mem, clk_opl, clk_sd;
pll pll
(
	.refclk(CLK_50M),
	.rst(0),
	.outclk_0(clk_sys),
	.outclk_1(),          // 25 MHz, the beam's before pll_vid
	.outclk_2(clk_mem),
	.outclk_3(clk_opl),
	.outclk_4(clk_sd)
);

pll_vid pll_vid
(
	.refclk(CLK_50M),
	.rst(0),
	.outclk_0(clk_vid),
	.locked()
);

wire remount;
wire reset = RESET | status[0] | buttons[1] | remount;

//////////////////////////////////////////////////////////////////

wire running;
wire spi_sck, spi_mosi, spi_cs_n, spi_miso;
wire HBlank, VBlank, HSync, VSync;
wire [15:0] sdram_dq_o;
wire        sdram_dq_oe;

skinkmax_soc #(.CLK_HZ(CLK_HZ)) soc
(
	.clk(clk_sys),
	.clk_mem(clk_mem),
	.clk_vid(clk_vid),
	.clk_opl(clk_opl),
	.clk_sd(clk_sd),
	.reset(reset),

	.ioctl_download(ioctl_download),
	.ioctl_wr(ioctl_wr),
	.ioctl_addr(ioctl_addr),
	.ioctl_dout(ioctl_dout),
	.ioctl_wait(ioctl_wait),

	.running(running),

	.DDRAM_BUSY(DDRAM_BUSY),
	.DDRAM_BURSTCNT(DDRAM_BURSTCNT),
	.DDRAM_ADDR(DDRAM_ADDR),
	.DDRAM_DOUT(DDRAM_DOUT),
	.DDRAM_DOUT_READY(DDRAM_DOUT_READY),
	.DDRAM_RD(DDRAM_RD),
	.DDRAM_DIN(DDRAM_DIN),
	.DDRAM_BE(DDRAM_BE),
	.DDRAM_WE(DDRAM_WE),

	.SDRAM_nCS(SDRAM_nCS),
	.SDRAM_nRAS(SDRAM_nRAS),
	.SDRAM_nCAS(SDRAM_nCAS),
	.SDRAM_nWE(SDRAM_nWE),
	.SDRAM_BA(SDRAM_BA),
	.SDRAM_A(SDRAM_A),
	.SDRAM_DQML(SDRAM_DQML),
	.SDRAM_DQMH(SDRAM_DQMH),
	.SDRAM_DQ_O(sdram_dq_o),
	.SDRAM_DQ_OE(sdram_dq_oe),
	.SDRAM_DQ_I(SDRAM_DQ),

	// The SD card: the slot's, or the image's (below)
	.SD_SCK(spi_sck),
	.SD_MOSI(spi_mosi),
	.SD_CS(spi_cs_n),
	.SD_MISO(spi_miso),

	.timestamp(timestamp),
	.kbd_clk_in(kbd_clk_in),
	.kbd_dat_in(kbd_dat_in),
	.kbd_clk_out(kbd_clk_out),
	.kbd_dat_out(kbd_dat_out),
	.uart_rxd(UART_RXD),
	.uart_cts_n(UART_CTS),
	.uart_dsr_n(UART_DSR),
	.uart_txd(UART_TXD),
	.uart_rts_n(UART_RTS),
	.uart_dtr_n(UART_DTR),
	.ps2_mouse(ps2_mouse),
	.ps2_mouse_ext(ps2_mouse_ext),
	.joystick(joystick),
	.analog_l(analog_l),
	.analog_r(analog_r),

	.audio_l(AUDIO_L),
	.audio_r(AUDIO_R),

	.HBlank(HBlank),
	.VBlank(VBlank),
	.HSync(HSync),
	.VSync(VSync),
	.R(VGA_R),
	.G(VGA_G),
	.B(VGA_B)
);

// The image mounted in the OSD, or with none the I/O board's slot
// (sys_top.v hands it over when a card is in it)
skinkmax_imgcard imgcard
(
	.clk(clk_sys),
	.reset(reset),
	.remount(remount),

	.spi_sck(spi_sck),
	.spi_mosi(spi_mosi),
	.spi_cs_n(spi_cs_n),
	.spi_miso(spi_miso),

	.SD_SCK(SD_SCK),
	.SD_MOSI(SD_MOSI),
	.SD_CS(SD_CS),
	.SD_MISO(SD_MISO),
	.SD_CD(SD_CD),

	.img_mounted(img_mounted),
	.img_size(img_size),
	.sd_lba(sd_lba[0]),
	.sd_blk_cnt(sd_blk_cnt[0]),
	.sd_rd(sd_rd[0]),
	.sd_wr(sd_wr[0]),
	.sd_ack(sd_ack[0]),
	.sd_buff_addr(sd_buff_addr),
	.sd_buff_dout(sd_buff_dout),
	.sd_buff_din(sd_buff_din[0]),
	.sd_buff_wr(sd_buff_wr)
);

assign DDRAM_CLK = clk_sys;

assign SDRAM_DQ  = sdram_dq_oe ? sdram_dq_o : 16'hZZZZ;
assign SDRAM_CKE = 1;

// The chip's clock: clk_mem inverted, through a DDR output register
altddio_out
#(
	.extend_oe_disable("OFF"),
	.intended_device_family("Cyclone V"),
	.invert_output("OFF"),
	.lpm_hint("UNUSED"),
	.lpm_type("altddio_out"),
	.oe_reg("UNREGISTERED"),
	.power_up_high("OFF"),
	.width(1)
)
sdram_clk
(
	.datain_h(1'b0),
	.datain_l(1'b1),
	.outclock(clk_mem),
	.dataout(SDRAM_CLK),
	.aclr(1'b0),
	.aset(1'b0),
	.oe(1'b1),
	.outclocken(1'b1),
	.sclr(1'b0),
	.sset(1'b0)
);

assign CLK_VIDEO = clk_vid;
assign CE_PIXEL = 1;
assign VGA_DE = ~(HBlank | VBlank);
assign VGA_HS = HSync;
assign VGA_VS = VSync;

assign LED_USER = running;

// The disk light: on while the card's chip select is low (either card's),
// and for 1/16 s
// after (2^22 clocks at 70 MHz), so a single block (a quarter of a
// millisecond at the card's 17.5 MHz) shows.
// LED_DISK[1] low lets the MiSTer light it for its own disk too, as the
// template has it.
reg [21:0] disk_led_hold = 0;
always @(posedge clk_sys) begin
	if (!spi_cs_n) disk_led_hold <= '1;
	else if (disk_led_hold != 0) disk_led_hold <= disk_led_hold - 1'd1;
end
assign LED_DISK = {1'b0, disk_led_hold != 0};

endmodule
