// SPDX-License-Identifier: GPL-3.0-or-later
// One shared IMA decoder. Select a waiting voice each bus cycle, keeping
// predictor/index state in the voice. The low nibble arrives first.
module nds_audio_adpcm (
    input  logic clk, reset, ce,
    input  logic [15:0][27:0] voices,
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

    // Round-robin across ready nibbles. A voice keeps requesting until
    // it latches the result, so mask both pipeline stages against replay.
    logic [15:0] request, selected, priority_mask;
    for (genvar n = 0; n < 16; ++n) begin : requests
        assign request[n] = voices[n][27];
    end
    wire [15:0] waiting = request & ~(selected | decoded);
    wire [15:0] preferred = waiting & priority_mask;
    wire [15:0] candidates = |preferred ? preferred : waiting;
    // Subtracting one toggles the first set bit and all lower bits.
    wire [15:0] through_first = candidates ^ (candidates - 1'b1);
    always_ff @(posedge clk) begin
        if (reset) begin
            selected <= 0;
            priority_mask <= 0;
        end else if (ce) begin
            selected <= candidates & through_first;
            if (|waiting) priority_mask <= ~through_first;
        end
    end

    // Register the one-hot grant before the predictor mux and step lookup.
    logic [26:0] source;
    for (genvar b = 0; b < 27; ++b) begin : mux
        wire [15:0] bits;
        for (genvar n = 0; n < 16; ++n) begin : inputs
            assign bits[n] = voices[n][b];
        end
        assign source[b] = |(bits & selected);
    end
    logic signed [15:0] predictor;
    logic [6:0] index;
    logic [3:0] code;
    logic [14:0] amount;

    always_ff @(posedge clk) begin
        if (reset) decoded <= 0;
        else if (ce) begin
            decoded <= selected & request;
            predictor <= source[26:11];
            index <= source[10:4];
            code <= source[3:0];
            // Header indices 89..127 address zero steps. Clamp the updated
            // index only after consuming the first nibble.
            amount <= (source[10:4] <= 7'd88) ? STEPS[source[10:4]*15 +: 15] : 15'd0;
        end
    end

    logic [15:0] delta;
    logic signed [17:0] value;
    logic [7:0] next_index;
    always_comb begin
        // Round down each contribution separately.
        delta = ({1'b0, amount} >> 3) +
                (code[0] ? {3'b0, amount[14:2]} : 16'd0) +
                (code[1] ? {2'b0, amount[14:1]} : 16'd0) +
                (code[2] ? {1'b0, amount} : 16'd0);
        value = {{2{predictor[15]}}, predictor};
        if (code[3]) value = value - $signed({2'd0, delta});
        else         value = value + $signed({2'd0, delta});
        if (value > 18'sd32767) value = 18'sd32767;
        if (value < -18'sd32767 && code[3]) value = -18'sd32767;
        if (code[2]) next_index = {1'b0, index} + {5'd0, code[1:0], 1'b0} + 8'd2;
        else next_index = index == 7'd0 ? 8'd0 : {1'b0, index} - 8'd1;
        if (next_index > 8'd88) next_index = 8'd88;
        result = {value[15:0], next_index[6:0]};
    end
endmodule
