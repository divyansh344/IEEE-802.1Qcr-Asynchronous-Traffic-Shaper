// tb_ats_axi.v  -  simulation only (add to Vivado as a SIMULATION source)
//
// Self-checking testbench for the AXI-Lite wrapper ats_axi.v.
// It plays both roles the PS will have on the board:
//  - "software": AXI4-Lite reads/writes (the same register sequence the Python
//    driver will use, README_PHASE2_PLAN.md section 9.1),
//  - "AXI DMA MM2S": all frames in ONE stream transfer, tlast only at the end.
//
// Tests
//  T1  ID and reset values of CTRL / LINK
//  T2  Phase 1 scenario (22 frames) through the registers: configure flows,
//      PACE_START, read all events through EV_* / EV_POP, check every
//      eligibility time and drop against the hand-calculated Phase 1 values,
//      check RX/TX/DROP counters and EV_LEVEL
//  T3  SOFT_RESET clears time and counters, registers keep their values
//  T4  EV_CLEAR empties the event FIFO
//  T5  OUT_SINK = 0: frames really come out on m_axis (payload checked),
//      with tready back-pressure from the "S2MM"
`timescale 1ns / 1ps
module tb_ats_axi;

    localparam P = 10;                    // 100 MHz
    localparam NMAX = 64;

    reg aclk = 1'b0;
    always #5 aclk = ~aclk;
    reg aresetn = 1'b0;

    // ---------------- AXI4-Lite master signals ----------------
    reg  [7:0]  awaddr = 0;  reg awvalid = 0;  wire awready;
    reg  [31:0] wdata  = 0;  reg wvalid  = 0;  wire wready;
    wire [1:0]  bresp;       wire bvalid;      reg  bready = 0;
    reg  [7:0]  araddr = 0;  reg arvalid = 0;  wire arready;
    wire [31:0] rdata;       wire [1:0] rresp; wire rvalid; reg rready = 0;

    // ---------------- AXI-Stream ----------------
    reg  [63:0] s_tdata = 0; reg [7:0] s_tkeep = 0; reg s_tlast = 0; reg s_tvalid = 0;
    wire        s_tready;
    wire [63:0] m_tdata;     wire [7:0] m_tkeep;   wire m_tlast, m_tvalid;
    reg         m_tready = 1'b1;

    ats_axi dut (
        .aclk(aclk), .aresetn(aresetn),
        .s_axi_awaddr(awaddr), .s_axi_awvalid(awvalid), .s_axi_awready(awready),
        .s_axi_wdata(wdata), .s_axi_wstrb(4'hF), .s_axi_wvalid(wvalid), .s_axi_wready(wready),
        .s_axi_bresp(bresp), .s_axi_bvalid(bvalid), .s_axi_bready(bready),
        .s_axi_araddr(araddr), .s_axi_arvalid(arvalid), .s_axi_arready(arready),
        .s_axi_rdata(rdata), .s_axi_rresp(rresp), .s_axi_rvalid(rvalid), .s_axi_rready(rready),
        .s_axis_tdata(s_tdata), .s_axis_tkeep(s_tkeep), .s_axis_tlast(s_tlast),
        .s_axis_tvalid(s_tvalid), .s_axis_tready(s_tready),
        .m_axis_tdata(m_tdata), .m_axis_tkeep(m_tkeep), .m_axis_tlast(m_tlast),
        .m_axis_tvalid(m_tvalid), .m_axis_tready(m_tready)
    );

    integer errors = 0;

    task check;
        input        cond;
        input [8*64-1:0] msg;
        begin
            if (!cond) begin
                $display("ERROR: %0s", msg);
                errors = errors + 1;
            end
        end
    endtask

    // ---------------- AXI4-Lite tasks (drive on negedge, sample on posedge) ----------------
    task axil_write;
        input [7:0]  addr;
        input [31:0] data;
        begin
            @(negedge aclk);
            awaddr = addr; awvalid = 1'b1; wdata = data; wvalid = 1'b1;
            @(posedge aclk);
            while (!(awready && wready)) @(posedge aclk);   // handshake on this edge
            @(negedge aclk);
            awvalid = 1'b0; wvalid = 1'b0; bready = 1'b1;
            @(posedge aclk);
            while (!bvalid) @(posedge aclk);
            if (bresp != 2'b00) begin $display("ERROR: BRESP"); errors = errors + 1; end
            @(negedge aclk);
            bready = 1'b0;
        end
    endtask

    task axil_read;
        input  [7:0]  addr;
        output [31:0] data;
        begin
            @(negedge aclk);
            araddr = addr; arvalid = 1'b1;
            @(posedge aclk);
            while (!arready) @(posedge aclk);
            @(negedge aclk);
            arvalid = 1'b0; rready = 1'b1;
            @(posedge aclk);
            while (!rvalid) @(posedge aclk);
            data = rdata;
            @(negedge aclk);
            rready = 1'b0;
        end
    endtask

    task axil_read64;                     // LO first, then HI
        input  [7:0]  addr;
        output [63:0] data;
        reg    [31:0] lo, hi;
        begin
            axil_read(addr, lo);
            axil_read(addr + 8'd4, hi);
            data = {hi, lo};
        end
    endtask

    task axil_write64;
        input [7:0]  addr;
        input [63:0] data;
        begin
            axil_write(addr, data[31:0]);
            axil_write(addr + 8'd4, data[63:32]);
        end
    endtask

    // configure one flow exactly like the Python driver will
    task sw_config_flow;
        input [3:0]  flow;
        input [31:0] cir_mbps;
        input [31:0] cbs;
        input [63:0] maxres;
        input [2:0]  group;
        reg   [63:0] q;
        begin
            q = ((64'd8000 << 16) + cir_mbps - 1) / cir_mbps;   // ceil, Q16.16
            axil_write(8'h10, flow);
            axil_write(8'h14, group);
            axil_write(8'h18, q[31:0]);
            axil_write64(8'h20, (cbs * q) >> 16);
            axil_write64(8'h28, maxres);
            axil_write(8'h0C, 32'h1);                          // CFG_COMMIT
        end
    endtask

    // ---------------- frame table (same format as tb_ats_top.v) ----------------
    reg [3:0]  f_flow  [0:NMAX-1];
    reg [1:0]  f_class [0:NMAX-1];
    reg [15:0] f_len   [0:NMAX-1];
    reg [31:0] f_rel   [0:NMAX-1];
    reg        f_xdrop [0:NMAX-1];
    reg [63:0] f_xelig [0:NMAX-1];
    reg [63:0] f_xtx   [0:NMAX-1];
    reg        r_got   [0:NMAX-1];

    function [63:0] hdr0_of;
        input integer s;
        hdr0_of = {f_rel[s], 6'd0, f_class[s], 4'd0, f_flow[s], f_len[s]};
    endfunction

    function [63:0] beat_of;
        input integer s;
        input integer b;
        beat_of = {16'hA5A5, s[15:0], b[31:0]};
    endfunction

    task def_frame;
        input integer s;
        input [3:0]   flow;
        input [1:0]   cls;
        input [15:0]  len;
        input [63:0]  arrival;
        input         xdrop;
        input [63:0]  xelig;
        input [63:0]  xtx;
        begin
            f_flow[s] = flow; f_class[s] = cls; f_len[s] = len;
            f_rel[s]  = arrival - ((len + 7) / 8 - 1) * P;
            f_xdrop[s] = xdrop; f_xelig[s] = xelig; f_xtx[s] = xtx;
            r_got[s]  = 1'b0;
        end
    endtask

    // one "DMA transfer": frames first..last back-to-back, tlast only at the end
    task send_buffer;
        input integer first;
        input integer last;
        integer s, b, nb;
        begin
            for (s = first; s <= last; s = s + 1) begin
                nb = (f_len[s] + 7) / 8;
                for (b = 0; b < nb; b = b + 1) begin
                    @(negedge aclk);
                    s_tdata  = (b == 0) ? hdr0_of(s) : beat_of(s, b);
                    s_tkeep  = 8'hFF;
                    s_tlast  = (s == last) && (b == nb - 1);
                    s_tvalid = 1'b1;
                    #1;
                    while (!s_tready) begin @(negedge aclk); #1; end
                    @(posedge aclk);
                end
            end
            @(negedge aclk);
            s_tvalid = 1'b0; s_tlast = 1'b0;
        end
    endtask

    // wait until EV_LEVEL >= n (polling like software would), with a timeout
    task wait_events;
        input integer n;
        input integer timeout_us;
        reg [31:0] lvl;
        integer    t;
        begin
            lvl = 0; t = 0;
            while (lvl < n && t < timeout_us) begin
                repeat (100) @(posedge aclk);        // 1 us
                t = t + 1;
                axil_read(8'h60, lvl);
            end
            if (lvl < n) begin
                $display("ERROR: timeout waiting for %0d events (EV_LEVEL = %0d)", n, lvl);
                errors = errors + 1;
            end
        end
    endtask

    // ---------------- output monitor (OUT_SINK = 0 test) ----------------
    integer    out_frames = 0, o_beat = 0, o_seq = 0;
    reg [63:0] o_hdr0;
    always @(posedge aclk) begin
        if (m_tvalid && m_tready) begin
            if (o_beat == 0) o_hdr0 = m_tdata;
            if (o_beat == 1) begin
                o_seq = m_tdata[47:32];
                if (o_hdr0 !== hdr0_of(o_seq)) begin
                    $display("ERROR: m_axis frame %0d header wrong", o_seq); errors = errors + 1;
                end
            end
            if (o_beat >= 1 && m_tdata !== beat_of(o_seq, o_beat)) begin
                $display("ERROR: m_axis frame %0d beat %0d wrong", o_seq, o_beat); errors = errors + 1;
            end
            if (m_tlast) begin out_frames = out_frames + 1; o_beat = 0; end
            else o_beat = o_beat + 1;
        end
    end

    // random S2MM back-pressure during T5
    reg bp = 1'b0;
    always @(negedge aclk) m_tready <= bp ? (($random & 1) != 0) : 1'b1;

    // ---------------- stimulus ----------------
    reg [31:0] v, info;
    reg [63:0] t0, hdr1, arr, elig, tst, tend, x64;
    integer    s, n, seq, cnt_tx, cnt_drop;

    initial begin
        for (s = 0; s < NMAX; s = s + 1) r_got[s] = 1'b1;
        repeat (10) @(negedge aclk);
        aresetn = 1'b1;
        repeat (5) @(negedge aclk);

        // ================= T1: ID and reset values =================
        $display("---------------- T1: ID and reset values ----------------");
        axil_read(8'h00, v);  check(v == 32'h41545302, "ID register");
        $display(" ID = 0x%08h", v);
        axil_read(8'h04, v);  check(v == 32'h0001020C, "CTRL reset value");
        axil_read(8'h08, v);  check(v == 32'd8,        "LINK reset value");

        // ================= T2: Phase 1 scenario through registers =================
        $display("---------------- T2: Phase 1 scenario through AXI-Lite ----------------");
        //         seq flow cls  len   arrival  drop  elig     tx start (Phase 1)
        def_frame( 1, 0, 3, 1000,  100000, 0,  100000,  100000);
        def_frame( 2, 0, 3, 1000,  108000, 0,  140000,  140000);
        def_frame( 3, 0, 3, 1000,  116000, 0,  220000,  220000);
        def_frame( 4, 0, 3, 1000,  124000, 0,  300000,  300000);
        def_frame( 5, 1, 0, 1000,  132000, 0,  132000,  132000);
        def_frame( 6, 4, 2, 1000,  400000, 0,  400000,  400000);
        def_frame( 7, 4, 2, 1000,  408000, 0,  440000,  440000);
        def_frame( 8, 5, 2, 1000,  416000, 0,  440000,  448000);
        def_frame( 9, 7, 3, 1000,  600000, 0,  600000,  600000);
        def_frame(10, 7, 3, 1000,  608000, 0,  640000,  640000);
        def_frame(11, 7, 3, 1000,  616000, 1,       0,       0);
        def_frame(12, 7, 3, 1000,  624000, 1,       0,       0);
        def_frame(13, 7, 3, 1000,  700000, 0,  720000,  720000);
        def_frame(14, 9, 0, 1500,  800000, 0,  800000,  800000);
        def_frame(15, 9, 0, 1500,  802000, 0,  802000,  832000);
        def_frame(16,10, 1, 1000,  804000, 0,  804000,  824000);
        def_frame(17, 8, 3, 1500,  806000, 0,  806000,  812000);
        def_frame(18, 0, 3,  500, 1000000, 0, 1000000, 1000000);
        def_frame(19, 0, 3,  500, 1004000, 0, 1004000, 1004000);
        def_frame(20, 0, 3,  500, 1008000, 0, 1008000, 1008000);
        def_frame(21, 0, 3,  500, 1012000, 0, 1040000, 1040000);
        def_frame(22, 0, 3,  500, 1016000, 0, 1080000, 1080000);

        // CTRL: ATS classes 2,3 | PACE_EN | OUT_SINK | EV_EN ; LINK = 8 (1 Gbit/s)
        axil_write(8'h04, 32'h0001030C);
        axil_write(8'h08, 32'd8);
        sw_config_flow(4'd0, 100, 1500, 64'd1000000, 3'd0);
        sw_config_flow(4'd4, 100, 1500, 64'd1000000, 3'd2);
        sw_config_flow(4'd5, 100, 1500, 64'd1000000, 3'd2);
        sw_config_flow(4'd7, 100, 1500, 64'd50000,   3'd4);
        sw_config_flow(4'd8, 200, 1500, 64'd1000000, 3'd5);
        // buckets must be full before traffic starts (CBS/CIR = 120 us)
        axil_read64(8'h40, x64);
        while (x64 < 64'd130000) begin repeat (1000) @(posedge aclk); axil_read64(8'h40, x64); end

        fork
            send_buffer(1, 22);                                   // the "DMA transfer"
            begin repeat (20) @(negedge aclk); axil_write(8'h0C, 32'h2); end   // PACE_START
        join
        wait_events(22, 2000);

        axil_read64(8'h48, t0);
        $display(" PACE_T0 = %0d ns", t0);
        $display("");
        $display(" id flow cls  len |  arrival   eligible     held | tx start    tx end | check");
        cnt_tx = 0; cnt_drop = 0;
        for (n = 0; n < 22; n = n + 1) begin
            axil_read(8'h80, info);
            check(info[0] == 1'b1, "EV_INFO valid");
            axil_read64(8'h8C, hdr1);   seq = hdr1[47:32];
            axil_read64(8'h94, arr);
            axil_read64(8'h9C, elig);
            axil_read64(8'hA4, tst);
            axil_read64(8'hAC, tend);
            axil_read64(8'h84, x64);
            check(x64 == hdr0_of(seq),      "EV_HDR0 = sent header");
            check(info[31:16] == f_len[seq], "EV_INFO length");
            check(info[3:2] == f_class[seq], "EV_INFO class");
            check(arr - t0 == f_rel[seq] + ((f_len[seq] + 7) / 8 - 1) * P, "arrival time");
            check(info[1] == f_xdrop[seq],  "drop decision");
            r_got[seq] = 1'b1;
            if (info[1]) begin
                cnt_drop = cnt_drop + 1;
                $display("%3d %3d %3d %5d | %9.3f  (%9.3f)        - |   -- dropped --     | %s",
                    seq, f_flow[seq], f_class[seq], f_len[seq], (arr - t0) / 1000.0, (elig - t0) / 1000.0,
                    f_xdrop[seq] ? "PASS" : "FAIL");
            end else begin
                cnt_tx = cnt_tx + 1;
                check(elig - t0 == f_xelig[seq], "eligibility time = Phase 1 value");
                check(tst - t0 >= f_xtx[seq] && tst - t0 <= f_xtx[seq] + 300, "tx start within 300 ns of Phase 1");
                $display("%3d %3d %3d %5d | %9.3f  %9.3f %8.3f | %9.3f %9.3f | %s",
                    seq, f_flow[seq], f_class[seq], f_len[seq], (arr - t0) / 1000.0, (elig - t0) / 1000.0,
                    (elig - arr) / 1000.0, (tst - t0) / 1000.0, (tend - t0) / 1000.0,
                    (!f_xdrop[seq] && elig - t0 == f_xelig[seq]) ? "PASS" : "FAIL");
            end
            axil_write(8'hC0, 32'h1);                             // EV_POP
        end
        for (s = 1; s <= 22; s = s + 1) check(r_got[s], "every frame has an event");
        axil_read(8'h80, v);  check(v[0] == 1'b0, "EV_INFO valid = 0 after popping all");
        axil_read(8'h60, v);  check(v == 0,       "EV_LEVEL = 0 after popping all");
        axil_read(8'h50, v);  check(v == 22,      "RX_COUNT = 22");
        axil_read(8'h54, v);  check(v == 20,      "TX_COUNT = 20");
        axil_read(8'h58, v);  check(v == 2,       "DROP_COUNT = 2");
        axil_read(8'h64, v);  check(v == 0,       "EV_LOST = 0");
        $display(" counters: RX %0d, TX %0d, DROP %0d", 22, cnt_tx, cnt_drop);

        // ================= T3: SOFT_RESET =================
        $display("---------------- T3: SOFT_RESET ----------------");
        axil_write(8'h0C, 32'h8000_0000);
        repeat (30) @(posedge aclk);
        axil_read(8'h50, v);    check(v == 0, "RX_COUNT cleared by SOFT_RESET");
        axil_read64(8'h40, x64); check(x64 < 64'd2000, "NOW restarted by SOFT_RESET");
        axil_read(8'h04, v);    check(v == 32'h0001030C, "CTRL kept after SOFT_RESET");
        $display(" NOW after soft reset = %0d ns", x64);

        // ================= T4: EV_CLEAR =================
        $display("---------------- T4: EV_CLEAR ----------------");
        axil_write(8'h04, 32'h0001020C);                          // pacer off, sink on
        def_frame(30, 1, 0, 256, 0, 0, 0, 0);
        def_frame(31, 1, 0, 256, 0, 0, 0, 0);
        def_frame(32, 1, 0, 256, 0, 0, 0, 0);
        send_buffer(30, 32);
        wait_events(3, 100);
        axil_write(8'h0C, 32'h4);                                 // EV_CLEAR
        repeat (5) @(posedge aclk);
        axil_read(8'h60, v);  check(v == 0,       "EV_LEVEL = 0 after EV_CLEAR");
        axil_read(8'h80, v);  check(v[0] == 1'b0, "no event after EV_CLEAR");

        // ================= T5: OUT_SINK = 0 (frames to S2MM) =================
        $display("---------------- T5: OUT_SINK = 0, frames on m_axis with back-pressure ----------------");
        axil_write(8'h04, 32'h0001000C);                          // sink off
        axil_write(8'h08, 32'd0);                                 // no link model
        bp = 1'b1;
        def_frame(40, 1, 0, 1000, 0, 0, 0, 0);
        def_frame(41, 9, 1,  777, 0, 0, 0, 0);
        def_frame(42, 1, 0,   64, 0, 0, 0, 0);
        send_buffer(40, 42);
        wait_events(3, 100);
        bp = 1'b0;
        check(out_frames == 3, "3 frames came out on m_axis");
        $display(" frames seen on m_axis: %0d", out_frames);

        $display("");
        if (errors == 0) $display(" ALL WRAPPER CHECKS PASSED");
        else             $display(" %0d ERRORS", errors);
        $finish;
    end
endmodule
