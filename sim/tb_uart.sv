// SPDX-License-Identifier: GPL-3.0-or-later
// The serial port (rtl/skinkmax_uart.sv) on its own, against a far end
// modelled here in real time: the MiSTer's ARM side, whose UART runs from
// 100 MHz (its uartclk, as Linux there reports it), so a divisor d is a bit
// of 16 d x 10 ns. The far end sends and samples on that time exactly; the
// port's clock is 70 MHz. What's checked:
//   - CPR as Linux's 8250_dwlib reads it: 1024-byte FIFOs, auto flow
//     control, 32-bit registers; DLF and TCR 0 (no fractional divisor, no
//     RS-485);
//   - the register values after reset that serial_reg.h's 16550 has;
//   - at 6.25M down to 115.2K baud, both ways: every character, and each
//     edge the port sends within a clock of where it belongs, start bits of
//     a stream included (the rate, exactly);
//   - the receiver with the far end 2% fast and 2% slow;
//   - 7E1, 7O2, 6N1, 5N1.5;
//   - the interrupts: received data at the trigger, the character timeout
//     (not before 4 characters, by 5), the transmitter empty, line status;
//   - parity and framing errors, a break, an overrun;
//   - LSR bit 7 (RFE, TL16C550C's LSR7): an error anywhere in the FIFO,
//     ended by an LSR read when the top character's is the last; 0 with
//     the FIFOs off;
//   - auto flow control both ways, and loopback.
// sim/uart.sh builds and runs it.

