// SPDX-License-Identifier: GPL-3.0-or-later
// Skink Max: the serial port to the MiSTer's ARM side, its ttyS1, for PPP.
// From Skink 2's UART (Skink2_MiSTer rtl/x16_serial_card.sv, a TL16C550C),
// its interrupts, their order and the character timeout kept, with:
//
//   - the registers of Synopsys's DesignWare APB UART, 32-bit and 4 bytes
//     apart, so Linux's 8250_dw drives it with no driver of ours. Linux reads
//     CPR (below) for the FIFOs' size and auto flow control;
//   - FIFOs of 1 KB each way, in block RAM;
//   - the ARM side's rates: its UART runs from 100 MHz (UART_HZ), so a
//     divisor d is 100 MHz / (16 d) baud, 3.125 Mbaud at 2. The bit time,
//     16 d periods of UART_HZ, is counted in fractions of a clock, so it's
//     exact on average with any CLK_HZ, a clock off at most;
//   - real CTS, and auto flow control (MCR bit 5, as TI's 16C750 and
//     DesignWare's): with it, a character isn't started while CTS is off,
//     and RTS is off while the receiver's FIFO is at its trigger or above;
//   - loopback through the bit timing, as the 16550's: the transmitter's
//     line goes into the receiver, and the pins idle;
//   - per character errors (parity, framing, break) kept in the FIFO with
//     it, so LSR shows those of the character at the top, as the 16550's,
//     and LSR bit 7 (RFE) one anywhere in the FIFO.
//
// The registers (offset: read / write), reg-shift 2:
//
//   0x00 RBR, the oldest character, taken / THR, a character to send
//        (with LCR bit 7: DLL, the divisor's low byte)
//   0x04 IER (with LCR bit 7: DLH, the divisor's high byte)
//   0x08 IIR / FCR
//   0x0C LCR     0x10 MCR     0x14 LSR     0x18 MSR     0x1C SCR
//   0x7C USR: [0] busy, [1] the transmit FIFO isn't full, [2] it's empty,
//        [3] the receive FIFO isn't empty, [4] it's full
//   0x80 TFL, 0x84 RFL: the FIFOs' levels
//   0xF4 CPR, the component parameters, below
//   everything else reads 0, writes ignored. DLF (0xC0) reads 0, so Linux
//   uses whole divisors, as the ARM side does. UCV and CTR read 0: this
//   isn't Synopsys's design, only its registers.
//
// Not here: the busy-detect interrupt (LCR is always writable), DesignWare's
// programmable THRE mode, IrDA, RS-485, DMA. The divisor's 0 acts as 1.
//
// The pins are the HPS's, active low: CTS and DSR in, RTS and DTR out. In
// the registers they're active high, as the 16550's.

module skinkmax_uart
#(
	parameter CLK_HZ  = 70_000_000,
	parameter UART_HZ = 100_000_000,
	parameter DEPTH   = 1024           // each FIFO, a power of 2, 16 to 2048
)
(
	input             clk,
	input             reset,

	input             sel,
	input             write,
	input       [7:0] offset,    // 8-aligned
	input      [63:0] wdata,
	input       [7:0] mask,
	output     [63:0] rdata,     // valid the cycle after sel
	output reg        rerror,
	output            irq,

	input             uart_rxd,
	input             uart_cts_n,
	input             uart_dsr_n,
	output            uart_txd,
	output            uart_rts_n,
	output            uart_dtr_n
);

localparam AW = $clog2(DEPTH);

// CPR: 32-bit APB (1:0 = 2), auto flow control (4), FIFO status registers
// (10), FIFO_MODE (23:16) the depth / 16
localparam [31:0] CPR = {8'd0, 8'(DEPTH / 16), 5'd0, 1'b1, 5'd0, 1'b1, 2'd0, 2'd2};

