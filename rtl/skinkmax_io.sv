// SPDX-License-Identifier: GPL-3.0-or-later
// Skink Max: the CPU's uncached accesses (VexiiRiscv's LsuPlugin bus).
//
//   0x0200_0000  the CLINT (skinkmax_clint)
//   0x0C00_0000  the PLIC (skinkmax_plic)
//   0x1000_0000  the log (write a byte)                    bring-up only
//   0x1000_0008  the timebase: mtime's rate in Hz (read)   bring-up only
//   0x1000_0010  reset: writing 0x7777 (as the SiFive test finisher's
//                reset) restarts the machine (skinkmax_soc); reads 0
//   0x1000_1000  the video registers (skinkmax_video)
//   0x1000_2000  the card's SPI controller (skinkmax_spi)
//   0x1000_3000  the devices on the dev port, a 4K page each: the clock,
//   -0x1000_FFFF the keyboard, the mouse and pads, the sound, the random
//                number generator, the serial port, the DDR3 port's
//                counters, the OPL3, the GUS (skinkmax_soc)
//   0x1FF0_0000  the mailbox, 64 KB of DDR3 at the same address there, shared
//                with the ARM side: Main_MiSTer's network bridge
//   0x6000_0000  the SDRAM, 128 MB (skinkmax_sdram)
//
// The log: each byte written goes into a strip at the top of the DDR3
// window, where the ARM side can read it while the core runs (see
// tools/readlog.sh). At window offset 0x1C7F_0000 (DDR3 0x3FFF_0000, the
// CPU's 0x9C7F_0000) is the header, the count of bytes logged (64-bit); the
// bytes follow from 0x1C7F_0008. The log holds 64K less the header; bytes
// past that are dropped. It's bring-up scaffolding, so step 1 can show
// results before there's a screen.
//
// The bus carries one access at a time, answered the cycle after it's taken,
// but for an SDRAM or mailbox read, answered when its word comes back, and a
// device read the device holds with dev_rwait, answered when it lets go. Data sits in its
// byte lanes of the 64-bit word, as the mask shows.
//
// THE SDRAM is uncached, and its writes are combined: a write is answered at
// once and goes into a buffer holding one 64-byte line, each byte with its
// own mask bit, so a program copying a picture with 64-bit stores sends the
// SDRAM a line at a time, one run of WRITEs, not a row opened and closed for
// each word. The line goes to the SDRAM's FIFO (into its clock) when
//   * a write is for another line (it starts the buffer afresh)
//   * all 64 bytes are written
//   * an SDRAM read comes, which then follows it, so it reads what was written
//   * a video register is written
//   * no write has come for QUIET cycles, so what's drawn and left (the
//     console's text) reaches the screen without anything following it
// The line goes as the words from its lowest written to its highest, with
// their masks. The FIFO's entries reach the SDRAM in order.
//
// A write to the video registers waits until the buffer is empty and every
// access before it is in the SDRAM, so a picture drawn and then shown is all
// there when it's shown.

//
// A mailbox write is answered as soon as it's in mb_addr and the rest, and the
// next access to the mailbox waits for it to be taken, so they reach the DDR3
// in order.

