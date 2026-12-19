// SPDX-License-Identifier: GPL-3.0-or-later
// Skink Max: a Sound Blaster 16, ao486's (rtl/sb16, BSD): its DSP and
// mixer (sound.v, sound_dsp.v) and the PC's two 8237 DMA controllers with
// their page registers (dma.v).
//
// The page is ISA port space 0x000-0xFFF, a byte a port, read and written
// a byte at a time:
//
//   0x000-0x00F  the 8-bit 8237 (channel 1 of 0-3)
//   0x080-0x08F  the page registers
//   0x0C0-0x0DF  the 16-bit 8237 (channel 5 of 4-7)
//   0x220-0x22F  the SB16: mixer at 0x224/0x225, DSP at 0x226-0x22F
//   0x220-0x223, 0x228-0x229, 0x388-0x38B
//                the OPL3 (skinkmax_opl3), the same chip as at its own
//                page: an SB16's FM is at the SB's ports and the AdLib's
//
// Other ports read 0xFF and ignore writes, as on ISA. The DSP's 8-bit DMA
// is channel 1, its 16-bit channel 5, and its interrupt the PLIC's source
// 10.
//
// The 8237s put out 24-bit addresses; the top byte is 0x9C, so they reach
// RAM at 0x9C000000-0x9CFFFFFF. Reads go through a buffer of one 64-byte
// line, fetched through the DMA arbiter (skinkmax_dma).
//
// There is no sound input: a recording runs, and stores nothing.
// The DSP's samples are taken, and brought to 48 kHz, by
// skinkmax_sb16_rate.

module skinkmax_sb16 #(parameter integer CLK_HZ = 70_000_000)
(
	input             clk,
	input             reset,

	input             sel,
	input             write,
	input      [11:0] offset,    // 8-aligned
	input      [63:0] wdata,
	input       [7:0] mask,
	output     [63:0] rdata,     // valid the cycle after sel
	output reg        rerror,
	output            irq,

	// The OPL3: this access is for its port of the same lane, and its
	// answer, as rdata's, the cycle after
	output            fm_sel,
	input      [63:0] fm_rdata,

	// To RAM, a client of skinkmax_dma
	output reg        dma_req = 0,
	output     [28:0] dma_addr,
	input       [2:0] dma_beat,
	input             dma_rvalid,
	input      [63:0] dma_rdata,
	input             dma_done,

	// The mixer's volumes, applied in skinkmax_soc
	output      [4:0] vol_master_l, vol_master_r,
	output      [4:0] vol_voice_l,  vol_voice_r,
	output      [4:0] vol_midi_l,   vol_midi_r,
	output      [4:0] vol_line_l,   vol_line_r,
	output            vol_line_en_l, vol_line_en_r,
	output     [15:0] left,
	output     [15:0] right
);

// ---- The port: one byte of the 8 ----

wire       one_byte = mask == 8'h01 || mask == 8'h02 || mask == 8'h04 || mask == 8'h08
                   || mask == 8'h10 || mask == 8'h20 || mask == 8'h40 || mask == 8'h80;
wire [2:0] lane = mask[1] ? 3'd1 : mask[2] ? 3'd2 : mask[3] ? 3'd3 : mask[4] ? 3'd4
                : mask[5] ? 3'd5 : mask[6] ? 3'd6 : mask[7] ? 3'd7 : 3'd0;
wire [11:0] port = {offset[11:3], lane};
wire  [7:0] wbyte = wdata[8*lane +: 8];

wire go    = sel && one_byte;
wire io_rd = go && !write;
wire io_wr = go && write;

wire sb_cs     = port[11:4] == 8'h22;
wire slave_cs  = port[11:4] == 8'h00;
wire page_cs   = port[11:4] == 8'h08;
wire master_cs = port[11:5] == 7'h06;     // 0xC0-0xDF
wire fm_cs     = port[11:2] == 10'h088    // 0x220-0x223
              || port[11:1] == 11'h114    // 0x228-0x229
              || port[11:2] == 10'h0E2;   // 0x388-0x38B

assign fm_sel = go && fm_cs;

always @(posedge clk) rerror <= sel && !one_byte;

// ---- The SB16 ----

wire        dma_req8, dma_req16, dma_ack8, dma_ack16;
wire  [7:0] dma_rd8;
wire [15:0] dma_rd16;
wire  [7:0] sb_readdata;
wire        irq_5_en, irq_7_en, irq_10_en;

wire [15:0] dsp_l, dsp_r, dsp_rate;
wire        dsp_next;