// ---- The bit time, in units of 1 / (CLK_HZ * UART_HZ / G) s ----
//
// A clock is CLK_STEP units and a period of UART_HZ is UART_STEP, so a bit
// is 16 d UART_STEP units, and each clock adds CLK_STEP to a count.
// Euclid's, in a loop of fixed length (Quartus wants one): 64 steps is
// plenty for numbers under 2^32
function automatic longint gcd(input longint a, input longint b);
	longint t;
	for (int i = 0; i < 64; i++)
		if (b != 0) begin
			t = a % b;
			a = b;
			b = t;
		end
	return a;
endfunction
localparam longint G = gcd(CLK_HZ, UART_HZ);
localparam longint CLK_STEP = UART_HZ / G;    // 10 at 70 and 100 MHz
localparam longint UART_STEP = CLK_HZ / G;    // 7
localparam BW = $clog2(16 * 65536 * UART_STEP + CLK_STEP) + 1;
localparam TW = BW + 7;   // the timeout, 4 characters of up to 12 bits

// ---- The registers ----

reg  [7:0] ier, lcr, mcr, scr;
reg  [7:0] fcr;           // as written: [0] the FIFOs on, [7:6] the trigger
reg [15:0] divisor;

wire dlab     = lcr[7];
wire fifo_en  = fcr[0];
wire loopback = mcr[4];
wire afe      = mcr[5];

wire [3:0] data_bits = 4'd5 + {2'b00, lcr[1:0]};
wire       parity_en = lcr[3];

