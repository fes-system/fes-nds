// SPDX-License-Identifier: GPL-3.0-or-later
// ARM7 system SPI, byte transfers. Cartridge backup SPI is a separate bus.
module nds_aux_spi (
    input logic firmware_present,
    input logic [7:0] firmware_data,
    output logic [17:0] firmware_addr,
    input  logic clk, reset, ce, valid,
    input  logic [31:0] addr,
    input  logic [23:0] wdata,
    input  logic [2:0] wstrb,
    input  logic pen_down,
    input  logic [11:0] touch_x, touch_y,
    input  logic signed [11:0] mic_sample,
    output logic [1:0] backlight, amplifier,
    output logic power_off,
    output logic hit,
    output logic [31:0] rdata,
    output logic irq, pen_irq_n
);
    logic [15:0] control;
    logic [9:0] cycles;
    logic [7:0] response, tx, command;
    logic [2:0] phase;
    logic [15:0] adc_reply;
    // Original DS TSC2046, Table 5 and PENIRQ Output. During conversion
    // X/Y/Z drive the pin low and other channels high. Between conversions
    // PD0 masks the active-low pen sense, even across chip deselect.
    logic pen_disabled, measuring_touch;
    wire converting = control[9:8] == 2 && phase != 0;
    assign pen_irq_n = converting ? !measuring_touch : pen_disabled || !pen_down;
    logic [17:0] flash_addr;
    assign firmware_addr = flash_addr;
    logic [6:0] power;
    logic mic;
    logic [1:0] gain;

    // Original DS PM register 0. A write takes effect at the end of
    // the data byte, never on a cancelled transfer or an index byte.
    assign power_off = power[6];
    assign backlight = power[3:2];
    assign amplifier = power[1:0];

    assign hit = valid && addr == 32'h0400_01c0;
    wire [15:0] config_next = {
        hit && wstrb[1] ? wdata[15:8] & 8'hcb : control[15:8],
        hit && wstrb[0] ? wdata[7:0] & 8'h03 : control[7:0]};
    wire new_device = config_next[9:8] != control[9:8];
    wire start = hit && wstrb[2] && config_next[15] && cycles == 0;
    assign irq = cycles == 1 && control[14] && config_next[15] && !new_device;
    assign rdata = {8'd0, response, control[15:8], |cycles, control[6:0]};

    // GBATEK DS Power Management Device, registers 2 and 3. Input is signed
    // PCM at the lowest analog gain (20x). The four settings select gain
    // ratios of 1, 2, 4 and 8. Saturate before converting to offset binary.
    wire signed [14:0] amplified = $signed({{3{mic_sample[11]}},mic_sample}) <<< gain;
    logic [11:0] sample;
    always_comb begin
        case (tx[6:4])
            1: sample = pen_down ? touch_y : 12'hfff;
            3: sample = pen_down ? 12'h600 : 12'h000;
            4: sample = pen_down ? 12'h900 : 12'hfff;
            5: sample = pen_down ? touch_x : 12'h000;
            6: begin
                // AUX uses a single-ended conversion. Silence is midscale.
                if (!mic || !tx[2]) sample = 12'h800;
                else if (amplified > 15'sd2047) sample = 12'hfff;
                else if (amplified < -15'sd2048) sample = 0;
                else sample = {~amplified[11], amplified[10:0]};
            end
            default: sample = 0;
        endcase
        if (tx[3]) sample[3:0] = 0;
    end

    // Synthetic, read-only user profile. No boot code. Both copies contain
    // "FES", English. Screen points are one-based. The stored second
    // point (255,191) represents LCD (254,190) at 256+14*x, 256+18*y.
    function automatic [7:0] flash_byte(input logic [17:0] offset);
        if (offset == 18'h20) flash_byte = 8'hc0;  // 0x3fe00 / 8
        else if (offset == 18'h21) flash_byte = 8'h7f;
        else if (offset < 18'h3fe00 || offset[7:0] > 8'h73) flash_byte = 8'hff;
        else case (offset[7:0])
            8'h00: flash_byte = 5;
            8'h03, 8'h04, 8'h59, 8'h5b, 8'h5c, 8'h5d, 8'h64: flash_byte = 1;
            8'h06: flash_byte = "F";
            8'h08: flash_byte = "E";
            8'h0a: flash_byte = "S";
            8'h1a: flash_byte = 3;
            8'h5e: flash_byte = 8'he4;
            8'h5f, 8'h61: flash_byte = 8'h0e;
            8'h60: flash_byte = 8'h5c;
            8'h62: flash_byte = 255;
            8'h63: flash_byte = 191;
            8'h70: flash_byte = {7'd0, offset[8]};
            8'h72: flash_byte = 8'hd0; // CRC16 of bytes 00..6f
            8'h73: flash_byte = 8'h2a;
            default: flash_byte = 0;
        endcase
    endfunction

    always_ff @(posedge clk) begin
        if (reset) begin
            control <= 0;
            response <= 0;
            cycles <= 0;
            phase <= 0;
            power <= 7'h0d;
            mic <= 0;
            gain <= 0;
            command <= 0;
            adc_reply <= 0;
            pen_disabled <= 0;
            measuring_touch <= 0;
            flash_addr <= 0;
            tx <= 0;
        end else if (ce) begin
            control <= config_next;
            if (!config_next[15] || new_device) begin
                cycles <= 0;
                phase <= 0;
                adc_reply <= 0;
            end else if (cycles != 0) begin
                cycles <= cycles - 1'b1;
                if (cycles == 1) begin
                    response <= 0;
                    if (phase == 0) command <= tx;
                    if (phase < 5) phase <= phase + 1'b1;
                    case (control[9:8])
                        0: if (phase != 0) begin
                            // Original DS mirrors the four power registers.
                            case (command[1:0])
                                0: if (command[7]) response <= {1'b0, power};
                                   else power <= tx[6:0];
                                1: response <= 0; // good battery
                                2: if (command[7]) response <= {7'd0, mic};
                                   else mic <= tx[0];
                                3: if (command[7]) response <= {6'd0, gain};
                                   else gain <= tx[1:0];
                            endcase
                        end
                        1: if (phase != 0) begin
                            case (command)
                                8'h9f: case (phase)
                                    1: response <= 8'h20;
                                    2: response <= 8'h40;
                                    3: response <= 8'h12;
                                    default: response <= 0;
                                endcase
                                8'h03, 8'h0b: begin
                                    if (phase <= 3) flash_addr <= {flash_addr[9:0], tx};
                                    else if (phase == 5 || command == 8'h03) begin
                                        response <= firmware_present ? firmware_data : flash_byte(flash_addr);
                                        flash_addr <= flash_addr + 1'b1;
                                    end
                                end
                                8'h05: response <= 0; // read-only, ready
                                default: response <= 8'hff;
                            endcase
                        end
                        2: begin
                            // At byte boundaries, conversion finishes after
                            // the high reply byte (8 bits) or low byte (12).
                            // A new command may overlap the previous low byte.
                            if (tx[7]) begin
                                phase <= tx[3] ? 1 : 2;
                                pen_disabled <= tx[0];
                                measuring_touch <= tx[6:4] == 1 || tx[6:4] == 3 ||
                                                   tx[6:4] == 4 || tx[6:4] == 5;
                            end else phase <= phase == 2 ? 1 : 0;
                            response <= adc_reply[15:8];
                            adc_reply <= tx[7] ? {1'b0, sample, 3'd0} :
                                                 {adc_reply[7:0], 8'd0};
                        end
                        default: response <= 8'hff;
                    endcase
                    if (!control[11]) begin
                        phase <= 0;
                        adc_reply <= 0;
                    end
                end
            end
            if (start) begin
                tx <= wdata[23:16];
                cycles <= 10'd64 << config_next[1:0];
            end
        end
    end
endmodule
