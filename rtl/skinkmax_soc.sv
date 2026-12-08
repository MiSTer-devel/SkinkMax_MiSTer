// Skink Max: the CPU and everything it reaches.
//
// Bring-up step 1 (docs/skink-max.md): VexiiRiscv, the DDR3 as RAM at
// 0x80000000, the CLINT, and the log. There's no boot ROM yet: MiSTer's
// loader sends the program (boot1.rom, or the OSD's "Load program") into
// the bottom of RAM, and the CPU starts there once it's in. Until a program
// has arrived the CPU is held in reset.

module skinkmax_soc
#(
	parameter [63:0] CLK_HZ = 64'd70_000_000
)
(
	input             clk,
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
	output            DDRAM_WE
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

// The CPU runs only with a program in and the loader quiet
reg [3:0] cpu_reset_hold = '1;
always @(posedge clk) begin
	if (reset || !loaded || ioctl_download || ld_req) cpu_reset_hold <= '1;
	else if (cpu_reset_hold != 0) cpu_reset_hold <= cpu_reset_hold - 1'd1;
end
wire cpu_reset = cpu_reset_hold != 0;
assign running = !cpu_reset;

// ---- The CPU ----

wire        fetch_cmd_valid, fetch_cmd_ready, fetch_rsp_valid;
wire [31:0] fetch_cmd_address;
wire [63:0] fetch_rsp_data;
wire        lsu_rd_cmd_valid, lsu_rd_cmd_ready, lsu_rd_rsp_valid;
wire [31:0] lsu_rd_cmd_address;
wire [63:0] lsu_rd_rsp_data;
wire        lsu_wr_cmd_valid, lsu_wr_cmd_ready, lsu_wr_cmd_last, lsu_wr_rsp_valid;
wire [31:0] lsu_wr_cmd_address;
wire [63:0] lsu_wr_cmd_data;
wire        io_cmd_valid, io_cmd_ready, io_cmd_write, io_rsp_valid, io_rsp_error;
wire [31:0] io_cmd_address;
wire [63:0] io_cmd_data, io_rsp_data;
wire  [7:0] io_cmd_mask;
wire [63:0] mtime;
wire        m_timer, m_software;

VexiiRiscv cpu
(
	.clk(clk),
	.reset(cpu_reset),

	.FetchL1Plugin_logic_bus_cmd_valid(fetch_cmd_valid),
	.FetchL1Plugin_logic_bus_cmd_ready(fetch_cmd_ready),
	.FetchL1Plugin_logic_bus_cmd_payload_address(fetch_cmd_address),
	.FetchL1Plugin_logic_bus_cmd_payload_io(),
	.FetchL1Plugin_logic_bus_rsp_valid(fetch_rsp_valid),
	.FetchL1Plugin_logic_bus_rsp_ready(),
	.FetchL1Plugin_logic_bus_rsp_payload_data(fetch_rsp_data),
	.FetchL1Plugin_logic_bus_rsp_payload_error(1'b0),

	.LsuL1Plugin_logic_bus_read_cmd_valid(lsu_rd_cmd_valid),
	.LsuL1Plugin_logic_bus_read_cmd_ready(lsu_rd_cmd_ready),
	.LsuL1Plugin_logic_bus_read_cmd_payload_address(lsu_rd_cmd_address),
	.LsuL1Plugin_logic_bus_read_rsp_valid(lsu_rd_rsp_valid),
	.LsuL1Plugin_logic_bus_read_rsp_ready(),
	.LsuL1Plugin_logic_bus_read_rsp_payload_data(lsu_rd_rsp_data),
	.LsuL1Plugin_logic_bus_read_rsp_payload_error(1'b0),
	.LsuL1Plugin_logic_bus_write_cmd_valid(lsu_wr_cmd_valid),
	.LsuL1Plugin_logic_bus_write_cmd_ready(lsu_wr_cmd_ready),
	.LsuL1Plugin_logic_bus_write_cmd_payload_last(lsu_wr_cmd_last),
	.LsuL1Plugin_logic_bus_write_cmd_payload_fragment_address(lsu_wr_cmd_address),
	.LsuL1Plugin_logic_bus_write_cmd_payload_fragment_data(lsu_wr_cmd_data),
	.LsuL1Plugin_logic_bus_write_rsp_valid(lsu_wr_rsp_valid),
	.LsuL1Plugin_logic_bus_write_rsp_payload_error(1'b0),

	.PrivilegedPlugin_logic_rdtime(mtime),
	.PrivilegedPlugin_logic_harts_0_int_m_timer(m_timer),
	.PrivilegedPlugin_logic_harts_0_int_m_software(m_software),
	.PrivilegedPlugin_logic_harts_0_int_m_external(1'b0),
	.PrivilegedPlugin_logic_harts_0_int_s_external(1'b0),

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
wire [27:0] log_addr;
wire [63:0] log_data;
wire  [7:0] log_be;

skinkmax_io #(.TIMEBASE_HZ(CLK_HZ)) io
(
	.clk(clk),
	.reset(cpu_reset),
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
	.log_req(log_req),
	.log_addr(log_addr),
	.log_data(log_data),
	.log_be(log_be),
	.log_done(log_done)
);

// ---- The DDR3 ----

// Single writes: the loader and the log share one port. Whoever takes it
// keeps it until its write is in (the loader first if both ask).
reg  wr_busy = 0;
reg  use_ld = 0;
wire wr_done;
always @(posedge clk) begin
	if (!wr_busy && (ld_req || log_req)) begin
		wr_busy <= 1;
		use_ld  <= ld_req;
	end
	if (wr_done) wr_busy <= 0;
end
assign ld_done  = wr_done && use_ld;
assign log_done = wr_done && !use_ld;

skinkmax_ddr ddr
(
	.clk(clk),
	.cpu_reset(cpu_reset),
	.wr_req(wr_busy),
	.wr_addr(use_ld ? {1'b0, ld_addr[26:3], 3'b000} : log_addr),
	.wr_data(use_ld ? ld_data : log_data),
	.wr_be(use_ld ? ld_be : log_be),
	.wr_done(wr_done),
	.fetch_cmd_valid(fetch_cmd_valid),
	.fetch_cmd_ready(fetch_cmd_ready),
	.fetch_cmd_address(fetch_cmd_address),
	.fetch_rsp_valid(fetch_rsp_valid),
	.fetch_rsp_data(fetch_rsp_data),
	.lsu_rd_cmd_valid(lsu_rd_cmd_valid),
	.lsu_rd_cmd_ready(lsu_rd_cmd_ready),
	.lsu_rd_cmd_address(lsu_rd_cmd_address),
	.lsu_rd_rsp_valid(lsu_rd_rsp_valid),
	.lsu_rd_rsp_data(lsu_rd_rsp_data),
	.lsu_wr_cmd_valid(lsu_wr_cmd_valid),
	.lsu_wr_cmd_ready(lsu_wr_cmd_ready),
	.lsu_wr_cmd_last(lsu_wr_cmd_last),
	.lsu_wr_cmd_address(lsu_wr_cmd_address),
	.lsu_wr_cmd_data(lsu_wr_cmd_data),
	.lsu_wr_rsp_valid(lsu_wr_rsp_valid),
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

endmodule
