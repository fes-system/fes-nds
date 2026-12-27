// SPDX-License-Identifier: GPL-3.0-or-later
// FPGA-side Bank B. Connect ddram_clk directly to nds_session.clk (fixed
// 100 MHz). cal_reset_n is the board reset released in clock50, asserted
// throughout ninit_done. Neither reset comes from a warm guest reset.
module nds_emif (
    input  wire clock50, cal_reset_n, ninit_done, ddram_clk,
    output wire axi_reset,
    output wire memory_ready,

    input  wire [29:0] axi_araddr, axi_awaddr,
    input  wire [7:0] axi_arlen, axi_awlen,
    input  wire axi_arvalid, axi_awvalid, axi_wvalid, axi_wlast,
    output wire axi_arready, axi_awready, axi_wready,
    input  wire [255:0] axi_wdata,
    input  wire [31:0] axi_wstrb,
    output wire axi_bvalid, axi_rvalid, axi_rlast,
    output wire [1:0] axi_bresp, axi_rresp,
    output wire [255:0] axi_rdata,
    input  wire axi_bready, axi_rready,

    output wire LPDDR4B_CS_n, LPDDR4B_CKE, LPDDR4B_CK, LPDDR4B_CK_n, LPDDR4B_RESET_n,
    output wire [5:0] LPDDR4B_CA,
    inout  wire [31:0] LPDDR4B_DQ,
    inout  wire [3:0] LPDDR4B_DQS, LPDDR4B_DQS_n, LPDDR4B_DM,
    input  wire LPDDR4B_RZQ, LPDDR4B_REFCLK_p
);
    wire port_reset_n, calibrated, controller_ready;
    nds_emif_board bank (
        .clock50, .cal_reset_n, .ninit_done, .ddram_clk,
        .port_reset_n, .calibrated, .controller_ready,
        .awaddr(axi_awaddr), .awlen(axi_awlen), .awvalid(axi_awvalid), .awready(axi_awready),
        .wdata(axi_wdata), .wstrb(axi_wstrb), .wlast(axi_wlast),
        .wvalid(axi_wvalid), .wready(axi_wready),
        .bvalid(axi_bvalid), .bready(axi_bready), .bresp(axi_bresp),
        .araddr(axi_araddr), .arlen(axi_arlen), .arvalid(axi_arvalid), .arready(axi_arready),
        .rdata(axi_rdata), .rresp(axi_rresp), .rlast(axi_rlast),
        .rvalid(axi_rvalid), .rready(axi_rready),
        .LPDDR4B_CS_n, .LPDDR4B_CA, .LPDDR4B_CKE, .LPDDR4B_DQ, .LPDDR4B_DQS,
        .LPDDR4B_DQS_n, .LPDDR4B_DM, .LPDDR4B_CK, .LPDDR4B_CK_n, .LPDDR4B_RESET_n,
        .LPDDR4B_RZQ, .LPDDR4B_REFCLK_p
    );

    // A loss of readiness stops new work. Outstanding AXI responses must
    // still reach the loader until both endpoints share a controller reset.
    assign axi_reset = !port_reset_n;

    // Mask stale readiness immediately, even with a stopped user clock.
    // The port reset synchronizer holds reset through two rising edges,
    // so the pipeline clears before either AXI endpoint can resume.
    logic ready_q = 1'b0;
    assign memory_ready = ready_q && port_reset_n;
    (* async_reg = "true", altera_attribute = "-name SYNCHRONIZER_IDENTIFICATION FORCED_IF_ASYNCHRONOUS" *)
    logic [1:0] calibrated_sync = 2'b00;
    always_ff @(posedge ddram_clk) begin
        if (!port_reset_n) begin
            calibrated_sync <= 0;
            ready_q <= 0;
        end else begin
            calibrated_sync <= {calibrated_sync[0], calibrated};
            ready_q <= calibrated_sync[1] && controller_ready;
        end
    end
endmodule
