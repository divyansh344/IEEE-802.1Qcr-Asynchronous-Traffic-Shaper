// ats_ingress.v
// Ingress port (Phase 1 simulation model).
//
// A frame is represented only by its descriptor, no payload bytes:
//   id     : frame number, used to follow the frame through the log
//   flow   : stream the frame belongs to (selects the token bucket)
//   class  : traffic class / priority (selects the egress queue)
//   len    : frame length in bytes
//
// in_valid is pulsed for one clock when the LAST bit of the frame has been
// received (store-and-forward). That instant is the frame's ArrivalTime, as
// defined by IEEE 802.1Qcr. The ingress stamps it and passes the frame on to
// the ATS scheduler.
`timescale 1ns / 1ps
module ats_ingress #(
    parameter TS_W    = 64,
    parameter ID_W    = 16,
    parameter FLOW_W  = 4,
    parameter CLASS_W = 2,
    parameter LEN_W   = 16
)(
    input  wire               clk,
    input  wire               rst_n,
    input  wire [TS_W-1:0]    now_ns,

    // frame received (one-clock pulse)
    input  wire               in_valid,
    input  wire [ID_W-1:0]    in_id,
    input  wire [FLOW_W-1:0]  in_flow,
    input  wire [CLASS_W-1:0] in_class,
    input  wire [LEN_W-1:0]   in_len,

    // to the scheduler (one-clock pulse)
    output reg                req_valid,
    output reg  [ID_W-1:0]    req_id,
    output reg  [FLOW_W-1:0]  req_flow,
    output reg  [CLASS_W-1:0] req_class,
    output reg  [LEN_W-1:0]   req_len,
    output reg  [TS_W-1:0]    req_arrival
);
    always @(posedge clk) begin
        if (!rst_n) begin
            req_valid   <= 1'b0;
            req_id      <= 0;
            req_flow    <= 0;
            req_class   <= 0;
            req_len     <= 0;
            req_arrival <= 0;
        end else begin
            req_valid <= in_valid;
            if (in_valid) begin
                req_id      <= in_id;
                req_flow    <= in_flow;
                req_class   <= in_class;
                req_len     <= in_len;
                req_arrival <= now_ns;      // ArrivalTime
            end
        end
    end
endmodule
