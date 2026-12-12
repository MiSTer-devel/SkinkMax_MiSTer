// SPDX-License-Identifier: GPL-3.0-or-later
`timescale 1ns/1ps
// ============================================================================
// tb_sdwc -- rtl/sd_wcache.sv between the real sys/sd_card.sv and the real
// sys/hps_io.sv, with skinkmax_imgcard.sv's settings (32 slots, two
// windows of 16).  Skink2_MiSTer's sim/sdwc/tb_sdwc.sv, at its 100 MHz,
// with the long write below added.  Run by sim/sdwc.sh.
//
// The guest: an SPI master at 12.5 MHz (spi_sd_master100.sv's speed), mode
// 0 as sd_card shifts (out on SCK's fall, in on its rise), sending the SD
// spec's commands: CMD0, CMD8, ACMD41, then CMD17 and CMD18 reads, CMD24
// and CMD25 writes, CMD12, at random over a few sectors so writes land on
// sectors held, on their way, and next to each other.  (After CMD12 it
// waits for sd_card's read-ahead to be answered: see there.)
//
// The host: MiSTer's Main, as hps_io's own code has it: io_enable high for
// a command, a strobe a word, the first word the command; 0x16 (status:
// {1, blk_cnt, BLKSZ, disk, wr, rd}, then the LBA's two halves), 0x17 (the
// sector's bytes to the FPGA), 0x18 (the FPGA's bytes back, each strobe's
// answer the byte before).  Main is slow: reads take a while to come, and
// after each write it's busy (the image is O_SYNC) for longer.
//
// First, reads given up on: Main not answering yet (after a reset, as on a
// relaunch with the image mounted), the guest asks for a sector, gives up,
// and starts the card again (CMD0, the SD spec's reset from any state)
// and reads another; Main answers the first whenever it gets to it, at
// times swept across the second's command.
//
// Then the KERNAL's way of reading a file: CMD17 a sector at a time, one
// after another, a FAT sector between each eight; and a sector read,
// written, sent to Main, and read again.
//
// The truth: every sector read is what was written last (or the image's
// own), and once the queue is empty the image holds what was written last.
// Last, a long CMD25 with Main held till every slot is full: Main's next
// write must be all 32 sectors, 16K, at once (hps_io's address stops at
// 16383 there).
//
// PASS also needs writes to have finished much sooner than Main takes, and
// the file's reads to have been asked of Main a window at a time (WSEC
// sectors, u_wc's), the FAT sector once.
// ============================================================================
module tb_sdwc;
    logic clk = 0;
    always #5 clk = ~clk;                       // 100 MHz

    // ---- the parts ----
    logic        reset = 1;
    logic        mounted = 0;                   // Main's img_mounted, once at the start
    wire  [31:0] g_lba;
    wire         g_rd, g_wr, g_ack, g_buff_wr;
    wire   [8:0] g_buff_addr;
    wire   [7:0] g_buff_dout, g_buff_din;
    logic        ss = 1, sck = 0, mosi = 1;
    wire         miso;

    sd_card u_card (
        .clk_sys(clk), .reset(reset), .sdhc(1'b1),
        .img_mounted(mounted), .img_size(64'd67108864),
        .sd_lba(g_lba), .sd_rd(g_rd), .sd_wr(g_wr), .sd_ack(g_ack),
        .sd_buff_addr(g_buff_addr), .sd_buff_dout(g_buff_dout), .sd_buff_din(g_buff_din),
        .sd_buff_wr(g_buff_wr),
        .clk_spi(clk), .ss(ss), .sck(sck), .mosi(mosi), .miso(miso)
    );

    wire  [31:0] h_lba;
    wire         h_rd, h_wr;
    wire   [5:0] h_blk_cnt;
    wire   [0:0] h_ack;
    wire  [13:0] h_buff_addr;
    wire   [7:0] h_buff_dout, h_buff_din;
    wire         h_buff_wr;

    sd_wcache #(.SLOTS(32), .WINS(2), .WSEC(16)) u_wc (
        .clk(clk), .img_mounted(mounted),
        .g_lba(g_lba), .g_rd(g_rd), .g_wr(g_wr), .g_ack(g_ack),
        .g_buff_addr(g_buff_addr), .g_buff_dout(g_buff_dout), .g_buff_din(g_buff_din),
        .g_buff_wr(g_buff_wr),
        .h_lba(h_lba), .h_rd(h_rd), .h_wr(h_wr), .h_blk_cnt(h_blk_cnt), .h_ack(h_ack[0]),
        .h_buff_addr(h_buff_addr), .h_buff_dout(h_buff_dout), .h_buff_din(h_buff_din),
        .h_buff_wr(h_buff_wr)
    );

    logic [15:0] io_din = 0;
    logic        io_strobe = 0, io_enable = 0;
    wire  [45:0] hps_bus;
    assign hps_bus[31:16] = io_din;
    assign hps_bus[33]    = io_strobe;
    assign hps_bus[34]    = io_enable;
    assign hps_bus[35]    = 1'b0;
    wire  [31:0] lba_a [1];
    wire   [5:0] blk_a [1];
    wire   [7:0] din_a [1];
    assign lba_a[0] = h_lba;
    assign blk_a[0] = h_blk_cnt;
    assign din_a[0] = h_buff_din;

    hps_io #(.CONF_STR("TB;;"), .VDNUM(1)) u_hps (
        .clk_sys(clk), .HPS_BUS(hps_bus),
        .sd_lba(lba_a), .sd_blk_cnt(blk_a), .sd_rd(h_rd), .sd_wr(h_wr), .sd_ack(h_ack),
        .sd_buff_addr(h_buff_addr), .sd_buff_dout(h_buff_dout), .sd_buff_din(din_a),
        .sd_buff_wr(h_buff_wr),
        .ioctl_wait(1'b0)
    );

    // ---- the image and what was written ----
    typedef logic [7:0] sector_t [512];
    logic [7:0] image  [int][512];
    logic [7:0] shadow [int][512];
    function automatic logic [7:0] own(int lba, int i);   // a sector never written
        return 8'(lba * 7 + i * 13 + (i >> 4));
    endfunction
    function automatic logic [7:0] img_byte(int lba, int i);
        return image.exists(lba) ? image[lba][i] : own(lba, i);
    endfunction
    function automatic logic [7:0] want_byte(int lba, int i);
        return shadow.exists(lba) ? shadow[lba][i] : own(lba, i);
    endfunction

    int errors = 0;
    task automatic fail(string s);
        errors++;
        if (errors <= 20) $display("[ERR ] %0t: %s", $time, s);
    endtask

    // ---- Main ----
    bit main_hold = 0;                          // Main not answering yet
    int main_rd_reqs = 0;
    int main_reads = 0, main_writes = 0, main_runs = 0, main_sectors = 0, main_longest = 0;
    bit main_busy = 0;
    task automatic strobe(input logic [15:0] w, output logic [15:0] r);
        @(posedge clk) begin io_din <= w; io_strobe <= 1; end
        @(posedge clk) io_strobe <= 0;
        repeat ($urandom_range(6, 20)) @(posedge clk);  // sys_top's io_clk handshake
        r = hps_bus[15:0];
    endtask

    initial begin : main
        logic [15:0] st, lo, hi, x;
        @(negedge reset);
        forever begin
            repeat ($urandom_range(20, 300)) @(posedge clk);
            wait (!main_hold);
            io_enable <= 1;
            strobe(16'h16, st); strobe(0, x); strobe(0, lo); strobe(0, hi);
            io_enable <= 0;
            repeat (4) @(posedge clk);
            if (st[15] && (st[1] || st[0])) begin
                automatic int lba = {hi, lo};
                automatic int n = int'(st[14:9]) + 1;
`ifdef TRACE
                $display("%0t Main: %s %0d x%0d (st %h x %h lo %h hi %h, h_lba %0d)", $time, st[0] ? "read" : "write", lba, n, st, x, lo, hi, h_lba);
