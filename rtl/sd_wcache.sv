// SPDX-License-Identifier: GPL-3.0-or-later
//============================================================================
// sd_wcache.sv  -  the SD card's sectors written behind and read ahead,
// between sys/sd_card.sv (the core's card, the guest) and hps_io's slot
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
//============================================================================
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
    logic [31:0]   s_lba   [SLOTS];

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
    logic  [5:0]   w_n     [WINS];          // the sectors it has
    logic [15:0]   w_used  [WINS];          // `tick` when last read
    logic [15:0]   tick;
    logic          filling;                 // Main sending, into fill_w
    logic [VW-1:0] fill_w;
    logic  [5:0]   fill_n;                  // the sectors in so far
    assign fill_n = {1'b0, h_buff_addr[13:9]};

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
    logic [SW:0]   run_n;
    logic [31:0]   run_lo;                  // its first sector
    logic [31:0]   run_next;                // the sector after its last
    logic          run_acked;               // Main is taking it

    // ---- looking up ----
    logic          hit, hit_fly;            // the guest's sector, held
    logic [SW-1:0] hit_slot;
    logic          free;                    // a slot free
    logic [SW-1:0] free_slot;
    logic          nxt;                     // run_next, held and waiting
    logic [SW-1:0] nxt_slot;
    always_comb begin
        hit = 1'b0; hit_slot = '0; hit_fly = 1'b0;
        free = 1'b0; free_slot = '0;
        nxt = 1'b0; nxt_slot = '0;
        for (int i = 0; i < SLOTS; i++) begin
            if (s_valid[i] && !s_old[i] && s_lba[i] == g_lba) begin
                hit = 1'b1; hit_slot = SW'(i); hit_fly = s_fly[i];
            end
            if (s_valid[i] && !s_fly[i] && !s_old[i] && !s_cap[i] && s_lba[i] == run_next) begin
                nxt = 1'b1; nxt_slot = SW'(i);
            end
        end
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
                    if (w_off[v] < 32'(fill_n)) begin
                        wh = 1'b1; wh_w = VW'(v); wh_off = OW'(w_off[v]);
                    end else
                        ww = 1'b1;
                end else if (w_off[v] < 32'(w_n[v])) begin
                    wh = 1'b1; wh_w = VW'(v); wh_off = OW'(w_off[v]);
                end
            end
            if (w_age[v] > victim_age) begin victim = VW'(v); victim_age = w_age[v]; end
        end
        for (int v = 0; v < WINS; v++)
            if (w_valid[v] && !(filling && fill_w == VW'(v)) && w_off[v] == 32'(w_n[v]))
                victim = VW'(v);
    end

    // ---- the guest ----
    typedef enum logic [2:0] { G_IDLE, G_CAP, G_HIT, G_WIN, G_GAP } g_t;
    g_t            gs = G_IDLE;
    logic [SW-1:0] g_slot, g_old_slot;
    logic          g_supersede;
    logic [VW-1:0] g_win;
    logic [OW-1:0] g_off;
    logic [11:0]   g_n;                     // cycles into the sector
    logic [2:0]    g_gap;
    logic [8:0]    g_addr;
    logic          g_out_wr;

    // a read Main must answer
    logic          rd_req;
    assign rd_req = gs == G_IDLE && g_rd && !g_wr && !hit && !wh && !ww;

    // ---- the host ----
    typedef enum logic [2:0] { H_IDLE, H_PICK, H_WR, H_WR_XFER, H_RD, H_RD_XFER } h_t;
    h_t            hs = H_IDLE;
    logic [SW:0]   pick_i;
    logic          pick_any;
    logic [SW-1:0] pick_slot;
    logic          h_ack_d;
    logic [SW+1:0] took;                    // sectors Main took: its byte count / 512
    // (hps_io's address stops at 16383, so all 16K, 32 sectors, shows as
    // all ones)
    assign took = &h_buff_addr ? (SW+2)'(32) : (SW+2)'(h_buff_addr[13:9]);

    assign g_ack       = gs == G_CAP || gs == G_HIT || gs == G_WIN;
    assign g_buff_addr = g_addr;
    assign g_buff_dout = gs == G_WIN ? wm_q : q_g;
    assign g_buff_wr   = g_out_wr;

    assign ra_h       = {run[h_buff_addr[SW+8:9]], h_buff_addr[8:0]};
    assign h_buff_din = q_h;

    always_ff @(posedge clk) begin
        we       <= 1'b0;
        g_out_wr <= 1'b0;
        h_ack_d  <= h_ack;

        // ---- guest ----
        case (gs)
            G_IDLE:
                if (g_wr) begin
                    if (hit && !(hit_fly && run_acked)) begin       // in place
                        g_slot <= hit_slot; g_supersede <= 1'b0;
                        s_cap[hit_slot] <= 1'b1;
                        gs <= G_CAP; g_n <= '0; g_addr <= '0;
                    end else if (free) begin                        // a slot of its own
                        g_slot <= free_slot;
                        g_supersede <= hit; g_old_slot <= hit_slot;
                        s_valid[free_slot] <= 1'b1;
                        s_old[free_slot]   <= 1'b1;     // not looked at till it's in
                        s_fly[free_slot]   <= 1'b0;
                        s_torn[free_slot]  <= 1'b0;
                        s_cap[free_slot]   <= 1'b1;
                        gs <= G_CAP; g_n <= '0; g_addr <= '0;
                    end
                end else if (g_rd) begin
                    if (hit) begin
                        g_slot <= hit_slot;
                        gs <= G_HIT; g_n <= '0;
                    end else if (wh) begin
                        g_win <= wh_w; g_off <= wh_off;
                        w_used[wh_w] <= tick; tick <= tick + 1'd1;
                        gs <= G_WIN; g_n <= '0;
                    end                         // else rd_req, or its bytes on their way
                end

            // sd_card's buffer registers its address, its output not: an
            // address's byte is there the cycle after
            G_CAP: begin
                if (g_addr != 9'h1FF) g_addr <= g_addr + 1'd1;
                g_n <= g_n + 1'd1;
                if (g_n >= 1) begin
                    we <= 1'b1;
                    wa <= {g_slot, 9'(g_n - 1)};
                    wd <= g_buff_din;
                end
                if (s_fly[g_slot] && run_acked) s_torn[g_slot] <= 1'b1;
                if (g_n == 12'd512) begin
                    s_lba[g_slot] <= g_lba;
                    s_old[g_slot] <= 1'b0;
                    s_cap[g_slot] <= 1'b0;
                    if (g_supersede) s_old[g_old_slot] <= 1'b1;
                    gs <= G_GAP; g_gap <= '0;
                end
            end

            // the slot's bytes into sd_card's buffer: four cycles a byte
            // (the read port is ours each other cycle), ack held past the last
            G_HIT: begin
                g_n  <= g_n + 1'd1;
                ra_g <= {g_slot, g_n[10:2]};
                if (g_n[11]) begin
                    gs <= G_GAP; g_gap <= '0;
                end else if (g_n[1:0] == 2'd3) begin
                    g_addr   <= g_n[10:2];
                    g_out_wr <= 1'b1;
                end
            end

            // the window's bytes into sd_card's buffer: two cycles a byte,
            // ack held past the last
            G_WIN: begin
                g_n   <= g_n + 1'd1;
                wm_ra <= {g_win, g_off, g_n[9:1]};
                if (g_n[10]) begin
                    gs <= G_GAP; g_gap <= '0;
                end else if (g_n[0]) begin
                    g_addr   <= g_n[9:1];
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
                    pick_i <= '0; pick_any <= 1'b0;
                    hs <= H_PICK;
                end

            // the lowest sector waiting
            H_PICK:
                if (rd_req) hs <= H_IDLE;
                else if (pick_i < SLOTS) begin
                    if (s_valid[pick_i[SW-1:0]] && !s_fly[pick_i[SW-1:0]] && !s_old[pick_i[SW-1:0]]
                        && !s_cap[pick_i[SW-1:0]]
                        && (!pick_any || s_lba[pick_i[SW-1:0]] < s_lba[pick_slot])) begin
                        pick_any <= 1'b1; pick_slot <= pick_i[SW-1:0];
                    end
                    pick_i <= pick_i + 1'd1;
                end else if (pick_any) begin
                    run[0]    <= pick_slot;
                    run_n     <= 1;
                    run_lo    <= s_lba[pick_slot];
                    run_next  <= s_lba[pick_slot] + 1;
                    run_acked <= 1'b0;
                    s_fly[pick_slot] <= 1'b1;
                    h_lba     <= s_lba[pick_slot];
                    h_blk_cnt <= '0;
                    h_wr      <= 1'b1;
                    hs <= H_WR;
                end else
                    hs <= H_IDLE;

            // asked; the sectors after it join till Main starts
            H_WR:
                if (h_ack) begin
                    h_wr <= 1'b0; run_acked <= 1'b1;
                    hs <= H_WR_XFER;
                end else if (nxt && run_n < SLOTS) begin
                    run[run_n[SW-1:0]] <= nxt_slot;
                    run_n     <= run_n + 1'd1;
                    run_next  <= run_next + 1;
                    h_blk_cnt <= 6'(run_n);
                    s_fly[nxt_slot] <= 1'b1;
                end

            // Main's done: the sectors it took are free, unless rewritten
            // meanwhile; the rest wait for the next run.  Windows over any
            // of them are dropped: they may have been read before it.
            H_WR_XFER:
                if (h_ack_d && !h_ack) begin
                    for (int k = 0; k < SLOTS; k++)
                        if (k < run_n) begin
                            if ((k < took && !s_torn[run[k]]) || s_old[run[k]]) begin
                                s_valid[run[k]] <= 1'b0; s_old[run[k]] <= 1'b0;
                            end
                            s_fly[run[k]]  <= 1'b0;
                            s_torn[run[k]] <= 1'b0;
                        end
                    for (int v = 0; v < WINS; v++)
                        if ({1'b0, w_lba[v]} < {1'b0, run_lo} + 33'(run_n)
                            && {1'b0, run_lo} < {1'b0, w_lba[v]} + 33'(WSEC))
                            w_valid[v] <= 1'b0;
                    run_acked <= 1'b0;
                    hs <= H_IDLE;
                end

            // asked
            H_RD:      if (h_ack) begin
                           h_rd <= 1'b0;
                           w_lba[fill_w]   <= h_lba;
                           w_n[fill_w]     <= 6'(WSEC);
                           w_used[fill_w]  <= tick;
                           w_valid[fill_w] <= 1'b1;
                           filling <= 1'b1;
                           hs <= H_RD_XFER;
                       end
            H_RD_XFER: if (h_ack_d && !h_ack) begin
                           w_n[fill_w] <= fill_n;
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
            s_cap[i] = 1'b0; s_torn[i] = 1'b0; s_lba[i] = '0;
        end
        for (int v = 0; v < WINS; v++) begin
            w_valid[v] = 1'b0; w_lba[v] = '0; w_n[v] = '0; w_used[v] = '0;
        end
        h_rd = 1'b0; h_wr = 1'b0; h_blk_cnt = '0; h_lba = '0;
        run_acked = 1'b0; run_n = '0; filling = 1'b0; tick = '0;
    end
endmodule
