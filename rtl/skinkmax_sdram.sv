// SPDX-License-Identifier: GPL-3.0-or-later
// Skink Max: the SDRAM board, video memory (the memory map in
// https://bleach86.github.io/skinkmax-os/reference/machine/).
// Three users: the framebuffer's scanout, reading runs of words; the CPU's
// uncached accesses at 0x6000_0000 (skinkmax_io), a read of one 64-bit word
// or a write of the words its write-combining buffer gathered, one to all 8
// of a 64-byte line, each byte under its own mask; and the GUS (skinkmax_gus): its sample memory, read 8 words (16 bytes, a line of
// its cache) at a time and written a word at a time.
//
// THE CHIPS. MiSTer's boards, any of the three sizes:
//   128 MB  two of Alliance's AS4C32M16SB (-7), each 32M x 16: 4 banks of
//           8192 rows of 1024 columns. The board has one chip select,
//           inverted on its way to the second chip, so nCS is an address
//           bit: low talks to the first chip, high to the second
//    64 MB  one of the same chip
//    32 MB  one AS4C16M16SA, 16M x 16: the same, but 512 columns
// The board also ties
// each chip's DQM pins to A12 and A11 (DQMH, DQML), so those two address bits
// are the byte mask on a READ or WRITE, and must be low two edges before a
// read's word comes out. The FPGA's DQML/DQMH pins carry the same.
//
// A 16-bit word's address, 26 bits: {chip, column bit 9, row (13), bank (2),
// column bits 8-0}. Consecutive 1K pages go round the banks. The two bits a
// smaller board hasn't are at the top, so the first 32 MB is the same
// memory on every board, and the first 64 MB on the two larger: nothing
// needs to know the board's size.
//
// The GUS's megabyte is the last of the 128 to the CPU (0x67F0_0000), which
// a smaller board hasn't, so it changes places with the last of the first
// 32 (`place` below). All that's used is then in the first 32 MB: the
// picture, from the bottom up, in 31 of them, and the GUS's memory.
//
// TIMING. The datasheet's (Rev 1.2, March 2020) Table 16, -7 grade, the
// numbers Skink 2's controller uses (Skink2_MiSTer, rtl/ext_ram_sdram.sv):
// tRCD 21 ns, tRP 21, tRAS 42, tRC 63, tWR 14, tRFC 63, tMRD 14, 8192
// refreshes in 64 ms. CAS latency 3, burst length 1, single-location writes:
// a run is a READ or WRITE command every edge, each its own column.
// Each is rounded up to whole edges of this clock (TCK_PS).
//
// The chip's clock is this clock inverted (SkinkMax.sv), so the chip takes
// each command half an edge after we drive it. A READ driven at edge k has
// its word out tAC (5.4 ns) after the chip's edge 2.5 edges on, held tOH
// (2.5 ns) after the next: at 116.67 MHz, 26.8 to 32.5 ns plus the board's
// delays out and back. Edge k+4, 34.3 ns, is in that window for delays of
// 1.8 to 7.4 ns; SkinkMax.sdc has Quartus check it (CAP below). This is the
// window Skink 2 uses on the same board at 120 MHz.
//
// THE PINS' REGISTERS are in the I/O cells, far from the logic, so each
// pin's next value is worked out an edge ahead (nx_*): everything below
// reaches the pins an edge after it's decided, CAP counting from the pins.
//
// EACH ACCESS opens its row, reads or writes its words, and closes the row
// with an auto precharge. Nothing overlaps: the next ACTIVATE waits until
// the row is closed and precharged (tRC, tRAS + tRP, tWR + tRP), so any bank
// of either chip is ready for it. In order of priority, when one ends:
//   1. a refresh, when one's owed: both chips, one edge apart
//   2. the GUS's line or word: its chip may be waiting for it
//   3. the scanout's run (up to 64 words, within a row), or the CPU's access
//      (within a 64-byte line, which never crosses a row), taking turns when
//      both wait
// A run of 64 words takes 70 edges, a CPU read 10, a CPU write 11 for one
// 64-bit word and 39 for all 8, a GUS line 14.
//
// There's no reset: the chips are set up once, after the 200 us the
// datasheet asks for from power-up.

