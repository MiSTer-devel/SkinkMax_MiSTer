// 
// skinkmax_sd_card.sv: Template_MiSTer's sys/sd_card.sv (d6324f2) as module
// skinkmax_sd_card, with the changes below (Skink 2, Skink Max).
//
// Copyright (c) 2014 Till Harbaum <till@harbaum.org>
// Copyright (c) 2015-2018 Sorgelig
//
// This source file is free software: you can redistribute it and/or modify
// it under the terms of the Lesser GNU General Public License as published
// by the Free Software Foundation, either version 3 of the License, or
// (at your option) any later version.
//
// This source file is distributed in the hope that it will be useful,
// but WITHOUT ANY WARRANTY; without even the implied warranty of
// MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
// GNU General Public License for more details.
//
// You should have received a copy of the GNU General Public License
// along with this program.  If not, see <http://www.gnu.org/licenses/>.
//
// http://elm-chan.org/docs/mmc/mmc_e.html
//
/////////////////////////////////////////////////////////////////////////

//
// Made module syncrhronous. Total code refactoring. (Sorgelig)
// clk_spi must be at least 2 x sck for proper work.
//
// CMD0 taken in any state but a data block's, and a read or write started
// only once the host's last transfer has ended, so a read given up on can't
// wedge the card or answer the next.  (Skink 2, 2026-12-06)
//
// Skink Max: what Linux's SD code (drivers/mmc/core/sd.c, sd_ops.c) asks of
// a card in SPI mode, answered as the SD Physical Layer Simplified
// Specification has a card answer it:
//  * each data block followed by its CRC16 (7.2.3): sectors, CSD, CID and
//    the ones below
//  * the CSD and CID sent top byte first (5.2, 5.3), not bottom
//  * a CID that reads as one: the product name "IMAGE"
//  * ACMD51, the SCR (5.6): version 2.00, 1- and 4-bit bus
//  * ACMD13, the SD Status (4.10.2): an R2 and 64 bytes, all 0, as nothing
//    Linux reads from it need be defined
//  * CMD6 (4.3.10), its 64-byte switch status: each group has only its
//    default function, so Linux asks for no switch
//  * CMD58's OCR with its voltage window, 2.7-3.6 V (5.1): Linux won't take
//    a card without one
//  * R1's idle bit set from CMD0 until ACMD41 (7.3.2.1)
//  * the CSD's C_SIZE one less than the image's 512K units (5.3.3), and its
//    command classes those answered here (0, 2, 4, 8, 10), not erase or
//    lock
// Single-bit SPI only (OCTAL 0): the CRC16 is worked out a bit at a time.
// (Skink Max, 2026-12-10)

module skinkmax_sd_card #(parameter WIDE = 0, OCTAL=0)
(
	input             clk_sys,
	input             reset,

	input             sdhc,
	input             img_mounted,
	input      [63:0] img_size,

	output reg [31:0] sd_lba,
	output reg        sd_rd = 0,     // 0 from power-up, before the first reset clock
	output reg        sd_wr = 0,
	input             sd_ack,

	input      [AW:0] sd_buff_addr,
	input      [DW:0] sd_buff_dout,
	output     [DW:0] sd_buff_din,
	input             sd_buff_wr,

	// SPI interface
	input             clk_spi,

	input             ss,
	input             sck,
	input      [SW:0] mosi,
	output reg [SW:0] miso
);

localparam AW = WIDE  ?  7 : 8;
localparam DW = WIDE  ? 15 : 7;
localparam SZ = OCTAL ?  8 : 1;
localparam SW = SZ-1;

localparam DATA_TOKEN_CMD25    = 8'hfc;
localparam STOP_TRAN           = 8'hfd;
localparam DATA_TOKEN          = 8'hfe;
localparam WRITE_DATA_RESPONSE = 8'he5;

// number of bytes to wait after a command before sending the reply
localparam NCR = 5+3; // 5 bytes are required (command length)

