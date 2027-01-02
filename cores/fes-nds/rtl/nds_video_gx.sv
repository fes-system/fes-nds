// SPDX-License-Identifier: GPL-3.0-or-later
// GBATEK DS 3D geometry commands, status and rear plane. The front list
// stays immutable during scanout. SWAP_BUFFERS blocks subsequent commands
// until vertical blank. Each of the two lists holds up to 2048 polygon groups.
module nds_video_gx (
    output logic gx_hold, gx_valid, gx_write,
    output logic [14:0] gx_addr,
    output logic [255:0] gx_wdata,
    input  logic gx_ready,
    input  logic [255:0] gx_rdata,
    input  logic clk, reset, ce,
    input  logic [1:0] power,
    input  logic valid, write,
    input  logic [11:2] addr,
    input  logic [31:0] wdata,
    input  logic [3:0] wstrb,
    output logic ready, irq, request,
    output logic [31:0] rdata,
    input  logic [8:0] line, raster_line,
    input  logic [11:0] line_cycle,
    input  logic [2:0] phase,
    input  logic [8:0] read_x,
    output logic compressed,
    output logic [2:0][18:2] tex_addr,
    input  logic [2:0][31:0] tex_data,
    output logic [31:0] metrics,
    output logic [19:0] pixel
);
    wire [31:0] mask = {{8{wstrb[3]}}, {8{wstrb[2]}}, {8{wstrb[1]}}, {8{wstrb[0]}}};
    wire [11:0] reg_addr = {addr,2'b0};
    wire command = valid && power[1] && addr[11:9] == 3'b010 && &wstrb;
    wire status = valid && reg_addr == 'h600;
    wire vblank = line == 191 && line_cycle == 2129;
    logic [8:0] count;
    logic [7:0] opcode;
    logic [4:0] arg;
    logic [31:0] param, matrix_read;
    logic fifo_ready, last, expanding, test_pending, stack_pending;
    logic box_active, box_start, box_result, face_hit;
    logic [2:0][15:0] box_corner;
    logic vertex, test_busy, stack_busy, error_flag, proj_level;
    logic transforming, lighting, normal_ready, light_ready;
    wire matrix_busy = transforming || lighting;
    logic [4:0] stack_level;
    logic [3:0][31:0] transformed;
    logic [31:0] viewport, texcoord;
    logic clipping, clip_first, clip_valid, repeated;
    logic [3:0] clip_added;
    logic [31:0] nearest_w;
    logic [14:0] dot_depth;
    logic coincident, same_xy;
    logic [2:0][18:0] subpixel;
    logic [2:0][110:0] projected;
    logic [31:0] texture;
    logic [12:0] pal_base;
    localparam logic [1:0] IDLE=0, AREA=1, RECIP=2, SWAP=3;
    logic [1:0] state, irq_mode;
    wire empty = count == 0;
    wire busy = box_active || expanding || matrix_busy || clipping || state != IDLE || !empty;
    wire consume = !box_active && power[1] && !empty && !matrix_busy && !clipping && state == IDLE;
    assign request = power[1] && count < 128;
    assign irq = power[1] && ((irq_mode == 1 && request) || (irq_mode == 2 && empty));
    assign ready = !command || fifo_ready;
    nds_video_fifo command_fifo (
        .clk, .reset, .ce, .write(write && command), .port(addr[9:2]),
        .wdata, .ready(fifo_ready), .expanding, .test_pending, .stack_pending,
        .count, .consume, .opcode, .param, .arg, .last
    );
    wire box_command = consume && opcode == 'h70;
    nds_video_box box_test (
        .clk, .reset, .ce, .accept(box_command), .last, .arg, .param,
        .matrix_busy, .clipping, .face_hit, .active(box_active), .result(box_result),
        .start(box_start), .corner(box_corner)
    );
    nds_video_matrix matrix (
        .box_start, .box_corner,
        .clk, .reset, .ce, .accept(consume), .opcode, .param, .arg, .last,
        .clear_error(write && status && wstrb[1] && wdata[15]),
        .addr, .rdata(matrix_read), .busy(transforming), .stack_busy, .test_busy,
        .error_flag, .stack_level, .proj_level, .vertex, .transformed,
        .viewport, .tex_mode(texture[31:30]), .texcoord, .normal_ready, .light_ready
    );

    logic [15:0] ctrl;
    logic [31:0] clear_color;
    logic [14:0] clear_depth;
    logic [15:0] image_offset;
    logic [4:0] alpha_test;
    logic [12:0] length;
    logic [11:0] polygons;
    logic [12:0] vertices;
    logic front, late;
    logic w_pending, w_build, w_front;
    logic list_read, row_empty, polygon_last, rectangle;
    logic [379:0] triangle;
    logic [31:0][14:0] toon_table;
    logic [14:0] center_z, center_rgb;
    logic [2:0] center_group;
    logic [4:0] coverage;
    logic [19:0] under;
    logic [20:0] scanout;
    logic mark, smooth_edge;
    logic [19:0] shaded;
    assign pixel = power[0] ? shaded : '0;
    nds_video_fx effects (
        .clk, .reset, .ce, .write(valid && write && power[0]),
        .addr, .wdata, .wstrb, .control(ctrl[11:4]),
        .center_z, .center_rgb, .center_group, .coverage, .under,
        .scanout, .mark, .smooth_edge, .toon_table, .pixel(shaded)
    );
    nds_video_raster raster (
        .clk, .reset, .ce, .line, .raster_line, .line_cycle, .phase, .read_x,
        .row_empty, .polygon_last, .list_read, .polygon(triangle),
        .rectangle,
        .w_buffer(w_front),
        .clear_image(ctrl[14]), .image_offset,
        .rear({clear_color[29:24],clear_color[15],clear_depth,clear_color[20:16],clear_color[14:0]}),
        .texturing(ctrl[0]), .highlight(ctrl[1]), .toon_table, .compressed, .tex_addr, .tex_data,
        .full_edges(ctrl[5]), .aa_edges(ctrl[4]), .blend(ctrl[3]),
        .threshold(ctrl[2] ? alpha_test : 5'd0), .late,
        .center_z, .center_rgb, .center_group, .coverage, .under, .scanout, .mark, .smooth_edge
    );

    // GBATEK RAM_COUNT. The list changes on VBlank, but CPU reads
    // retain the outgoing counts for ten more 33.51 MHz clocks.
    wire [31:0] ram_count = {3'd0,vertices,4'd0,polygons};
    logic [31:0] swapped_count;
    logic [3:0] count_delay;
    always_ff @(posedge clk) begin
        if (reset) count_delay <= 0;
        else if (ce) begin
            if (state == SWAP && vblank) begin
                swapped_count <= ram_count;
                count_delay <= 4'd10;
            end else if (count_delay != 0) count_delay <= count_delay - 1'b1;
        end
    end

    // NITRO Programming Manual 6.2.16. GXSTAT bit 14 spans issue to
    // completion of PUSH/POP. STORE/RESTORE share the transfer hardware
    // but do not change the stack level.
    logic push_pop;
    wire level_busy = stack_pending || (push_pop && stack_busy);
    always_ff @(posedge clk) begin
        if (reset) push_pop <= 0;
        else if (ce && consume) push_pop <= opcode == 'h11 || opcode == 'h12;
    end
    always_comb begin
        rdata = matrix_read;
        case (reg_addr)
            'h060: rdata = {16'd0, ctrl};
            'h600: rdata = {irq_mode,2'd0,busy,empty,count < 128,count,
                            error_flag,level_busy,proj_level,stack_level,6'd0,box_result,
                            (test_pending || test_busy || box_active)};
            'h604: rdata = count_delay != 0 ? swapped_count : ram_count;
            default: ;
        endcase
    end

    // A vertex carries reciprocal W, S/T, validity, projected X/Y, depth and RGB.
    logic [14:0] color;
    logic [31:0] attr_pending, attr;
    logic [1:0] kind;
    logic counted;
    logic [110:0] a, b, c;
    nds_video_light lights (
        .clk, .reset, .ce, .accept(consume), .opcode, .param, .arg,
        .enabled(attr[3:0]), .normal_ready, .light_ready,
        .vector({transformed[2][12:0],transformed[1][12:0],transformed[0][12:0]}),
        .busy(lighting), .color
    );
    // Each bus enable has at least one free master clock after it.
    // Allow one internal division step there, even on a long pause.
    logic spare;
    always_ff @(posedge clk) spare <= ce && !reset;
    nds_video_3d_clip clipper (
        .clk, .reset, .ce, .spare, .box_active, .face_hit, .w_buffer(w_build),
        .begin_list((consume && opcode == 'h40) || (box_command && last)),
        .vertex, .far_enable(attr[12]), .kind(box_active ? 2'd1 : kind), .transformed,
        .texcoord, .viewport, .color, .busy(clipping), .valid(clip_valid),
        .first(clip_first), .repeated, .added(clip_added), .nearest_w, .subpixel, .ready(state == IDLE),
        .prior_counted(counted), .triangle(projected)
    );
    // A collapsed triangle can reuse the ordinary area multipliers for
    // winding. Keep its raster area zero for the dot marker and weights.
    wire [17:0] pa = same_xy ? subpixel[0][17:0] : a[47:30];
    wire [17:0] pb = same_xy ? subpixel[1][17:0] : b[47:30];
    wire [17:0] pc = same_xy ? subpixel[2][17:0] : c[47:30];
    wire signed [9:0] dx1 = $signed({1'b0,pb[17:9]}) - $signed({1'b0,pa[17:9]});
    wire signed [9:0] dy1 = $signed({1'b0,pb[8:0]}) - $signed({1'b0,pa[8:0]});
    wire signed [9:0] dx2 = $signed({1'b0,pc[17:9]}) - $signed({1'b0,pa[17:9]});
    wire signed [9:0] dy2 = $signed({1'b0,pc[8:0]}) - $signed({1'b0,pa[8:0]});
    wire signed [20:0] winding = dx1 * dy2 - dy1 * dx2;
    wire signed [20:0] area = same_xy ? 21'sd0 : winding;
    // At |area| >= 256 the high eight quotient bits would all be
    // zero except at exactly 256. Start with a numerator of 256 to
    // retain eight more fractional bits in the same 25 iterations.
    wire scale = area >= 21'sd256 || area <= -21'sd256;
    // GBATEK DISP_1DOT_DEPTH. A single collapsed fan triangle does
    // not make a point. Only emit once the entire clipped face agrees.
    // Each truncated subpixel coordinate errs by <5 units (divide to
    // 16 fraction bits, scale by <=511, truncate to nine). Per axis
    // the three determinant coefficients sum to zero and the positive
    // coefficients sum to <=511. Thus |error| < 2*511*5 + 2*5*5.
    wire exact_dot = subpixel[0][18] && subpixel[1][18] && subpixel[2][18];
    wire oriented = (exact_dot && winding != 0) || winding >= 21'sd8192 || winding <= -21'sd8192;
    wire show_dot = &attr[7:6] || (oriented && (winding > 0 ? attr[7] : attr[6]));
    wire single_dot = coincident && same_xy && !clipping && show_dot &&
                      (attr[13] || nearest_w <= {8'd0,dot_depth,9'd0});
    // GBATEK Line Segments. Repeated-vertex triangles with nonzero
    // extent have no face to cull. Their two vectors from A are
    // identical, or one is zero. OR selects the full signed vector.
    // When both copies survive clipping, the two cut points form
    // a four-vertex fan. Its two triangles describe the same line.
    wire segment = repeated && !counted && a[48] && b[48] && c[48] && !same_xy;
    wire signed [9:0] dx = dx1 | dx2, dy = dy1 | dy2;
    wire [9:0] ax = dx < 0 ? -dx : dx;
    wire [9:0] ay = dy < 0 ? -dy : dy;
    wire visible = single_dot || segment || (a[48] && b[48] && c[48] && area != 0 &&
                                             (area < 0 ? attr[7] : attr[6]));
    logic [20:0] magnitude;
    logic [21:0] remainder;
    logic [24:0] reciprocal;
    logic [4:0] bit_no;
    wire quotient_bit = remainder >= {1'b0,magnitude};
    // A dot stores zero. Ordinary reciprocals are at most 2^24.
    // Mark lines with 11 in the top bits and keep 22 fractional
    // bits of reciprocal length in the same record.
    logic segment_q;
    wire [24:0] quotient = {reciprocal[23:0],quotient_bit && |magnitude};
    wire [24:0] packed_inverse = segment_q ? {2'b11,quotient[24:2]} : quotient;
    // Align all three reciprocal W mantissas to the smallest exponent.
    // The common scale cancels in S/T and is retained for W depth.
    wire [4:0] exp_ab = a[101:97] < b[101:97] ? a[101:97] : b[101:97];
    logic [4:0] w_exp;
    wire [96:0] second = area < 0 ? c[96:0] : b[96:0];
    wire [96:0] third  = area < 0 ? b[96:0] : c[96:0];
    // The W sampler needs either one exact depth or the reciprocal
    // weights already in the list. Reuse B's projected Z for the low
    // bits of A and the choice, preserving the 380-bit list layout.
    wire [23:0] wa = {a[29:15],a[110:102]};
    wire [23:0] wb = {b[29:15],b[110:102]};
    wire [23:0] wc = {c[29:15],c[110:102]};
    logic varying_w;
    wire [14:0] second_depth = w_build ? {5'd0,varying_w,wa[8:0]} : second[29:15];
    wire store = state == RECIP && bit_no == 24;
    wire [12:0] total_vertices = vertices + {9'd0,clip_added};
    // Reserve the polygon and its vertices on the first visible member.
    // A clipped N-vertex fan emits at most N-2 triangles. Even with
    // strip reuse we charge at least N-2 vertices, so 6144 vertices
    // also bound the triangle count. Never truncate an accepted fan.
    wire full = !counted && (polygons == 2048 || total_vertices > 6144);
    wire skip = state == AREA && (!visible || full);
    wire rejected = state == AREA && visible && full;
    // Sample on each bus enable, before the two DISP3DCNT flags latch.
    logic [12:0] front_length;
    always_ff @(posedge clk) begin
        if (reset) front_length <= 0;
        else if (ce && state == SWAP && vblank) front_length <= length;
    end
`ifdef VERILATOR
    wire [14:0] gx_trace /* verilator public_flat_rd */ = {late,rejected,front_length};
`endif

    // The first 24 bits alternate between spare and enabled clocks.
    // Hold the final bit for the enabled list write. Align the three
    // reciprocal W mantissas in lockstep with the same 24 steps.
    always_ff @(posedge clk) begin
        if (ce && clip_valid && state == IDLE) {c,b,a} <= projected;
        if (ce && state == AREA && !skip) begin
            bit_no <= 0;
            remainder <= scale ? 22'd256 : 22'd1;
            reciprocal <= 0;
        end else if (state == RECIP && !store && (ce || spare)) begin
            if (bit_no < a[101:97] - w_exp) a[96:81] <= a[96:81] >> 1;
            if (bit_no < b[101:97] - w_exp) b[96:81] <= b[96:81] >> 1;
            if (bit_no < c[101:97] - w_exp) c[96:81] <= c[96:81] >> 1;
            remainder <= (remainder - (quotient_bit ? {1'b0,magnitude} : 22'd0)) << 1;
            reciprocal <= quotient;
            bit_no <= bit_no + 1'b1;
        end
    end

    // Classification happens when the polygon is submitted, including
    // A3I5/A5I3 textures unless decal mode ignores their alpha.
    wire alpha_texture = (texture[28:26] == 1 || texture[28:26] == 6) && attr[5:4] != 1;
    wire translucent = (attr[20:16] > 0 && attr[20:16] < 31) || alpha_texture;
    logic manual, next_manual;
    logic [12:0] first_index;
    logic [8:0] top_y, bottom_y;
    logic [1:0] fan_edges;
    wire [8:0] y0 = a[38:30], y1 = b[38:30], y2 = c[38:30];
    wire [8:0] low = y0 < y1 ? (y0 < y2 ? y0 : y2) : (y1 < y2 ? y1 : y2);
    wire [8:0] high = y0 > y1 ? (y0 > y2 ? y0 : y2) : (y1 > y2 ? y1 : y2);
    // For a two-triangle fan ABC, ACD, remember which way the
    // first pair of sides runs. The other half must complete the
    // opposite corner. Work from registered screen XY, independent
    // of W, orientation and the original primitive type.
    logic first_half, vertical_first, horizontal_first, rectangular;
    always_ff @(posedge clk) if (ce) begin
        if (clip_valid && state == IDLE) first_half <= clip_first;
        if (state == AREA) begin
            vertical_first <= first_half && a[47:39] == b[47:39] && b[38:30] == c[38:30];
            horizontal_first <= first_half && a[38:30] == b[38:30] && b[47:39] == c[47:39];
            rectangular <= !first_half && counted && !clipping &&
                ((vertical_first && a[38:30] == c[38:30] && b[47:39] == c[47:39]) ||
                 (horizontal_first && a[47:39] == c[47:39] && b[38:30] == c[38:30]));
        end
    end
    wire [379:0] store_data = {magnitude >= 256,fan_edges,attr[29:24],attr[15],attr[5:4],
        pal_base,texture[29:0],w_exp,
        third[96:49],second[96:49],a[96:49],
        attr[14],attr[11],attr[20:16],packed_inverse,third[47:0],
        second[47:30],second_depth,second[14:0],a[47:0]};
    // Diagnostic only. Snapshot the list and the row misses just rendered.
    logic [7:0] missed;

    logic loss;
    logic [5:0] swapped;
    always_ff @(posedge clk) begin
        if (reset) begin
            missed <= 0;

            swapped <= 0;
            loss <= 0;
            metrics <= 0;
        end else if (ce) begin
            if (vblank) begin
                metrics <= {4'ha,swapped,loss,missed,front_length};
                missed <= 0;

                if (state == SWAP) swapped <= swapped + 1'b1;
            end else if (late) missed <= missed + 1'b1;
            if (state == SWAP && vblank) loss <= 0;
            else if (rejected) loss <= 1;
        end
    end
    nds_video_list lists (
        .clk, .reset, .ce, .vblank, .front, .store, .swap(state == SWAP && vblank),
        .translucent, .manual, .rectangle(rectangular), .shadow(attr[5:4] == 3),
        .polygons, .length, .top_y, .bottom_y, .first_index, .store_data,
        .line, .line_cycle, .list_read, .row_empty, .polygon_last,
        .polygon_rectangle(rectangle), .triangle,
        .gx_hold, .gx_valid, .gx_write, .gx_addr, .gx_wdata, .gx_ready, .gx_rdata
    );

    always_ff @(posedge clk) begin
        if (reset) begin
            state <= IDLE;
            ctrl <= 0;
            irq_mode <= 0;
            clear_color <= 0;
            clear_depth <= 0;
            image_offset <= 0;
            dot_depth <= 0;
            alpha_test <= 0;
            texture <= 0;
            pal_base <= 0;
            attr_pending <= 0;
            attr <= 0;
            kind <= 0;
            counted <= 0;
            manual <= 0;
            next_manual <= 0;
            w_pending <= 0;
            w_build <= 0;
            w_front <= 0;
            front <= 0;
            length <= 0;
            vertices <= 0;
            polygons <= 0;
        end else if (ce) begin
            if (write && valid) begin
                case (reg_addr)
                    'h060: ctrl <= (ctrl & ~mask[15:0]) | (wdata[15:0] & mask[15:0] & 16'h4fff)
                                  | (ctrl & 16'h3000 & ~wdata[15:0]);
                    'h340: if (power[0] && wstrb[0]) alpha_test <= wdata[4:0];
                    'h350: if (power[0]) clear_color <= (clear_color & ~mask) | (wdata & mask);
                    'h354: if (power[0]) begin
                        clear_depth <= (clear_depth & ~mask[14:0]) | (wdata[14:0] & mask[14:0]);
                        if (wstrb[2]) image_offset[7:0] <= wdata[23:16];
                        if (wstrb[3]) image_offset[15:8] <= wdata[31:24];
                    end
                    'h600: if (wstrb[3]) irq_mode <= wdata[31:30];
                    'h610: if (power[1]) dot_depth <= (dot_depth & ~mask[14:0]) |
                                                      (wdata[14:0] & mask[14:0]);
                    default: ;
                endcase
            end
            if (late) ctrl[12] <= 1;
            if (rejected) ctrl[13] <= 1;
            if (consume) begin
                case (opcode)
                    'h29: attr_pending <= param;
                    'h2a: texture <= param;
                    'h2b: pal_base <= param[12:0];
                    'h40: begin
                        kind <= param[1:0];
                        attr <= attr_pending;
                    end
                    'h50: begin
                        // Both SWAP_BUFFERS flags apply to the following list.
                        next_manual <= param[0];
                        w_pending <= param[1];
                        state <= SWAP;
                    end
                    default: ;
                endcase
            end
            if (clip_valid && state == IDLE) begin
                same_xy <= projected[0][48] && projected[1][48] && projected[2][48] &&
                           projected[0][47:30] == projected[1][47:30] &&
                           projected[0][47:30] == projected[2][47:30];
                if (clip_first) begin
                    counted <= 0;
                    coincident <= 1;
                end
                state <= AREA;
            end
            if (state == AREA && !same_xy) coincident <= 0;
            if (state == AREA && !skip) begin
                state <= RECIP;
                w_exp <= exp_ab < c[101:97] ? exp_ab : c[101:97];
                segment_q <= segment;
                varying_w <= !single_dot && (wa != wb || wa != wc);
                magnitude <= segment ? {11'd0, ax >= ay ? ax : ay} : area < 0 ? -area : area;
                // Suppress internal fan diagonals in wireframe mode. A
                // winding reversal interchanges the first and last edges.
                // A line has no fan diagonals. Save its major axis and
                // which of A/B is distinct from C for interpolation.
                fan_edges <= segment ? {ax >= ay,a[47:30] == c[47:30]} :
                             area < 0 ? {!clipping,!counted} : {!counted,!clipping};
                if (!counted || low < top_y) top_y <= low;
                if (!counted || high > bottom_y) bottom_y <= high;
                // RAM_COUNT tracks one original polygon per triangle fan.
                if (!counted) begin
                    counted <= 1;
                    first_index <= length;
                    polygons <= polygons + 1'b1;
                    vertices <= total_vertices;
                end
            end
            if (store) length <= length + 1'b1;
            if (store || skip) state <= IDLE;
            if (state == SWAP && vblank) begin
                manual <= next_manual;
                w_build <= w_pending;
                w_front <= w_build;
                front <= !front;
                length <= 0;
                polygons <= 0;
                vertices <= 0;
                state <= IDLE;
            end
        end
    end
    wire unused = &{1'b0,attr,clear_color,reciprocal,second[48],third[48]};
endmodule
