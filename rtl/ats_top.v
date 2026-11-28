// ats_top.v
// Asynchronous Traffic Shaper (IEEE 802.1Qcr), one egress port, NC traffic classes.
// Synthesizable core for the Kria KR260 (Phase 2). Plain Verilog-2001.
//
//   s_axis --> ats_ingress --(beats)--> data FIFO[class] (BRAM) ---------> ats_tx_select --> m_axis
//                   |   (ArrivalTime)                               ^        |  strict priority
//                   +--(flow,class,len,arrival)--> ats_scheduler --> desc FIFO[class] (LUTRAM)
//                                                   (EligibilityTime / drop)  +--> ev_* (per-frame record)
//
// This module has NO AXI-Lite interface: cfg_*, status and ev_* are plain ports.
// An AXI-Lite wrapper (register file + event FIFO) is added around it when the
// IP is packaged (see README_PHASE2_PLAN.md).
//
// Resource notes (defaults): 4 x data FIFO 2048 x 73 bit = 20 BRAM36,
// 4 x desc FIFO 64 x 129 bit in LUT RAM, 2 DSP48E2 (16 x 32 multiplier),
// flow configuration in LUT RAM. Single clock domain (pl_clk0).
`timescale 1ns / 1ps
module ats_top #(
    parameter DATA_W         = 64,     // AXI-Stream width (header mode needs 64)
    parameter CLK_PERIOD_NS  = 10,     // 100 MHz pl_clk0
    parameter TS_W           = 64,
    parameter FLOW_W         = 4,      // 16 flows
    parameter GROUP_W        = 3,      // 8 scheduler groups
    parameter CLASS_W        = 2,      // 4 traffic classes
    parameter LEN_W          = 16,
    parameter RATE_W         = 32,     // ns/byte, Q16.16
    parameter FRAC_BITS      = 16,
    parameter DATA_DEPTH     = 2048,   // beats per class (power of 2) = 16 KB
    parameter DESC_DEPTH     = 64,     // frames per class (power of 2)
    parameter HDR_MODE       = 1,      // 1 = class/flow/length from the test header (AXI DMA)
    parameter LINK_OVH_BYTES = 0       // 20 = add Ethernet preamble + IFG to the link model
)(
    input  wire                        clk,
    input  wire                        rst_n,          // active-low, synchronous

    // AXI-Stream in (tuser = {class, flow}, used only when HDR_MODE = 0)
    input  wire [DATA_W-1:0]           s_axis_tdata,
    input  wire [DATA_W/8-1:0]         s_axis_tkeep,
    input  wire                        s_axis_tlast,
    input  wire [CLASS_W+FLOW_W-1:0]   s_axis_tuser,
    input  wire                        s_axis_tvalid,
    output wire                        s_axis_tready,

    // AXI-Stream out
    output wire [DATA_W-1:0]           m_axis_tdata,
    output wire [DATA_W/8-1:0]         m_axis_tkeep,
    output wire                        m_axis_tlast,
    output wire                        m_axis_tvalid,
    input  wire                        m_axis_tready,

    // configuration: per flow (one flow per cfg_we pulse)
    input  wire                        cfg_we,
    input  wire [FLOW_W-1:0]           cfg_flow,
    input  wire [RATE_W-1:0]           cfg_ns_per_byte,       // Q16.16, 0 = not shaped
    input  wire [TS_W-1:0]             cfg_empty_to_full,     // ns
    input  wire [TS_W-1:0]             cfg_max_residence,     // ns
    input  wire [GROUP_W-1:0]          cfg_group,
    // configuration: global (static while traffic flows)
    input  wire [(1<<CLASS_W)-1:0]     cfg_ats_en,            // 1 = class is ATS shaped
    input  wire [7:0]                  cfg_link_ns_per_byte,  // egress link model, 0 = off
    input  wire                        cfg_pace_en,           // release-time pacer on
    input  wire                        cfg_pace_start,        // one-clock pulse

    // status
    output wire [TS_W-1:0]             now_ns,
    output wire [TS_W-1:0]             pace_t0,
    output wire                        link_busy,
    output reg  [31:0]                 rx_count,              // frames received
    output reg  [31:0]                 tx_count,              // frames sent
    output reg  [31:0]                 drop_count,            // MaxResidenceTime discards

    // per-frame event record (one-clock pulse, at most one per 3 clocks)
    output wire                        ev_valid,
    output wire                        ev_drop,
    output wire [CLASS_W-1:0]          ev_class,
    output wire [LEN_W-1:0]            ev_len,
    output wire [DATA_W-1:0]           ev_hdr0,
    output wire [DATA_W-1:0]           ev_hdr1,
    output wire [TS_W-1:0]             ev_arrival,
    output wire [TS_W-1:0]             ev_elig,
    output wire [TS_W-1:0]             ev_tx_start,
    output wire [TS_W-1:0]             ev_tx_end
);
    localparam NC   = 1 << CLASS_W;
    localparam DF_W = DATA_W + DATA_W/8 + 1;      // {last, tkeep, tdata}
    localparam QF_W = 2*TS_W + 1;                 // {drop, arrival, elig}

    // ---------------- time ----------------
    ats_timer #(.TS_W(TS_W), .CLK_PERIOD_NS(CLK_PERIOD_NS)) u_timer (
        .clk(clk), .rst_n(rst_n), .now_ns(now_ns)
    );

    // ---------------- interconnect ----------------
    wire [NC-1:0]      data_wr, data_rd, data_full, data_empty;
    wire [DF_W-1:0]    data_din;
    wire [NC*DF_W-1:0] data_dout;

    wire [NC-1:0]      desc_rd, desc_empty, desc_afull;
    wire [NC*QF_W-1:0] desc_dout;

    wire               req_valid, req_ready;
    wire [FLOW_W-1:0]  req_flow;
    wire [CLASS_W-1:0] req_class;
    wire [LEN_W-1:0]   req_len;
    wire [TS_W-1:0]    req_arrival;

    wire               res_valid, res_drop;
    wire [CLASS_W-1:0] res_class;
    wire [TS_W-1:0]    res_arrival, res_elig;

    // ---------------- ingress ----------------
    ats_ingress #(
        .DATA_W(DATA_W), .TS_W(TS_W), .FLOW_W(FLOW_W), .CLASS_W(CLASS_W),
        .LEN_W(LEN_W), .CLK_PERIOD_NS(CLK_PERIOD_NS), .HDR_MODE(HDR_MODE)
    ) u_ingress (
        .clk(clk), .rst_n(rst_n), .now_ns(now_ns),
        .s_axis_tdata(s_axis_tdata), .s_axis_tkeep(s_axis_tkeep),
        .s_axis_tlast(s_axis_tlast), .s_axis_tuser(s_axis_tuser),
        .s_axis_tvalid(s_axis_tvalid), .s_axis_tready(s_axis_tready),
        .cfg_pace_en(cfg_pace_en), .cfg_pace_start(cfg_pace_start), .pace_t0(pace_t0),
        .data_full(data_full), .desc_afull(desc_afull),
        .data_wr(data_wr), .data_din(data_din),
        .req_valid(req_valid), .req_ready(req_ready),
        .req_flow(req_flow), .req_class(req_class),
        .req_len(req_len), .req_arrival(req_arrival)
    );

    // ---------------- scheduler ----------------
    ats_scheduler #(
        .TS_W(TS_W), .FLOW_W(FLOW_W), .GROUP_W(GROUP_W), .CLASS_W(CLASS_W),
        .LEN_W(LEN_W), .RATE_W(RATE_W), .FRAC_BITS(FRAC_BITS)
    ) u_scheduler (
        .clk(clk), .rst_n(rst_n), .now_ns(now_ns),
        .cfg_we(cfg_we), .cfg_flow(cfg_flow), .cfg_ns_per_byte(cfg_ns_per_byte),
        .cfg_empty_to_full(cfg_empty_to_full), .cfg_max_residence(cfg_max_residence),
        .cfg_group(cfg_group), .cfg_ats_en(cfg_ats_en),
        .req_valid(req_valid), .req_ready(req_ready),
        .req_flow(req_flow), .req_class(req_class),
        .req_len(req_len), .req_arrival(req_arrival),
        .res_valid(res_valid), .res_drop(res_drop), .res_class(res_class),
        .res_arrival(res_arrival), .res_elig(res_elig)
    );

    // ---------------- per-class queues ----------------
    genvar c;
    generate
        for (c = 0; c < NC; c = c + 1) begin : g_class
            ats_sync_fifo #(.WIDTH(DF_W), .DEPTH(DATA_DEPTH), .AF_MARGIN(4),
                            .RAM_STYLE("block")) u_data_fifo (
                .clk(clk), .rst_n(rst_n),
                .wr_en(data_wr[c]), .din(data_din),
                .rd_en(data_rd[c]), .dout(data_dout[c*DF_W +: DF_W]),
                .full(data_full[c]), .empty(data_empty[c]), .almost_full()
            );

            ats_sync_fifo #(.WIDTH(QF_W), .DEPTH(DESC_DEPTH), .AF_MARGIN(4),
                            .RAM_STYLE("distributed")) u_desc_fifo (
                .clk(clk), .rst_n(rst_n),
                .wr_en(res_valid && (res_class == c)),
                .din({res_drop, res_arrival, res_elig}),
                .rd_en(desc_rd[c]), .dout(desc_dout[c*QF_W +: QF_W]),
                .full(), .empty(desc_empty[c]), .almost_full(desc_afull[c])
            );
        end
    endgenerate

    // ---------------- transmission selection ----------------
    ats_tx_select #(
        .DATA_W(DATA_W), .TS_W(TS_W), .CLASS_W(CLASS_W), .LEN_W(LEN_W),
        .LINK_OVH_BYTES(LINK_OVH_BYTES)
    ) u_tx_select (
        .clk(clk), .rst_n(rst_n), .now_ns(now_ns),
        .cfg_link_ns_per_byte(cfg_link_ns_per_byte),
        .desc_empty(desc_empty), .desc_dout(desc_dout), .desc_rd(desc_rd),
        .data_empty(data_empty), .data_dout(data_dout), .data_rd(data_rd),
        .m_axis_tdata(m_axis_tdata), .m_axis_tkeep(m_axis_tkeep),
        .m_axis_tlast(m_axis_tlast), .m_axis_tvalid(m_axis_tvalid),
        .m_axis_tready(m_axis_tready),
        .link_busy(link_busy),
        .ev_valid(ev_valid), .ev_drop(ev_drop), .ev_class(ev_class), .ev_len(ev_len),
        .ev_hdr0(ev_hdr0), .ev_hdr1(ev_hdr1),
        .ev_arrival(ev_arrival), .ev_elig(ev_elig),
        .ev_tx_start(ev_tx_start), .ev_tx_end(ev_tx_end)
    );

    // ---------------- statistics ----------------
    always @(posedge clk) begin
        if (!rst_n) begin
            rx_count   <= 0;
            tx_count   <= 0;
            drop_count <= 0;
        end else begin
            if (req_valid && req_ready)     rx_count   <= rx_count + 1'b1;
            if (ev_valid && !ev_drop)       tx_count   <= tx_count + 1'b1;
            if (res_valid && res_drop)      drop_count <= drop_count + 1'b1;
        end
    end
endmodule
