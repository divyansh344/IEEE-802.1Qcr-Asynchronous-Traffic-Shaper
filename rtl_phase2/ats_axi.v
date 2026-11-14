// ats_axi.v
// AXI4-Lite register wrapper around the ATS core (ats_top). This is the module
// that is packaged as the Vivado IP "ATS 802.1Qcr" (README_PHASE2_PLAN.md, step B/C).
//
//   PS (HPM0) --AXI4-Lite--> registers / commands / event FIFO
//   AXI DMA MM2S --s_axis--> ats_top --m_axis--> AXI DMA S2MM  (or internal sink)
//
// One clock domain (aclk = pl_clk0, 100 MHz). aresetn: active-low, synchronous.
//
// Register map (32-bit, byte offsets; only full-word accesses, WSTRB ignored)
//   0x00 ID          RO  0x41545302
//   0x04 CTRL        RW  [3:0] ATS_EN (reset 0xC) [8] PACE_EN (0) [9] OUT_SINK (1) [16] EV_EN (1)
//   0x08 LINK        RW  [7:0] link ns/byte (reset 8 = 1 Gbit/s, 0 = no link model)
//   0x0C CMD         WO  one-clock pulses: [0] CFG_COMMIT [1] PACE_START [2] EV_CLEAR [31] SOFT_RESET
//   0x10 CFG_FLOW    RW  [3:0]
//   0x14 CFG_GROUP   RW  [2:0]
//   0x18 CFG_NS_PER_BYTE RW  Q16.16 (0 = flow not shaped)
//   0x20/0x24 CFG_E2F_LO/HI      RW  EmptyToFullDuration, ns
//   0x28/0x2C CFG_MAXRES_LO/HI   RW  MaxResidenceTime, ns
//   0x40/0x44 NOW_LO/HI          RO  reading LO latches HI (read LO first)
//   0x48/0x4C PACE_T0_LO/HI      RO
//   0x50 RX_COUNT  0x54 TX_COUNT  0x58 DROP_COUNT   RO
//   0x5C STATUS    RO  [0] link_busy [1] ev_empty [2] ev_full [3] s_axis_tvalid [4] s_axis_tready
//   0x60 EV_LEVEL  RO  events in the FIFO
//   0x64 EV_LOST   RO  events lost (FIFO full)
//   0x80 EV_INFO   RO  [0] valid [1] drop [3:2] class [31:16] length
//   0x84/88 EV_HDR0  0x8C/90 EV_HDR1  0x94/98 EV_ARRIVAL  0x9C/A0 EV_ELIG
//   0xA4/A8 EV_TXSTART  0xAC/B0 EV_TXEND                 RO (LO / HI of the head event)
//   0xC0 EV_POP    WO  any write removes the head event
//
// SOFT_RESET holds ats_top in reset for 16 clocks: time, queues, flow state and
// counters are cleared, so flows must be configured again. The AXI registers and
// the event FIFO keep their contents (use EV_CLEAR for the FIFO).
// Change CTRL.OUT_SINK only while no frame is being sent.
`timescale 1ns / 1ps
module ats_axi #(
    parameter C_S_AXI_ADDR_WIDTH = 8,
    parameter EV_DEPTH           = 1024     // events buffered (power of 2)
)(
    (* X_INTERFACE_INFO = "xilinx.com:signal:clock:1.0 aclk CLK" *)
    (* X_INTERFACE_PARAMETER = "ASSOCIATED_BUSIF s_axi:s_axis:m_axis, ASSOCIATED_RESET aresetn" *)
    input  wire                          aclk,
    (* X_INTERFACE_INFO = "xilinx.com:signal:reset:1.0 aresetn RST" *)
    (* X_INTERFACE_PARAMETER = "POLARITY ACTIVE_LOW" *)
    input  wire                          aresetn,

    // AXI4-Lite slave
    input  wire [C_S_AXI_ADDR_WIDTH-1:0] s_axi_awaddr,
    input  wire                          s_axi_awvalid,
    output wire                          s_axi_awready,
    input  wire [31:0]                   s_axi_wdata,
    input  wire [3:0]                    s_axi_wstrb,
    input  wire                          s_axi_wvalid,
    output wire                          s_axi_wready,
    output wire [1:0]                    s_axi_bresp,
    output wire                          s_axi_bvalid,
    input  wire                          s_axi_bready,
    input  wire [C_S_AXI_ADDR_WIDTH-1:0] s_axi_araddr,
    input  wire                          s_axi_arvalid,
    output wire                          s_axi_arready,
    output wire [31:0]                   s_axi_rdata,
    output wire [1:0]                    s_axi_rresp,
    output wire                          s_axi_rvalid,
    input  wire                          s_axi_rready,

    // AXI-Stream in (from AXI DMA MM2S)
    input  wire [63:0]                   s_axis_tdata,
    input  wire [7:0]                    s_axis_tkeep,
    input  wire                          s_axis_tlast,
    input  wire                          s_axis_tvalid,
    output wire                          s_axis_tready,

    // AXI-Stream out (to AXI DMA S2MM)
    output wire [63:0]                   m_axis_tdata,
    output wire [7:0]                    m_axis_tkeep,
    output wire                          m_axis_tlast,
    output wire                          m_axis_tvalid,
    input  wire                          m_axis_tready
);
    localparam [31:0] ID_VALUE = 32'h4154_5302;
    localparam        EV_W     = 1 + 2 + 16 + 6*64;     // 403 bits per event
    localparam        LVL_W    = $clog2(EV_DEPTH) + 2;  // holds 0 .. EV_DEPTH+1

    // =====================================================================
    // AXI4-Lite handshakes (one transaction at a time)
    // =====================================================================
    reg        axi_awready, axi_wready, axi_bvalid;
    reg        axi_arready, axi_rvalid;
    reg [31:0] axi_rdata;

    assign s_axi_awready = axi_awready;
    assign s_axi_wready  = axi_wready;
    assign s_axi_bresp   = 2'b00;
    assign s_axi_bvalid  = axi_bvalid;
    assign s_axi_arready = axi_arready;
    assign s_axi_rdata   = axi_rdata;
    assign s_axi_rresp   = 2'b00;
    assign s_axi_rvalid  = axi_rvalid;

    // the write happens in the clock where awready/wready are high
    // (AWVALID and WVALID are still high then, so awaddr/wdata are valid)
    wire       wr_en   = axi_awready;
    wire [5:0] wr_word = s_axi_awaddr[7:2];
    wire       rd_en   = axi_arready;
    wire [5:0] rd_word = s_axi_araddr[7:2];

    always @(posedge aclk) begin
        if (!aresetn) begin
            axi_awready <= 1'b0;
            axi_wready  <= 1'b0;
            axi_bvalid  <= 1'b0;
        end else begin
            if (!axi_awready && !axi_bvalid && s_axi_awvalid && s_axi_wvalid) begin
                axi_awready <= 1'b1;
                axi_wready  <= 1'b1;
            end else begin
                axi_awready <= 1'b0;
                axi_wready  <= 1'b0;
            end
            if (axi_awready)                      axi_bvalid <= 1'b1;
            else if (axi_bvalid && s_axi_bready)  axi_bvalid <= 1'b0;
        end
    end

    always @(posedge aclk) begin
        if (!aresetn) begin
            axi_arready <= 1'b0;
            axi_rvalid  <= 1'b0;
        end else begin
            axi_arready <= (!axi_arready && !axi_rvalid && s_axi_arvalid);
            if (axi_arready)                      axi_rvalid <= 1'b1;
            else if (axi_rvalid && s_axi_rready)  axi_rvalid <= 1'b0;
        end
    end

    // =====================================================================
    // Control / configuration registers and command pulses
    // =====================================================================
    reg [3:0]  ctrl_ats_en;
    reg        ctrl_pace_en, ctrl_out_sink, ctrl_ev_en;
    reg [7:0]  link_ns_per_byte;
    reg [3:0]  cfg_flow;
    reg [2:0]  cfg_group;
    reg [31:0] cfg_ns_per_byte;
    reg [63:0] cfg_e2f, cfg_maxres;

    reg        cmd_cfg_we, cmd_pace_start, cmd_ev_clear, cmd_soft_reset;
    reg        cmd_ev_pop;

    always @(posedge aclk) begin
        if (!aresetn) begin
            ctrl_ats_en      <= 4'hC;
            ctrl_pace_en     <= 1'b0;
            ctrl_out_sink    <= 1'b1;
            ctrl_ev_en       <= 1'b1;
            link_ns_per_byte <= 8'd8;
            cfg_flow         <= 0;
            cfg_group        <= 0;
            cfg_ns_per_byte  <= 0;
            cfg_e2f          <= 0;
            cfg_maxres       <= 0;
            cmd_cfg_we       <= 1'b0;
            cmd_pace_start   <= 1'b0;
            cmd_ev_clear     <= 1'b0;
            cmd_soft_reset   <= 1'b0;
            cmd_ev_pop       <= 1'b0;
        end else begin
            // command bits are one-clock pulses
            cmd_cfg_we     <= 1'b0;
            cmd_pace_start <= 1'b0;
            cmd_ev_clear   <= 1'b0;
            cmd_soft_reset <= 1'b0;
            cmd_ev_pop     <= 1'b0;

            if (wr_en) begin
                case (wr_word)
                    6'h01: begin                                   // 0x04 CTRL
                        ctrl_ats_en   <= s_axi_wdata[3:0];
                        ctrl_pace_en  <= s_axi_wdata[8];
                        ctrl_out_sink <= s_axi_wdata[9];
                        ctrl_ev_en    <= s_axi_wdata[16];
                    end
                    6'h02: link_ns_per_byte <= s_axi_wdata[7:0];     // 0x08 LINK
                    6'h03: begin                                   // 0x0C CMD
                        cmd_cfg_we     <= s_axi_wdata[0];
                        cmd_pace_start <= s_axi_wdata[1];
                        cmd_ev_clear   <= s_axi_wdata[2];
                        cmd_soft_reset <= s_axi_wdata[31];
                    end
                    6'h04: cfg_flow              <= s_axi_wdata[3:0];  // 0x10
                    6'h05: cfg_group             <= s_axi_wdata[2:0];  // 0x14
                    6'h06: cfg_ns_per_byte       <= s_axi_wdata;       // 0x18
                    6'h08: cfg_e2f[31:0]         <= s_axi_wdata;       // 0x20
                    6'h09: cfg_e2f[63:32]        <= s_axi_wdata;       // 0x24
                    6'h0A: cfg_maxres[31:0]      <= s_axi_wdata;       // 0x28
                    6'h0B: cfg_maxres[63:32]     <= s_axi_wdata;       // 0x2C
                    6'h30: cmd_ev_pop            <= 1'b1;              // 0xC0 EV_POP
                    default: ;
                endcase
            end
        end
    end

    // =====================================================================
    // Soft reset of the core (16 clocks) and reset of the event FIFO
    // =====================================================================
    reg [4:0] sr_cnt;
    reg       core_rst_n;
    reg       ev_rst_n;
    always @(posedge aclk) begin
        if (!aresetn)            sr_cnt <= 5'd0;
        else if (cmd_soft_reset) sr_cnt <= 5'd16;
        else if (sr_cnt != 0)    sr_cnt <= sr_cnt - 1'b1;

        core_rst_n <= aresetn && !cmd_soft_reset && (sr_cnt == 0);
        ev_rst_n   <= aresetn && !cmd_ev_clear;
    end

    // =====================================================================
    // ATS core
    // =====================================================================
    wire [63:0] core_m_tdata;
    wire [7:0]  core_m_tkeep;
    wire        core_m_tlast, core_m_tvalid;
    wire        core_m_tready = ctrl_out_sink ? 1'b1 : m_axis_tready;

    assign m_axis_tdata  = core_m_tdata;
    assign m_axis_tkeep  = core_m_tkeep;
    assign m_axis_tlast  = core_m_tlast;
    assign m_axis_tvalid = ctrl_out_sink ? 1'b0 : core_m_tvalid;

    wire [63:0] now_ns, pace_t0;
    wire        link_busy;
    wire [31:0] rx_count, tx_count, drop_count;
    wire        ev_valid, ev_drop;
    wire [1:0]  ev_class;
    wire [15:0] ev_len;
    wire [63:0] ev_hdr0, ev_hdr1, ev_arrival, ev_elig, ev_tx_start, ev_tx_end;

    ats_top u_core (
        .clk(aclk), .rst_n(core_rst_n),
        .s_axis_tdata(s_axis_tdata), .s_axis_tkeep(s_axis_tkeep), .s_axis_tlast(s_axis_tlast),
        .s_axis_tuser(6'd0), .s_axis_tvalid(s_axis_tvalid), .s_axis_tready(s_axis_tready),
        .m_axis_tdata(core_m_tdata), .m_axis_tkeep(core_m_tkeep), .m_axis_tlast(core_m_tlast),
        .m_axis_tvalid(core_m_tvalid), .m_axis_tready(core_m_tready),
        .cfg_we(cmd_cfg_we), .cfg_flow(cfg_flow), .cfg_ns_per_byte(cfg_ns_per_byte),
        .cfg_empty_to_full(cfg_e2f), .cfg_max_residence(cfg_maxres), .cfg_group(cfg_group),
        .cfg_ats_en(ctrl_ats_en), .cfg_link_ns_per_byte(link_ns_per_byte),
        .cfg_pace_en(ctrl_pace_en), .cfg_pace_start(cmd_pace_start),
        .now_ns(now_ns), .pace_t0(pace_t0), .link_busy(link_busy),
        .rx_count(rx_count), .tx_count(tx_count), .drop_count(drop_count),
        .ev_valid(ev_valid), .ev_drop(ev_drop), .ev_class(ev_class), .ev_len(ev_len),
        .ev_hdr0(ev_hdr0), .ev_hdr1(ev_hdr1), .ev_arrival(ev_arrival), .ev_elig(ev_elig),
        .ev_tx_start(ev_tx_start), .ev_tx_end(ev_tx_end)
    );

    // =====================================================================
    // Event FIFO (BRAM): one entry per frame, read by software
    // =====================================================================
    wire [EV_W-1:0] ev_din = {ev_drop, ev_class, ev_len, ev_hdr0, ev_hdr1,
                              ev_arrival, ev_elig, ev_tx_start, ev_tx_end};
    wire [EV_W-1:0] ev_q;
    wire            ev_full, ev_empty;
    wire            ev_push = ev_valid && ctrl_ev_en && !ev_full;
    wire            ev_pop  = cmd_ev_pop && !ev_empty;

    ats_sync_fifo #(.WIDTH(EV_W), .DEPTH(EV_DEPTH), .AF_MARGIN(4), .RAM_STYLE("block")) u_ev_fifo (
        .clk(aclk), .rst_n(ev_rst_n),
        .wr_en(ev_push), .din(ev_din),
        .rd_en(ev_pop), .dout(ev_q),
        .full(ev_full), .empty(ev_empty), .almost_full()
    );

    // fields of the head event
    wire        q_drop  = ev_q[402];
    wire [1:0]  q_class = ev_q[401:400];
    wire [15:0] q_len   = ev_q[399:384];
    wire [63:0] q_hdr0  = ev_q[383:320];
    wire [63:0] q_hdr1  = ev_q[319:256];
    wire [63:0] q_arr   = ev_q[255:192];
    wire [63:0] q_elig  = ev_q[191:128];
    wire [63:0] q_start = ev_q[127:64];
    wire [63:0] q_end   = ev_q[63:0];

    reg [LVL_W-1:0] ev_level;
    reg [31:0]      ev_lost;
    always @(posedge aclk) begin
        if (!ev_rst_n) begin
            ev_level <= 0;
            ev_lost  <= 0;
        end else begin
            ev_level <= ev_level + ev_push - ev_pop;
            if (ev_valid && ctrl_ev_en && ev_full) ev_lost <= ev_lost + 1'b1;
        end
    end

    // =====================================================================
    // Read data
    // =====================================================================
    reg [31:0] now_hi_latch;
    always @(posedge aclk) begin
        if (!aresetn) begin
            axi_rdata    <= 32'd0;
            now_hi_latch <= 32'd0;
        end else if (rd_en) begin
            case (rd_word)
                6'h00: axi_rdata <= ID_VALUE;
                6'h01: axi_rdata <= {15'd0, ctrl_ev_en, 6'd0, ctrl_out_sink, ctrl_pace_en, 4'd0, ctrl_ats_en};
                6'h02: axi_rdata <= {24'd0, link_ns_per_byte};
                6'h04: axi_rdata <= {28'd0, cfg_flow};
                6'h05: axi_rdata <= {29'd0, cfg_group};
                6'h06: axi_rdata <= cfg_ns_per_byte;
                6'h08: axi_rdata <= cfg_e2f[31:0];
                6'h09: axi_rdata <= cfg_e2f[63:32];
                6'h0A: axi_rdata <= cfg_maxres[31:0];
                6'h0B: axi_rdata <= cfg_maxres[63:32];
                6'h10: begin axi_rdata <= now_ns[31:0]; now_hi_latch <= now_ns[63:32]; end
                6'h11: axi_rdata <= now_hi_latch;
                6'h12: axi_rdata <= pace_t0[31:0];
                6'h13: axi_rdata <= pace_t0[63:32];
                6'h14: axi_rdata <= rx_count;
                6'h15: axi_rdata <= tx_count;
                6'h16: axi_rdata <= drop_count;
                6'h17: axi_rdata <= {27'd0, s_axis_tready, s_axis_tvalid, ev_full, ev_empty, link_busy};
                6'h18: axi_rdata <= ev_level;
                6'h19: axi_rdata <= ev_lost;
                6'h20: axi_rdata <= {q_len, 12'd0, q_class, q_drop, !ev_empty};
                6'h21: axi_rdata <= q_hdr0[31:0];
                6'h22: axi_rdata <= q_hdr0[63:32];
                6'h23: axi_rdata <= q_hdr1[31:0];
                6'h24: axi_rdata <= q_hdr1[63:32];
                6'h25: axi_rdata <= q_arr[31:0];
                6'h26: axi_rdata <= q_arr[63:32];
                6'h27: axi_rdata <= q_elig[31:0];
                6'h28: axi_rdata <= q_elig[63:32];
                6'h29: axi_rdata <= q_start[31:0];
                6'h2A: axi_rdata <= q_start[63:32];
                6'h2B: axi_rdata <= q_end[31:0];
                6'h2C: axi_rdata <= q_end[63:32];
                default: axi_rdata <= 32'd0;
            endcase
        end
    end
endmodule
