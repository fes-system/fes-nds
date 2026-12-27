// SPDX-License-Identifier: GPL-3.0-or-later
// GBATEK DS Video and LCD I/O. Both engines have independent register,
// palette, OAM and line state. SUB removes the Engine A-only controls.
module nds_video_engine #(
    parameter bit SUB = 0
) (
    input  logic clk, reset, ce,
    input  logic [2:0] phase,
    input  logic [7:0] dot,
    input  logic [8:0] line,
    input  logic [11:0] line_cycle,
    input  logic lcd_on, powered,
    output logic [14:0] rgb,
    output logic [3:0] mode_block,
    output logic [14:0] frame_color,
    input  logic [14:0] direct_rgb,
    input  logic [19:0] gx_pixel,
    output logic [8:0] gx_scroll,
    input  logic io, pal, oam,
    input  logic [9:2] addr,
    input  logic write,
    input  logic [3:0] wstrb,
    input  logic [1:0] half_en,
    input  logic [31:0] wdata,
    output logic hit,
    output logic [31:0] rdata,
    output logic [18:2] bg_addr, obj_addr, ext_bg_addr, ext_obj_addr,
    input  logic [31:0] bg_data, obj_data, ext_bg_data, ext_obj_data
);
    logic [31:0] display, blend, windows;
    logic [1:0][15:0] win_h, win_v;
    logic [3:0][15:0] cnt;
    logic [3:0][8:0] hofs, vofs;
    logic [1:0][31:0] ab, cd;
    logic [1:0][27:0] ref_x, ref_y;
    logic [4:0] fade;
    logic [15:0] master, mosaic;
    wire [9:0] reg_addr = {addr,2'b0};
    wire [31:0] byte_mask = {{8{wstrb[3]}}, {8{wstrb[2]}}, {8{wstrb[1]}}, {8{wstrb[0]}}};
    logic [31:0] old;
    logic reg_hit;
    wire [31:0] merged = (old & ~byte_mask) | (wdata & byte_mask);
    assign gx_scroll = hofs[0];
    assign mode_block = display[19:16];

    always_comb begin
        reg_hit = 1;
        old = 0;
        case (reg_addr)
            'h00: old = display;
            'h08: old = cnt[1:0];
            'h0c: old = cnt[3:2];
            'h10,'h14,'h18,'h1c: old = {7'd0,vofs[addr[3:2]],7'd0,hofs[addr[3:2]]};
            'h20,'h30: old = ab[addr[4]];
            'h24,'h34: old = cd[addr[4]];
            'h28,'h38: old = {4'd0,ref_x[addr[4]]};
            'h2c,'h3c: old = {4'd0,ref_y[addr[4]]};
            'h40: old = win_h;
            'h44: old = win_v;
            'h48: old = windows;
            'h4c: old = {16'd0,mosaic};
            'h50: old = blend;
            'h54: old = {27'd0,fade};
            'h6c: old = {16'd0,master};
            default: reg_hit = 0;
        endcase
    end
    assign hit = io && reg_hit;
    always_ff @(posedge clk) begin
        if (reset) begin
            display <= 0;
            cnt <= 0;
            hofs <= 0;
            vofs <= 0;
            ab <= 0;
            cd <= 0;
            ref_x <= 0;
            ref_y <= 0;
            win_h <= 0;
            win_v <= 0;
            windows <= 0;
            mosaic <= 0;
            blend <= 0;
            fade <= 0;
            master <= 0;
        end else if (write && io && (powered || reg_addr == 0 || reg_addr == 'h6c)) begin
            case (reg_addr)
                'h00: display <= merged & (SUB ? 32'hc0b1_fff7 : 32'hffff_ffff);
                'h08: cnt[1:0] <= merged;
                'h0c: cnt[3:2] <= merged;
                'h10,'h14,'h18,'h1c: begin
                    hofs[addr[3:2]] <= merged[8:0];
                    vofs[addr[3:2]] <= merged[24:16];
                end
                'h20,'h30: ab[addr[4]] <= merged;
                'h24,'h34: cd[addr[4]] <= merged;
                'h28,'h38: ref_x[addr[4]] <= merged[27:0];
                'h2c,'h3c: ref_y[addr[4]] <= merged[27:0];
                'h40: win_h <= merged;
                'h44: win_v <= merged;
                'h48: windows <= merged & 32'h3f3f_3f3f;
                'h4c: mosaic <= merged[15:0];
                'h50: blend <= merged & 32'h1f1f_3fff;
                'h54: fade <= merged[4:0];
                'h6c: master <= merged[15:0] & 16'hc01f;
                default: ;
            endcase
        end
    end

    // GBATEK LCD I/O BG Rotation/Scaling, Internal Reference Point
    // Registers. Keep the CPU values for byte writes and frame reload.
    // Step the live origins on entry to ARM9 HBlank, before its DMA.
    logic [1:0][27:0] row_x, row_y, top_x, top_y;
    wire [1:0][27:0] sample_x, sample_y;
    logic [1:0][3:0] mx, my, next_mx, next_my;
    wire frame_start = line == 262 && line_cycle == 2123;
    wire row_step = line < 192 && line_cycle == 1605;
    for (genvar n=0; n<2; n++) begin : g_origin
        wire load_x = write && io && powered && reg_addr == (n == 0 ? 10'h28 : 10'h38);
        wire load_y = write && io && powered && reg_addr == (n == 0 ? 10'h2c : 10'h3c);
        always_ff @(posedge clk) begin
            if (reset) begin
                row_x[n] <= 0;
                row_y[n] <= 0;
                top_x[n] <= 0;
                top_y[n] <= 0;
            end else if (ce) begin
                if (load_x) row_x[n] <= merged[27:0];
                else if (frame_start) row_x[n] <= ref_x[n];
                else if (row_step) row_x[n] <= row_x[n] + {{12{ab[n][31]}},ab[n][31:16]};
                if (load_y) row_y[n] <= merged[27:0];
                else if (frame_start) row_y[n] <= ref_y[n];
                else if (row_step) row_y[n] <= row_y[n] + {{12{cd[n][31]}},cd[n][31:16]};

                // Sample before stepping off the first row of a block.
                // Later PB/PD writes affect future steps only. Reference
                // writes replace the selected axis immediately.
                if (load_x) top_x[n] <= merged[27:0];
                else if (row_step && my[0] == 0) top_x[n] <= row_x[n];
                if (load_y) top_y[n] <= merged[27:0];
                else if (row_step && my[0] == 0) top_y[n] <= row_y[n];
            end
        end
        wire repeat_row = cnt[n+2][6] && my[0] != 0;
        assign sample_x[n] = repeat_row ? top_x[n] : row_x[n];
        assign sample_y[n] = repeat_row ? top_y[n] : row_y[n];
    end

    // GBATEK LCD I/O Mosaic Function. Both grids start at screen (0,0).
    // The counters give the distance to the block's upper left corner.
    // Tile map preload and OBJ evaluation work ahead of the visible line.
    for (genvar n = 0; n < 2; n++) begin : g_mosaic
        assign next_mx[n] = line_cycle == 2123 || mx[n] >= mosaic[n*8+:4] ?
                            4'd0 : mx[n] + 4'd1;
        assign next_my[n] = line == 262 || my[n] >= mosaic[n*8+4+:4] ?
                            4'd0 : my[n] + 4'd1;
        always_ff @(posedge clk) begin
            if (reset) begin
                mx[n] <= 0;
                my[n] <= 0;
            end else if (ce) begin
                if (phase == 5) mx[n] <= next_mx[n];
                if (line_cycle == 2123) my[n] <= next_my[n];
            end
        end
    end

    logic [7:0] index;
    logic [3:0] bank;
    logic [1:0] slot;
    logic direct, extended, opaque;
    logic [14:0] bg_rgb;
    logic [25:0] obj;
    logic [31:0] attrs;
    nds_video_bg #(.SUB(SUB)) backgrounds (
        .clk, .ce, .phase, .line_cycle, .line, .dot, .display,
        .cnt, .hofs, .vofs, .ab, .cd, .ref_x(sample_x), .ref_y(sample_y),
        .mx(mx[0]), .my(my[0]), .next_mx(next_mx[0]), .next_my(next_my[0]),
        .bg_addr, .bg_data, .bank, .index, .slot, .direct,
        .extended, .opaque, .rgb(bg_rgb)
    );
    nds_video_obj #(.SUB(SUB)) sprites (
        .clk, .reset, .ce, .line_cycle, .line, .dot, .display,
        .powered, .oam, .write, .addr, .wdata, .half_en,
        .next_my(next_my[1]), .block_start(mx[1] == 0), .latch_dot(phase == 1),
        .rdata(attrs), .obj_addr, .obj_data, .pixel(obj)
    );

    logic [31:0] pal_read, colors;
    wire object = phase == 5;
    wire backdrop = phase == 3;
    wire [7:0] color_index = object ? obj[7:0] : backdrop ? 0 : index;
    assign ext_bg_addr = {4'd0,slot,bank,index[7:1]};
    assign ext_obj_addr = {6'd0,obj[19:16],obj[7:1]};
    nds_video_palette palette_store (
        .clk, .ce, .cpu_addr(addr), .pixel_addr({object,color_index[7:1]}), .wdata,
        .half_en(pal && powered && write ? half_en : 2'b00),
        .cpu_data(pal_read), .pixel_data(colors)
    );
    always_comb begin
        rdata = 0;
        if (oam) rdata = attrs;
        if (pal && powered) rdata = pal_read;
        if (hit && (reg_addr < 'h10 || reg_addr == 'h48 ||
                    reg_addr == 'h50 || reg_addr == 'h6c)) rdata = old;
    end

    function automatic is_in(input logic [7:0] p, input logic [15:0] bounds,
                             input logic carried);
        logic wraps;
        wraps = bounds[15:8] > bounds[7:0];
        if (p >= bounds[15:8])
            is_in = wraps || p < bounds[7:0];
        else
            is_in = (wraps || carried) && p < bounds[7:0];
    endfunction
    wire [7:0] wx = line_cycle >= 2124 ? 8'd0 : dot + 8'd1;
    // Vertical comparators see the low eight bits of LY, including
    // 256..262 during VBlank. Latch each match before column zero's
    // prefetch. An end match wins when both bounds are equal.
    // In the VCOUNT sync interval a write through cycle 2129 can
    // change the next line. Save the original prefetch-time controls,
    // then compare on entry to the actual (still blank) line.
    wire sync_line = line >= 202 && line <= 212;
    logic deferred;
    logic [1:0] saved_enable;
    logic [1:0][15:0] saved_v;
    always_ff @(posedge clk) begin
        if (reset) deferred <= 0;
        else if (ce && line_cycle == 2123) begin
            deferred <= sync_line;
            saved_enable <= display[14:13];
            saved_v <= win_v;
        end
    end
    wire entered = deferred && line_cycle == 0;
    wire [7:0] next_y = entered ? line[7:0] : line == 262 ? 8'd0 : line[7:0] + 8'd1;
    logic [1:0] win_active, from_right, inside_x;
    for (genvar n=0; n<2; n++) begin : g_window
        // NITRO 5.6.1, Note 2. A right edge of zero closes three clocks
        // into the next line. A new end written in HBlank can keep the
        // window open on the left until that end is reached.
        always_ff @(posedge clk) begin
            if (reset) from_right[n] <= 0;
            else if (ce) begin
                if (line_cycle == 1535)
                    from_right[n] <= line < 191 && display[13+n] && win_active[n] &&
                                     win_h[n][7:0] == 0 && |win_h[n][15:8];
                else if (!display[13+n] ||
                         (line_cycle < 1536 && phase == 2 && dot == win_h[n][7:0]))
                    from_right[n] <= 0;
            end
        end
        // Phase 1 consumes the region. Use the intervening free edge so
        // phase-0 WINxH writes are visible without extending the mask path.
        always_ff @(posedge clk)
            if (!ce) inside_x[n] <= is_in(wx,win_h[n],from_right[n]);
        wire enabled = entered ? saved_enable[n] : display[13+n];
        wire [15:0] bounds = entered ? saved_v[n] : win_v[n];
        always_ff @(posedge clk) begin
            if (reset) win_active[n] <= 0;
            else if (ce && (entered || (line_cycle == 2123 && !sync_line))) begin
                if (!enabled || next_y == bounds[7:0]) win_active[n] <= 0;
                else if (next_y == bounds[15:8]) win_active[n] <= 1;
            end
        end
    end
    logic [5:0] region, saved_region;
    always_comb begin
        if (!(|display[15:13])) region = '1;
        else if (display[13] && inside_x[0] && win_active[0]) region = windows[5:0];
        else if (display[14] && inside_x[1] && win_active[1]) region = windows[13:8];
        // A prefetched OBJ window still needs both DISPCNT enables at display time.
        else if (display[15] && display[12] && obj[25]) region = windows[29:24];
        else region = windows[21:16];
    end

    // Palette phases 1,2,3,4,5,0 carry BG0, BG1, backdrop, BG2, OBJ, BG3.
    // The final BG3 lookup crosses the dot boundary.
    logic visible_q, direct_q, extended_q, hi_q;
    logic [14:0] direct_q_rgb;
    logic [4:0] rank_q;
    logic [2:0] id_q;
    logic [4:0] alpha_q;
    logic auto_blend_q, effects_q, effects;
    wire [1:0] layer = phase == 1 ? 0 : phase == 2 ? 1 : phase == 4 ? 2 : 3;
    wire [5:0] mask = phase == 1 ? region : saved_region;
    wire [15:0] cfg = cnt[layer];
    always_ff @(posedge clk) begin
        if (ce) begin
            if (phase == 1) saved_region <= region;
            effects_q <= mask[5];
            hi_q <= color_index[0];
            direct_q <= !backdrop && (object ? obj[20] : direct);
            direct_q_rgb <= object ? obj[14:0] : bg_rgb;
            extended_q <= !backdrop && (object ? obj[15] && display[31] : extended);
            auto_blend_q <= object && (obj[21] || obj[20]);
            alpha_q <= object && obj[20] ? {1'b0,obj[19:16]} + 5'd1 : 0;
            if (!SUB && phase == 1 && display[3]) begin
                visible_q <= mask[0] && display[8] && |gx_pixel[19:15];
                direct_q <= 1;
                direct_q_rgb <= gx_pixel[14:0];
                rank_q <= {cfg[1:0],3'd1};
                id_q <= 0;
                // NITRO Table 5-17: 3D over a second target always
                // blends, even at alpha 31 (16:0), before brightness.
                auto_blend_q <= 1;
                alpha_q <= {1'b0,gx_pixel[19:16]} + {4'd0,gx_pixel[15]};
            end else if (object) begin
                visible_q <= mask[4] && display[12] && obj[24];
                rank_q <= {obj[23:22],3'd0};
                id_q <= 4;
            end else if (backdrop) begin
                visible_q <= 1;
                rank_q <= 31;
                id_q <= 5;
            end else begin
                visible_q <= mask[{1'b0,layer}] && opaque;
                rank_q <= {cfg[1:0],{1'b0,layer}+3'd1};
                id_q <= {1'b0,layer};
            end
        end
    end

    wire [31:0] lookup = !extended_q ? colors : id_q == 4 ? ext_obj_data : ext_bg_data;
    wire [14:0] color = direct_q ? direct_q_rgb : hi_q ? lookup[30:16] : lookup[14:0];
    // Order by priority, breaking ties OBJ before BG0 before BG1 etc.
    logic [4:0] best, runner;
    logic [14:0] first, second;
    logic target1, best_target2, target2, auto_blend;
    logic [4:0] alpha;
    always_ff @(posedge clk) begin
        if (ce) begin
            if (phase == 2) begin
                effects <= effects_q;
                best <= visible_q ? rank_q : 31;
                runner <= 31;
                first <= color;
                target1 <= blend[{2'd0,id_q}];
                best_target2 <= visible_q && blend[8+id_q];
                target2 <= 0;
                auto_blend <= auto_blend_q;
                alpha <= alpha_q;
            end else if (visible_q) begin
                if (rank_q <= best) begin
                    second <= first;
                    runner <= best;
                    target2 <= best_target2;
                    first <= color;
                    best <= rank_q;
                    target1 <= blend[{2'd0,id_q}];
                    best_target2 <= blend[8+id_q];
                    auto_blend <= auto_blend_q;
                    alpha <= alpha_q;
                end else if (rank_q <= runner) begin
                    second <= color;
                    runner <= rank_q;
                    target2 <= blend[8+id_q];
                end
            end
        end
    end

    // MASTER_BRIGHT operates on six-bit intensities. 2D and direct
    // display RGB555 expand by shifting left. Keep the low bit through
    // the adjustment, then truncate for the RGB555 panel interface.
    function automatic [4:0] adjust(input logic [4:0] c, amount, input logic [1:0] op,
                                    input logic final_stage);
        logic [4:0] scale;
        logic [9:0] intensity, maximum;
        logic [5:0] level;
        logic [9:0] unused_change;
        begin
            scale = amount > 16 ? 16 : amount;
            intensity = final_stage ? {4'd0,c,1'b0} : {5'd0,c};
            maximum = final_stage ? 10'd63 : 10'd31;
            unused_change = (op == 1 ? maximum - intensity : intensity) * scale;
            case (op)
                1: level = intensity[5:0] + unused_change[9:4];
                2: level = intensity[5:0] - unused_change[9:4];
                default: level = intensity[5:0];
            endcase
            adjust = final_stage ? level[5:1] : level[4:0];
        end
    endfunction
    function automatic [4:0] mix_channel(input logic [4:0] a, b, wa, wb);
        logic [10:0] unused_sum;
        begin
            unused_sum = a * (wa > 16 ? 11'd16 : {6'd0,wa}) + b * (wb > 16 ? 11'd16 : {6'd0,wb});
            mix_channel = |unused_sum[10:9] ? 5'd31 : unused_sum[8:4];
        end
    endfunction

    logic [14:0] mixed;
    // Only 3D BG0 can blend automatically through a window whose
    // effects bit is clear. The next visible layer must be target 2.
    wire gx_blend = !SUB && auto_blend && best[2:0] == 3'd1;
    wire mix_on = target2 && (effects || gx_blend) && (auto_blend || (target1 && blend[7:6] == 1));
    wire [4:0] wa = alpha == 0 ? blend[20:16] : alpha;
    wire [4:0] wb = alpha == 0 ? blend[28:24] : 5'd16 - alpha;
    wire [14:0] source = display[17] ? direct_rgb : frame_color;
    // NITRO DISPCNT bit 7. The CPU sees the request at once. Count
    // three line starts from an active-picture rising edge. Repeated
    // writes of one leave the deadline alone. Clearing cancels it.
    logic [1:0] blank_delay;
    always_ff @(posedge clk) begin
        if (reset) blank_delay <= 0;
        else if (write && io && reg_addr == 0 && wstrb[0] && wdata[7] != display[7])
            blank_delay <= wdata[7] && line < 192 && line_cycle < 1536 ? 2'd3 : 2'd0;
        else if (ce && line_cycle == 2129 && blank_delay != 0)
            blank_delay <= blank_delay - 1'b1;
    end
    wire blank = !lcd_on || !powered || (display[7] && blank_delay == 0) || display[17:16] == 0;
    for (genvar n = 0; n < 15; n += 5) begin : g_channel
        wire [4:0] c = first[n+:5];
        assign mixed[n+:5] = mix_on ? mix_channel(c, second[n+:5], wa, wb) :
            effects && target1 && blend[7] ? adjust(c,fade,blend[6] ? 2 : 1,1'b0) : c;
        assign rgb[n+:5] = blank ? 31 : adjust(source[n+:5],master[4:0],master[15:14],1'b1);
    end
    always_ff @(posedge clk)
        if (ce && phase == 2) frame_color <= mixed;
    wire unused = &{1'b0,cfg,lookup[31],lookup[15]};
endmodule
