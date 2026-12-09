// Skink Max: the SPI controller for the card in the I/O board's slot, with
// the registers of SiFive's SPI ("sifive,spi0", the FE310-G000 manual's
// chapter on the SPI interface), so Linux's spi-sifive driver runs it and
// mmc_spi runs the card over it. One chip select; single-bit frames of 8
// bits, MSB or LSB first; eight-entry FIFOs each way.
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
//   +0x74 ip       the same, read-only; irq is ie & ip
//
// Differences from SiFive's, none of which the driver sees: the delays are
// one half SCK period each (chip select to first edge, last edge to release,
// release to the next select); and MISO is read through two flip-flops at
// the end of the half period that holds the sampling edge, so the card's
// output delay and the board's both fit inside a half period. That's why a
// half period is at least two clocks.
//
// The frame's settings (divider, mode, format) are taken as it starts, so
// writing them mid-frame changes only the frames after.

module skinkmax_spi
(
	input             clk,
	input             reset,

	input             sel,
	input             write,
	input       [6:0] offset,    // 8-aligned
	input      [63:0] wdata,
	input       [7:0] mask,
	output reg [63:0] rdata,     // valid the cycle after sel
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
assign irq = |(ie & ip);

// Which halves of the word the access means
wire lo = mask[0];
wire hi = mask[4];
wire push = sel && write && offset == 7'h48 && lo && !tx_full;
wire pop  = sel && !write && offset == 7'h48 && hi && !rx_empty;

// ---- The shifter ----
typedef enum logic [2:0] {S_IDLE, S_SETUP, S_BITS, S_HOLD, S_RELEASE, S_GAP} state_t;
state_t state;
reg        cs_on;          // the chip select asserted
reg [12:0] tick;           // clocks left in this half period
reg [12:0] half;           // the frame's half period, in clocks
reg  [3:0] h;              // which half period of the frame, 0-15
reg  [7:0] sh;             // out, then in
reg        f_pha, f_pol, f_endian, f_dir;
reg  [1:0] miso_s;

assign cs_n = cs_on ? !csdef : csdef;

wire [12:0] half_of_div = (div == 0) ? 13'd2 : {1'b0, div} + 13'd1;
wire [7:0]  head = txq[tx_rd];

// MSB- or LSB-first: the bit that goes out next (from sh before it shifts),
// and sh with the bit in shifted into it
wire out_bit = f_endian ? sh[1] : sh[6];
wire [7:0] shifted = f_endian ? {miso_s[1], sh[7:1]} : {sh[6:0], miso_s[1]};

always @(posedge clk) begin
	miso_s <= {miso_s[0], miso};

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
	end else begin
		// The registers
		if (sel && write) case (offset)
			7'h00: begin
				if (lo) div <= wdata[11:0];
				if (hi) {pol, pha} <= wdata[33:32];
			end
			7'h10: if (hi) csdef <= wdata[32];
			7'h18: if (lo) csmode <= wdata[1:0];
			7'h28: begin
				if (lo) delay0 <= wdata[31:0] & 32'h00FF_00FF;
				if (hi) delay1 <= wdata[63:32] & 32'h00FF_00FF;
			end
			7'h40: if (lo) {len, dir, endian, proto} <= {wdata[19:16], wdata[3:0]};
			7'h50: begin
				if (lo) txmark <= wdata[2:0];
				if (hi) rxmark <= wdata[34:32];
			end
			7'h70: if (lo) ie <= wdata[1:0];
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
				end else if (tx_n != 0) begin
					half     <= half_of_div;
					f_pha    <= pha;
					f_pol    <= pol;
					f_endian <= endian;
					f_dir    <= dir;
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
					tx_rd <= tx_rd + 1'd1;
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
				// A full receive FIFO keeps what it has; the byte is lost
				if (!f_dir && rx_n != 8) begin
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
		tx_n <= tx_n + (push ? 1'd1 : 1'd0) - ((tick == 0 && state == S_BITS && h == 0) ? 1'd1 : 1'd0);
		rx_n <= rx_n + ((tick == 0 && state == S_HOLD && !f_dir && rx_n != 8) ? 1'd1 : 1'd0) - (pop ? 1'd1 : 1'd0);
	end

	// The answer
	rerror <= 0;
	rdata  <= 0;
	case (offset)
		7'h00: rdata <= {30'd0, pol, pha, 20'd0, div};
		7'h10: rdata <= {31'd0, csdef, 32'd0};
		7'h18: rdata <= {62'd0, csmode};
		7'h28: rdata <= {delay1, delay0};
		7'h40: rdata <= {44'd0, len, 12'd0, dir, endian, proto};
		7'h48: rdata <= {rx_empty, 23'd0, rx_empty ? 8'd0 : rxq[rx_rd], tx_full, 31'd0};
		7'h50: rdata <= {29'd0, rxmark, 29'd0, txmark};
		7'h60: rdata <= 64'd0;
		7'h70: rdata <= {30'd0, ip, 30'd0, ie};
		default: rerror <= sel;
	endcase
end

endmodule