sound sb
(
	.clk(clk),
	.rst_n(!reset),
	.irq(irq),
	.irq_5_en(irq_5_en),
	.irq_7_en(irq_7_en),
	.irq_10_en(irq_10_en),
	.address(port[3:0]),
	.read(io_rd),
	.readdata(sb_readdata),
	.write(io_wr),
	.writedata(wbyte),
	.sb_cs(sb_cs),
	.vol_master_l(vol_master_l), .vol_master_r(vol_master_r),
	.vol_voice_l(vol_voice_l),   .vol_voice_r(vol_voice_r),
	.vol_midi_l(vol_midi_l),     .vol_midi_r(vol_midi_r),
	.vol_line_l(vol_line_l),     .vol_line_r(vol_line_r),
	.vol_line_en_l(vol_line_en_l), .vol_line_en_r(vol_line_en_r),
	.dma_req8(dma_req8),
	.dma_req16(dma_req16),
	.dma_ack(dma_ack8 | dma_ack16),
	.dma_readdata(dma_req16 ? dma_rd16 : {8'd0, dma_rd8}),
	.sample_sb_l(dsp_l),
	.sample_sb_r(dsp_r),
	.sample_rate(dsp_rate),
	.ce_smp(dsp_next)
);

skinkmax_sb16_rate #(.CLK_HZ(CLK_HZ)) to_48k
(
	.clk(clk),
	.reset(reset),
	.rate(dsp_rate),
	.next(dsp_next),
	.in_l(dsp_l),
	.in_r(dsp_r),
	.left(left),
	.right(right)
);

// ---- The 8237s ----

wire [23:0] mem_address;
wire        mem_16bit, mem_read;
reg         mem_rvalid;
reg  [15:0] mem_rdata;
wire  [7:0] dma_readdata;

dma dmac
(
	.clk(clk),
	.rst_n(!reset),
	.io_address(port[4:0]),
	.io_read(io_rd),
	.io_readdata(dma_readdata),
	.io_write(io_wr),
	.io_writedata(wbyte),
	.io_master_cs(master_cs),
	.io_slave_cs(slave_cs),
	.io_page_cs(page_cs),
	.mem_address(mem_address),
	.mem_16bit(mem_16bit),
	.mem_waitrequest(1'b0),
	.mem_read(mem_read),
	.mem_readdatavalid(mem_rvalid),
	.mem_readdata(mem_rdata),
	.dma_0_req(1'b0), .dma_0_ack(), .dma_0_tc(), .dma_0_readdata(),
	.dma_1_req(dma_req8), .dma_1_ack(dma_ack8), .dma_1_tc(), .dma_1_readdata(dma_rd8),
	.dma_2_req(1'b0), .dma_2_ack(), .dma_2_tc(), .dma_2_readdata(),
	.dma_3_req(1'b0), .dma_3_ack(), .dma_3_tc(), .dma_3_readdata(),
	.dma_5_req(dma_req16), .dma_5_ack(dma_ack16), .dma_5_tc(), .dma_5_readdata(dma_rd16),
	.dma_6_req(1'b0), .dma_6_ack(), .dma_6_tc(), .dma_6_readdata(),
	.dma_7_req(1'b0), .dma_7_ack(), .dma_7_tc(), .dma_7_readdata()
);

// ---- The line buffer between the 8237s and RAM ----

reg  [63:0] line [8];
reg  [17:0] line_tag;      // mem_address[23:6]
reg         line_ok = 0;
reg         fetching = 0;
reg         waiting = 0;   // a read is owed its data
reg         stale = 0;     // the line being fetched isn't to be kept

wire hit = line_ok && line_tag == mem_address[23:6];
// The 8237s raise mem_read for a cycle, then hold the address until
// mem_rvalid
assign dma_addr = {5'h1C, line_tag, 6'd0};   // 0x9C000000 up, as the DDR3 port's offset

wire [63:0] word = line[mem_address[5:3]];

always @(posedge clk) begin
	mem_rvalid <= 0;
	if (mem_read) waiting <= 1;
	if (waiting && hit) begin
		waiting    <= 0;
		mem_rvalid <= 1;
		mem_rdata  <= word[8*mem_address[2:0] +: 16];
	end
	if (waiting && !hit && !fetching) begin
		fetching <= 1;
		dma_req  <= 1;
		line_ok  <= 0;
		line_tag <= mem_address[23:6];
	end
	if (dma_rvalid) line[dma_beat] <= dma_rdata;
	if (dma_done && fetching) begin
		fetching <= 0;
		dma_req  <= 0;
		line_ok  <= !stale;
		stale    <= 0;
	end
	// A reprogrammed 8237 may point at new data. A line asked for is
	// always taken to its end, through a reset too, as skinkmax_dma needs
	if (reset || io_wr && (slave_cs || master_cs || page_cs)) begin
		line_ok <= 0;
		if (fetching && !dma_done) stale <= 1;
	end
	if (reset) waiting <= 0;
end

// ---- Reads ----

reg [1:0] rd_who;   // 0 nothing, 1 the SB, 2 the 8237s, 3 the OPL3
always @(posedge clk)
	rd_who <= !io_rd ? 2'd0 : fm_cs ? 2'd3 : sb_cs ? 2'd1 : (slave_cs || master_cs || page_cs) ? 2'd2 : 2'd0;
wire [7:0] rbyte = rd_who == 2'd1 ? sb_readdata : rd_who == 2'd2 ? dma_readdata : 8'hFF;
assign rdata = rd_who == 2'd3 ? fm_rdata : {8{rbyte}};

endmodule
