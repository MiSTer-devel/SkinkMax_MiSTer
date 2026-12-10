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
//   +0x00 sckdiv   SCK = clk / (2 (div + 1)); div 0 is taken as 1, see below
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
// the end of the half period that holds the sampling edge, so the card's
// output delay and the board's both fit inside a half period. That's why a
// half period is at least two clocks.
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
//                  [31:16] buffers the CPU has handed over
//   +0x400-0x7FF   the buffers: 0 at 0x400, 1 at 0x600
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
	input             reset,

	input             sel,
	input             write,
	input      [10:0] offset,    // 8-aligned
	input      [63:0] wdata,
	input       [7:0] mask,
	output     [63:0] rdata,     // valid the cycle after sel
	output reg        rerror,

	output            irq,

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
reg [3:0] tx_n, rx_n;
wire      tx_full  = tx_n == 8;
wire      rx_empty = rx_n == 0;
wire [1:0] ip = {rx_n > {1'b0, rxmark}, tx_n < {1'b0, txmark}};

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

// ---- The shifter ----
typedef enum logic [2:0] {S_IDLE, S_SETUP, S_BITS, S_HOLD, S_RELEASE, S_GAP} state_t;
state_t state;
reg        cs_on;          // the chip select asserted
reg [12:0] tick;           // clocks left in this half period
reg [12:0] half;           // the frame's half period, in clocks
reg  [3:0] h;              // which half period of the frame, 0-15
reg  [7:0] sh;             // out, then in
reg        f_pha, f_pol, f_endian, f_dir;
reg        f_eng;          // the frame is the engine's
reg  [1:0] miso_s;

assign cs_n = cs_on ? !csdef : csdef;

wire [12:0] half_of_div = (div == 0) ? 13'd2 : {1'b0, div} + 13'd1;
wire [7:0]  head = f_eng ? eng_tx : txq[tx_rd];

// MSB- or LSB-first: the bit that goes out next (from sh before it shifts),
// and sh with the bit in shifted into it
wire out_bit = f_endian ? sh[1] : sh[6];
wire [7:0] shifted = f_endian ? {miso_s[1], sh[7:1]} : {sh[6:0], miso_s[1]};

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
reg [31:0] wait_n;         // bytes waited
reg  [6:0] crc7;
reg [15:0] crc16;
reg [15:0] got_crc;
reg [31:0] resp;           // the bytes after a written block
reg        first_poll;
reg        stopping;       // the multiple-block write's stop token went
reg [63:0] reg_q;
reg        q_buf;

// Running: an operation, or an aborted one's last byte still going out
wire e_running = es != E_IDLE || eng_req || (f_eng && state != S_IDLE);
wire reading   = e_op == OP_READ;
wire writing   = e_op == OP_WRITE;
wire c_ready   = reading ? full[c_buf]
               : writing ? !full[c_buf] && c_count != e_blocks
               : 1'b0;
