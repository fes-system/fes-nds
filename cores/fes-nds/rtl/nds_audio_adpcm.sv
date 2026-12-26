// SPDX-License-Identifier: GPL-3.0-or-later
// One shared IMA decoder. Visit one channel per bus cycle, keeping
// predictor/index state in the voice. The low nibble arrives first.
module nds_audio_adpcm (
    input  logic clk, reset, ce,
    input  logic [3:0] channel,
    input  logic [27:0] source,
    output logic [15:0] decoded,
    output logic [22:0] result
);
    // Construct the IMA step size table at elaboration (GBATEK, DS Sound
    // Notes). The recurrence has three exceptions to its integer rounding.
    function automatic [89*15-1:0] step_sizes();
        logic [31:0] x;
        x = 32'h0007_76d2;
        for (int i = 0; i < 89; i++) begin
            step_sizes[i*15 +: 15] = x[30:16];
            x = x + x / 10;
        end
        step_sizes[3*15 +: 15] = 15'd10;
        step_sizes[4*15 +: 15] = 15'd11;
        step_sizes[88*15 +: 15] = 15'd32767;
    endfunction
    localparam logic [89*15-1:0] STEPS = step_sizes();
    logic [3:0] tag;
    logic active;
    logic signed [15:0] predictor;
    logic [6:0] index;
    logic [3:0] code;
    logic [14:0] amount;

    always_ff @(posedge clk) begin
        if (reset) active <= 0;
        else if (ce) begin
            active <= source[27];
            tag <= channel;
            predictor <= source[26:11];
            index <= source[10:4];
            code <= source[3:0];
            amount <= STEPS[source[10:4]*15 +: 15];
        end
    end

    logic [15:0] delta;
    logic signed [17:0] value;
    logic [6:0] next_index;
    always_comb begin
        // Round down each contribution separately.
        delta = ({1'b0, amount} >> 3) +
                (code[0] ? {3'b0, amount[14:2]} : 16'd0) +
                (code[1] ? {2'b0, amount[14:1]} : 16'd0) +
                (code[2] ? {1'b0, amount} : 16'd0);
        value = {{2{predictor[15]}}, predictor};
        if (code[3]) value = value - $signed({2'd0, delta});
        else         value = value + $signed({2'd0, delta});
        if (value > 32767) value = 32767;
        if (value < -32767 && code[3]) value = -32767;
        if (code[2]) next_index = index + {4'd0, code[1:0], 1'b0} + 7'd2;
        else next_index = index == 0 ? 0 : index - 1'b1;
        if (next_index > 88) next_index = 88;
        result = {value[15:0], next_index};
        decoded = active ? 16'd1 << tag : 16'd0;
    end
endmodule
