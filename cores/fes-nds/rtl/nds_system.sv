// SPDX-License-Identifier: GPL-3.0-or-later
// Single clock machine and backing port. The loader populates external
// memory before releasing reset. The AXI interface keeps running while the
// DS is paused, including while a firmware line is being fetched.
module nds_system (
    input  logic clk, running, backing_reset, axi_reset, ce,
    input  logic [1:0][31:0] entry,
    input  logic [29:0] rom_bytes,
    input  logic [7:0] rom_size_code,
    input  logic [2:0] save_kind,
    input  logic firmware_present,
    input  logic [55:0] rtc_bcd,
    input  logic signed [11:0] mic_sample,
    input  logic [11:0] keys, touch_x, touch_y,
    input  logic pen_down, lid_closed,
    output logic sample_valid,
    output logic signed [15:0] left, right,
    output logic pixel_valid,
    output logic [7:0] pixel_x, pixel_y,
    output logic [14:0] top_rgb, bottom_rgb,
    output logic [1:0] fault, unmapped,
    output logic [1:0][31:0] pc,
    output logic guest_ce, drained, memory_fault, response_fault, save_incomplete,

    output logic [29:0] axi_araddr, axi_awaddr,
    output logic [7:0] axi_arlen, axi_awlen,
    output logic axi_arvalid, axi_awvalid, axi_wvalid, axi_wlast,
    input  logic axi_arready, axi_awready, axi_wready,
    output logic [255:0] axi_wdata,
    output logic [31:0] axi_wstrb,
    input  logic axi_bvalid, axi_rvalid, axi_rlast,
    input  logic [1:0] axi_bresp, axi_rresp,
    input  logic [255:0] axi_rdata,
    output logic axi_bready, axi_rready
);
    logic unused_sleeping;
    logic bus_ce, mem_valid, mem_ready, rom_valid, rom_ready;
    logic save_valid, save_ready, save_write, firmware_ready;
    logic [22:0] mem_addr;
    logic [3:0] mem_wstrb;
    logic [31:0] mem_rdata, mem_wdata, rom_addr, rom_rdata;
    logic [19:0] save_addr;
    logic [17:0] firmware_addr;
    logic [7:0] save_rdata, save_wdata, firmware_data;
    logic [1:0] thumb, transaction_valid, transaction_write;
    logic [1:0][31:0] fault_op, transaction_addr, cp15_control, cp15_dtcm, cp15_itcm;

    // The backing port withdraws firmware_ready as soon as reset,
    // STOP or a memory fault inhibits new transfers. Only the registered
    // run bit fans out to the processors, bus and peripheral resets.
    logic gx_hold, gx_valid, gx_write, gx_ready;
    logic [14:0] gx_addr;
    logic [255:0] gx_wdata, gx_rdata;
    assign guest_ce = ce && firmware_ready && !gx_hold;
    // Diagnostic build only. A free-running, tagged readout page is
    // selected after capture. No Avalon request or guest input drives it.
    logic [1:0][31:0] live_pc;
    logic [63:0] diag_word;
    assign pc = diag_word[31:24] == 8'hdb ? diag_word : live_pc;
    nds_machine machine (
        .diag_word,
        .gx_hold, .gx_valid, .gx_write, .gx_addr, .gx_wdata, .gx_ready, .gx_rdata,
        .clk, .reset(!running), .ce(guest_ce), .entry, .sleeping(unused_sleeping),
        .rom_valid, .rom_addr, .rom_ready, .rom_rdata, .rom_size_code,
        .save_valid, .save_write, .save_incomplete, .save_kind, .save_addr, .save_wdata, .save_ready, .save_rdata,
        .firmware_present, .firmware_addr, .firmware_data, .rtc_bcd,
        .bus_ce, .mem_valid, .mem_ready, .mem_addr, .mem_wstrb, .mem_wdata, .mem_rdata,
        .mic_sample, .keys, .touch_x, .touch_y, .pen_down, .lid_closed,
        .sample_valid, .left, .right, .pixel_valid, .pixel_x, .pixel_y, .top_rgb, .bottom_rgb,
        .thumb, .fault, .unmapped, .pc(live_pc), .fault_op, .transaction_valid, .transaction_write,
        .transaction_addr, .cp15_control, .cp15_dtcm, .cp15_itcm
    );
    nds_backing backing (
        .gx_valid, .gx_write, .gx_addr, .gx_wdata, .gx_ready, .gx_rdata,
        .clk, .reset(backing_reset), .axi_reset, .bus_ce,
        .mem_valid, .mem_addr, .mem_wstrb, .mem_wdata, .mem_ready, .mem_rdata,
        .rom_valid, .rom_addr, .rom_bytes, .rom_ready, .rom_rdata,
        .save_valid, .save_write, .save_addr, .save_wdata, .save_ready, .save_rdata,
        .firmware_present, .firmware_addr, .firmware_ready, .firmware_data,
        .drained, .fault(memory_fault), .response_fault,
        .axi_araddr, .axi_awaddr, .axi_arlen, .axi_awlen,
        .axi_arvalid, .axi_awvalid, .axi_wvalid, .axi_wlast,
        .axi_arready, .axi_awready, .axi_wready, .axi_wdata, .axi_wstrb,
        .axi_bvalid, .axi_rvalid, .axi_rlast, .axi_bresp, .axi_rresp, .axi_rdata,
        .axi_bready, .axi_rready
    );
    wire unused = &{1'b0, thumb, fault_op, transaction_valid, transaction_write,
                    transaction_addr, cp15_control, cp15_dtcm, cp15_itcm};
endmodule