module skinkmax_io
#(
	parameter [63:0] TIMEBASE_HZ = 64'd70_000_000
)
(
	input             clk,
	input             reset,

	input             cmd_valid,
	output            cmd_ready,
	input             cmd_write,
	input      [31:0] cmd_address,
	input      [63:0] cmd_data,
	input       [7:0] cmd_mask,
	output            rsp_valid,
	output reg [63:0] rsp_data,
	output reg        rsp_error,

	output reg        reboot = 0,   // a cycle: 0x7777 written to reset

	output     [63:0] mtime,
	output            m_timer,
	output            m_software,

	// Device interrupts in, the PLIC's for the CPU out
	input      [31:1] irq,
	output            m_external,
	output            s_external,

	// The log's writes into the DDR3 (see skinkmax_ddr)
	output reg        log_req = 0,
	output reg [28:0] log_addr,
	output reg [63:0] log_data,
	output reg  [7:0] log_be,
	input             log_done,

	// The mailbox (skinkmax_ddr)
	output reg        mb_req = 0,
	output reg        mb_write,
	output reg [15:3] mb_addr,
	output reg [63:0] mb_wdata,
	output reg  [7:0] mb_be,
	input             mb_take,
	input             mb_rvalid,
	input      [63:0] mb_rdata,

	// The card's SPI controller (skinkmax_spi)
	output            spi_sel,
	output     [10:0] spi_offset,
	input      [63:0] spi_rdata,
	input             spi_error,

	// The devices from 0x1000_3000 to 0x1000_FFFF
	output            dev_sel,
	output     [15:0] dev_offset,
	input      [63:0] dev_rdata,
	input             dev_error,
	input             dev_busy,     // hold the access: dev_offset's device can't take it yet
	input             dev_rwait,    // from the cycle after a read's dev_sel: its rdata isn't ready

	// The video registers (skinkmax_video)
	output            video_sel,
	output     [11:0] video_offset,
	input      [63:0] video_rdata,
	input             video_error,

	// The SDRAM's FIFOs (skinkmax_afifo): accesses out, read data back
	output            sd_push,
	output    [603:0] sd_entry,     // {write, 64-bit word, words less one, data, mask}
	input             sd_full,
	input             sd_done,      // every access pushed has started
	input             sd_rsp_empty,
	input      [63:0] sd_rsp_data,
	output            sd_rsp_pop
);

localparam [28:0] LOG_HEADER = 29'h1C7F_0000;
localparam [28:0] LOG_BYTES  = 29'h1C7F_0008;
localparam [15:0] LOG_MAX    = 16'hFFF8;

// Decoded by 64-bit word; the mask picks the bytes within it
wire is_clint = cmd_address[31:16] == 16'h0200;
wire is_plic  = cmd_address[31:26] == 6'b0000_11;     // 0x0C00_0000-0x0FFF_FFFF
wire is_log   = cmd_address[31:3] == 29'h0200_0000;   // 0x1000_0000
wire is_tb    = cmd_address[31:3] == 29'h0200_0001;   // 0x1000_0008
wire is_rst   = cmd_address[31:3] == 29'h0200_0002;   // 0x1000_0010
wire is_video = cmd_address[31:12] == 20'h1000_1;
wire is_spi   = cmd_address[31:11] == 21'h02_0004;    // 0x1000_2000-0x1000_27FF
wire is_dev   = cmd_address[31:16] == 16'h1000        // 0x1000_3000-0x1000_FFFF
             && cmd_address[15:12] >= 4'd3;
wire is_mbox  = cmd_address[31:16] == 16'h1FF0;       // 0x1FF0_0000-0x1FF0_FFFF
wire is_sdram = cmd_address[31:27] == 5'b0110_0;      // 0x6000_0000-0x67FF_FFFF

// The log takes a byte only when its last one is in the DDR3
typedef enum logic [1:0] {L_IDLE, L_BYTE, L_HEADER} log_state_t;
// Power-up values: the log mustn't ask for a write before the reset
log_state_t lstate = L_IDLE;
reg [15:0] count = 0;

// An SDRAM read waiting for its word. Not reset: a read cut off by a reset
// still has its word coming, and it's dropped (orphan).
reg sd_wait = 0;
reg sd_orphan = 0;

// A mailbox read waiting for its word
reg mb_wait = 0;

// The answer's timing (below): the access answered now, and a device read
// whose device is holding its word
reg        rsp_now = 0;
reg        dev_read = 0;     // the access answered now is a device read
reg        dev_hold = 0;
wire       dev_late = rsp_now && dev_read && dev_rwait;

// The write-combining buffer: a line, its bytes written, the lowest and
// highest 64-bit words written, and the cycles since its last write
localparam integer QUIET = 32;
reg         wc_valid = 0;
reg  [20:0] wc_line  = 0;
reg [511:0] wc_data  = 0;
reg  [63:0] wc_mask  = 0;
reg   [2:0] wc_lo    = 0;
reg   [2:0] wc_hi    = 0;
reg   [5:0] wc_quiet = 0;

wire [20:0] c_line    = cmd_address[26:6];
wire  [2:0] c_word    = cmd_address[5:3];
wire        same_line = wc_valid && wc_line == c_line;
// The line goes to the FIFO this cycle
wire        wc_push   = wc_valid && !sd_full && !reset
                     && (&wc_mask || wc_quiet == 6'(QUIET - 1)
                         || (cmd_valid && is_sdram && !(cmd_write && same_line))
                         || (cmd_valid && is_video && cmd_write));

