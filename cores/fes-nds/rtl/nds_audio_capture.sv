// SPDX-License-Identifier: GPL-3.0-or-later
// GBATEK DS Sound Capture. The sample clock uses SOUND1TMR or SOUND3TMR
// even when the corresponding playback voice is disabled.
module nds_audio_capture (
    input  logic clk, reset, ce,
    input  logic [26:0] wdata,
    input  logic [7:0] control_data,
    input  logic control_write,
    input  logic [3:0] destination_write,
    input  logic [1:0] length_write, period_write,
    output logic [7:0] control,
    output logic [24:0] destination,
    input  logic [16:0] mixed, direct,
    output logic request,
    output logic [24:0] word_addr,
    output logic [31:0] word_data,
    input  logic accept
);
    logic [15:0] period, length, remaining;
    logic [16:0] timer;
    logic [1:0] fill;
    logic [31:0] packing;
    logic queued;
    wire [7:0] next_control = control_write ? control_data & 8'h8f : control;
    wire [15:0] count = length == 0 ? 16'd1 : length;
    // GBATEK capture rounding. Only negative values with the top
    // fractional bit set receive a correction toward zero. PCM8 uses
    // the original integer bit 7, avoiding intermediate PCM16 rounding.
    wire [16:0] sample = control[1] ? direct : mixed;
    wire [15:0] pcm16 = sample[16:1] + {15'd0, sample[16] && sample[0]};
    wire [7:0] pcm8 = sample[16:9] + {7'd0, sample[16] && sample[8]};
    wire [31:0] packed_next = control[3] ? {pcm8, packing[31:8]} : {pcm16, packing[31:16]};
    wire last_part = control[3] ? fill == 3 : fill[1];
    wire ending = control[2] && ((request && remaining == 1) || (queued && remaining == 2));
    wire [24:0] destination_mask = {{3{destination_write[3]}}, {8{destination_write[2]}},
                                   {8{destination_write[1]}}, {6{destination_write[0]}}};

    always_ff @(posedge clk) begin
        if (reset) begin
            control <= 0;
            destination <= 0;
            length <= 0;
            period <= 0;
            request <= 0;
            queued <= 0;
            fill <= 0;
            timer <= 0;
            word_data <= 0;
            word_addr <= 0;
            remaining <= 0;
        end else if (ce) begin
            destination <= (destination & ~destination_mask) | (wdata[26:2] & destination_mask);
            if (period_write[0]) period[7:0] <= wdata[7:0];
            if (period_write[1]) period[15:8] <= wdata[15:8];
            if (length_write[0]) length[7:0] <= wdata[7:0];
            if (length_write[1]) length[15:8] <= wdata[15:8];
            control <= next_control;
            if (!control[7] || !next_control[7]) begin
                request <= 0;
                queued <= 0;
                fill <= 0;
                timer <= {period, 1'b0};
                word_addr <= destination;
                remaining <= count;
            end else begin
                // Continue packing samples while a write is stalled. Both
                // the address and the one-shot status advance on acceptance.
                if (accept) begin
                    request <= queued;
                    if (queued) word_data <= packing;
                    queued <= 0;
                    if (remaining == 1) begin
                        if (control[2]) control[7] <= 0;
                        word_addr <= destination;
                        remaining <= count;
                    end else begin
                        word_addr <= word_addr + 1'b1;
                        remaining <= remaining - 1'b1;
                    end
                end
                if (!(&timer)) timer <= timer + 1'b1;
                else if ((!queued || accept) && !ending) begin
                    timer <= {period, 1'b0};
                    packing <= packed_next;
                    fill <= fill + (control[3] ? 2'd1 : 2'd2);
                    if (last_part) begin
                        if (request && !accept) queued <= 1;
                        else begin
                            request <= 1;
                            word_data <= packed_next;
                        end
                    end
                end
            end
        end
    end
endmodule