module skinkmax_sdram
#(
	parameter integer TCK_PS = 8571,   // this clock's period
	parameter integer CAP    = 4       // edges from a READ to taking its word
)
(
	input             clk,

	// The scanout: a run of words within one row (512 words)
	input             fb_valid,
	input      [25:0] fb_addr,      // the first 16-bit word
	input       [6:0] fb_len,       // 1 to 64 words
	output reg        fb_take = 0,  // the run is under way (a pulse)
	output reg        fb_dvalid = 0,
	output reg [15:0] fb_data = 0,

	// The CPU: the head of its FIFO, popped as it starts
	input             cpu_valid,
	input             cpu_write,
	input      [23:0] cpu_addr,     // the first 64-bit word
	input       [2:0] cpu_words,    // a write's 64-bit words, less one
	input     [511:0] cpu_wdata,    // a write's words, the first in [63:0]
	input      [63:0] cpu_mask,     // their bytes to write, the first's in [7:0]
	output reg        cpu_pop = 0,
	output reg        rsp_push = 0, // a read's word
	output reg [63:0] rsp_data = 0,
	// The GUS: a line read or a word written, held till taken
	input             gus_valid,
	input             gus_write,
	input      [25:0] gus_addr,     // a 16-bit word; a read's, 8-aligned
	input      [15:0] gus_wdata,
	input       [1:0] gus_mask,     // {high byte, low byte}
	output reg        gus_take = 0, // a pulse
	output reg        gus_rvalid = 0, // a read's 8 words, in order
	output reg [15:0] gus_rdata = 0,

	// The pins. SkinkMax.sv makes DQ's tristate and the chip's clock.
	output reg        sd_cs_n = 0,
	output reg        sd_ras_n = 1,
	output reg        sd_cas_n = 1,
	output reg        sd_we_n = 1,
	output reg  [1:0] sd_ba = 0,
	output reg [12:0] sd_a = 0,
	output reg  [1:0] sd_dqm = 0,   // {DQMH, DQML}: the same as A12, A11
	output reg [15:0] sd_dq_o = 0,
	output reg        sd_dq_oe = 0,
	input      [15:0] sd_dq_i
);

// The pins' next values, worked out the edge before they go: the pins'
// registers are in the I/O cells, too far from the logic for one edge
reg        nx_cs_n = 0, nx_ras_n = 1, nx_cas_n = 1, nx_we_n = 1;
reg  [1:0] nx_ba = 0;
reg [12:0] nx_a = 0;
reg  [1:0] nx_dqm = 0;
reg [15:0] nx_dq_o = 0;
reg        nx_dq_oe = 0;

function automatic integer edges(input integer ns);
	edges = (ns * 1000 + TCK_PS - 1) / TCK_PS;
endfunction

localparam integer T_RCD = edges(21);
localparam integer T_RP  = edges(21);
localparam integer T_RAS = edges(42);
localparam integer T_RC  = edges(63);
localparam integer T_WR  = edges(14);
localparam integer T_RFC = edges(63);
localparam integer T_MRD = edges(14);
// 200 us of clock before the first command, and a refresh owed every
// 7.8 us (64 ms / 8192) less a little
localparam integer POWERUP = (200_000_000 + TCK_PS - 1) / TCK_PS + 100;
localparam integer REFI    = 7_800_000 / TCK_PS - 20;

// {RAS#, CAS#, WE#}
localparam [2:0] C_NOP = 3'b111, C_ACT = 3'b011, C_READ = 3'b101, C_WRITE = 3'b100,
                 C_PRE = 3'b010, C_REF = 3'b001, C_MRS = 3'b000;
// Burst length 1, sequential, CAS latency 3, single-location writes
localparam [12:0] MODE = 13'b000_1_00_011_0_000;

function automatic integer max2(input integer a, input integer b);
	max2 = a > b ? a : b;
