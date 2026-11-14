// ats_ingress.v
// Receives frames on AXI-Stream (store-and-forward).
//  - Writes every beat into the data FIFO of the frame's traffic class.
//  - Counts the frame length in bytes.
//  - On the last beat, stamps the ArrivalTime and raises a request to the
//    scheduler: "flow F, class C, length L, arrived at T".
//
// Where {class, flow} and the frame end come from (parameter HDR_MODE):
//
//  HDR_MODE = 0 : class/flow from s_axis_tuser on the first beat, frame ends at tlast.
//                 (for a source that drives tuser/tlast per frame, e.g. a MAC wrapper)
//
//  HDR_MODE = 1 : (default, for the AXI DMA on the board)
//                 The AXI DMA in simple mode has no tuser, and asserts tlast only at
//                 the END OF A WHOLE TRANSFER. So the software writes many frames
//                 back-to-back in one buffer, each frame starting on an 8-byte
//                 boundary with this 64-bit test header as its first beat:
//
//                   tdata[15:0]  frame length in bytes (incl. header, >= 9)
//                   tdata[23:16] flow id      (low FLOW_W bits used)
//                   tdata[31:24] class        (low CLASS_W bits used)
//                   tdata[63:32] release time, ns after cfg_pace_start (pacer only)
//
//                 The frame ends when "length" bytes have been received (or at tlast).
//                 Bytes of the last beat beyond "length" are padding: their tkeep is
//                 cleared before the beat is stored. The next frame starts at the next beat.
//
// Release-time pacer (cfg_pace_en = 1, test feature, works in both modes):
//   The first beat of a frame is not accepted (tready = 0) until
//   "ns since cfg_pace_start" >= tdata[63:32]. So one DMA transfer can deliver
//   frames at exact, software-chosen times; a frame of B beats then arrives
//   (last beat) at pace_t0 + release + (B-1)*CLK_PERIOD_NS.
//   pace_t0 is the absolute time (now_ns) that corresponds to release time 0.
`timescale 1ns / 1ps
module ats_ingress #(
    parameter DATA_W        = 64,
    parameter TS_W          = 64,
    parameter FLOW_W        = 4,
    parameter CLASS_W       = 2,
    parameter LEN_W         = 16,
    parameter CLK_PERIOD_NS = 10,
    parameter HDR_MODE      = 1
)(
    input  wire                        clk,
    input  wire                        rst_n,
    input  wire [TS_W-1:0]             now_ns,

    // AXI-Stream in
    input  wire [DATA_W-1:0]           s_axis_tdata,
    input  wire [DATA_W/8-1:0]         s_axis_tkeep,
    input  wire                        s_axis_tlast,
    input  wire [CLASS_W+FLOW_W-1:0]   s_axis_tuser,     // {class, flow}, HDR_MODE = 0 only
    input  wire                        s_axis_tvalid,
    output wire                        s_axis_tready,

    // release-time pacer
    input  wire                        cfg_pace_en,
    input  wire                        cfg_pace_start,   // one-clock pulse: release time 0
    output reg  [TS_W-1:0]             pace_t0,

    // per-class data FIFO write side
    input  wire [(1<<CLASS_W)-1:0]     data_full,
    input  wire [(1<<CLASS_W)-1:0]     desc_afull,
    output reg  [(1<<CLASS_W)-1:0]     data_wr,
    output wire [DATA_W+DATA_W/8:0]    data_din,         // {last, tkeep, tdata}

    // request to the scheduler (one per frame)
    output reg                         req_valid,
    input  wire                        req_ready,
    output reg  [FLOW_W-1:0]           req_flow,
    output reg  [CLASS_W-1:0]          req_class,
    output reg  [LEN_W-1:0]            req_len,
    output reg  [TS_W-1:0]             req_arrival
);
    localparam NC     = 1 << CLASS_W;
    localparam KEEP_W = DATA_W / 8;

    reg               first_beat;
    reg [FLOW_W-1:0]  cur_flow;
    reg [CLASS_W-1:0] cur_class;
    reg [LEN_W-1:0]   cur_hlen;          // header length of the current frame
    reg [LEN_W-1:0]   byte_cnt;          // bytes received before this beat

    // ---------------- header fields (valid on the first beat) ----------------
    wire [CLASS_W-1:0] in_class = (HDR_MODE != 0) ? s_axis_tdata[24 +: CLASS_W]
                                                  : s_axis_tuser[FLOW_W +: CLASS_W];
    wire [FLOW_W-1:0]  in_flow  = (HDR_MODE != 0) ? s_axis_tdata[16 +: FLOW_W]
                                                  : s_axis_tuser[0 +: FLOW_W];
    wire [LEN_W-1:0]   in_hlen  = s_axis_tdata[0 +: LEN_W];
    wire [31:0]        in_rel   = s_axis_tdata[32 +: 32];

    wire [CLASS_W-1:0] sel_class = first_beat ? in_class : cur_class;
    wire [FLOW_W-1:0]  sel_flow  = first_beat ? in_flow  : cur_flow;
    wire [LEN_W-1:0]   sel_hlen  = first_beat ? in_hlen  : cur_hlen;

    // ---------------- frame end and valid bytes of this beat ----------------
    wire [LEN_W-1:0] rem     = (sel_hlen > byte_cnt) ? (sel_hlen - byte_cnt) : {LEN_W{1'b0}};
    wire             len_end = (HDR_MODE != 0) && (rem <= KEEP_W);
    wire             in_last = s_axis_tlast || len_end;

    reg  [KEEP_W-1:0] keep_eff;
    integer k;
    always @(*) begin
        for (k = 0; k < KEEP_W; k = k + 1)
            keep_eff[k] = s_axis_tkeep[k] && ((HDR_MODE == 0) || (k < rem));
    end

    function [LEN_W-1:0] popcnt;
        input [KEEP_W-1:0] v;
        integer i;
        begin
            popcnt = 0;
            for (i = 0; i < KEEP_W; i = i + 1)
                popcnt = popcnt + v[i];
        end
    endfunction

    wire [LEN_W-1:0] beat_bytes = popcnt(keep_eff);

    // ---------------- release-time pacer ----------------
    reg        pace_run;
    reg [31:0] pace_ns;                  // = now_ns - pace_t0 while pace_run
    wire       pace_ok = !cfg_pace_en || !first_beat || (pace_run && (pace_ns >= in_rel));

    always @(posedge clk) begin
        if (!rst_n) begin
            pace_run <= 1'b0;
            pace_ns  <= 32'd0;
            pace_t0  <= {TS_W{1'b0}};
        end else if (cfg_pace_start) begin
            pace_run <= 1'b1;
            pace_ns  <= 32'd0;
            pace_t0  <= now_ns + CLK_PERIOD_NS;      // value of now_ns in the next clock
        end else if (pace_run && (pace_ns <= 32'hFFFF_FFFF - CLK_PERIOD_NS)) begin
            pace_ns  <= pace_ns + CLK_PERIOD_NS;     // saturates after ~4.29 s
        end
    end

    // ---------------- handshake ----------------
    // stall when: previous request not yet taken, this class's queue is full,
    // or the pacer holds the first beat
    assign s_axis_tready = !req_valid && !data_full[sel_class] && !desc_afull[sel_class] && pace_ok;
    wire   in_hs         = s_axis_tvalid && s_axis_tready;

    assign data_din = {in_last, keep_eff, s_axis_tdata};

    integer c;
    always @(*) begin
        for (c = 0; c < NC; c = c + 1)
            data_wr[c] = in_hs && (sel_class == c);
    end

    always @(posedge clk) begin
        if (!rst_n) begin
            first_beat  <= 1'b1;
            cur_flow    <= 0;
            cur_class   <= 0;
            cur_hlen    <= 0;
            byte_cnt    <= 0;
            req_valid   <= 1'b0;
            req_flow    <= 0;
            req_class   <= 0;
            req_len     <= 0;
            req_arrival <= 0;
        end else begin
            if (req_valid && req_ready)
                req_valid <= 1'b0;

            if (in_hs) begin
                if (first_beat) begin
                    cur_flow  <= in_flow;
                    cur_class <= in_class;
                    cur_hlen  <= in_hlen;
                end
                if (in_last) begin
                    // whole frame received: this is its ArrivalTime
                    req_valid   <= 1'b1;
                    req_flow    <= sel_flow;
                    req_class   <= sel_class;
                    req_len     <= byte_cnt + beat_bytes;
                    req_arrival <= now_ns;
                    byte_cnt    <= 0;
                    first_beat  <= 1'b1;
                end else begin
                    byte_cnt    <= byte_cnt + beat_bytes;
                    first_beat  <= 1'b0;
                end
            end
        end
    end
endmodule
