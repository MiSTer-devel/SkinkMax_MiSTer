// SPDX-License-Identifier: GPL-3.0-or-later
`timescale 1ns/1ps
// ============================================================================
// sdram_chip.sv -- the SDRAM chip, for simulation: Alliance's AS4C32M16SB,
// -7 grade, as its datasheet (Rev 1.2, March 2020) has it, the parts
// ext_ram_sdram.sv uses: burst length 1, CAS latency CL, auto precharge,
// precharge all, auto refresh, the mode register.  Every rule it breaks is
// an [SDRAM] error line and counted in `errors`.
//
// Times (Table 16, -7; ns): tRC 63, tRFC 63, tRCD 21, tRP 21, tRRD 14,
// tMRD 14, tRAS 42, tWR 14, tCK at CL3 7 (CL2 10), tAC at CL3 5.4 (CL2 6),
// tOH 2.5, tHZ 5.4,
// tIS 1.5, tIH 0.8, tREFI 7.8 us.  Power-up (note 11): 200 us of clock
// first, then precharge all, the mode register and two auto refreshes,
// before any ACTIVATE.  8192 refreshes in 64 ms (8192 rows): here,
// checked as no more than nine owed at a time, one owed each 7.8 us from
// the first ACTIVATE.  Read data is good from tAC after the clock edge
// CL - 1 after the READ's to tOH after the next; outside that the chip here
// drives garbage, not the data, then lets go tHZ after.  DQM (on the READ's
// edge) masks a read's word, on a WRITE's a byte.  An auto precharge starts
// on a clock edge: the first after the READ (or tWR after the WRITE) and
// tRAS after the ACTIVATE.
//
// Sixteen bits by 4 banks by 8192 rows by 1024 columns (A0-A9), the
// datasheet's 32M x 16.  The board's delays are the testbench's.
// ============================================================================
module sdram_chip #(
    parameter real T_RC = 63.0, T_RFC = 63.0, T_RCD = 21.0, T_RP = 21.0,
    parameter real T_RRD = 14.0, T_MRD = 14.0, T_RAS = 42.0, T_WR = 14.0,
    parameter integer CL = 3,
    parameter real T_CK = 7.0, T_AC = 5.4, T_OH = 2.5, T_HZ = 5.4,
    parameter real T_IS = 1.5, T_IH = 0.8, T_REFI = 7800.0, T_POWERUP = 200000.0
)(
    input  logic        clk,
    input  logic        cke,
    input  logic        cs_n, ras_n, cas_n, we_n,
    input  logic  [1:0] ba,
    input  logic [12:0] a,
    input  logic        dqml, dqmh,
    input  logic [15:0] dq_i,         // the bus, as the chip sees it
    input  logic        host_oe,      // the controller driving it, as the chip sees it
    output logic [15:0] dq_o,
    output logic        dq_oe
);
    logic [15:0] mem [0:33554431];
    // Skink Max's copy: the chip powers up not driving the bus (Skink Max's
    // simulation starts every register at a random value)
    initial begin dq_oe = 1'b0; dq_o = 16'h0; end
    integer errors = 0;
    integer refreshes = 0, acts = 0, reads = 0, writes = 0;

    task automatic err(input string what);
        errors = errors + 1;
        if (errors <= 20) $display("[SDRAM] %.1f ns: %s", $realtime, what);
    endtask

    // ---- inputs' setup and hold ----
    realtime t_clk = -1.0e9, t_in = -1.0e9, t_dq = -1.0e9;
    wire [21:0] ins = {cs_n, ras_n, cas_n, we_n, ba, a, dqml, dqmh};
    always @(ins)   begin
        t_in = $realtime;
        if (t_in - t_clk < T_IH) err($sformatf("command/address changed %.2f ns after the clock (tIH %.1f)", t_in - t_clk, T_IH));
    end
    always @(dq_i) t_dq = $realtime;

    // ---- state ----
    logic        active [0:3];
    logic [12:0] row    [0:3];
    realtime     t_act  [0:3], idle_at [0:3];
    realtime     t_last_act = -1.0e9, t_last_ref = -1.0e9, t_last_mrs = -1.0e9, t_prev_clk = -1.0e9;
    realtime     t_first_act = -1.0;
    realtime     tck = 10.0;                    // the clock's period, as it comes
    logic        mode_set = 0, pre_all_done = 0;
    integer      init_refs = 0;
    integer      edge_n = 0;
    initial for (int b = 0; b < 4; b++) begin
        active[b] = 0; t_act[b] = -1.0e9; idle_at[b] = 0.0;
    end

    // reads under way: issued on edge rd_edge, row/col/bank, masked?
    logic        rd_v    [0:7];
    integer      rd_edge [0:7];
    logic [24:0] rd_addr [0:7];
    logic        rd_mask [0:7];
    initial for (int i = 0; i < 8; i++) rd_v[i] = 0;
    integer      drive_id = 0;

    function automatic logic [24:0] word(input logic [1:0] b, input logic [12:0] r, input logic [9:0] c);
        return {b, r, c};
    endfunction

    always @(posedge clk) begin
        realtime now;
        logic [2:0] c;
        now = $realtime;
        edge_n = edge_n + 1;
        if (now - t_prev_clk < T_CK - 0.001)
            err($sformatf("clock period %.2f ns (tCK at CL%0d %.1f)", now - t_prev_clk, CL, T_CK));
        tck = now - t_prev_clk;
        t_prev_clk = now;
        if (now - t_in < T_IS && !cs_n)
            err($sformatf("command/address set up %.2f ns before the clock (tIS %.1f)", now - t_in, T_IS));
        t_clk = now;

        // read data: a READ CL edges back has its word out tAC after the
        // edge before; CL back, it goes bad tOH after this edge
        begin
            logic starting;
            starting = 0;
            for (int i = 0; i < 8; i++)
                if (rd_v[i] && edge_n == rd_edge[i] + CL - 1) starting = 1;
            // a word ending: garbage tOH after this edge, and let go tHZ
            // after unless the next word is coming
            for (int i = 0; i < 8; i++) if (rd_v[i] && edge_n == rd_edge[i] + CL) begin
                automatic integer id = drive_id;
                automatic logic   more = starting;
                rd_v[i] = 0;
                fork begin
                    #(T_OH);
                    dq_o = ~dq_o ^ 16'h5A5A;                    // no longer the data
                    #(T_HZ - T_OH);
                    if (!more && id == drive_id) dq_oe = 1'b0;
                end join_none
            end
            // a word starting: good tAC after this edge
            for (int i = 0; i < 8; i++) if (rd_v[i] && edge_n == rd_edge[i] + CL - 1) begin
                automatic logic [15:0] d = mem[rd_addr[i]];
                automatic logic        m = rd_mask[i];
                drive_id = drive_id + 1;
                fork begin
                    #(T_AC);
                    if (!m) begin dq_o = d; dq_oe = 1'b1; end
                end join_none
            end
        end

        c = {ras_n, cas_n, we_n};
        if (!cs_n && cke) case (c)
            3'b011: begin                                       // ACTIVATE
                if (!mode_set || init_refs < 2 || !pre_all_done)
                    err("ACTIVATE before precharge all, the mode register and two refreshes");
                if (active[ba]) err($sformatf("ACTIVATE bank %0d: already active", ba));
                if (now < idle_at[ba] - 0.001)
                    err($sformatf("ACTIVATE bank %0d: %.2f ns before its precharge ends (tRP)", ba, idle_at[ba] - now));
                if (now - t_act[ba] < T_RC - 0.001)
                    err($sformatf("ACTIVATE bank %0d: %.2f ns after its last (tRC %.0f)", ba, now - t_act[ba], T_RC));
                if (now - t_last_act < T_RRD - 0.001)
                    err($sformatf("ACTIVATE: %.2f ns after another bank's (tRRD %.0f)", now - t_last_act, T_RRD));
                if (now - t_last_ref < T_RFC - 0.001) err("ACTIVATE inside tRFC");
                if (now - t_last_mrs < T_MRD - 0.001) err("ACTIVATE inside tMRD");
                active[ba] = 1; row[ba] = a; t_act[ba] = now; t_last_act = now;
                acts = acts + 1;
                if (t_first_act < 0) t_first_act = now;
            end
            3'b101, 3'b100: begin                               // READ, WRITE
                logic [24:0] w;
                if (!active[ba]) err($sformatf("%s bank %0d: not active", c[0] ? "READ" : "WRITE", ba));
                if (now - t_act[ba] < T_RCD - 0.001)
                    err($sformatf("%s bank %0d: %.2f ns after ACTIVATE (tRCD %.0f)", c[0] ? "READ" : "WRITE", ba, now - t_act[ba], T_RCD));
                w = word(ba, row[ba], a[9:0]);
                if (c[0]) begin
                    for (int i = 0; i < 8; i++) if (!rd_v[i]) begin
                        rd_v[i] = 1; rd_edge[i] = edge_n; rd_addr[i] = w; rd_mask[i] = dqml & dqmh;
                        break;
                    end
                    reads = reads + 1;
                end else begin
                    if (now - t_dq < T_IS) err($sformatf("write data set up %.2f ns before the clock", now - t_dq));
                    if (dq_oe) err("WRITE while the chip drives the bus");
                    if (!dqml) mem[w][7:0]  = dq_i[7:0];
                    if (!dqmh) mem[w][15:8] = dq_i[15:8];
                    writes = writes + 1;
                    fork begin
                        automatic realtime t0 = now;
                        #(T_IH);
                        if (t_dq > t0 && t_dq < t0 + T_IH) err("write data changed inside tIH");
                    end join_none
                end
                if (a[10]) begin                                // auto precharge, on a clock edge
                    realtime start;
                    start = c[0] ? now + tck : now + T_WR;
                    if (start < t_act[ba] + T_RAS) start = t_act[ba] + T_RAS;
                    start = now + $ceil((start - now) / tck - 0.001) * tck;
                    active[ba]  = 0;
                    idle_at[ba] = start + T_RP;
                end
            end
            3'b010: begin                                       // PRECHARGE
                for (int b = 0; b < 4; b++) if (a[10] || b == ba) begin
                    if (active[b] && now - t_act[b] < T_RAS - 0.001) err("PRECHARGE inside tRAS");
                    active[b] = 0;
                    if (idle_at[b] < now + T_RP) idle_at[b] = now + T_RP;
                end
                if (a[10]) pre_all_done = 1;
            end
            3'b001: begin                                       // AUTO REFRESH
                for (int b = 0; b < 4; b++)
                    if (active[b] || now < idle_at[b] - 0.001) err($sformatf("AUTO REFRESH with bank %0d not idle", b));
                if (now - t_last_ref < T_RFC - 0.001)
                    err($sformatf("AUTO REFRESH %.2f ns after the last (tRFC %.0f)", now - t_last_ref, T_RFC));
                if (now < T_POWERUP) err("AUTO REFRESH inside the 200 us power-up");
                t_last_ref = now;
                refreshes = refreshes + 1;
                if (!mode_set || t_first_act < 0) init_refs = init_refs + 1;
                for (int b = 0; b < 4; b++) idle_at[b] = now + T_RFC;
            end
            3'b000: begin                                       // MODE REGISTER SET
                for (int b = 0; b < 4; b++)
                    if (active[b] || now < idle_at[b] - 0.001) err("MODE REGISTER SET with a bank not idle");
                if (now < T_POWERUP) err("MODE REGISTER SET inside the 200 us power-up");
                if (a[2:0] != 3'b000) err("mode: burst length not 1");
                if (a[6:4] != 3'(CL)) err($sformatf("mode: CAS latency %0d, not %0d", a[6:4], CL));
                if (a[9]   != 1'b1)   err("mode: writes not single-location");
                if (a[3] || a[8:7] != 2'b00 || a[12:10] != 3'b000 || ba != 2'b00) err("mode: reserved bits set");
                mode_set = 1; t_last_mrs = now;
            end
            default: ;
        endcase
        if (!cs_n && c != 3'b111 && now < T_POWERUP && c != 3'b010)
            err($sformatf("command %b inside the 200 us power-up", c));
        if (!cs_n && c == 3'b010 && now < T_POWERUP) err("PRECHARGE inside the 200 us power-up");
    end

    // the controller and the chip on the bus at once
    always @(dq_oe or host_oe) if (dq_oe && host_oe) err("the controller and the chip both drive the bus");

    // refresh kept up: no more than nine owed
    always #(T_REFI) if (t_first_act >= 0) begin
        automatic integer due = int'(($realtime - t_first_act) / T_REFI);
        if (refreshes - init_refs < due - 9)
            err($sformatf("%0d refreshes since the first ACTIVATE, %0d due", refreshes - init_refs, due));
    end
endmodule
