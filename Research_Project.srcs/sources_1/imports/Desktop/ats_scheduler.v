// ats_scheduler.v
// The ATS scheduler state machine of IEEE 802.1Qcr (token bucket emulation),
// written as directly as possible for learning in simulation (Phase 1).
//
// Per flow f the configuration is CIR (Mbit/s), CBS (bytes), MaxResidenceTime
// and the scheduler group g. For each frame of flow f, length L, arrival time t:
//
//   LengthRecoveryDuration   = L   / CIR      (time to earn L bytes of tokens)
//   EmptyToFullDuration      = CBS / CIR      (time to refill an empty bucket)
//   SchedulerEligibilityTime = BucketEmptyTime[f] + LengthRecoveryDuration
//   BucketFullTime           = BucketEmptyTime[f] + EmptyToFullDuration
//   EligibilityTime          = max(t, GroupEligibilityTime[g], SchedulerEligibilityTime)
//   if (EligibilityTime <= t + MaxResidenceTime[f]) {
//       GroupEligibilityTime[g] = EligibilityTime
//       BucketEmptyTime[f] = (EligibilityTime < BucketFullTime)
//                            ? SchedulerEligibilityTime
//                            : SchedulerEligibilityTime + EligibilityTime - BucketFullTime
//   } else discard frame
//
// BucketEmptyTime is "the time at which the bucket was (or will be) empty":
// tokens available at time t = (t - BucketEmptyTime) * CIR, capped at CBS.
//
// Phase 1 simplifications (simulation only, NOT meant for synthesis):
//  - CIR is given in Mbit/s and divisions are done directly with "/"
//    (1 byte at R Mbit/s takes 8000/R ns). Results are truncated to whole ns.
//  - The whole computation is done in one clock cycle.
//  - Times are signed so that a bucket can start full at time 0:
//    on configuration BucketEmptyTime = now - EmptyToFullDuration (may be < 0).
//  - Classes with cfg_ats_en = 0 are not shaped: EligibilityTime = arrival time.
//  - A flow with CIR = 0 (not configured) is not shaped and never dropped.
//
// res_bucket_empty / res_sched_elig / res_group_elig are extra outputs that
// show the inputs of the max() above, so the testbench can explain each decision.
`timescale 1ns / 1ps
module ats_scheduler #(
    parameter TS_W    = 64,
    parameter ID_W    = 16,
    parameter FLOW_W  = 4,
    parameter GROUP_W = 3,
    parameter CLASS_W = 2,
    parameter LEN_W   = 16
)(
    input  wire                    clk,
    input  wire                    rst_n,
    input  wire [TS_W-1:0]         now_ns,

    // configuration (one flow per cfg_we pulse)
    input  wire                    cfg_we,
    input  wire [FLOW_W-1:0]       cfg_flow,
    input  wire [31:0]             cfg_cir_mbps,     // CIR, Mbit/s
    input  wire [31:0]             cfg_cbs_bytes,    // CBS, bytes
    input  wire [TS_W-1:0]         cfg_max_res_ns,   // MaxResidenceTime, ns
    input  wire [GROUP_W-1:0]      cfg_group,        // scheduler group of this flow
    input  wire [(1<<CLASS_W)-1:0] cfg_ats_en,       // 1 = class is ATS shaped

    // frame from ingress
    input  wire                    req_valid,
    input  wire [ID_W-1:0]         req_id,
    input  wire [FLOW_W-1:0]       req_flow,
    input  wire [CLASS_W-1:0]      req_class,
    input  wire [LEN_W-1:0]        req_len,
    input  wire [TS_W-1:0]         req_arrival,

    // result (one-clock pulse)
    output reg                     res_valid,
    output reg                     res_drop,
    output reg  [ID_W-1:0]         res_id,
    output reg  [FLOW_W-1:0]       res_flow,
    output reg  [CLASS_W-1:0]      res_class,
    output reg  [LEN_W-1:0]        res_len,
    output reg  [TS_W-1:0]         res_arrival,
    output reg  [TS_W-1:0]         res_elig,
    // explanation of the decision (for the simulation log)
    output reg  signed [TS_W-1:0]  res_bucket_empty,  // BucketEmptyTime before this frame
    output reg  signed [TS_W-1:0]  res_sched_elig,    // SchedulerEligibilityTime
    output reg  signed [TS_W-1:0]  res_group_elig     // GroupEligibilityTime before this frame
);
    localparam NF = 1 << FLOW_W;
    localparam NG = 1 << GROUP_W;
    localparam signed [TS_W-1:0] T_INF = {1'b0, {(TS_W-1){1'b1}}};   // "never"

    // per-flow configuration
    reg [31:0]             cir_mbps     [0:NF-1];
    reg [31:0]             cbs_bytes    [0:NF-1];
    reg signed [TS_W-1:0]  max_res      [0:NF-1];
    reg [GROUP_W-1:0]      group_of     [0:NF-1];
    // per-flow and per-group state
    reg signed [TS_W-1:0]  bucket_empty [0:NF-1];   // BucketEmptyTime
    reg signed [TS_W-1:0]  group_elig   [0:NG-1];   // GroupEligibilityTime

    // time (ns) to send or earn "bytes" at "mbps" Mbit/s
    function [TS_W-1:0] bytes_to_ns;
        input [TS_W-1:0] bytes;
        input [31:0]     mbps;
        begin
            if (mbps == 0) bytes_to_ns = 0;
            else           bytes_to_ns = (bytes * 8000) / mbps;
        end
    endfunction

    // ---------------- the 802.1Qcr computation for the incoming frame ----------------
    wire [GROUP_W-1:0]     grp           = group_of[req_flow];
    wire signed [TS_W-1:0] arrival       = req_arrival;
    wire signed [TS_W-1:0] bet           = bucket_empty[req_flow];
    wire signed [TS_W-1:0] gelig         = group_elig[grp];
    wire signed [TS_W-1:0] len_recovery  = bytes_to_ns(req_len, cir_mbps[req_flow]);
    wire signed [TS_W-1:0] empty_to_full = bytes_to_ns(cbs_bytes[req_flow], cir_mbps[req_flow]);

    wire signed [TS_W-1:0] sched_elig    = bet + len_recovery;    // SchedulerEligibilityTime
    wire signed [TS_W-1:0] bucket_full   = bet + empty_to_full;   // BucketFullTime

    wire signed [TS_W-1:0] max_ag        = (arrival > gelig)     ? arrival : gelig;
    wire signed [TS_W-1:0] elig          = (max_ag > sched_elig) ? max_ag  : sched_elig;

    wire                   shaped        = cfg_ats_en[req_class];
    wire                   too_late      = (elig - arrival) > max_res[req_flow];

    wire signed [TS_W-1:0] new_bet       = (elig < bucket_full)
                                           ? sched_elig
                                           : sched_elig + (elig - bucket_full);

    // bucket starts full when a flow is configured
    wire signed [TS_W-1:0] cfg_e2f       = bytes_to_ns(cfg_cbs_bytes, cfg_cir_mbps);
    wire signed [TS_W-1:0] cfg_now       = now_ns;

    integer i;
    always @(posedge clk) begin
        if (!rst_n) begin
            res_valid        <= 1'b0;
            res_drop         <= 1'b0;
            res_id           <= 0;
            res_flow         <= 0;
            res_class        <= 0;
            res_len          <= 0;
            res_arrival      <= 0;
            res_elig         <= 0;
            res_bucket_empty <= 0;
            res_sched_elig   <= 0;
            res_group_elig   <= 0;
            for (i = 0; i < NF; i = i + 1) begin
                cir_mbps[i]     <= 0;          // unconfigured = no shaping
                cbs_bytes[i]    <= 0;
                max_res[i]      <= T_INF;      // unconfigured = never dropped
                group_of[i]     <= 0;
                bucket_empty[i] <= 0;
            end
            for (i = 0; i < NG; i = i + 1)
                group_elig[i] <= 0;
        end else begin
            res_valid <= 1'b0;

            if (cfg_we) begin
                cir_mbps[cfg_flow]     <= cfg_cir_mbps;
                cbs_bytes[cfg_flow]    <= cfg_cbs_bytes;
                max_res[cfg_flow]      <= cfg_max_res_ns;
                group_of[cfg_flow]     <= cfg_group;
                bucket_empty[cfg_flow] <= cfg_now - cfg_e2f;   // full bucket
            end

            if (req_valid) begin
                res_valid        <= 1'b1;
                res_id           <= req_id;
                res_flow         <= req_flow;
                res_class        <= req_class;
                res_len          <= req_len;
                res_arrival      <= req_arrival;
                res_bucket_empty <= bet;
                res_sched_elig   <= sched_elig;
                res_group_elig   <= gelig;

                if (!shaped) begin
                    // not an ATS class: eligible immediately
                    res_drop <= 1'b0;
                    res_elig <= req_arrival;
                end else if (too_late) begin
                    // would wait longer than MaxResidenceTime: discard,
                    // the flow and group state are NOT updated
                    res_drop <= 1'b1;
                    res_elig <= elig;
                end else begin
                    res_drop                <= 1'b0;
                    res_elig                <= elig;
                    group_elig[grp]         <= elig;
                    bucket_empty[req_flow]  <= new_bet;
                end
            end
        end
    end
endmodule
