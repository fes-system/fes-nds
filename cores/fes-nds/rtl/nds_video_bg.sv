// SPDX-License-Identifier: GPL-3.0-or-later
// GBATEK DS Video BG Modes / Control. Six shared VRAM fetch slots per
// dot. Cache two text map rows in HBlank so BG2/3 get two slots each
// for affine map and texel fetches. The last six cycles prime dot zero.
module nds_video_bg #(
    parameter bit SUB = 0
) (
    input  logic clk, ce,
    input  logic [2:0] phase,
    input  logic [11:0] line_cycle,
    input  logic [8:0] line,
    input  logic [7:0] dot,
    input  logic [3:0] mx, my, next_mx, next_my,
    input  logic [31:0] display,
    input  logic [3:0][15:0] cnt,
    input  logic [3:0][8:0] hofs, vofs,
    input  logic [1:0][31:0] ab, cd,
    input  logic [1:0][27:0] ref_x, ref_y,
    output logic [18:2] bg_addr,
    input  logic [31:0] bg_data,
    output logic [3:0] bank,
    output logic [7:0] index,
    output logic [1:0] slot,
    output logic direct, extended, opaque,
    output logic [14:0] rgb
);
    wire [7:0] next_y = line == 262 ? 8'd0 : line[7:0] + 8'd1;
    wire [7:0] fx = line_cycle >= 2124 ? 8'd0 : dot + 8'd1;
    wire [7:0] fy = line_cycle >= 2124 ? next_y : line[7:0];

    // The map consists of one, two or four 32x32 screen blocks.
    function automatic [18:0] text_map(input logic [5:0] x, y,
                                      input logic [1:0] size,
                                      input logic [4:0] base);
        logic [1:0] block_no;
        begin
            block_no = {size[1] && size[0] && y[5],
                        size[0] ? x[5] : size[1] && y[5]};
            text_map = {display[29:27], base, y[4:0], x[4:0], 1'b0}
                     + {6'd0, block_no, 11'd0};
        end
    endfunction

    (* ramstyle = "MLAB" *) logic [15:0] row_cache [0:127];
    logic [15:0] cached;
    // Cycles 1920..2047. Keep the low address bits out of the bank select.
    wire preload = line_cycle[11:7] == 5'd15;
    wire [1:0] preload_layer = {1'b0, line_cycle[6]};
    wire [15:0] preload_cfg = cnt[preload_layer];
    wire [8:0] preload_y = vofs[preload_layer] + {1'b0,next_y} -
                           (preload_cfg[6] ? {5'd0,next_my} : 9'd0);
    wire [18:0] preload_addr = text_map(line_cycle[5:0], preload_y[8:3],
                                       preload_cfg[15:14], preload_cfg[12:8]);
    logic cache_write, upper;
    logic [6:0] cache_dest;
    wire [1:0] cache_layer = {1'b0, phase == 0};
    wire [7:0] cache_x = phase == 5 ? (line_cycle == 2123 ? 8'd0 : fx + 8'd1) : fx;
    wire [3:0] cache_mx = phase == 5 ? next_mx : mx;
    wire [8:0] cache_u = hofs[cache_layer] + {1'b0, cache_x} -
                         (cnt[cache_layer][6] ? {5'd0,cache_mx} : 9'd0);
    always_ff @(posedge clk) begin
        if (ce) begin
            cache_write <= preload;
            cache_dest <= line_cycle[6:0];
            upper <= preload_addr[1];
            if (cache_write)
                row_cache[cache_dest] <= upper ? bg_data[31:16] : bg_data[15:0];
            cached <= row_cache[{cache_layer[0], cache_u[8:3]}];
        end
    end

    wire [1:0] layer = phase < 2 ? phase[1:0] : phase < 4 ? 2'd2 : 2'd3;
    wire [15:0] cfg = cnt[layer];
    wire [2:0] mode = display[2:0];
    wire text_bg = layer < 2 || mode == 0 || (layer == 2 && (mode == 1 || mode == 3));
    wire ext_bg = layer == 3 ? mode >= 3 : layer == 2 && mode == 5;
    wire large_bg = !SUB && mode == 6 && layer == 2;
    wire bitmap = (ext_bg && cfg[7]) || large_bg;
    wire raw = bitmap && cfg[2] && !large_bg;
    wire indexed8 = !text_bg || cfg[7];
    // Mosaic is in destination coordinates, before scroll or affine lookup.
    wire [7:0] sample_x = cfg[6] ? fx - {4'd0,mx} : fx;
    wire [7:0] sample_y = cfg[6] ? fy - {4'd0,my} : fy;
    wire [8:0] tx = hofs[layer] + {1'b0, sample_x};
    wire [8:0] ty = vofs[layer] + {1'b0, sample_y};
    wire [31:0] ab_sel = ab[layer[0]], cd_sel = cd[layer[0]];
    // The affine origins already include earlier rows. Only the
    // displacement back to the mosaic block's first row remains.
    wire [3:0] back = cfg[6] ? my : 0;
    function automatic [19:0] affine(input logic [27:0] origin,
                                     input logic [31:0] matrix,
                                     input logic [7:0] x);
        affine = 20'(($signed(origin) + $signed(matrix[15:0]) * $signed({1'b0,x})
                                      - $signed(matrix[31:16]) * $signed({1'b0,back})) >>> 8);
    endfunction
    wire [19:0] ax = affine(ref_x[layer[0]], ab_sel, sample_x);
    wire [19:0] ay = affine(ref_y[layer[0]], cd_sel, sample_x);

    logic [3:0] width_log, height_log;
    always_comb begin
        width_log = 7 + {2'd0, cfg[15:14]};
        height_log = width_log;
        if (large_bg) begin
            width_log = cfg[14] ? 10 : 9;
            height_log = cfg[14] ? 9 : 10;
        end else if (bitmap) begin
            if (cfg[15]) width_log = 9;
            if (cfg[15]) height_log = cfg[14] ? 9 : 8;
        end
    end
    wire [19:0] xmask = (20'd1 << width_log) - 1'b1;
    wire [19:0] ymask = (20'd1 << height_log) - 1'b1;
    wire within_bounds = ~|(ax & ~xmask) && ~|(ay & ~ymask);
    // nds_machine leaves at least one master edge between bus enables.
    // The dot, mosaic and BG registers hold through that edge. Split the
    // affine products from the tile/bitmap address and VRAM bank muxes
    // there, without delaying the fetch or sampling VRAM data early.
    logic [9:0] u, v;
    always_ff @(posedge clk) begin
        u <= text_bg ? {1'b0, tx} : ax[9:0] & xmask[9:0];
        v <= text_bg ? {1'b0, ty} : ay[9:0] & ymask[9:0];
    end

    logic [1:0] lane;
    wire [15:0] entry = layer < 2 ? cached : (lane[1] ? bg_data[31:16] : bg_data[15:0]);
    wire [7:0] tile8 = bg_data[{lane,3'b000} +: 8];
    wire [9:0] tile = (text_bg || ext_bg) ? entry[9:0] : {2'd0,tile8};
    wire [2:0] row = v[2:0] ^ {3{(text_bg || ext_bg) && entry[11]}};
    wire [2:0] col = u[2:0] ^ {3{(text_bg || ext_bg) && entry[10]}};
    wire [18:0] char_base = {display[26:24],16'd0} + {1'b0,cfg[5:2],14'd0};
    wire [18:0] texel = char_base + (indexed8 ? {3'd0, tile, row, col}
                                                : {4'd0, tile, row, col[2:1]});
    wire [18:0] bitmap_base = large_bg ? 19'd0 : {cfg[12:8],14'd0};
    wire [18:0] bitmap_pos = ({9'd0,v} << width_log) + {9'd0,u};
    wire [18:0] map_pos = ({12'd0,v[9:3]} << (width_log-3)) + {12'd0,u[9:3]};
    logic [18:0] request;
    always_comb begin
        if (preload)
            request = preload_addr;
        else if (layer >= 2 && !phase[0])
            request = text_bg ? text_map(u[8:3], v[8:3], cfg[15:14], cfg[12:8])
                              : {display[29:27],cfg[12:8],11'd0} + (map_pos << ext_bg);
        else if (bitmap)
            request = bitmap_base + (bitmap_pos << raw);
        else
            request = texel;
        bg_addr = request[18:2];
        if (SUB) bg_addr[18:17] = 0;
    end

    logic show, hi, eight;
    always_ff @(posedge clk) begin
        if (ce) begin
            lane <= request[1:0];
            hi <= col[0];
            eight <= indexed8;
            direct <= raw;
            extended <= display[30] && indexed8 && !bitmap && (text_bg || ext_bg);
            slot <= {layer[1] || cfg[13],layer[0]};
            bank <= entry[15:12];
            show <= display[{3'b010,layer}] && (mode < 6 || (large_bg && !cfg[15])) &&
                    (layer != 0 || !display[3]) &&
                    (text_bg || cfg[13] || within_bounds);
        end
    end
    assign rgb = lane[1] ? bg_data[30:16] : bg_data[14:0];
    assign index = eight ? tile8 : {bank, (hi ? tile8[7:4] : tile8[3:0])};
    assign opaque = show && (direct ? (lane[1] ? bg_data[31] : bg_data[15])
                                   : (eight ? |index : |index[3:0]));
    wire unused = &{1'b0,cfg[1:0],cache_u[2:0],preload_y[2:0],preload_cfg,preload_addr[0]};
endmodule
