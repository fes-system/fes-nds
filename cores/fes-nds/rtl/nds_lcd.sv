// SPDX-License-Identifier: GPL-3.0-or-later
// One ce per DS bus cycle. Both CPUs observe the same scanline counter.
module nds_lcd (
    input  logic              clk, reset, ce,
    input  logic [1:0]        write_stat,
    input  logic [1:0][3:0]   byte_en,
    input  logic [1:0][24:0]  wdata,
    output logic [1:0][15:0]  dispstat,
    output logic [1:0][2:0]   events,
    output logic [11:0]       line_cycle,
    output logic [8:0]        line,
    output logic [8:0]        raster_line
);
    logic end_line, vblank;
    logic [8:0] next_line;
    assign end_line = line_cycle == 12'd2129;
    // GBATEK DISPSTAT/VCOUNT. Restrict changes to the documented
    // synchronization interval, away from visible rows and DMA events.
    // The last safe halfword selects the next line. ARM9 wins ties.
    function automatic logic safe_line(input logic [8:0] y);
        case (y[8:3])
            6'd25: safe_line = |y[2:1];                // 202..207
            6'd26: safe_line = !y[2] || !(|y[1:0]);    // 208..212
            default: safe_line = 0;
        endcase
    endfunction
    logic [1:0] change;
    for (genvar n = 0; n < 2; n++) begin : g_adjust
        assign change[n] = write_stat[n] && &byte_en[n][3:2] && safe_line(wdata[n][24:16]);
    end
    wire adjust = safe_line(line) && |change;
    wire [4:0] value = change[0] ? wdata[0][20:16] : wdata[1][20:16];
    logic [4:0] pending;  // zero means no adjustment
    assign next_line = adjust ? {4'd6,value} : pending != 0 ? {4'd6,pending} :
                       line == 9'd262 ? 9'd0 : line + 9'd1;
    assign vblank = line >= 9'd192 && line < 9'd262;

    always_ff @(posedge clk) begin
        if (reset) begin
            line_cycle <= '0;
            line <= '0;
            raster_line <= '0;
            pending <= '0;
        end else if (ce) begin
            if (end_line) pending <= 0;
            else if (adjust) pending <= value;
            line_cycle <= end_line ? 12'd0 : line_cycle + 12'd1;
            // The GX scanout prefetches the next row six beats before
            // VCOUNT advances. A VCOUNT write can still redirect the
            // actual transition. Capture both transitions on their LCD edge.
            if (line_cycle == 12'd2123)
                raster_line <= line == 9'd262 ? 9'd0 : line + 9'd1;
            if (end_line) begin
                line <= next_line;
                raster_line <= next_line;
            end
        end
    end

    for (genvar cpu = 0; cpu < 2; cpu++) begin : g_stat
        // GBATEK, DS Video, DISPSTAT/VCOUNT. ARM7 sees HBlank later.
        localparam logic [11:0] HBLANK = cpu == 0 ? 12'd1606 : 12'd1613;
        logic [8:0] compare;
        logic [2:0] irq_enable, starts;

        always_ff @(posedge clk) begin
            if (reset) begin
                compare <= '0;
                irq_enable <= '0;
            end else if (ce && write_stat[cpu]) begin
                if (byte_en[cpu][0]) begin
                    compare[8] <= wdata[cpu][7];
                    irq_enable <= wdata[cpu][5:3];
                end
                if (byte_en[cpu][1])
                    compare[7:0] <= wdata[cpu][15:8];
            end
        end

        assign dispstat[cpu] = {compare[7:0], compare[8], 1'b0, irq_enable,
                                line == compare, line_cycle >= HBLANK, vblank};

        // IF samples these on the edge entering the new state. A compare
        // write changes the live flag but only a line boundary signals IF.
        assign starts[2] = end_line && next_line == compare;
        assign starts[1] = line_cycle == HBLANK - 12'd1;
        assign starts[0] = end_line && line == 9'd191;
        assign events[cpu] = ce && !reset ? starts & irq_enable : 3'b000;
    end
endmodule