assign cmd_ready = !(is_log && cmd_write && lstate != L_IDLE)
                && !(is_sdram && cmd_write && wc_valid && !same_line && !wc_push)
                && !(is_sdram && !cmd_write && (wc_valid || sd_full))
                && !(is_video && cmd_write && (wc_valid || !sd_done))
                && !(is_dev && dev_busy)
                && !(is_mbox && mb_req)
                && !sd_wait && !mb_wait
                && !dev_hold && !dev_late;
wire take = cmd_valid && cmd_ready;

assign video_sel    = take && is_video;
assign video_offset = {cmd_address[11:3], 3'b000};
assign spi_sel      = take && is_spi;
assign spi_offset   = {cmd_address[10:3], 3'b000};
assign dev_sel      = take && is_dev;
assign dev_offset   = {cmd_address[15:3], 3'b000};
assign sd_rsp_pop   = sd_wait && !sd_rsp_empty;

// To the FIFO: the line, from its lowest word written, or a read
wire        rd_push = take && is_sdram && !cmd_write && !reset;
assign sd_push  = wc_push || rd_push;
assign sd_entry = wc_push ? {1'b1, wc_line, wc_lo, wc_hi - wc_lo,
                             wc_data >> {wc_lo, 6'd0}, wc_mask >> {wc_lo, 3'd0}}
                          : {1'b0, cmd_address[26:3], 3'd0, 512'd0, 64'd0};

wire wc_write = take && is_sdram && cmd_write && !reset;
wire wc_fresh = !wc_valid || wc_push;   // the write starts the buffer afresh
always @(posedge clk) begin
	if (reset) wc_valid <= 0;
	else if (wc_push && !wc_write) wc_valid <= 0;
	if (wc_write) begin
		wc_valid <= 1;
		wc_line  <= c_line;
		for (int i = 0; i < 8; i++)
			if (c_word == 3'(i))
				for (int b = 0; b < 8; b++)
					if (cmd_mask[b]) wc_data[64*i + 8*b +: 8] <= cmd_data[8*b +: 8];
		wc_mask  <= (wc_fresh ? 64'd0 : wc_mask) | (64'(cmd_mask) << {c_word, 3'd0});
		wc_lo    <= wc_fresh || c_word < wc_lo ? c_word : wc_lo;
		wc_hi    <= wc_fresh || c_word > wc_hi ? c_word : wc_hi;
		wc_quiet <= 0;
	end else if (wc_quiet != 6'(QUIET - 1)) begin
		wc_quiet <= wc_quiet + 1'd1;
	end
end

wire [63:0] clint_rdata;
wire        clint_rerror;
skinkmax_clint clint
(
	.clk(clk),
	.reset(reset),
	.sel(take && is_clint),
	.write(cmd_write),
	.offset({cmd_address[15:3], 3'b000}),
	.wdata(cmd_data),
	.mask(cmd_mask),
	.rdata(clint_rdata),
	.rerror(clint_rerror),
	.mtime(mtime),
	.m_timer(m_timer),
	.m_software(m_software)
);

wire [63:0] plic_rdata;
wire        plic_rerror;
skinkmax_plic plic
(
	.clk(clk),
	.reset(reset),
	.sel(take && is_plic),
	.write(cmd_write),
	.offset({cmd_address[25:3], 3'b000}),
	.wdata(cmd_data),
	.mask(cmd_mask),
	.rdata(plic_rdata),
	.rerror(plic_rerror),
	.src(irq),
	.eip({s_external, m_external})
);

always @(posedge clk) begin
	if (take && is_mbox) begin
		mb_req   <= 1;
		mb_write <= cmd_write;
		mb_addr  <= cmd_address[15:3];
		mb_wdata <= cmd_data;
		mb_be    <= cmd_mask;
		mb_wait  <= !cmd_write;
	end
	if (mb_take) mb_req <= 0;
	if (mb_rvalid) mb_wait <= 0;
	if (reset) begin
		mb_req  <= 0;
		mb_wait <= 0;
	end
end

// The answer: a cycle after the access is taken, or the SDRAM's or the
// mailbox's word, or a device's, when it stops holding it (dev_late, then dev_hold till it's ready)
typedef enum logic [2:0] {FROM_OTHER, FROM_CLINT, FROM_PLIC, FROM_VIDEO, FROM_SPI, FROM_DEV, FROM_SDRAM} from_t;
from_t from = FROM_OTHER;
reg [63:0] other_rdata;
reg        other_error;
assign rsp_valid = rsp_now ? !dev_late : dev_hold && !dev_rwait;
always @(posedge clk) begin
	rsp_now     <= take && !reset && !((is_sdram || is_mbox) && !cmd_write);
	dev_read    <= take && is_dev && !cmd_write;
	if (dev_late && !reset) dev_hold <= 1;
	if (dev_hold && (!dev_rwait || reset)) dev_hold <= 0;
	if (!dev_hold && !dev_late)
		from    <= is_clint ? FROM_CLINT : is_plic ? FROM_PLIC : is_video ? FROM_VIDEO
		         : is_spi ? FROM_SPI : is_dev ? FROM_DEV : FROM_OTHER;
	other_rdata <= is_tb ? TIMEBASE_HZ : 64'd0;
	other_error <= !(is_clint || is_log || is_tb || is_rst || is_sdram || is_mbox) || (is_tb && cmd_write);
	reboot      <= take && !reset && is_rst && cmd_write && cmd_mask[1:0] == 2'b11
	             && cmd_data[15:0] == 16'h7777;

	if (rd_push) sd_wait <= 1;
	if (reset && sd_wait) sd_orphan <= 1;
	if (sd_rsp_pop) begin
		sd_wait   <= 0;
		sd_orphan <= 0;
		if (!sd_orphan && !reset) begin
			rsp_now     <= 1;
			from        <= FROM_SDRAM;
			other_rdata <= sd_rsp_data;
			other_error <= 0;
		end
	end
	if (mb_rvalid && mb_wait && !reset) begin
		rsp_now     <= 1;
		from        <= FROM_OTHER;
		other_rdata <= mb_rdata;
		other_error <= 0;
	end
end
always @* begin
	case (from)
		FROM_CLINT: begin rsp_data = clint_rdata; rsp_error = clint_rerror; end
		FROM_PLIC:  begin rsp_data = plic_rdata;  rsp_error = plic_rerror;  end
		FROM_VIDEO: begin rsp_data = video_rdata; rsp_error = video_error;  end
		FROM_SPI:   begin rsp_data = spi_rdata;   rsp_error = spi_error;    end
		FROM_DEV:   begin rsp_data = dev_rdata;   rsp_error = dev_error;    end
		default:    begin rsp_data = other_rdata; rsp_error = other_error;  end
	endcase
end

`ifdef SKINKMAX_TRACE_IO
// Simulation only (sim/run.sh with TRACE_IO=1): every access taken
always @(posedge clk)
	if (take && !reset)
		$display("io %s %08x data %016x mask %02x", cmd_write ? "W" : "R", cmd_address, cmd_data, cmd_mask);
`endif

// The log
wire [28:0] byte_addr = LOG_BYTES + count;
always @(posedge clk) begin
	if (reset) begin
		// The header is cleared first, so a run that logs nothing reads as empty
		count    <= 0;
		log_req  <= 1;
		log_addr <= LOG_HEADER;
		log_data <= 0;
		log_be   <= 8'hFF;
		lstate   <= L_HEADER;
	end else case (lstate)
		L_IDLE:
			if (take && is_log && cmd_write && cmd_mask[0] && count != LOG_MAX) begin
				log_req  <= 1;
				log_addr <= byte_addr;
				log_data <= {8{cmd_data[7:0]}};
				log_be   <= 8'd1 << byte_addr[2:0];
				lstate   <= L_BYTE;
			end
		L_BYTE:
			if (log_done) begin
				count    <= count + 1'd1;
				log_addr <= LOG_HEADER;
				log_data <= {48'd0, count + 1'd1};
				log_be   <= 8'hFF;
				lstate   <= L_HEADER;
			end
		L_HEADER:
			if (log_done) begin
				log_req <= 0;
				lstate  <= L_IDLE;
			end
		default: lstate <= L_IDLE;
	endcase
end

endmodule
