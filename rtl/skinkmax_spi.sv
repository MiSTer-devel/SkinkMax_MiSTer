// SPDX-License-Identifier: GPL-3.0-or-later
// Skink Max: the card in the I/O board's slot, over SPI. Two ways to work
// it, sharing one shifter:
//
// - Byte by byte, through the registers of SiFive's SPI ("sifive,spi0",
//   the FE310-G000 manual's chapter on the SPI interface): the boot loader
//   uses these, and Linux's driver for the card's start-up clocks. One chip
//   select; single-bit frames of 8 bits, MSB or LSB first; eight-entry
//   FIFOs each way.
// - The card engine: whole SD commands, and blocks of data in and out of
//   two buffers, in SPI mode (SD Physical Layer Simplified Specification,
//   chapter 7), so Linux's driver (skinkmax-os's
//   linux/kernel/skinkmax_sd.c) handles a block, not a byte, at a time.
//
// The byte path's registers:
//
//   +0x00 sckdiv   SCK = clk_sd / (2 (div + 1)); div 0 and 1 are taken as 2,
//                  see below
//   +0x04 sckmode  bit 0 phase, bit 1 polarity
//   +0x10 csid     0, the one chip select
//   +0x14 csdef    bit 0: the chip select's inactive level (1 for active low)
//   +0x18 csmode   0 auto (each frame), 2 hold (held after the first frame),
//                  3 off (never asserted)
//   +0x28 delay0   read back; the delays are fixed (see below)
//   +0x2C delay1   read back
//   +0x40 fmt      bit 2 LSB first, bit 3 don't keep what's received;
//                  protocol and length read back, frames are single-bit, 8
//   +0x48 txdata   write: queue a byte; read: bit 31 full
//   +0x4C rxdata   read: bit 31 empty, else the oldest byte, taken
//   +0x50 txmark   txwm while fewer than txmark bytes wait to go
//   +0x54 rxmark   rxwm while more than rxmark bytes wait to be read
//   +0x60 fctrl    0: there's no flash interface
//   +0x70 ie       bit 0 txwm, bit 1 rxwm
//   +0x74 ip       the same, read-only
//
// Differences from SiFive's, none of which its driver sees: the delays are
// one half SCK period each (chip select to first edge, last edge to release,
// release to the next select); and MISO is read through two flip-flops at
// the end of the half period that holds the sampling edge.
//
// The shifter runs on clk_sd, 140 MHz, twice clk with its edges in step,
// and everything else on clk. What the bit taken at a half period's end
// holds is MISO as it was two clk_sd clocks before; with three clocks to
// the half period, that's four clocks (28.6 ns) after SCK's falling edge,
// where the card changes its output, and those have to cover the card's
// output delay (14 ns at most, the SD Physical Layer Simplified
// Specification's tODLY) and the board's, both ways. That's why a half
// period is at least three clocks: 23.3 MHz at the fastest. (It's the
// margin the controller had at two clocks of a 70 MHz clk.)
//
// The frame's settings (divider, mode, format) are taken as it starts, so
// writing them mid-frame changes only the frames after.
//
// The card engine's registers (64-bit):
//
//   +0x80 ecmd     write (a 64-bit write) to start an operation:
//                    [2:0]   0 abort the one running, 1 command, 2 read
//                            blocks, 3 write blocks
//                    [3]     command: wait while the card is busy after
//                            its R1 (R1b)
//                    [5:4]   command: bytes after R1, 0 none, 1 one (R2),
//                            2 four (R3, R7)
//                    [6]     write: multiple-block tokens (0xFC each block,
//                            0xFD after the last) rather than 0xFE
//                    [7]     read: a block whose CRC16 is wrong stops it
//                    [13:8]  command: its index
//                    [14]    read, write: DMA, the blocks to or from RAM
//                            by the segment list (below), not the CPU
//                    [31:16] read, write: how many blocks
//                    [63:32] command: its argument
//                  read: the last written
//   +0x88 eblklen  [9:0] bytes in a block, 1-512
//   +0x90 etimeout [31:0] bytes to wait for a data token, or while the card
//                  is busy, before giving up
//   +0x98 estatus  read: [0] running, [1] the CPU's buffer is ready (see
//                  below), [2] finished (since the last ecmd), [3] which
//                  buffer is the CPU's, [6:4] the error (below), [15:8] R1,
//                  [23:16] the byte after R1 (R2), the error token, or the
//                  data response's 5 bits, [63:32] the four bytes after R1
//                  (R3, R7), first byte in [63:56]
//   +0xA0 ebufdone write: the CPU is done with its buffer (anything)
//   +0xA8 eie      [0] interrupt when finished, [1] when the CPU's buffer is
//                  ready
//   +0xB0 ecount   read: [15:0] blocks the engine has read or written,
//                  [31:16] buffers the CPU (or DMA) has handed over
//   +0xB8 esg      write, all 8 bytes: add a segment to the list, [31:0]
//                  its physical address and [63:32] its length in bytes,
//                  both multiples of 64; read: [5:0] segments in the list
//   +0xC0 esgclear write: empty the list (not while running)
//   +0x400-0x7FF   the buffers: 0 at 0x400, 1 at 0x600
//
// DMA (ecmd [14]): the blocks go to RAM, or come from it, in 64-byte lines
// through skinkmax_dma, in place of the CPU working the buffers: each
// buffer the engine fills is copied out and handed back, each free one is
// filled and handed over, as the CPU would. Where in RAM is the segment
// list's, up to 32 segments, used in order and each to its end, which the
// driver gives before ecmd: Linux's scatter list for the request. The
// block length must be a multiple of 64. Finished (estatus [2], and its
// interrupt) waits for the last line to be in RAM. An error, or an abort,
// stops DMA after the line it's on; what's left of the list is the
// driver's to clear.
//
// Errors: 0 none, 1 no R1 in 16 bytes, 2 no data token in etimeout bytes,
// 3 an error token, 4 a block's CRC16 was wrong, 5 the card didn't accept
// a block (its data response isn't 00101), 6 still busy after etimeout
// bytes, 7 aborted. An error ends the operation.
//
// The buffers take turns, starting with 0 at each ecmd, and each side keeps
// its own place. Reading, the engine fills a buffer and hands it over; the
// CPU's buffer is ready once it's full, and ebufdone hands it back. Writing,
// the CPU fills its buffer and ebufdone hands it over; the CPU's buffer is
// ready while it's free and the CPU still has blocks to give. The engine
// waits for a buffer rather than losing anything: the card waits too, as
// nothing is clocked.
//
// A command sends 0xFF, the six bytes with their CRC7 worked out here, skips
// a byte, and takes the first byte with bit 7 clear, in up to 16, as R1.
// Reading, each block is: bytes until one isn't 0xFF (a 0x00 first is
// skipped too, as some cards send one), which must be 0xFE; the data; its
// CRC16, checked here. Writing, each block is 0xFF, the token, the data,
// its CRC16 worked out here, four bytes holding the data response (found
// as mmc_spi does, as cards may send it a few bits late), then bytes while
// the card is busy (0x00). A multiple-block write ends with 0xFD, a byte,
// and bytes while busy. The chip select is the byte path's: hold it
// (csmode 2) for an operation.

