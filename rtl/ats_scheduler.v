// ats_scheduler.v
// The ATS scheduler state machine of IEEE 802.1Qcr (token bucket emulation),
// synthesizable version (Phase 2).
//
// For each frame of flow f, length L, arrival time t:
//
//   LengthRecoveryDuration   = L * nsPerByte[f]
//   EmptyToFullDuration      = emptyToFull[f]            (= CBS / CIR, precomputed)
//   SchedulerEligibilityTime = BucketEmptyTime[f] + LengthRecoveryDuration
//   BucketFullTime           = BucketEmptyTime[f] + EmptyToFullDuration
//   EligibilityTime          = max(t, GroupEligibilityTime[g], SchedulerEligibilityTime)
//   if (EligibilityTime - t <= MaxResidenceTime[f]) {
//       GroupEligibilityTime[g] = EligibilityTime
//       BucketEmptyTime[f] = (EligibilityTime < BucketFullTime)
//                            ? SchedulerEligibilityTime
//                            : SchedulerEligibilityTime + EligibilityTime - BucketFullTime
//   } else discard frame (flow and group state unchanged)
//
// Hardware notes
//  - nsPerByte is unsigned fixed point Q(RATE_W-FRAC_BITS).FRAC_BITS, default Q16.16:
//      cfg_ns_per_byte   = round_up( 8000 / CIR_Mbps * 2^16 )
//      cfg_empty_to_full = (CBS_bytes * cfg_ns_per_byte) >> 16        (ns)
//    Q16.16 covers CIR from ~122 kbit/s up to >10 Gbit/s; L * nsPerByte is a
//    16 x 32 bit product (2 DSP slices). The product is truncated to whole ns.
//  - All times are unsigned ns. On configuration the bucket starts FULL:
//      BucketEmptyTime = now - EmptyToFullDuration   (saturated at 0)
//  - A flow configured with cfg_ns_per_byte = 0 (or never configured) is NOT
//    shaped, never dropped and does not touch any group state, even in an ATS
//    class (same rule as the Phase 1 model).
//  - Classes with cfg_ats_en = 0 are not shaped: EligibilityTime = ArrivalTime.
//  - One ATS frame takes 6 clocks (1 frame per 60 ns at 100 MHz; a 64-byte
//    frame lasts 672 ns on a 1 Gbit/s link, so this is >10x line rate).
//    Non-ATS / unshaped frames take 1 clock.
//  - Configure a flow while it carries no traffic. If cfg_we and the commit of
//    a frame of the same flow happen in the same clock, the configuration wins.
`timescale 1ns / 1ps
module ats_scheduler #(
    parameter TS_W      = 64,
    parameter FLOW_W    = 4,
    parameter GROUP_W   = 3,
    parameter CLASS_W   = 2,
    parameter LEN_W     = 16,
    parameter RATE_W    = 32,      // ns per byte, fixed point
    parameter FRAC_BITS = 16       // fractional bits of ns per byte
)(
    input  wire                    clk,
    input  wire                    rst_n,
    input  wire [TS_W-1:0]         now_ns,

    // configuration (one flow per cfg_we pulse)
    input  wire                    cfg_we,
    input  wire [FLOW_W-1:0]       cfg_flow,
    input  wire [RATE_W-1:0]       cfg_ns_per_byte,     // Q16.16, 0 = flow not shaped
    input  wire [TS_W-1:0]         cfg_empty_to_full,   // CBS / CIR, ns
    input  wire [TS_W-1:0]         cfg_max_residence,   // MaxResidenceTime, ns
    input  wire [GROUP_W-1:0]      cfg_group,           // scheduler group of this flow
    input  wire [(1<<CLASS_W)-1:0] cfg_ats_en,          // 1 = class is ATS shaped (static)

    // request from ingress (valid/ready)
    input  wire                    req_valid,
    output wire                    req_ready,
    input  wire [FLOW_W-1:0]       req_flow,
    input  wire [CLASS_W-1:0]      req_class,
    input  wire [LEN_W-1:0]        req_len,
    input  wire [TS_W-1:0]         req_arrival,

    // result (one-clock pulse)
    output reg                     res_valid,
    output reg                     res_drop,
    output reg  [CLASS_W-1:0]      res_class,
    output reg  [TS_W-1:0]         res_arrival,
    output reg  [TS_W-1:0]         res_elig
);
    localparam NF = 1 << FLOW_W;
    localparam NG = 1 << GROUP_W;

    localparam S_IDLE   = 3'd0,
               S_FETCH  = 3'd1,
               S_MUL    = 3'd2,
               S_SUM    = 3'd3,
               S_MAX    = 3'd4,
               S_COMMIT = 3'd5;

    // ---------------- per-flow configuration (LUT RAM, written only by cfg) ----------------
    (* ram_style = "distributed" *) reg [RATE_W-1:0]  ns_per_byte   [0:NF-1];
    (* ram_style = "distributed" *) reg [TS_W-1:0]    empty_to_full [0:NF-1];
    (* ram_style = "distributed" *) reg [TS_W-1:0]    max_res       [0:NF-1];
    (* ram_style = "distributed" *) reg [GROUP_W-1:0] group_of      [0:NF-1];

    // ---------------- per-flow / per-group state (registers) ----------------
    reg [NF-1:0]      flow_on;                     // 1 = flow configured and shaped
    reg [TS_W-1:0]    bucket_empty  [0:NF-1];      // BucketEmptyTime
    reg [TS_W-1:0]    group_elig    [0:NG-1];      // GroupEligibilityTime

    reg [2:0]         state;
    reg [FLOW_W-1:0]  r_flow;
    reg [CLASS_W-1:0] r_class;
    reg [LEN_W-1:0]   r_len;
    reg [TS_W-1:0]    r_arr;
    reg [RATE_W-1:0]  r_rate;
    reg [GROUP_W-1:0] r_grp;
    reg [TS_W-1:0]    r_e2f, r_maxres, r_bet, r_gelig;
    reg [TS_W-1:0]    r_lenrec, r_sched, r_full, r_elig;

    assign req_ready = (state == S_IDLE);

    // frame is not shaped: non-ATS class, or flow not configured
    wire bypass = !cfg_ats_en[req_class] || !flow_on[req_flow];

    // LengthRecoveryDuration = length * nsPerByte, fractional bits dropped
    wire [LEN_W+RATE_W-1:0] product   = r_len * r_rate;
    wire [LEN_W+RATE_W-1:0] product_q = product >> FRAC_BITS;
    wire [TS_W-1:0]         lenrec    = product_q;          // zero-extended / truncated to TS_W

    // max of three times
    wire [TS_W-1:0] max_a = (r_arr > r_gelig) ? r_arr : r_gelig;
    wire [TS_W-1:0] max_b = (max_a > r_sched) ? max_a : r_sched;

    // full bucket at configuration time
    wire [TS_W-1:0] cfg_bet = (now_ns > cfg_empty_to_full) ? (now_ns - cfg_empty_to_full)
                                                           : {TS_W{1'b0}};

    // configuration memories (no reset so they map to LUT RAM)
    always @(posedge clk) begin
        if (cfg_we) begin
            ns_per_byte[cfg_flow]   <= cfg_ns_per_byte;
            empty_to_full[cfg_flow] <= cfg_empty_to_full;
            max_res[cfg_flow]       <= cfg_max_residence;
            group_of[cfg_flow]      <= cfg_group;
        end
    end

    integer i;
    always @(posedge clk) begin
        if (!rst_n) begin
            state       <= S_IDLE;
            res_valid   <= 1'b0;
            res_drop    <= 1'b0;
            res_class   <= 0;
            res_arrival <= 0;
            res_elig    <= 0;
            flow_on     <= 0;
            for (i = 0; i < NF; i = i + 1)
                bucket_empty[i] <= 0;
            for (i = 0; i < NG; i = i + 1)
                group_elig[i] <= 0;
        end else begin
            res_valid <= 1'b0;

            case (state)
                S_IDLE: begin
                    if (req_valid) begin
                        if (bypass) begin
                            // not shaped: eligible immediately, no state change
                            res_valid   <= 1'b1;
                            res_drop    <= 1'b0;
                            res_class   <= req_class;
                            res_arrival <= req_arrival;
                            res_elig    <= req_arrival;
                        end else begin
                            r_flow  <= req_flow;
                            r_class <= req_class;
                            r_len   <= req_len;
                            r_arr   <= req_arrival;
                            state   <= S_FETCH;
                        end
                    end
                end

                S_FETCH: begin            // read this flow's parameters and state
                    r_rate   <= ns_per_byte[r_flow];
                    r_e2f    <= empty_to_full[r_flow];
                    r_maxres <= max_res[r_flow];
                    r_grp    <= group_of[r_flow];
                    r_bet    <= bucket_empty[r_flow];
                    state    <= S_MUL;
                end

                S_MUL: begin              // LengthRecoveryDuration (DSP)
                    r_lenrec <= lenrec;
                    r_gelig  <= group_elig[r_grp];
                    state    <= S_SUM;
                end

                S_SUM: begin
                    r_sched <= r_bet + r_lenrec;   // SchedulerEligibilityTime
                    r_full  <= r_bet + r_e2f;      // BucketFullTime
                    state   <= S_MAX;
                end

                S_MAX: begin
                    r_elig <= max_b;               // EligibilityTime
                    state  <= S_COMMIT;
                end

                S_COMMIT: begin
                    res_valid   <= 1'b1;
                    res_class   <= r_class;
                    res_arrival <= r_arr;
                    res_elig    <= r_elig;
                    // r_elig >= r_arr always, so this subtraction never underflows
                    if ((r_elig - r_arr) <= r_maxres) begin
                        res_drop          <= 1'b0;
                        group_elig[r_grp] <= r_elig;
                        if (r_elig < r_full)
                            bucket_empty[r_flow] <= r_sched;
                        else
                            bucket_empty[r_flow] <= r_sched + (r_elig - r_full);
                    end else begin
                        res_drop <= 1'b1;          // would wait too long: discard
                    end
                    state <= S_IDLE;
                end

                default: state <= S_IDLE;
            endcase

            // configuration last, so it wins over a same-cycle commit
            if (cfg_we) begin
                flow_on[cfg_flow]      <= (cfg_ns_per_byte != 0);
                bucket_empty[cfg_flow] <= cfg_bet;      // bucket starts full
            end
        end
    end
endmodule
