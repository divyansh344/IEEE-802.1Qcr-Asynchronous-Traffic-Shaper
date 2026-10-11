// tb_ats_top.v  -  Phase 1 testbench (simulation source, top = tb_ats_top)
//
// Self-checking testbench for the IEEE 802.1Qcr Asynchronous Traffic Shaper.
// Each frame arrives at an exact, chosen time, so every expected EligibilityTime
// can be worked out by hand from the algorithm (see the comments of each test).
//
//   clock      : 1 GHz -> 1 tick = 1 ns (simulation only, exact time stamps)
//   egress link: 1 Gbit/s  -> 1000 B take 8 us, 1500 B take 12 us, 500 B take 4 us
//   classes    : 3 and 2 are ATS shaped, 1 and 0 are plain strict priority
//
//   TEST 1  token bucket shaping (CIR, CBS) + an unshaped frame overtaking
//   TEST 2  scheduler group (interleaved regulator): GroupEligibilityTime
//   TEST 3  MaxResidenceTime: frames that would wait too long are discarded
//   TEST 4  strict priority on a busy link, eligibility time vs transmission time
//   TEST 5  burst after idle: the bucket refills up to CBS
//
// Output:
//   - an explanation per frame in the Tcl console:
//       tokens = bytes in the bucket at arrival, (arrival - BucketEmptyTime) * CIR, max CBS.
//                Negative = tokens already promised to earlier frames that are still held.
//       max(arrival, group, bucket) = the three terms of EligibilityTime (in us)
//   - a final table with PASS/FAIL per frame
//   - ats_results.csv (in <project>/ATS_RP.sim/sim_1/behav/xsim/) for plots/report
//
// Run in Vivado: Run Behavioral Simulation, then "run all" ONCE (it ends with $finish).
`timescale 1ns / 1ps
module tb_ats_top;

    // ---------------- parameters ----------------
    localparam LINK_MBPS     = 1000;
    localparam PROC_DELAY_NS = 3;     // model pipeline: ingress -> scheduler -> queue -> tx (3 ticks)
    localparam MAX_FRAMES    = 32;

    // ---------------- clock and reset ----------------
    reg clk = 1'b0;
    always #0.5 clk = ~clk;           // 1 GHz, 1 ns per tick
    reg rst_n = 1'b0;

    // ---------------- DUT signals ----------------
    reg         cfg_we         = 0;
    reg  [3:0]  cfg_flow       = 0;
    reg  [31:0] cfg_cir_mbps   = 0;
    reg  [31:0] cfg_cbs_bytes  = 0;
    reg  [63:0] cfg_max_res_ns = 0;
    reg  [2:0]  cfg_group      = 0;
    reg  [3:0]  cfg_ats_en     = 4'b1100;   // classes 3 and 2 are ATS

    reg         in_valid = 0;
    reg  [15:0] in_id    = 0;
    reg  [3:0]  in_flow  = 0;
    reg  [1:0]  in_class = 0;
    reg  [15:0] in_len   = 0;

    wire [63:0] now_ns;
    wire        tx_valid;
    wire [15:0] tx_id;
    wire [3:0]  tx_flow;
    wire [1:0]  tx_class;
    wire [15:0] tx_len;
    wire [63:0] tx_arrival, tx_elig, tx_start_ns, tx_end_ns;
    wire        link_busy;
    wire [31:0] drop_count, overflow_count, tx_count;

    ats_top #(.CLK_PERIOD_NS(1), .LINK_MBPS(LINK_MBPS)) dut (
        .clk(clk), .rst_n(rst_n), .now_ns(now_ns),
        .cfg_we(cfg_we), .cfg_flow(cfg_flow), .cfg_cir_mbps(cfg_cir_mbps),
        .cfg_cbs_bytes(cfg_cbs_bytes), .cfg_max_res_ns(cfg_max_res_ns),
        .cfg_group(cfg_group), .cfg_ats_en(cfg_ats_en),
        .in_valid(in_valid), .in_id(in_id), .in_flow(in_flow),
        .in_class(in_class), .in_len(in_len),
        .tx_valid(tx_valid), .tx_id(tx_id), .tx_flow(tx_flow), .tx_class(tx_class),
        .tx_len(tx_len), .tx_arrival(tx_arrival), .tx_elig(tx_elig),
        .tx_start_ns(tx_start_ns), .tx_end_ns(tx_end_ns), .link_busy(link_busy),
        .drop_count(drop_count), .overflow_count(overflow_count), .tx_count(tx_count)
    );

    // ---------------- per-flow config copy (only for the log) ----------------
    reg [31:0] flow_cir [0:15];
    reg [31:0] flow_cbs [0:15];

    // ---------------- per-frame record (index = frame id) ----------------
    reg [3:0]  f_flow     [0:MAX_FRAMES-1];
    reg [1:0]  f_class    [0:MAX_FRAMES-1];
    reg [15:0] f_len      [0:MAX_FRAMES-1];
    reg [63:0] f_arr      [0:MAX_FRAMES-1];
    reg [63:0] f_elig     [0:MAX_FRAMES-1];
    reg [63:0] f_start    [0:MAX_FRAMES-1];
    reg [63:0] f_end      [0:MAX_FRAMES-1];
    reg        f_seen     [0:MAX_FRAMES-1];   // scheduler decided
    reg        f_drop     [0:MAX_FRAMES-1];
    reg        f_sent     [0:MAX_FRAMES-1];
    reg        f_used     [0:MAX_FRAMES-1];   // frame was sent by the testbench
    // expectations (worked out by hand)
    reg [63:0] e_elig     [0:MAX_FRAMES-1];
    reg [63:0] e_start    [0:MAX_FRAMES-1];
    reg        e_drop     [0:MAX_FRAMES-1];

    integer k;
    initial begin
        for (k = 0; k < MAX_FRAMES; k = k + 1) begin
            f_seen[k] = 0; f_drop[k] = 0; f_sent[k] = 0; f_used[k] = 0;
            f_arr[k] = 0; f_elig[k] = 0; f_start[k] = 0; f_end[k] = 0;
            e_elig[k] = 0; e_start[k] = 0; e_drop[k] = 0;
        end
        for (k = 0; k < 16; k = k + 1) begin
            flow_cir[k] = 0; flow_cbs[k] = 0;
        end
    end

    // ---------------- helper tasks (all stimulus is driven on the falling edge) ----------------

    // configure one flow: CIR in Mbit/s, CBS in bytes, MaxResidenceTime in ns
    task config_flow;
        input [3:0]  flow;
        input [31:0] cir_mbps;
        input [31:0] cbs_bytes;
        input [63:0] max_res_ns;
        input [2:0]  group;
        begin
            cfg_we         = 1'b1;
            cfg_flow       = flow;
            cfg_cir_mbps   = cir_mbps;
            cfg_cbs_bytes  = cbs_bytes;
            cfg_max_res_ns = max_res_ns;
            cfg_group      = group;
            @(negedge clk);
            cfg_we         = 1'b0;
            flow_cir[flow] = cir_mbps;
            flow_cbs[flow] = cbs_bytes;
            $display("  config flow %0d: CIR %0d Mbit/s, CBS %0d B, MaxResidenceTime %0.1f us, group %0d",
                     flow, cir_mbps, cbs_bytes, max_res_ns / 1000.0, group);
        end
    endtask

    // a frame finishes arriving at time t_ns (its ArrivalTime)
    task frame_at;
        input [63:0] t_ns;
        input [15:0] id;
        input [3:0]  flow;
        input [1:0]  cls;
        input [15:0] len;
        begin
            if (now_ns > t_ns)
                $display("  WARNING: frame %0d requested at %0d ns but time is already %0d ns",
                         id, t_ns, now_ns);
            while (now_ns < t_ns) @(negedge clk);
            in_valid = 1'b1;
            in_id    = id;
            in_flow  = flow;
            in_class = cls;
            in_len   = len;
            @(negedge clk);
            in_valid = 1'b0;
            f_used[id]  = 1'b1;
            f_flow[id]  = flow;
            f_class[id] = cls;
            f_len[id]   = len;
        end
    endtask

    // expected result of a frame
    task expect_tx;
        input [15:0] id;
        input [63:0] elig_ns;
        input [63:0] start_ns;    // ideal start on the link (model adds up to PROC_DELAY_NS)
        begin
            e_drop[id]  = 1'b0;
            e_elig[id]  = elig_ns;
            e_start[id] = start_ns;
        end
    endtask

    task expect_drop;
        input [15:0] id;
        begin
            e_drop[id] = 1'b1;
        end
    endtask

    task wait_until;
        input [63:0] t_ns;
        begin
            while (now_ns < t_ns) @(negedge clk);
        end
    endtask

    // ---------------- monitors ----------------
    real r_arr, r_bet, r_tokens, r_held, r_group, r_sched;
    always @(posedge clk) begin
        // scheduler decision for one frame
        if (dut.u_scheduler.res_valid) begin
            f_seen[dut.u_scheduler.res_id] = 1'b1;
            f_arr [dut.u_scheduler.res_id] = dut.u_scheduler.res_arrival;
            f_elig[dut.u_scheduler.res_id] = dut.u_scheduler.res_elig;
            f_drop[dut.u_scheduler.res_id] = dut.u_scheduler.res_drop;

            r_arr  = dut.u_scheduler.res_arrival;
            r_held = dut.u_scheduler.res_elig;
            r_held = r_held - r_arr;
            $display("%10.3f us  ARRIVE frame %0d (flow %0d, class %0d, %0d B)",
                     r_arr / 1000.0, dut.u_scheduler.res_id, dut.u_scheduler.res_flow,
                     dut.u_scheduler.res_class, dut.u_scheduler.res_len);

            if (!cfg_ats_en[dut.u_scheduler.res_class]) begin
                $display("              not an ATS class -> eligible immediately");
            end else begin
                // tokens in the bucket at arrival = (arrival - BucketEmptyTime) * CIR, max CBS
                r_bet    = dut.u_scheduler.res_bucket_empty;
                r_group  = dut.u_scheduler.res_group_elig;
                r_sched  = dut.u_scheduler.res_sched_elig;
                r_tokens = (r_arr - r_bet) * flow_cir[dut.u_scheduler.res_flow] / 8000.0;
                if (r_tokens > flow_cbs[dut.u_scheduler.res_flow])
                    r_tokens = flow_cbs[dut.u_scheduler.res_flow];
                $display("              tokens %0.0f B | max(arrival %0.3f, group %0.3f, bucket %0.3f) = %0.3f us",
                         r_tokens, r_arr / 1000.0, r_group / 1000.0, r_sched / 1000.0,
                         dut.u_scheduler.res_elig / 1000.0);
                if (dut.u_scheduler.res_drop)
                    $display("              DROP: would be held %0.3f us > MaxResidenceTime", r_held / 1000.0);
                else
                    $display("              eligible at %0.3f us (held %0.3f us)",
                             dut.u_scheduler.res_elig / 1000.0, r_held / 1000.0);
            end
        end

        // frame starts on the egress link
        if (tx_valid) begin
            f_sent [tx_id] = 1'b1;
            f_start[tx_id] = tx_start_ns;
            f_end  [tx_id] = tx_end_ns;
            $display("%10.3f us  TX     frame %0d (class %0d) on the link until %0.3f us",
                     tx_start_ns / 1000.0, tx_id, tx_class, tx_end_ns / 1000.0);
        end
    end

    // ---------------- final report ----------------
    integer fd, n_pass, n_fail;
    reg     ok;
    task report;
        begin
            n_pass = 0;
            n_fail = 0;
            fd = $fopen("ats_results.csv", "w");
            $fwrite(fd, "frame,flow,class,len_B,arrival_ns,eligibility_ns,held_ns,tx_start_ns,tx_end_ns,latency_ns,dropped,exp_eligibility_ns,exp_tx_start_ns,check\n");

            $display("");
            $display("==================================== RESULTS ====================================");
            $display(" id flow cls  len |  arrival   eligible     held | tx start    tx end   latency | check");
            $display("                  |     (us)       (us)     (us) |    (us)      (us)      (us) |");
            $display("---------------------------------------------------------------------------------");
            for (k = 0; k < MAX_FRAMES; k = k + 1) begin
                if (f_used[k]) begin
                    if (e_drop[k])
                        ok = f_seen[k] && f_drop[k] && !f_sent[k];
                    else
                        ok = f_seen[k] && !f_drop[k] && f_sent[k] &&
                             (f_elig[k] == e_elig[k]) &&
                             (f_start[k] >= e_start[k]) &&
                             (f_start[k] <= e_start[k] + PROC_DELAY_NS);
                    if (ok) n_pass = n_pass + 1;
                    else    n_fail = n_fail + 1;

                    if (f_drop[k])
                        $display(" %2d  %2d   %0d  %4d | %9.3f  (%8.3f)        - |        -- dropped --          | %s",
                                 k, f_flow[k], f_class[k], f_len[k],
                                 f_arr[k] / 1000.0, f_elig[k] / 1000.0, ok ? "PASS" : "FAIL");
                    else
                        $display(" %2d  %2d   %0d  %4d | %9.3f  %9.3f  %7.3f | %9.3f %9.3f %9.3f | %s",
                                 k, f_flow[k], f_class[k], f_len[k],
                                 f_arr[k] / 1000.0, f_elig[k] / 1000.0, (f_elig[k] - f_arr[k]) / 1000.0,
                                 f_start[k] / 1000.0, f_end[k] / 1000.0, (f_end[k] - f_arr[k]) / 1000.0,
                                 ok ? "PASS" : "FAIL");

                    $fwrite(fd, "%0d,%0d,%0d,%0d,%0d,%0d,%0d,%0d,%0d,%0d,%0d,%0d,%0d,%s\n",
                            k, f_flow[k], f_class[k], f_len[k], f_arr[k], f_elig[k],
                            f_elig[k] - f_arr[k],
                            f_drop[k] ? 0 : f_start[k], f_drop[k] ? 0 : f_end[k],
                            f_drop[k] ? 0 : f_end[k] - f_arr[k],
                            f_drop[k], e_drop[k] ? 0 : e_elig[k], e_drop[k] ? 0 : e_start[k],
                            ok ? "PASS" : "FAIL");
                end
            end
            $fclose(fd);
            $display("---------------------------------------------------------------------------------");
            $display(" frames sent %0d, dropped (MaxResidenceTime) %0d, queue overflow %0d",
                     tx_count, drop_count, overflow_count);
            if (n_fail == 0)
                $display(" ALL %0d CHECKS PASSED", n_pass);
            else
                $display(" %0d PASSED, %0d FAILED", n_pass, n_fail);
            $display(" per-frame data written to ats_results.csv");
            $display("=================================================================================");
        end
    endtask

    // ---------------- stimulus ----------------
    initial begin
        repeat (5) @(negedge clk);
        rst_n = 1'b1;
        @(negedge clk);

        $display("---------------- configuration ----------------");
        //           flow  CIR Mbps  CBS B  MaxResidence ns  group
        config_flow(4'd0,  100,      1500,  64'd1000000,     3'd0);   // TEST 1, 5
        config_flow(4'd4,  100,      1500,  64'd1000000,     3'd2);   // TEST 2
        config_flow(4'd5,  100,      1500,  64'd1000000,     3'd2);   // TEST 2 (same group as flow 4)
        config_flow(4'd7,  100,      1500,  64'd50000,       3'd4);   // TEST 3 (50 us)
        config_flow(4'd8,  200,      1500,  64'd1000000,     3'd5);   // TEST 4
        // flows 1, 9 and 10 use classes 0/1 (not ATS) and need no configuration.
        // All buckets start FULL (1500 B of tokens).

        // ======================================================================
        // TEST 1: token bucket shaping. Flow 0, CIR 100 Mbit/s -> 80 ns per byte,
        // CBS 1500 B. Four 1000 B frames back-to-back (8 us apart at 1 Gbit/s).
        //  f1 @100 us: bucket full (1500 B)      -> eligible 100 us, 500 B left
        //  f2 @108 us: 500+100 B, needs 1000 B   -> waits for 400 B = 32 us -> 140 us
        //  f3 @116 us: bucket empty at 140 us    -> 140 + 1000*80 ns = 220 us
        //  f4 @124 us:                              220 + 80 = 300 us
        //  f5 @132 us: class 0 (not shaped)      -> sent at once, overtakes f3 and f4
        // ======================================================================
        wait_until(64'd90000);
        $display("---------------- TEST 1: token bucket shaping ----------------");
        frame_at(64'd100000, 16'd1, 4'd0, 2'd3, 16'd1000);  expect_tx(1, 64'd100000, 64'd100000);
        frame_at(64'd108000, 16'd2, 4'd0, 2'd3, 16'd1000);  expect_tx(2, 64'd140000, 64'd140000);
        frame_at(64'd116000, 16'd3, 4'd0, 2'd3, 16'd1000);  expect_tx(3, 64'd220000, 64'd220000);
        frame_at(64'd124000, 16'd4, 4'd0, 2'd3, 16'd1000);  expect_tx(4, 64'd300000, 64'd300000);
        frame_at(64'd132000, 16'd5, 4'd1, 2'd0, 16'd1000);  expect_tx(5, 64'd132000, 64'd132000);

        // ======================================================================
        // TEST 2: scheduler group (interleaved regulator). Flows 4 and 5 share
        // group 2, class 2. Frames of a group leave in arrival order, so a frame
        // can never become eligible earlier than the previous frame of its group.
        //  f6 @400 us flow 4: bucket full            -> 400 us
        //  f7 @408 us flow 4: needs 400 B more        -> 440 us
        //  f8 @416 us flow 5: OWN bucket is full, but GroupEligibilityTime = 440 us
        //                     -> eligible 440 us; link busy with f7 until 448 us
        // ======================================================================
        wait_until(64'd390000);
        $display("---------------- TEST 2: scheduler group ----------------");
        frame_at(64'd400000, 16'd6, 4'd4, 2'd2, 16'd1000);  expect_tx(6, 64'd400000, 64'd400000);
        frame_at(64'd408000, 16'd7, 4'd4, 2'd2, 16'd1000);  expect_tx(7, 64'd440000, 64'd440000);
        frame_at(64'd416000, 16'd8, 4'd5, 2'd2, 16'd1000);  expect_tx(8, 64'd440000, 64'd448000);

        // ======================================================================
        // TEST 3: MaxResidenceTime = 50 us. Flow 7, class 3, same bucket as TEST 1.
        //  f9  @600 us: 600 us (held 0)
        //  f10 @608 us: 640 us (held 32 us)           -> accepted
        //  f11 @616 us: would be 720 us (held 104 us) -> DROPPED
        //  f12 @624 us: would be 720 us (held  96 us) -> DROPPED
        //  f13 @700 us: 720 us (held 20 us) -> accepted. Dropped frames did not
        //               use any tokens, so the bucket state is unchanged.
        // ======================================================================
        wait_until(64'd590000);
        $display("---------------- TEST 3: MaxResidenceTime ----------------");
        frame_at(64'd600000, 16'd9,  4'd7, 2'd3, 16'd1000);  expect_tx(9,  64'd600000, 64'd600000);
        frame_at(64'd608000, 16'd10, 4'd7, 2'd3, 16'd1000);  expect_tx(10, 64'd640000, 64'd640000);
        frame_at(64'd616000, 16'd11, 4'd7, 2'd3, 16'd1000);  expect_drop(11);
        frame_at(64'd624000, 16'd12, 4'd7, 2'd3, 16'd1000);  expect_drop(12);
        frame_at(64'd700000, 16'd13, 4'd7, 2'd3, 16'd1000);  expect_tx(13, 64'd720000, 64'd720000);

        // ======================================================================
        // TEST 4: strict priority on a busy link (frames from several ingress
        // ports meet at one egress port). Eligible does not mean transmitted.
        //  f14 @800 us class 0, 1500 B: link free -> 800..812 us
        //  f15 @802 us class 0, 1500 B: eligible, waits for the link
        //  f16 @804 us class 1, 1000 B: eligible, waits for the link
        //  f17 @806 us class 3 (ATS, 200 Mbit/s, bucket full): eligible, waits
        //  link free at 812 us: highest class first -> f17, f16, f15
        //  (no pre-emption: f17 had to wait for f14 although it has higher priority)
        // ======================================================================
        wait_until(64'd790000);
        $display("---------------- TEST 4: strict priority on a busy link ----------------");
        frame_at(64'd800000, 16'd14, 4'd9,  2'd0, 16'd1500);  expect_tx(14, 64'd800000, 64'd800000);
        frame_at(64'd802000, 16'd15, 4'd9,  2'd0, 16'd1500);  expect_tx(15, 64'd802000, 64'd832000);
        frame_at(64'd804000, 16'd16, 4'd10, 2'd1, 16'd1000);  expect_tx(16, 64'd804000, 64'd824000);
        frame_at(64'd806000, 16'd17, 4'd8,  2'd3, 16'd1500);  expect_tx(17, 64'd806000, 64'd812000);

        // ======================================================================
        // TEST 5: burst after idle. Flow 0 has been idle since 300 us, so its
        // bucket is full again (CBS = 1500 B). Five 500 B frames, 4 us apart.
        //  f18..f20: 3 x 500 B = CBS -> pass at line rate (1000, 1004, 1008 us)
        //            (+50 B of tokens are earned in each 4 us gap)
        //  f21: bucket nearly empty -> 1040 us,  f22 -> 1080 us (500 B per 40 us)
        // ======================================================================
        wait_until(64'd990000);
        $display("---------------- TEST 5: burst after idle (CBS) ----------------");
        frame_at(64'd1000000, 16'd18, 4'd0, 2'd3, 16'd500);  expect_tx(18, 64'd1000000, 64'd1000000);
        frame_at(64'd1004000, 16'd19, 4'd0, 2'd3, 16'd500);  expect_tx(19, 64'd1004000, 64'd1004000);
        frame_at(64'd1008000, 16'd20, 4'd0, 2'd3, 16'd500);  expect_tx(20, 64'd1008000, 64'd1008000);
        frame_at(64'd1012000, 16'd21, 4'd0, 2'd3, 16'd500);  expect_tx(21, 64'd1040000, 64'd1040000);
        frame_at(64'd1016000, 16'd22, 4'd0, 2'd3, 16'd500);  expect_tx(22, 64'd1080000, 64'd1080000);

        wait_until(64'd1100000);
        report;
        $finish;
    end
endmodule
