// SPDX-License-Identifier: GPL-3.0-or-later
// Skink Max: the Gravis Ultrasound, its GF1 chip as nukeykt's gf1.v (from the
// GF1's die, by way of MiSTer's ao486; rtl/gus/README.md). 32 voices playing
// samples from the card's own memory, 1 MB, here the last megabyte of the
// SDRAM (0x67F0_0000 to the CPU), through a cache. Its samples are summed
// with the sound's (skinkmax_soc).
//
// The card's I/O ports are bytes of the page, read and written one at a
// time, as an ISA card has them at 0x240 and 0x340:
//
//   +0x00..+0x0F  0x240..0x24F: +0x0 the mixer control (bit 3 lets the
//                 chip's IRQ out), +0x6 the IRQ status, +0x8..+0xA the
//                 AdLib timers, +0xC, +0xE
//   +0x10..+0x1F  0x340..0x34F: +0x12 the voice, +0x13 the register,
//                 +0x14 and +0x15 its data (16 bits, or 8 in +0x15),
//                 +0x17 the card's memory (peek and poke at the address
//                 in registers 0x43 and 0x44)
//
// Every other access answers an error. Each goes to the chip as an ISA
// cycle does: its strobe for three cycles and as long as the chip holds
// WAIT, the bus held meanwhile (busy), and a read answered at its end
// (rwait). The chip's DMA isn't connected: its memory is loaded through
// the poke port. Its IRQ is the PLIC's source 9.
//
// THE CHIP'S CLOCK, 9.8784 MHz (19.7568 MHz / 2, 448 x 44.1 kHz), is made
// from clk as ao486's gus.v makes it, a step owed whenever clk's count
// passes one. Each memory access it starts (one in each round of 16 half
// cycles, 0.81 us, and the CPU's peeks and pokes) stops it, a step on, until
// it's answered; the steps owed meanwhile, up to 63, are made up
// afterwards, a step every other cycle, so it keeps its rate on average.
//
// THE MEMORY. The chip reads its memory in every round, whatever it's
// doing: each voice's sample, and the next for its interpolation, playing
// or not; on the card that cost nothing, its memory being its own. Here
// it's the SDRAM, which the scanout and the CPU's framebuffer writes need,
// so:
//   - its reads go through a cache of 512 lines of 16 bytes (8 KB), direct
//     mapped: a voice playing forwards fetches a line once in 16 of its
//     8-bit samples or 8 of its 16-bit ones, and a voice standing still
//     fetches nothing, so neither does the chip held in reset or with its
//     voices stopped. A read that finds its line also fetches the next,
//     unless it's there, so a voice playing forwards seldom waits
//   - its writes (pokes) go to the SDRAM a word at a time and empty their
//     line in the cache. Anything written to the memory some other way, as
//     the CPU can at 0x67F0_0000, is seen once the chip is started again
//     (0x4C's bit 0 set): starting it empties the cache.
// The chip's memory addresses are the card's DRAM wiring (gf1.v, dram_addr):
// the address a program gives with bit 17 moved to bit 8, which is how its
// 16-bit samples find their bytes. They're turned back into the program's
// address here, so the memory at 0x67F0_0000 holds the card's bytes in the
// order a program puts them, and 16-bit samples in order share a line.
// A line comes from the SDRAM as a run of 8 words (skinkmax_sdram), one
// request at a time; the SDRAM serves the GUS first.
module skinkmax_gus #(parameter [27:0] CLK_HZ = 28'd70_000_000)
(
	input             clk,       // clk_sys
	input             clk_mem,
	input             reset,
	input             sel,
	input             write,
	input      [11:0] offset,    // 8-aligned
	input      [63:0] wdata,
	input       [7:0] mask,
	output reg [63:0] rdata = 0,
	output reg        rerror = 0,
	output            busy,      // the bus mustn't take an access now
	output            rwait,     // a read's rdata isn't ready yet
	output            irq,
	output     [15:0] left,
	output     [15:0] right,
	// The card's memory: skinkmax_sdram's GUS port, clk_mem's
	output            mem_valid,
	output reg        mem_write = 0,
	output reg [25:0] mem_addr = 0,
	output reg [15:0] mem_wdata = 0,
	output reg  [1:0] mem_mask = 0,
	input             mem_take,
	input             mem_rvalid,
	input      [15:0] mem_rdata
);
// ---- The bus ----
// The port an access is for: a single byte of the first 32
wire       one_byte = mask == 8'h01 || mask == 8'h02 || mask == 8'h04 || mask == 8'h08 ||
                      mask == 8'h10 || mask == 8'h20 || mask == 8'h40 || mask == 8'h80;