`endif
                main_busy = 1;
                if (st[0]) begin                     // a read
                    repeat ($urandom_range(200, 3000)) @(posedge clk);
                    io_enable <= 1;
                    strobe(16'h0017, x);
                    for (int s = 0; s < n; s++)
                        for (int i = 0; i < 512; i++) strobe(16'(img_byte(lba + s, i)), x);
                    io_enable <= 0;
                    main_reads += n; main_rd_reqs++;
                end else begin                       // a write
                    logic [7:0] got [512];
                    io_enable <= 1;
                    strobe(16'h0018, x);
                    for (int s = 0; s < n; s++) begin
                        for (int i = 0; i < 512; i++) begin
                            strobe(0, x);
                            got[i] = x[7:0];
                        end
                        image[lba + s] = got;
                    end
                    io_enable <= 0;
                    main_writes += n; main_runs++; main_sectors += n;
                    if (n > main_longest) main_longest = n;
                    repeat ($urandom_range(300000, 900000)) @(posedge clk);   // O_SYNC: 3-9 ms, as measured
                end
                main_busy = 0;
            end
        end
    end

    // ---- the guest ----
    task automatic spi(input logic [7:0] o, output logic [7:0] r);
        for (int b = 7; b >= 0; b--) begin
            mosi <= o[b];
            repeat (4) @(posedge clk);
            sck <= 1;
            @(posedge clk);
            r[b] = miso;
            repeat (3) @(posedge clk);
            sck <= 0;
        end
    endtask
    task automatic xfer(input logic [7:0] o);
        logic [7:0] r;
        spi(o, r);
    endtask

    task automatic command(input logic [5:0] c, input logic [31:0] arg, output logic [7:0] r1);
        logic [7:0] r, crc;
        ss <= 1; xfer(8'hFF); ss <= 0; xfer(8'hFF);
        crc = c == 0 ? 8'h95 : c == 8 ? 8'h87 : 8'hFF;
        xfer({2'b01, c}); xfer(arg[31:24]); xfer(arg[23:16]); xfer(arg[15:8]); xfer(arg[7:0]); xfer(crc);
        r1 = 8'hFF;
        for (int i = 0; i < 16 && r1 == 8'hFF; i++) spi(8'hFF, r1);
    endtask

    // a data token: $FE after any number of $FF
    task automatic token(output bit ok);
        logic [7:0] r;
        ok = 0;
        for (int i = 0; i < 200000; i++) begin
            spi(8'hFF, r);
            if (r == 8'hFE) begin ok = 1; return; end
            if (r != 8'hFF) return;
        end
    endtask

    task automatic read_data(input int lba);
        logic [7:0] r;
        for (int i = 0; i < 512; i++) begin
            spi(8'hFF, r);
            if (r !== want_byte(lba, i)) begin
                fail($sformatf("sector %0d byte %0d read %02x, written %02x", lba, i, r, want_byte(lba, i)));
                break;
            end
        end
        xfer(8'hFF); xfer(8'hFF);
    endtask

    int g_reads = 0, g_writes = 0;
    longint busy_total = 0, busy_most = 0;
    int writes_timed = 0;

    task automatic write_data(input int lba, input logic [7:0] token_byte);
        logic [7:0] d [512];
        logic [7:0] r;
        longint t0;
        for (int i = 0; i < 512; i++) d[i] = 8'($urandom);
        xfer(8'hFF); xfer(token_byte);
        for (int i = 0; i < 512; i++) xfer(d[i]);
        xfer(8'hFF); xfer(8'hFF);
        spi(8'hFF, r);
        if ((r & 8'h1F) != 8'h05) fail($sformatf("sector %0d: data response %02x", lba, r));
        t0 = $time;
        do spi(8'hFF, r); while (r == 8'h00);
        begin
            automatic longint t = ($time - t0) / 10;
            busy_total += t; writes_timed++;
            if (t > busy_most) busy_most = t;
        end
        shadow[lba] = d;
        g_writes++;
    endtask

    localparam int POOL = 24;           // the sectors used: 1000-1023
    localparam int BASE = 1000;
    localparam int FILE = 2000;         // the file read: 2000-2063
    localparam int FILE_N = 64;
    localparam int FAT = 1500;          // its FAT sector

    task automatic read17(input int lba);
        logic [7:0] r;
        bit ok;
        command(17, lba, r);
        if (r != 0) fail($sformatf("CMD17: %02x", r));
        token(ok);
        if (!ok) fail($sformatf("sector %0d: no data token", lba));
        else read_data(lba);
        g_reads++;
        ss <= 1; xfer(8'hFF);
    endtask

    // every slot free, Main idle
    task automatic drain();
        int waited = 0;
        while (waited < 2000000) begin
            automatic bit any = 0;
            for (int i = 0; i < u_wc.SLOTS; i++) if (u_wc.s_valid[i]) any = 1;
            if (!any && !main_busy && !h_wr && !h_rd) break;
            @(posedge clk); waited++;
        end
        repeat (2000) @(posedge clk);
    endtask

    int file_reqs;
    int long_from;

    task automatic init();
        logic [7:0] r;
        ss <= 1;
        for (int i = 0; i < 10; i++) xfer(8'hFF);
        command(0, 0, r);           if (r != 1) fail($sformatf("CMD0: %02x", r));
        command(8, 32'h1AA, r);     for (int i = 0; i < 4; i++) xfer(8'hFF);
        do begin
            command(55, 0, r);
            command(41, 32'h4000_0000, r);
        end while (r != 0);
    endtask

    // a read given up on, Main's answer to it late; then another read
    localparam int ABORT = 5000;        // the sectors used: 5000 on
    localparam int ABORTS = 60;
    int overlaps = 0;                   // its answer under the next read
    int given_up = -1;                  // the sector given up on
    bit next_asked = 0;                 // the next read asked for
    task automatic abort_round(input int n);
        logic [7:0] r;
        automatic int a = ABORT + n * 16;
        automatic int b = n % 3 == 0 ? a + 1 : a + 8;  // its window, or not
        automatic int release_at = $urandom_range(0, 6000);
        automatic int restart_at = $urandom_range(0, 12000);
        given_up = a; next_asked = 0;
        main_hold = 1;
        repeat (400) @(posedge clk);    // Main's poll in progress, if any, done
        command(17, a, r);
        if (r != 0) fail($sformatf("CMD17 given up on: %02x", r));
        for (int i = 0; i < 20; i++) xfer(8'hFF);
        ss <= 1; xfer(8'hFF);
        fork
            begin repeat (release_at) @(posedge clk); main_hold = 0; end
            begin repeat (restart_at) @(posedge clk); init(); next_asked = 1; read17(b); end
        join
        given_up = -1;
    endtask
    always @(posedge clk) if (next_asked && g_ack && !$past(g_ack) && g_lba == given_up) overlaps++;

    initial begin : guest
        logic [7:0] r;
        bit ok;
        repeat (20) @(posedge clk);
        mounted <= 1;
        @(posedge clk) mounted <= 0;
        reset <= 0;
        repeat (20) @(posedge clk);
        init();
        for (int n = 0; n < ABORTS; n++) abort_round(n);
        drain();

        for (int op = 0; op < 400; op++) begin
            automatic int k = $urandom_range(0, 99);
            automatic int lba = BASE + $urandom_range(0, POOL - 1);
`ifdef TRACE
            $display("%0t op %0d: k %0d sector %0d", $time, op, k, lba);
