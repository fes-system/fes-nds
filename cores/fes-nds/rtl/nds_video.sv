// SPDX-License-Identifier: GPL-3.0-or-later
// ARM9 mode 0, 4bpp text BG0 on both LCDs. See GBATEK, DS Video,
// DS Memory Control - VRAM, DS Power Control and LCD VRAM BG Screen Data.
module nds_video (
    input  logic         clk, reset, ce,
    input  logic [11:0]  line_cycle,
    input  logic [8:0]   line,
    input  logic         valid,
    input  logic [31:0]  addr, wdata,
    input  logic [3:0]   wstrb,
    output logic         hit,
    output logic [31:0]  rdata,
    output logic         pixel_valid,
    output logic [7:0]   pixel_x, pixel_y,
    output logic [14:0]  top_rgb, bottom_rgb
);
    logic [31:0] word_addr, mask;
    logic [1:0] mapped, powered, engine_hit;
    logic [1:0][31:0] engine_read;
    logic [1:0][14:0] rgb;
    logic lcd_on, a_upper, power_sel, bank_sel, write, wide;

    assign word_addr = addr & 32'hffff_fffc;
    assign mask = {{8{wstrb[3]}}, {8{wstrb[2]}}, {8{wstrb[1]}}, {8{wstrb[0]}}};
    assign power_sel = word_addr == 32'h0400_0304 && (wstrb == 0 || |wstrb[1:0]);
    assign bank_sel = word_addr == 32'h0400_0240 && (wstrb[0] || wstrb[2]);
    assign hit = valid && (power_sel || bank_sel || |engine_hit);
    assign rdata = power_sel ? {16'd0, a_upper, 5'd0, powered[1], 7'd0,
                                powered[0], lcd_on} : engine_read[0] | engine_read[1];
    assign write = ce && !reset && valid && |wstrb;
    assign wide = wstrb == 4'h3 || wstrb == 4'hc || wstrb == 4'hf;

    always_ff @(posedge clk) begin
        if (reset) begin
            mapped <= '0;
            powered <= '0;
            a_upper <= 0;
            lcd_on <= 0;
        end else if (write) begin
            if (bank_sel && wstrb[0]) mapped[0] <= (wdata[7:0] & 8'h9b) == 8'h81;
            if (bank_sel && wstrb[2]) mapped[1] <= (wdata[23:16] & 8'h87) == 8'h84;
            if (power_sel && wstrb[0]) {powered[0], lcd_on} <= wdata[1:0];
            if (power_sel && wstrb[1]) {a_upper, powered[1]} <= {wdata[15], wdata[9]};
        end
    end

    // Six bus cycles per dot. Restart in blanking so no divider is needed.
    logic [2:0] phase;
    logic [7:0] dot;
    logic visible;
    assign visible = line < 192 && line_cycle < 1536;
    always_ff @(posedge clk) begin
        pixel_valid <= !reset && ce && visible && phase == 5;
        if (reset || (ce && !visible)) begin
            phase <= 0;
            dot <= 0;
        end else if (ce) begin
            phase <= phase == 5 ? 3'd0 : phase + 1'b1;
            if (phase == 5) begin
                dot <= dot + 1'b1;
                pixel_x <= dot;
                pixel_y <= line[7:0];
                top_rgb <= a_upper ? rgb[0] : rgb[1];
                bottom_rgb <= a_upper ? rgb[1] : rgb[0];
            end
        end
    end

    for (genvar i = 0; i < 2; i++) begin : g_engine
        localparam logic [31:0] IO = i == 0 ? 32'h0400_0000 : 32'h0400_1000;
        localparam logic [31:0] BG = i == 0 ? 32'h0600_0000 : 32'h0620_0000;
        localparam logic [31:0] PAL = i == 0 ? 32'h0500_0000 : 32'h0500_0400;
        localparam logic [31:0] DISPLAY_MASK = i == 0 ? 32'hffff_ffff : 32'hc0b1_fff7;
        logic [31:0] display;
        logic [15:0] bg0;
        logic [7:0] hofs, vofs;
        logic disp_sel, bg_sel, scroll_sel, vram_sel, pal_sel;
        assign disp_sel = word_addr == IO;
        assign bg_sel = word_addr == IO + 8 && (wstrb == 0 || |wstrb[1:0]);
        assign scroll_sel = word_addr == IO + 16 && |wstrb;
        assign vram_sel = mapped[i] && (word_addr & 32'hfffe_0000) == BG;
        assign pal_sel = powered[i] && (word_addr & 32'hffff_fe00) == PAL;
        assign engine_hit[i] = disp_sel || bg_sel || scroll_sel || (wide && (vram_sel || pal_sel));
        assign engine_read[i] = disp_sel ? display : bg_sel ? {16'd0, bg0} : 32'd0;

        always_ff @(posedge clk) begin
            if (reset) begin
                display <= 0;
                bg0 <= 0;
                hofs <= 0;
                vofs <= 0;
            end else if (write) begin
                if (disp_sel) display <= (display & ~mask) | (wdata & mask & DISPLAY_MASK);
                if (powered[i] && bg_sel)
                    bg0 <= (bg0 & ~mask[15:0]) | (wdata[15:0] & mask[15:0]);
                // A 32x32 map wraps at 256 pixels.
                if (powered[i] && scroll_sel && wstrb[0]) hofs <= wdata[7:0];
                if (powered[i] && scroll_sel && wstrb[2]) vofs <= wdata[23:16];
            end
        end

        // One 128 KiB bank, one synchronous read port shared by map and
        // character fetches. Software initializes VRAM and palette contents.
        logic [31:0] vram [0:32767];
        logic [29:0] palette [0:127];
        logic [31:0] data;
        logic [29:0] colors;
        logic [7:0] x, y, index;
        logic [3:0] map_x, bank, color;
        logic [2:0] row, nibble;
        logic [15:0] entry;
        logic [14:0] map_addr, tile_addr;
        logic [17:0] tile_base, tile;
        logic blank, show_bg;

        assign x = dot + hofs;
        assign y = line[7:0] + vofs;
        assign map_addr = {i == 0 && display[27], bg0[12:8], y[7:3], x[7:4]};
        assign entry = map_x[3] ? data[31:16] : data[15:0];
        // Word offsets. Engine A adds DISPCNT's 64 KiB base offsets.
        assign tile_base = {1'b0, i == 0 ? display[26:24] : 3'd0, 14'd0}
                         + {2'd0, bg0[5:2], 12'd0};
        assign tile = tile_base + {5'd0, entry[9:0], row ^ {3{entry[11]}}};
        assign color = data[{nibble, 2'b00} +: 4];
        assign rgb[i] = blank ? 15'h7fff : index[0] ? colors[29:15] : colors[14:0];

        always_ff @(posedge clk) begin
            if (write && wide && vram_sel) begin
                if (wstrb[0]) vram[addr[16:2]][15:0] <= wdata[15:0];
                if (wstrb[2]) vram[addr[16:2]][31:16] <= wdata[31:16];
            end
            if (write && wide && pal_sel) begin
                if (wstrb[0]) palette[addr[8:2]][14:0] <= wdata[14:0];
                if (wstrb[2]) palette[addr[8:2]][29:15] <= wdata[30:16];
            end
            if (ce && visible && (phase == 0 || phase == 2))
                data <= vram[phase == 0 ? map_addr : tile_addr];
            if (ce && visible && phase == 4)
                colors <= palette[index[7:1]];
        end

        always_ff @(posedge clk) begin
            if (ce && visible) begin
                case (phase)
                    0: begin
                        map_x <= x[3:0];
                        row <= y[2:0];
                        blank <= !lcd_on || !powered[i] || display[7] || display[17:16] != 1;
                        show_bg <= mapped[i] && display[8] && display[2:0] == 0 &&
                                   (i == 1 || (!display[3] && display[29:28] == 0)) &&
                                   bg0[15:14] == 0 && !bg0[7];
                    end
                    1: begin
                        tile_addr <= tile[14:0];
                        if (tile[17:15] != 0) show_bg <= 0;
                        bank <= entry[15:12];
                        nibble <= map_x[2:0] ^ {3{entry[10]}};
                    end
                    // Color zero selects the backdrop regardless of tile bank.
                    3: index <= show_bg && color != 0 ? {bank, color} : 8'd0;
                    default: ;
                endcase
            end
        end
    end
endmodule
