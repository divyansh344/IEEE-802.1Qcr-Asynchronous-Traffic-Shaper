// tb_ats_top.v  -  simulation only (add to Vivado as a SIMULATION source)
//
// Self-checking testbench for the synthesizable ATS core (Phase 2).
// 100 MHz clock (10 ns tick), exactly as on the KR260 (pl_clk0).
//
// The testbench behaves like the AXI DMA MM2S channel in simple mode:
//  - all frames of a test go out in ONE transfer, tlast only at the very end,
//  - every frame starts with the 64-bit test header
//      [15:0] length  [23:16] flow  [31:24] class  [63:32] release time (ns)
//    and frames are padded to 8 bytes (tkeep is all ones, as from the DMA).
//  - beat 1 carries the sequence number: {16'hA5A5, seq[15:0], 32'd1},
//    beat b >= 1 = {16'hA5A5, seq[15:0], b}; this is checked at the output.
//
// PART A (tests 1-5): the same scenario and the same HAND-CALCULATED
//   eligibility times as the Phase 1 testbench. The release-time pacer is used
//   so that each frame's last beat (= ArrivalTime) lands exactly on the Phase 1
//   arrival time, relative to pace_t0. Egress link model = 1 Gbit/s (8 ns/B).
//   Checks: drop / EligibilityTime exact; tx start within TOL_NS of Phase 1
//   (pipeline of ~11 clocks); tx_start >= eligibility; link never overlaps.
//
// PART B (test 6): stress. 60 random frames (random flows/classes/lengths
//   64..1518 B) in one burst without pacing, and random backpressure on
//   m_axis_tready. Checks: every frame comes out once (or is dropped),
//   payload/tkeep/tlast intact, FIFO order per class, tx_start >= eligibility,
//   non-ATS and unconfigured flows are never delayed or dropped.
`timescale 1ns / 1ps
module tb_ats_top;

    localparam P      = 10;          // clock period, ns
    localparam TOL_NS = 300;         // allowed tx start delay vs Phase 1 (pipeline)
    localparam NMAX   = 128;

    // ---------------- clock and reset ----------------
    reg clk = 1'b0;
    always #5 clk = ~clk;            // 100 MHz
    reg rst_n = 1'b0;

    // ---------------- DUT signals ----------------
    reg  [63:0] s_tdata  = 0;
    reg  [7:0]  s_tkeep  = 0;
    reg         s_tlast  = 0;
    reg         s_tvalid = 0;
    wire        s_tready;

    wire [63:0] m_tdata;
    wire [7:0]  m_tkeep;
    wire        m_tlast, m_tvalid;
    reg         m_tready = 1'b1;

    reg         cfg_we         = 0;
    reg  [3:0]  cfg_flow       = 0;
    reg  [31:0] cfg_npb        = 0;
    reg  [63:0] cfg_e2f        = 0;
    reg  [63:0] cfg_maxres     = 0;
    reg  [2:0]  cfg_group      = 0;
    reg  [3:0]  cfg_ats_en     = 4'b1100;   // classes 3 and 2 are ATS
    reg  [7:0]  cfg_link       = 8'd8;      // 1 Gbit/s egress link model
    reg         cfg_pace_en    = 1'b1;
    reg         cfg_pace_start = 1'b0;

    wire [63:0] now_ns, pace_t0;
    wire        link_busy;
    wire [31:0] rx_count, tx_count, drop_count;
    wire        ev_valid, ev_drop;
    wire [1:0]  ev_class;
    wire [15:0] ev_len;
    wire [63:0] ev_hdr0, ev_hdr1, ev_arrival, ev_elig, ev_tx_start, ev_tx_end;

    ats_top dut (
        .clk(clk), .rst_n(rst_n),
        .s_axis_tdata(s_tdata), .s_axis_tkeep(s_tkeep), .s_axis_tlast(s_tlast),
        .s_axis_tuser(6'd0), .s_axis_tvalid(s_tvalid), .s_axis_tready(s_tready),
        .m_axis_tdata(m_tdata), .m_axis_tkeep(m_tkeep), .m_axis_tlast(m_tlast),
        .m_axis_tvalid(m_tvalid), .m_axis_tready(m_tready),
        .cfg_we(cfg_we), .cfg_flow(cfg_flow), .cfg_ns_per_byte(cfg_npb),
        .cfg_empty_to_full(cfg_e2f), .cfg_max_residence(cfg_maxres),
        .cfg_group(cfg_group), .cfg_ats_en(cfg_ats_en),
        .cfg_link_ns_per_byte(cfg_link), .cfg_pace_en(cfg_pace_en),
        .cfg_pace_start(cfg_pace_start),
        .now_ns(now_ns), .pace_t0(pace_t0), .link_busy(link_busy),
        .rx_count(rx_count), .tx_count(tx_count), .drop_count(drop_count),
        .ev_valid(ev_valid), .ev_drop(ev_drop), .ev_class(ev_class), .ev_len(ev_len),
        .ev_hdr0(ev_hdr0), .ev_hdr1(ev_hdr1), .ev_arrival(ev_arrival), .ev_elig(ev_elig),
        .ev_tx_start(ev_tx_start), .ev_tx_end(ev_tx_end)
    );

    // ---------------- frame table ----------------
    reg [3:0]  f_flow  [0:NMAX-1];
    reg [1:0]  f_class [0:NMAX-1];
    reg [15:0] f_len   [0:NMAX-1];
    reg [31:0] f_rel   [0:NMAX-1];   // release time (ns after pace start)
    reg        f_chk   [0:NMAX-1];   // 1 = hand-calculated expectation exists
    reg        f_xdrop [0:NMAX-1];
    reg [63:0] f_xelig [0:NMAX-1];   // expected eligibility, relative to pace_t0
    reg [63:0] f_xtx   [0:NMAX-1];   // expected tx start (Phase 1), relative
    // results
    reg        r_got   [0:NMAX-1];
    reg        r_drop  [0:NMAX-1];
    reg [63:0] r_arr   [0:NMAX-1];
    reg [63:0] r_elig  [0:NMAX-1];
    reg [63:0] r_start [0:NMAX-1];
    reg [63:0] r_end   [0:NMAX-1];
    reg [63:0] r_t0    [0:NMAX-1];

    integer errors = 0;
    integer nframes = 0;
    integer stress = 0;

    function integer nbeats;
        input integer s;
        nbeats = (f_len[s] + 7) / 8;
    endfunction

    function [63:0] hdr0_of;
        input integer s;
        hdr0_of = {f_rel[s], 6'd0, f_class[s], 4'd0, f_flow[s], f_len[s]};
    endfunction

    function [63:0] beat_of;
        input integer s;
        input integer b;
        beat_of = {16'hA5A5, s[15:0], b[31:0]};
    endfunction

    // define frame s; arrival = desired ArrivalTime (relative, ns) when paced
    task def_frame;
        input integer s;
        input [3:0]   flow;
        input [1:0]   cls;
        input [15:0]  len;
        input [63:0]  arrival;
        input         chk;
        input         xdrop;
        input [63:0]  xelig;
        input [63:0]  xtx;
        begin
            f_flow[s] = flow;  f_class[s] = cls;  f_len[s] = len;
            f_rel[s]  = arrival - ((len + 7) / 8 - 1) * P;     // last beat lands on "arrival"
            f_chk[s]  = chk;   f_xdrop[s] = xdrop;  f_xelig[s] = xelig;  f_xtx[s] = xtx;
            r_got[s]  = 1'b0;
            if (s + 1 > nframes) nframes = s + 1;
        end
    endtask

    // configure one flow: CIR in Mbit/s, CBS in bytes (computed like the software will)
    task config_flow;
        input [3:0]  flow;
        input [31:0] cir_mbps;
        input [31:0] cbs;
        input [63:0] maxres;
        input [2:0]  group;
        reg   [63:0] npb;
        begin
            npb = ((64'd8000 << 16) + cir_mbps - 1) / cir_mbps;   // Q16.16, rounded up
            @(negedge clk);
            cfg_we     = 1'b1;
            cfg_flow   = flow;
            cfg_npb    = npb[31:0];
            cfg_e2f    = (cbs * npb) >> 16;
            cfg_maxres = maxres;
            cfg_group  = group;
            @(negedge clk);
            cfg_we     = 1'b0;
        end
    endtask

    // one DMA transfer: frames first..last back-to-back, tlast only at the end
    task send_buffer;
        input integer first;
        input integer last;
        integer s, b, nb;
        begin
            for (s = first; s <= last; s = s + 1) begin
                nb = nbeats(s);
                for (b = 0; b < nb; b = b + 1) begin
                    @(negedge clk);
                    s_tdata  = (b == 0) ? hdr0_of(s) : beat_of(s, b);
                    s_tkeep  = 8'hFF;
                    s_tlast  = (s == last) && (b == nb - 1);
                    s_tvalid = 1'b1;
                    #1;
                    while (!s_tready) begin @(negedge clk); #1; end
                    @(posedge clk);                         // handshake on this edge
                end
            end
            @(negedge clk);
            s_tvalid = 1'b0;
            s_tlast  = 1'b0;
        end
    endtask

    task pace_start_pulse;
        begin
            @(negedge clk); cfg_pace_start = 1'b1;
            @(negedge clk); cfg_pace_start = 1'b0;
        end
    endtask

    task wait_all;
        input integer first;
        input integer last;
        integer s, done, guard;
        begin
            done = 0; guard = 0;
            while (!done && guard < 400000) begin
                @(posedge clk);
                guard = guard + 1;
                done  = 1;
                for (s = first; s <= last; s = s + 1)
                    if (!r_got[s]) done = 0;
            end
            if (!done) begin
                $display("ERROR: timeout, not all frames %0d..%0d came out", first, last);
                errors = errors + 1;
            end
            repeat (20) @(posedge clk);
        end
    endtask

    // ---------------- output stream checker (payload, tkeep, tlast) ----------------
    integer    o_beat = 0, o_seq = 0, o_nb = 0, o_rem;
    reg [63:0] o_hdr0;
    reg [7:0]  o_keep;
    always @(posedge clk) begin
        if (m_tvalid && m_tready) begin
            if (o_beat == 0) begin
                o_hdr0 = m_tdata;
                if (m_tkeep !== 8'hFF || m_tlast) begin
                    $display("ERROR: output beat 0 keep/last wrong"); errors = errors + 1;
                end
            end else begin
                if (o_beat == 1) begin
                    o_seq = m_tdata[47:32];
                    o_nb  = nbeats(o_seq);
                    if (o_hdr0 !== hdr0_of(o_seq)) begin
                        $display("ERROR: frame %0d header corrupted at output", o_seq);
                        errors = errors + 1;
                    end
                end
                o_rem  = f_len[o_seq] - 8 * (o_nb - 1);
                o_keep = (o_beat == o_nb - 1) ? ((9'h1 << o_rem) - 1) : 8'hFF;
                if (m_tdata !== beat_of(o_seq, o_beat) || m_tkeep !== o_keep ||
                    m_tlast !== (o_beat == o_nb - 1)) begin
                    $display("ERROR: frame %0d beat %0d data/keep/last wrong", o_seq, o_beat);
                    errors = errors + 1;
                end
            end
            o_beat = m_tlast ? 0 : o_beat + 1;
        end
    end

    // ---------------- event checker ----------------
    integer    e_seq;
    integer    last_seq [0:3];
    reg [63:0] last_tx_end = 0;
    integer    q;
    initial for (q = 0; q < 4; q = q + 1) last_seq[q] = -1;

    always @(posedge clk) begin
        if (ev_valid) begin
            e_seq = ev_hdr1[47:32];
            r_got[e_seq]   = 1'b1;
            r_drop[e_seq]  = ev_drop;
            r_arr[e_seq]   = ev_arrival;
            r_elig[e_seq]  = ev_elig;
            r_start[e_seq] = ev_tx_start;
            r_end[e_seq]   = ev_tx_end;
            r_t0[e_seq]    = pace_t0;

            if (ev_hdr0 !== hdr0_of(e_seq) || ev_len !== f_len[e_seq] || ev_class !== f_class[e_seq]) begin
                $display("ERROR: frame %0d event header/len/class wrong", e_seq); errors = errors + 1;
            end
            if (e_seq <= last_seq[ev_class]) begin
                $display("ERROR: frame %0d out of FIFO order in class %0d", e_seq, ev_class);
                errors = errors + 1;
            end
            last_seq[ev_class] = e_seq;

            if (!ev_drop) begin
                if (ev_tx_start < ev_elig) begin
                    $display("ERROR: frame %0d sent before its eligibility time", e_seq);
                    errors = errors + 1;
                end
                if (cfg_link != 0 && ev_tx_start < last_tx_end) begin
                    $display("ERROR: frame %0d started while the link was busy", e_seq);
                    errors = errors + 1;
                end
                last_tx_end = ev_tx_end;
            end

            // non-ATS classes and unconfigured flows: never delayed, never dropped
            if (!cfg_ats_en[ev_class] || f_flow[e_seq] == 4'd12) begin
                if (ev_drop || ev_elig != ev_arrival) begin
                    $display("ERROR: unshaped frame %0d was delayed or dropped", e_seq);
                    errors = errors + 1;
                end
            end

            // hand-calculated (Phase 1) expectations
            if (f_chk[e_seq]) begin
                if (ev_arrival - pace_t0 != f_rel[e_seq] + (nbeats(e_seq) - 1) * P) begin
                    $display("ERROR: frame %0d arrival %0d, expected %0d", e_seq,
                             ev_arrival - pace_t0, f_rel[e_seq] + (nbeats(e_seq) - 1) * P);
                    errors = errors + 1;
                end
                if (ev_drop !== f_xdrop[e_seq]) begin
                    $display("ERROR: frame %0d drop = %0d, expected %0d", e_seq, ev_drop, f_xdrop[e_seq]);
                    errors = errors + 1;
                end else if (!ev_drop) begin
                    if (ev_elig - pace_t0 != f_xelig[e_seq]) begin
                        $display("ERROR: frame %0d eligibility %0d, expected %0d", e_seq,
                                 ev_elig - pace_t0, f_xelig[e_seq]);
                        errors = errors + 1;
                    end
                    if (ev_tx_start - pace_t0 < f_xtx[e_seq] ||
                        ev_tx_start - pace_t0 > f_xtx[e_seq] + TOL_NS) begin
                        $display("ERROR: frame %0d tx start %0d, expected %0d (+%0d)", e_seq,
                                 ev_tx_start - pace_t0, f_xtx[e_seq], TOL_NS);
                        errors = errors + 1;
                    end
                end
            end
        end
    end

    // random backpressure in the stress test
    always @(negedge clk) m_tready <= stress ? (($random & 3) != 0) : 1'b1;

    // ---------------- report ----------------
    task report_partA;
        integer s;
        reg [63:0] t0;
        begin
            $display("");
            $display(" id flow cls  len |  arrival   eligible     held | tx start    tx end   latency | check");
            for (s = 1; s <= 22; s = s + 1) begin
                t0 = r_t0[s];
                if (r_drop[s])
                    $display("%3d %3d %3d %5d | %9.3f  (%9.3f)        - |        -- dropped --          | %s",
                        s, f_flow[s], f_class[s], f_len[s],
                        (r_arr[s] - t0) / 1000.0, (r_elig[s] - t0) / 1000.0,
                        (f_chk[s] && f_xdrop[s]) ? "PASS" : "FAIL");
                else
                    $display("%3d %3d %3d %5d | %9.3f  %9.3f %8.3f | %9.3f %9.3f %9.3f | %s",
                        s, f_flow[s], f_class[s], f_len[s],
                        (r_arr[s] - t0) / 1000.0, (r_elig[s] - t0) / 1000.0,
                        (r_elig[s] - r_arr[s]) / 1000.0,
                        (r_start[s] - t0) / 1000.0, (r_end[s] - t0) / 1000.0,
                        (r_end[s] - r_arr[s]) / 1000.0,
                        (!f_xdrop[s] && (r_elig[s] - t0 == f_xelig[s]) &&
                         (r_start[s] - t0 >= f_xtx[s]) && (r_start[s] - t0 <= f_xtx[s] + TOL_NS))
                         ? "PASS" : "FAIL");
            end
            $display("");
        end
    endtask

    // ---------------- stimulus ----------------
    integer s, r, seed;
    initial begin
        seed = 32'h0A75_2026;
        for (s = 0; s < NMAX; s = s + 1) begin
            f_chk[s] = 0; r_got[s] = 1; f_flow[s] = 0; f_class[s] = 0; f_len[s] = 64;
        end

        repeat (10) @(negedge clk);
        rst_n = 1'b1;

        // ---------------- PART A: the Phase 1 scenario ----------------
        //   seq  flow cls  len   arrival(ns)   chk drop  elig      tx start (Phase 1)
        def_frame( 1, 0, 3, 1000,  100000, 1, 0,  100000,  100000);   // TEST 1 shaping
        def_frame( 2, 0, 3, 1000,  108000, 1, 0,  140000,  140000);
        def_frame( 3, 0, 3, 1000,  116000, 1, 0,  220000,  220000);
        def_frame( 4, 0, 3, 1000,  124000, 1, 0,  300000,  300000);
        def_frame( 5, 1, 0, 1000,  132000, 1, 0,  132000,  132000);   //   class 0 overtakes
        def_frame( 6, 4, 2, 1000,  400000, 1, 0,  400000,  400000);   // TEST 2 group
        def_frame( 7, 4, 2, 1000,  408000, 1, 0,  440000,  440000);
        def_frame( 8, 5, 2, 1000,  416000, 1, 0,  440000,  448000);
        def_frame( 9, 7, 3, 1000,  600000, 1, 0,  600000,  600000);   // TEST 3 MaxResidence
        def_frame(10, 7, 3, 1000,  608000, 1, 0,  640000,  640000);
        def_frame(11, 7, 3, 1000,  616000, 1, 1,       0,       0);
        def_frame(12, 7, 3, 1000,  624000, 1, 1,       0,       0);
        def_frame(13, 7, 3, 1000,  700000, 1, 0,  720000,  720000);
        def_frame(14, 9, 0, 1500,  800000, 1, 0,  800000,  800000);   // TEST 4 priority
        def_frame(15, 9, 0, 1500,  802000, 1, 0,  802000,  832000);
        def_frame(16,10, 1, 1000,  804000, 1, 0,  804000,  824000);
        def_frame(17, 8, 3, 1500,  806000, 1, 0,  806000,  812000);
        def_frame(18, 0, 3,  500, 1000000, 1, 0, 1000000, 1000000);   // TEST 5 burst after idle
        def_frame(19, 0, 3,  500, 1004000, 1, 0, 1004000, 1004000);
        def_frame(20, 0, 3,  500, 1008000, 1, 0, 1008000, 1008000);
        def_frame(21, 0, 3,  500, 1012000, 1, 0, 1040000, 1040000);
        def_frame(22, 0, 3,  500, 1016000, 1, 0, 1080000, 1080000);

        // let 130 us pass so that every bucket can start completely full
        while (now_ns < 64'd130000) @(negedge clk);

        //           flow  CIR   CBS   MaxResidence  group
        config_flow(4'd0,  100,  1500, 64'd1000000,  3'd0);
        config_flow(4'd4,  100,  1500, 64'd1000000,  3'd2);
        config_flow(4'd5,  100,  1500, 64'd1000000,  3'd2);
        config_flow(4'd7,  100,  1500, 64'd50000,    3'd4);
        config_flow(4'd8,  200,  1500, 64'd1000000,  3'd5);

        $display("---------------- PART A: tests 1-5 (Phase 1 scenario, paced, 1 Gbit/s link) ----------------");
        fork
            send_buffer(1, 22);
            begin repeat (5) @(negedge clk); pace_start_pulse; end
        join
        wait_all(1, 22);
        report_partA;

        // ---------------- PART B: stress ----------------
        $display("---------------- PART B: test 6 (60 random frames, burst, random backpressure) ----------------");
        for (s = 23; s < 83; s = s + 1) begin
            r = {$random(seed)} % 8;
            case (r)
                0: def_frame(s,  0, 3, 64 + {$random(seed)} % 1455, 0, 0, 0, 0, 0);
                1: def_frame(s,  7, 3, 64 + {$random(seed)} % 1455, 0, 0, 0, 0, 0);
                2: def_frame(s,  8, 3, 64 + {$random(seed)} % 1455, 0, 0, 0, 0, 0);
                3: def_frame(s,  4, 2, 64 + {$random(seed)} % 1455, 0, 0, 0, 0, 0);
                4: def_frame(s,  5, 2, 64 + {$random(seed)} % 1455, 0, 0, 0, 0, 0);
                5: def_frame(s,  1, 0, 64 + {$random(seed)} % 1455, 0, 0, 0, 0, 0);
                6: def_frame(s, 10, 1, 64 + {$random(seed)} % 1455, 0, 0, 0, 0, 0);
                default: def_frame(s, 12, 3, 64 + {$random(seed)} % 1455, 0, 0, 0, 0, 0); // unconfigured
            endcase
            f_rel[s] = 0;
        end
        @(negedge clk);
        cfg_pace_en = 1'b0;
        stress      = 1;
        send_buffer(23, 82);
        wait_all(23, 82);
        stress = 0;

        $display(" frames received %0d, sent %0d, dropped (MaxResidenceTime) %0d", rx_count, tx_count, drop_count);
        if (rx_count != 82 || tx_count + drop_count != 82) begin
            $display("ERROR: frame counters do not add up"); errors = errors + 1;
        end
        if (errors == 0) $display(" ALL CHECKS PASSED");
        else             $display(" %0d ERRORS", errors);
        $finish;
    end
endmodule
