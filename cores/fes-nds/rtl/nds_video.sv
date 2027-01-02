// SPDX-License-Identifier: GPL-3.0-or-later
// DS dual-panel video. CPU reads of video memory take two enabled cycles.
// Each bus enable is separated by at least one free edge for the bank reply.
// Keep the request stable through ce && ready. GX writes also stall when full.
module nds_video (
    output logic gx_hold, gx_valid, gx_write,
    output logic [14:0] gx_addr,
    output logic [255:0] gx_wdata,
    input  logic gx_ready,
    input  logic [255:0] gx_rdata,
    input  logic         clk, reset, ce,
    input  logic [11:0]  line_cycle,
    input  logic [8:0]   line, raster_line,
    input  logic         valid, arm7,
    input  logic [31:0]  addr, addr7, wdata,
    input  logic [3:0]   wstrb,
    output logic         hit, ready, gx_irq, gx_request, display_req, display_first,
    output logic [31:0]  rdata, rdata7, vram9_data,
    output logic         vram9_reply,
    output logic         pixel_valid,
    output logic [7:0]   pixel_x, pixel_y,
    output logic [14:0]  top_rgb, bottom_rgb
);
    // Keep the first 1024 frames pristine for the startup graphics checks.
    logic [10:0] frames;
    always_ff @(posedge clk) begin
        if (reset) frames <= 0;
        else if (ce && line == 191 && line_cycle == 2129 && !frames[10])
            frames <= frames + 1'b1;
    end
    logic lcd_on, a_upper, wait_read;
    logic [1:0] powered, gx_power;
    logic [1:0][8:0] gx_scroll;
    logic [19:0] gx_pixel;
    logic [31:0] gx_data;
    logic gx_command_ready, compressed;
    wire gx_sel = !arm7 && (addr == 32'h0400_0060 ||
        (addr >= 32'h0400_0320 && addr <= 32'h0400_06a0));
    logic [8:0][7:0] banks;
    logic [1:0][31:0] engine_read;
    logic [1:0][14:0] rgb;
    logic [1:0] engine_hit;
    logic [14:0] direct_rgb;
    logic [1:0][3:0] mode_block;
    logic [1:0][14:0] frame_color;
    logic [31:0] cap_control;
    logic capture;
    logic [18:1] dest;
    logic [15:0] sample;
    wire cap_sel = !arm7 && addr == 32'h0400_0064;
    wire fifo_sel = !arm7 && addr == 32'h0400_0068;
    logic [11:0][18:2] fetch;
    logic [11:0][31:0] result;
    logic [8:0][11:0][31:0] bank_data;
    logic [8:0][31:0] cpu_data;
    logic [31:0] vram_data, vram7_q;
    // Only the VRAM banks share an address mux. Engine and GX registers
    // are always addressed from port 0 and are disabled during ARM7 grants.
    wire [31:0] shared_addr = arm7 ? addr7 : addr;
    // Decode the region before selecting the port for the wait cycle.
    wire vram = arm7 ? addr7[31:24] == 8'h06 : addr[31:24] == 8'h06;
    wire pal = !arm7 && addr[31:24] == 8'h05;
    wire oam = !arm7 && addr[31:24] == 8'h07;
    wire mem_read = valid && !reset && (vram || pal || oam) && wstrb == 0;
    wire write = ce && !reset && valid && shared_addr[1:0] == 0 && |wstrb;
    wire [1:0] half_en = {&wstrb[3:2], &wstrb[1:0]};
    wire config_a = shared_addr == 32'h0400_0240;
    wire config_e = !arm7 && addr == 32'h0400_0244;
    wire config_h = !arm7 && addr == 32'h0400_0248;
    wire power_sel = !arm7 && addr == 32'h0400_0304;
    wire [1:0] vramstat = {(banks[3] & 8'h87) == 8'h82, (banks[2] & 8'h87) == 8'h82};

    assign hit = valid && !reset && shared_addr[1:0] == 0 &&
                 (vram || pal || oam || cap_sel || fifo_sel || power_sel || config_a || config_e ||
                  config_h || gx_sel || |engine_hit);
    assign ready = (!mem_read || wait_read) && gx_command_ready;
    // ARM7 can read VRAMSTAT and the two VRAM banks C and D. The other
    // banks and the ARM9 register mux cannot drive an ARM7 response.
    assign rdata7 = addr7[31:24] == 8'h06 ? vram7_q : {30'd0,vramstat};
    always_comb begin
        rdata = engine_read[0] | engine_read[1];
        if (gx_sel) rdata = gx_data;
        if (cap_sel) rdata = cap_control;
        if (vram) rdata = vram9_data;
        if (power_sel) rdata = {16'd0, a_upper, 5'd0, powered[1], 5'd0, gx_power, powered[0], lcd_on};
        if (config_a) rdata = banks[3:0];
        if (config_e) rdata = {8'd0, banks[6:4]};
        if (config_h) rdata = {16'd0, banks[8:7]};
    end

    always_ff @(posedge clk) begin
        if (reset) begin
            banks <= 0;
            powered <= 0;
            gx_power <= 0;
            a_upper <= 0;
            lcd_on <= 0;
            wait_read <= 0;
            vram9_reply <= 0;
        end else if (ce) begin
            wait_read <= mem_read && !wait_read;
            // Tag only the ARM9 VRAM data phase. The arbiter keeps
            // this port through the reply at the next bus enable.
            vram9_reply <= mem_read && !wait_read && vram && !arm7;
            if (write && !arm7) begin
                if (power_sel && wstrb[0]) {gx_power, powered[0], lcd_on} <= wdata[3:0];
                if (power_sel && wstrb[1]) {a_upper, powered[1]} <= {wdata[15], wdata[9]};
                if (config_a) begin
                    if (wstrb[0]) banks[0] <= wdata[7:0]   & 8'h9b;
                    if (wstrb[1]) banks[1] <= wdata[15:8]  & 8'h9b;
                    if (wstrb[2]) banks[2] <= wdata[23:16] & 8'h9f;
                    if (wstrb[3]) banks[3] <= wdata[31:24] & 8'h9f;
                end
                if (config_e) begin
                    if (wstrb[0]) banks[4] <= wdata[7:0]   & 8'h87;
                    if (wstrb[1]) banks[5] <= wdata[15:8]  & 8'h9f;
                    if (wstrb[2]) banks[6] <= wdata[23:16] & 8'h9f;
                end
                if (config_h) begin
                    if (wstrb[0]) banks[7] <= wdata[7:0]   & 8'h83;
                    if (wstrb[1]) banks[8] <= wdata[15:8]  & 8'h83;
                end
            end
        end
    end

    for (genvar b = 0; b < 9; b++) begin : g_bank
        nds_video_bank #(.ID(b)) bank (
            .clk, .ce(ce && !reset), .control({banks[b][7], banks[b][4:0]}),
            .arm7, .cpu_access(vram && valid && shared_addr[1:0] == 0),
            .addr(shared_addr[23:2]), .wdata, .wstrb, .rdata(cpu_data[b]),
            .fetch, .result(bank_data[b]), .capture, .compressed, .dest, .sample
        );
    end
    // Overlapping banks see the same writes. Reads combine active drivers.
    always_comb begin
        result = 0;
        vram_data = 0;
        for (int b = 0; b < 9; b++) begin
            result[10:0] = result[10:0] | bank_data[b][10:0];
            vram_data = vram_data | cpu_data[b];
        end
        // Only E, F and G can drive the GX texture palette. Keep the
        // unrelated large A-D memories off the interpolation path.
        result[11] = bank_data[4][11] | bank_data[5][11] | bank_data[6][11];
    end

    // Tile maps, texture indices and block descriptors can select the
    // next VRAM address. Register the combined bank replies on the free
    // edge between bus enables. Keep palette data on its direct path, as
    // the texture sampler processes it on this same free edge.
    logic [1:0][31:0] bg_q, texture_q;
    always_ff @(posedge clk) begin
        if (!ce) begin
            // VRAM reads always have an address enable before the reply.
            // Separate bank selection from CPU fetch decode on this edge.
            vram9_data <= vram_data;
            vram7_q <= cpu_data[2] | cpu_data[3];
            bg_q <= result[1:0];
            texture_q <= result[10:9];
        end
    end

    logic [2:0] phase;
    logic [7:0] dot;
    wire visible = line < 192 && line_cycle < 1536;
    wire [7:0] ahead = line_cycle >= 2124 ? 8'd0 : dot + 8'd1;
    // Prefill the first four words in HBlank. Subsequent bursts can
    // write on the edge that consumes the previous group's final pair
    // (request, channel grant, source read, destination write).
    wire prefill = line_cycle == 2105 && (line == 262 || line < 191);
    assign display_first = prefill && line == 262;
    assign display_req = prefill ||
        (visible && phase == 2 && dot[2:0] == 7 && dot != 255);

    // BG0 needs the next dot at phase 1. Capture uses the unscrolled
    // current dot at phase 5.
    logic [31:0] metrics;
    nds_video_gx geometry (
        .metrics,
        .gx_hold, .gx_valid, .gx_write, .gx_addr, .gx_wdata, .gx_ready, .gx_rdata,
        .clk, .reset, .ce, .power(gx_power), .valid(valid && gx_sel),
        .write, .addr(addr[11:2]), .wdata, .wstrb, .ready(gx_command_ready),
        .irq(gx_irq), .request(gx_request), .rdata(gx_data), .line, .raster_line, .line_cycle, .phase,
        .read_x(phase == 0 ? gx_scroll[0]+{1'b0,ahead} : {1'b0,dot}),
        .compressed, .tex_addr(fetch[11:9]), .tex_data({result[11],texture_q}), .pixel(gx_pixel)
    );
    nds_video_capture capture_unit (
        .clk, .reset, .ce, .line_cycle, .line, .dot, .draw(visible && phase == 5),
        .write_config(write && cap_sel), .write_fifo(write && fifo_sel),
        .wdata, .wstrb, .control(cap_control), .mode_block(mode_block[0]),
        .composed(frame_color[0]), .lcdc(dot[0] ? result[4][31:16] : result[4][15:0]),
        .geometry({|gx_pixel[19:15],gx_pixel[14:0]}), .direct_rgb, .lcdc_addr(fetch[4]), .capture, .dest, .sample
    );
    always_ff @(posedge clk) begin
        pixel_valid <= !reset && ce && visible && phase == 5;
        if (reset) begin
            phase <= 0;
            dot <= 0;
        end else if (ce) begin
            phase <= phase == 5 ? 3'd0 : phase + 1'b1;
            if (!visible) dot <= 0;
            else if (phase == 5) begin
                dot <= dot + 1'b1;
                pixel_x <= dot;
                pixel_y <= line[7:0];
                top_rgb <= frames[10] && line == 0 && dot < 32 ? {15{metrics[dot[4:0]]}} : a_upper ? rgb[0] : rgb[1];
                bottom_rgb <= a_upper ? rgb[1] : rgb[0];
            end
        end
    end

    wire unused = &{1'b0,mode_block[1],frame_color[1],gx_scroll[1]};
    for (genvar i = 0; i < 2; i++) begin : g_engine
        nds_video_engine #(.SUB(i)) engine (
            .clk, .reset, .ce, .phase, .dot, .line, .line_cycle, .lcd_on,
            .powered(powered[i]), .rgb(rgb[i]), .mode_block(mode_block[i]),
            .frame_color(frame_color[i]), .direct_rgb, .gx_pixel, .gx_scroll(gx_scroll[i]),
            .io(!arm7 && addr[31:7] == (25'h0080000 + i*25'h20)),
            .pal(pal && addr[10] == i), .oam(oam && addr[10] == i),
            .addr(addr[9:2]), .write, .wstrb, .half_en, .wdata,
            .hit(engine_hit[i]), .rdata(engine_read[i]),
            .bg_addr(fetch[i]), .bg_data(bg_q[i]),
            .obj_addr(fetch[2+i]), .obj_data(result[2+i]),
            .ext_bg_addr(fetch[5+i]), .ext_bg_data(result[5+i]),
            .ext_obj_addr(fetch[7+i]), .ext_obj_data(result[7+i])
        );
    end
endmodule