reg [BW-1:0] bit_units;      // a bit, 16 d UART_STEP
reg [TW-1:0] timeout_units;  // 4 characters
wire [3:0] frame_bits = 4'd1 + data_bits + {3'd0, parity_en} + (lcr[2] ? 4'd2 : 4'd1);
always @(posedge clk) begin
	bit_units     <= BW'((divisor == 0 ? 16'd1 : divisor) * 16 * UART_STEP);
	timeout_units <= bit_units * {frame_bits, 2'b00};
end

// ---- The FIFOs ----
//
// Block RAM, read a clock after its address: tx_q and rx_q are the words
// at the pointers as they were a clock before. The receiver's word is a
// character and its errors: [7:0] data, [8] parity, [9] framing, [10] break.

reg [7:0]    tx_mem [DEPTH];
reg [10:0]   rx_mem [DEPTH];
reg [7:0]    tx_q;
reg [10:0]   rx_q;
reg [AW-1:0] tx_wr, tx_rd, rx_wr, rx_rd;
reg [AW:0]   tx_count, rx_count;

wire [AW:0] room = fifo_en ? (AW+1)'(DEPTH) : (AW+1)'(1);
wire tx_full = tx_count >= room;
wire rx_full = rx_count >= room;

// The receiver's trigger, DesignWare's FCR[7:6]: 1 character, a quarter,
// half, 2 less than full
wire [AW:0] rx_trigger = !fifo_en ? (AW+1)'(1)
                       : fcr[7:6] == 2'd0 ? (AW+1)'(1)
                       : fcr[7:6] == 2'd1 ? (AW+1)'(DEPTH / 4)
                       : fcr[7:6] == 2'd2 ? (AW+1)'(DEPTH / 2)
                       : (AW+1)'(DEPTH - 2);

// ---- The pins ----

reg  rx_meta = 1, rx_sync = 1, rx_prev = 1;
reg  cts_meta = 1, cts_s = 1, dsr_meta = 1, dsr_s = 1;
reg  tx_line;
wire tx_out_line = lcr[6] ? 1'b0 : tx_line;   // LCR bit 6: break

wire cts = loopback ? mcr[1] : !cts_s;
wire dsr = loopback ? mcr[0] : !dsr_s;
wire ri  = loopback ? mcr[2] : 1'b0;
wire dcd = loopback ? mcr[3] : 1'b1;          // no pin: always on

assign uart_txd   = loopback ? 1'b1 : tx_out_line;
assign uart_rts_n = loopback ? 1'b1 : !(mcr[1] && !(afe && rx_count >= rx_trigger));
assign uart_dtr_n = loopback ? 1'b1 : !mcr[0];
wire   rx_line    = loopback ? tx_out_line : rx_sync;

// ---- The transmitter ----

reg          tx_busy;
reg          tx_q_ok;       // tx_q is the character at tx_rd
reg [BW-1:0] tx_acc, tx_bit;
reg    [3:0] tx_left;       // bits still to go, this one included
reg   [11:0] tx_shift;      // the frame, its next bit in [1]
reg          tx_half;       // the last stop bit is a half (1.5 stop bits)

// LCR bit 4, even: the data and the parity bit have an even number of 1s
// (TL16C550C's data sheet, LCR); stick (bit 5): the bit is fixed, 0 with
// even, 1 with odd. Skink 2's had even and odd the wrong way round.
function automatic bit parity_of(input [7:0] d, input [3:0] n, input even, input stick);
	bit p = 0;
	for (int i = 0; i < 8; i++) if (i < n) p ^= d[i];
	return stick ? !even : even ? p : !p;
endfunction

// The frame, its first bit (start, 0) in [0], then the data, the parity
// and stop bits (the 1s above)
function automatic [11:0] frame_of(input [7:0] d, input [3:0] n, input pen, input p);
	logic [11:0] f = '1;
	f[0] = 0;
	for (int i = 0; i < 8; i++) if (i < n) f[i + 1] = d[i];
	if (pen) f[n + 1] = p;
	return f;
endfunction

// ---- The receiver ----

reg          rx_busy;
reg [BW-1:0] rx_acc, rx_bit;
reg    [3:0] rx_idx;        // 0 the start bit, then data, parity, stop
reg    [7:0] rx_shift;
reg          rx_par_err, rx_any1;
reg    [3:0] rx_bits;
reg          rx_par_en, rx_even, rx_stick;
reg [TW-1:0] rx_idle;       // since a character came in or went out
reg          lsr_oe;
// LSR bit 7, RFE (DesignWare's name; TL16C550C's data sheet, LSR7): set
// when a character with an error goes into the FIFO; an LSR read ends it
// if no error's left in the FIFO but the top character's, which that read
// shows. rx_err_count counts the characters with errors in the FIFO.
reg          lsr_rfe;
reg [AW:0]   rx_err_count;
reg          popped;        // last clock's read took the top character
reg    [3:0] msr_delta;
reg          cts_was, dsr_was, ri_was, dcd_was;
reg          thre_pending;

// ---- The interrupts, as Skink 2's: TL16C550C's table 5, the most
// pressing first ----

reg  rx_q_ok;               // rx_q is the character at rx_rd
wire rx_top_err = rx_count != 0 && rx_q_ok && rx_q[10:8] != 0;
wire int_rls  = ier[2] && (lsr_oe || rx_top_err);
wire int_rda  = ier[0] && rx_count >= rx_trigger;
wire int_cti  = ier[0] && fifo_en && rx_count != 0 && rx_idle >= timeout_units;
wire int_thre = ier[1] && thre_pending;
wire int_ms   = ier[3] && msr_delta != 0;
wire [3:0] iir_id = int_rls ? 4'h6 : int_rda ? 4'h4 : int_cti ? 4'hC
                  : int_thre ? 4'h2 : int_ms ? 4'h0 : 4'h1;
assign irq = !iir_id[0];

// ---- The bus ----

wire lo = mask[3:0] != 0;   // the register at the word's +0
wire hi = mask[7:4] != 0;   // the one at +4
wire rd = sel && !write;
wire wr = sel && write;

wire pop      = rd && lo && offset == 8'h00 && !dlab && rx_count != 0;
wire fcr_wr   = wr && lo && offset == 8'h08;
// FCR: bit 1 empties the receiver's FIFO, 2 the transmitter's; turning
// the FIFOs on or off empties both
wire rx_clear = fcr_wr && (wdata[1] || wdata[0] != fcr[0]);
wire tx_clear = fcr_wr && (wdata[2] || wdata[0] != fcr[0]);

wire [7:0] msr = {dcd, ri, dsr, cts, msr_delta};
wire       temt = !tx_busy && tx_count == 0;
wire [7:0] lsr_now = {fifo_en && lsr_rfe, temt, tx_count == 0, 3'b000, lsr_oe, rx_count != 0};

// A read's answer, the cycle after: RBR and LSR's error bits come from rx_q
// then, the character at the top as the read found it
reg [63:0] rq;
reg        rq_rbr, rq_lsr, rq_lsr_any;
assign rdata = {rq[63:32] | (rq_lsr ? {27'd0, rx_q[10:8], 2'b00} : 32'd0),
                rq_rbr ? {24'd0, rx_q[7:0]} : rq[31:0]};

always @(posedge clk) begin
	reg [31:0] r_lo, r_hi;
	reg tx_in, tx_take, rx_push;
	reg [10:0] rx_word;
	reg [BW-1:0] tx_next, tx_thr, tx_carry, rx_next;
	reg tx_ready, tx_start;

	rerror <= 0;
	tx_in   = 0;
	tx_take = 0;
	rx_push = 0;
	rx_word = 0;

	// The pins, onto clk
	rx_meta  <= uart_rxd;
	rx_sync  <= rx_meta;
	cts_meta <= uart_cts_n;
	cts_s    <= cts_meta;
	dsr_meta <= uart_dsr_n;
	dsr_s    <= dsr_meta;
	rx_prev  <= rx_line;

	// The FIFOs' words
	tx_q    <= tx_mem[tx_rd];
	rx_q    <= rx_mem[rx_rd];

	// ---- Reads ----
	// The clock after a read, rx_q is the character it found at the top:
	// one taken off counts no more; an LSR read ends RFE if the only
	// error left was there
	if (popped && rx_q[10:8] != 0) rx_err_count <= rx_err_count - 1'd1;
	if (rq_lsr_any && rx_err_count == (rq_lsr && rx_q[10:8] != 0 ? 1 : 0)) lsr_rfe <= 0;
	popped <= pop;

	rq_rbr <= 0;
	rq_lsr <= 0;
	rq_lsr_any <= 0;
	if (rd) begin
		r_lo = 0;
		r_hi = 0;
		case (offset)
			8'h00: begin
				r_lo = dlab ? {24'd0, divisor[7:0]} : 32'd0;
				r_hi = {24'd0, dlab ? divisor[15:8] : ier};
				rq_rbr <= lo && !dlab && rx_count != 0;
			end
			8'h08: begin
				r_lo = {24'd0, fifo_en ? 2'b11 : 2'b00, 2'b00, iir_id};
				r_hi = {24'd0, lcr};
			end
			8'h10: begin
				r_lo = {24'd0, mcr};
				r_hi = {24'd0, lsr_now};
				rq_lsr <= rx_count != 0;
				rq_lsr_any <= hi;
			end
			8'h18: begin
				r_lo = {24'd0, msr};
				r_hi = {24'd0, scr};
			end
			8'h78: r_hi = {27'd0, rx_full, rx_count != 0, tx_count == 0, !tx_full,
			               tx_busy || rx_busy || tx_count != 0};
			8'h80: begin
				r_lo = 32'(tx_count);
				r_hi = 32'(rx_count);
			end
			8'hF0: r_hi = CPR;
			default: ;
		endcase
		rq <= {r_hi, r_lo};

		if (pop) begin
			rx_rd <= rx_rd + 1'd1;
			rx_idle <= 0;
		end
		// IIR read saying the transmitter's empty ends that interrupt
		if (lo && offset == 8'h08 && iir_id == 4'h2) thre_pending <= 0;
		if (hi && offset == 8'h10) lsr_oe <= 0;
		if (lo && offset == 8'h18) msr_delta <= 0;
	end

	// ---- Writes ----
	if (wr) begin
		case (offset)
			8'h00: begin
				if (lo) begin
					if (dlab) divisor[7:0] <= wdata[7:0];
					else if (!tx_full) begin
						tx_mem[tx_wr] <= wdata[7:0];
						tx_wr <= tx_wr + 1'd1;
						tx_in = 1;
					end
				end
				if (hi) begin
					if (dlab) divisor[15:8] <= wdata[39:32];
					else begin
						// ETBEI set with the FIFO empty: the interrupt at once
						if (wdata[33] && !ier[1] && tx_count == 0) thre_pending <= 1;
						ier <= {4'd0, wdata[35:32]};
					end
				end
			end
			8'h08: begin
				if (lo) fcr <= {wdata[7:6], 5'd0, wdata[0]};
				if (hi) lcr <= wdata[39:32];
			end
			8'h10: if (lo) mcr <= {2'd0, wdata[5:0]};
			8'h18: if (hi) scr <= wdata[39:32];
			default: ;
		endcase
	end

	// ---- The transmitter ----
	// A character starts when the line's idle, or on the last stop bit's
	// end with the fraction of a clock carried, so a stream runs at the
	// rate exactly. Not while auto flow control has CTS off.
	tx_ready = tx_q_ok && tx_count != 0 && !(afe && !cts) && !tx_clear;
	tx_next  = tx_acc + BW'(CLK_STEP);
	tx_thr   = tx_left == 1 && tx_half ? tx_bit >> 1 : tx_bit;
	tx_start = 0;
	if (!tx_busy) begin
		tx_start = tx_ready;
		tx_carry = 0;
	end else if (tx_next >= tx_thr) begin
		tx_carry = tx_next - tx_thr;
		if (tx_left == 1) begin
			tx_start = tx_ready;
			if (!tx_ready) begin
				tx_busy <= 0;
				tx_line <= 1;
			end
		end else begin
			tx_acc   <= tx_carry;
			tx_shift <= {1'b1, tx_shift[11:1]};
			tx_left  <= tx_left - 1'd1;
			tx_line  <= tx_shift[1];
		end
	end else
		tx_acc <= tx_next;
	if (tx_start) begin
		tx_shift <= frame_of(tx_q, data_bits, parity_en, parity_of(tx_q, data_bits, lcr[4], lcr[5]));
		tx_left  <= frame_bits;
		tx_half  <= lcr[2] && lcr[1:0] == 2'd0;
		tx_bit   <= bit_units;
		tx_acc   <= tx_carry;
		tx_line  <= 0;
		tx_busy  <= 1;
		tx_rd    <= tx_rd + 1'd1;
		tx_take  = 1;
	end

	// ---- The receiver ----
	rx_next = rx_acc + BW'(CLK_STEP);
	if (!rx_busy) begin
		// A start bit's edge: the first sample half a bit on, its middle.
		// The edge is seen 2 clocks after the pin's (rx_meta, rx_sync), or
		// 1 in loopback (rx_prev), counted as gone already.
		if (rx_prev && !rx_line) begin
			rx_busy    <= 1;
			rx_bit     <= bit_units;
			rx_acc     <= (bit_units >> 1) + BW'(loopback ? CLK_STEP : 2 * CLK_STEP);
			rx_idx     <= 0;
			rx_shift   <= 0;
			rx_par_err <= 0;
			rx_any1    <= 0;
			rx_bits    <= data_bits;
			rx_par_en  <= parity_en;
			rx_even    <= lcr[4];
			rx_stick   <= lcr[5];
		end
	end else if (rx_next >= rx_bit) begin
		rx_acc <= rx_next - rx_bit;
		rx_idx <= rx_idx + 1'd1;
		if (rx_idx == 0) begin
			if (rx_line) rx_busy <= 0;          // gone: noise, not a start bit
		end else if (rx_idx <= rx_bits) begin
			rx_shift[rx_idx - 1] <= rx_line;
			if (rx_line) rx_any1 <= 1;
		end else if (rx_par_en && rx_idx == rx_bits + 1) begin
			if (rx_line != parity_of(rx_shift, rx_bits, rx_even, rx_stick)) rx_par_err <= 1;
			if (rx_line) rx_any1 <= 1;
		end else begin
			// The first stop bit; the receiver checks no more. All 0s, the
			// stop bit too, is a break: one 0 character with BI
			rx_busy <= 0;
			rx_push = 1;
			if (!rx_line && !rx_any1)
				rx_word = {3'b100, 8'd0};
			else
				rx_word = {1'b0, !rx_line, rx_par_err, rx_shift};
		end
	end else
		rx_acc <= rx_next;

	if (rx_push) begin
		if (!rx_full) begin
			rx_mem[rx_wr] <= rx_word;
			rx_wr <= rx_wr + 1'd1;
			rx_idle <= 0;
			if (rx_word[10:8] != 0) begin
				rx_err_count <= rx_err_count + 1'd1 - (popped && rx_q[10:8] != 0 ? 1'd1 : 1'd0);
				lsr_rfe  <= 1;
			end
		end else begin
			rx_push = 0;
			lsr_oe <= 1;
		end
	end
	if (!rx_push && !pop && rx_count != 0 && rx_idle != {TW{1'b1}})
		rx_idle <= rx_idle + TW'(CLK_STEP);
	if (rx_count == 0 && !rx_push) rx_idle <= 0;

	// ---- The counts, and the FIFOs emptied ----
	tx_count <= tx_count + tx_in - tx_take;
	rx_count <= rx_count + rx_push - pop;
	if (tx_clear) begin
		tx_wr <= 0;
		tx_rd <= 0;
		tx_count <= 0;
	end
	if (rx_clear) begin
		rx_wr <= 0;
		rx_rd <= 0;
		rx_count <= 0;
		rx_err_count <= 0;
		lsr_rfe  <= 0;
	end
	tx_q_ok <= tx_count != 0 && !tx_take && !tx_clear;
	rx_q_ok <= rx_count != 0 && !pop && !rx_clear;

	// The transmitter's interrupt, as Skink 2's: pending as the FIFO's last
	// character goes to be sent (or ETBEI's set with it empty, above);
	// ended by THR written or IIR read saying so
	if (tx_in) thre_pending <= 0;
	else if (tx_take && tx_count == 1) thre_pending <= 1;

	// ---- The modem's status changes ----
	cts_was <= cts;
	dsr_was <= dsr;
	ri_was  <= ri;
	dcd_was <= dcd;
	if (cts != cts_was) msr_delta[0] <= 1;
	if (dsr != dsr_was) msr_delta[1] <= 1;
	if (ri_was && !ri)  msr_delta[2] <= 1;
	if (dcd != dcd_was) msr_delta[3] <= 1;

	if (reset) begin
		ier <= 0;
		fcr <= 0;
		lcr <= 0;
		mcr <= 0;
		scr <= 0;
		divisor <= 1;
		tx_wr <= 0;
		tx_rd <= 0;
		tx_count <= 0;
		rx_wr <= 0;
		rx_rd <= 0;
		rx_count <= 0;
		tx_busy <= 0;
		tx_line <= 1;
		tx_q_ok <= 0;
		rx_busy <= 0;
		rx_q_ok <= 0;
		rx_idle <= 0;
		lsr_oe  <= 0;
		lsr_rfe <= 0;
		rx_err_count <= 0;
		popped  <= 0;
		msr_delta <= 0;
		thre_pending <= 0;
		rq_rbr <= 0;
		rq_lsr <= 0;
		rq_lsr_any <= 0;
	end
end

endmodule
