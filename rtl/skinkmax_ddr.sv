// SPDX-License-Identifier: GPL-3.0-or-later
// Skink Max: the DDR3 port.
//
// Everything that reaches the DDR3 goes through here. Commands go out one at
// a time, in this order of priority:
//   1. the loader: a 64-bit word of the program MiSTer is sending
//   2. the log: a byte, or the log's header (see skinkmax_io)
//   3. a data-cache write-back: a burst of 8 beats, one cache line
//   4. DMA: a device's line, 64 bytes, read or written (skinkmax_dma)
//   5. a data-cache refill: a read burst of 8 beats
//   6. an instruction-cache refill: a read burst of 8 beats
//   7. the mailbox: a 64-bit word, read or written, uncached (skinkmax_io)
// A read doesn't hold the port until its data is back: up to READS read
// bursts are in flight at once, and writes go out between them. The DDR3
// answers a port's reads in the order they were asked, so a queue of the
// bursts in flight (whose each is, and its ID) steers the data as it comes.
// The caches keep several refills going (VexiiRiscv's refill slots and
// prefetchers), and a miss costs about 29 cycles, most of it waiting, so
// overlapping them is where the bandwidth is.
//
// The port keeps its commands in order, so a read sees every write asked
// before it. Write-backs go before refills, so a line written back and then
// read again is always read after the write; and before DMA, so a line the
// kernel cleans (cbo.clean) is in RAM before a device reads it. DMA goes
// before the refills: a device's line waits at most for one write-back, and
// the devices are slow next to the DDR3 (sound 192 KB/s, the card 2 MB/s), so
// the CPU hardly notices them.
//
// It has no reset. MiSTer holds the core in reset while it sends the boot
// files, and the loader needs the DDR3 then, so this block starts from its
// power-up state and always finishes what it starts. If the CPU is reset in
// the middle of a write-back, the rest of the burst goes out with no bytes
// enabled: an Avalon burst, once begun, has to be completed. The CPU's reads
// still in flight then are taken from the DDR3 and dropped.
//
// Addresses are byte offsets into the FPGA's DDR3 window, 0x23800000 to the
// end of the DDR3, 0x3FFFFFFF: 456 MB, the CPU's RAM at 0x80000000 (see
// skinkmax-os' docs, "Memory"). The mailbox alone is outside it, the 64 KB at
// 0x1FF00000 where Main_MiSTer's network bridges trade frames with a core.
// Below the window are the MiSTer's: the scaler's
// frames from 0x20000000, and from 0x22000000 the ARM Linux's framebuffer
// (its text console, Ctrl+Alt+F9 on any core) and Main's, 24 MB in all. The
// window's base is added as an address is taken, so the DDR3 word address
// leaves from a register. MiSTer's DDRAM port is Avalon-MM with 64-bit words:
// DDRAM_ADDR is the word address, DDRAM_BUSY is waitrequest,
// DDRAM_DOUT_READY is readdatavalid.