endfunction

// When the next access may start, counted from this one's ACTIVATE. A run
// of n READs ends at L = T_RCD + n - 1, the last auto-precharged: its
// precharge starts on the next edge (and not before tRAS), and the bank's
// ready tRP later. Two edges after L the next ACTIVATE's A12/A11 (DQM) can't
// mask its last word, and the chip has let go of the bus before the next
// WRITE. A run of WRITEs waits tWR before its precharge.
localparam integer END_READ_MIN  = max2(T_RC, T_RAS + T_RP);
localparam integer END_READ_ADD  = T_RCD + max2(T_RP, 1);   // plus the run's words
localparam integer END_CPU_READ  = max2(END_READ_MIN, END_READ_ADD + 4);
localparam integer END_GUS_READ  = max2(END_READ_MIN, END_READ_ADD + 8);
localparam integer END_GUS_WRITE = max2(T_RC, max2(T_RCD + T_WR, T_RAS) + T_RP);
localparam integer END_REF       = 1 + T_RFC;
// A write of w 64-bit words, 4w 16-bit WRITEs
function automatic [6:0] end_cpu_write(input [2:0] less1);
	case (less1)
		default: end_cpu_write = 7'(max2(T_RC, max2(T_RCD + 31 + T_WR, T_RAS) + T_RP));
		3'd0: end_cpu_write = 7'(max2(T_RC, max2(T_RCD + 3 + T_WR, T_RAS) + T_RP));
		3'd1: end_cpu_write = 7'(max2(T_RC, max2(T_RCD + 7 + T_WR, T_RAS) + T_RP));
		3'd2: end_cpu_write = 7'(max2(T_RC, max2(T_RCD + 11 + T_WR, T_RAS) + T_RP));
		3'd3: end_cpu_write = 7'(max2(T_RC, max2(T_RCD + 15 + T_WR, T_RAS) + T_RP));
		3'd4: end_cpu_write = 7'(max2(T_RC, max2(T_RCD + 19 + T_WR, T_RAS) + T_RP));
		3'd5: end_cpu_write = 7'(max2(T_RC, max2(T_RCD + 23 + T_WR, T_RAS) + T_RP));
		3'd6: end_cpu_write = 7'(max2(T_RC, max2(T_RCD + 27 + T_WR, T_RAS) + T_RP));
	endcase
endfunction

// ---- Setting the chips up ----
localparam integer I_PRE  = POWERUP;
localparam integer I_MRS  = I_PRE + 1 + T_RP;
localparam integer I_REF1 = I_MRS + 1 + T_MRD;
localparam integer I_REF2 = I_REF1 + 1 + T_RFC;
localparam integer I_DONE = I_REF2 + 1 + T_RFC;

reg [15:0] icnt = 0;
reg        ready = 0;

// ---- Refresh ----
reg [9:0] rcnt = 0;
reg [3:0] owed = 0;

// ---- The access under way ----
localparam [2:0] OP_NONE = 3'd0, OP_REF = 3'd1, OP_FB = 3'd2, OP_CPU = 3'd3, OP_GUS = 3'd4;
reg  [2:0] op = OP_NONE;
reg  [6:0] remain = 0;     // edges till the next may start, less one
reg        ref2 = 0;       // the second chip's REFRESH is next
reg  [1:0] rw_wait = 0;    // edges till the first READ or WRITE
reg  [6:0] rw_left = 0;    // READs or WRITEs still to go
reg        wr = 0;
reg  [9:0] col = 0;        // the next READ's or WRITE's column
reg [511:0] wdata = 0;     // shifted out a word at a time
reg  [63:0] wmask = 0;     // and its bytes' mask, two bits a word
reg        cpu_last = 0;   // the CPU had the last turn

// The scheduling decision, at an edge with nothing under way
wire idle   = ready && op == OP_NONE;
wire do_ref = idle && owed != 0;
wire do_gus = idle && !do_ref && gus_valid;
wire do_fb  = idle && !do_ref && !do_gus && fb_valid && (cpu_last || !cpu_valid);
wire do_cpu = idle && !do_ref && !do_gus && !do_fb && cpu_valid;

