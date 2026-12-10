// Skink Max: the DDR3 port.
//
// Everything that reaches the DDR3 goes through here, one transaction at a
// time, in this order of priority:
//   1. the loader: a 64-bit word of the program MiSTer is sending
//   2. the log: a byte, or the log's header (see skinkmax_io)
//   3. a data-cache write-back: a burst of 8 beats, one cache line
//   4. DMA: a device's line, 64 bytes, read or written (skinkmax_dma)
//   5. a data-cache refill: a read burst of 8 beats
//   6. an instruction-cache refill: a read burst of 8 beats
// Write-backs go before refills, so a line written back and then read again
// is always read after the write; and before DMA, so a line the kernel
// cleans (cbo.clean) is in RAM before a device reads it. DMA goes before
// the refills: a device's line waits at most for one write-back, and the
// devices are slow next to the DDR3 (sound 192 KB/s, the card 2 MB/s), so
// the CPU hardly notices them.
//
// It has no reset. MiSTer holds the core in reset while it sends the boot
// files, and the loader needs the DDR3 then, so this block starts from its
// power-up state and always finishes what it starts. If the CPU is reset in
// the middle of a write-back, the rest of the burst goes out with no bytes
// enabled: an Avalon burst, once begun, has to be completed.
//
// Addresses are byte addresses into the FPGA's DDR3 window, 0x30000000 up
// (see docs/skink-max.md); the CPU's RAM at 0x80000000 maps onto it. MiSTer's
// DDRAM port is Avalon-MM with 64-bit words: DDRAM_ADDR is the word address,
// DDRAM_BUSY is waitrequest, DDRAM_DOUT_READY is readdatavalid.

