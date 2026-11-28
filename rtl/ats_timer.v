// ats_timer.v
// Free-running local time in nanoseconds. Every block that needs "the current
// time" (ingress for ArrivalTime, scheduler for the initial bucket state,
// tx_select for the eligibility check) uses this one counter.
// ATS needs only a local clock (no gPTP synchronisation).
// CLK_PERIOD_NS must match the real fabric clock (pl_clk0 = 100 MHz -> 10 ns).
// 64 bits of ns wrap after 584 years, so wrap-around is never handled.
`timescale 1ns / 1ps
module ats_timer #(
    parameter TS_W          = 64,
    parameter CLK_PERIOD_NS = 10
)(
    input  wire            clk,
    input  wire            rst_n,
    output reg  [TS_W-1:0] now_ns
);
    always @(posedge clk) begin
        if (!rst_n) now_ns <= {TS_W{1'b0}};
        else        now_ns <= now_ns + CLK_PERIOD_NS;
    end
endmodule
