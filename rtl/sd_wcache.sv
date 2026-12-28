// SPDX-License-Identifier: GPL-3.0-or-later
// sd_wcache.sv  -  the SD card's sectors written behind and read ahead,
// between rtl/skinkmax_sd_card.sv (the core's card, the guest) and hps_io's slot
// (Main, the host). From Skink 2's core, whose numbers these are.
//
// Writes.  Main opens a mounted image O_SYNC on a card mounted `sync`:
// each sector written takes ~7 ms to come back, and a FAT driver (Skink
// 2's X16 KERNAL) writes a FAT sector, its copy and FSInfo for each data
// sector (BSAVE: 108 writes for two small files, 81 of them to three
// sectors).  So a
// sector the guest writes is taken here at once, the guest told it's
// written, and it goes to Main after:
//
//  * SLOTS sectors held here.  A write to a sector held overwrites it,
//    unless Main is taking it that moment: then it takes a slot of its own
//    and the old copy isn't looked at again.
//  * held sectors go to Main as a run of consecutive sectors, one request
//    (hps_io's sd_blk_cnt): the lowest first, then those after it.  Main
//    takes a write's bytes and only then spends its ~7 ms; so the run
//    stays open, growing and rewritten, till Main starts taking it, and
//    hps_io's byte count says afterwards how many sectors it took.
//  * a write waits only when every slot is full.
//
// Reads.  Each request to Main costs a round trip through its poll loop
// (measured on the MiSTer, demo/SDTIME.PRG: 1000 CMD17s one after another
// 83 jiffies, the same 1000 by one CMD18 72), and the KERNAL reads a
// sector at a time (R49: CMD17 only).  So a read Main must answer asks
// for WSEC sectors from the guest's on (Main's own read buffer is 16K,
// user_io.cpp UIO_BUFFER_SIZE), into one of WINS windows here:
//
//  * a read of a sector held for writing is answered from its slot; else
//    from a window that has it, once its bytes are in (the guest's sector
//    comes first in its window, and is answered while the rest come);
//    else Main is asked: into the window it follows on from, if one ends
//    just before it (a file read on replaces itself, and keeps out of the
//    window its FAT sector is in), else into the window used longest ago.
//  * sd_card holds its sector while it asks (and starts a new command
//    only once its last request is answered), and Main reads it with the
//    request, before answering: so the window is labelled with the sector
//    asked for.
//  * a window is dropped when a run of writes over any of its sectors has
//    gone to Main (till then the slots answer for them), and when a new
//    image is mounted.
//  * reads come before writes.
//
// What's held for writing is lost if the power goes or another core is
// loaded before it's sent: the user chose that over waiting (2026-12-05).
//
// The slots' memory has one read port: the guest's reads and the host's
// take turns, a cycle each, the host's byte ready within five cycles of
// its address moving.  Main's strobes are further apart than that
// (sys_top's io_clk handshake: an ARM write and read each).  A sector
// rewritten while Main is taking it is sent again after.  Both memories
// are M10Ks, 4 each, now the ROM is in SDRAM (334 of 553 used,
// 2026-12-06).  As MLABs they cost ALMs, and the write address's hold into
// the MLAB's own address register failed at -40 C by 0.09 ns: an M10K
// registers its address in the block.
//
// The lookups go one slot a cycle (Skink Max, 2026-12-13): the guest's
// sector against the slots, the sector after the run's last, the lowest
// sector waiting, and the slots freed after a run.  Done all at once over 32
// slots they took 4,700 ALMs, a ninth of the chip; a sector's bytes take 512
// cycles and Main's round trip milliseconds, so the 34 cycles a lookup takes
// now are lost in them.  The slots' sectors are in two small RAMs written
// alike, one read by the guest's lookup and one by the host's.  A slot's
// sector is written the cycle it becomes one to look at, and a lookup only
// believes a slot it could look at when it asked for the sector, so it
// never compares a sector being written.
module sd_wcache #(
	parameter int SLOTS = 8,                // write slots: a power of two, 2 to 32
	parameter int WINS  = 2,                // read windows: 1 or more
	parameter int WSEC  = 4                 // a window's sectors: a power of two, 2 to 16
)(
	input  logic        clk,                // hps_io's and sd_card's
	input  logic        img_mounted,

	// the guest: sd_card's side of hps_io
	input  logic [31:0] g_lba,
	input  logic        g_rd,
	input  logic        g_wr,
	output logic        g_ack,
	output logic  [8:0] g_buff_addr,
	output logic  [7:0] g_buff_dout,
	input  logic  [7:0] g_buff_din,
	output logic        g_buff_wr,

	// the host: hps_io's slot
	output logic [31:0] h_lba,
	output logic        h_rd,
	output logic        h_wr,
	output logic  [5:0] h_blk_cnt,
	input  logic        h_ack,
	input  logic [13:0] h_buff_addr,
	input  logic  [7:0] h_buff_dout,
	output logic  [7:0] h_buff_din,
	input  logic        h_buff_wr
);
	localparam int SW = $clog2(SLOTS);
	localparam int VW = WINS > 1 ? $clog2(WINS) : 1;
	localparam int OW = $clog2(WSEC);

	// ---- the slots ----
	logic          s_valid [SLOTS];         // holds a sector
	logic          s_fly   [SLOTS];         // in the run
	logic          s_old   [SLOTS];         // a newer copy in another slot
	logic          s_cap   [SLOTS];         // being written by the guest
	logic          s_torn  [SLOTS];         // rewritten while Main took it

	// their sectors, the guest's lookup's copy and the host's
	(* ramstyle = "M10K, no_rw_check" *) logic [31:0] lba_g [0:SLOTS-1];
	(* ramstyle = "M10K, no_rw_check" *) logic [31:0] lba_h [0:SLOTS-1];

	(* ramstyle = "M10K, no_rw_check" *) logic [7:0] mem [0:SLOTS*512-1];
	logic [SW+8:0] wa;
	logic  [7:0]   wd;
	logic          we;
	always_ff @(posedge clk) if (we) mem[wa] <= wd;

	// the read port, the guest's and the host's in turn
	logic          phase = 1'b0;
	logic [SW+8:0] ra_g, ra_h;
	logic  [7:0]   q, q_g, q_h;
	logic          q_is_h;
	always_ff @(posedge clk) begin
		phase  <= ~phase;
		q      <= mem[phase ? ra_h : ra_g];
		q_is_h <= phase;
		if (q_is_h) q_h <= q; else q_g <= q;
	end

	// ---- the windows ----
	logic          w_valid [WINS];
	logic [31:0]   w_lba   [WINS];          // its first sector
	logic  [5:0]   w_count     [WINS];          // the sectors it has
	logic [15:0]   w_used  [WINS];          // `tick` when last read
	logic [15:0]   tick;
	logic          filling;                 // Main sending, into fill_w
	logic [VW-1:0] fill_w;
	logic  [5:0]   fill_count;                  // the sectors in so far
	assign fill_count = {1'b0, h_buff_addr[13:9]};

	// Main writes, the guest reads sectors already in
	(* ramstyle = "M10K, no_rw_check" *) logic [7:0] wmem [0:WINS*WSEC*512-1];
	logic [VW+OW+8:0] wm_ra;
	logic  [7:0]      wm_q;
	always_ff @(posedge clk) begin
		if (filling && h_ack && h_buff_wr) wmem[{fill_w, h_buff_addr[OW+8:0]}] <= h_buff_dout;
		wm_q <= wmem[wm_ra];
	end

	// ---- the run ----
	logic [SW-1:0] run [SLOTS];             // its slots, in sector order
	logic [SW:0]   run_count;
	logic [31:0]   run_lo;                  // its first sector
	logic [31:0]   run_next;                // the sector after its last
	logic          run_acked;               // Main is taking it

	// ---- looking up ----
	// The guest's: its sector against each slot that holds one (and isn't a
	// copy superseded), a slot a cycle, the sector the cycle after it's
	// asked for.  `hit` is the slot found, if it still holds the sector.
	logic [SW:0]   gl_i;                    // the slot to ask for next
	logic          gl_v, gl_e;              // a slot's sector in, and could it hit
	logic [SW-1:0] gl_s;                    // which slot
	logic [31:0]   gl_q;
	logic          gl_hit;                  // found
	logic [SW-1:0] hit_slot;
	logic          hit, hit_fly;            // the guest's sector, held
	always_ff @(posedge clk) gl_q <= lba_g[gl_i[SW-1:0]];
	assign hit     = gl_hit && s_valid[hit_slot] && !s_old[hit_slot];
	assign hit_fly = s_fly[hit_slot];

	// The host's: a slot waiting to go to Main (held, not in the run, not a
	// copy superseded, not being written), a slot a cycle, for the lowest
	// sector waiting and then for the sector after the run's last
	logic          waiting [SLOTS];
	always_comb
		for (int i = 0; i < SLOTS; i++)
			waiting[i] = s_valid[i] && !s_fly[i] && !s_old[i] && !s_cap[i];
	logic [SW:0]   hl_i;
	logic          hl_v, hl_e;
	logic [SW-1:0] hl_s;
	logic [31:0]   hl_q;
	always_ff @(posedge clk) hl_q <= lba_h[hl_i[SW-1:0]];
	logic          hl_ok;                   // the slot in still waiting
	assign hl_ok = hl_v && hl_e && waiting[hl_s];
	logic          nxt;                     // run_next, held and waiting
	assign nxt = hl_ok && hl_q == run_next;

	logic          free;                    // a slot free
	logic [SW-1:0] free_slot;
	always_comb begin
		free = 1'b0; free_slot = '0;
		for (int i = SLOTS - 1; i >= 0; i--)
			if (!s_valid[i]) begin free = 1'b1; free_slot = SW'(i); end
	end

	// the guest's sector in a window: in (wh), or on its way (ww)
	logic [31:0]   w_off [WINS];
	logic [16:0]   w_age [WINS];
	logic          wh, ww;
	logic [VW-1:0] wh_w;
	logic [OW-1:0] wh_off;
	logic [VW-1:0] victim;                  // the window to fill next
	logic [16:0]   victim_age;
	always_comb begin
		wh = 1'b0; ww = 1'b0; wh_w = '0; wh_off = '0;
		victim = '0; victim_age = '0;
		for (int v = 0; v < WINS; v++) begin
			w_off[v] = g_lba - w_lba[v];
			w_age[v] = w_valid[v] ? {1'b0, 16'(tick - w_used[v])} : 17'h10000;
			if (w_valid[v] && w_off[v] < WSEC) begin
				if (filling && fill_w == VW'(v)) begin
					if (w_off[v] < 32'(fill_count)) begin
						wh = 1'b1; wh_w = VW'(v); wh_off = OW'(w_off[v]);
					end else
						ww = 1'b1;
				end else if (w_off[v] < 32'(w_count[v])) begin
					wh = 1'b1; wh_w = VW'(v); wh_off = OW'(w_off[v]);
				end
			end
			if (w_age[v] > victim_age) begin victim = VW'(v); victim_age = w_age[v]; end
		end
		for (int v = 0; v < WINS; v++)
			if (w_valid[v] && !(filling && fill_w == VW'(v)) && w_off[v] == 32'(w_count[v]))
				victim = VW'(v);
	end

	// ---- the guest ----
	typedef enum logic [2:0] { G_IDLE, G_LOOK, G_ASK, G_CAP, G_HIT, G_WIN, G_GAP } g_t;
	g_t            gs = G_IDLE;
	logic [SW-1:0] g_slot, g_old_slot;
	logic          g_supersede;
	logic [VW-1:0] g_win;
	logic [OW-1:0] g_off;
	logic [11:0]   g_cycle;                     // cycles into the sector
	logic [2:0]    g_gap;
	logic [8:0]    g_addr;
	logic          g_out_wr;

	// a read Main must answer
	logic          rd_req;
	assign rd_req = gs == G_ASK && g_rd && !g_wr && !hit && !wh && !ww;

	// ---- the host ----
	typedef enum logic [2:0] { H_IDLE, H_PICK, H_WR, H_WR_XFER, H_FREE, H_RD, H_RD_XFER } h_t;
	h_t            hs = H_IDLE;
	logic          pick_any;
	logic [SW-1:0] pick_slot;
	logic [31:0]   pick_lba;
	logic [SW:0]   free_k;                  // the run's slot to free next
	logic [SW+1:0] took_count;                  // `took`, when Main finished
	logic          h_ack_d;
	logic [SW+1:0] took;                    // sectors Main took: its byte count / 512
	// (hps_io's address stops at 16383, so all 16K, 32 sectors, shows as
	// all ones)
	assign took = &h_buff_addr ? (SW+2)'(32) : (SW+2)'(h_buff_addr[13:9]);

	assign g_ack       = gs == G_CAP || gs == G_HIT || gs == G_WIN;
	assign g_buff_addr = g_addr;
	assign g_buff_dout = gs == G_WIN ? wm_q : q_g;
	assign g_buff_wr   = g_out_wr;

	// a slot's sector, written as the guest's sector ends: on the edge the
	// slot becomes one the lookups look at (G_CAP below)
	logic lba_we;
	assign lba_we = gs == G_CAP && g_cycle == 12'd512;
	always_ff @(posedge clk)
		if (lba_we) begin
			lba_g[g_slot] <= g_lba;
			lba_h[g_slot] <= g_lba;
		end

	assign ra_h       = {run[h_buff_addr[SW+8:9]], h_buff_addr[8:0]};
	assign h_buff_din = q_h;

	always_ff @(posedge clk) begin
		we       <= 1'b0;
		g_out_wr <= 1'b0;
		h_ack_d  <= h_ack;

		// ---- guest ----
		case (gs)
			G_IDLE:
				if (g_wr || g_rd) begin
					gl_i <= '0; gl_v <= 1'b0; gl_hit <= 1'b0;
					gs <= G_LOOK;
				end

			// each slot's sector, the cycle after it's asked for
			G_LOOK: begin
				gl_v <= gl_i < SLOTS;
				gl_s <= gl_i[SW-1:0];
				gl_e <= s_valid[gl_i[SW-1:0]] && !s_old[gl_i[SW-1:0]];
				if (gl_i < SLOTS) gl_i <= gl_i + 1'd1;
				if (gl_v && gl_e && gl_q == g_lba) begin
					gl_hit <= 1'b1; hit_slot <= gl_s;
				end
				if (gl_i == SLOTS && !gl_v) gs <= G_ASK;
			end

			G_ASK:
				if (!g_wr && !g_rd) gs <= G_IDLE;
				else if (g_wr) begin
					if (hit && !(hit_fly && run_acked)) begin       // in place
						g_slot <= hit_slot; g_supersede <= 1'b0;
						s_cap[hit_slot] <= 1'b1;
						gs <= G_CAP; g_cycle <= '0; g_addr <= '0;
					end else if (free) begin                        // a slot of its own
						g_slot <= free_slot;
						g_supersede <= hit; g_old_slot <= hit_slot;
						s_valid[free_slot] <= 1'b1;
						s_old[free_slot]   <= 1'b1;     // not looked at till it's in
						s_fly[free_slot]   <= 1'b0;
						s_torn[free_slot]  <= 1'b0;
						s_cap[free_slot]   <= 1'b1;
						gs <= G_CAP; g_cycle <= '0; g_addr <= '0;
					end
				end else if (g_rd) begin
					if (hit) begin
						g_slot <= hit_slot;
						gs <= G_HIT; g_cycle <= '0;
					end else if (wh) begin
						g_win <= wh_w; g_off <= wh_off;
						w_used[wh_w] <= tick; tick <= tick + 1'd1;
						gs <= G_WIN; g_cycle <= '0;
					end                         // else rd_req, or its bytes on their way
				end

			// sd_card's buffer registers its address, its output not: an
			// address's byte is there the cycle after
			G_CAP: begin
				if (g_addr != 9'h1FF) g_addr <= g_addr + 1'd1;
				g_cycle <= g_cycle + 1'd1;
				if (g_cycle >= 1) begin
					we <= 1'b1;
					wa <= {g_slot, 9'(g_cycle - 1)};
					wd <= g_buff_din;
				end
				if (s_fly[g_slot] && run_acked) s_torn[g_slot] <= 1'b1;
				if (g_cycle == 12'd512) begin
					s_old[g_slot] <= 1'b0;
					s_cap[g_slot] <= 1'b0;
					if (g_supersede) s_old[g_old_slot] <= 1'b1;
					gs <= G_GAP; g_gap <= '0;
				end
			end

			// the slot's bytes into sd_card's buffer: four cycles a byte
			// (the read port is ours each other cycle), ack held past the last
			G_HIT: begin
				g_cycle  <= g_cycle + 1'd1;
				ra_g <= {g_slot, g_cycle[10:2]};
				if (g_cycle[11]) begin
					gs <= G_GAP; g_gap <= '0;
				end else if (g_cycle[1:0] == 2'd3) begin
					g_addr   <= g_cycle[10:2];
					g_out_wr <= 1'b1;
				end
			end

			// the window's bytes into sd_card's buffer: two cycles a byte,
			// ack held past the last
			G_WIN: begin
				g_cycle   <= g_cycle + 1'd1;
				wm_ra <= {g_win, g_off, g_cycle[9:1]};
				if (g_cycle[10]) begin
					gs <= G_GAP; g_gap <= '0;
				end else if (g_cycle[0]) begin
					g_addr   <= g_cycle[9:1];
					g_out_wr <= 1'b1;
				end
			end

			// sd_card sees ack low, and drops its request, before the next
			G_GAP: begin
				g_gap <= g_gap + 1'd1;
				if (&g_gap) gs <= G_IDLE;
			end
			default: gs <= G_IDLE;
		endcase

		// ---- host ----
		case (hs)
			H_IDLE:
				if (rd_req) begin
					fill_w <= victim;
					w_valid[victim] <= 1'b0;
					h_lba <= g_lba; h_blk_cnt <= 6'(WSEC - 1); h_rd <= 1'b1;
					hs <= H_RD;
				end else begin
					hl_i <= '0; hl_v <= 1'b0; pick_any <= 1'b0;
					hs <= H_PICK;
				end

			// the lowest sector waiting: each slot's, the cycle after it's
			// asked for
			H_PICK:
				if (rd_req) hs <= H_IDLE;
				else begin
					hl_v <= hl_i < SLOTS;
					hl_s <= hl_i[SW-1:0];
					hl_e <= waiting[hl_i[SW-1:0]];
					if (hl_i < SLOTS) hl_i <= hl_i + 1'd1;
					if (hl_ok && (!pick_any || hl_q < pick_lba)) begin
						pick_any <= 1'b1; pick_slot <= hl_s; pick_lba <= hl_q;
					end
					if (hl_i == SLOTS && !hl_v) begin
						if (pick_any) begin
							run[0]    <= pick_slot;
							run_count     <= 1;
							run_lo    <= pick_lba;
							run_next  <= pick_lba + 1;
							run_acked <= 1'b0;
							s_fly[pick_slot] <= 1'b1;
							h_lba     <= pick_lba;
							h_blk_cnt <= '0;
							h_wr      <= 1'b1;
							hl_i <= '0; hl_v <= 1'b0;
							hs <= H_WR;
						end else
							hs <= H_IDLE;
					end
				end

			// asked; the sectors after it join till Main starts, the slots
			// looked at round and round, one a cycle
			H_WR: begin
				hl_v <= 1'b1;
				hl_s <= hl_i[SW-1:0];
				hl_e <= waiting[hl_i[SW-1:0]];
				hl_i <= (SW+1)'(hl_i[SW-1:0] + 1'd1);
				if (h_ack) begin
					h_wr <= 1'b0; run_acked <= 1'b1;
					hs <= H_WR_XFER;
				end else if (nxt && run_count < SLOTS) begin
					run[run_count[SW-1:0]] <= hl_s;
					run_count     <= run_count + 1'd1;
					run_next  <= run_next + 1;
					h_blk_cnt <= 6'(run_count);
					s_fly[hl_s] <= 1'b1;
				end
			end

			// Main's done.  Windows over any of the run's sectors are
			// dropped: they may have been read before it
			H_WR_XFER:
				if (h_ack_d && !h_ack) begin
					for (int v = 0; v < WINS; v++)
						if ({1'b0, w_lba[v]} < {1'b0, run_lo} + 33'(run_count)
							&& {1'b0, run_lo} < {1'b0, w_lba[v]} + 33'(WSEC))
							w_valid[v] <= 1'b0;
					took_count <= took;
					free_k <= '0;
					hs <= H_FREE;
				end

			// the sectors it took are free, unless rewritten meanwhile; the
			// rest wait for the next run.  A slot a cycle
			H_FREE:
				if (free_k < run_count) begin
					if (((SW+2)'(free_k) < took_count && !s_torn[run[free_k[SW-1:0]]])
						|| s_old[run[free_k[SW-1:0]]]) begin
						s_valid[run[free_k[SW-1:0]]] <= 1'b0;
						s_old[run[free_k[SW-1:0]]]   <= 1'b0;
					end
					s_fly[run[free_k[SW-1:0]]]  <= 1'b0;
					s_torn[run[free_k[SW-1:0]]] <= 1'b0;
					free_k <= free_k + 1'd1;
				end else begin
					run_acked <= 1'b0;
					hs <= H_IDLE;
				end

			// asked
			H_RD:      if (h_ack) begin
						   h_rd <= 1'b0;
						   w_lba[fill_w]   <= h_lba;
						   w_count[fill_w]     <= 6'(WSEC);
						   w_used[fill_w]  <= tick;
						   w_valid[fill_w] <= 1'b1;
						   filling <= 1'b1;
						   hs <= H_RD_XFER;
					   end
			H_RD_XFER: if (h_ack_d && !h_ack) begin
						   w_count[fill_w] <= fill_count;
						   filling <= 1'b0;
						   hs <= H_IDLE;
					   end
			default:   hs <= H_IDLE;
		endcase

		if (img_mounted) begin
			for (int i = 0; i < SLOTS; i++) begin
				s_valid[i] <= 1'b0; s_fly[i] <= 1'b0; s_old[i] <= 1'b0;
				s_cap[i] <= 1'b0; s_torn[i] <= 1'b0;
			end
			for (int v = 0; v < WINS; v++) w_valid[v] <= 1'b0;
		end
	end

	initial begin
		for (int i = 0; i < SLOTS; i++) begin
			s_valid[i] = 1'b0; s_fly[i] = 1'b0; s_old[i] = 1'b0;
			s_cap[i] = 1'b0; s_torn[i] = 1'b0;
		end
		for (int v = 0; v < WINS; v++) begin
			w_valid[v] = 1'b0; w_lba[v] = '0; w_count[v] = '0; w_used[v] = '0;
		end
		h_rd = 1'b0; h_wr = 1'b0; h_blk_cnt = '0; h_lba = '0;
		run_acked = 1'b0; run_count = '0; filling = 1'b0; tick = '0;
		gl_hit = 1'b0; gl_v = 1'b0; hl_v = 1'b0;
	end
endmodule