module skinkmax_spi
(
	input             clk,
	input             clk_sd,    // 2x clk, its edges in step with clk's
	input             reset,

	input             sel,
	input             write,
	input      [10:0] offset,    // 8-aligned
	input      [63:0] wdata,
	input       [7:0] mask,
	output     [63:0] rdata,     // valid the cycle after sel
	output reg        rerror,

	output            irq,

	// DMA (skinkmax_dma): a line at a time, to RAM or from it
	output reg        dma_req = 0,
	output reg        dma_write = 0,
	output     [28:0] dma_addr,
	output     [63:0] dma_wdata,
	input       [2:0] dma_beat,
	input             dma_rvalid,
	input      [63:0] dma_rdata,
	input             dma_done,

	output reg        sck,
	output reg        mosi,
	output            cs_n,      // the pin: csdef when not selected
	input             miso
);

// ---- Registers ----
reg [11:0] div;
reg        pha, pol;
reg        csdef;
reg  [1:0] csmode;
reg [31:0] delay0, delay1;
reg  [1:0] proto;
reg        endian, dir;
reg  [3:0] len;
reg  [2:0] txmark, rxmark;
reg  [1:0] ie;

// ---- FIFOs ----
reg [7:0] txq [8], rxq [8];
reg [2:0] tx_rd, tx_wr, rx_rd, rx_wr;
reg [3:0] tx_count, rx_count;
wire      tx_full  = tx_count == 8;
wire      rx_empty = rx_count == 0;
wire [1:0] ip = {rx_count > {1'b0, rxmark}, tx_count < {1'b0, txmark}};

// Which halves of the word the access means
wire lo = mask[0];
wire hi = mask[4];
wire is_buf = offset[10];
wire push = sel && write && offset == 11'h48 && lo && !tx_full;
wire pop  = sel && !write && offset == 11'h48 && hi && !rx_empty;

// ---- The engine's state (driven below, used by the shifter) ----
reg        eng_req;        // a byte for the shifter
reg  [7:0] eng_tx;         // the byte to send
reg        eng_ack;        // a byte went, and eng_rx came in
reg  [7:0] eng_rx;
// What the engine asks of eng_rx, worked out as it's loaded: compared
// where they're used, they were the slowest path to wait_count
reg        eng_rx_00, eng_rx_ff, eng_rx_fe;

