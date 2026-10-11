// ats_top.v
// Asynchronous Traffic Shaper (IEEE 802.1Qcr), one egress port, NC traffic classes.
// Phase 1: behavioural model for simulation and learning. Frames are descriptors
// (id, flow, class, length); no payload bytes are moved.
//
//   in_* --> ats_ingress --(+ArrivalTime)--> ats_scheduler --(+EligibilityTime)--+
//                                                 |                              |
//                                         drop if held > MaxResidenceTime        v
//                                                                       queue[class 0..NC-1]
//                                                                                |
//                                   tx_* <-- ats_tx_select (strict priority, link model)
//
// Every module uses the same local time now_ns from ats_timer.
`timescale 1ns / 1ps
module ats_top #(
    parameter CLK_PERIOD_NS = 1,      // 1 ns tick in simulation
    parameter LINK_MBPS     = 1000,   // egress link rate
    parameter TS_W          = 64,
    parameter ID_W          = 16,
    parameter FLOW_W        = 4,      // 16 flows
    parameter GROUP_W       = 3,      // 8 scheduler groups
    parameter CLASS_W       = 2,      // 4 traffic classes
    parameter LEN_W         = 16,
    parameter Q_DEPTH       = 32      // frames per class queue (power of 2)
)(
    input  wire                        clk,
    input  wire                        rst_n,
    output wire [TS_W-1:0]             now_ns,

    // configuration
    input  wire                        cfg_we,
    input  wire [FLOW_W-1:0]           cfg_flow,
    input  wire [31:0]                 cfg_cir_mbps,
    input  wire [31:0]                 cfg_cbs_bytes,
    input  wire [TS_W-1:0]             cfg_max_res_ns,
    input  wire [GROUP_W-1:0]          cfg_group,
    input  wire [(1<<CLASS_W)-1:0]     cfg_ats_en,

    // frame received (one-clock pulse at the end of the frame)
    input  wire                        in_valid,
    input  wire [ID_W-1:0]             in_id,
    input  wire [FLOW_W-1:0]           in_flow,
    input  wire [CLASS_W-1:0]          in_class,
    input  wire [LEN_W-1:0]            in_len,

    // frame transmitted (one-clock pulse at the start of transmission)
    output wire                        tx_valid,
    output wire [ID_W-1:0]             tx_id,
    output wire [FLOW_W-1:0]           tx_flow,
    output wire [CLASS_W-1:0]          tx_class,
    output wire [LEN_W-1:0]            tx_len,
    output wire [TS_W-1:0]             tx_arrival,
    output wire [TS_W-1:0]             tx_elig,
    output wire [TS_W-1:0]             tx_start_ns,
    output wire [TS_W-1:0]             tx_end_ns,
    output wire                        link_busy,

    // statistics
    output reg  [31:0]                 drop_count,      // MaxResidenceTime exceeded
    output reg  [31:0]                 overflow_count,  // class queue was full
    output reg  [31:0]                 tx_count
);
    localparam NC = 1 << CLASS_W;
    localparam QW = ID_W + FLOW_W + LEN_W + 2*TS_W;    // {id, flow, len, arrival, elig}

    // ---------------- time ----------------
    ats_timer #(.TS_W(TS_W), .CLK_PERIOD_NS(CLK_PERIOD_NS)) u_timer (
        .clk(clk), .rst_n(rst_n), .now_ns(now_ns)
    );

    // ---------------- ingress ----------------
    wire               req_valid;
    wire [ID_W-1:0]    req_id;
    wire [FLOW_W-1:0]  req_flow;
    wire [CLASS_W-1:0] req_class;
    wire [LEN_W-1:0]   req_len;
    wire [TS_W-1:0]    req_arrival;

    ats_ingress #(
        .TS_W(TS_W), .ID_W(ID_W), .FLOW_W(FLOW_W), .CLASS_W(CLASS_W), .LEN_W(LEN_W)
    ) u_ingress (
        .clk(clk), .rst_n(rst_n), .now_ns(now_ns),
        .in_valid(in_valid), .in_id(in_id), .in_flow(in_flow),
        .in_class(in_class), .in_len(in_len),
        .req_valid(req_valid), .req_id(req_id), .req_flow(req_flow),
        .req_class(req_class), .req_len(req_len), .req_arrival(req_arrival)
    );

    // ---------------- scheduler ----------------
    wire               res_valid, res_drop;
    wire [ID_W-1:0]    res_id;
    wire [FLOW_W-1:0]  res_flow;
    wire [CLASS_W-1:0] res_class;
    wire [LEN_W-1:0]   res_len;
    wire [TS_W-1:0]    res_arrival, res_elig;

    ats_scheduler #(
        .TS_W(TS_W), .ID_W(ID_W), .FLOW_W(FLOW_W), .GROUP_W(GROUP_W),
        .CLASS_W(CLASS_W), .LEN_W(LEN_W)
    ) u_scheduler (
        .clk(clk), .rst_n(rst_n), .now_ns(now_ns),
        .cfg_we(cfg_we), .cfg_flow(cfg_flow), .cfg_cir_mbps(cfg_cir_mbps),
        .cfg_cbs_bytes(cfg_cbs_bytes), .cfg_max_res_ns(cfg_max_res_ns),
        .cfg_group(cfg_group), .cfg_ats_en(cfg_ats_en),
        .req_valid(req_valid), .req_id(req_id), .req_flow(req_flow),
        .req_class(req_class), .req_len(req_len), .req_arrival(req_arrival),
        .res_valid(res_valid), .res_drop(res_drop), .res_id(res_id),
        .res_flow(res_flow), .res_class(res_class), .res_len(res_len),
        .res_arrival(res_arrival), .res_elig(res_elig),
        .res_bucket_empty(), .res_sched_elig(), .res_group_elig()
    );

    // ---------------- per-class queues ----------------
    wire [NC-1:0]    q_rd, q_full, q_empty;
    wire [NC*QW-1:0] q_head;

    genvar c;
    generate
        for (c = 0; c < NC; c = c + 1) begin : g_class
            ats_sync_fifo #(.WIDTH(QW), .DEPTH(Q_DEPTH)) u_queue (
                .clk(clk), .rst_n(rst_n),
                .wr_en(res_valid && !res_drop && (res_class == c)),
                .din({res_id, res_flow, res_len, res_arrival, res_elig}),
                .rd_en(q_rd[c]), .dout(q_head[c*QW +: QW]),
                .full(q_full[c]), .empty(q_empty[c]), .count()
            );
        end
    endgenerate

    // ---------------- transmission selection ----------------
    ats_tx_select #(
        .TS_W(TS_W), .ID_W(ID_W), .FLOW_W(FLOW_W), .CLASS_W(CLASS_W),
        .LEN_W(LEN_W), .LINK_MBPS(LINK_MBPS)
    ) u_tx_select (
        .clk(clk), .rst_n(rst_n), .now_ns(now_ns),
        .q_empty(q_empty), .q_head(q_head), .q_rd(q_rd),
        .tx_valid(tx_valid), .tx_id(tx_id), .tx_flow(tx_flow), .tx_class(tx_class),
        .tx_len(tx_len), .tx_arrival(tx_arrival), .tx_elig(tx_elig),
        .tx_start_ns(tx_start_ns), .tx_end_ns(tx_end_ns), .link_busy(link_busy)
    );

    // ---------------- statistics ----------------
    always @(posedge clk) begin
        if (!rst_n) begin
            drop_count     <= 0;
            overflow_count <= 0;
            tx_count       <= 0;
        end else begin
            if (res_valid && res_drop)                       drop_count     <= drop_count + 1'b1;
            if (res_valid && !res_drop && q_full[res_class]) overflow_count <= overflow_count + 1'b1;
            if (tx_valid)                                    tx_count       <= tx_count + 1'b1;
        end
    end
endmodule