module skinkmax_ddr #(
	parameter FETCH_ID = 1,   // ID widths of the caches' buses (rtl/vexii/generate.sh:
	parameter LSU_ID   = 2,   // two instruction refills, four data refills and
	parameter WB_ID    = 2    // write-backs)
)
(
	input             clk,
	input             cpu_reset,    // the CPU's: ends a write-back it left

	// Single 64-bit writes (the loader and the log share this through
	// skinkmax_soc): wr_req is held until wr_done, which is high for the
	// one cycle the DDR3 takes the write; drop wr_req on that edge
	input             wr_req,
	input      [28:0] wr_addr,      // byte offset into the window
	input      [63:0] wr_data,
	input       [7:0] wr_be,
	output            wr_done,

	// The instruction cache's refill bus (VexiiRiscv FetchL1, native): a
	// line's 8 beats come back together, marked with the command's ID
	input                     fetch_cmd_valid,
	output                    fetch_cmd_ready,
	input              [31:0] fetch_cmd_address,
	input      [FETCH_ID-1:0] fetch_cmd_id,
	output                    fetch_rsp_valid,
	output     [FETCH_ID-1:0] fetch_rsp_id,
	output             [63:0] fetch_rsp_data,

	// The data cache's refill bus (VexiiRiscv LsuL1, native), the same way
	input                     lsu_rd_cmd_valid,
	output                    lsu_rd_cmd_ready,
	input              [31:0] lsu_rd_cmd_address,
	input        [LSU_ID-1:0] lsu_rd_cmd_id,
	output                    lsu_rd_rsp_valid,
	output       [LSU_ID-1:0] lsu_rd_rsp_id,
	output             [63:0] lsu_rd_rsp_data,

	// DMA, a line at a time: dma_req is held, with the rest, until dma_done,
	// high for one cycle at the end (a write's last beat taken, a read's
	// last beat out). A write's beats come from dma_wdata, word dma_beat;
	// a read's go out on dma_rvalid, in order, word dma_beat.
	input             dma_req,
	input             dma_write,
	input      [28:0] dma_addr,     // byte offset into the window, 64-aligned
	input      [63:0] dma_wdata,
	output      [2:0] dma_beat,
	output            dma_rvalid,
	output     [63:0] dma_rdata,
	output            dma_done,

	// The data cache's write-back bus: 8 beats, the last one marked; the
	// answer carries the burst's ID
	input                    lsu_wr_cmd_valid,
	output                   lsu_wr_cmd_ready,
	input                    lsu_wr_cmd_last,
	input             [31:0] lsu_wr_cmd_address,
	input             [63:0] lsu_wr_cmd_data,
	input        [WB_ID-1:0] lsu_wr_cmd_id,
	output reg               lsu_wr_rsp_valid = 0,
	output reg   [WB_ID-1:0] lsu_wr_rsp_id,

	// The mailbox, a word at a time: mb_req is held, with the rest, until
	// mb_take, which is high for the cycle they're taken. A read's word comes
	// on mb_rvalid; one word's read is asked at a time
	input             mb_req,
	input             mb_write,
	input      [15:3] mb_addr,
	input      [63:0] mb_wdata,
	input       [7:0] mb_be,
	output            mb_take,
	output            mb_rvalid,
	output     [63:0] mb_rdata,

	// What it's doing, each a clock, for the counters (skinkmax_memstat)
	output            stat_fetch_refill,  // an instruction-cache refill starts
	output            stat_data_refill,   // a data-cache refill starts
	output            stat_writeback,     // a write-back starts
	output            stat_fetch_wait,    // an instruction-cache refill is asked or in flight
	output            stat_data_wait,     // a data-cache one is
	output            stat_wb_wait,       // a write-back waits or runs
	output            stat_busy,          // a command goes out or a read is in flight

	// MiSTer's DDRAM port
	input             DDRAM_BUSY,
	output      [7:0] DDRAM_BURSTCNT,
	output     [28:0] DDRAM_ADDR,
	input      [63:0] DDRAM_DOUT,
	input             DDRAM_DOUT_READY,
	output            DDRAM_RD,
	output     [63:0] DDRAM_DIN,
	output      [7:0] DDRAM_BE,
	output            DDRAM_WE
);

localparam [28:0] BASE = 29'h0470_0000;  // the window, 0x23800000, in 64-bit words
localparam [28:0] MAILBOX = 29'h03FE_0000;  // 0x1FF00000, in 64-bit words
localparam BEATS = 8;               // a 64-byte cache line in 64-bit words
localparam READS = 8;               // reads in flight at most: the caches' IDs,
                                    // DMA's one and the mailbox's one together

// Whose a read is
localparam [1:0] SRC_FETCH = 2'd0, SRC_LSU = 2'd1, SRC_DMA = 2'd2, SRC_MB = 2'd3;
localparam IDW = FETCH_ID > LSU_ID ? FETCH_ID : LSU_ID;

typedef enum logic [2:0] {IDLE, SINGLE, BURST_WR, READ_REQ, DMA_WR} state_t;
state_t state = IDLE;

reg [28:0] waddr;        // the DDR3 word address
reg [63:0] single_data;  // a single write's, taken with its address
reg  [7:0] single_be;
reg        single_mb;    // it's the mailbox's, not wr_req's
reg        one_beat = 0; // the command is for one word, not a burst of 8
reg  [2:0] beats;        // of the write burst going out
reg  [1:0] rd_src;       // the read being asked: whose, and its ID
reg [IDW-1:0] rd_id;

