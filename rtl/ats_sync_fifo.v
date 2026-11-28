// ats_sync_fifo.v
// Synchronous first-word-fall-through (FWFT) FIFO.
//  - The oldest entry is visible on dout while empty = 0; rd_en pops it.
//  - The memory has a REGISTERED read port, so Vivado can map it to block RAM
//    (RAM_STYLE = "block") or to LUT RAM (RAM_STYLE = "distributed").
//    An asynchronous-read memory (dout = mem[rd_ptr]) can never use BRAM.
//  - Structure: RAM (DEPTH entries) + one output register (dout).
//    Whenever the output register is empty or being popped, the next word is
//    fetched from the RAM, so back-to-back reads run at one word per clock.
//    Latency from a write into an empty FIFO to empty = 0 is 2 clocks.
//  - Writes when full and reads when empty are ignored.
//  - DEPTH must be a power of 2.
`timescale 1ns / 1ps
module ats_sync_fifo #(
    parameter WIDTH     = 8,
    parameter DEPTH     = 16,
    parameter AF_MARGIN = 4,              // almost_full when <= AF_MARGIN free slots
    parameter RAM_STYLE = "distributed"   // "block" or "distributed"
)(
    input  wire             clk,
    input  wire             rst_n,
    input  wire             wr_en,
    input  wire [WIDTH-1:0] din,
    input  wire             rd_en,
    output wire [WIDTH-1:0] dout,
    output wire             full,
    output wire             empty,
    output wire             almost_full
);
    localparam AW = $clog2(DEPTH);

    wire [WIDTH-1:0] q;                // output register (RAM read data)
    reg              q_valid;
    reg [AW:0]      wr_ptr;
    reg [AW:0]      rd_ptr;

    wire [AW:0] ram_count = wr_ptr - rd_ptr;           // words still in the RAM
    wire        ram_empty = (ram_count == 0);
    wire        do_wr     = wr_en && !full;
    wire        do_rd     = rd_en && q_valid;
    wire        fetch     = !ram_empty && (!q_valid || do_rd);

    assign dout        = q;
    assign empty       = !q_valid;
    assign full        = (ram_count == DEPTH);
    assign almost_full = (ram_count + q_valid) >= (DEPTH - AF_MARGIN);

    // memory: simple dual port, write port + registered read port (no reset -> RAM).
    // Two copies only so that the ram_style attribute is a plain string literal.
    generate
        if (RAM_STYLE == "block") begin : g_bram
            (* ram_style = "block" *)
            reg [WIDTH-1:0] mem [0:DEPTH-1];
            reg [WIDTH-1:0] rq;
            always @(posedge clk) begin
                if (do_wr) mem[wr_ptr[AW-1:0]] <= din;
                if (fetch) rq <= mem[rd_ptr[AW-1:0]];
            end
            assign q = rq;
        end else begin : g_lutram
            (* ram_style = "distributed" *)
            reg [WIDTH-1:0] mem [0:DEPTH-1];
            reg [WIDTH-1:0] rq;
            always @(posedge clk) begin
                if (do_wr) mem[wr_ptr[AW-1:0]] <= din;
                if (fetch) rq <= mem[rd_ptr[AW-1:0]];
            end
            assign q = rq;
        end
    endgenerate

    always @(posedge clk) begin
        if (!rst_n) begin
            wr_ptr  <= 0;
            rd_ptr  <= 0;
            q_valid <= 1'b0;
        end else begin
            if (do_wr) wr_ptr <= wr_ptr + 1'b1;
            if (fetch) begin
                rd_ptr  <= rd_ptr + 1'b1;
                q_valid <= 1'b1;
            end else if (do_rd) begin
                q_valid <= 1'b0;
            end
        end
    end
endmodule