`timescale 1ns / 1fs

module tb_uart;

localparam real CLK_NS = 1000.0 / 70.0;
reg clk = 0;
always #(CLK_NS / 2) clk = ~clk;

reg         reset = 1;
reg         sel = 0, write = 0;
reg   [7:0] offset = 0;
reg  [63:0] wdata = 0;
reg   [7:0] mask = 0;
wire [63:0] rdata;
wire        rerror, irq;
reg         rxd = 1, cts_n = 0, dsr_n = 0;
wire        txd, rts_n, dtr_n;

skinkmax_uart dut
(
	.clk(clk), .reset(reset), .sel(sel), .write(write), .offset(offset),
	.wdata(wdata), .mask(mask), .rdata(rdata), .rerror(rerror), .irq(irq),
	.uart_rxd(rxd), .uart_cts_n(cts_n), .uart_dsr_n(dsr_n),
	.uart_txd(txd), .uart_rts_n(rts_n), .uart_dtr_n(dtr_n)
);

integer errors = 0;
task automatic check(input string what, input bit ok);
	if (!ok) begin
		$display("FAIL %s", what);
		errors = errors + 1;
	end else
		$display("ok   %s", what);
endtask

// ---- The CPU's side: 32-bit registers, two to a 64-bit word ----

task automatic wr(input [7:0] a, input [31:0] d);
	@(negedge clk);
	sel = 1; write = 1;
	offset = {a[7:3], 3'b000};
	mask   = a[2] ? 8'hF0 : 8'h0F;
	wdata  = a[2] ? {d, 32'd0} : {32'd0, d};
	@(negedge clk);
	sel = 0; write = 0;
endtask

task automatic rd(input [7:0] a, output [31:0] d);
	@(negedge clk);
	sel = 1; write = 0;
	offset = {a[7:3], 3'b000};
	mask   = a[2] ? 8'hF0 : 8'h0F;
	@(negedge clk);
	sel = 0;
	d = a[2] ? rdata[63:32] : rdata[31:0];
endtask

localparam RBR = 8'h00, THR = 8'h00, IER = 8'h04, IIR = 8'h08, FCR = 8'h08,
           LCR = 8'h0C, MCR = 8'h10, LSR = 8'h14, MSR = 8'h18, SCR = 8'h1C,
           USR = 8'h7C, TFL = 8'h80, RFL = 8'h84, DLF = 8'hC0, TCR = 8'hAC,
           CPR = 8'hF4, UCV = 8'hF8;

// ---- The far end ----

real T = 160.0;           // a bit, ns
int  f_bits = 8;          // data bits
int  f_par = 0;           // 0 none, 1 odd, 2 even
real f_stop = 1.0;        // stop bits
real f_skew = 1.0;        // the far end's sending bit time, as a fraction of T
bit  f_obey_rts = 0;      // wait for RTS before each character, as auto flow control

function automatic bit par_of(input [7:0] b, input int n, input int kind);
	bit p = 0;
	for (int i = 0; i < n; i++) p ^= b[i];
	return kind == 2 ? p : !p;   // even: the bit makes the 1s even
endfunction

task automatic send(input [7:0] b, input bit stop_bit = 1);
	real t = T * f_skew;
	if (f_obey_rts) wait (rts_n == 0);
	rxd = 0;
	#(t);
	for (int i = 0; i < f_bits; i++) begin
		rxd = b[i];
		#(t);
	end
	if (f_par != 0) begin
		rxd = par_of(b, f_bits, f_par);
		#(t);
	end
	rxd = stop_bit;
	#(t * f_stop);
	rxd = 1;
endtask

// The receiver: from each start edge, the middle of each bit
byte unsigned got[$];
bit          got_fe[$], got_pe[$];
real         starts[$];
real         t0 = -1;
int          edge_bad = 0;
real         edge_worst = 0;

always @(negedge txd) begin
	real s;
	bit [7:0] b;
	bit p;
	s = $realtime;
	t0 = s;
	#(T / 2);
	if (txd == 0) begin
		b = 0;
		for (int i = 0; i < f_bits; i++) begin
			#(T);
			b[i] = txd;
		end
		p = 0;
		if (f_par != 0) begin
			#(T);
			p = txd != par_of(b, f_bits, f_par);
		end
		#(T);
		got.push_back(b);
		got_fe.push_back(txd != 1);
		got_pe.push_back(p);
		starts.push_back(s);
	end
end

// The pins joined to each other, as sim/tb_soc.sv has them for
// skinkmax-os's uarttest
bit loop_pins = 0;
always @(txd or rts_n or dtr_n) if (loop_pins) begin
	rxd = txd;
	cts_n = rts_n;
	dsr_n = dtr_n;
end

// Each edge the port sends: a whole number of bits from its frame's start,
// within a clock (the half of 1.5 stop bits ends a frame, so it's no edge
// inside one)
always @(txd) begin
	real d, k, off;
	if (t0 >= 0 && $realtime > t0) begin
		d = $realtime - t0;
		k = $floor(d / T + 0.5);
		off = d - k * T;
		if (off < 0) off = -off;
		if (off > edge_worst) edge_worst = off;
		if (off > CLK_NS + 0.001) edge_bad++;
	end
end

// ---- Set-ups ----

task automatic setup(input int div, input [7:0] lcr, input [7:0] fcr, input [7:0] mcr);
	reg [31:0] x;
	wr(LCR, 32'h80 | lcr);
	wr(THR, div & 8'hFF);          // DLL
	wr(IER, (div >> 8) & 8'hFF);   // DLH
	wr(LCR, lcr);
	wr(FCR, fcr);
	wr(MCR, mcr);
	T = 160.0 * div;
endtask

task automatic idle_bits(input real n);
	#(T * n);
endtask

task automatic drain_rx;
	reg [31:0] x;
	rd(RFL, x);
	repeat (x) rd(RBR, x);
endtask

// The port sends n random characters as a stream, the far end checks them
task automatic port_sends(input string name, input int n, input int bits);
	byte unsigned want[$];
	reg [31:0] x;
	int bad = 0;
	real worst_gap = 0, gap, frame;
	int frame_bits;
	got.delete(); got_fe.delete(); got_pe.delete(); starts.delete();
	edge_bad = 0;
	edge_worst = 0;
	for (int i = 0; i < n; i++) begin
		byte unsigned b = $urandom & ((1 << bits) - 1);
		want.push_back(b);
		wr(THR, b);
	end
	frame_bits = 1 + f_bits + (f_par != 0) + int'(f_stop + 0.5);
	frame = T * (1 + f_bits + (f_par != 0) + f_stop);
	idle_bits(n * (frame / T) + 4);
	for (int i = 0; i < n; i++)
		if (i >= got.size() || got[i] != want[i] || got_fe[i] || got_pe[i]) bad++;
	check($sformatf("%s: port sends %0d characters (got %0d, %0d wrong)", name, n, got.size(), bad),
	      got.size() == n && bad == 0);
	check($sformatf("%s: its edges within a clock of the bits (worst %.2f ns)", name, edge_worst),
	      edge_bad == 0);
	for (int i = 1; i < starts.size(); i++) begin
		gap = starts[i] - starts[i - 1] - frame;
		if (gap < 0) gap = -gap;
		if (gap > worst_gap) worst_gap = gap;
	end
	check($sformatf("%s: start to start %.2f ns, a frame's time (worst off %.2f ns)", name, frame, worst_gap),
	      worst_gap <= CLK_NS + 0.001);
endtask

// The far end sends n random characters, the port takes them in
task automatic port_gets(input string name, input int n, input int bits);
	byte unsigned want[$];
	reg [31:0] x, l;
	int bad = 0;
	for (int i = 0; i < n; i++) begin
		byte unsigned b = $urandom & ((1 << bits) - 1);
		want.push_back(b);
		send(b);
	end
	idle_bits(2);
	rd(RFL, x);
	for (int i = 0; i < n; i++) begin
		rd(LSR, l);
		rd(RBR, x);
		if (x[7:0] != want[i] || l[4:1] != 0 || !l[0]) bad++;
	end
	rd(LSR, l);
	check($sformatf("%s: port gets %0d characters (%0d wrong)", name, n, bad), bad == 0 && !l[0]);
endtask

// ---- The tests ----

initial begin
	reg [31:0] x, y, z;

	repeat (5) @(negedge clk);
	reset = 0;
	repeat (5) @(negedge clk);

	// CPR as 8250_dwlib's dw8250_setup_port reads it
	rd(CPR, x);
	check($sformatf("CPR %08x: FIFO_MODE x 16 = 1024", x), ((x >> 16) & 8'hFF) * 16 == 1024);
	check("CPR: AFCE_MODE (auto flow control), FIFO_STAT, 32-bit APB",
	      x[4] && x[10] && x[1:0] == 2'd2);
	check("CPR: no THRE_MODE, SIR_MODE, ADDITIONAL_FEATURES", !x[5] && !x[6] && !x[8]);
	wr(DLF, 32'hFFFF_FFFF);
	rd(DLF, x);
	check("DLF reads 0 after ~0 written: whole divisors", x == 0);
	wr(TCR, 32'h1);
	rd(TCR, x);
	check("TCR reads 0: no RS-485", x == 0);
	rd(UCV, x);
	check("UCV reads 0", x == 0);

	// After reset, serial_reg.h's 16550
	rd(IIR, x);
	check($sformatf("IIR %02x after reset: no interrupt (0x01)", x), x == 32'h01);
	rd(LSR, x);
	check($sformatf("LSR %02x: THRE and TEMT (0x60)", x), x == 32'h60);
	rd(LCR, x);
	check("LCR 0", x == 0);
	wr(SCR, 32'h5A);
	rd(SCR, x);
	check("SCR keeps 0x5A", x == 32'h5A);
	rd(MSR, x);
	check($sformatf("MSR %02x: DCD, DSR, CTS on (pins low), no changes", x), x == 32'hB0);
	check("RTS and DTR off with MCR 0", rts_n && dtr_n);

	// The rates, 8N1, FIFOs on with the trigger at half (Linux's 16550A)
	for (int i = 0; i < 7; i++) begin
		int divs[7] = '{1, 2, 3, 4, 7, 14, 54};
		int div;
		string name;
		div = divs[i];
		name = $sformatf("%0.0f baud (divisor %0d)", 100.0e6 / (16 * div), div);
		f_bits = 8; f_par = 0; f_stop = 1; f_skew = 1;
		setup(div, 8'h03, 8'h87, 8'h0B);
		check($sformatf("%s: RTS and DTR on", name), !rts_n && !dtr_n);
		port_sends(name, div <= 4 ? 64 : 16, 8);
		port_gets(name, div <= 4 ? 64 : 16, 8);
	end

	// The far end's clock off by 2% either way, at 3.125 Mbaud
	setup(2, 8'h03, 8'h87, 8'h0B);
	f_skew = 1.02;
	port_gets("3.125 Mbaud, the far end 2% slow", 64, 8);
	f_skew = 0.98;
	port_gets("3.125 Mbaud, the far end 2% fast", 64, 8);
	f_skew = 1;

	// Formats
	setup(7, 8'h1A, 8'h87, 8'h0B);   // 7 bits, even parity, 1 stop
	f_bits = 7; f_par = 2; f_stop = 1;
	port_sends("7E1", 16, 7);
	port_gets("7E1", 16, 7);
	setup(7, 8'h0E, 8'h87, 8'h0B);   // 7 bits, odd parity, 2 stop
	f_bits = 7; f_par = 1; f_stop = 2;
	port_sends("7O2", 16, 7);
	port_gets("7O2", 16, 7);
	setup(7, 8'h01, 8'h87, 8'h0B);   // 6 bits, no parity, 1 stop
	f_bits = 6; f_par = 0; f_stop = 1;
	port_sends("6N1", 16, 6);
	port_gets("6N1", 16, 6);
	setup(7, 8'h04, 8'h87, 8'h0B);   // 5 bits, 1.5 stop
	f_bits = 5; f_par = 0; f_stop = 1.5;
	port_sends("5N1.5", 16, 5);
	port_gets("5N1.5", 16, 5);

	// ---- Errors ----
	setup(7, 8'h1B, 8'h87, 8'h0B);   // 8E1
	f_bits = 8; f_par = 2; f_stop = 1;
	f_par = 1;                       // the far end sends odd: a parity error
	send(8'h41);
	f_par = 2;
	send(8'h42);
	idle_bits(2);
	wr(IER, 32'h04);
	rd(IIR, x);
	check($sformatf("parity error: IIR %02x, line status (0xC6)", x), x == 32'hC6);
	rd(LSR, x);
	rd(RBR, y);
	check($sformatf("parity error: LSR %02x has PE and RFE with its character %02x", x, y),
	      x[2] && !x[3] && x[7] && y == 8'h41);
	rd(LSR, x);
	rd(RBR, y);
	check($sformatf("the next character's fine: LSR %02x, %02x, RFE ended", x, y),
	      x[4:1] == 0 && !x[7] && y == 8'h42);
	wr(IER, 0);

	setup(7, 8'h03, 8'h87, 8'h0B);
	f_par = 0;
	send(8'h55, 0);                  // a 0 stop bit: framing
	idle_bits(2);
	rd(LSR, x);
	rd(RBR, y);
	check($sformatf("framing error: LSR %02x has FE, character %02x", x, y), x[3] && !x[4] && y == 8'h55);

	rxd = 0;                         // a break: 3 frames of 0s
	idle_bits(30);
	rxd = 1;
	idle_bits(4);
	rd(RFL, z);
	rd(LSR, x);
	rd(RBR, y);
	check($sformatf("break: one character (%0d), 0, LSR %02x has BI", z, x), z == 1 && y == 0 && x[4]);

	// RFE: errors deeper in the FIFO than the top
	setup(7, 8'h1B, 8'h87, 8'h0B);   // 8E1
	f_par = 2;
	send(8'h11);
	send(8'h22);
	f_par = 1;
	send(8'h33);                     // a parity error
	f_par = 2;
	send(8'h44);
	f_par = 1;
	send(8'h55);                     // and another
	f_par = 2;
	send(8'h66);
	idle_bits(2);
	rd(LSR, x);
	check($sformatf("errors deeper in: LSR %02x has RFE, not PE", x), x[7] && !x[2] && x[0]);
	rd(LSR, x);
	check($sformatf("an LSR read with them deeper leaves RFE: LSR %02x", x), x[7] && !x[2]);
	rd(RBR, y);
	rd(RBR, z);
	check($sformatf("the good characters first: %02x %02x", y, z), y == 8'h11 && z == 8'h22);
	rd(LSR, x);
	check($sformatf("the first error at the top: LSR %02x has PE and RFE", x), x[7] && x[2]);
	rd(LSR, x);
	check($sformatf("another error behind it: RFE stays, LSR %02x", x), x[7] && x[2]);
	rd(RBR, y);
	rd(RBR, z);
	check($sformatf("then %02x %02x", y, z), y == 8'h33 && z == 8'h44);
	rd(LSR, x);
	check($sformatf("the last error at the top: LSR %02x has PE and RFE", x), x[7] && x[2]);
	rd(LSR, x);
	check($sformatf("that read ended RFE; PE stays with the character: LSR %02x", x), !x[7] && x[2]);
	rd(RBR, y);
	rd(LSR, x);
	rd(RBR, z);
	check($sformatf("then %02x %02x, LSR %02x clear", y, z, x),
	      y == 8'h55 && z == 8'h66 && x[7:1] == 7'h30);

	// The error taken off with no LSR read: RFE stays until one
	f_par = 1;
	send(8'h77);
	f_par = 2;
	idle_bits(2);
	rd(RBR, y);
	rd(LSR, x);
	check($sformatf("error read off unseen: LSR %02x keeps RFE till read", x), x[7] && !x[0]);
	rd(LSR, x);
	check($sformatf("and that read ended it: LSR %02x", x), !x[7]);

	// Emptying the FIFO ends it
	f_par = 1;
	send(8'h88);
	f_par = 2;
	idle_bits(2);
	wr(FCR, 32'h87);
	rd(LSR, x);
	check($sformatf("FIFO emptied: LSR %02x, no RFE", x), !x[7] && !x[0]);

	// FIFOs off, the 16450's mode: always 0
	setup(7, 8'h1B, 8'h00, 8'h0B);
	f_par = 1;
	send(8'h99);
	f_par = 2;
	idle_bits(2);
	rd(LSR, x);
	rd(RBR, y);
	check($sformatf("FIFOs off: LSR %02x has PE, no RFE", x), x[2] && !x[7] && y == 8'h99);
	f_par = 0;

	// Overrun: 1025 characters into the 1024
	setup(1, 8'h03, 8'h87, 8'h0B);
	repeat (1025) send($urandom);
	idle_bits(2);
	rd(RFL, z);
	rd(LSR, x);
	check($sformatf("overrun: RFL %0d, LSR %02x has OE", z, x), z == 1024 && x[1]);
	rd(USR, y);
	check($sformatf("USR %02x: receive FIFO full and not empty", y), y[4] && y[3]);
	rd(LSR, x);
	check("OE ends with LSR's read", !x[1]);
	drain_rx();

	// ---- Interrupts ----
	setup(2, 8'h03, 8'h87, 8'h0B);
	wr(IER, 32'h01);
	repeat (511) send($urandom);
	idle_bits(1);
	rd(IIR, x);
	check($sformatf("511 characters: IIR %02x, none yet", x), x == 32'hC1 && !irq);
	send($urandom);
	idle_bits(1);
	rd(IIR, x);
	check($sformatf("512, the trigger: IIR %02x, received data (0xC4)", x), x == 32'hC4 && irq);
	drain_rx();

	repeat (3) send($urandom);
	idle_bits(10 * 3.5);
	rd(IIR, x);
	check($sformatf("3 characters, 3.5 characters' time on: IIR %02x, no timeout yet", x), x == 32'hC1);
	idle_bits(10 * 1.5);
	rd(IIR, x);
	check($sformatf("5 characters' time on: IIR %02x, the character timeout (0xCC)", x), x == 32'hCC && irq);
	rd(RBR, x);
	rd(IIR, x);
	check($sformatf("a read starts the timeout again: IIR %02x", x), x == 32'hC1);
	drain_rx();
	wr(IER, 0);

	wr(IER, 32'h02);
	@(negedge clk);
	check("ETBEI with the FIFO empty: the interrupt", irq);
	rd(IIR, x);
	check($sformatf("ETBEI with the FIFO empty: IIR %02x (0xC2)", x), x == 32'hC2);
	rd(IIR, x);
	check($sformatf("ended by IIR's read: IIR %02x", x), x == 32'hC1 && !irq);
	f_bits = 8;
	repeat (4) wr(THR, $urandom);
	rd(IIR, x);
	check($sformatf("characters in the FIFO: IIR %02x", x), x == 32'hC1);
	idle_bits(10 * 3.5);
	rd(IIR, x);
	check($sformatf("the last gone to be sent: IIR %02x (0xC2)", x), x == 32'hC2);
	idle_bits(12);
	rd(LSR, x);
	check($sformatf("all sent: LSR %02x, TEMT", x), x == 32'h60);
	wr(IER, 0);

	// ---- Auto flow control ----
	// Receiving: RTS off at the trigger (a quarter, 256), on again below
	setup(2, 8'h03, 8'h47, 8'h2B);
	f_obey_rts = 1;
	repeat (255) send($urandom);
	idle_bits(1);
	check("auto RTS: on at 255 characters", !rts_n);
	send($urandom);
	idle_bits(1);
	check("off at 256, the trigger", rts_n);
	rd(RBR, x);
	check("on again at 255", !rts_n);
	drain_rx();
	f_obey_rts = 0;
	// Sending: nothing starts while CTS is off
	got.delete();
	cts_n = 1;
	repeat (3) wr(THR, $urandom);
	idle_bits(40);
	check($sformatf("auto CTS: CTS off, nothing sent (%0d)", got.size()), got.size() == 0);
	cts_n = 0;
	idle_bits(40);
	check($sformatf("CTS on: the 3 go (%0d)", got.size()), got.size() == 3);
	// Without auto flow control, CTS doesn't hold the transmitter
	wr(MCR, 32'h0B);
	got.delete();
	cts_n = 1;
	repeat (2) wr(THR, $urandom);
	idle_bits(30);
	check($sformatf("no AFE: CTS off, sent anyway (%0d)", got.size()), got.size() == 2);
	rd(MSR, x);
	check($sformatf("MSR %02x: CTS off and changed", x), !x[4] && x[0]);
	cts_n = 0;

	// ---- Loopback ----
	setup(2, 8'h03, 8'h87, 8'h1F);
	got.delete();
	rd(MSR, x);
	check($sformatf("loopback: MSR %02x, the MCR bits as DCD RI DSR CTS (0xF_)", x), x[7:4] == 4'hF);
	check("loopback: the pins idle", txd && rts_n && dtr_n);
	repeat (5) wr(THR, 8'hA5);
	idle_bits(60);
	rd(RFL, z);
	rd(RBR, y);
	check($sformatf("loopback: 5 back (%0d), 0xA5 (%02x), none out (%0d)", z, y, got.size()),
	      z == 5 && y == 8'hA5 && got.size() == 0);

	// ---- The pins joined: skinkmax-os's uarttest's own run, rate after rate ----
	f_bits = 8; f_par = 0; f_stop = 1;
	setup(54, 8'h03, 8'h87, 8'h2B);
	loop_pins = 1;
	for (int i = 0; i < 4; i++) begin
		int divs[4] = '{54, 7, 2, 1};
		byte unsigned want[64];
		int bad;
		bad = 0;
		wr(LCR, 32'h83);
		wr(THR, divs[i]);
		wr(IER, 0);
		wr(LCR, 32'h03);
		T = 160.0 * divs[i];
		for (int k = 0; k < 64; k++) begin
			want[k] = $urandom;
			wr(THR, want[k]);
		end
		for (int k = 0; k < 64; k++) begin
			do rd(LSR, x); while (!x[0]);
			rd(RBR, y);
			if (y[7:0] != want[k]) begin
				if (bad < 4) $display("     %0d: sent %02x back %02x", k, want[k], y[7:0]);
				bad++;
			end
		end
		idle_bits(12);
		rd(RFL, z);
		check($sformatf("pins joined, divisor %0d: 64 back, %0d wrong, %0d more", divs[i], bad, z),
		      bad == 0 && z == 0);
	end
	loop_pins = 0;

	$display("%0d failed", errors);
	$finish;
end

endmodule