// ---- The shifter ----
// It's on clk_sd. Being in step with clk, signals cross either way as one
// clock's would, and are timed so; but a clk_sd register set for a single
// clk_sd cycle can come and go between two clk edges, so what the shifter
// tells clk's side is a toggle. A frame: clk's side puts its byte and
// settings in fr_* and toggles go; the shifter takes them when it's idle,
// and once the eighth bit is in it puts the byte in rx_byte and toggles
// done_t.
typedef enum logic [2:0] {S_IDLE, S_SETUP, S_BITS, S_HOLD, S_RELEASE, S_GAP} state_t;
// clk's side
reg        go;             // toggled: a frame for the shifter
reg        busy;           // a frame's gone to the shifter, its done not yet seen
reg        done_seen;
reg  [7:0] fr_byte;
reg [12:0] fr_half;        // the half period, in clk_sd clocks
reg        fr_pha, fr_pol, fr_endian;
reg        f_dir;          // the frame's received byte isn't kept
reg        f_eng;          // the frame is the engine's
// clk_sd's
state_t    state;
reg        go_seen;
reg        done_t;         // toggled: the frame's byte is in rx_byte
reg  [7:0] rx_byte;
reg        cs_on;          // the chip select asserted
reg [12:0] tick;           // clocks left in this half period
reg [12:0] half;           // the frame's half period
reg  [3:0] h;              // which half period of the frame, 0-15
reg  [7:0] sh;             // out, then in
reg        s_pha, s_pol, s_endian;
reg  [1:0] miso_s;

assign cs_n = cs_on ? !csdef : csdef;

