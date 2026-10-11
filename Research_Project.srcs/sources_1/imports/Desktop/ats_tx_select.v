// ats_tx_select.v
// Transmission selection + egress link model (Phase 1 simulation).
//  - Each traffic class has a FIFO queue of frame descriptors
//    {id, flow, len, arrival, eligibility_time}.
//  - The head frame of a class is "ready" when now >= its eligibility time.
//    (Frames behind it wait, even if they are already eligible: FIFO order.)
//  - When the link is free, the highest ready class wins (strict priority).
//  - The link is then busy for len * 8 / LINK_MBPS (a 1000-byte frame takes
//    8 us at 1 Gbit/s). A frame being sent is never interrupted.
//  - tx_valid pulses once per frame with the start and end time on the link.
`timescale 1ns / 1ps
module ats_tx_select #(
    parameter TS_W      = 64,
    parameter ID_W      = 16,
    parameter FLOW_W    = 4,
    parameter CLASS_W   = 2,
    parameter LEN_W     = 16,
    parameter LINK_MBPS = 1000
)(
    input  wire                     clk,
    input  wire                     rst_n,
    input  wire [TS_W-1:0]          now_ns,

    // class queues (flattened: class c at [c*QW +: QW])
    input  wire [(1<<CLASS_W)-1:0]  q_empty,
    input  wire [(1<<CLASS_W)*(ID_W+FLOW_W+LEN_W+2*TS_W)-1:0] q_head,
    output reg  [(1<<CLASS_W)-1:0]  q_rd,

    // transmitted frame (one-clock pulse at the start of transmission)
    output reg                      tx_valid,
    output reg  [ID_W-1:0]          tx_id,
    output reg  [FLOW_W-1:0]        tx_flow,
    output reg  [CLASS_W-1:0]       tx_class,
    output reg  [LEN_W-1:0]         tx_len,
    output reg  [TS_W-1:0]          tx_arrival,
    output reg  [TS_W-1:0]          tx_elig,
    output reg  [TS_W-1:0]          tx_start_ns,
    output reg  [TS_W-1:0]          tx_end_ns,
    output wire                     link_busy
);
    localparam NC = 1 << CLASS_W;
    localparam QW = ID_W + FLOW_W + LEN_W + 2*TS_W;

    reg            busy;
    reg [TS_W-1:0] busy_until;
    wire           link_free = !busy || (now_ns >= busy_until);
    assign         link_busy = !link_free;

    // ---------- which classes are ready, and which one wins ----------
    reg [NC-1:0]      ready;
    reg               any_ready;
    reg [CLASS_W-1:0] win;
    integer c;
    always @(*) begin
        any_ready = 1'b0;
        win       = 0;
        for (c = 0; c < NC; c = c + 1) begin
            ready[c] = !q_empty[c] && (now_ns >= q_head[c*QW +: TS_W]);
            if (ready[c]) begin       // later (higher) classes overwrite -> highest wins
                any_ready = 1'b1;
                win       = c;
            end
        end
        for (c = 0; c < NC; c = c + 1)
            q_rd[c] = link_free && any_ready && (win == c);
    end

    // ---------- the winning head frame ----------
    wire [QW-1:0]     w_head = q_head[win*QW +: QW];
    wire [ID_W-1:0]   w_id;
    wire [FLOW_W-1:0] w_flow;
    wire [LEN_W-1:0]  w_len;
    wire [TS_W-1:0]   w_arrival, w_elig;
    assign {w_id, w_flow, w_len, w_arrival, w_elig} = w_head;

    wire [TS_W-1:0]   w_tx_time = (w_len * 8000) / LINK_MBPS;   // ns on the wire

    // ---------- link ----------
    always @(posedge clk) begin
        if (!rst_n) begin
            busy        <= 1'b0;
            busy_until  <= 0;
            tx_valid    <= 1'b0;
            tx_id       <= 0;
            tx_flow     <= 0;
            tx_class    <= 0;
            tx_len      <= 0;
            tx_arrival  <= 0;
            tx_elig     <= 0;
            tx_start_ns <= 0;
            tx_end_ns   <= 0;
        end else begin
            tx_valid <= 1'b0;
            if (link_free)
                busy <= 1'b0;
            if (link_free && any_ready) begin
                busy        <= 1'b1;
                busy_until  <= now_ns + w_tx_time;
                tx_valid    <= 1'b1;
                tx_id       <= w_id;
                tx_flow     <= w_flow;
                tx_class    <= win;
                tx_len      <= w_len;
                tx_arrival  <= w_arrival;
                tx_elig     <= w_elig;
                tx_start_ns <= now_ns;
                tx_end_ns   <= now_ns + w_tx_time;
            end
        end
    end
endmodule