wire [2:0] lane     = mask[1] ? 3'd1 : mask[2] ? 3'd2 : mask[3] ? 3'd3 : mask[4] ? 3'd4
                    : mask[5] ? 3'd5 : mask[6] ? 3'd6 : mask[7] ? 3'd7 : 3'd0;
wire [3:0] port     = {offset[3], lane};
wire       high     = offset[4];         // 0x34x
wire       port_ok  = offset[11:5] == 0 && one_byte;
// ao486's decode of the chip's ports, and the mixer control's
wire       is_gf1   = high ? port <= 4'h5 || port == 4'h7
                           : port == 4'h6 || port == 4'h8 || port == 4'h9 || port == 4'hA ||
                             port == 4'hC || port == 4'hE;
wire       is_mix   = !high && port == 4'h0;

// An ISA cycle: the strobe for three cycles, then until WAIT lets go
reg        cycle = 0, cyc_write = 0, cyc_high = 0;
reg  [3:0] cyc_port = 0;
reg  [7:0] cyc_byte = 0;
reg  [1:0] strobe = 0;      // cycles of strobe left after this one
reg  [2:0] cyc_lane = 0;
wire       gf1_wait;
wire [7:0] gf1_data;
assign busy  = cycle;
assign rwait = cycle && !cyc_write;
reg        irq_on = 0;      // the mixer control's bit 3
always @(posedge clk) begin
	rerror <= 0;
	if (sel) begin
		rerror <= !port_ok || (!is_gf1 && !is_mix);
		rdata  <= {8{8'hFF}};
		if (port_ok && is_mix && write) irq_on <= wdata[8 * lane + 3];
		if (port_ok && is_gf1) begin
			cycle     <= 1;
			cyc_write <= write;
			cyc_high  <= high;
			cyc_port  <= port;
			cyc_lane  <= lane;
			cyc_byte  <= wdata[8 * lane +: 8];
			strobe    <= 2'd2;
		end
	end else if (cycle) begin
		if (strobe != 0) strobe <= strobe - 1'd1;
		else if (!gf1_wait) begin
			cycle <= 0;
			if (!cyc_write) rdata <= {8{gf1_data}};
		end
	end
	if (reset) begin
		cycle  <= 0;
		irq_on <= 0;
	end
end
wire strobing = cycle && strobe != 0 || sel && port_ok && is_gf1;

// ---- The chip's clock ----
localparam [24:0] GF1_CLOCK_RATE = 25'd9_878_400;
reg         clk_gf1 = 0;
reg         stepped = 0;    // stepped last cycle: a step lasts two or more
reg  [27:0] acc = 0;
reg   [5:0] owed = 0;
wire        stall;
wire [27:0] acc_inc = acc + {GF1_CLOCK_RATE, 1'b0};
wire        due  = acc_inc >= CLK_HZ;
wire        step = owed != 0 && !stall && !stepped;
always @(posedge clk) begin
	acc     <= due ? acc_inc - CLK_HZ : acc_inc;
	owed    <= owed + (due && owed != 6'd63) - step;
	stepped <= step;
	if (step) clk_gf1 <= ~clk_gf1;
end

// ---- The card's memory ----
wire        dram_access, dram_we, dram_word, dram_refresh, gf1_run;
wire [19:0] dram_addr;
// The card's address: dram_addr with its wiring undone (gf1.v's dram_addr
// puts address bits 16..8 at 17..9 and bit 17 at 8)
wire [19:0] card_addr = {dram_addr[19:18], dram_addr[8], dram_addr[17:9], dram_addr[7:0]};
wire [15:0] dram_out;
reg  [15:0] dram_in = 0;
reg         served = 0;     // the access under way is answered
reg         acc_step = 0;   // the chip has stepped since it began
// An access lasts two of the chip's half cycles and holds its clock in the
// second: in the first, the phase before (clk_sel[2] or [9]) is still on,
// and a peek or poke the CPU made while [9] was held would be taken as done
// before it's been made
assign stall = dram_access && !served && acc_step;

// The cache: a line's 16 bytes and its tag, {valid, address 19..13}, read
// an edge after their index is set (c_ra), written at c_wa
localparam LINES = 512;
reg [127:0] c_data [0:LINES-1];
reg   [7:0] c_tag  [0:LINES-1];
initial for (int i = 0; i < LINES; i++) c_tag[i] = 0;
reg   [8:0] c_ra = 0, c_wa = 0;
reg [127:0] c_q = 0, c_wdata = 0;
reg   [7:0] c_qtag = 0, c_wtag = 0;
reg         c_we = 0, c_wtag_only = 0;
always @(posedge clk) begin
	c_q    <= c_data[c_ra];
	c_qtag <= c_tag[c_ra];
	if (c_we) begin
		if (!c_wtag_only) c_data[c_wa] <= c_wdata;
		c_tag[c_wa] <= c_wtag;
	end
end

// The request to the SDRAM: one at a time, a line read or a word written,
// its fields held till it's answered; a toggle into clk_mem, and one back
reg         ch_busy = 0;    // asked, not yet answered
reg  [15:0] f_line = 0;     // the line being fetched: address 19..4
reg         req_t = 0;
wire        ack_t_s;
reg         ack_seen = 0;
wire        req_t_m;        // clk_mem's: req_t, took_t, ack_t, line_m
reg         took_t = 0;
reg         ack_t = 0;
reg   [2:0] nwords = 0;
reg [127:0] line_m = 0;

// What the cache is doing
typedef enum logic [2:0] {IDLE, READ, LOOK, FETCH, NEXT_READ, NEXT_LOOK, FLUSH} cstate_t;
cstate_t    cs = IDLE;
reg  [19:0] a_addr = 0;     // the access's
reg  [15:0] next_line = 0;  // the line after it, to fetch ahead
reg         run_d = 0;
reg         flush_owed = 1; // the cache is to be emptied
reg         looked = 0;     // looked again for a line come in
wire [15:0] a_line = a_addr[19:4];
wire        hit = c_qtag == {1'b1, a_line[15:9]};

always @(posedge clk) begin
	c_we        <= 0;
	c_wtag_only <= 0;
	if (!dram_access) acc_step <= 0;
	else if (step) acc_step <= 1;
	if (!dram_access) served <= 0;
	run_d <= gf1_run;
	if (gf1_run && !run_d) flush_owed <= 1;

	// A line come back goes into the cache
	if (ack_t_s != ack_seen) begin
		ack_seen <= ack_t_s;
		ch_busy  <= 0;
		if (!mem_write) begin
			c_we    <= 1;
			c_wa    <= f_line[8:0];
			c_wdata <= line_m;
			c_wtag  <= {1'b1, f_line[15:9]};
		end
	end

	case (cs)
		IDLE:
			if (flush_owed && !ch_busy) begin
				flush_owed <= 0;
				c_wa       <= 0;
				cs         <= FLUSH;
			end else if (dram_access && !served && !flush_owed) begin
				a_addr <= card_addr;
				if (dram_we) begin
					// A poke: to the SDRAM, and its line out of the cache
					if (!ch_busy && !c_we) begin
						ch_busy     <= 1;
						req_t       <= ~req_t;
						mem_write   <= 1;
						mem_addr    <= {7'h7F, card_addr[19:1]};
						mem_wdata   <= dram_out;
						mem_mask    <= dram_word ? 2'b11 : card_addr[0] ? 2'b10 : 2'b01;
						c_we        <= 1;
						c_wtag_only <= 1;
						c_wa        <= card_addr[12:4];
						c_wtag      <= 0;
						served      <= 1;
					end
				end else if (!c_we) begin
					c_ra   <= card_addr[12:4];
					looked <= 0;
					cs     <= READ;
				end
			end
		READ:
			cs <= LOOK;   // c_q and c_qtag are a_addr's line's this edge
		LOOK:
			if (hit) begin
				dram_in   <= c_q[16 * a_addr[3:1] +: 16];
				served    <= 1;
				next_line <= a_line + 1'd1;
				c_ra      <= a_line[8:0] + 1'd1;
				cs        <= NEXT_READ;
			end else
				cs <= FETCH;
		FETCH:
			// When nothing's in flight and the cache is written: if the
			// last line fetched was this one (fetched ahead, or just now
			// for it), look again, once; otherwise fetch it
			if (!ch_busy && !c_we) begin
				if (f_line == a_line && !looked) begin
					looked <= 1;
					c_ra   <= a_line[8:0];
					cs     <= READ;
				end else begin
					looked    <= 0;
					ch_busy   <= 1;
					req_t     <= ~req_t;
					mem_write <= 0;
					mem_addr  <= {7'h7F, a_line, 3'd0};
					f_line    <= a_line;
				end
			end
		NEXT_READ:
			cs <= NEXT_LOOK;
		NEXT_LOOK: begin
			// The next line, unless it's there or the SDRAM is busy for us
			if (c_qtag != {1'b1, next_line[15:9]} && !ch_busy && !c_we) begin
				ch_busy   <= 1;
				req_t     <= ~req_t;
				mem_write <= 0;
				mem_addr  <= {7'h7F, next_line, 3'd0};
				f_line    <= next_line;
			end
			cs <= IDLE;
		end
		FLUSH: begin
			c_we        <= 1;
			c_wtag_only <= 1;
			c_wtag      <= 0;
			if (c_we) c_wa <= c_wa + 1'd1;
			if (c_we && c_wa == 9'(LINES - 1)) begin
				c_we <= 0;
				cs   <= IDLE;
			end
		end
		default: cs <= IDLE;
	endcase
end

// The SDRAM's side: a request while the toggles differ; a write answered as
// it's taken, a read when its eighth word is in
skinkmax_sync req_sync (.clk(clk_mem), .d(req_t), .q(req_t_m));
assign mem_valid = req_t_m != took_t;
always @(posedge clk_mem) begin
	if (mem_take) begin
		took_t <= ~took_t;
		nwords <= 0;
		if (mem_write) ack_t <= ~ack_t;
	end
	if (mem_rvalid) begin
		line_m <= {mem_rdata, line_m[127:16]};
		nwords <= nwords + 1'd1;
		if (nwords == 3'd7) ack_t <= ~ack_t;
	end
end
skinkmax_sync ack_sync (.clk(clk), .d(ack_t), .q(ack_t_s));

// ---- The chip ----
wire irq1, irq2, drq;
wire [15:0] dma_writedata;
gf1 gf1
(
	.MCLK(clk),
	.CLK(clk_gf1),
	.IOW(strobing && (sel ? write : cyc_write)),
	.IOR(strobing && !(sel ? write : cyc_write)),
	.CS1(sel ? port_ok && is_gf1 : cycle),
	.CS2(1'b0),
	.ADDRESS(sel ? port : cyc_port),
	.DATA_i(sel ? wdata[8 * lane +: 8] : cyc_byte),
	.DATA_o(gf1_data),
	.dma_readdata(16'd0),
	.dma_writedata(dma_writedata),
	.DACK1(1'b0),
	.DRQ1(drq),
	.IRQ1(irq1),
	.IRQ2(irq2),
	.DMA_TC(1'b0),
	.RESET(reset),
	.WAIT(gf1_wait),
	.RUN(gf1_run),
	.DRAM_DATA_i(dram_in),
	.DRAM_DATA_o(dram_out),
	.dram_we(dram_we),
	.dram_access(dram_access),
	.dram_word(dram_word),
	.dram_addr(dram_addr),
	.dram_refresh(dram_refresh),
	.audio_l(left),
	.audio_r(right)
);
assign irq = irq_on && (irq1 || irq2);
endmodule
