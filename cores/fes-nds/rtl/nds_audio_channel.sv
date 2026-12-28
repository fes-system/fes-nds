// SPDX-License-Identifier: GPL-3.0-or-later
// GBATEK, DS Sound Channels 0..15 and DS Sound Notes. All positions are
// in 32-bit words. Channel timers increment at half the bus clock.
module nds_audio_channel #(
    parameter integer NUMBER = 0
) (
    input  logic clk, reset, ce,
    input  logic [1:0] reg_id,
    input  logic [31:0] wdata,
    input  logic [3:0] wstrb,
    output logic [31:0] control,
    output logic request,
    output logic [24:0] word_addr,
    input  logic accept,
    input  logic [31:0] word_data,
    output logic [27:0] adpcm_source,
    input  logic decoded,
    input  logic [22:0] adpcm_result,
    output logic signed [15:0] sample
);
    localparam logic [1:0] PCM8 = 0, PCM16 = 1, ADPCM = 2, PSG = 3;
    logic [24:0] source;
    logic [15:0] period, loop_point;
    logic [21:0] length;
    logic [16:0] timer;
    logic [22:0] position;
    logic [31:0] buffer_word, next_word;
    logic [3:0] delay_count;
    logic [2:0] phase;
    logic [14:0] noise;
    logic buffered, prefetched, tail;
    // Predictor and step index before the next nibble, at the loop point,
    // and after the shared decoder has processed the next nibble.
    logic [22:0] predictor, saved, decoded_pair;
    logic decoded_ready;
    wire [31:0] mask = {{8{wstrb[3]}}, {8{wstrb[2]}}, {8{wstrb[1]}}, {8{wstrb[0]}}};
    wire [31:0] next_control = reg_id == 0 ?
        ((control & ~mask) | (wdata & mask)) & 32'hff7f_837f : control;
    wire [1:0] format = control[30:29];
    wire [22:0] loop_index = {7'd0, loop_point};
    wire [22:0] end_word = loop_index + {1'b0, length};
    wire looping = control[28:27] == 1;
    wire oneshot = control[28:27] == 2;
    wire at_end = position + 1'b1 == end_word;
    wire wrap = at_end && looping;
    wire [22:0] following = wrap ? loop_index : position + 1'b1;
    wire last_part = format == PCM8 ? phase == 3 : format == PCM16 ? phase == 1 : phase == 7;
    wire playable = buffered && (format != ADPCM || decoded_ready);
    wire duty_high = control[26:24] != 7 && phase >= 3'd7 - control[26:24];

    // Keep one following word queued. A loop fetch targets the loop start
    // immediately, but the ADPCM predictor changes only on consumption.
    // If software loops to word zero, let the header reader handle it.
    wire can_prefetch = !prefetched && !(at_end && oneshot) &&
                        !(wrap && format == ADPCM && loop_point == 0);
    assign request = control[31] && format != PSG && end_word >= 4 &&
                     (!buffered || can_prefetch);
    assign word_addr = source + {2'd0, buffered ? following : position};
    wire decode = control[31] && format == ADPCM && buffered && !decoded_ready;
    assign adpcm_source = {decode, predictor, buffer_word[3:0]};

    always_ff @(posedge clk) begin
        if (reset) begin
            source <= 0;
            period <= 0;
            loop_point <= 0;
            length <= 0;
        end else if (ce) begin
            case (reg_id)
                1: source <= (source & ~mask[26:2]) | (wdata[26:2] & mask[26:2]);
                2: {loop_point, period} <= ({loop_point, period} & ~mask) | (wdata & mask);
                3: length <= (length & ~mask[21:0]) | (wdata[21:0] & mask[21:0]);
                default: ;
            endcase
        end
    end

    always_ff @(posedge clk) begin
        if (reset) begin
            control <= 0;
            sample <= 0;
            buffered <= 0;
            prefetched <= 0;
            decoded_ready <= 0;
            tail <= 0;
            position <= 0;
            timer <= 0;
            phase <= 0;
            delay_count <= 0;
            noise <= 15'h7fff;
            predictor <= 0;
            saved <= 0;
        end else if (ce) begin
            control <= next_control;
            if (next_control[31] && !control[31]) begin
                position <= 0;
                phase <= 0;
                timer <= {period, 1'b0};
                // First sample on timer expiry 1 (PSG), 3 (PCM) or 11 (ADPCM).
                case (next_control[30:29])
                    PSG: delay_count <= 0;
                    ADPCM: delay_count <= 10;
                    default: delay_count <= 2;
                endcase
                buffered <= 0;
                prefetched <= 0;
                decoded_ready <= 0;
                tail <= 0;
                // HOLD preserves the old sample only for the first timer
                // period of a restart. Remaining startup periods are quiet.
                if (!control[15] || !next_control[15]) sample <= 0;
                noise <= 15'h7fff;
            end else if (!next_control[31]) begin
                // BUSY drops at the start of the final one-shot sample.
                // An explicit stop without HOLD still ends that sample
                // before the mixer can apply a new gain or pan to it.
                if (reg_id == 0 && wstrb[3] && !next_control[15]) begin
                    tail <= 0;
                    sample <= 0;
                end else if (tail) begin
                    timer <= timer + 1'b1;
                    if (&timer) begin
                        tail <= 0;
                        if (!next_control[15]) sample <= 0;
                    end
                end else if (!next_control[15] || control[31]) sample <= 0;
            end else begin
                if (accept) begin
                    if (buffered) begin
                        next_word <= word_data;
                        prefetched <= 1;
                    end else if (format == ADPCM && position == 0) begin
                        predictor <= {word_data[15:0], word_data[22:16]};
                        position <= 1;
                    end else begin
                        buffer_word <= word_data;
                        buffered <= 1;
                        if (position == loop_index && format == ADPCM) saved <= predictor;
                    end
                end
                if (decoded && format == ADPCM && buffered) begin
                    decoded_pair <= adpcm_result;
                    decoded_ready <= 1;
                end
                // On an underflow keep the current output until the word
                // arrives. Never consume a partial or unacknowledged fetch.
                if (!(&timer)) timer <= timer + 1'b1;
                else if (delay_count != 0) begin
                    timer <= {period, 1'b0};
                    delay_count <= delay_count - 1'b1;
                    sample <= 0;
                end else if (format == PSG) begin
                    timer <= {period, 1'b0};
                    if (NUMBER >= 14) begin
                        sample <= noise[0] ? -16'sd32767 : 16'sd32767;
                        noise <= (noise >> 1) ^ (noise[0] ? 15'h6000 : 15'd0);
                    end else if (NUMBER >= 8) begin
                        sample <= duty_high ? 16'sd32767 : -16'sd32767;
                        phase <= phase + 1'b1;
                    end
                end else if (playable) begin
                    timer <= {period, 1'b0};
                    case (format)
                        PCM8: begin
                            sample <= {buffer_word[7:0], 8'd0};
                            buffer_word <= buffer_word >> 8;
                        end
                        PCM16: begin
                            sample <= buffer_word[15:0];
                            buffer_word <= buffer_word >> 16;
                        end
                        default: begin
                            sample <= decoded_pair[22:7];
                            predictor <= decoded_pair;
                            buffer_word <= buffer_word >> 4;
                            decoded_ready <= 0;
                        end
                    endcase
                    phase <= phase + 1'b1;
                    if (last_part) begin
                        phase <= 0;
                        position <= following;
                        // Bypass a response arriving on the last sample.
                        buffered <= prefetched || accept;
                        prefetched <= 0;
                        buffer_word <= prefetched ? next_word : word_data;
                        if (format == ADPCM) begin
                            if (wrap) predictor <= saved;
                            else if (following == loop_index) saved <= decoded_pair;
                        end
                        if (at_end && oneshot) begin
                            control[31] <= 0;
                            tail <= 1;
                        end
                    end
                end
            end
        end
    end
endmodule
