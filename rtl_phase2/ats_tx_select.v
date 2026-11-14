// ats_tx_select.v
// Transmission selection + egress link model + per-frame event record.
//  - Each traffic class has a data FIFO (frame beats) and a descriptor FIFO
//    ({drop, arrival_time, eligibility_time}, one per frame, same order as the data).
//  - A class is "ready" when its head descriptor is a drop, or now >= eligibility time.
//    (Frames behind the head wait, even if already eligible: FIFO per class.)
//  - Among ready classes, the highest class index wins (strict priority).
//  - A frame being sent is never interrupted (no pre-emption).
//  - A dropped frame is drained from its data FIFO without being sent; it does
//    not use the link.
//
// Egress link model (cfg_link_ns_per_byte != 0):
//   m_axis runs at the fabric rate (8 bytes/clock = 6.4 Gbit/s at 100 MHz), much
//   faster than a real port. To behave like a real egress port of rate R, after a
//   frame of L bytes that started at tx_start the next frame may not START before
//     tx_start + (L + LINK_OVH_BYTES) * cfg_link_ns_per_byte
//   (1 Gbit/s = 8 ns/byte, 100 Mbit/s = 80 ns/byte). 0 = no link model.
//   LINK_OVH_BYTES = 20 adds preamble + inter-frame gap of real Ethernet
//   (default 0 = same as the Phase 1 model).
//
// Event record (ev_valid one-clock pulse per frame, sent or dropped):
//   ev_hdr0 / ev_hdr1 : first two beats of the frame (test header, sequence id)
//   ev_len            : bytes sent (or drained)
//   ev_arrival        : ArrivalTime (ingress stamp)
//   ev_elig           : EligibilityTime (the would-be time for a dropped frame)
//   ev_tx_start       : time of the first beat on m_axis (drain start for a drop)
//   ev_tx_end         : end of the frame on the modelled link
//                       (= time of the last beat if the link model is off)
`timescale 1ns / 1ps
module ats_tx_select #(
    parameter DATA_W         = 64,
    parameter TS_W           = 64,
    parameter CLASS_W        = 2,
    parameter LEN_W          = 16,
    parameter LINK_OVH_BYTES = 0
)(
    input  wire                              clk,
    input  wire                              rst_n,
    input  wire [TS_W-1:0]                   now_ns,
    input  wire [7:0]                        cfg_link_ns_per_byte,

    // descriptor FIFOs (flattened: class c at [c*QF_W +: QF_W], {drop, arrival, elig})
    input  wire [(1<<CLASS_W)-1:0]           desc_empty,
    input  wire [(1<<CLASS_W)*(2*TS_W+1)-1:0] desc_dout,
    output reg  [(1<<CLASS_W)-1:0]           desc_rd,

    // data FIFOs (flattened: class c at [c*DF_W +: DF_W], {last, tkeep, tdata})
    input  wire [(1<<CLASS_W)-1:0]                     data_empty,
    input  wire [(1<<CLASS_W)*(DATA_W+DATA_W/8+1)-1:0] data_dout,
    output reg  [(1<<CLASS_W)-1:0]                     data_rd,

    // AXI-Stream out
    output wire [DATA_W-1:0]                 m_axis_tdata,
    output wire [DATA_W/8-1:0]               m_axis_tkeep,
    output wire                              m_axis_tlast,
    output wire                              m_axis_tvalid,
    input  wire                              m_axis_tready,

    // link state
    output wire                              link_busy,

    // per-frame event record
    output reg                               ev_valid,
    output reg                               ev_drop,
    output reg  [CLASS_W-1:0]                ev_class,
    output reg  [LEN_W-1:0]                  ev_len,
    output reg  [DATA_W-1:0]                 ev_hdr0,
    output reg  [DATA_W-1:0]                 ev_hdr1,
    output reg  [TS_W-1:0]                   ev_arrival,
    output reg  [TS_W-1:0]                   ev_elig,
    output reg  [TS_W-1:0]                   ev_tx_start,
    output reg  [TS_W-1:0]                   ev_tx_end
);
    localparam NC     = 1 << CLASS_W;
    localparam KEEP_W = DATA_W / 8;
    localparam DF_W   = DATA_W + KEEP_W + 1;
    localparam QF_W   = 2*TS_W + 1;

    localparam E_IDLE = 2'd0,
               E_SEND = 2'd1,
               E_DROP = 2'd2,
               E_DONE = 2'd3;

    reg [1:0]         state;
    reg [CLASS_W-1:0] cur;            // class currently being served
    reg [TS_W-1:0]    link_free_at;   // modelled link is busy until this time
    reg [1:0]         beat;           // beat index in the frame (saturates at 2)
    reg [LEN_W-1:0]   bytes;
    reg [TS_W-1:0]    r_arr, r_elig, r_start, r_last;
    reg [DATA_W-1:0]  r_hdr0, r_hdr1;
    reg               r_drop;

    wire link_free = (now_ns >= link_free_at);
    assign link_busy = !link_free;

    // ---------- which classes are ready, and which one wins ----------
    reg [NC-1:0]      ready;
    reg [NC-1:0]      head_drop;
    reg               any_ready;
    reg [CLASS_W-1:0] win;
    integer c;
    always @(*) begin
        any_ready = 1'b0;
        win       = 0;
        for (c = 0; c < NC; c = c + 1) begin
            head_drop[c] = desc_dout[c*QF_W + 2*TS_W];
            ready[c]     = !desc_empty[c] &&
                           (head_drop[c] || (now_ns >= desc_dout[c*QF_W +: TS_W]));
            if (ready[c]) begin       // later (higher) classes overwrite -> highest wins
                any_ready = 1'b1;
                win       = c;
            end
        end
    end

    wire [QF_W-1:0] win_desc = desc_dout[win*QF_W +: QF_W];
    // a dropped frame is drained at once; a frame to send also needs a free link
    wire            start    = any_ready && (head_drop[win] || link_free);

    // ---------- data path from the class being served ----------
    wire [DF_W-1:0]   cur_word  = data_dout[cur*DF_W +: DF_W];
    wire              cur_empty = data_empty[cur];
    wire              cur_last  = cur_word[DF_W-1];
    wire [KEEP_W-1:0] cur_keep  = cur_word[DATA_W +: KEEP_W];
    wire [DATA_W-1:0] cur_data  = cur_word[DATA_W-1:0];

    assign m_axis_tdata  = cur_data;
    assign m_axis_tkeep  = cur_keep;
    assign m_axis_tlast  = cur_last;
    assign m_axis_tvalid = (state == E_SEND) && !cur_empty;

    wire out_hs = m_axis_tvalid && m_axis_tready;
    wire drain  = (state == E_DROP) && !cur_empty;
    wire mv     = out_hs || drain;          // one beat leaves the data FIFO

    always @(*) begin
        for (c = 0; c < NC; c = c + 1) begin
            data_rd[c] = (cur == c) && mv;
            desc_rd[c] = (cur == c) && mv && cur_last;
        end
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

    // modelled time on the wire of the finished frame (small 17 x 8 bit product)
    wire [LEN_W:0]   wire_bytes = bytes + LINK_OVH_BYTES;
    wire [TS_W-1:0]  wire_ns    = wire_bytes * cfg_link_ns_per_byte;
    wire [TS_W-1:0]  wire_end   = r_start + wire_ns;
    wire             link_model = (cfg_link_ns_per_byte != 8'd0);

    // ---------- control ----------
    always @(posedge clk) begin
        if (!rst_n) begin
            state        <= E_IDLE;
            cur          <= 0;
            link_free_at <= 0;
            beat         <= 0;
            bytes        <= 0;
            r_drop       <= 1'b0;
            r_arr        <= 0;
            r_elig       <= 0;
            r_start      <= 0;
            r_last       <= 0;
            r_hdr0       <= 0;
            r_hdr1       <= 0;
            ev_valid     <= 1'b0;
            ev_drop      <= 1'b0;
            ev_class     <= 0;
            ev_len       <= 0;
            ev_hdr0      <= 0;
            ev_hdr1      <= 0;
            ev_arrival   <= 0;
            ev_elig      <= 0;
            ev_tx_start  <= 0;
            ev_tx_end    <= 0;
        end else begin
            ev_valid <= 1'b0;

            case (state)
                E_IDLE: if (start) begin
                    cur    <= win;
                    r_drop <= head_drop[win];
                    r_arr  <= win_desc[TS_W +: TS_W];
                    r_elig <= win_desc[0 +: TS_W];
                    beat   <= 0;
                    bytes  <= 0;
                    r_hdr1 <= 0;
                    state  <= head_drop[win] ? E_DROP : E_SEND;
                end

                E_SEND, E_DROP: if (mv) begin
                    bytes <= bytes + popcnt(cur_keep);
                    if (beat != 2'd2) beat <= beat + 1'b1;
                    if (beat == 2'd0) begin
                        r_hdr0  <= cur_data;
                        r_start <= now_ns;
                    end
                    if (beat == 2'd1) r_hdr1 <= cur_data;
                    if (cur_last) begin
                        r_last <= now_ns;
                        state  <= E_DONE;
                    end
                end

                E_DONE: begin          // frame finished: record it, book the link
                    ev_valid    <= 1'b1;
                    ev_drop     <= r_drop;
                    ev_class    <= cur;
                    ev_len      <= bytes;
                    ev_hdr0     <= r_hdr0;
                    ev_hdr1     <= r_hdr1;
                    ev_arrival  <= r_arr;
                    ev_elig     <= r_elig;
                    ev_tx_start <= r_start;
                    ev_tx_end   <= (link_model && !r_drop) ? wire_end : r_last;
                    if (link_model && !r_drop)
                        link_free_at <= wire_end;
                    state <= E_IDLE;
                end

                default: state <= E_IDLE;
            endcase
        end
    end
endmodule
