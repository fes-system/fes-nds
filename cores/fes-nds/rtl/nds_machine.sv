// SPDX-License-Identifier: GPL-3.0-or-later
// Direct entry after loading both executable regions. The external memory
// interface accepts a word at a rising edge with bus_ce && mem_valid && mem_ready.
module nds_machine (
    input logic dsi_memory,
    output logic gx_hold, gx_valid, gx_write,
    output logic [14:0] gx_addr,
    output logic [255:0] gx_wdata,
    input  logic gx_ready,
    input  logic [255:0] gx_rdata,
    output logic rom_valid,
    output logic [31:0] rom_addr,
    input  logic rom_ready,
    input  logic [31:0] rom_rdata,
    input  logic [7:0] rom_size_code,
    output logic save_valid, save_write, save_incomplete,
    input logic [2:0] save_kind,
    output logic [19:0] save_addr,
    output logic [7:0] save_wdata,
    input  logic save_ready,
    input  logic [7:0] save_rdata,
    input  logic [55:0] rtc_bcd,
    input logic firmware_present,
    input logic [7:0] firmware_data,
    output logic [17:0] firmware_addr,
    input logic clk, reset, ce,
    input logic [1:0][31:0] entry,
    output logic bus_ce, mem_valid, sleeping,
    output logic [24:0] mem_addr,
    output logic [3:0] mem_wstrb,
    output logic [31:0] mem_wdata,
    input logic mem_ready,
    input logic [31:0] mem_rdata,
    output logic [1:0][2:0] cpu_word,
    input logic [1:0][31:0] cpu_ram_data,
    input logic signed [11:0] mic_sample,
    input logic [11:0] keys, touch_x, touch_y,
    input logic pen_down, lid_closed,
    output logic sample_valid,
    output logic signed [15:0] left, right,
    output logic pixel_valid,
    output logic [7:0] pixel_x, pixel_y,
    output logic [14:0] top_rgb, bottom_rgb,
    output logic [1:0] thumb, fault, unmapped,
    output logic [1:0][31:0] pc, fault_op, transaction_addr,
    output logic [1:0] transaction_valid, transaction_write,
    output logic [1:0][31:0] cp15_control, cp15_dtcm, cp15_itcm
);
    logic phase, local9, reply9;
    always_ff @(posedge clk) begin
        if (reset) phase <= 0;
        else if (ce) phase <= !phase;
    end
    // Both sleep transitions occur on phase 1. Phase continues to run
    // so the RTC sees one tick per pair of master enables.
    logic [1:0] irq, ready, valid, fetch, lock_next, hold_cpu;
    logic [1:0][31:0] cpu_addr, wdata, rdata;
    logic [1:0][3:0] wstrb;
    for (genvar i = 0; i < 2; i++) begin : cpu
        assign cpu_word[i] = cpu_addr[i][4:2];
        fes_arm #(.ARMV5(i==0)) processor (
            // ARM9 can retire internal cycles and access private TCM
            // while its external port belongs to the DMA controller.
            .clk, .reset, .ce(i == 0 ? ce && !sleeping && (!hold_cpu[i] || !valid[i]) :
                                       bus_ce && !hold_cpu[i]),
            .reset_pc(entry[i]), .irq(irq[i]), .fiq(1'b0),
            .valid(valid[i]), .fetch(fetch[i]), .lock_next(lock_next[i]), .addr(cpu_addr[i]),
            .wdata(wdata[i]), .wstrb(wstrb[i]),
            .ready((phase || (i == 0 && (local9 || reply9))) && ready[i]), .rdata(rdata[i]),
            .pc(pc[i]), .thumb(thumb[i]), .fault(fault[i]), .fault_op(fault_op[i]),
            .cp15_control(cp15_control[i]), .cp15_dtcm(cp15_dtcm[i]), .cp15_itcm(cp15_itcm[i])
        );
    end

    assign arm9_word = cpu_addr[0][4:2];
    wire unused = fetch[1];
    nds_bus bus (
        .dsi_memory,
        .gx_hold, .gx_valid, .gx_write, .gx_addr, .gx_wdata, .gx_ready, .gx_rdata,
        .rom_valid, .rom_addr, .rom_ready, .rom_rdata, .rom_size_code,
        .save_kind, .save_valid, .save_write, .save_incomplete, .save_addr, .save_wdata, .save_ready, .save_rdata, .rtc_bcd,
        .firmware_present, .firmware_data, .firmware_addr,
        .clk, .reset, .ce(ce && phase), .cpu_ce(ce), .bus_ce, .sleeping, .local9, .reply9,
        .valid, .fetch9(fetch[0]), .thumb_low9(thumb[0] && !pc[0][1]),
        .lock_next, .addr(cpu_addr), .wdata, .wstrb,
        .transaction_valid, .transaction_write, .transaction_addr,
        .ready, .irq, .unmapped, .hold_cpu, .rdata, .dtcm_enable(cp15_control[0][16]),
        .dtcm_load(cp15_control[0][17]), .itcm_load(cp15_control[0][19]),
        .itcm_enable(cp15_control[0][18]), .cp15_dtcm(cp15_dtcm[0]), .cp15_itcm(cp15_itcm[0]),
        .mem_valid, .mem_addr, .mem_wstrb, .mem_wdata, .mem_ready, .mem_rdata, .cpu_ram_data,
        .mic_sample, .keys, .touch_x, .touch_y, .pen_down, .lid_closed,
        .sample_valid, .left, .right,
        .pixel_valid, .pixel_x, .pixel_y, .top_rgb, .bottom_rgb
    );
endmodule