module skinkmax_ddr
(
	input             clk,
	input             cpu_reset,    // the CPU's: ends a write-back it left

	// Single 64-bit writes (the loader and the log share this through
	// skinkmax_soc): wr_req is held until wr_done, which is high for the
	// one cycle the DDR3 takes the write; drop wr_req on that edge
	input             wr_req,
	input      [27:0] wr_addr,      // byte offset into the window
	input      [63:0] wr_data,
	input       [7:0] wr_be,
	output            wr_done,

	// The instruction cache's refill bus (VexiiRiscv FetchL1, native)
	input             fetch_cmd_valid,
	output            fetch_cmd_ready,
	input      [31:0] fetch_cmd_address,
	output            fetch_rsp_valid,
	output     [63:0] fetch_rsp_data,

	// The data cache's refill bus (VexiiRiscv LsuL1, native)
	input             lsu_rd_cmd_valid,
	output            lsu_rd_cmd_ready,
	input      [31:0] lsu_rd_cmd_address,
	output            lsu_rd_rsp_valid,
	output     [63:0] lsu_rd_rsp_data,

	// DMA, a line at a time: dma_req is held, with the rest, until dma_done,
	// high for one cycle at the end (a write's last beat taken, a read's
	// last beat out). A write's beats come from dma_wdata, word dma_beat;
	// a read's go out on dma_rvalid, in order.
	input             dma_req,
	input             dma_write,
	input      [27:0] dma_addr,     // byte offset into the window, 64-aligned
	input      [63:0] dma_wdata,
	output      [2:0] dma_beat,
	output            dma_rvalid,
	output     [63:0] dma_rdata,
	output            dma_done,

	// The data cache's write-back bus: 8 beats, the last one marked
	input             lsu_wr_cmd_valid,
	output            lsu_wr_cmd_ready,
	input             lsu_wr_cmd_last,
	input      [31:0] lsu_wr_cmd_address,
	input      [63:0] lsu_wr_cmd_data,
	output reg        lsu_wr_rsp_valid = 0,

	// What it's doing, each a clock, for the counters (skinkmax_memstat)
	output            stat_fetch_refill,  // an instruction-cache refill starts
	output            stat_data_refill,   // a data-cache refill starts
	output            stat_writeback,     // a write-back starts
	output            stat_fetch_wait,    // the instruction cache waits on a refill
	output            stat_data_wait,     // the data cache waits on one
	output            stat_wb_wait,       // a write-back waits or runs
	output            stat_busy,          // a transfer of any kind runs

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

localparam [3:0] WINDOW = 4'b0011;  // DDR3 byte address 0x30000000 >> 28
localparam BEATS = 8;               // a 64-byte cache line in 64-bit words

typedef enum logic [2:0] {IDLE, SINGLE, BURST_WR, READ_REQ, READ_DATA, DMA_WR} state_t;
state_t state = IDLE;

reg        to_fetch;     // the read in flight is the instruction cache's
reg        to_dma;       // the read in flight is DMA's
reg [27:0] addr;
reg [63:0] single_data;  // a single write's, taken with its address
reg  [7:0] single_be;
reg  [2:0] beats;        // of the burst in flight, read or write

wire grant_wb    = state == IDLE && !wr_req && lsu_wr_cmd_valid;
wire grant_dma   = state == IDLE && !wr_req && !lsu_wr_cmd_valid && dma_req;
wire grant_lsu   = state == IDLE && !wr_req && !lsu_wr_cmd_valid && !dma_req && lsu_rd_cmd_valid;
wire grant_fetch = state == IDLE && !wr_req && !lsu_wr_cmd_valid && !dma_req && !lsu_rd_cmd_valid
                   && fetch_cmd_valid;

assign lsu_rd_cmd_ready = grant_lsu;
assign fetch_cmd_ready  = grant_fetch;
// Write-back beats are taken while the burst runs, one per accepted DDR3 beat
assign lsu_wr_cmd_ready = state == BURST_WR && !DDRAM_BUSY && !cpu_reset;
wire   wb_beat = state == BURST_WR && (lsu_wr_cmd_valid || cpu_reset);

assign DDRAM_ADDR     = {WINDOW, addr[27:3]};
assign DDRAM_BURSTCNT = state == SINGLE ? 8'd1 : 8'd8;
assign DDRAM_RD       = state == READ_REQ;
assign DDRAM_WE       = state == SINGLE || wb_beat || state == DMA_WR;
assign DDRAM_DIN      = state == SINGLE ? single_data : state == DMA_WR ? dma_wdata : lsu_wr_cmd_data;
assign DDRAM_BE       = state == SINGLE ? single_be
                      : state == DMA_WR ? 8'hFF
                      : cpu_reset ? 8'h00 : 8'hFF;

assign wr_done = state == SINGLE && !DDRAM_BUSY;

wire rd_beat = state == READ_DATA && DDRAM_DOUT_READY;
assign fetch_rsp_valid  = rd_beat && to_fetch;
assign lsu_rd_rsp_valid = rd_beat && !to_fetch && !to_dma;
assign fetch_rsp_data   = DDRAM_DOUT;
assign lsu_rd_rsp_data  = DDRAM_DOUT;

assign dma_beat   = beats;
assign dma_rvalid = rd_beat && to_dma;
assign dma_rdata  = DDRAM_DOUT;
assign dma_done   = (state == DMA_WR && !DDRAM_BUSY && beats == BEATS - 1)
                  || (rd_beat && to_dma && beats == BEATS - 1);

// A cache waits from its command until its last beat: the command is held
// until granted, and then the read is in flight
wire reading = state == READ_REQ || state == READ_DATA;
assign stat_fetch_refill = grant_fetch;
assign stat_data_refill  = grant_lsu;
assign stat_writeback    = grant_wb;
assign stat_fetch_wait   = fetch_cmd_valid || (reading && to_fetch);
assign stat_data_wait    = lsu_rd_cmd_valid || (reading && !to_fetch && !to_dma);
assign stat_wb_wait      = lsu_wr_cmd_valid || state == BURST_WR;
assign stat_busy         = state != IDLE;

always @(posedge clk) begin
	lsu_wr_rsp_valid <= 0;
	case (state)
		IDLE:
			if (wr_req) begin
				addr        <= wr_addr;
				single_data <= wr_data;
				single_be   <= wr_be;
				state       <= SINGLE;
			end else if (grant_wb) begin
				addr  <= lsu_wr_cmd_address[27:0];
				beats <= 0;
				state <= BURST_WR;
			end else if (grant_dma) begin
				addr     <= dma_addr;
				beats    <= 0;
				to_fetch <= 0;
				to_dma   <= 1;
				state    <= dma_write ? DMA_WR : READ_REQ;
			end else if (grant_lsu) begin
				addr     <= lsu_rd_cmd_address[27:0];
				to_fetch <= 0;
				to_dma   <= 0;
				state    <= READ_REQ;
			end else if (grant_fetch) begin
				addr     <= fetch_cmd_address[27:0];
				to_fetch <= 1;
				to_dma   <= 0;
				state    <= READ_REQ;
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
			if (!DDRAM_BUSY) begin
				beats <= 0;
				state <= READ_DATA;
			end
		READ_DATA:
			if (DDRAM_DOUT_READY) begin
				beats <= beats + 1'd1;
				if (beats == BEATS - 1) state <= IDLE;
			end
		default: state <= IDLE;
	endcase
end

endmodule
