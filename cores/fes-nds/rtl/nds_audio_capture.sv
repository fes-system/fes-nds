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
    input  logic [15:0] mixed, direct,
    output logic request,
    output logic [24:0] word_addr,
    output logic [31:0] word_data,
    input  logic accept
);
    logic [15:0] period, length, remaining;
    logic [16:0] timer;
    logic [1:0] fill;
    wire [7:0] next_control = control_write ? control_data & 8'h8f : control;
    wire [15:0] count = length == 0 ? 16'd1 : length;
    wire [15:0] sample = control[1] ? direct : mixed;
    wire [24:0] destination_mask = {{3{destination_write[3]}}, {8{destination_write[2]}},
                                   {8{destination_write[1]}}, {6{destination_write[0]}}};

    always_ff @(posedge clk) begin
        if (reset) begin
            control <= 0;
            destination <= 0;
            length <= 0;
            period <= 0;
            request <= 0;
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
                fill <= 0;
                timer <= {period, 1'b0};
                word_addr <= destination;
                remaining <= count;
            end else begin
                // Hold each completed word until the bus accepts it. The
                // timer can keep counting until the next sample is due.
                if (accept) begin
                    request <= 0;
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
                else if (!request) begin
                    timer <= {period, 1'b0};
                    if (control[3]) begin
                        word_data <= {sample[15:8], word_data[31:8]};
                        fill <= fill + 1'b1;
                        request <= fill == 3;
                    end else begin
                        word_data <= {sample, word_data[31:16]};
                        fill <= fill + 2'd2;
                        request <= fill[1];
                    end
                end
            end
        end
    end
endmodule