wire [12:0] half_of_div = (div < 12'd2) ? 13'd3 : {1'b0, div} + 13'd1;

// Frames: clk's side hands one over (the engine's byte first, else the
// transmit FIFO's), and sees it done
wire fr_take = !busy && (eng_req || tx_count != 0);
wire fr_done = busy && done_t != done_seen;

// MSB- or LSB-first: the bit that goes out next (from sh before it shifts),
// and sh with the bit in shifted into it
wire out_bit = s_endian ? sh[1] : sh[6];
wire [7:0] shifted = s_endian ? {miso_s[1], sh[7:1]} : {sh[6:0], miso_s[1]};

// ---- The engine ----
typedef enum logic [4:0] {
	E_IDLE, E_CMD, E_CMD_SKIP, E_CMD_R1, E_CMD_MORE, E_BUSY,
	E_RD_WAIT, E_RD_TOKEN, E_RD_DATA, E_RD_CRC,
	E_WR_WAIT, E_WR_GAP, E_WR_TOKEN, E_WR_DATA, E_WR_CRC, E_WR_RESP,
	E_WR_STOP, E_WR_NBR
} estate_t;
estate_t es;

localparam [2:0] OP_ABORT = 3'd0, OP_CMD = 3'd1, OP_READ = 3'd2, OP_WRITE = 3'd3;
localparam [2:0] ERR_NONE = 3'd0, ERR_NO_R1 = 3'd1, ERR_NO_TOKEN = 3'd2, ERR_TOKEN = 3'd3,
                 ERR_CRC = 3'd4, ERR_REJECTED = 3'd5, ERR_BUSY = 3'd6, ERR_ABORTED = 3'd7;

reg [63:0] ecmd;
wire [2:0] e_op     = ecmd[2:0];
wire       e_r1b    = ecmd[3];
wire [1:0] e_more   = ecmd[5:4];
wire       e_multi  = ecmd[6];
wire       e_check  = ecmd[7];
wire [5:0] e_index  = ecmd[13:8];
wire [15:0] e_blocks = ecmd[31:16];
wire [31:0] e_arg   = ecmd[63:32];

reg  [9:0] blklen;
reg [31:0] etimeout;
reg  [1:0] eie;

reg  [2:0] err;
reg        finished;
reg  [7:0] r1, r2;
reg [31:0] r3;
reg [15:0] e_count;        // blocks the engine has finished
reg [15:0] c_count;        // buffers the CPU has handed over
reg        e_buf, c_buf;   // each side's buffer
reg  [1:0] full;           // a buffer holds a block (read: for the CPU;
                           // write: for the engine)
reg  [9:0] k;              // bytes so far: of the command, the block, ...
reg [31:0] wait_count;     // bytes waited
reg        wait_end;       // wait_count == etimeout, a clock late: wait_count
                           // changes with a byte sent, and the next byte
                           // takes far longer than a clock to come back
reg  [6:0] crc7;
reg [15:0] crc16;
reg [31:0] resp;           // the last four bytes in
reg        first_poll;
reg        stopping;       // the multiple-block write's stop token went
// A byte in is acted on in steps, as the next is 24 clocks away at the
// soonest. eng_ack: it's in eng_rx; a block's data bytes go on at once, so
// that nothing is lost between them. ack_1: it's in resp too. act: what's
// asked of it and of the counts is in the registers below, and the engine
// decides.
reg        ack_1, act;
reg        crc_bad;        // the last two bytes aren't crc16
reg  [4:0] resp_code;      // the data response in resp
reg        k_last;         // k is at the block's last byte
reg        all_done;       // e_count is all the blocks
reg        last_block;     // e_count is all but one
reg [63:0] reg_q;
reg        q_buf;

// ---- DMA's state (driven below) ----
typedef enum logic [1:0] {M_IDLE, M_LOAD, M_SEG, M_XFER} mstate_t;
mstate_t   ms = M_IDLE;
wire       m_busy = ms != M_IDLE;
wire       m_hand;         // DMA hands a buffer over, as ebufdone would
wire       e_dma  = ecmd[14];
reg  [5:0] sg_count = 0;   // segments in DMA's list

wire reading   = e_op == OP_READ;
wire writing   = e_op == OP_WRITE;
// Reading by DMA: blocks the engine has read that aren't in RAM yet
wire m_pending = e_dma && reading && err == ERR_NONE && c_count != e_count;
// Running: an operation, or an aborted one's last byte still going out,
// or DMA with a line under way or still to do
wire e_running = es != E_IDLE || eng_req || (f_eng && (busy || state != S_IDLE)) || m_busy || m_pending;
wire c_ready   = reading ? full[c_buf]
               : writing ? !full[c_buf] && c_count != e_blocks
               : 1'b0;
// Finished, with DMA's last line in RAM too
wire e_finished = finished && !m_busy && !m_pending;
wire [1:0] eip = {c_ready, e_finished};
assign irq = |(ie & ip) | |(eie & eip);

function automatic [6:0] crc7_byte(input [6:0] c, input [7:0] d);
	reg [6:0] x;
	x = c;
	for (int i = 7; i >= 0; i--)
		x = (x[6] ^ d[i]) ? {x[5:0], 1'b0} ^ 7'h09 : {x[5:0], 1'b0};
	return x;
endfunction

function automatic [15:0] crc16_byte(input [15:0] c, input [7:0] d);
	reg [15:0] x;
	x = c;
	for (int i = 7; i >= 0; i--)
		x = (x[15] ^ d[i]) ? {x[14:0], 1'b0} ^ 16'h1021 : {x[14:0], 1'b0};
	return x;
endfunction

// The data response, as mmc_spi finds it: the first three bits of the
// first byte don't count; the five bits from the first 0 on are the code
function automatic [4:0] data_response(input [31:0] p);
	reg [31:0] x;
	x = p | 32'hE000_0000;
	for (int i = 0; i < 32; i++)
		if (x[31]) x = {x[30:0], 1'b0};
	return x[31:27];
endfunction

// The command's bytes after the 0xFF: 0x40 | index, the argument, the CRC7
wire [7:0] cmd_byte = k == 1 ? {2'b01, e_index}
                    : k == 2 ? e_arg[31:24]
                    : k == 3 ? e_arg[23:16]
                    : k == 4 ? e_arg[15:8]
                    : k == 5 ? e_arg[7:0]
                    : {crc7, 1'b1};

// ---- The buffers: eight byte lanes of 128 bytes ----
// Port a is the CPU's (a word, by lanes), or DMA's while it works; port b
// the engine's (a byte).
wire       m_port;         // DMA has port a
wire [6:0] m_word;
wire       m_we;
wire [6:0] a_word = m_port ? m_word : offset[9:3];
wire [7:0] a_we   = m_port ? {8{m_we}} : (sel && write && is_buf) ? mask : 8'd0;
wire [63:0] a_d   = m_port ? dma_rdata : wdata;
wire [63:0] a_q;

reg  [9:0] b_addr;         // {buffer, byte}
reg        b_we;
reg  [7:0] b_d;
wire [7:0] b_q [8];

genvar g;
generate for (g = 0; g < 8; g++) begin : lane
	skinkmax_spi_ram ram
	(
		.clk(clk),
		.a_addr(a_word),
		.a_we(a_we[g]),
		.a_d(a_d[8 * g +: 8]),
		.a_q(a_q[8 * g +: 8]),
		.b_addr(b_addr[9:3]),
		.b_we(b_we && b_addr[2:0] == g),
		.b_d(b_d),
		.b_q(b_q[g])
	);
end endgenerate
wire [7:0] b_byte = b_q[b_addr[2:0]];

// Issue the next byte
task automatic send(input [7:0] b);
	eng_req <= 1;
	eng_tx  <= b;
endtask

task automatic finish(input [2:0] e);
	es       <= E_IDLE;
	err      <= e;
	finished <= 1;
endtask

// After a written block, with the card no longer busy: the next block, the
// stop token, or done
task automatic after_block(input done);
	if (!done)
		es <= E_WR_WAIT;
	else if (e_multi && !stopping) begin
		es       <= E_WR_STOP;
		stopping <= 1;
		send(8'hFD);
	end else
		finish(ERR_NONE);
endtask

always @(posedge clk) begin
	eng_ack <= 0;
	ack_1   <= eng_ack && es != E_RD_DATA && es != E_WR_DATA;
	act     <= ack_1;
	b_we    <= 0;

	if (eng_ack) resp <= {resp[23:0], eng_rx};
	crc_bad    <= resp[15:0] != crc16;
	resp_code  <= data_response(resp);
	k_last     <= k + 1'd1 == blklen;
	all_done   <= e_count == e_blocks;
	last_block <= e_count + 16'd1 == e_blocks;

	if (reset) begin
		div    <= 12'd3;
		pha    <= 0;
		pol    <= 0;
		csdef  <= 1;
		csmode <= 2'd0;
		delay0 <= 32'h0001_0001;
		delay1 <= 32'h0000_0001;
		proto  <= 0;
		endian <= 0;
		dir    <= 0;
		len    <= 4'd8;
		txmark <= 0;
		rxmark <= 0;
		ie     <= 0;
		tx_rd <= 0; tx_wr <= 0; tx_count <= 0;
		rx_rd <= 0; rx_wr <= 0; rx_count <= 0;
		go        <= 0;
		busy      <= 0;
		done_seen <= 0;
		f_eng     <= 0;
		es       <= E_IDLE;
		eng_req  <= 0;
		ack_1    <= 0;
		act      <= 0;
		ecmd     <= 0;
		blklen   <= 10'd512;
		etimeout <= 32'd0;
		eie      <= 0;
		err      <= ERR_NONE;
		finished <= 0;
		full     <= 0;
		e_buf    <= 0;
		c_buf    <= 0;
		e_count  <= 0;
		c_count  <= 0;
	end else begin
		// The registers
		if (sel && write) case (offset)
			11'h00: begin
				if (lo) div <= wdata[11:0];
				if (hi) {pol, pha} <= wdata[33:32];
			end
			11'h10: if (hi) csdef <= wdata[32];
			11'h18: if (lo) csmode <= wdata[1:0];
			11'h28: begin
				if (lo) delay0 <= wdata[31:0] & 32'h00FF_00FF;
				if (hi) delay1 <= wdata[63:32] & 32'h00FF_00FF;
			end
			11'h40: if (lo) {len, dir, endian, proto} <= {wdata[19:16], wdata[3:0]};
			11'h50: begin
				if (lo) txmark <= wdata[2:0];
				if (hi) rxmark <= wdata[34:32];
			end
			11'h70: if (lo) ie <= wdata[1:0];
			11'h88: if (lo) blklen <= wdata[9:0];
			11'h90: if (lo) etimeout <= wdata[31:0];
			11'hA8: if (lo) eie <= wdata[1:0];
			default: ;
		endcase

		// The FIFOs' ends the CPU works
		if (push) begin
			txq[tx_wr] <= wdata[7:0];
			tx_wr <= tx_wr + 1'd1;
		end
		if (pop) rx_rd <= rx_rd + 1'd1;

		// Frames to the shifter, and their bytes back
		if (fr_take) begin
			busy      <= 1;
			go        <= !go;
			fr_byte   <= eng_req ? eng_tx : txq[tx_rd];
			fr_half   <= half_of_div;
			fr_pha    <= pha;
			fr_pol    <= pol;
			fr_endian <= eng_req ? 1'b0 : endian;
			f_dir     <= eng_req ? 1'b0 : dir;
			f_eng     <= eng_req;
			eng_req   <= 0;
			if (!eng_req) tx_rd <= tx_rd + 1'd1;
		end
		if (fr_done) begin
			busy      <= 0;
			done_seen <= done_t;
			if (f_eng) begin
				eng_rx    <= rx_byte;
				eng_rx_00 <= rx_byte == 8'h00;
				eng_rx_ff <= rx_byte == 8'hFF;
				eng_rx_fe <= rx_byte == 8'hFE;
				eng_ack   <= 1;
			end else if (!f_dir && rx_count != 8) begin
				// A full receive FIFO keeps what it has; the byte is lost
				rxq[rx_wr] <= rx_byte;
				rx_wr <= rx_wr + 1'd1;
			end
		end

		// The counts, from both ends at once
		tx_count <= tx_count + (push ? 1'd1 : 1'd0) - ((fr_take && !eng_req) ? 1'd1 : 1'd0);
		rx_count <= rx_count + ((fr_done && !f_eng && !f_dir && rx_count != 8) ? 1'd1 : 1'd0)
		      - (pop ? 1'd1 : 1'd0);

		// ---- The engine ----
		wait_end <= wait_count == etimeout;

		// The CPU hands a buffer over, or DMA does
		if (((sel && write && offset == 11'hA0 && lo) || m_hand) && (reading || writing)) begin
			full[c_buf] <= writing;
			c_buf       <= !c_buf;
			c_count     <= c_count + 1'd1;
		end

		case (es)
			E_IDLE: ;
			// A command: 0xFF, then its six bytes
			E_CMD: if (act) begin
				if (k == 7) begin
					es <= E_CMD_SKIP;
					send(8'hFF);
				end else begin
					if (k >= 1 && k <= 5) crc7 <= crc7_byte(crc7, cmd_byte);
					send(cmd_byte);
					k <= k + 1'd1;
				end
			end
			E_CMD_SKIP: if (act) begin
				es <= E_CMD_R1;
				k  <= 0;
				send(8'hFF);
			end
			E_CMD_R1: if (act) begin
				if (!eng_rx[7]) begin
					r1 <= eng_rx;
					k  <= 0;
					if (e_more != 0) begin
						es <= E_CMD_MORE;
						send(8'hFF);
					end else if (e_r1b) begin
						es     <= E_BUSY;
						wait_count <= 0;
						send(8'hFF);
					end else
						finish(ERR_NONE);
				end else if (k == 15)
					finish(ERR_NO_R1);
				else begin
					k <= k + 1'd1;
					send(8'hFF);
				end
			end
			E_CMD_MORE: if (act) begin
				if (e_more == 2'd1) r2 <= eng_rx;
				else r3 <= {r3[23:0], eng_rx};
				if (e_more == 2'd1 || k == 3) begin
					if (e_r1b) begin
						es     <= E_BUSY;
						wait_count <= 0;
						send(8'hFF);
					end else
						finish(ERR_NONE);
				end else begin
					k <= k + 1'd1;
					send(8'hFF);
				end
			end
			// Busy: bytes until one isn't 0x00. Then the command's done,
			// or the written block is, or the multiple-block write.
			E_BUSY: if (act) begin
				if (!eng_rx_00) begin
					if (writing) after_block(all_done);
					else finish(ERR_NONE);
				end else if (wait_end)
					finish(ERR_BUSY);
				else begin
					wait_count <= wait_count + 1'd1;
					send(8'hFF);
				end
			end

			// Reading: a free buffer, then the token
			E_RD_WAIT: if (!full[e_buf]) begin
				es         <= E_RD_TOKEN;
				wait_count <= 0;
				first_poll <= 1;
				send(8'hFF);
			end
			E_RD_TOKEN: if (act) begin
				first_poll <= 0;
				if (eng_rx_fe) begin
					es     <= E_RD_DATA;
					k      <= 0;
					crc16  <= 0;
					b_addr <= {e_buf, 9'd0};
					send(8'hFF);
				end else if (!eng_rx_ff && !(first_poll && eng_rx_00)) begin
					r2 <= eng_rx;
					finish(ERR_TOKEN);
				end else if (wait_end)
					finish(ERR_NO_TOKEN);
				else begin
					wait_count <= wait_count + 1'd1;
					send(8'hFF);
				end
			end
			E_RD_DATA: if (eng_ack) begin
				b_we  <= 1;
				b_d   <= eng_rx;
				crc16 <= crc16_byte(crc16, eng_rx);
				k     <= k + 1'd1;
				if (k_last) begin
					es <= E_RD_CRC;
					k  <= 0;
				end
				send(8'hFF);
			end
			E_RD_CRC: if (act) begin
				if (k == 0) begin
					k <= 1;
					send(8'hFF);
				end else if (e_check && crc_bad)
					finish(ERR_CRC);
				else begin
					full[e_buf] <= 1;
					e_buf       <= !e_buf;
					e_count     <= e_count + 1'd1;
					if (last_block) finish(ERR_NONE);
					else es <= E_RD_WAIT;
				end
			end

			// Writing: a full buffer, then 0xFF, the token, the data, the CRC
			E_WR_WAIT: if (full[e_buf]) begin
				es <= E_WR_GAP;
				send(8'hFF);
			end
			E_WR_GAP: if (act) begin
				es     <= E_WR_TOKEN;
				b_addr <= {e_buf, 9'd0};
				send(e_multi ? 8'hFC : 8'hFE);
			end
			E_WR_TOKEN: if (act) begin
				es    <= E_WR_DATA;
				k     <= 0;
				crc16 <= crc16_byte(16'd0, b_byte);
				send(b_byte);
				b_addr <= b_addr + 1'd1;
			end
			E_WR_DATA: if (eng_ack) begin
				if (k_last) begin
					es <= E_WR_CRC;
					k  <= 0;
					send(crc16[15:8]);
				end else begin
					crc16 <= crc16_byte(crc16, b_byte);
					send(b_byte);
					b_addr <= b_addr + 1'd1;
					k <= k + 1'd1;
				end
			end
			E_WR_CRC: if (act) begin
				es <= E_WR_RESP;
				k  <= 0;
				send(crc16[7:0]);
			end
			// Four bytes after the CRC: the data response, maybe late
			E_WR_RESP: if (act) begin
				if (k == 4) begin
					if (resp_code != 5'b00101) begin
						r2 <= {3'd0, resp_code};
						finish(ERR_REJECTED);
					end else begin
						full[e_buf] <= 0;
						e_buf       <= !e_buf;
						e_count     <= e_count + 1'd1;
						if (!eng_rx[0]) begin
							// Busy (its most recent bit is 0)
							es     <= E_BUSY;
							wait_count <= 0;
							send(8'hFF);
						end else
							after_block(last_block);
					end
				end else begin
					k <= k + 1'd1;
					send(8'hFF);
				end
			end
			// The multiple-block write's stop token, a byte, then busy
			E_WR_STOP: if (act) begin
				es <= E_WR_NBR;
				send(8'hFF);
			end
			E_WR_NBR: if (act) begin
				es     <= E_BUSY;
				wait_count <= 0;
				send(8'hFF);
			end
			default: es <= E_IDLE;
		endcase

		// A read byte is in the buffer: the next goes one place on
		if (b_we) b_addr <= b_addr + 1'd1;

		// A new operation (or an abort)
		if (sel && write && offset == 11'h80 && lo) begin
			ecmd <= wdata;
			if (wdata[2:0] == OP_ABORT) begin
				if (e_running) finish(ERR_ABORTED);
				eng_req <= 0;
			end else if (!e_running) begin
				// An aborted operation's last byte means nothing to this
				ack_1    <= 0;
				act      <= 0;
				finished <= 0;
				err      <= ERR_NONE;
				full     <= 0;
				e_buf    <= 0;
				c_buf    <= 0;
				e_count  <= 0;
				c_count  <= 0;
				stopping <= 0;
				k        <= 0;
				crc7     <= 0;
				case (wdata[2:0])
					OP_CMD: begin
						es <= E_CMD;
						k  <= 1;
						r1 <= 8'hFF;
						r2 <= 0;
						r3 <= 0;
						send(8'hFF);
					end
					OP_READ:  es <= E_RD_WAIT;
					default:  es <= E_WR_WAIT;
				endcase
			end
		end
	end

	// The answer
	rerror <= 0;
	reg_q  <= 0;
	q_buf  <= is_buf;
	case (offset)
		11'h00: reg_q <= {30'd0, pol, pha, 20'd0, div};
		11'h10: reg_q <= {31'd0, csdef, 32'd0};
		11'h18: reg_q <= {62'd0, csmode};
		11'h28: reg_q <= {delay1, delay0};
		11'h40: reg_q <= {44'd0, len, 12'd0, dir, endian, proto};
		11'h48: reg_q <= {rx_empty, 23'd0, rx_empty ? 8'd0 : rxq[rx_rd], tx_full, 31'd0};
		11'h50: reg_q <= {29'd0, rxmark, 29'd0, txmark};
		11'h60: reg_q <= 64'd0;
		11'h70: reg_q <= {30'd0, ip, 30'd0, ie};
		11'h80: reg_q <= ecmd;
		11'h88: reg_q <= {54'd0, blklen};
		11'h90: reg_q <= {32'd0, etimeout};
		11'h98: reg_q <= {r3, 8'd0, r2, r1, 1'b0, err, c_buf, e_finished, c_ready, e_running};
		11'hA0: reg_q <= 64'd0;
		11'hA8: reg_q <= {62'd0, eie};
		11'hB0: reg_q <= {32'd0, c_count, e_count};
		11'hB8: reg_q <= {58'd0, sg_count};
		11'hC0: reg_q <= 64'd0;
		default: if (!is_buf) rerror <= sel;
	endcase
end

assign rdata = q_buf ? a_q : reg_q;

// ---- The shifter, on clk_sd. Each step waits out a half period first. ----
always @(posedge clk_sd) begin
	miso_s <= {miso_s[0], miso};

	if (reset) begin
		state   <= S_IDLE;
		go_seen <= 0;
		done_t  <= 0;
		cs_on   <= 0;
		tick    <= 0;
		sck     <= 0;
		mosi    <= 1;
	end else if (tick != 0)
		tick <= tick - 1'd1;
	else case (state)
		S_IDLE:
			if (cs_on && csmode != 2'd2) begin
				// Hold dropped (to auto or off): the card is let go
				// before anything else goes out
				state <= S_RELEASE;
			end else if (go != go_seen) begin
				go_seen  <= go;
				sh       <= fr_byte;
				half     <= fr_half;
				s_pha    <= fr_pha;
				s_pol    <= fr_pol;
				s_endian <= fr_endian;
				sck      <= fr_pol;
				if (cs_on || csmode == 2'd3) begin
					state <= S_BITS;
					h     <= 0;
				end else begin
					cs_on <= 1;
					state <= S_SETUP;
					tick  <= fr_half - 1'd1;
				end
			end else
				sck <= pol;
		S_SETUP: begin
			state <= S_BITS;
			h     <= 0;
		end
		S_BITS: begin
			// Half h: SCK is the idle level in even halves for phase 0,
			// in odd ones for phase 1; a new bit goes out at each even
			// half, and the bit in is read at the end of each odd half
			if (h == 0)
				mosi <= s_endian ? sh[0] : sh[7];
			else if (!h[0])
				mosi <= out_bit;
			sck <= h[0] ^ s_pha ^ s_pol ? 1'b1 : 1'b0;
			if (h != 0 && !h[0]) sh <= shifted;
			h    <= h + 1'd1;
			tick <= half - 1'd1;
			if (h == 4'd15) state <= S_HOLD;
		end
		S_HOLD: begin
			// The eighth bit in, and SCK back to idle
			sck     <= s_pol;
			rx_byte <= shifted;
			done_t  <= !done_t;
			state   <= (cs_on && csmode != 2'd2) ? S_RELEASE : S_IDLE;
			tick    <= (cs_on && csmode != 2'd2) ? half - 1'd1 : 13'd0;
		end
		S_RELEASE: begin
			cs_on <= 0;
			state <= S_GAP;
			tick  <= half - 1'd1;
		end
		S_GAP: state <= S_IDLE;
		default: state <= S_IDLE;
	endcase
end

// ---- DMA: the buffers to RAM and from it ----
//
// Card to RAM: a buffer the engine has filled is read a line at a time
// into line (M_LOAD), then written out (M_XFER). RAM to card: each line of
// a free buffer is read from RAM into it as it comes (M_XFER). Either way
// M_SEG first makes sure there's a segment with room. A line, once asked
// for, is seen to its end, as the DDR3's burst can't be cut short; a reset
// meanwhile only stops what comes after.

reg [25:0] sg_addr [32];   // the list: each segment's address [31:6] ...
reg [25:0] sg_len  [32];   // ... and its length in lines
reg  [4:0] sg_rd = 0, sg_wr = 0;
reg [25:0] cur_addr;       // the segment in use: its next line ...
reg [25:0] cur_left = 0;   // ... and the lines left in it
reg  [3:0] m_line;         // the line of the block
reg  [3:0] m_w;            // loading: the word asked for
reg [63:0] line [8];
reg        m_abandon = 0;  // reset came while a line was under way

wire [3:0] m_lines = blklen[9:6];
wire       m_ok    = e_dma && err == ERR_NONE && !reset;
wire       m_last  = m_line + 1'd1 == m_lines;
wire       sg_push  = sel && write && offset == 11'hB8 && lo && hi && wdata[63:38] != 0;
wire       sg_clear = sel && write && offset == 11'hC0 && lo && !e_running;

assign m_port    = ms == M_LOAD || (ms == M_XFER && !dma_write);
assign m_word    = {c_buf, m_line[2:0], ms == M_LOAD ? m_w[2:0] : dma_beat};
assign m_we      = ms == M_XFER && dma_rvalid && !m_abandon;
assign m_hand    = ms == M_XFER && dma_done && m_last && !m_abandon;
assign dma_addr  = {cur_addr[22:0], 6'd0};
assign dma_wdata = line[dma_beat];

always @(posedge clk) begin
	if (sg_push) begin
		sg_addr[sg_wr] <= wdata[31:6];
		sg_len[sg_wr]  <= wdata[63:38];
		sg_wr <= sg_wr + 1'd1;
	end

	case (ms)
		M_IDLE:
			if (m_ok && reading && full[c_buf]) begin
				ms     <= M_LOAD;
				m_w    <= 0;
				m_line <= 0;
			end else if (m_ok && writing && !full[c_buf] && c_count != e_blocks) begin
				ms     <= M_SEG;
				m_line <= 0;
			end
		M_LOAD: begin
			if (m_w != 0) line[m_w[2:0] - 1'd1] <= a_q;
			m_w <= m_w + 1'd1;
			if (m_w == 4'd8) ms <= M_SEG;
			if (!m_ok) ms <= M_IDLE;
		end
		M_SEG:
			if (!m_ok)
				ms <= M_IDLE;
			else if (cur_left != 0) begin
				dma_req   <= 1;
				dma_write <= reading;
				ms        <= M_XFER;
			end else if (sg_count != 0) begin
				cur_addr <= sg_addr[sg_rd];
				cur_left <= sg_len[sg_rd];
				sg_rd    <= sg_rd + 1'd1;
			end
		M_XFER:
			if (dma_done) begin
				dma_req  <= 0;
				cur_addr <= cur_addr + 1'd1;
				cur_left <= cur_left - 1'd1;
				if (m_abandon || m_last) begin
					ms <= M_IDLE;
					m_abandon <= 0;
				end else begin
					m_line <= m_line + 1'd1;
					m_w    <= 0;
					ms     <= reading ? M_LOAD : M_SEG;
				end
			end
		default: ms <= M_IDLE;
	endcase

	sg_count <= sg_count + (sg_push ? 1'd1 : 1'd0)
	      - ((ms == M_SEG && m_ok && cur_left == 0 && sg_count != 0) ? 1'd1 : 1'd0);

	if (sg_clear) begin
		sg_rd    <= 0;
		sg_wr    <= 0;
		sg_count <= 0;
		cur_left <= 0;
	end
	if (reset) begin
		if (ms == M_XFER && !dma_done) m_abandon <= 1;
		else ms <= M_IDLE;
		sg_rd    <= 0;
		sg_wr    <= 0;
		sg_count <= 0;
		cur_left <= 0;
	end
end

endmodule

// One byte lane of the buffers: 128 bytes, a port each for the CPU and the
// engine (a true dual-port M10K). Neither side reads a byte the other is
// writing in the same cycle (the buffers take turns), so what a read
// during a write gets doesn't matter, and Quartus is told so: otherwise it
// builds the RAM out of logic.
module skinkmax_spi_ram
(
	input            clk,
	input      [6:0] a_addr,
	input            a_we,
	input      [7:0] a_d,
	output reg [7:0] a_q,
	input      [6:0] b_addr,
	input            b_we,
	input      [7:0] b_d,
	output reg [7:0] b_q
);

(* ramstyle = "no_rw_check" *) reg [7:0] mem [0:127];

always @(posedge clk) begin
	if (a_we) mem[a_addr] <= a_d;
	a_q <= mem[a_addr];
end

always @(posedge clk) begin
	if (b_we) mem[b_addr] <= b_d;
	b_q <= mem[b_addr];
end

endmodule
