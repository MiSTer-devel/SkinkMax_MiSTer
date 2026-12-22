// SPDX-License-Identifier: GPL-3.0-or-later
// A simulated SD card in SPI mode, an SDHC card (block addressed), backed
// by an image file. Simulation only.
//
// The protocol is from ChaN's "How to Use MMC/SDC"
// (elm-chan.org/docs/mmc/mmc_e.html) and Linux's drivers/mmc/host/mmc_spi.c:
//   * a command is 6 bytes, 01cccccc, a 32-bit argument, a CRC7; the answer
//     comes after one or more 0xFF bytes (NCR). CMD0's and CMD8's CRC7 is
//     always checked, the others' after CMD59 turns checking on (the SD
//     Physical Layer Simplified Specification, 7.2.2); a wrong one answers
//     R1 with "command CRC error" (bit 3) and counts as an error here
//   * R1 is one byte, bit 0 "in idle state" until ACMD41 has finished
//     initialising, bit 2 an illegal command
//   * CMD8's R7 echoes the voltage and check pattern; CMD58's R3 carries
//     the OCR with CCS set (block addressing) once initialised
//   * a read (CMD17, or CMD18 until CMD12) sends the data token 0xFE, 512
//     bytes and their CRC16, the first block after NAC bytes of 0xFF; CMD9
//     and CMD10 send the 16-byte CSD and CID the same way. bad_crc_block
//     gets a wrong CRC16, once.
//   * a write (CMD24) takes the token 0xFE, 512 bytes and a CRC16, then
//     answers the data response 0xE5 (accepted), or 0xEB (CRC error, when
//     checking is on; an error here too), and is busy (0x00) a while;
//     CMD25 is the same with the token 0xFC each block, until 0xFD, a byte
//     and busy
//   * CMD12's R1 comes after a stuff byte, then busy
// Mode 0: MOSI is read on SCK's rising edge, MISO changes after its falling
// edge (by T_ODLY). With CS high, MISO is left to the pull-up (1).

module sd_slot_card
#(
	parameter real T_ODLY = 10.0,    // ns, falling SCK to MISO
	parameter int  NAC    = 40       // 0xFF bytes before a read's first token
)
(
	input      sck,
	input      cs_n,
	input      mosi,
	output reg miso = 1'b1
);

byte unsigned img [];     // the card's contents
longint       blocks;
int           errors = 0;
longint       bad_crc_block = -1;
bit           crc_on = 0;

task automatic load(input string path);
	int f;
	longint sz;
	f = $fopen(path, "rb");
	if (f == 0) begin $display("[SD] can't open %s", path); $finish; end
	void'($fseek(f, 0, 2));
	sz = $ftell(f);
	void'($fseek(f, 0, 0));
	img = new[sz];
	// A byte at a time: $fread can't fill a dynamic array in this simulator
	for (longint i = 0; i < sz; i++) img[i] = 8'($fgetc(f));
	$fclose(f);
	blocks = sz / 512;
	$display("[SD] %s, %0d blocks", path, blocks);
endtask