// ---- The reads in flight, oldest first ----
reg   [1:0] q_src  [0:READS-1];
reg [IDW-1:0] q_id [0:READS-1];
reg         q_drop [0:READS-1];  // the CPU was reset since it was asked
reg   [2:0] q_head = 0, q_tail = 0;
reg   [3:0] q_count = 0;
reg   [2:0] rbeats = 0;          // of the burst at the head, come back
reg   [3:0] n_fetch = 0, n_lsu = 0;  // in flight, each cache's
reg         dma_reading = 0;     // DMA's read is in flight

wire q_full = q_count == READS;

wire idle_free = state == IDLE && !wr_req && !lsu_wr_cmd_valid;
wire grant_wb    = state == IDLE && !wr_req && lsu_wr_cmd_valid;
wire grant_dma   = idle_free && dma_req && !dma_reading && !(!dma_write && q_full);
wire grant_lsu   = idle_free && !(dma_req && !dma_reading) && !q_full && lsu_rd_cmd_valid;
wire grant_fetch = idle_free && !(dma_req && !dma_reading) && !q_full && !lsu_rd_cmd_valid
                   && fetch_cmd_valid;
assign mb_take   = idle_free && !(dma_req && !dma_reading) && !q_full && !lsu_rd_cmd_valid
                   && !fetch_cmd_valid && mb_req;

assign lsu_rd_cmd_ready = grant_lsu;
assign fetch_cmd_ready  = grant_fetch;
// Write-back beats are taken while the burst runs, one per accepted DDR3 beat
assign lsu_wr_cmd_ready = state == BURST_WR && !DDRAM_BUSY && !cpu_reset;
wire   wb_beat = state == BURST_WR && (lsu_wr_cmd_valid || cpu_reset);

assign DDRAM_ADDR     = waddr;
assign DDRAM_BURSTCNT = one_beat ? 8'd1 : 8'd8;
assign DDRAM_RD       = state == READ_REQ;
assign DDRAM_WE       = state == SINGLE || wb_beat || state == DMA_WR;
assign DDRAM_DIN      = state == SINGLE ? single_data : state == DMA_WR ? dma_wdata : lsu_wr_cmd_data;
assign DDRAM_BE       = state == SINGLE ? single_be
                      : state == DMA_WR ? 8'hFF
                      : cpu_reset ? 8'h00 : 8'hFF;

assign wr_done = state == SINGLE && !single_mb && !DDRAM_BUSY;

wire read_asked = state == READ_REQ && !DDRAM_BUSY;

// The data coming back belongs to the burst at the head of the queue
wire [1:0]     h_src  = q_src[q_head];
wire [IDW-1:0] h_id   = q_id[q_head];
wire           h_drop = q_drop[q_head];
wire           rd_beat = DDRAM_DOUT_READY;  // only reads answer, and only ones asked
wire           rd_last = rd_beat && (rbeats == BEATS - 1 || h_src == SRC_MB);

assign fetch_rsp_valid  = rd_beat && h_src == SRC_FETCH && !h_drop;
assign lsu_rd_rsp_valid = rd_beat && h_src == SRC_LSU && !h_drop;
assign fetch_rsp_id     = h_id[FETCH_ID-1:0];
assign lsu_rd_rsp_id    = h_id[LSU_ID-1:0];
assign fetch_rsp_data   = DDRAM_DOUT;
assign lsu_rd_rsp_data  = DDRAM_DOUT;

assign mb_rvalid = rd_beat && h_src == SRC_MB && !h_drop;
assign mb_rdata  = DDRAM_DOUT;

// The card engine also uses the beat as its buffer's index for a read
assign dma_beat   = dma_reading ? rbeats : beats;
assign dma_rvalid = rd_beat && h_src == SRC_DMA;
assign dma_rdata  = DDRAM_DOUT;
assign dma_done   = (state == DMA_WR && !DDRAM_BUSY && beats == BEATS - 1)
                  || (rd_last && h_src == SRC_DMA);

