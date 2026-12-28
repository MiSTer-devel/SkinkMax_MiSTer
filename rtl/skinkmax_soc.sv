// SPDX-License-Identifier: GPL-3.0-or-later
// Skink Max: the CPU and everything it reaches.
//
// Bring-up steps 1 to 5:
// VexiiRiscv, the DDR3 as RAM at 0x80000000, the CLINT and PLIC, the log,
// the framebuffer in the SDRAM at 0x60000000, the card in the I/O board's
// slot over SPI, the clock, the keyboard, the mouse and pads, the sound,
// and the random number generator.
// There's no boot ROM: MiSTer's loader sends the program (boot1.rom, or the
// OSD's "Load program") into the bottom of RAM, and the CPU starts there
// once it's in. Until a program has arrived the CPU is held in reset. A
// copy of the program, kept in block RAM, goes back into RAM on every
// reset, so a reboot starts it again.
//
// Five clocks: clk (the CPU and the DDR3), clk_mem (the SDRAM), clk_vid
// (the pixels) and clk_opl (the OPL3), unrelated as far as anything here is
// concerned; and clk_sd (the card's SPI shifter), twice clk with its edges
// in step, timed against clk like any other path.

module skinkmax_soc
#(
	parameter [63:0] CLK_HZ = 64'd70_000_000,
	parameter integer WDT_INTERVAL = 30   // the watchdog's, 2^30 clocks (skinkmax_wdt)
)
(
	input             clk,
	input             clk_mem,
	input             clk_vid,
	input             clk_opl,
	input             clk_sd,         // 2x clk, in step with it: the card's shifter
	input             reset,

	// MiSTer's loader (hps_io), program bytes for RAM
	input             ioctl_download,
	input             ioctl_wr,
	input      [26:0] ioctl_addr,
	input       [7:0] ioctl_dout,
	output            ioctl_wait,

	output            running,        // the CPU is out of reset

	input             DDRAM_BUSY,
	output      [7:0] DDRAM_BURSTCNT,
	output     [28:0] DDRAM_ADDR,
	input      [63:0] DDRAM_DOUT,
	input             DDRAM_DOUT_READY,
	output            DDRAM_RD,
	output     [63:0] DDRAM_DIN,
	output      [7:0] DDRAM_BE,
	output            DDRAM_WE,

	// The SDRAM's pins (skinkmax_sdram), clk_mem's
	output            SDRAM_nCS,
	output            SDRAM_nRAS,
	output            SDRAM_nCAS,
	output            SDRAM_nWE,
	output      [1:0] SDRAM_BA,
	output     [12:0] SDRAM_A,
	output            SDRAM_DQML,
	output            SDRAM_DQMH,
	output     [15:0] SDRAM_DQ_O,
	output            SDRAM_DQ_OE,
	input      [15:0] SDRAM_DQ_I,

	// The card in the I/O board's slot (SPI)
	output            SD_SCK,
	output            SD_MOSI,
	output            SD_CS,
	input             SD_MISO,

	// MiSTer's time, keyboard, mouse and pads (hps_io)
	input      [32:0] timestamp,
	input             kbd_clk_in,
	input             kbd_dat_in,
	output            kbd_clk_out,
	output            kbd_dat_out,
	// The serial port to the ARM side's ttyS1, its pins active low
	input             uart_rxd,
	input             uart_cts_n,
	input             uart_dsr_n,
	output            uart_txd,
	output            uart_rts_n,
	output            uart_dtr_n,
	input      [24:0] ps2_mouse,
	input      [15:0] ps2_mouse_ext,
	input      [31:0] joystick [6],
	input      [15:0] analog_l [6],
	input      [15:0] analog_r [6],

	// The SB16, the OPL3 and the GUS, mixed, signed
	output     [15:0] audio_l,
	output     [15:0] audio_r,

	// The picture, clk_vid's
	output            HBlank,
	output            VBlank,
	output            HSync,
	output            VSync,
	output      [7:0] R,
	output      [7:0] G,
	output      [7:0] B
);

// ---- The loader: bytes into 64-bit words, each written as it fills ----
//
// No reset here, and every register has its power-up value: MiSTer sends
// the boot files with the core held in reset, and holds every command to the
// core while ioctl_wait is high. A loader that woke up waiting would hang
// MiSTer's menu before the core's name was even read.

reg        loaded = 0;    // a program has come in since the core started
reg        ld_req = 0;
reg [26:0] ld_addr = 0;
reg [63:0] ld_data = 0;
reg  [7:0] ld_be = 0;
reg        was_downloading = 0;
wire       ld_done;

// The DDR3's port for single writes (below)
typedef enum logic [1:0] {W_LOG, W_LD, W_RP} writer_t;
reg      wr_busy = 0;
writer_t wr_who = W_LOG;
wire     wr_done;

assign ioctl_wait = ld_req;