wire [1:0] eip = {c_ready, finished};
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
// Port a is the CPU's (a word, by lanes); port b the engine's (a byte).
wire [6:0] a_word = offset[9:3];
wire [7:0] a_we   = (sel && write && is_buf) ? mask : 8'd0;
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
		.a_d(wdata[8 * g +: 8]),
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
task automatic after_block(input [15:0] done);
	if (done != e_blocks)
		es <= E_WR_WAIT;
	else if (e_multi && !stopping) begin
		es       <= E_WR_STOP;
		stopping <= 1;
		send(8'hFD);
	end else
		finish(ERR_NONE);
endtask

always @(posedge clk) begin
	miso_s  <= {miso_s[0], miso};
	eng_ack <= 0;
	b_we    <= 0;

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
		tx_rd <= 0; tx_wr <= 0; tx_n <= 0;
		rx_rd <= 0; rx_wr <= 0; rx_n <= 0;
		state <= S_IDLE;
		cs_on <= 0;
		sck   <= 0;
		mosi  <= 1;
		f_eng <= 0;
		es       <= E_IDLE;
		eng_req  <= 0;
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

		// The shifter. Each step waits out a half period first.
		if (tick != 0) tick <= tick - 1'd1;
		else case (state)
			S_IDLE:
				if (cs_on && csmode != 2'd2) begin
					// Hold dropped (to auto or off): the card is let go
					// before anything else goes out
					state <= S_RELEASE;
					tick  <= 0;
				end else if (eng_req || tx_n != 0) begin
					half     <= half_of_div;
					f_pha    <= pha;
					f_pol    <= pol;
					f_endian <= eng_req ? 1'b0 : endian;
					f_dir    <= eng_req ? 1'b0 : dir;
					f_eng    <= eng_req;
					eng_req  <= 0;
					sck      <= pol;
					if (cs_on || csmode == 2'd3) begin
						state <= S_BITS;
						h     <= 0;
						tick  <= 0;
					end else begin
						cs_on <= 1;
						state <= S_SETUP;
						tick  <= half_of_div - 1'd1;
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
				if (h == 0) begin
					sh <= head;
					mosi <= f_endian ? head[0] : head[7];
					if (!f_eng) tx_rd <= tx_rd + 1'd1;
				end else if (!h[0])
					mosi <= out_bit;
				sck <= h[0] ^ f_pha ^ f_pol ? 1'b1 : 1'b0;
				if (h != 0 && !h[0]) sh <= shifted;
				h    <= h + 1'd1;
				tick <= half - 1'd1;
				if (h == 4'd15) state <= S_HOLD;
			end
			S_HOLD: begin
				// The eighth bit in, and SCK back to idle
				sck <= f_pol;
				if (f_eng) begin
					eng_rx  <= shifted;
					eng_ack <= 1;
				end else if (!f_dir && rx_n != 8) begin
					// A full receive FIFO keeps what it has; the byte is lost
					rxq[rx_wr] <= shifted;
					rx_wr <= rx_wr + 1'd1;
				end
				state <= (cs_on && csmode != 2'd2) ? S_RELEASE : S_IDLE;
				tick  <= (cs_on && csmode != 2'd2) ? half - 1'd1 : 13'd0;
			end
			S_RELEASE: begin
				cs_on <= 0;
				state <= S_GAP;
				tick  <= half - 1'd1;
			end
			S_GAP: state <= S_IDLE;
			default: state <= S_IDLE;
		endcase

		// The counts, from both ends at once
		tx_n <= tx_n + (push ? 1'd1 : 1'd0)
		      - ((tick == 0 && state == S_BITS && h == 0 && !f_eng) ? 1'd1 : 1'd0);
		rx_n <= rx_n + ((tick == 0 && state == S_HOLD && !f_eng && !f_dir && rx_n != 8) ? 1'd1 : 1'd0)
		      - (pop ? 1'd1 : 1'd0);

		// ---- The engine ----
		// The CPU hands a buffer over
		if (sel && write && offset == 11'hA0 && lo && (reading || writing)) begin
			full[c_buf] <= writing;
			c_buf       <= !c_buf;
			c_count     <= c_count + 1'd1;
		end

		case (es)
			E_IDLE: ;
			// A command: 0xFF, then its six bytes
			E_CMD: if (eng_ack) begin
				if (k == 7) begin
					es <= E_CMD_SKIP;
					send(8'hFF);
				end else begin
					if (k >= 1 && k <= 5) crc7 <= crc7_byte(crc7, cmd_byte);
					send(cmd_byte);
					k <= k + 1'd1;
				end
			end
			E_CMD_SKIP: if (eng_ack) begin
				es <= E_CMD_R1;
				k  <= 0;
				send(8'hFF);
			end
			E_CMD_R1: if (eng_ack) begin
				if (!eng_rx[7]) begin
					r1 <= eng_rx;
					k  <= 0;
					if (e_more != 0) begin
						es <= E_CMD_MORE;
						send(8'hFF);
					end else if (e_r1b) begin
						es     <= E_BUSY;
						wait_n <= 0;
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
			E_CMD_MORE: if (eng_ack) begin
				if (e_more == 2'd1) r2 <= eng_rx;
				else r3 <= {r3[23:0], eng_rx};
				if (e_more == 2'd1 || k == 3) begin
					if (e_r1b) begin
						es     <= E_BUSY;
						wait_n <= 0;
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
			E_BUSY: if (eng_ack) begin
				if (eng_rx != 8'h00) begin
					if (writing) after_block(e_count);
					else finish(ERR_NONE);
				end else if (wait_n == etimeout)
					finish(ERR_BUSY);
				else begin
					wait_n <= wait_n + 1'd1;
					send(8'hFF);
				end
			end

			// Reading: a free buffer, then the token
			E_RD_WAIT: if (!full[e_buf]) begin
				es         <= E_RD_TOKEN;
				wait_n     <= 0;
				first_poll <= 1;
				send(8'hFF);
			end
			E_RD_TOKEN: if (eng_ack) begin
				first_poll <= 0;
				if (eng_rx == 8'hFE) begin
					es     <= E_RD_DATA;
					k      <= 0;
					crc16  <= 0;
					b_addr <= {e_buf, 9'd0};
					send(8'hFF);
				end else if (eng_rx != 8'hFF && !(first_poll && eng_rx == 8'h00)) begin
					r2 <= eng_rx;
					finish(ERR_TOKEN);
				end else if (wait_n == etimeout)
					finish(ERR_NO_TOKEN);
				else begin
					wait_n <= wait_n + 1'd1;
					send(8'hFF);
				end
			end
			E_RD_DATA: if (eng_ack) begin
				b_we  <= 1;
				b_d   <= eng_rx;
				crc16 <= crc16_byte(crc16, eng_rx);
				k     <= k + 1'd1;
				if (k + 1'd1 == blklen) begin
					es <= E_RD_CRC;
					k  <= 0;
				end
				send(8'hFF);
			end
			E_RD_CRC: begin
				if (eng_ack) begin
					got_crc <= {got_crc[7:0], eng_rx};
					if (k == 0) begin
						k <= 1;
						send(8'hFF);
					end else if (e_check && {got_crc[7:0], eng_rx} != crc16)
						finish(ERR_CRC);
					else begin
						full[e_buf] <= 1;
						e_buf       <= !e_buf;
						e_count     <= e_count + 1'd1;
						if (e_count + 1'd1 == e_blocks) finish(ERR_NONE);
						else es <= E_RD_WAIT;
					end
				end
			end

			// Writing: a full buffer, then 0xFF, the token, the data, the CRC
			E_WR_WAIT: if (full[e_buf]) begin
				es <= E_WR_GAP;
				send(8'hFF);
			end
			E_WR_GAP: if (eng_ack) begin
				es     <= E_WR_TOKEN;
				b_addr <= {e_buf, 9'd0};
				send(e_multi ? 8'hFC : 8'hFE);
			end
			E_WR_TOKEN: if (eng_ack) begin
				es    <= E_WR_DATA;
				k     <= 0;
				crc16 <= crc16_byte(16'd0, b_byte);
				send(b_byte);
				b_addr <= b_addr + 1'd1;
			end
			E_WR_DATA: if (eng_ack) begin
				if (k + 1'd1 == blklen) begin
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
			E_WR_CRC: if (eng_ack) begin
				es <= E_WR_RESP;
				k  <= 0;
				send(crc16[7:0]);
			end
			// Four bytes after the CRC: the data response, maybe late
			E_WR_RESP: if (eng_ack) begin
				if (k != 0) resp <= {resp[23:0], eng_rx};
				if (k == 4) begin
					if (data_response({resp[23:0], eng_rx}) != 5'b00101) begin
						r2 <= {3'd0, data_response({resp[23:0], eng_rx})};
						finish(ERR_REJECTED);
					end else begin
						full[e_buf] <= 0;
						e_buf       <= !e_buf;
						e_count     <= e_count + 1'd1;
						if (!eng_rx[0]) begin
							// Busy (its most recent bit is 0)
							es     <= E_BUSY;
							wait_n <= 0;
							send(8'hFF);
						end else
							after_block(e_count + 1'd1);
					end
				end else begin
					k <= k + 1'd1;
					send(8'hFF);
				end
			end
			// The multiple-block write's stop token, a byte, then busy
			E_WR_STOP: if (eng_ack) begin
				es <= E_WR_NBR;
				send(8'hFF);
			end
			E_WR_NBR: if (eng_ack) begin
				es     <= E_BUSY;
				wait_n <= 0;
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
		11'h98: reg_q <= {r3, 8'd0, r2, r1, 1'b0, err, c_buf, finished, c_ready, e_running};
		11'hA0: reg_q <= 64'd0;
		11'hA8: reg_q <= {62'd0, eie};
		11'hB0: reg_q <= {32'd0, c_count, e_count};
		default: if (!is_buf) rerror <= sel;
	endcase
end

assign rdata = q_buf ? a_q : reg_q;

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