`endif
            if (k < 40) begin                           // CMD24
                command(24, lba, r);
                if (r != 0) fail($sformatf("CMD24: %02x", r));
                write_data(lba, 8'hFE);
                ss <= 1; xfer(8'hFF);
            end else if (k < 75) begin                  // CMD17
                read17(lba);
            end else if (k < 87) begin                  // CMD18, 2-4 sectors
                automatic int n = $urandom_range(2, 4);
                command(18, lba, r);
                if (r != 0) fail($sformatf("CMD18: %02x", r));
                for (int s = 0; s < n; s++) begin
                    token(ok);
                    if (!ok) begin fail($sformatf("sector %0d: no data token", lba + s)); break; end
                    read_data(lba + s);
                    g_reads++;
                end
                command(12, 0, r);                      // still selected: stops it
                do spi(8'hFF, r); while (r != 8'hFF);
                ss <= 1; xfer(8'hFF);
            end else begin                              // CMD25, 2-4 sectors
                automatic int n = $urandom_range(2, 4);
                command(25, lba, r);
                if (r != 0) fail($sformatf("CMD25: %02x", r));
                for (int s = 0; s < n; s++) write_data(lba + s, 8'hFC);
                xfer(8'hFF); xfer(8'hFD);               // stop
                do spi(8'hFF, r); while (r == 8'h00);
                ss <= 1; xfer(8'hFF);
            end
        end

        // a file, the KERNAL's way
        drain();
        file_reqs = main_rd_reqs;
        for (int s = 0; s < FILE_N; s++) begin
            read17(FILE + s);
            if (s % 8 == 7) read17(FAT);
        end
        file_reqs = main_rd_reqs - file_reqs;

        // read (a window), written (a slot), sent (the window dropped), read
        read17(FILE + 100);
        command(24, FILE + 103, r);
        if (r != 0) fail($sformatf("CMD24: %02x", r));
        write_data(FILE + 103, 8'hFE);
        ss <= 1; xfer(8'hFF);
        read17(FILE + 103);
        drain();
        read17(FILE + 103);
        read17(FILE + 104);

        long_from = g_writes;
        // a long CMD25 with Main held: every slot fills with sectors in a
        // row, so Main's next write is the whole 16K at once
        drain();
        begin
            localparam int LONG = 9000, LONG_N = 80;
            command(25, LONG, r);
            if (r != 0) fail($sformatf("CMD25: %02x", r));
            main_hold = 1;
            fork
                begin wait (g_writes >= long_from + u_wc.SLOTS); repeat (20000) @(posedge clk); main_hold = 0; end
                begin for (int s = 0; s < LONG_N; s++) write_data(LONG + s, 8'hFC); end
            join
            xfer(8'hFF); xfer(8'hFD);
            do spi(8'hFF, r); while (r == 8'h00);
            ss <= 1; xfer(8'hFF);
            drain();
            for (int s = 0; s < LONG_N; s++)
                for (int i = 0; i < 512; i++)
                    if (img_byte(LONG + s, i) !== want_byte(LONG + s, i)) begin
                        fail($sformatf("long write: image sector %0d byte %0d: %02x, written %02x",
                                       LONG + s, i, img_byte(LONG + s, i), want_byte(LONG + s, i)));
                        break;
                    end
        end

        // the queue emptied: every slot free, Main idle
        drain();
        for (int s = 0; s < POOL + 4; s++)
            for (int i = 0; i < 512; i++)
                if (img_byte(BASE + s, i) !== want_byte(BASE + s, i)) begin
                    fail($sformatf("image sector %0d byte %0d: %02x, written %02x",
                                   BASE + s, i, img_byte(BASE + s, i), want_byte(BASE + s, i)));
                    break;
                end

        $display("[TB  ] reads given up on: %0d, answered under the next command %0d times", ABORTS, overlaps);
        $display("[TB  ] guest: %0d sectors read, %0d written", g_reads, g_writes);
        $display("[TB  ] Main: %0d sectors read, %0d written in %0d requests (longest %0d)",
                 main_reads, main_writes, main_runs, main_longest);
        $display("[TB  ] the file: %0d sectors and its FAT sector %0d times, %0d requests to Main (a window %0d sectors)",
                 FILE_N, FILE_N / 8, file_reqs, u_wc.WSEC);
        $display("[TB  ] a write's busy: %0d cycles on average, %0d at most (Main's O_SYNC: 300000-900000)",
                 busy_total / (writes_timed ? writes_timed : 1), busy_most);
        if (errors == 0 && overlaps > 0 && g_writes > 100 && g_reads > 100 && main_writes < g_writes
            && main_longest == u_wc.SLOTS && file_reqs <= FILE_N / u_wc.WSEC + 1)
            $display("PASS");
        else
            $display("FAIL (%0d errors)", errors);
        $finish;
    end

`ifdef TRACE
    always @(posedge clk) begin
        if (u_wc.gs != $past(u_wc.gs))
            $display("%0t   g %0d slot %0d lba %0d hit %0d/%0d fly %0d acked %0d", $time, u_wc.gs, u_wc.g_slot,
                     g_lba, u_wc.hit, u_wc.hit_slot, u_wc.hit_fly, u_wc.run_acked);
        if (u_wc.hs != $past(u_wc.hs))
            $display("%0t   h %0d run_n %0d took %0d h_lba %0d blk %0d", $time, u_wc.hs, u_wc.run_n,
                     u_wc.took, h_lba, h_blk_cnt);
    end
`endif
    initial begin
        #20s;
        $display("[ERR ] timed out");
        $finish;
    end
endmodule
