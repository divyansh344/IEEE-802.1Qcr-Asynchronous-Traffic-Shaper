// ats_sync_fifo.v
// Egress queue of one traffic class (FIFO of frame descriptors).
// First-word-fall-through: the oldest entry is always visible on dout
// while empty = 0. rd_en pops it. DEPTH must be a power of 2.
// count = number of frames waiting (useful to plot queue occupancy).
`timescale 1ns / 1ps
module ats_sync_fifo #(
    parameter WIDTH = 8,
    parameter DEPTH = 16
)(
    input  wire                     clk,
    input  wire                     rst_n,
    input  wire                     wr_en,
    input  wire [WIDTH-1:0]         din,
    input  wire                     rd_en,
    output wire [WIDTH-1:0]         dout,
    output wire                     full,
    output wire                     empty,
    output wire [$clog2(DEPTH):0]   count
);
    localparam AW = $clog2(DEPTH);

    reg [WIDTH-1:0] mem [0:DEPTH-1];
    reg [AW:0]      wr_ptr;
    reg [AW:0]      rd_ptr;

    assign count = wr_ptr - rd_ptr;
    assign empty = (count == 0);
    assign full  = (count == DEPTH);
    assign dout  = mem[rd_ptr[AW-1:0]];

    always @(posedge clk) begin
        if (wr_en && !full) mem[wr_ptr[AW-1:0]] <= din;
    end

    always @(posedge clk) begin
        if (!rst_n) begin
            wr_ptr <= 0;
            rd_ptr <= 0;
        end else begin
            if (wr_en && !full)  wr_ptr <= wr_ptr + 1'b1;
            if (rd_en && !empty) rd_ptr <= rd_ptr + 1'b1;
        end
    end
endmodule
