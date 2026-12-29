// SPDX-License-Identifier: GPL-3.0-or-later
// Board-independent DS peripherals. Port 0 is ARM9, port 1 ARM7. Each port
// presents at most one aligned word access per bus enable, with byte lanes
// for writes. Read data is sampled before the accepting edge (ce && hit && !stall).
module nds_io (
    output logic [1:0][9:0] diag_if,
    output logic gx_hold, gx_valid, gx_write,
    output logic [14:0] gx_addr,
    output logic [255:0] gx_wdata,
    input  logic gx_ready,
    input  logic [255:0] gx_rdata,
    input logic firmware_present,
    input logic [7:0] firmware_data,
    output logic [17:0] firmware_addr,
    input  logic clk, reset, ce, sleep_tick,
    output logic resume_request, power_off,
    output logic [1:0] amplifier,
    input  logic [1:0] valid, swap_read,
    input  logic [1:0][31:0] addr, wdata,
    input  logic [1:0][3:0] wstrb,
    output logic [1:0][31:0] rdata,
    output logic [31:0] vram9_data,
    output logic vram9_reply,
    output logic [1:0] hit, stall, irq, wake,
    input  logic [1:0][31:0] external_events,
    output logic [1:0] wramcnt,
    output logic vblank_start, hblank_start, gx_request,
    output logic display_req, display_first, line_start,
    input  logic [11:0] touch_x, touch_y,
    input  logic signed [11:0] mic_sample,

    input  logic [11:0] keys, // active high, KEYINPUT[9:0], X, Y
    input  logic pen_down, lid_closed, rtc_pin_low,
    output logic pixel_valid,
    output logic [7:0] pixel_x, pixel_y,
    output logic [14:0] top_rgb, bottom_rgb
);
    localparam logic [31:0] STAT = 32'h0400_0004,
        EXT = 32'h0400_0134, SYNC = 32'h0400_0180, FIFO = 32'h0400_0184,
        SEND = 32'h0400_0188, RECV = 32'h0410_0000, IME = 32'h0400_0208,
        IE = 32'h0400_0210, FLAGS = 32'h0400_0214;

    logic [1:0] request, write_stat, sync_write, send_word, read_word;
    logic [1:0][1:0] control_write;
    logic [1:0][15:0] dispstat, sync_value, control;
    logic [1:0][24:0] lcd_data;
    logic [1:0][31:0] receive;
    logic [1:0][2:0] ipc_events, lcd_events;
    logic [11:0] line_cycle;
    logic [8:0] line /* verilator public_flat_rd */;
    logic gx_irq, video_hit, video_ready, video_owner, video_locked, round_robin;
    logic pen_irq_n;
    logic [1:0] backlight;
    logic [14:0] panel_top, panel_bottom;
    logic [1:0] video_req, aux_hit;
    logic [1:0][31:0] aux_data, aux_events;
    logic [1:0][31:0] video_data;

    nds_lcd lcd (
        .clk, .reset, .ce, .write_stat, .byte_en(wstrb), .wdata(lcd_data),
        .dispstat, .events(lcd_events), .line_cycle, .line
    );
    assign hblank_start = line < 192 && line_cycle == 1605;
    assign line_start = line_cycle == 2129 && (line == 262 || line < 191);
    assign vblank_start = line == 191 && line_cycle == 2129;

    nds_aux aux (
        .firmware_present, .firmware_data, .firmware_addr,
        .clk, .reset, .ce, .sleep_tick, .valid(request), .addr, .wdata, .wstrb,
        .keys, .pen_down, .pen_irq_n, .touch_x, .touch_y, .mic_sample,
        .backlight, .amplifier, .power_off, .hit(aux_hit), .rdata(aux_data), .events(aux_events)
    );

    // A video RAM read owns the port for its address and data cycles.
    // Other peripherals continue to accept both CPUs in parallel.
    assign video_req[0] = request[0] && (addr[0][31:24] == 5 || addr[0][31:24] == 6 ||
        addr[0][31:24] == 7 || addr[0][31:8] == 24'h040010 ||
        (addr[0][31:8] == 24'h040000 && addr[0] != STAT && addr[0][7:0] < 8'h70) ||
        addr[0][31:4] == 28'h0400024 || addr[0] == 32'h04000304 ||
        (addr[0] >= 32'h04000320 && addr[0] <= 32'h040006a0));
    assign video_req[1] = request[1] && (addr[1][31:24] == 6 || addr[1] == 32'h04000240);
    wire chosen = video_locked ? video_owner :
                  (video_req[1] && (!video_req[0] || round_robin));
    always_ff @(posedge clk) begin
        if (reset) begin
            video_locked <= 0;
            video_owner <= 0;
            round_robin <= 0;
            wramcnt <= 3;
        end else if (ce && |video_req) begin
            video_locked <= video_hit && (!video_ready || swap_read[chosen]);
            video_owner <= chosen;
            if (video_ready || !video_hit) round_robin <= !chosen;
            if (!chosen && addr[0] == 32'h04000244 && wstrb[0][3])
                wramcnt <= wdata[0][25:24];
        end
    end
    nds_video video (
        .gx_hold, .gx_valid, .gx_write, .gx_addr, .gx_wdata, .gx_ready, .gx_rdata,
        .clk, .reset, .ce, .line_cycle, .line,
        .valid(|video_req), .arm7(chosen), .addr(addr[0]), .addr7(addr[1]),
        .wdata(wdata[chosen]), .wstrb(wstrb[chosen]),
        .gx_irq, .gx_request, .display_req, .display_first, .hit(video_hit), .ready(video_ready),
        .rdata(video_data[0]), .rdata7(video_data[1]), .vram9_data, .vram9_reply,
        .pixel_valid, .pixel_x, .pixel_y, .top_rgb(panel_top), .bottom_rgb(panel_bottom)
    );
    // Model an unlit panel as black. PM bits select physical panels
    // after POWCNT1 swap, leaving scan timing and VRAM capture alone.
    assign top_rgb = backlight[1] && !power_off ? panel_top : 15'd0;
    assign bottom_rgb = backlight[0] && !power_off ? panel_bottom : 15'd0;

    nds_ipc ipc (
        .clk, .reset, .ce, .sync_write, .send_word, .read_word, .control_write,
        .wdata, .sync_value, .control, .receive, .events(ipc_events)
    );

    // ARM7 RCNT shares an aligned word with the read-only extended keys.
    // The RTC drives SI in GPIO input mode. Read the actual level even
    // with edge interrupts masked. Switching direction keeps the latch.
    logic [15:0] rcnt;
    wire si = rcnt[15:14] == 2'b10 && !rcnt[6] ? !rtc_pin_low : rcnt[2];
    always_ff @(posedge clk) begin
        if (reset) rcnt <= 0;
        else if (ce && request[1] && addr[1] == EXT) begin
            if (wstrb[1][0]) rcnt[7:0] <= wdata[1][7:0];
            if (wstrb[1][1]) rcnt[15:8] <= wdata[1][15:8] & 8'hc1;
        end
    end

    logic lid_was_closed;
    always_ff @(posedge clk) begin
        if (reset) lid_was_closed <= 0;
        else if (ce || sleep_tick) lid_was_closed <= lid_closed;
    end

    for (genvar i = 0; i < 2; i++) begin : port
        logic master;
        logic [31:0] enable, pending;
        assign diag_if[i] = {master,irq[i],enable[24],pending[24],enable[18:16],pending[18:16]};
        wire [31:0] a = addr[i];
        wire [3:0] strobe = wstrb[i];
        wire reading = strobe == 0;
        wire [31:0] mask = {{8{strobe[3]}}, {8{strobe[2]}}, {8{strobe[1]}}, {8{strobe[0]}}};
        wire [31:0] acknowledge = request[i] && a == FLAGS ? mask & wdata[i] : 0;
        wire unfold = i == 1 && lid_was_closed && !lid_closed;
        wire [31:0] raised = aux_events[i] | external_events[i] |
                             {9'd0, unfold, (i == 0 && gx_irq), 2'd0, ipc_events[i], 13'd0, lcd_events[i]};

        assign request[i] = valid[i] && !reset && a[1:0] == 0;
        assign lcd_data[i] = wdata[i][24:0];
        assign write_stat[i] = request[i] && a == STAT;
        assign sync_write[i] = request[i] && a == SYNC && strobe[1];
        assign control_write[i] = request[i] && a == FIFO ? strobe[1:0] : 0;
        assign send_word[i] = request[i] && a == SEND && &strobe;
        assign read_word[i] = request[i] && a == RECV && reading;

        // Both interrupt controllers latch events even while delivery is
        // masked. A new event wins over simultaneous acknowledgement.
        // Include an edge coincident with the sleep write. IME only
        // controls IRQ delivery. The RTC event is already gated by RCNT.
        if (i == 1) begin : g_sleep
            assign resume_request = (enable[22] && (pending[22] || unfold)) ||
                              (enable[12] && (pending[12] || aux_events[i][12])) ||
                              (enable[7] && (pending[7] || external_events[i][7]));
        end
        assign wake[i] = |(pending & enable);
        assign irq[i] = master && wake[i];
        always_ff @(posedge clk) begin
            if (reset) begin
                master <= 0;
                enable <= 0;
                pending <= 0;
            end else if (ce) begin
                if (request[i] && a == IME && strobe[0]) master <= wdata[i][0];
                if (request[i] && a == IE) enable <= (enable & ~mask) | (wdata[i] & mask);
                pending <= (pending & ~acknowledge) | raised;
            end else if (sleep_tick && i == 1) begin
                // Only asynchronous wake sources continue. Bus writes are frozen.
                if (unfold) pending[22] <= 1;
                if (aux_events[i][12]) pending[12] <= 1;
                if (external_events[i][7]) pending[7] <= 1;
            end
        end

        // Video only deasserts ready for a memory read or a full GX
        // command port. Both always hit for an aligned video request.
        assign stall[i] = video_req[i] && (chosen != i || !video_ready);
        always_comb begin
            hit[i] = request[i];
            rdata[i] = 0;
            case (a)
                STAT: begin
                    rdata[i] = {7'd0, line, dispstat[i]};
                    hit[i] = request[i] && (reading || |strobe[1:0] || &strobe[3:2]);
                end
                EXT: begin
                    hit[i] = i == 1 && request[i] && (reading || |strobe[1:0]);
                    if (i == 1)
                        rdata[i] = {8'd0, lid_closed, pen_irq_n, 4'hf, ~keys[11:10],
                                    rcnt[15:3], si, rcnt[1:0]};
                end
                SYNC, FIFO: begin
                    rdata[i] = {16'd0, a == SYNC ? sync_value[i] : control[i]};
                    hit[i] = request[i] && (reading || |strobe[1:0]);
                end
                SEND: hit[i] = send_word[i];
                RECV: begin
                    hit[i] = read_word[i];
                    rdata[i] = receive[i];
                end
                IME: rdata[i] = {31'd0, master};
                IE: rdata[i] = enable;
                FLAGS: rdata[i] = pending;
                default: begin
                    // Both ARM7 video ranges always hit. Arbitration gates
                    // acceptance via stall, independently of the read mux.
                    hit[i] = aux_hit[i] || (i == 1 ? video_req[i] : !chosen && video_hit);
                    rdata[i] = aux_hit[i] ? aux_data[i] : video_data[i];
                    if (i == 0 && a == 32'h04000244) rdata[i][31:24] = {6'd0, wramcnt};
                    if (i == 1 && a == 32'h04000240) rdata[i][15:8] = {6'd0, wramcnt};
                end
            endcase
        end
    end
endmodule