assign stat_fetch_refill = grant_fetch;
assign stat_data_refill  = grant_lsu;
assign stat_writeback    = grant_wb;
assign stat_fetch_wait   = fetch_cmd_valid || n_fetch != 0;
assign stat_data_wait    = lsu_rd_cmd_valid || n_lsu != 0;
assign stat_wb_wait      = lsu_wr_cmd_valid || state == BURST_WR;
assign stat_busy         = state != IDLE || q_count != 0;

wire popped = rd_last;

// A byte offset into the window as a DDR3 word address
function [28:0] word(input [28:0] off);
	word = BASE + {3'd0, off[28:3]};
endfunction

always @(posedge clk) begin
	lsu_wr_rsp_valid <= 0;
	case (state)
		IDLE: begin
			one_beat  <= wr_req || mb_take;
			single_mb <= !wr_req;
			if (wr_req) begin
				waddr       <= word(wr_addr);
				single_data <= wr_data;
				single_be   <= wr_be;
				state       <= SINGLE;
			end else if (grant_wb) begin
				waddr         <= word(lsu_wr_cmd_address[28:0]);
				lsu_wr_rsp_id <= lsu_wr_cmd_id;
				beats         <= 0;
				state         <= BURST_WR;
			end else if (grant_dma) begin
				waddr  <= word(dma_addr);
				beats  <= 0;
				rd_src <= SRC_DMA;
				rd_id  <= 0;
				state  <= dma_write ? DMA_WR : READ_REQ;
			end else if (grant_lsu) begin
				waddr  <= word(lsu_rd_cmd_address[28:0]);
				rd_src <= SRC_LSU;
				rd_id  <= lsu_rd_cmd_id;
				state  <= READ_REQ;
			end else if (grant_fetch) begin
				waddr  <= word(fetch_cmd_address[28:0]);
				rd_src <= SRC_FETCH;
				rd_id  <= fetch_cmd_id;
				state  <= READ_REQ;
			end else if (mb_take) begin
				waddr       <= {MAILBOX[28:13], mb_addr};
				single_data <= mb_wdata;
				single_be   <= mb_be;
				rd_src      <= SRC_MB;
				rd_id       <= 0;
				state       <= mb_write ? SINGLE : READ_REQ;
			end
		end
		SINGLE:
			if (!DDRAM_BUSY) state <= IDLE;
		BURST_WR:
			if (!DDRAM_BUSY && wb_beat) begin
				beats <= beats + 1'd1;
				if (beats == BEATS - 1) begin
					lsu_wr_rsp_valid <= !cpu_reset;
					state            <= IDLE;
				end
			end
		DMA_WR:
			if (!DDRAM_BUSY) begin
				beats <= beats + 1'd1;
				if (beats == BEATS - 1) state <= IDLE;
			end
		READ_REQ:
			if (!DDRAM_BUSY) state <= IDLE;
		default: state <= IDLE;
	endcase

	// The queue: a burst joins when the DDR3 takes its command, and leaves
	// with its last beat
	if (read_asked) begin
		q_src[q_tail]  <= rd_src;
		q_id[q_tail]   <= rd_id;
		q_drop[q_tail] <= 0;
		q_tail         <= q_tail + 1'd1;
	end
	if (rd_beat && h_src != SRC_MB) rbeats <= rbeats + 1'd1;
	if (popped) q_head <= q_head + 1'd1;
	q_count <= q_count + (read_asked ? 4'd1 : 4'd0) - (popped ? 4'd1 : 4'd0);

	n_fetch <= n_fetch + (read_asked && rd_src == SRC_FETCH ? 4'd1 : 4'd0)
	                   - (popped && h_src == SRC_FETCH ? 4'd1 : 4'd0);
	n_lsu   <= n_lsu + (read_asked && rd_src == SRC_LSU ? 4'd1 : 4'd0)
	                 - (popped && h_src == SRC_LSU ? 4'd1 : 4'd0);
	if (grant_dma && !dma_write) dma_reading <= 1;
	if (popped && h_src == SRC_DMA) dma_reading <= 0;

	// A CPU reset leaves its reads to come back to nobody
	if (cpu_reset) for (int i = 0; i < READS; i++) q_drop[i] <= 1;
end

endmodule
