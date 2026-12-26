// SPDX-License-Identifier: GPL-3.0-or-later
// Board-independent DS peripherals. Port 0 is ARM9, port 1 ARM7. Each port
// presents at most one aligned word access per bus enable, with byte lanes
// for writes. Read data is sampled before the accepting edge (ce && hit).
module nds_io (
    input  logic clk, reset, ce,
    input  logic [1:0] valid,
    input  logic [1:0][31:0] addr, wdata,
    input  logic [1:0][3:0] wstrb,
    output logic [1:0][31:0] rdata,
    output logic [1:0] hit, irq,

    input  logic [11:0] keys, // active high, KEYINPUT[9:0], X, Y
    input  logic pen_down, lid_closed,
    output logic pixel_valid,
    output logic [7:0] pixel_x, pixel_y,
    output logic [14:0] top_rgb, bottom_rgb
);
    localparam logic [31:0] STAT = 32'h0400_0004, KEYS = 32'h0400_0130,
        EXT = 32'h0400_0134, SYNC = 32'h0400_0180, FIFO = 32'h0400_0184,
        SEND = 32'h0400_0188, RECV = 32'h0410_0000, IME = 32'h0400_0208,
        IE = 32'h0400_0210, FLAGS = 32'h0400_0214;

    logic [1:0] request, write_stat, sync_write, send_word, read_word;
    logic [1:0][1:0] byte_en, control_write;
    logic [1:0][15:0] low_data, dispstat, sync_value, control;
    logic [1:0][31:0] receive;
    logic [1:0][2:0] ipc_events, lcd_events;
    logic [11:0] line_cycle;
    logic [8:0] line;
    logic video_hit;
    logic [31:0] video_data;

    nds_lcd lcd (
        .clk, .reset, .ce, .write_stat, .byte_en, .wdata(low_data),
        .dispstat, .events(lcd_events), .line_cycle, .line
    );
    nds_video video (
        .clk, .reset, .ce, .line_cycle, .line,
        .valid(request[0]), .addr(addr[0]), .wdata(wdata[0]), .wstrb(wstrb[0]),
        .hit(video_hit), .rdata(video_data),
        .pixel_valid, .pixel_x, .pixel_y, .top_rgb, .bottom_rgb
    );
    nds_ipc ipc (
        .clk, .reset, .ce, .sync_write, .send_word, .read_word, .control_write,
        .wdata, .sync_value, .control, .receive, .events(ipc_events)
    );

    logic lid_was_closed;
    always_ff @(posedge clk) begin
        if (reset) lid_was_closed <= 0;
        else if (ce) lid_was_closed <= lid_closed;
    end

    for (genvar i = 0; i < 2; i++) begin : port
        logic master;
        logic [31:0] enable, pending;
        wire [31:0] a = addr[i];
        wire [3:0] strobe = wstrb[i];
        wire reading = strobe == 0;
        wire [31:0] mask = {{8{strobe[3]}}, {8{strobe[2]}}, {8{strobe[1]}}, {8{strobe[0]}}};
        wire [31:0] acknowledge = request[i] && a == FLAGS ? mask & wdata[i] : 0;
        wire unfold = i == 1 && lid_was_closed && !lid_closed;
        wire [31:0] raised = {9'd0, unfold, 3'd0, ipc_events[i], 13'd0, lcd_events[i]};

        assign request[i] = valid[i] && !reset && a[1:0] == 0;
        assign byte_en[i] = strobe[1:0];
        assign low_data[i] = wdata[i][15:0];
        assign write_stat[i] = request[i] && a == STAT;
        assign sync_write[i] = request[i] && a == SYNC && strobe[1];
        assign control_write[i] = request[i] && a == FIFO ? strobe[1:0] : 0;
        assign send_word[i] = request[i] && a == SEND && &strobe;
        assign read_word[i] = request[i] && a == RECV && reading;

        // Both interrupt controllers latch events even while delivery is
        // masked. A new event wins over simultaneous acknowledgement.
        assign irq[i] = master && |(pending & enable);
        always_ff @(posedge clk) begin
            if (reset) begin
                master <= 0;
                enable <= 0;
                pending <= 0;
            end else if (ce) begin
                if (request[i] && a == IME && strobe[0]) master <= wdata[i][0];
                if (request[i] && a == IE) enable <= (enable & ~mask) | (wdata[i] & mask);
                pending <= (pending & ~acknowledge) | raised;
            end
        end

        always_comb begin
            hit[i] = request[i];
            rdata[i] = 0;
            case (a)
                STAT: begin
                    rdata[i] = {7'd0, line, dispstat[i]};
                    hit[i] = request[i] && (reading || |strobe[1:0]);
                end
                KEYS: begin
                    rdata[i] = {22'd0, ~keys[9:0]};
                    hit[i] = request[i] && reading;
                end
                EXT: begin
                    hit[i] = i == 1 && request[i] && reading;
                    if (i == 1)
                        rdata[i] = {8'd0, lid_closed, !pen_down, 4'hf, ~keys[11:10], 16'd0};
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
                    hit[i] = i == 0 && video_hit;
                    if (i == 0) rdata[i] = video_data;
                end
            endcase
        end
    end
endmodule
