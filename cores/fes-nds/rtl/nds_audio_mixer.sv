// SPDX-License-Identifier: GPL-3.0-or-later
// Sample all 16 voices together. One shared multiply pipeline sweeps them
// before each output tick. Signed Q20.8 accumulators preserve mixer headroom.
module nds_audio_mixer (
    input  logic clk, reset, ce,
    input  logic [9:0] cycle,
    input  logic [15:0][15:0] samples, settings,
    input  logic [1:0] addition, even_enabled,
    output logic [1:0][16:0] mixed, direct,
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

    // Keep the most significant fractional bit for the recorder's rounding.
    function automatic signed [16:0] capture_level(input logic signed [27:0] value);
        if (value > 28'sd8388607) capture_level = 17'h0fffe;
        else if (value < -28'sd8388608) capture_level = 17'h10000;
        else capture_level = value[23:7];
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
    // Freeze the shared controls for the same sweep as the samples.
    // One SOUNDCNT write can change exclusion, output routing and gain
    // together. A paired SNDCAP write can switch both pre-pan adders.
    logic [13:8] mix_route;
    logic [6:0] mix_volume;
    logic mix_enabled;
    logic [1:0] mix_addition, mix_even;

    function automatic signed [15:0] output_level(input logic signed [14:0] scaled);
        logic signed [15:0] level;
        // The DAC has ten unsigned bits. Recenter and expand to signed PCM.
        level = (mix_enabled ? $signed({scaled[14], scaled}) : 16'sd0) +
                $signed({6'd0, bias});
        if (level < 0) level = 0;
        if (level > 1023) level = 1023;
        output_level = {~level[9], level[8:0], 6'd0};
    endfunction

    // Visit each odd channel before its even partner for pre-pan addition.
    // A restart during the sweep must never re-amplify the old sample.
    wire [3:0] source_id = cycle[3:0] ^ 4'd1;
    logic [15:0][15:0] snapshot, mix_settings;
    wire [6:0] pan, volume;
    wire [1:0] divider;
    assign {pan, divider, volume} = mix_settings[source_id];
    logic snapshot_valid;
    wire signed [19:0] divided = $signed({snapshot[source_id], 4'b0}) >>>
                                (divider == 3 ? 3'd4 : {1'b0, divider});
    logic signed [26:0] amplitude, partner;
    logic signed [8:0] balance;
    wire signed [8:0] left_balance = 9'sd128 - balance;
    logic signed [34:0] panned_l, panned_r;
    wire signed [27:0] voice_l = 28'(panned_l >>> 10);
    wire signed [27:0] voice_r = 28'(panned_r >>> 10);
    logic signed [27:0] sum_l, sum_r, ch1_l, ch1_r, ch3_l, ch3_r;
    logic signed [35:0] scaled_l, scaled_r;
    logic [3:0] pan_voice, voice;
    // Publish both direct taps from the same sweep. Capture can
    // start after phase 31 and sample before the next phase 18.
    // The recorder's current mode selects between the two results.
    logic [1:0][16:0] direct_next, added_next, single_level, added_level;
    for (genvar i = 0; i < 2; i++) begin : tap
        assign direct[i] = addition[i] ? added_level[i] : single_level[i];
    end
    wire paired = pan_voice == 0 || pan_voice == 2;
    wire pair_id = pan_voice[1];
    wire signed [27:0] combined = amplitude + partner;
    wire combine = paired && mix_addition[pair_id] && mix_even[pair_id] &&
                   !(pair_id ? mix_route[13] : mix_route[12]);
    wire signed [27:0] pan_input = combine ? combined : $signed({amplitude[26], amplitude});
    wire exclude_voice = (voice == 1 && (mix_route[12] || mix_addition[0])) ||
                         (voice == 3 && (mix_route[13] || mix_addition[1]));
    wire [4:0] phase = cycle[4:0];

    always_ff @(posedge clk) begin
        sample_valid <= 0;
        if (reset) begin
            left <= 0;
            right <= 0;
            mixed <= 0;
            single_level <= 0;
            added_level <= 0;
            snapshot_valid <= 0;
        end else if (ce) begin
            // Capture timers can be faster than the host DAC. Refresh both
            // sources together every 32 clocks without extra multipliers.
            if (phase == 31) begin
                snapshot <= samples;
                mix_settings <= settings;
                mix_route <= routing;
                mix_volume <= master_volume;
                mix_enabled <= master_enable;
                mix_addition <= addition;
                mix_even <= even_enabled;
                snapshot_valid <= 1;
                sum_l <= 0;
                sum_r <= 0;
            end
            if (phase < 16) begin
                pan_voice <= source_id;
                amplitude <= divided * gain(volume);
                balance <= gain(pan);
            end
            if (phase >= 1 && phase <= 16) begin
                voice <= pan_voice;
                partner <= amplitude;
                panned_l <= pan_input * left_balance;
                panned_r <= pan_input * balance;
                if (paired) begin
                    // Hardware quirks apply only at the direct capture tap.
                    // Addition wraps and a negative pair without addition
                    // yields the most negative possible sample.
                    added_next[pair_id] <= combined[26:10];
                    if (amplitude[26] && partner[26]) direct_next[pair_id] <= 17'h10000;
                    else direct_next[pair_id] <= amplitude[26:10];
                end
            end
            if (phase >= 2 && phase <= 17) begin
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
            if (phase == 18 && snapshot_valid) begin
                mixed[0] <= capture_level(sum_l);
                mixed[1] <= capture_level(sum_r);
                single_level <= direct_next;
                added_level <= added_next;
                scaled_l <= route(mix_route[9:8], sum_l, ch1_l, ch3_l) * gain(mix_volume);
                scaled_r <= route(mix_route[11:10], sum_r, ch1_r, ch3_r) * gain(mix_volume);
            end
            if (cycle == 1023) begin
                left <= output_level(15'(scaled_l >>> 21));
                right <= output_level(15'(scaled_r >>> 21));
                sample_valid <= 1;
            end
        end
    end
endmodule