function automatic logic [15:0] crc16(input byte unsigned d [], input int from, input int n);
	logic [15:0] c = 0;
	for (int i = 0; i < n; i++) begin
		c = c ^ (16'(d[from + i]) << 8);
		for (int b = 0; b < 8; b++) c = c[15] ? (c << 1) ^ 16'h1021 : c << 1;
	end
	return c;
endfunction

// ---- Bytes in and out ----
byte unsigned out_q [$];   // bytes to send; 0xFF when there's none
logic [7:0]   in_sh;
int           in_bits = 0;
logic [7:0]   out_sh = 8'hFF;
int           out_bits = 0;

// What the card is doing with the bytes coming in
typedef enum {IDLE, CMD, WR_TOKEN, WR_DATA} state_t;
state_t       state = IDLE;
byte unsigned cmd [6];
int           cmd_count = 0;
bit           idle = 1, app = 0, reading = 0;
longint       rd_block, wr_block;
int           wr_n;
logic [15:0]  wr_crc;
byte unsigned wr_buf [512];
bit           wr_multi;

function automatic logic [6:0] crc7(input byte unsigned c [6]);
	logic [6:0] r = 0;
	for (int i = 0; i < 5; i++)
		for (int b = 7; b >= 0; b--) begin
			logic fb = r[6] ^ c[i][b];
			r = {r[5:0], 1'b0};
			if (fb) r = r ^ 7'h09;
		end
	return r;
endfunction

task automatic r1(input byte unsigned v);
	out_q.push_back(8'hFF);   // NCR
	out_q.push_back(v);
endtask

task automatic send_block(input longint blk);
	byte unsigned d [];
	logic [15:0] c;
	d = new[512];
	for (int i = 0; i < 512; i++) d[i] = blk < blocks ? img[blk * 512 + i] : 8'h00;
	c = crc16(d, 0, 512);
	if (blk == bad_crc_block) begin c = ~c; bad_crc_block = -1; end
	out_q.push_back(8'hFF);
	out_q.push_back(8'hFE);
	for (int i = 0; i < 512; i++) out_q.push_back(d[i]);
	out_q.push_back(c[15:8]);
	out_q.push_back(c[7:0]);
endtask

task automatic send_reg(input byte unsigned r [16]);
	byte unsigned d [];
	logic [15:0] c;
	d = new[16];
	foreach (r[i]) d[i] = r[i];
	c = crc16(d, 0, 16);
	out_q.push_back(8'hFF);
	out_q.push_back(8'hFE);
	for (int i = 0; i < 16; i++) out_q.push_back(d[i]);
	out_q.push_back(c[15:8]);
	out_q.push_back(c[7:0]);
endtask

task automatic command();
	int unsigned arg = {cmd[1], cmd[2], cmd[3], cmd[4]};
	int c = cmd[0] & 8'h3F;
	bit was_app = app;
	app = 0;
	if ((crc_on || c == 0 || c == 8) && cmd[5][7:1] != crc7(cmd)) begin
		$display("[SD] CMD%0d's CRC7 is %02x, not %02x", c, cmd[5][7:1], crc7(cmd));
		errors++;
		r1(8'h08 | {7'd0, idle});
		return;
	end
	if (was_app && c == 41) begin            // ACMD41: initialise
		r1(idle ? 8'h01 : 8'h00);
		idle = 0;                             // done by the next one
		return;
	end
	case (c)
		0:  begin idle = 1; reading = 0; r1(8'h01); end
		8:  begin r1(8'h01 & {7'd0, idle}); out_q.push_back(0); out_q.push_back(0);
		          out_q.push_back(cmd[3]); out_q.push_back(cmd[4]); end
		9:  begin   // CSD version 2.0: C_SIZE = blocks / 1024 - 1
			byte unsigned csd [16];
			int unsigned cs = int'(blocks / 1024) - 1;
			csd = '{8'h40, 8'h0E, 8'h00, 8'h32, 8'h5B, 8'h59, 8'h00,
			        8'(cs >> 16) & 8'h3F, 8'(cs >> 8), 8'(cs),
			        8'h7F, 8'h80, 8'h0A, 8'h40, 8'h00, 8'h01};
			r1(8'h00); send_reg(csd);
		end
		10: begin
			byte unsigned cid [16] = '{8'h00, "S", "M", "S", "K", "M", "A", "X",
			                           8'h10, 8'h00, 8'h00, 8'h00, 8'h01, 8'h01, 8'h4C, 8'h01};
			r1(8'h00); send_reg(cid);
		end
		12: begin
			reading = 0;
			out_q.delete();
			out_q.push_back(8'hFF);           // the stuff byte
			out_q.push_back(8'h00);           // R1
			out_q.push_back(8'h00);           // busy
			out_q.push_back(8'h00);
		end
		13: begin r1(8'h00); out_q.push_back(8'h00); end
		16: r1({7'd0, idle});
		59: begin crc_on = arg[0]; r1({7'd0, idle}); end
		17: begin r1(8'h00); repeat (NAC) out_q.push_back(8'hFF); send_block(arg); end
		18: begin r1(8'h00); repeat (NAC) out_q.push_back(8'hFF); reading = 1; rd_block = arg;
		          send_block(rd_block); rd_block++; end
		24, 25: begin r1(8'h00); wr_block = arg; wr_multi = c == 25; state = WR_TOKEN; end
		55: begin r1({7'd0, idle}); app = 1; end
		58: begin r1({7'd0, idle}); out_q.push_back(idle ? 8'h80 : 8'hC0);
		          out_q.push_back(8'hFF); out_q.push_back(8'h80); out_q.push_back(8'h00); end
		default: r1(8'h04 | {7'd0, idle});
	endcase
endtask

task automatic got_byte(input byte unsigned b);
	case (state)
		IDLE:
			if (b[7:6] == 2'b01) begin
				cmd[0] = b;
				cmd_count = 1;
				state = CMD;
			end
		CMD: begin
			cmd[cmd_count++] = b;
			if (cmd_count == 6) begin
				if (state == CMD) state = IDLE;
				command();
			end
		end
		WR_TOKEN:
			if (b == (wr_multi ? 8'hFC : 8'hFE)) begin wr_n = 0; state = WR_DATA; end
			else if (wr_multi && b == 8'hFD) begin
				out_q.push_back(8'hFF);           // N(BR)
				repeat (8) out_q.push_back(8'h00);
				state = IDLE;
			end
		WR_DATA: begin
			if (wr_n < 512) wr_buf[wr_n] = b;
			else wr_crc = {wr_crc[7:0], b};
			wr_n++;
			if (wr_n == 514) begin            // the data and its CRC
				byte unsigned d [];
				d = new[512];
				foreach (d[i]) d[i] = wr_buf[i];
				if (crc_on && wr_crc != crc16(d, 0, 512)) begin
					$display("[SD] block %0d written with CRC16 %04x, not %04x", wr_block, wr_crc, crc16(d, 0, 512));
					errors++;
					out_q.push_back(8'hEB);
				end else begin
					if (wr_block < blocks)
						for (int i = 0; i < 512; i++) img[wr_block * 512 + i] = wr_buf[i];
					out_q.push_back(8'hE5);
				end
				repeat (8) out_q.push_back(8'h00);
				wr_block++;
				state = wr_multi ? WR_TOKEN : IDLE;
			end
		end
	endcase
endtask

always @(posedge sck) if (!cs_n) begin
	in_sh = {in_sh[6:0], mosi};
	in_bits++;
	if (in_bits == 8) begin
		in_bits = 0;
		got_byte(in_sh);
	end
end

// Mode 0: each byte's first bit is on MISO before its first rising edge,
// so a byte is taken when CS falls and after each eighth falling edge
task automatic next_byte();
	if (out_q.size() == 0 && reading) begin send_block(rd_block); rd_block++; end
	out_sh = out_q.size() != 0 ? out_q.pop_front() : 8'hFF;
	out_bits = 0;
endtask

task automatic next_bit();
	miso <= #(T_ODLY) out_sh[7];
	out_sh = {out_sh[6:0], 1'b1};
	out_bits++;
endtask

always @(negedge sck) if (!cs_n) begin
	if (out_bits == 8) next_byte();
	next_bit();
end

always @(negedge cs_n) begin
	in_bits = 0;
	next_byte();
	next_bit();
end
always @(posedge cs_n) miso <= #(T_ODLY) 1'b1;

endmodule
