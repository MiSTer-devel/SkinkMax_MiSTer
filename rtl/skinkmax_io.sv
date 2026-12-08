// Skink Max: the CPU's uncached accesses (VexiiRiscv's LsuPlugin bus).
//
//   0x0200_0000  the CLINT (skinkmax_clint)
//   0x1000_0000  the log (write a byte)                    bring-up only
//   0x1000_0008  the timebase: mtime's rate in Hz (read)   bring-up only
//
// The log: each byte written goes into a strip at the top of the DDR3
// window, where the ARM side can read it while the core runs (see
// tools/readlog.sh). At window offset 0x0FFF_0000 is the header, the count
// of bytes logged (64-bit); the bytes follow from 0x0FFF_0008. The log holds
// 64K less the header; bytes past that are dropped. It's bring-up
// scaffolding, so step 1 can show results before there's a screen.
//
// The bus carries one access at a time, answered the cycle after it's taken.
// Data sits in its byte lanes of the 64-bit word, as the mask shows.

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
	output reg        rsp_valid,
	output reg [63:0] rsp_data,
	output reg        rsp_error,

	output     [63:0] mtime,
	output            m_timer,
	output            m_software,

	// The log's writes into the DDR3 (see skinkmax_ddr)
	output reg        log_req,
	output reg [27:0] log_addr,
	output reg [63:0] log_data,
	output reg  [7:0] log_be,
	input             log_done
);

localparam [27:0] LOG_HEADER = 28'hFFF_0000;
localparam [27:0] LOG_BYTES  = 28'hFFF_0008;
localparam [15:0] LOG_MAX    = 16'hFFF8;

// Decoded by 64-bit word; the mask picks the bytes within it
wire is_clint = cmd_address[31:16] == 16'h0200;
wire is_log   = cmd_address[31:3] == 29'h0200_0000;   // 0x1000_0000
wire is_tb    = cmd_address[31:3] == 29'h0200_0001;   // 0x1000_0008

// The log takes a byte only when its last one is in the DDR3
typedef enum logic [1:0] {L_IDLE, L_BYTE, L_HEADER} log_state_t;
log_state_t lstate;
reg [15:0] count;

assign cmd_ready = !(is_log && cmd_write && lstate != L_IDLE);
wire take = cmd_valid && cmd_ready;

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

// The answer, a cycle after the access is taken
reg was_clint;
reg [63:0] other_rdata;
reg other_error;
always @(posedge clk) begin
	rsp_valid   <= take && !reset;
	was_clint   <= is_clint;
	other_rdata <= is_tb ? TIMEBASE_HZ : 64'd0;
	other_error <= !(is_clint || is_log || is_tb) || (is_tb && cmd_write);
end
always @* begin
	rsp_data  = was_clint ? clint_rdata : other_rdata;
	rsp_error = was_clint ? clint_rerror : other_error;
end

`ifdef SKINKMAX_TRACE_IO
// Simulation only (sim/run.sh with TRACE_IO=1): every access taken
always @(posedge clk)
	if (take && !reset)
		$display("io %s %08x data %016x mask %02x", cmd_write ? "W" : "R", cmd_address, cmd_data, cmd_mask);
`endif

// The log
wire [27:0] byte_addr = LOG_BYTES + count;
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
