// ats_timer.v
// Local time base in nanoseconds (ATS needs no network-wide time sync, only a
// local clock). Every block that needs "the current time" uses now_ns:
// ingress for ArrivalTime, the scheduler for bucket initialisation,
// and transmission selection for the eligibility check.
//
// Phase 1 (simulation): the testbench runs a 1 GHz clock, so one tick = 1 ns
// and every time value in the log is exact to the nanosecond.
`timescale 1ns / 1ps
module ats_timer #(
    parameter TS_W          = 64,
    parameter CLK_PERIOD_NS = 1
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
