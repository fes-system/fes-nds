// SPDX-License-Identifier: GPL-3.0-or-later
// GBATEK, DS Timers, Keypad, Maths and SPI. ce advances one system cycle.
module nds_aux (
    input logic firmware_present,
    input logic [7:0] firmware_data,
    output logic [17:0] firmware_addr,
    input  logic clk, reset, ce, sleep_tick,
    input  logic [1:0] valid,
    input  logic [1:0][31:0] addr, wdata,
    input  logic [1:0][3:0] wstrb,
    input  logic [11:0] keys,
    input  logic pen_down,
    input  logic [11:0] touch_x, touch_y,
    input  logic signed [11:0] mic_sample,
    output logic [1:0] backlight, amplifier,
    output logic power_off,
    output logic pen_irq_n,
    output logic [1:0] hit,
    output logic [1:0][31:0] rdata, events
);
    logic [1:0] request;
    logic math_hit, spi_hit, spi_event;
    logic [31:0] math_data, spi_data;

    nds_aux_math math (
        .clk, .reset, .ce, .valid(request[0]), .addr(addr[0]),
        .wdata(wdata[0]), .wstrb(wstrb[0]), .hit(math_hit), .rdata(math_data)
    );
    nds_aux_spi spi (
        .firmware_present, .firmware_data, .firmware_addr,
        .clk, .reset, .ce, .valid(request[1]), .addr(addr[1]),
        .wdata(wdata[1][23:0]), .wstrb(wstrb[1][2:0]), .pen_down, .touch_x, .touch_y,
        .mic_sample, .backlight, .amplifier, .power_off, .pen_irq_n, .hit(spi_hit), .rdata(spi_data), .irq(spi_event)
    );

    for (genvar cpu = 0; cpu < 2; cpu++) begin : port
        wire [31:0] a = addr[cpu], data = wdata[cpu];
        wire [3:0] strobe = wstrb[cpu];
        assign request[cpu] = valid[cpu] && !reset && a[1:0] == 0;
        wire timer_hit = request[cpu] && a[31:4] == 28'h0400010;
        wire key_hit = request[cpu] && a == 32'h0400_0130 &&
                       (strobe == 0 || |strobe[3:2]);

        // During sleep only ARM7 samples the keypad. A held MMIO
        // request cannot reprogram KEYCNT until the bus resumes.
        wire key_tick = ce || (cpu == 1 && sleep_tick);
        logic [15:0] keycnt, next_keycnt;
        logic matched;
        always_comb begin
            next_keycnt = keycnt;
            if (ce && key_hit && strobe[2]) next_keycnt[7:0] = data[23:16];
            if (ce && key_hit && strobe[3]) next_keycnt[15:8] = data[31:24] & 8'hc3;
        end
        wire [11:0] selected = {2'd0, next_keycnt[9:0]};
        wire match_now = next_keycnt[14] && (|selected) &&
            (next_keycnt[15] ? (keys & selected) == selected : |(keys & selected));
        always_ff @(posedge clk) begin
            if (reset) begin
                keycnt <= 0;
                matched <= 0;
            end else if (key_tick) begin
                keycnt <= next_keycnt;
                matched <= match_now;
            end
        end

        logic [127:0] timer_value;
        logic [3:0] timer_irq, overflow, prescaled, at_max, tick;
        logic [3:1] cascade;
        // A carry propagates on the same edge even when the previous
        // timer's IRQ is disabled.
        always_comb begin
            overflow = prescaled & at_max;
            tick = prescaled;
            for (int i = 1; i < 4; i++) begin
                if (cascade[i]) tick[i] = overflow[i-1];
                overflow[i] = tick[i] && at_max[i];
            end
        end
        for (genvar i = 0; i < 4; i++) begin : timer
            logic [15:0] count, reload;
            logic [7:0] control;
            logic [9:0] phase;
            logic pulse;
            always_comb begin
                case (control[1:0])
                    2'd0: pulse = 1;
                    2'd1: pulse = &phase[5:0];
                    2'd2: pulse = &phase[7:0];
                    2'd3: pulse = &phase;
                endcase
            end
            assign prescaled[i] = control[7] && pulse;
            if (i != 0) begin : carry
                assign cascade[i] = control[7] && control[2];
            end
            assign at_max[i] = &count;
            assign timer_irq[i] = overflow[i] && control[6];
            assign timer_value[i*32 +: 32] = {8'd0, control, count};
            wire wr = timer_hit && a[3:2] == i;
            wire [15:0] next_reload = {
                wr && strobe[1] ? data[15:8] : reload[15:8],
                wr && strobe[0] ? data[7:0] : reload[7:0]};
            wire [7:0] next_control = wr && strobe[2] ?
                data[23:16] & (i == 0 ? 8'hc3 : 8'hc7) : control;
            always_ff @(posedge clk) begin
                if (reset) begin
                    count <= 0;
                    reload <= 0;
                    control <= 0;
                    phase <= 0;
                end else if (ce) begin
                    reload <= next_reload;
                    control <= next_control;
                    if (!control[7] || next_control[2:0] != control[2:0])
                        phase <= 0;
                    else
                        phase <= phase + 1'b1;
                    // A joint reload/start write immediately loads both bytes.
                    if ((!control[7] && next_control[7]) || overflow[i])
                        count <= next_reload;
                    else if (tick[i])
                        count <= count + 1'b1;
                end
            end
        end

        always_comb begin
            hit[cpu] = cpu == 0 ? math_hit : spi_hit;
            rdata[cpu] = cpu == 0 ? math_data : spi_data;
            if (timer_hit) begin
                hit[cpu] = 1;
                rdata[cpu] = timer_value[a[3:2]*32 +: 32];
            end else if (key_hit) begin
                hit[cpu] = 1;
                rdata[cpu] = {keycnt, 6'd0, ~keys[9:0]};
            end
            events[cpu] = 0;
            events[cpu][12] = key_tick && !reset && match_now && !matched;
            if (ce && !reset) begin
                events[cpu][6:3] = timer_irq;
                events[cpu][23] = cpu == 1 && spi_event;
            end
        end
    end
endmodule
