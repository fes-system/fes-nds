// SPDX-License-Identifier: GPL-3.0-or-later
// Simulation only. The test drives the controller's handshakes and
// responses directly. These ports model wiring, not an LPDDR4 device.
module fes_mister_emif_b (
    input wire fabric100_clk, control50_clk, reset_reset_n,
    output logic emif_lpddr4b_s0_axi4_ctrl_ready_reset_n,
    input wire [29:0] emif_lpddr4b_s0_axi4_awaddr, emif_lpddr4b_s0_axi4_araddr,
    input wire [1:0] emif_lpddr4b_s0_axi4_awburst, emif_lpddr4b_s0_axi4_arburst,
    input wire [6:0] emif_lpddr4b_s0_axi4_awid, emif_lpddr4b_s0_axi4_arid,
    input wire [7:0] emif_lpddr4b_s0_axi4_awlen, emif_lpddr4b_s0_axi4_arlen,
    input wire emif_lpddr4b_s0_axi4_awlock, emif_lpddr4b_s0_axi4_arlock,
    input wire [3:0] emif_lpddr4b_s0_axi4_awqos, emif_lpddr4b_s0_axi4_arqos,
    input wire [2:0] emif_lpddr4b_s0_axi4_awsize, emif_lpddr4b_s0_axi4_arsize,
    input wire emif_lpddr4b_s0_axi4_awvalid, emif_lpddr4b_s0_axi4_arvalid,
    input wire [13:0] emif_lpddr4b_s0_axi4_awuser, emif_lpddr4b_s0_axi4_aruser,
    input wire [2:0] emif_lpddr4b_s0_axi4_awprot, emif_lpddr4b_s0_axi4_arprot,
    output logic emif_lpddr4b_s0_axi4_awready, emif_lpddr4b_s0_axi4_arready,
    input wire [255:0] emif_lpddr4b_s0_axi4_wdata,
    input wire [31:0] emif_lpddr4b_s0_axi4_wstrb,
    input wire emif_lpddr4b_s0_axi4_wlast, emif_lpddr4b_s0_axi4_wvalid,
    output logic emif_lpddr4b_s0_axi4_wready,
    input wire emif_lpddr4b_s0_axi4_bready, emif_lpddr4b_s0_axi4_rready,
    output wire [6:0] emif_lpddr4b_s0_axi4_bid, emif_lpddr4b_s0_axi4_rid,
    output logic [1:0] emif_lpddr4b_s0_axi4_bresp, emif_lpddr4b_s0_axi4_rresp,
    output logic emif_lpddr4b_s0_axi4_bvalid, emif_lpddr4b_s0_axi4_rvalid,
    output logic [255:0] emif_lpddr4b_s0_axi4_rdata,
    output logic emif_lpddr4b_s0_axi4_rlast,

    input wire emif_lpddr4b_s0_axi4lite_reset_n_reset_n,
    input wire [26:0] emif_lpddr4b_s0_axi4lite_awaddr, emif_lpddr4b_s0_axi4lite_araddr,
    input wire [2:0] emif_lpddr4b_s0_axi4lite_awprot, emif_lpddr4b_s0_axi4lite_arprot,
    input wire emif_lpddr4b_s0_axi4lite_awvalid, emif_lpddr4b_s0_axi4lite_arvalid,
    output wire emif_lpddr4b_s0_axi4lite_awready,
    output logic emif_lpddr4b_s0_axi4lite_arready,
    input wire [31:0] emif_lpddr4b_s0_axi4lite_wdata,
    input wire [3:0] emif_lpddr4b_s0_axi4lite_wstrb,
    input wire emif_lpddr4b_s0_axi4lite_wvalid, emif_lpddr4b_s0_axi4lite_bready,
    output wire emif_lpddr4b_s0_axi4lite_wready, emif_lpddr4b_s0_axi4lite_bvalid,
    output wire [1:0] emif_lpddr4b_s0_axi4lite_bresp,
    input wire emif_lpddr4b_s0_axi4lite_rready,
    output logic [31:0] emif_lpddr4b_s0_axi4lite_rdata,
    output logic [1:0] emif_lpddr4b_s0_axi4lite_rresp,
    output logic emif_lpddr4b_s0_axi4lite_rvalid,

    output wire emif_lpddr4b_mem_mem_cs, emif_lpddr4b_mem_mem_cke,
    output wire [5:0] emif_lpddr4b_mem_mem_ca,
    inout wire [31:0] emif_lpddr4b_mem_mem_dq,
    inout wire [3:0] emif_lpddr4b_mem_mem_dqs_t, emif_lpddr4b_mem_mem_dqs_c, emif_lpddr4b_mem_mem_dmi,
    output wire emif_lpddr4b_mem_ck_mem_ck_t, emif_lpddr4b_mem_ck_mem_ck_c,
    output wire emif_lpddr4b_mem_reset_n_mem_reset_n,
    input wire emif_lpddr4b_oct_oct_rzqin, emif_lpddr4b_ref_clk_clk
);
    assign emif_lpddr4b_s0_axi4_bid = 0;
    assign emif_lpddr4b_s0_axi4_rid = 0;
    assign emif_lpddr4b_s0_axi4lite_awready = 0;
    assign emif_lpddr4b_s0_axi4lite_wready = 0;
    assign emif_lpddr4b_s0_axi4lite_bvalid = 0;
    assign emif_lpddr4b_s0_axi4lite_bresp = 0;

    // Distinct pin markers make accidental transposition observable.
    assign emif_lpddr4b_mem_mem_cs = emif_lpddr4b_oct_oct_rzqin;
    assign emif_lpddr4b_mem_mem_cke = !emif_lpddr4b_oct_oct_rzqin;
    assign emif_lpddr4b_mem_mem_ca = 6'h35;
    assign emif_lpddr4b_mem_mem_dq = 32'had83_a947;
    assign emif_lpddr4b_mem_mem_dqs_t = 4'h3;
    assign emif_lpddr4b_mem_mem_dqs_c = 4'hc;
    assign emif_lpddr4b_mem_mem_dmi = 4'h9;
    assign emif_lpddr4b_mem_ck_mem_ck_t = emif_lpddr4b_ref_clk_clk;
    assign emif_lpddr4b_mem_ck_mem_ck_c = !emif_lpddr4b_ref_clk_clk;
    assign emif_lpddr4b_mem_reset_n_mem_reset_n = reset_reset_n;
endmodule