localparam RD_STATE_IDLE       = 0;
localparam RD_STATE_START      = 1;
localparam RD_STATE_WAIT_IO    = 2;
localparam RD_STATE_SEND_TOKEN = 3;
localparam RD_STATE_SEND_DATA  = 4;
localparam RD_STATE_WAIT_M     = 5;
localparam RD_STATE_SEND_CRC   = 6;

localparam WR_STATE_IDLE       = 0;
localparam WR_STATE_EXP_DTOKEN = 1;
localparam WR_STATE_RECV_DATA  = 2;
localparam WR_STATE_RECV_CRC0  = 3;
localparam WR_STATE_RECV_CRC1  = 4;
localparam WR_STATE_SEND_DRESP = 5;
localparam WR_STATE_BUSY       = 6;

localparam PREF_STATE_IDLE     = 0;
localparam PREF_STATE_RD       = 1;
localparam PREF_STATE_FINISH   = 2;

altsyncram sdbuf
(
	.clock0    (clk_sys),
	.address_a ({sd_buf,sd_buff_addr}),
	.data_a    (sd_buff_dout),
	.wren_a    (sd_ack & sd_buff_wr),
	.q_a       (sd_buff_din),

	.clock1    (clk_spi),
	.address_b ({spi_buf,buffer_ptr}),
	.data_b    (buffer_din),
	.wren_b    (buffer_wr),
	.q_b       (buffer_dout),

	.aclr0(1'b0),
	.aclr1(1'b0),
	.addressstall_a(1'b0),
	.addressstall_b(1'b0),
	.byteena_a(1'b1),
	.byteena_b(1'b1),
	.clocken0(1'b1),
	.clocken1(1'b1),
	.clocken2(1'b1),
	.clocken3(1'b1),
	.eccstatus(),
	.rden_a(1'b1),
	.rden_b(1'b1)
);
defparam
	sdbuf.numwords_a = 1<<(AW+3),
	sdbuf.widthad_a  = AW+3,
	sdbuf.width_a    = DW+1,
	sdbuf.numwords_b = 2048,
	sdbuf.widthad_b  = 11,
	sdbuf.width_b    = 8,
	sdbuf.address_reg_b = "CLOCK1",
	sdbuf.clock_enable_input_a = "BYPASS",
	sdbuf.clock_enable_input_b = "BYPASS",
	sdbuf.clock_enable_output_a = "BYPASS",
	sdbuf.clock_enable_output_b = "BYPASS",
	sdbuf.indata_reg_b = "CLOCK1",
	sdbuf.intended_device_family = "Cyclone V",
	sdbuf.lpm_type = "altsyncram",
	sdbuf.operation_mode = "BIDIR_DUAL_PORT",
	sdbuf.outdata_aclr_a = "NONE",
	sdbuf.outdata_aclr_b = "NONE",
	sdbuf.outdata_reg_a = "UNREGISTERED",
	sdbuf.outdata_reg_b = "UNREGISTERED",
	sdbuf.power_up_uninitialized = "FALSE",
	sdbuf.read_during_write_mode_port_a = "NEW_DATA_NO_NBE_READ",
	sdbuf.read_during_write_mode_port_b = "NEW_DATA_NO_NBE_READ",
	sdbuf.width_byteena_a = 1,
	sdbuf.width_byteena_b = 1,
	sdbuf.wrcontrol_wraddress_reg_b = "CLOCK1";

reg [26:0] csd_size;
reg        csd_sdhc;
always @(posedge clk_sys) begin
	if (img_mounted) begin
		csd_sdhc <= sdhc;
		if (sdhc) begin
			csd_size[0]     <= 0;
			csd_size[22:1]  <= img_size[40:19] - 1'd1; // in 512K units, less one
			csd_size[26:23] <= 0;
		end
		else begin
			csd_size[2:0]   <= 7; // C_SIZE_MULT
			csd_size[14:3]  <= 12'b101101101101;
			csd_size[26:15] <= img_size[29:18]; // in 256K units ((2**(C_SIZE_MULT+2))*512)
		end
	end
end

// Command classes 0x515: 0, 2, 4, 8, 10
wire [127:0] CSD = {1'b0,csd_sdhc,6'h00,8'h0e,8'h00,8'h32,8'h51,8'h59,6'h00,csd_size,7'h7f,8'h80,8'h0a,8'h40,8'h40,8'hf1};
// CID (5.2): manufacturer 0 (none), OEM "SM", product "IMAGE", revision
// 1.0, serial 0, made 2026-12, its CRC7
wire [127:0] CID = {8'h00,8'h53,8'h4d,8'h49,8'h4d,8'h41,8'h47,8'h45,8'h10,8'h00,8'h00,8'h00,8'h00,8'h01,8'hac,8'hdd};
// Structure 0, SD_SPEC 2 (2.00), security 3 (SDHC), bus widths 1 and 4
wire  [63:0] SCR = 64'h0235_0000_0000_0000;

reg  [8:0] buffer_ptr;
reg  [7:0] buffer_din;
wire [7:0] buffer_dout;
reg        buffer_wr;

reg  [1:0] sd_buf, spi_buf;

reg  [6:0] sbuf;
reg  [2:0] bit_cnt;

reg  [5:0] cmd;
reg        cmd55;
wire       acmd = cmd55;   // cmd an application command (CMD55 before it)

// The switch status: bytes 0-1 the maximum current, 100 mA; 2-13 each
// group's functions, only function 0 (bit 15 of each set too, as the
// specification has it); 14-16 the functions selected, 0; the rest 0
reg  [7:0] sw_byte;
always @* begin
	case(buffer_ptr[5:0])
		1:                  sw_byte = 8'h64;
		2, 4, 6, 8, 10, 12: sw_byte = 8'h80;
		3, 5, 7, 9, 11, 13: sw_byte = 8'h01;
		default:            sw_byte = 8'h00;
	endcase
end

// A data block's bit, and its last byte
// (the registers' first byte is their top one: MiSTer's sent the CSD and
// CID bottom byte first)
wire data_bit = (cmd == 9)           ? CSD[{~buffer_ptr[3:0],~bit_cnt}] :
                (cmd == 10)          ? CID[{~buffer_ptr[3:0],~bit_cnt}] :
                (cmd == 51 && acmd)  ? SCR[{~buffer_ptr[2:0],~bit_cnt}] :
                (cmd == 6)           ? sw_byte[~bit_cnt] :
                (cmd == 13 && acmd)  ? 1'b0 :
                                       buffer_dout[~bit_cnt];
wire data_end = (cmd == 9 || cmd == 10)            ? &buffer_ptr[3:0] :
                (cmd == 51)                        ? &buffer_ptr[2:0] :
                (cmd == 6 || cmd == 13)            ? &buffer_ptr[5:0] :
                                                     &buffer_ptr;

// CRC16 (x^16 + x^12 + x^5 + 1) of the bits sent, MSB first
function [15:0] crc16_bit(input [15:0] c, input b);
	crc16_bit = {c[14:0], 1'b0} ^ ((c[15] ^ b) ? 16'h1021 : 16'h0000);
endfunction

wire       last_bit = &bit_cnt || OCTAL;
wire [7:0] ibuf = OCTAL ? mosi : {sbuf,mosi[0]};

always @(posedge clk_spi) begin
	reg  [2:0] read_state;
	reg  [2:0] write_state;
	reg  [1:0] pref_state;
	reg [39:0] reply;
	reg  [3:0] byte_cnt;
	reg        old_sck;
	reg  [2:0] ack;
	reg  [2:0] wait_m_cnt;
	reg [31:0] arg;
	reg        go_idle;    // this byte's a CMD0 taken
	reg        restart;    // a read or write waiting for the host's last transfer to end
	reg [31:0] lba_next;   // its sector
	reg        wr_due;     // a buffer written, to go to the host
	reg        idle;       // R1's idle bit
	reg [15:0] crc;        // the data block's CRC16
	reg        crc_hi;     // its first byte going

	go_idle = 0;

	ack[1:0] <= {ack[0],sd_ack};
	if(ack[1] == ack[0]) ack[2] <= ack[1];

	if(~ack[2] &  ack[1]) {sd_rd,sd_wr} <= 0;
	if( ack[2] & ~ack[1]) begin
		sd_buf <= sd_buf + 1'd1;
		sd_lba <= sd_lba + 1;
	end

	buffer_wr <= 0;

	if(reset) begin
		bit_cnt     <= 0;
		byte_cnt    <= '1;
		miso        <= '1;
		cmd         <= 0;
		sd_wr 		<= 0;
		sd_rd 		<= 0;
		read_state  <= RD_STATE_IDLE;
		write_state <= WR_STATE_IDLE;
		pref_state  <= PREF_STATE_IDLE;
		restart     <= 0;
		wr_due      <= 0;
		idle        <= 1;
	end
	else begin

		// A read or write starts once the host's last transfer has ended.
		// One that a command given up on left (the card deselected
		// mid-read, then CMD0; CMD12 after a read-ahead) lands in its own
		// buffer, takes sd_buf past it, and isn't looked at.  sd_lba stays
		// put while a request is out: the host reads it any time before
		// its ack.
		if(restart && !(sd_rd | sd_wr | sd_ack | |ack)) begin
			restart <= 0;
			sd_lba  <= lba_next;
		end
		if(wr_due && !restart) begin
			wr_due <= 0;
			sd_wr  <= 1;
		end

		if(buffer_wr) begin
			if(~&buffer_ptr) buffer_ptr <= buffer_ptr + 1'd1;
			else begin
				spi_buf <= spi_buf + 1'd1;
				wr_due <= 1;
			end
		end

		case(pref_state)
			PREF_STATE_IDLE:
				if(!restart && ((sd_buf - spi_buf) <= 1) && (read_state != RD_STATE_IDLE) && (cmd == 17 || cmd == 18)) begin
					sd_rd <= 1;
					pref_state <= PREF_STATE_RD;
				end

			PREF_STATE_RD:
				if(read_state == RD_STATE_IDLE) begin
					pref_state <= PREF_STATE_IDLE;
				end
				else if(ack[2] & ~ack[1]) begin
					pref_state <= (cmd == 18) ? PREF_STATE_IDLE : PREF_STATE_FINISH;
				end

			PREF_STATE_FINISH:
				if(read_state == RD_STATE_IDLE) begin
					pref_state <= PREF_STATE_IDLE;
				end
		endcase

		old_sck <= sck;
		if(ss) begin
			bit_cnt  <= 0;
			byte_cnt <= '1;
			miso     <= '1;
		end
		else if(old_sck & ~sck) begin
			miso <= '1;				// default: send 1's (busy/wait)
			if(byte_cnt >= NCR) {miso,reply} <= {reply, {SZ{1'b1}}};

			// ---------- read state machine processing -------------
			case(read_state)
				RD_STATE_IDLE: ;

				// the data after R1, or after ACMD13's R2
				RD_STATE_START: begin
					if(byte_cnt == ((cmd == 13) ? NCR + 1 : NCR) && last_bit)
						read_state <= (cmd == 17 || cmd == 18) ? RD_STATE_WAIT_IO : RD_STATE_SEND_TOKEN;
				end

				// waiting for io controller to return data
				RD_STATE_WAIT_IO: begin
					if(!restart && sd_buf != spi_buf && last_bit) read_state <= RD_STATE_SEND_TOKEN;
				end

				// send data token
				RD_STATE_SEND_TOKEN: begin
					miso <= DATA_TOKEN[~bit_cnt -:SZ];
					crc  <= 0;
					if(last_bit) begin
						read_state <= RD_STATE_SEND_DATA;   // next: send data
						buffer_ptr <= 0;
					end
				end

				// send data
				RD_STATE_SEND_DATA: begin

					miso <= data_bit;
					crc  <= crc16_bit(crc, data_bit);

					if(last_bit) begin
						// the block sent: its CRC16 next
						if(data_end) begin
							read_state <= RD_STATE_SEND_CRC;
							crc_hi <= 1;
						end

						// not done yet -> trigger read of next data byte
						else buffer_ptr <= buffer_ptr + 1'd1;
					end
				end

				// send the CRC16, then the next block (CMD18) or done
				RD_STATE_SEND_CRC: begin
					miso <= crc[15];
					crc  <= {crc[14:0], 1'b0};
					if(last_bit) begin
						crc_hi <= 0;
						if(!crc_hi) begin
							if(cmd == 18) begin
								read_state <= RD_STATE_WAIT_M;
								wait_m_cnt <= 0;
							end
							else read_state <= RD_STATE_IDLE;
						end
					end
				end

				RD_STATE_WAIT_M: begin
					if(last_bit) begin
						wait_m_cnt <= wait_m_cnt + 1'd1;
						if(&wait_m_cnt) begin
							spi_buf <= spi_buf + 1'd1;
							read_state <= RD_STATE_WAIT_IO;
						end
					end
				end
			endcase

			// ------------------ write support ----------------------
			// send write data response
			if(write_state == WR_STATE_SEND_DRESP) miso <= WRITE_DATA_RESPONSE[~bit_cnt -:SZ];

			// busy after write until the io controller sends ack
			if(write_state == WR_STATE_BUSY) miso <= 0;
		end
		else if(~old_sck & sck) begin

			sbuf[6:0] <= {sbuf[5:0],mosi[0]};
			bit_cnt <= bit_cnt + SZ[2:0];

			if(last_bit) begin
				// finished reading one byte
				// byte counter runs against 15 byte boundary
				if(~&byte_cnt) byte_cnt <= byte_cnt + 1'd1;

				// byte_cnt > 6 -> complete command received
				// first byte of valid command is 01xxxxxx
				// don't accept new commands once a write or read command has been accepted,
				// but CMD0, which resets the card whatever its state (SD Physical Layer
				// Simplified Specification, 4.2.1 Card Reset), outside a data block
				go_idle = byte_cnt > 5 && ibuf == 8'h40 &&
						(write_state == WR_STATE_IDLE || write_state == WR_STATE_EXP_DTOKEN || write_state == WR_STATE_BUSY);
				if(byte_cnt > 5 &&
						((write_state == WR_STATE_IDLE && read_state == RD_STATE_IDLE && ibuf[7:6] == 1) || 
						(read_state != RD_STATE_IDLE && ibuf == 8'h4c) || go_idle)) begin
					byte_cnt <= 0;
					cmd      <= ibuf[5:0];
					cmd55    <= (cmd == 55); // set cmd55 flag if previous command was 55
					if(ibuf[5:0] == 12 || go_idle) read_state <= RD_STATE_IDLE;
				end

				// parse additional command bytes
				if(byte_cnt == 0) arg[31:24] <= ibuf;
				if(byte_cnt == 1) arg[23:16] <= ibuf;
				if(byte_cnt == 2) arg[15:8]  <= ibuf;
				if(byte_cnt == 3) arg[7:0]   <= ibuf;

				// last byte (crc) received, evaluate
				if(byte_cnt == 4) begin

					// default:
					reply <= {7'h02, idle, 32'hFFFFFFFF}; // illegal command

					case(cmd)
						// CMD0: GO_IDLE_STATE
						 0: begin reply[39:32] <= 1; idle <= 1; end

						// CMD1: SEND_OP_COND
						 1: begin reply[39:32] <= 0; idle <= 0; end

						// CMD6: SWITCH_FUNC, its status block after R1
						 6: if(!cmd55) begin
								reply[39:32] <= {7'd0, idle};
								read_state <= RD_STATE_START;
							end

						// CMD8: SEND_IF_COND (V2 only)
						 8: reply <= {7'd0, idle, 32'h000001AA};

						// CMD9: SEND_CSD
						 9,
						// CMD10: SEND_CID
						10: begin
								reply[39:32] <= {7'd0, idle};
								read_state <= RD_STATE_START;
							end

						// CMD12: STOP_TRANSMISSION 
						12: reply[39:32] <= {7'd0, idle};
						
						// CMD13: SEND_STATUS, an R2; ACMD13: SD_STATUS, an R2 and the
						// status block
						13: begin
								reply[39:24] <= {7'd0, idle, 8'h00};
								if(cmd55) read_state <= RD_STATE_START;
							end

						// CMD16: SET_BLOCKLEN
						16: reply[39:32] <= {(arg == 512) ? 7'h00 : 7'h20, idle}; // we only support a block size of 512

						// CMD17: READ_SINGLE_BLOCK
						17,
						// CMD18: READ_MULTIPLE
						18: begin
								reply[39:32] <= {7'd0, idle};
								read_state <= RD_STATE_START;
								spi_buf <= sd_buf + (sd_rd | sd_wr | sd_ack | |ack);
								lba_next <= csd_sdhc ? arg : {9'd0, arg[31:9]};
								restart <= 1;
							end

						// ACMD23:  SET_WR_BLK_ERASE_COUNT
						23: reply[39:32] <= {7'd0, idle};

						// CMD24: WRITE_BLOCK
						24,
						// CMD25: WRITE_MULTIPLE
						25: begin
								reply[39:32] <= {7'd0, idle};
								write_state <= WR_STATE_EXP_DTOKEN;  // expect data token
								spi_buf <= sd_buf + (sd_rd | sd_wr | sd_ack | |ack);
								lba_next <= csd_sdhc ? arg : {9'd0, arg[31:9]};
								restart <= 1;
							end

						// ACMD41: APP_SEND_OP_COND
						41: if(cmd55) begin reply[39:32] <= 0; idle <= 0; end   // ok, initialised

						// ACMD51: SEND_SCR, the SCR after R1
						51: if(cmd55) begin
								reply[39:32] <= {7'd0, idle};
								read_state <= RD_STATE_START;
							end

						// CMD55: APP_COND
						55: reply[39:32] <= {7'd0, idle};

						// CMD58: READ_OCR: powered up, CCS, 2.7-3.6 V
						58: reply <= { 7'd0, idle, 1'b1, csd_sdhc, 6'd0, 9'h1FF, 15'd0 };

						// CMD59: CRC_ON_OFF
						59: reply[39:32] <= {7'd0, idle};
					endcase
				end

					// ---------- handle write -----------
				case(write_state)
					// do nothing in idle state
					WR_STATE_IDLE: ;

					// waiting for data token
					WR_STATE_EXP_DTOKEN: begin
						buffer_ptr <= 0;
						if(cmd == 24) begin
							if(ibuf == DATA_TOKEN)       write_state <= WR_STATE_RECV_DATA;
						end
						else begin
							if(ibuf == DATA_TOKEN_CMD25) write_state <= WR_STATE_RECV_DATA;
							if(ibuf == STOP_TRAN)        write_state <= WR_STATE_IDLE;
						end
					end

					// transfer 512 bytes
					WR_STATE_RECV_DATA: begin
						// push one byte into local buffer
						buffer_wr  <= 1;
						buffer_din <= ibuf;

						// all bytes written?
						if(&buffer_ptr) write_state <= WR_STATE_RECV_CRC0;
					end

					// transfer 1st crc byte
					WR_STATE_RECV_CRC0:
						write_state <= WR_STATE_RECV_CRC1;

					// transfer 2nd crc byte
					WR_STATE_RECV_CRC1:
						write_state <= WR_STATE_SEND_DRESP;

					// send data response
					WR_STATE_SEND_DRESP:
						write_state <= WR_STATE_BUSY;

					// wait for io controller to accept data
					WR_STATE_BUSY:
						if(spi_buf == sd_buf) write_state <= (cmd == 25) ? WR_STATE_EXP_DTOKEN : WR_STATE_IDLE;
				endcase

				if(go_idle) begin
					write_state <= WR_STATE_IDLE;
					wr_due      <= 0;
				end
			end
		end
	end
end

endmodule