always @(posedge clk) begin
	was_downloading <= ioctl_download;
	if (ld_done) begin
		ld_req <= 0;
		ld_be  <= 0;
	end
	if (ioctl_download && ioctl_wr) begin
		ld_data[ioctl_addr[2:0]*8 +: 8] <= ioctl_dout;
		ld_be[ioctl_addr[2:0]]          <= 1;
		ld_addr                         <= ioctl_addr;
		if (ioctl_addr[2:0] == 3'd7) ld_req <= 1;
	end
	// A program that doesn't end on a word boundary: its last bytes
	if (was_downloading && !ioctl_download) begin
		if (ld_be != 0) ld_req <= 1;
		loaded <= 1;
	end
end

// ---- The loader's copy, and starting again ----
//
// Each word the loader writes into RAM also goes into block RAM, with its
// byte enables, for a program of up to 16 KB (the boot loader is under
// 6 KB). A reset, the OSD's, the watchdog's (skinkmax_wdt) or 0x7777 written
// to the reset register (skinkmax_io), writes the copy back into RAM with the CPU held, so the
// CPU, starting at 0x80000000 as ever, starts the loader again. A program
// too big for the copy is left as it is in RAM, as before.

localparam COPY_WORDS = 2048;
reg [71:0] copy [COPY_WORDS];
reg [11:0] copy_len = 0;     // words
reg        copy_ok = 0;      // the whole program is in the copy

typedef enum logic [1:0] {RP_IDLE, RP_READ, RP_WRITE} replay_t;
replay_t   rp_state = RP_IDLE;
reg        rp_req = 0;
reg [10:0] rp_i = 0;
reg [71:0] rp_q;
reg        reset_was = 0;
wire       rp_done;
wire       reg_reboot, wdt_reboot;   // the reset register, the watchdog
wire       reboot = reg_reboot || wdt_reboot;
wire       replaying = rp_state != RP_IDLE;

// The loader's write is copied as the DDR3 port takes it (below)
wire       ld_take = !wr_busy && ld_req;
wire [23:0] ld_word = ld_addr[26:3];

always @(posedge clk) begin
	reset_was <= reset;
	rp_q <= copy[rp_i];

	if (ioctl_download && !was_downloading) begin
		copy_len <= 0;
		copy_ok  <= 1;
	end
	if (ld_take) begin
		if (ld_word < COPY_WORDS) begin
			copy[ld_word[10:0]] <= {ld_be, ld_data};
			if ({1'b0, ld_word[10:0]} >= copy_len) copy_len <= {1'b0, ld_word[10:0]} + 12'd1;
		end else
			copy_ok <= 0;
	end

	case (rp_state)
		RP_IDLE:
			if ((reboot || (reset && !reset_was)) && loaded && copy_ok && copy_len != 0
			    && !ioctl_download) begin
				rp_i     <= 0;
				rp_state <= RP_READ;
			end
		RP_READ: begin   // rp_q has the word after this cycle
			rp_req   <= 1;
			rp_state <= RP_WRITE;
		end
		RP_WRITE:
			if (rp_done) begin
				rp_req <= 0;
				if ({1'b0, rp_i} + 12'd1 == copy_len)
					rp_state <= RP_IDLE;
				else begin
					rp_i     <= rp_i + 11'd1;
					rp_state <= RP_READ;
				end
			end
	endcase
	// A new program on its way replaces the copy anyway
	if (ioctl_download) begin
		rp_state <= RP_IDLE;
		rp_req   <= 0;
	end
end

// The CPU runs only with a program in and the loader quiet
reg [3:0] cpu_reset_hold = '1;
always @(posedge clk) begin
	if (reset || !loaded || ioctl_download || ld_req || reboot || replaying) cpu_reset_hold <= '1;
	else if (cpu_reset_hold != 0) cpu_reset_hold <= cpu_reset_hold - 1'd1;
end
wire cpu_reset = cpu_reset_hold != 0;
assign running = !cpu_reset;

// ---- The CPU ----

wire        fetch_cmd_valid, fetch_cmd_ready, fetch_rsp_valid;
wire [31:0] fetch_cmd_address;
wire  [0:0] fetch_cmd_id, fetch_rsp_id;
wire [63:0] fetch_rsp_data;
wire        lsu_rd_cmd_valid, lsu_rd_cmd_ready, lsu_rd_rsp_valid;
wire [31:0] lsu_rd_cmd_address;
wire  [1:0] lsu_rd_cmd_id, lsu_rd_rsp_id, lsu_wr_cmd_id, lsu_wr_rsp_id;
wire [63:0] lsu_rd_rsp_data;
wire        lsu_wr_cmd_valid, lsu_wr_cmd_ready, lsu_wr_cmd_last, lsu_wr_rsp_valid;
wire [31:0] lsu_wr_cmd_address;
wire [63:0] lsu_wr_cmd_data;
wire        io_cmd_valid, io_cmd_ready, io_cmd_write, io_rsp_valid, io_rsp_error;
wire [31:0] io_cmd_address;
wire [63:0] io_cmd_data, io_rsp_data;
wire  [7:0] io_cmd_mask;
wire [63:0] mtime;
wire        m_timer, m_software, m_external, s_external;
wire [31:1] irq;

VexiiRiscv cpu
(
	.clk(clk),
	.reset(cpu_reset),

	.FetchL1Plugin_logic_bus_cmd_valid(fetch_cmd_valid),
	.FetchL1Plugin_logic_bus_cmd_ready(fetch_cmd_ready),
	.FetchL1Plugin_logic_bus_cmd_payload_id(fetch_cmd_id),
	.FetchL1Plugin_logic_bus_cmd_payload_address(fetch_cmd_address),
	.FetchL1Plugin_logic_bus_cmd_payload_io(),
	.FetchL1Plugin_logic_bus_rsp_valid(fetch_rsp_valid),
	.FetchL1Plugin_logic_bus_rsp_ready(),
	.FetchL1Plugin_logic_bus_rsp_payload_id(fetch_rsp_id),
	.FetchL1Plugin_logic_bus_rsp_payload_data(fetch_rsp_data),
	.FetchL1Plugin_logic_bus_rsp_payload_error(1'b0),

	.LsuL1Plugin_logic_bus_read_cmd_valid(lsu_rd_cmd_valid),
	.LsuL1Plugin_logic_bus_read_cmd_ready(lsu_rd_cmd_ready),
	.LsuL1Plugin_logic_bus_read_cmd_payload_id(lsu_rd_cmd_id),
	.LsuL1Plugin_logic_bus_read_cmd_payload_address(lsu_rd_cmd_address),
	.LsuL1Plugin_logic_bus_read_rsp_valid(lsu_rd_rsp_valid),
	.LsuL1Plugin_logic_bus_read_rsp_ready(),
	.LsuL1Plugin_logic_bus_read_rsp_payload_id(lsu_rd_rsp_id),
	.LsuL1Plugin_logic_bus_read_rsp_payload_data(lsu_rd_rsp_data),
	.LsuL1Plugin_logic_bus_read_rsp_payload_error(1'b0),
	.LsuL1Plugin_logic_bus_write_cmd_valid(lsu_wr_cmd_valid),
	.LsuL1Plugin_logic_bus_write_cmd_ready(lsu_wr_cmd_ready),
	.LsuL1Plugin_logic_bus_write_cmd_payload_last(lsu_wr_cmd_last),
	.LsuL1Plugin_logic_bus_write_cmd_payload_fragment_address(lsu_wr_cmd_address),
	.LsuL1Plugin_logic_bus_write_cmd_payload_fragment_data(lsu_wr_cmd_data),
	.LsuL1Plugin_logic_bus_write_cmd_payload_fragment_id(lsu_wr_cmd_id),
	.LsuL1Plugin_logic_bus_write_rsp_valid(lsu_wr_rsp_valid),
	.LsuL1Plugin_logic_bus_write_rsp_payload_error(1'b0),
	.LsuL1Plugin_logic_bus_write_rsp_payload_id(lsu_wr_rsp_id),

	.PrivilegedPlugin_logic_rdtime(mtime),
	.PrivilegedPlugin_logic_harts_0_int_m_timer(m_timer),
	.PrivilegedPlugin_logic_harts_0_int_m_software(m_software),
	.PrivilegedPlugin_logic_harts_0_int_m_external(m_external),
	.PrivilegedPlugin_logic_harts_0_int_s_external(s_external),

	.LsuPlugin_logic_bus_cmd_valid(io_cmd_valid),
	.LsuPlugin_logic_bus_cmd_ready(io_cmd_ready),
	.LsuPlugin_logic_bus_cmd_payload_write(io_cmd_write),
	.LsuPlugin_logic_bus_cmd_payload_address(io_cmd_address),
	.LsuPlugin_logic_bus_cmd_payload_data(io_cmd_data),
	.LsuPlugin_logic_bus_cmd_payload_size(),
	.LsuPlugin_logic_bus_cmd_payload_mask(io_cmd_mask),
	.LsuPlugin_logic_bus_cmd_payload_io(),
	.LsuPlugin_logic_bus_cmd_payload_fromHart(),
	.LsuPlugin_logic_bus_cmd_payload_uopId(),
	.LsuPlugin_logic_bus_rsp_valid(io_rsp_valid),
	.LsuPlugin_logic_bus_rsp_payload_error(io_rsp_error),
	.LsuPlugin_logic_bus_rsp_payload_data(io_rsp_data)
);

// ---- Uncached accesses ----

wire        log_req, log_done;
wire [28:0] log_addr;
wire [63:0] log_data;
wire  [7:0] log_be;

wire        mb_req, mb_write, mb_take, mb_rvalid;
wire [15:3] mb_addr;
wire [63:0] mb_wdata, mb_rdata;
wire  [7:0] mb_be;

wire        video_sel, video_error;
wire        spi_sel, spi_error, spi_irq;
wire [10:0] spi_offset;
wire [63:0] spi_rdata;
wire        dev_sel, dev_error, dev_busy, dev_rwait;
wire [15:0] dev_offset;
wire [63:0] dev_rdata;
wire [11:0] video_offset;
wire [63:0] video_rdata;
wire        sd_push, sd_full, sd_done, sd_rsp_empty, sd_rsp_pop;
wire [603:0] sd_entry;
wire [63:0] sd_rsp_data;

skinkmax_io #(.TIMEBASE_HZ(CLK_HZ)) io
(
	.clk(clk),
	.reset(cpu_reset),
	.reboot(reg_reboot),
	.cmd_valid(io_cmd_valid),
	.cmd_ready(io_cmd_ready),
	.cmd_write(io_cmd_write),
	.cmd_address(io_cmd_address),
	.cmd_data(io_cmd_data),
	.cmd_mask(io_cmd_mask),
	.rsp_valid(io_rsp_valid),
	.rsp_data(io_rsp_data),
	.rsp_error(io_rsp_error),
	.mtime(mtime),
	.m_timer(m_timer),
	.m_software(m_software),
	.irq(irq),
	.m_external(m_external),
	.s_external(s_external),
	.log_req(log_req),
	.log_addr(log_addr),
	.log_data(log_data),
	.log_be(log_be),
	.log_done(log_done),
	.mb_req(mb_req),
	.mb_write(mb_write),
	.mb_addr(mb_addr),
	.mb_wdata(mb_wdata),
	.mb_be(mb_be),
	.mb_take(mb_take),
	.mb_rvalid(mb_rvalid),
	.mb_rdata(mb_rdata),
	.spi_sel(spi_sel),
	.spi_offset(spi_offset),
	.spi_rdata(spi_rdata),
	.spi_error(spi_error),
	.dev_sel(dev_sel),
	.dev_offset(dev_offset),
	.dev_rdata(dev_rdata),
	.dev_error(dev_error),
	.dev_busy(dev_busy),
	.dev_rwait(dev_rwait),
	.video_sel(video_sel),
	.video_offset(video_offset),
	.video_rdata(video_rdata),
	.video_error(video_error),
	.sd_push(sd_push),
	.sd_entry(sd_entry),
	.sd_full(sd_full),
	.sd_done(sd_done),
	.sd_rsp_empty(sd_rsp_empty),
	.sd_rsp_data(sd_rsp_data),
	.sd_rsp_pop(sd_rsp_pop)
);

// ---- The DDR3 ----

// Single writes: the loader, its copy's replay and the log share one port.
// Whoever takes it keeps it until its write is in (the loader first, then
// the replay, then the log).
always @(posedge clk) begin
	if (!wr_busy && (ld_req || rp_req || log_req)) begin
		wr_busy <= 1;
		wr_who  <= ld_req ? W_LD : rp_req ? W_RP : W_LOG;
	end
	if (wr_done) wr_busy <= 0;
end
assign ld_done  = wr_done && wr_who == W_LD;
assign rp_done  = wr_done && wr_who == W_RP;
assign log_done = wr_done && wr_who == W_LOG;

wire stat_fetch_refill, stat_data_refill, stat_writeback, stat_fetch_wait, stat_data_wait,
     stat_wb_wait, stat_busy;

// ---- DMA: the card [0] and the SB16 [1] share the DDR3 port's requester ----

wire        dma_req, dma_write, dma_rvalid, dma_done;
wire [28:0] dma_addr;
wire [63:0] dma_wdata, dma_rdata;
wire  [2:0] dma_beat;

wire  [1:0] dc_req, dc_write, dc_rvalid, dc_done;
wire [28:0] dc_addr [2];
wire [63:0] dc_wdata [2];
wire  [2:0] dc_beat;
wire [63:0] dc_rdata;

skinkmax_dma dma
(
	.clk(clk),
	.req(dc_req),
	.write(dc_write),
	.addr(dc_addr),
	.wdata(dc_wdata),
	.beat(dc_beat),
	.rvalid(dc_rvalid),
	.rdata(dc_rdata),
	.done(dc_done),
	.dma_req(dma_req),
	.dma_write(dma_write),
	.dma_addr(dma_addr),
	.dma_wdata(dma_wdata),
	.dma_beat(dma_beat),
	.dma_rvalid(dma_rvalid),
	.dma_rdata(dma_rdata),
	.dma_done(dma_done)
);

skinkmax_ddr ddr
(
	.clk(clk),
	.cpu_reset(cpu_reset),
	.wr_req(wr_busy),
	.wr_addr(wr_who == W_LD ? {2'b0, ld_addr[26:3], 3'b000}
	       : wr_who == W_RP ? {15'd0, rp_i, 3'b000} : log_addr),
	.wr_data(wr_who == W_LD ? ld_data : wr_who == W_RP ? rp_q[63:0] : log_data),
	.wr_be(wr_who == W_LD ? ld_be : wr_who == W_RP ? rp_q[71:64] : log_be),
	.wr_done(wr_done),
	.dma_req(dma_req),
	.dma_write(dma_write),
	.dma_addr(dma_addr),
	.dma_wdata(dma_wdata),
	.dma_beat(dma_beat),
	.dma_rvalid(dma_rvalid),
	.dma_rdata(dma_rdata),
	.dma_done(dma_done),
	.fetch_cmd_valid(fetch_cmd_valid),
	.fetch_cmd_ready(fetch_cmd_ready),
	.fetch_cmd_address(fetch_cmd_address),
	.fetch_cmd_id(fetch_cmd_id),
	.fetch_rsp_valid(fetch_rsp_valid),
	.fetch_rsp_id(fetch_rsp_id),
	.fetch_rsp_data(fetch_rsp_data),
	.lsu_rd_cmd_valid(lsu_rd_cmd_valid),
	.lsu_rd_cmd_ready(lsu_rd_cmd_ready),
	.lsu_rd_cmd_address(lsu_rd_cmd_address),
	.lsu_rd_cmd_id(lsu_rd_cmd_id),
	.lsu_rd_rsp_valid(lsu_rd_rsp_valid),
	.lsu_rd_rsp_id(lsu_rd_rsp_id),
	.lsu_rd_rsp_data(lsu_rd_rsp_data),
	.lsu_wr_cmd_valid(lsu_wr_cmd_valid),
	.lsu_wr_cmd_ready(lsu_wr_cmd_ready),
	.lsu_wr_cmd_last(lsu_wr_cmd_last),
	.lsu_wr_cmd_address(lsu_wr_cmd_address),
	.lsu_wr_cmd_data(lsu_wr_cmd_data),
	.lsu_wr_cmd_id(lsu_wr_cmd_id),
	.lsu_wr_rsp_valid(lsu_wr_rsp_valid),
	.lsu_wr_rsp_id(lsu_wr_rsp_id),
	.mb_req(mb_req),
	.mb_write(mb_write),
	.mb_addr(mb_addr),
	.mb_wdata(mb_wdata),
	.mb_be(mb_be),
	.mb_take(mb_take),
	.mb_rvalid(mb_rvalid),
	.mb_rdata(mb_rdata),
	.stat_fetch_refill(stat_fetch_refill),
	.stat_data_refill(stat_data_refill),
	.stat_writeback(stat_writeback),
	.stat_fetch_wait(stat_fetch_wait),
	.stat_data_wait(stat_data_wait),
	.stat_wb_wait(stat_wb_wait),
	.stat_busy(stat_busy),
	.DDRAM_BUSY(DDRAM_BUSY),
	.DDRAM_BURSTCNT(DDRAM_BURSTCNT),
	.DDRAM_ADDR(DDRAM_ADDR),
	.DDRAM_DOUT(DDRAM_DOUT),
	.DDRAM_DOUT_READY(DDRAM_DOUT_READY),
	.DDRAM_RD(DDRAM_RD),
	.DDRAM_DIN(DDRAM_DIN),
	.DDRAM_BE(DDRAM_BE),
	.DDRAM_WE(DDRAM_WE)
);

// ---- The SDRAM and the picture ----

wire        fb_valid, fb_take, fb_dvalid;
wire [25:0] fb_addr;
wire  [6:0] fb_len;
wire [15:0] fb_data;
wire        cpu_empty, cpu_pop, rsp_push;
wire [603:0] cpu_entry;
wire [63:0] rsp_data;
wire  [1:0] sd_dqm;
wire        gus_mem_valid, gus_mem_write, gus_mem_take, gus_mem_rvalid;
wire [25:0] gus_mem_addr;
wire [15:0] gus_mem_wdata, gus_mem_rdata;
wire  [1:0] gus_mem_mask;

// Lines written and words read, into the SDRAM's clock: 4 at most
skinkmax_afifo #(.W(604), .AW(2)) sd_cmd_fifo
(
	.wclk(clk),
	.wr(sd_push),
	.wdata(sd_entry),
	.full(sd_full),
	.done(sd_done),
	.rclk(clk_mem),
	.rd(cpu_pop),
	.rdata(cpu_entry),
	.empty(cpu_empty)
);

skinkmax_afifo #(.W(64), .AW(2)) sd_rsp_fifo
(
	.wclk(clk_mem),
	.wr(rsp_push),
	.wdata(rsp_data),
	.full(),
	.done(),
	.rclk(clk),
	.rd(sd_rsp_pop),
	.rdata(sd_rsp_data),
	.empty(sd_rsp_empty)
);

skinkmax_sdram sdram
(
	.clk(clk_mem),
	.fb_valid(fb_valid),
	.fb_addr(fb_addr),
	.fb_len(fb_len),
	.fb_take(fb_take),
	.fb_dvalid(fb_dvalid),
	.fb_data(fb_data),
	.cpu_valid(!cpu_empty),
	.cpu_write(cpu_entry[603]),
	.cpu_addr(cpu_entry[602:579]),
	.cpu_words(cpu_entry[578:576]),
	.cpu_wdata(cpu_entry[575:64]),
	.cpu_mask(cpu_entry[63:0]),
	.cpu_pop(cpu_pop),
	.rsp_push(rsp_push),
	.rsp_data(rsp_data),
	.gus_valid(gus_mem_valid),
	.gus_write(gus_mem_write),
	.gus_addr(gus_mem_addr),
	.gus_wdata(gus_mem_wdata),
	.gus_mask(gus_mem_mask),
	.gus_take(gus_mem_take),
	.gus_rvalid(gus_mem_rvalid),
	.gus_rdata(gus_mem_rdata),
	.sd_cs_n(SDRAM_nCS),
	.sd_ras_n(SDRAM_nRAS),
	.sd_cas_n(SDRAM_nCAS),
	.sd_we_n(SDRAM_nWE),
	.sd_ba(SDRAM_BA),
	.sd_a(SDRAM_A),
	.sd_dqm(sd_dqm),
	.sd_dq_o(SDRAM_DQ_O),
	.sd_dq_oe(SDRAM_DQ_OE),
	.sd_dq_i(SDRAM_DQ_I)
);
assign {SDRAM_DQMH, SDRAM_DQML} = sd_dqm;

// Device interrupts, the PLIC's sources: 1 the video's vblank, 2 the card's
// SPI controller, 3 the clock's alarm, 4 the keyboard, 5 the mouse and
// pads, 6 none, 7 the serial port, 8 the OPL3's timers, 9 the GUS,
// 10 the SB16
wire sb16_fm;   // the access is to one of the SB16's FM ports
wire video_irq, rtc_irq, kbd_irq, input_irq, uart_irq, opl3_irq, gus_irq, sb16_irq;
assign irq = {21'd0, sb16_irq, gus_irq, opl3_irq, uart_irq, 1'b0, input_irq, kbd_irq, rtc_irq, spi_irq, video_irq};

// ---- The devices on the dev port, a 4K page each ----

localparam [3:0] PAGE_RTC = 3, PAGE_KBD = 4, PAGE_INPUT = 5, PAGE_VERSION = 6, PAGE_RNG = 7,
                 PAGE_UART = 8, PAGE_MEMSTAT = 9, PAGE_OPL3 = 10,
                 PAGE_GUS = 11, PAGE_SB16 = 12;
wire [3:0] page = dev_offset[15:12];
reg  [3:0] page_was;
always @(posedge clk) if (dev_sel) page_was <= page;

// Pages 13 to 15 have nothing: they read 0 and answer an error
wire [63:0] rtc_rdata, kbd_rdata, input_rdata, version_rdata, rng_rdata, uart_rdata, memstat_rdata, opl3_rdata, gus_rdata, sb16_rdata;
wire        rtc_error, kbd_error, input_error, rng_error, uart_error, memstat_error, opl3_error, gus_error, sb16_error;
assign dev_rdata = page_was == PAGE_RTC ? rtc_rdata : page_was == PAGE_KBD ? kbd_rdata
                 : page_was == PAGE_INPUT ? input_rdata : page_was == PAGE_VERSION ? version_rdata
                 : page_was == PAGE_RNG ? rng_rdata : page_was == PAGE_UART ? uart_rdata
                 : page_was == PAGE_MEMSTAT ? memstat_rdata : page_was == PAGE_OPL3 ? opl3_rdata
                 : page_was == PAGE_GUS ? gus_rdata : page_was == PAGE_SB16 ? sb16_rdata : 64'd0;
assign dev_error = page_was == PAGE_RTC ? rtc_error : page_was == PAGE_KBD ? kbd_error
                 : page_was == PAGE_INPUT ? input_error : page_was == PAGE_VERSION ? 1'b0
                 : page_was == PAGE_RNG ? rng_error : page_was == PAGE_UART ? uart_error
                 : page_was == PAGE_MEMSTAT ? memstat_error : page_was == PAGE_OPL3 ? opl3_error
                 : page_was == PAGE_GUS ? gus_error : page_was == PAGE_SB16 ? sb16_error : 1'b1;

skinkmax_rtc #(.CLK_HZ(CLK_HZ)) rtc
(
	.clk(clk),
	.reset(cpu_reset),
	.sel(dev_sel && page == PAGE_RTC),
	.write(io_cmd_write),
	.offset(dev_offset[4:0]),
	.wdata(io_cmd_data),
	.mask(io_cmd_mask),
	.rdata(rtc_rdata),
	.rerror(rtc_error),
	.irq(rtc_irq),
	.timestamp(timestamp)
);

skinkmax_ps2 #(.CLK_HZ(CLK_HZ[31:0])) kbd
(
	.clk(clk),
	.reset(cpu_reset),
	.sel(dev_sel && page == PAGE_KBD),
	.write(io_cmd_write),
	.offset(dev_offset[2:0]),
	.wdata(io_cmd_data),
	.mask(io_cmd_mask),
	.rdata(kbd_rdata),
	.rerror(kbd_error),
	.irq(kbd_irq),
	.kbd_clk_in(kbd_clk_in),
	.kbd_dat_in(kbd_dat_in),
	.clk_out(kbd_clk_out),
	.dat_out(kbd_dat_out)
);

skinkmax_input input_
(
	.clk(clk),
	.reset(cpu_reset),
	.sel(dev_sel && page == PAGE_INPUT),
	.write(io_cmd_write),
	.offset(dev_offset[6:0]),
	.wdata(io_cmd_data),
	.mask(io_cmd_mask),
	.rdata(input_rdata),
	.rerror(input_error),
	.irq(input_irq),
	.ps2_mouse(ps2_mouse),
	.ps2_mouse_ext(ps2_mouse_ext),
	.joystick(joystick),
	.analog_l(analog_l),
	.analog_r(analog_r)
);

wire [15:0] opl3_l, opl3_r, gus_l, gus_r;
wire        mix_cut;    // the sum below is held at an end (counted in skinkmax_opl3)

// The version, in [63:56] of +0x08: 0 is a core with the old sound device,
// whose page this was, and no SB16; 1 has the SB16; 2 has the mailbox too
// (skinkmax_io), which answers an error on one before it; 3 has the
// watchdog, at +0x100 here, and the pads' L2, R2, L3 and R3. The rest reads
// 0 and ignores writes: that device's driver, in older kernels, still looks
// for it here
localparam [7:0] VERSION = 8'd3;
reg         version_was = 0, wdt_was = 0;
wire        wdt_here = dev_offset[11:4] == 8'h10;
wire [63:0] wdt_rdata;
always @(posedge clk) begin
	version_was <= dev_offset[11:3] == 9'd1;
	wdt_was     <= wdt_here;
end
assign version_rdata = version_was ? {VERSION, 56'd0} : wdt_was ? wdt_rdata : 64'd0;

skinkmax_wdt #(.INTERVAL(WDT_INTERVAL)) wdt
(
	.clk(clk),
	.reset(cpu_reset),
	.sel(dev_sel && page == PAGE_VERSION && wdt_here),
	.write(io_cmd_write),
	.offset(dev_offset[3]),
	.wdata(io_cmd_data),
	.mask(io_cmd_mask),
	.rdata(wdt_rdata),
	.fire(wdt_reboot)
);

wire        opl3_busy, gus_busy, gus_rwait;
// The SB16's page has the OPL3's ports too
assign dev_busy  = (dev_offset[15:12] == PAGE_OPL3 || dev_offset[15:12] == PAGE_SB16) && opl3_busy || dev_offset[15:12] == PAGE_GUS && gus_busy;
assign dev_rwait = page_was == PAGE_GUS && gus_rwait;

skinkmax_opl3 opl3
(
	.clk(clk),
	.clk_opl(clk_opl),
	.reset(cpu_reset),
	.sel(dev_sel && page == PAGE_OPL3 || sb16_fm),
	.write(io_cmd_write),
	.offset(page == PAGE_SB16 ? 12'd0 : dev_offset[11:0]),
	.wdata(io_cmd_data),
	.mask(io_cmd_mask),
	.rdata(opl3_rdata),
	.rerror(opl3_error),
	.busy(opl3_busy),
	.irq(opl3_irq),
	.left(opl3_l),
	.right(opl3_r),
	.mix_cut(mix_cut)
);

skinkmax_gus #(.CLK_HZ(CLK_HZ[27:0])) gus
(
	.clk(clk),
	.clk_mem(clk_mem),
	.reset(cpu_reset),
	.sel(dev_sel && page == PAGE_GUS),
	.write(io_cmd_write),
	.offset(dev_offset[11:0]),
	.wdata(io_cmd_data),
	.mask(io_cmd_mask),
	.rdata(gus_rdata),
	.rerror(gus_error),
	.busy(gus_busy),
	.rwait(gus_rwait),
	.irq(gus_irq),
	.left(gus_l),
	.right(gus_r),
	.mem_valid(gus_mem_valid),
	.mem_write(gus_mem_write),
	.mem_addr(gus_mem_addr),
	.mem_wdata(gus_mem_wdata),
	.mem_mask(gus_mem_mask),
	.mem_take(gus_mem_take),
	.mem_rvalid(gus_mem_rvalid),
	.mem_rdata(gus_mem_rdata)
);

wire [15:0] sb16_l, sb16_r;
wire  [4:0] vol_master_l, vol_master_r, vol_voice_l, vol_voice_r, vol_midi_l, vol_midi_r;
wire  [4:0] vol_line_l, vol_line_r;
wire        vol_line_en_l, vol_line_en_r;
wire  [3:0] rec_sw_l, rec_sw_r;
wire [15:0] rec_l, rec_r;

skinkmax_sb16 #(.CLK_HZ(CLK_HZ[31:0])) sb16
(
	.clk(clk),
	.reset(cpu_reset),
	.sel(dev_sel && page == PAGE_SB16),
	.write(io_cmd_write),
	.offset(dev_offset[11:0]),
	.wdata(io_cmd_data),
	.mask(io_cmd_mask),
	.rdata(sb16_rdata),
	.rerror(sb16_error),
	.irq(sb16_irq),
	.fm_sel(sb16_fm),
	.fm_rdata(opl3_rdata),
	.dma_req(dc_req[1]),
	.dma_write(dc_write[1]),
	.dma_addr(dc_addr[1]),
	.dma_wdata(dc_wdata[1]),
	.dma_beat(dc_beat),
	.dma_rvalid(dc_rvalid[1]),
	.dma_rdata(dc_rdata),
	.dma_done(dc_done[1]),
	.vol_master_l(vol_master_l), .vol_master_r(vol_master_r),
	.vol_voice_l(vol_voice_l),   .vol_voice_r(vol_voice_r),
	.vol_midi_l(vol_midi_l),     .vol_midi_r(vol_midi_r),
	.vol_line_l(vol_line_l),     .vol_line_r(vol_line_r),
	.vol_line_en_l(vol_line_en_l), .vol_line_en_r(vol_line_en_r),
	.rec_sw_l(rec_sw_l), .rec_sw_r(rec_sw_r),
	.rec_l(rec_l),       .rec_r(rec_r),
	.left(sb16_l),
	.right(sb16_r)
);

skinkmax_mix mix
(
	.clk(clk),
	.vol_master_l(vol_master_l), .vol_master_r(vol_master_r),
	.vol_voice_l(vol_voice_l),   .vol_voice_r(vol_voice_r),
	.vol_midi_l(vol_midi_l),     .vol_midi_r(vol_midi_r),
	.vol_line_l(vol_line_l),     .vol_line_r(vol_line_r),
	.vol_line_en_l(vol_line_en_l), .vol_line_en_r(vol_line_en_r),
	.dsp_l(sb16_l),  .dsp_r(sb16_r),
	.opl3_l(opl3_l), .opl3_r(opl3_r),
	.gus_l(gus_l),   .gus_r(gus_r),
	.rec_sw_l(rec_sw_l), .rec_sw_r(rec_sw_r),
	.rec_l(rec_l),   .rec_r(rec_r),
	.left(audio_l),  .right(audio_r),
	.cut(mix_cut)
);

wire rng_noise;
skinkmax_rng_noise rng_noise_
(
	.clk(clk),
	.noise(rng_noise)
);

skinkmax_rng rng
(
	.clk(clk),
	.reset(cpu_reset),
	.sel(dev_sel && page == PAGE_RNG),
	.write(io_cmd_write),
	.offset(dev_offset[4:0]),
	.wdata(io_cmd_data),
	.mask(io_cmd_mask),
	.rdata(rng_rdata),
	.rerror(rng_error),
	.noise(rng_noise)
);

skinkmax_uart #(.CLK_HZ(CLK_HZ)) uart
(
	.clk(clk),
	.reset(cpu_reset),
	.sel(dev_sel && page == PAGE_UART),
	.write(io_cmd_write),
	.offset(dev_offset[7:0]),
	.wdata(io_cmd_data),
	.mask(io_cmd_mask),
	.rdata(uart_rdata),
	.rerror(uart_error),
	.irq(uart_irq),
	.uart_rxd(uart_rxd),
	.uart_cts_n(uart_cts_n),
	.uart_dsr_n(uart_dsr_n),
	.uart_txd(uart_txd),
	.uart_rts_n(uart_rts_n),
	.uart_dtr_n(uart_dtr_n)
);

skinkmax_memstat memstat
(
	.clk(clk),
	.sel(dev_sel && page == PAGE_MEMSTAT),
	.write(io_cmd_write),
	.offset(dev_offset[6:0]),
	.rdata(memstat_rdata),
	.rerror(memstat_error),
	.fetch_refill(stat_fetch_refill),
	.data_refill(stat_data_refill),
	.writeback(stat_writeback),
	.fetch_wait(stat_fetch_wait),
	.data_wait(stat_data_wait),
	.wb_wait(stat_wb_wait),
	.busy(stat_busy)
);

// ---- The card ----

skinkmax_spi spi
(
	.clk(clk),
	.clk_sd(clk_sd),
	.reset(cpu_reset),
	.sel(spi_sel),
	.write(io_cmd_write),
	.offset(spi_offset),
	.wdata(io_cmd_data),
	.mask(io_cmd_mask),
	.rdata(spi_rdata),
	.rerror(spi_error),
	.irq(spi_irq),
	.dma_req(dc_req[0]),
	.dma_write(dc_write[0]),
	.dma_addr(dc_addr[0]),
	.dma_wdata(dc_wdata[0]),
	.dma_beat(dc_beat),
	.dma_rvalid(dc_rvalid[0]),
	.dma_rdata(dc_rdata),
	.dma_done(dc_done[0]),
	.sck(SD_SCK),
	.mosi(SD_MOSI),
	.cs_n(SD_CS),
	.miso(SD_MISO)
);

skinkmax_video video
(
	.clk_sys(clk),
	.reset(cpu_reset),
	.running(running),
	.reg_sel(video_sel),
	.reg_write(io_cmd_write),
	.reg_offset(video_offset),
	.reg_wdata(io_cmd_data),
	.reg_mask(io_cmd_mask),
	.reg_rdata(video_rdata),
	.reg_error(video_error),
	.irq(video_irq),
	.clk_mem(clk_mem),
	.fb_valid(fb_valid),
	.fb_addr(fb_addr),
	.fb_len(fb_len),
	.fb_take(fb_take),
	.fb_dvalid(fb_dvalid),
	.fb_data(fb_data),
	.clk_vid(clk_vid),
	.hblank(HBlank),
	.vblank(VBlank),
	.hsync(HSync),
	.vsync(VSync),
	.r(R),
	.g(G),
	.b(B)
);

endmodule