// Megabytes 31 and 127 change places (above): 7'h1F and 7'h7F differ in the
// top two bits alone
function automatic [25:0] place(input [25:0] a);
	place = {a[25:24] ^ {2{&a[23:19] && a[25] == a[24]}}, a[23:0]};
endfunction
wire [25:0] new_addr = do_gus ? place(gus_addr) : do_fb ? place(fb_addr) : place({cpu_addr, 2'b00});
initial if (T_RCD < 2 || T_RCD > 4) $error("skinkmax_sdram: tRCD of %0d edges", T_RCD);
wire  [6:0] new_len    = do_gus ? (gus_write ? 7'd1 : 7'd8) : do_fb ? fb_len : cpu_write ? {2'b00, cpu_words, 2'b11} + 7'd1 : 7'd4;
wire  [6:0] fb_end_raw = 7'(END_READ_ADD) + fb_len;
wire  [6:0] fb_end     = fb_end_raw > 7'(END_READ_MIN) ? fb_end_raw : 7'(END_READ_MIN);

// A READ or WRITE this edge, and the run's last
wire        in_rw = (op == OP_FB || op == OP_CPU || op == OP_GUS) && rw_wait == 0 && rw_left != 0;
wire        last  = rw_left == 7'd1;

// Read data: which READs are coming back, CAP edges after they reach the
// pins (CAP + 1 after they're worked out), and a word's way to its user:
// the pins' input registers, then dq_f, then fb_data or rsp_data. fb_data
// and rsp_data sit by their users, across the chip, too far for one hop at
// this clock, so dq_f is a stop on the way
reg  [CAP+2:0] rv = 0, rfb = 0, rgus = 0;
reg   [15:0] dq_r = 0;     // in the pins' input registers
reg   [15:0] dq_f = 0;     // dq_r, an edge later, in the fabric
reg    [1:0] rwords = 0;

always @(posedge clk) begin
	// ---- Defaults: a NOP, the byte mask clear, the bus let go ----
	nx_ras_n <= 1; nx_cas_n <= 1; nx_we_n <= 1;
	nx_a     <= 0;
	nx_dqm   <= 0;
	nx_dq_oe <= 0;
	fb_take  <= 0;
	cpu_pop  <= 0;
	gus_take <= 0;

	// ---- Setting up ----
	if (!ready) begin
		icnt <= icnt + 1'd1;
		case (icnt)
			16'(I_PRE), 16'(I_PRE + 1): begin
				{nx_ras_n, nx_cas_n, nx_we_n} <= C_PRE;
				nx_a[10] <= 1;                                  // all banks
			end
			16'(I_MRS), 16'(I_MRS + 1): begin
				{nx_ras_n, nx_cas_n, nx_we_n} <= C_MRS;
				nx_a  <= MODE;
				nx_ba <= 0;
			end
			16'(I_REF1), 16'(I_REF1 + 1), 16'(I_REF2), 16'(I_REF2 + 1):
				{nx_ras_n, nx_cas_n, nx_we_n} <= C_REF;
			16'(I_DONE): ready <= 1;
			default: ;
		endcase
		// Each command twice: the first chip, then the second
		nx_cs_n <= icnt == 16'(I_PRE + 1) || icnt == 16'(I_MRS + 1) ||
		           icnt == 16'(I_REF1 + 1) || icnt == 16'(I_REF2 + 1);
	end

	// ---- Refresh owed ----
	if (ready) begin
		rcnt <= rcnt == 10'(REFI - 1) ? 10'd0 : rcnt + 1'd1;
		if (rcnt == 10'(REFI - 1) && !do_ref && owed != 4'd15) owed <= owed + 1'd1;
		else if (do_ref && rcnt != 10'(REFI - 1)) owed <= owed - 1'd1;
	end

	// ---- Starting an access ----
	// remain counts down to the edge before the next may start: an access
	// that ends at edge e from its ACTIVATE (e >= 2) starts at e - 2
	if (do_ref) begin
		op      <= OP_REF;
		remain  <= 7'(END_REF - 2);
		ref2    <= 1;
		{nx_ras_n, nx_cas_n, nx_we_n} <= C_REF;
		nx_cs_n <= 0;
	end
	if (do_gus || do_fb || do_cpu) begin
		op       <= do_gus ? OP_GUS : do_fb ? OP_FB : OP_CPU;
		remain   <= (do_gus ? (gus_write ? 7'(END_GUS_WRITE) : 7'(END_GUS_READ))
		           : do_fb ? fb_end : cpu_write ? end_cpu_write(cpu_words) : 7'(END_CPU_READ)) - 7'd2;
		rw_wait  <= 2'(T_RCD - 1);
		rw_left  <= new_len;
		wr       <= do_gus ? gus_write : do_cpu && cpu_write;
		col      <= {new_addr[24], new_addr[8:0]};
		wdata    <= do_gus ? {496'd0, gus_wdata} : cpu_wdata;
		wmask    <= do_gus ? {62'd0, gus_mask} : cpu_mask;
		if (!do_gus) cpu_last <= do_cpu;
		fb_take  <= do_fb;
		cpu_pop  <= do_cpu;
		gus_take <= do_gus;
		{nx_ras_n, nx_cas_n, nx_we_n} <= C_ACT;
		nx_cs_n  <= new_addr[25];
		nx_ba    <= new_addr[10:9];
		nx_a     <= new_addr[23:11];
	end

	// ---- The access under way ----
	if (op != OP_NONE) begin
		remain <= remain - 1'd1;
		if (remain == 0) op <= OP_NONE;
		if (ref2) begin
			{nx_ras_n, nx_cas_n, nx_we_n} <= C_REF;
			nx_cs_n <= 1;
			ref2    <= 0;
		end
		if (rw_wait != 0) rw_wait <= rw_wait - 1'd1;
		if (in_rw) begin
			{nx_ras_n, nx_cas_n, nx_we_n} <= wr ? C_WRITE : C_READ;
			nx_a[9:0] <= col;
			nx_a[10]  <= last;                                  // auto precharge
			col[8:0]  <= col[8:0] + 1'd1;
			rw_left   <= rw_left - 1'd1;
			if (wr) begin
				nx_a[12:11] <= ~wmask[1:0];
				nx_dqm      <= ~wmask[1:0];
				nx_dq_o     <= wdata[15:0];
				nx_dq_oe    <= 1;
				wdata       <= wdata >> 16;
				wmask       <= wmask >> 2;
			end
		end
	end

	// ---- The pins ----
	{sd_cs_n, sd_ras_n, sd_cas_n, sd_we_n} <= {nx_cs_n, nx_ras_n, nx_cas_n, nx_we_n};
	sd_ba    <= nx_ba;
	sd_a     <= nx_a;
	sd_dqm   <= nx_dqm;
	sd_dq_o  <= nx_dq_o;
	sd_dq_oe <= nx_dq_oe;

	// ---- Words read, CAP edges after their READs reach the pins ----
	dq_r <= sd_dq_i;
	dq_f <= dq_r;
	rv   <= {rv[CAP+1:0], in_rw && !wr};
	rfb  <= {rfb[CAP+1:0], op == OP_FB};
	rgus <= {rgus[CAP+1:0], op == OP_GUS};
	fb_dvalid  <= rv[CAP+2] && rfb[CAP+2];
	fb_data    <= dq_f;
	gus_rvalid <= rv[CAP+2] && rgus[CAP+2];
	gus_rdata  <= dq_f;
	rsp_push   <= 0;
	if (rv[CAP+2] && !rfb[CAP+2] && !rgus[CAP+2]) begin
		rsp_data <= {dq_f, rsp_data[63:16]};
		rwords   <= rwords + 1'd1;
		rsp_push <= rwords == 2'd3;
	end
end

endmodule
