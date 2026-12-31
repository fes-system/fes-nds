// SPDX-License-Identifier: GPL-3.0-or-later
// Four channels sharing one processor bus. Addresses advance only after
// the destination accepts the write. Register copies survive a transfer.
module nds_dma #(parameter bit ARM7 = 0) (
    input logic clk, reset, ce, vblank, hblank, card, gx_request,
    input logic display_req, display_first, line_start, wifi_irq,
    input logic sel,
    input logic [31:0] addr, wdata,
    input logic [3:0] wstrb,
    output logic hit,
    output logic [31:0] rdata,
    output logic [3:0] events,
    output logic busy, queued,
    output logic [31:0] bus_addr, bus_wdata,
    output logic [3:0] bus_wstrb,
    input logic ack,
    input logic [31:0] bus_rdata
);
    logic [3:0][31:0] source, dest, control, fill, src, dst;
    logic [3:0][21:0] remaining;
    logic [3:0] pending, eligible;
    logic [1:0] channel;
    logic writing;
    logic [31:0] data;
    wire [31:0] mask = {{8{wstrb[3]}}, {8{wstrb[2]}}, {8{wstrb[1]}}, {8{wstrb[0]}}};
    wire [31:0] regbits = wdata & mask;
    assign queued = |pending;
    wire word_size = control[channel][26];
    wire [31:1] current = writing ? dst[channel][31:1] : src[channel][31:1];
    assign bus_addr = {current[31:2],2'b00};
    assign bus_wdata = data;
    assign bus_wstrb = !writing ? 4'b0 : word_size ? 4'hf : current[1] ? 4'hc : 4'h3;

    function automatic logic [31:0] advance(input logic [31:0] a,
                                            input logic [1:0] mode, input logic wide);
        logic [31:0] stride;
        stride = wide ? 4 : 2;
        case (mode)
            2'd2: advance = a;
            2'd1: advance = a - stride;
            default: advance = a + stride;
        endcase
    endfunction

    assign hit = sel && ((addr >= 32'h040000b0 && addr < 32'h040000e0) ||
                        (!ARM7 && addr >= 32'h040000e0 && addr < 32'h040000f0));
    logic [31:0] register_data;
    always_comb begin
        register_data = 0;
        for (int i = 0; i < 4; i++) begin
            if (addr == 32'h040000b0 + 12*i) register_data = source[i];
            if (addr == 32'h040000b4 + 12*i) register_data = dest[i];
            if (addr == 32'h040000b8 + 12*i) register_data = control[i];
            if (!ARM7 && addr == 32'h040000e0 + 4*i) register_data = fill[i];
        end
    end

    // ARM7 and its DMA advance only on the bus phase. The address and
    // register contents settle on the intervening master edge, even
    // across a stalled transfer. ARM9 can retire on either phase.
    if (ARM7) begin : arm7_read
        always_ff @(posedge clk) if (!ce) rdata <= register_data;
    end else begin : arm9_read
        assign rdata = register_data;
    end

    // The highest priority queued channel gets both beats of one unit.
    // Once granted, its request remains stable across arbitrary bus waits.
    always_ff @(posedge clk) begin
        if (reset) begin
            channel <= 0;
            busy <= 0;
            writing <= 0;
            data <= 0;
        end else if (ce) begin
            if (!busy) begin
                busy <= |eligible;
                channel <= eligible[0] ? 0 : eligible[1] ? 1 : eligible[2] ? 2 : 3;
            end else if (ack) begin
                if (!writing) begin
                    data <= word_size ? bus_rdata : current[1] ?
                            {2{bus_rdata[31:16]}} : {2{bus_rdata[15:0]}};
                    writing <= 1;
                end else begin
                    writing <= 0;
                    busy <= 0;
                end
            end
        end
    end

    for (genvar i = 0; i < 4; i++) begin : dma
        localparam logic [31:0] BASE = 32'h040000b0 + 12*i;
        localparam logic [31:0] SRC_MASK = ARM7 && i == 0 ? 32'h07fffffe : 32'h0ffffffe;
        localparam logic [31:0] DST_MASK = ARM7 && i != 3 ? 32'h07fffffe : 32'h0ffffffe;
        localparam logic [21:0] LIMIT = !ARM7 ? 22'h200000 : i == 3 ? 22'h10000 : 22'h4000;
        localparam logic [31:0] CNT_MASK = ARM7 ? 32'hf7e00000 : 32'hffe00000;
        wire [31:0] next_ctrl = ((control[i] & ~mask) | regbits) &
                               (CNT_MASK | (32'(LIMIT) - 1));
        wire [21:0] length = next_ctrl[21:0] & (LIMIT-1);
        wire [2:0] timing = ARM7 ? {1'b0,control[i][29:28]} : control[i][29:27];
        wire geometry = !ARM7 && timing == 7;
        logic [6:0] gx_words;
        // The display FIFO takes one programmed burst (normally four
        // words, fixed destination and repeat) per group of eight pixels.
        // A newly enabled channel must wait until the following frame.
        logic displaying;
        // VBlank retires the queue on this edge. Exclude its old value
        // from arbitration while keeping any granted unit intact.
        wire end_display = displaying && vblank;
        assign eligible[i] = pending[i] && !end_display;
        always_ff @(posedge clk) begin
            if (reset) displaying <= 0;
            else if (ce) begin
                if (vblank || !control[i][31] || timing != 4) displaying <= 0;
                else if (display_first) displaying <= 1;
            end
        end
        wire trigger_start = (geometry && gx_request) ||
                             (!ARM7 && timing == 3 && line_start) ||
                             (!ARM7 && timing == 4 && display_req && (display_first || displaying)) ||
                             (ARM7 && (i == 0 || i == 2) && timing == 3 && wifi_irq) ||
                             (timing == 1 && vblank) || (!ARM7 && timing == 2 && hblank) ||
                             ((ARM7 ? timing == 2 : timing == 5) && card);
        wire complete = busy && channel == i && writing && ack;
        assign events[i] = complete && remaining[i] == 1 && control[i][30];

        always_ff @(posedge clk) begin
            if (reset) begin
                source[i] <= 0;
                dest[i] <= 0;
                control[i] <= 0;
                fill[i] <= 0;
                pending[i] <= 0;
                src[i] <= 0;
                dst[i] <= 0;
                remaining[i] <= 0;
                gx_words <= 0;
            end else if (ce) begin
                if (!pending[i]) gx_words <= 0;
                else if (complete) gx_words <= gx_words + 1'b1;
                if (hit && addr == BASE) source[i] <= ((source[i] & ~mask) | regbits) & SRC_MASK;
                if (hit && addr == BASE + 4) dest[i] <= ((dest[i] & ~mask) | regbits) & DST_MASK;
                if (!ARM7 && hit && addr == 32'h040000e0 + i*4)
                    fill[i] <= (fill[i] & ~mask) | regbits;

                if (hit && addr == BASE + 8 && |wstrb) begin
                    control[i] <= next_ctrl;
                    if (!next_ctrl[31]) pending[i] <= 0;
                    else if (!control[i][31]) begin
                        src[i] <= source[i];
                        dst[i] <= dest[i];
                        remaining[i] <= length == 0 ? LIMIT : length;
                        pending[i] <= next_ctrl[29:27] == 0;
                    end
                end else if (end_display) begin
                    // Repeat spans the groups of one framebuffer. Only
                    // disarm a channel that actually started this frame.
                    control[i][31] <= 0;
                    pending[i] <= 0;
                end else if (complete) begin
                    src[i] <= advance(src[i], control[i][24:23], word_size) & SRC_MASK;
                    dst[i] <= advance(dst[i], control[i][22:21], word_size) & DST_MASK;
                    remaining[i] <= remaining[i] - 1'b1;
                    // A geometry request admits up to 112 words. Count
                    // accepted writes, even across stalls and preemption.
                    if (geometry && gx_words == 7'd111) pending[i] <= 0;
                    if (remaining[i] == 1) begin
                        pending[i] <= 0;
                        if (control[i][25] && timing != 0) begin
                            remaining[i] <= (control[i][21:0] & (LIMIT-1)) == 0 ?
                                            LIMIT : control[i][21:0] & (LIMIT-1);
                            if (control[i][22:21] == 3) dst[i] <= dest[i];
                        end else control[i][31] <= 0;
                    end
                end else if (control[i][31] && trigger_start)
                    pending[i] <= 1;
            end
        end
    end
endmodule
