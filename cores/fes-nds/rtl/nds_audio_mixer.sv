// SPDX-License-Identifier: GPL-3.0-or-later
// Sample all 16 voices together. One shared multiply pipeline sweeps them
// before each output tick. Signed Q20.8 accumulators preserve mixer headroom.
module nds_audio_mixer (
    input  logic clk, reset, ce,
    input  logic [9:0] cycle,
    input  logic [15:0][15:0] samples,
    input  logic [6:0] volume, pan,
    input  logic [1:0] divider,
    input  logic [6:0] master_volume,
    input  logic [13:8] routing,
    input  logic master_enable,
    input  logic [9:0] bias,
    output logic sample_valid,
    output logic signed [15:0] left, right
);
    function automatic signed [8:0] gain(input logic [6:0] v);
        gain = &v ? 9'sd128 : $signed({2'd0, v});
    endfunction
    function automatic signed [27:0] route(
        input logic [1:0] select_source,
        input logic signed [27:0] sum, ch1, ch3
    );
        case (select_source)
            0: route = sum;
            1: route = ch1;
            2: route = ch3;
            3: route = ch1 + ch3;
        endcase
    endfunction
    function automatic signed [15:0] output_level(input logic signed [14:0] scaled);
        logic signed [15:0] level;
        // The DAC has ten unsigned bits. Recenter and expand to signed PCM.
        level = (master_enable ? $signed({scaled[14], scaled}) : 16'sd0) +
                $signed({6'd0, bias});
        if (level < 0) level = 0;
        if (level > 1023) level = 1023;
        output_level = {~level[9], level[8:0], 6'd0};
    endfunction

    logic [15:0][15:0] snapshot;
    wire signed [19:0] divided = $signed({snapshot[cycle[3:0]], 4'b0}) >>>
                                (divider == 3 ? 3'd4 : {1'b0, divider});
    logic signed [26:0] amplitude;
    logic signed [8:0] balance;
    wire signed [8:0] left_balance = 9'sd128 - balance;
    logic signed [33:0] panned_l, panned_r;
    wire signed [27:0] voice_l = 28'(panned_l >>> 10);
    wire signed [27:0] voice_r = 28'(panned_r >>> 10);
    logic signed [27:0] sum_l, sum_r, ch1_l, ch1_r, ch3_l, ch3_r;
    logic signed [35:0] scaled_l, scaled_r;
    wire [3:0] voice = cycle[3:0] - 4'd2;
    wire exclude_voice = (voice == 1 && routing[12]) || (voice == 3 && routing[13]);

    always_ff @(posedge clk) begin
        sample_valid <= 0;
        if (reset) begin
            left <= 0;
            right <= 0;
        end else if (ce) begin
            if (cycle == 991) begin
                snapshot <= samples;
                sum_l <= 0;
                sum_r <= 0;
            end
            if (cycle >= 992 && cycle <= 1007) begin
                amplitude <= divided * gain(volume);
                balance <= gain(pan);
            end
            if (cycle >= 993 && cycle <= 1008) begin
                panned_l <= amplitude * left_balance;
                panned_r <= amplitude * balance;
            end
            if (cycle >= 994 && cycle <= 1009) begin
                if (!exclude_voice) begin
                    sum_l <= sum_l + voice_l;
                    sum_r <= sum_r + voice_r;
                end
                if (voice == 1) begin
                    ch1_l <= voice_l;
                    ch1_r <= voice_r;
                end
                if (voice == 3) begin
                    ch3_l <= voice_l;
                    ch3_r <= voice_r;
                end
            end
            if (cycle == 1010) begin
                scaled_l <= route(routing[9:8], sum_l, ch1_l, ch3_l) * gain(master_volume);
                scaled_r <= route(routing[11:10], sum_r, ch1_r, ch3_r) * gain(master_volume);
            end
            if (cycle == 1023) begin
                left <= output_level(15'(scaled_l >>> 21));
                right <= output_level(15'(scaled_r >>> 21));
                sample_valid <= 1;
            end
        end
    end
endmodule
