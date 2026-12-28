// SPDX-License-Identifier: GPL-3.0-or-later
// Render two rows ahead so scanout can inspect all four edge neighbors.
// Four rolling buffers hold the previous, visible, next and building rows.
// Test positive-area triangles at pixel centers. Triangle setup supplies
// a fixed-point reciprocal for the interpolation weights.
module nds_video_raster (
    input  logic clk, reset, ce,
    input  logic [8:0] line,
    input  logic [11:0] line_cycle,
    input  logic [2:0] phase,
    input  logic [8:0] read_x,
    input  logic [9:0] list_length,
    output logic [8:0] list_index,
    output logic list_read,
    input  logic [379:0] polygon,
    input  logic rectangle,
    input  logic w_buffer,
    input  logic texturing, highlight,
    input  logic [31:0][14:0] toon_table,
    output logic compressed,
    output logic [2:0][18:2] tex_addr,
    input  logic [2:0][31:0] tex_data,
    input  logic [41:0] rear,
    input  logic clear_image,
    input  logic [15:0] image_offset,
    input  logic blend,
    input  logic [4:0] threshold,
    output logic late,
    output logic [14:0] center_z, center_rgb,
    output logic [2:0] center_group,
    output logic [4:0] coverage,
    output logic [19:0] under,
    output logic [20:0] scanout,
    output logic mark, smooth_edge
);
    localparam logic [2:0] IDLE=0, FETCH=1, SETUP=2, DRAW=3, DRAIN=4,
                           SCAN=5, WAIT_LIST=6;
    logic [2:0] state;
    logic [4:0] drain;
    wire [8:0] target = line >= 261 ? line - 9'd261 : line + 9'd2;
    wire [1:0] build = target[1:0];
    wire [2:0][47:0] vertex = polygon[143:0];

    function automatic [8:0] minimum(input logic [8:0] a,b,c);
        minimum = a < b ? (a < c ? a : c) : (b < c ? b : c);
    endfunction
    function automatic [8:0] maximum(input logic [8:0] a,b,c);
        maximum = a > b ? (a > c ? a : c) : (b > c ? b : c);
    endfunction
    wire [8:0] x_min = minimum(vertex[0][47:39], vertex[1][47:39], vertex[2][47:39]);
    wire [8:0] x_max = maximum(vertex[0][47:39], vertex[1][47:39], vertex[2][47:39]);
    wire [8:0] y_min = minimum(vertex[0][38:30], vertex[1][38:30], vertex[2][38:30]);
    wire [8:0] y_max = maximum(vertex[0][38:30], vertex[1][38:30], vertex[2][38:30]);
    logic [8:0] x;
    logic segment_q, dot_q;
    logic [2:0] covered, on_edge, past_edge, far_edge, distant_edge, steep_right;
    wire jump = |far_edge;
    wire long_jump = !segment_q && !dot_q && |distant_edge;
    wire [9:0] next_x = {1'b0,x} + (long_jump ? 10'd32 : jump ? 10'd8 : 10'd1);
    logic [2:0][15:0] weight_q;
    logic [1:0][15:0] weights;
    logic [2:0][29:0] attrib, attrib_q;
    logic equal_z, write_z;
    logic [4:0] alpha;
    logic [24:0] inverse;
    logic scaled;
    wire segment = &polygon[168:167];
    logic [9:0] distance_to_c;
    logic [1:0] edge_flags;
    wire [2:0] outer_edges = {edge_flags,1'b1};
    logic [2:0][4:0] edge_coverage, full;
    logic [2:0][4:0][8:0] major, residue;
    logic [2:0][4:0][3:0] fraction_q;

    for (genvar n=0; n<3; n++) begin : g_edge
        localparam int P = (n+1)%3, Q = (n+2)%3;
        wire signed [9:0] dx = $signed({1'b0,vertex[Q][47:39]}) - $signed({1'b0,vertex[P][47:39]});
        wire signed [9:0] dy = $signed({1'b0,vertex[Q][38:30]}) - $signed({1'b0,vertex[P][38:30]});
        wire signed [10:0] u = $signed({1'b0,x_min,1'b1}) - $signed({1'b0,vertex[P][47:39],1'b0});
        wire signed [10:0] v = $signed({1'b0,target,1'b1}) - $signed({1'b0,vertex[P][38:30],1'b0});
        logic signed [20:0] delta;
        logic signed [10:0] stride;
        wire signed [20:0] step = {{10{stride[10]}},stride};
        wire signed [20:0] ahead = delta + (step <<< 3);
        logic inclusive;
        // The largest single step toward the outside of this edge is
        // twice max(abs(dx),abs(dy)). Only boundary pixels can be marked.
        wire [9:0] ax = dx < 0 ? -dx : dx;
        wire [9:0] ay = dy < 0 ? -dy : dy;
        logic [10:0] radius;
        always_ff @(posedge clk) begin
            if (ce && state == SETUP) begin
                delta <= dx * v - dy * u;
                stride <= -$signed({dy,1'b0});
                // The two opposite segment edges each bound half a
                // pixel. Include exactly one side at a tie. The third,
                // empty edge has zero radius and always passes on_edge.
                inclusive <= segment ? dy > 0 || (dy == 0 && dx < 0) :
                                      dy < 0 || (dy == 0 && dx > 0);
                radius <= segment ? {1'b0,ax > ay ? ax : ay} : {ax > ay ? ax : ay,1'b0};
                steep_right[n] <= dy > 0 && !(ax > ay);
                attrib[n] <= vertex[n][29:0];
            end else if (ce && state == DRAW)
                delta <= long_jump ? delta + (step <<< 5) : jump ? ahead : delta + step;
        end
        assign covered[n] = delta > 0 || (delta == 0 && inclusive);
        // Edge functions are affine in X. One failed non-increasing
        // edge rules out the remaining span. An increasing edge still
        // negative eight columns ahead rules out all eight samples.
        // For lines the opposite edge fails once delta exceeds
        // the radius. Skip conservatively beyond its maximum (511).
        assign past_edge[n] = segment_q ? stride > 0 && !on_edge[n] : stride <= 0 && !covered[n];
        assign far_edge[n] = stride > 0 && ahead < 0 && (!segment_q || !(&ahead[19:9]));
        // A positive stride below 512 cannot recover a deficit
        // greater than 16384 in 32 columns. Test high bits so the
        // long skip does not depend on another lookahead adder.
        assign distant_edge[n] = stride > 0 && !stride[9] &&
                                 delta[20] && !(&delta[19:14]);
        assign on_edge[n] = delta < $signed({10'd0,radius}) ||
                            (delta == $signed({10'd0,radius}) && !inclusive);
        // For a covered center, estimate the filled width perpendicular
        // to the major axis as 1/2 + delta/(2*major). Axis-aligned edges
        // saturate, and the internal diagonals of a fan never fade.
        // Shift/subtract four fractional bits in parallel with shading.
        always_ff @(posedge clk) if (ce) begin
            major[n][0] <= radius[9:1];
            residue[n][0] <= delta[8:0];
            full[n][0] <= !outer_edges[n] || |delta[20:9] || delta[8:0] >= radius[9:1];
            fraction_q[n][0] <= 0;
        end
        for (genvar k=0; k<4; k++) begin : g_fraction
            wire [9:0] trial = {residue[n][k],1'b0} - {1'b0,major[n][k]};
            always_ff @(posedge clk) if (ce) begin
                full[n][k+1] <= full[n][k];
                fraction_q[n][k+1] <= {fraction_q[n][k][2:0],!trial[9]};
                major[n][k+1] <= major[n][k];
                residue[n][k+1] <= trial[9] ? {residue[n][k][7:0],1'b0} : trial[8:0];
            end
        end
        assign edge_coverage[n] = full[n][4] ? 5'd31 : 5'd15 + {1'b0,fraction_q[n][4]};
        wire unused_aa = &{1'b0,major[n][4],residue[n][4]};

        // delta is twice the triangle sub-area. Convert either reciprocal
        // (2^24 or 2^32 divided by area) to unsigned Q1.15 weights.
        if (n < 2) begin : g_weight
            // The line weight opposite C is the distance from its
            // center sample to C along the major axis. Ignore the
            // duplicate endpoint. C gets the remaining weight.
            wire [16:0] along = edge_flags[0] == 1'(n) ? {7'd0,distance_to_c} : 0;
            wire [16:0] area = segment_q ? along : delta[16:0];
            wire [41:0] fraction = area * inverse;
            assign weights[n] = scaled ? fraction[33:18] : fraction[25:10];
            wire unused = &{1'b0,fraction};
        end
        if (P == 2) begin : g_distance
            wire signed [10:0] start = polygon[378] ? u : v;
            logic decreasing;
            always_ff @(posedge clk) begin
                if (ce && state == SETUP && segment) begin
                    distance_to_c <= start[10] ? -start[9:0] : start[9:0];
                    decreasing <= start[10];
                end else if (ce && state == DRAW && segment_q && edge_flags[1])
                    distance_to_c <= distance_to_c + (jump ? (decreasing ? -10'd16 : 10'd16) :
                                                            (decreasing ? -10'd2 : 10'd2));
            end
        end
    end

    // Keep uniform colors and coplanar depths exact despite truncation.
    wire [15:0] third_weight = 16'd32768 - weights[0] - weights[1];
    wire face_shadow = polygon[369:368] == 3;
    wire face_mask = face_shadow && polygon[376:371] == 0;
    wire wireframe = polygon[173:169] == 0;
    // Both halves of a rectangle have the same bounds. A center on
    // the diagonal can touch a side carried by the other half. Use
    // the shared perimeter for both wireframes and edge marking.
    logic rect_q, horizontal, first_column;
    logic [8:0] right_column;
    wire perimeter = horizontal || first_column || x == right_column;
    wire boundary = rect_q ? perimeter : |(on_edge & outer_edges);
    wire [4:0] face_alpha = wireframe ? 31 : polygon[173:169];
    // Nonzero areas have a nonzero reciprocal. A dot occupies its
    // single projected coordinate and still uses normal fragment tests.
    wire single_dot = !(|polygon[168:144]);
    // A horizontal line or dot always gets one row. A zero-width
    // span visits x_min once unless it lies beyond the right edge.
    wire in_row = !x_min[8] && target >= y_min && (target < y_max || target == y_min);
    wire intersects = in_row && (face_mask || face_alpha > threshold);
    logic wireframe_q;
    logic [8:0] end_x;
    logic [9:0] draw_tag;
    // Format zero in modulation or decal returns the interpolated
    // color. Neither depth mode needs the texture material here.
    wire plain = !polygon[369] && polygon[353:351] == 0;
    wire overlap = !face_shadow && (w_buffer || (texturing && polygon[353:351] != 0));
    // Match the polygon sorter: A3I5 and A5I3 are translucent
    // polygons even where a texel is solid, except in decal mode.
    wire alpha_texture = (polygon[353:351] == 1 || polygon[353:351] == 6) &&
                         polygon[369:368] != 1;
    wire filled = !(single_dot || segment || wireframe || face_shadow || alpha_texture);
    logic [8:0] position;
    // While clearing, walk only the leading geometric misses. Hold the
    // first possible hit so alpha, texture and stencil state are still
    // sampled at SETUP, never during the rear-plane reads.
    // Plain Z, textured Z and W spans latch their inputs at SETUP.
    // Keep the following index ready throughout DRAW and DRAIN. The
    // triangle at position+1 is already on the list RAM output, even
    // after a skip on the last DRAW. SETUP can read position+2 directly.
    wire prefetch = plain || overlap;
    logic prefetch_q;
    wire advance = (state == SCAN && !in_row) ||
                   (state == SETUP && (!intersects || prefetch));
    wire prefetched = state == DRAW && prefetch_q;
    // During a prefetched DRAW the list output is already position+1. If
    // that triangle misses this row, fetch its successor while drawing.
    // Leave shadow group transitions, live alpha tests and the last
    // entry to SETUP. The widened comparison also guards index wrap.
    wire skip = prefetched && !in_row && !face_shadow &&
                {1'b0,position} + 10'd2 < list_length;
    wire lookahead = advance || prefetched || (state == DRAIN && prefetch_q);
    assign list_read = state == FETCH || advance || skip;
    assign list_index = state == IDLE || state == WAIT_LIST ? 9'd0 :
                        skip ? position + 9'd3 :
                        lookahead ? position + 9'd2 : position + 9'd1;
    wire last = {1'b0,position}+10'd1 == list_length;
    // On a steep right edge, radius = 2*dy and a tie is outside.
    // on_edge means delta <= 2*dy. Keep this DRAW, but the next
    // center and every one beyond it must fail that edge.
    wire final_center = draw_tag[8] && !segment_q && !dot_q && |(steep_right & on_edge);
    wire span_end = final_center || |past_edge || next_x >= {1'b0,end_x};
    // The sample at 2104 can still reach the row at 2121, before the
    // read ports switch back to scanout at 2124. No further FETCH,
    // SETUP or DRAW is possible, but the pixel pipeline keeps running.
    wire complete = state == DRAIN || (state == SETUP && !intersects) ||
                    (state == DRAW && span_end);
    assign late = line_cycle == 2104 && state != IDLE && !(last && complete);
    always_ff @(posedge clk) begin
        if (reset) begin
            state <= IDLE;
            position <= 0;
        end else if (ce) begin
            if (line_cycle == 0 && target < 192) begin
                position <= 0;
                state <= list_length != 0 ? FETCH : WAIT_LIST;
            end else if (line_cycle >= 2104)
                state <= IDLE;
            else case (state)
                // A list still being sorted can start on the original
                // schedule. Otherwise FETCH at 1 and scan at 2..256.
                WAIT_LIST: if (line_cycle == 255) state <= list_length != 0 ? FETCH : IDLE;
                FETCH: state <= line_cycle == 1 ? SCAN : SETUP;
                SCAN: begin
                    if (!in_row) position <= position + 1'b1;
                    if (!in_row && last) state <= IDLE;
                    else if (line_cycle == 256) state <= SETUP;
                end
                SETUP: begin
                    if (intersects) begin
                        state <= DRAW;
                        // The list output can change on this edge.
                        // Retain every field still needed during DRAW.
                        draw_tag <= {filled,plain,face_shadow,polygon[370],polygon[376:371]};
                        prefetch_q <= prefetch;
                        drain <= overlap ? 13 : 16;
                        end_x <= x_max;
                        rect_q <= rectangle;
                        horizontal <= target == y_min || target + 9'd1 == y_max;
                        first_column <= 1;
                        right_column <= x_max - 9'd1;
                        edge_flags <= polygon[378:377];
                        wireframe_q <= wireframe;
                        dot_q <= single_dot;
                        x <= x_min;
                        segment_q <= segment;
                        inverse <= segment ? {polygon[166:144],2'b0} : polygon[168:144];
                        scaled <= polygon[379] && !segment;
                        alpha <= face_alpha;
                        equal_z <= polygon[175];
                        write_z <= polygon[174];
                    end else begin
                        position <= position + 1'b1;
                        state <= last ? IDLE : SETUP;
                    end
                end
                DRAW: begin
                    x <= next_x[8:0];
                    first_column <= 0;
                    // For overlapping sampler spans, count DRAWs toward the
                    // SETUP+15 material transfer. One DRAIN remains,
                    // so the earliest next SETUP is the last DRAW+2,
                    // when the sampler consumes the old S/T registers.
                    // Other sampler paths keep 17 DRAINs and a FETCH.
                    if (!drain[4] && drain != 0) drain <= drain - 1'b1;
                    if (span_end && draw_tag[8]) begin
                        // SETUP separates the closest same-X DRAWs by
                        // two enables. The first commits on the free edge
                        // after DRAW+17, before the next read at DRAW+18.
                        position <= skip ? position + 9'd2 : position + 9'd1;
                        state <= last ? IDLE : SETUP;
                    end else begin
                        // Count a miss even on the final textured DRAW.
                        // DRAIN advances once more to the next face.
                        if (skip) position <= position + 9'd1;
                        if (span_end) state <= DRAIN;
                    end
                end
                DRAIN: begin
                    drain <= drain - 1'b1;
                    if (drain == 0) begin
                        position <= position + 1'b1;
                        state <= last ? IDLE : prefetch_q ? SETUP : FETCH;
                    end
                end
                default: ;
            endcase
        end
    end

    logic valid_1, valid_2, edge_1, edge_2;
    logic [7:0] x_1, x_2;
    logic [4:0] alpha_1, alpha_2;
    logic equal_1, equal_2, write_1, write_2;
    logic [14:0] depth, color;
    wire [30:0] z = attrib_q[0][29:15]*weight_q[0] +
                    attrib_q[1][29:15]*weight_q[1] +
                    attrib_q[2][29:15]*weight_q[2] + 31'd16384;
    // The texture path takes fifteen cycles after the color/depth
    // interpolation edge. Delay that pixel's metadata by the same count.
    localparam int LATENCY = 15;
    logic [LATENCY-1:0][29:0] pipe_data;
    logic [LATENCY-1:0] pipe_valid, pipe_edge;
    // Carry face state from DRAW alongside valid_1, valid_2 and pipe_valid.
    // Any later polygon, including a shadow or texture, can be in SETUP.
    logic [LATENCY+1:0][9:0] tags;
    // The tightest exterior edge limits coverage at a corner. The
    // estimate arrives four enables after the corresponding DRAW.
    wire [4:0] ab = edge_coverage[0] < edge_coverage[1] ? edge_coverage[0] : edge_coverage[1];
    logic [LATENCY-4:0][4:0] factors;
    always_ff @(posedge clk) if (ce) begin
        tags <= {tags[LATENCY:0],draw_tag};
        factors <= {factors[LATENCY-5:0],ab < edge_coverage[2] ? ab : edge_coverage[2]};
    end
    wire [9:0] tag = tags[LATENCY+1];
    wire [5:0] id = tag[5:0];
    wire shadow = tag[7];
    wire mask = shadow && id == 0;
    always_ff @(posedge clk) begin
        if (reset) pipe_valid <= 0;
        else if (ce) begin
            pipe_valid <= {pipe_valid[LATENCY-2:0],valid_2};
            pipe_edge <= {pipe_edge[LATENCY-2:0],edge_2};
            pipe_data <= {pipe_data[LATENCY-2:0],
                           x_2,equal_2,write_2,alpha_2,color};
        end
    end
    wire [29:0] fragment = pipe_data[LATENCY-1];
    wire [7:0] address = fragment[29:22];
    wire [23:0] new_z;
    wire equal_test = fragment[21];
    wire preserve = !fragment[20];
    logic [19:0] sampled;
    wire [19:0] shaded = tag[8] ? fragment[19:0] : sampled;
    // NITRO ClearDepth. All but the far sentinel use zero low bits.
    function automatic [23:0] expand_depth(input logic [14:0] d);
        expand_depth = {d,{9{&d}}};
    endfunction
    // A flat W or a dot carries its exact depth in the first two
    // projected Z fields. The second field also selects interpolation.
    // On the last DRAW, latch its depth operands through the following
    // SETUP. The sampler reads them at DRAW+2, just like linear Z.
    logic varying_w, perspective_depth;
    logic [23:0] face_w, flat_w;
    always_ff @(posedge clk) begin
        if (reset) begin
            varying_w <= 0;
            perspective_depth <= 0;
        end else if (ce) begin
            if (state == SETUP) begin
                varying_w <= w_buffer && vertex[1][24];
                face_w <= {vertex[0][29:15],vertex[1][23:15]};
            end
            perspective_depth <= varying_w;
            flat_w <= face_w;
        end
    end
    logic [2:0][18:2] sample_addr;
    nds_video_texture sampler (
        .clk, .reset, .ce, .setup(state == SETUP), .single_dot,
        .exponent(polygon[324:320]), .vertex(polygon[319:176]), .weights(weight_q),
        .image(polygon[354:325]), .palette(polygon[367:355]),
        .enable(texturing), .mode(polygon[369:368]), .highlight, .toon_table, .compressed,
        .w_buffer(perspective_depth), .z_in(w_buffer ? flat_w : expand_depth(depth)), .depth(new_z),
        .tex_addr(sample_addr), .tex_data, .fragment(fragment[19:0]), .shaded(sampled)
    );
    wire [4:0] opacity = shaded[19:15];
    wire [14:0] shaded_rgb = shaded[14:0];
    // Keep distinct opaque and translucent IDs. A second translucent
    // pixel with the same ID cannot blend its own surface a second time.
    logic [3:0][58:0] taps, samples;
    wire [58:0] prior = taps[build];
    wire translucent = opacity < 31;
    wire duplicate = (translucent || shadow) && prior[49] && prior[48:43] == id;
    wire fog = tag[6] && ((!translucent && !shadow) || prior[35]);
    wire [6:0] outline = translucent ? prior[42:36] : {pipe_edge[LATENCY-1],id};
    wire [23:0] old_z = {prior[34:20],prior[58:50]};
    wire [4:0] old_alpha = prior[19:15];
    // Preserve the existing decal tolerance in high-depth units.
    wire [14:0] difference = new_z < old_z ? old_z[23:9] - new_z[23:9] :
                                            new_z[23:9] - old_z[23:9];
    wire depth_pass = equal_test ? difference <= 1 : new_z < old_z;
    // A closed shadow volume contains the target where the back face
    // fails depth and the front face passes. Each mask group accumulates
    // stencil coverage without writing color, depth, polygon IDs or fog.
    // Every render-to-mask transition starts a new group, including
    // faces skipped by the row or alpha test. Leading misses in SCAN
    // can be ignored because the stencil starts empty on each row.
    logic [255:0] stencil;
    logic shadow_render;
    always_ff @(posedge clk) begin
        if (reset || (ce && line_cycle == 0)) begin
            stencil <= 0;
            shadow_render <= 0;
        end else if (ce) begin
            if (state == SETUP && face_shadow) begin
                if (face_mask && shadow_render) stencil <= 0;
                shadow_render <= !face_mask;
            end else if (mask && pipe_valid[LATENCY-1] && !depth_pass)
                stencil[address] <= 1;
        end
    end
    wire shadow_pass = !shadow || (!mask && stencil[address] && prior[41:36] != id);
    wire mix_on = blend && old_alpha != 0 && translucent;
    wire [4:0] new_alpha = mix_on && old_alpha > opacity ? old_alpha : opacity;
    for (genvar n=0; n<15; n+=5) begin : g_color
        wire [20:0] c = attrib_q[0][n+:5]*weight_q[0] +
                        attrib_q[1][n+:5]*weight_q[1] +
                        attrib_q[2][n+:5]*weight_q[2] + 21'd16384;
        always_ff @(posedge clk) if (ce) color[n+:5] <= c[19:15];
        wire unused = &{1'b0,c};
    end
    always_ff @(posedge clk) begin
        if (reset) begin
            valid_1 <= 0;
            valid_2 <= 0;
        end else if (ce) begin
            valid_1 <= state == DRAW &&
                       (dot_q || (segment_q ? &on_edge : &covered && (!wireframe_q || boundary)));
            edge_1 <= dot_q || (rect_q ? perimeter : |on_edge);
            edge_2 <= edge_1;
            attrib_q <= attrib;
            weight_q <= {third_weight,weights};
            // Zero reciprocal gives (0,0,1). Move that exact unit
            // weight to the first vertex without muxing all 48 bits.
            if (dot_q) begin
                weight_q[0][15] <= 1;
                weight_q[2][15] <= 0;
            end
            x_1 <= x[7:0];
            alpha_1 <= alpha;
            equal_1 <= equal_z;
            write_1 <= write_z;
            valid_2 <= valid_1;
            x_2 <= x_1;
            depth <= z[29:15];
            alpha_2 <= alpha_1;
            equal_2 <= equal_1;
            write_2 <= write_1;
        end
    end

    // One synchronous read port per row. The 2D engine samples GX on
    // phase 1 and capture samples it on phase 5. On either side of the
    // enabled center read (phase 0 or 4), the free master edges fetch
    // the left and right neighbors. Repeated idle edges keep the same
    // address during a pause. The row being built instead serves Z tests.
    function automatic [30:0] metadata(input logic [58:0] unused_cell);
        // Only opaque filled faces carry bit 48 as a coverage flag.
        // On a translucent sample the same bit belongs to its ID.
        metadata = {!unused_cell[49] && unused_cell[48],unused_cell[41:36],unused_cell[34:20],unused_cell[58:50]};
    endfunction
    logic [8:0] sx;
    logic enabled_q;
    always_ff @(posedge clk) begin
        enabled_q <= ce;
        if (ce) sx <= read_x;
    end
    wire consuming = phase == 1 || phase == 5;
    wire [7:0] display_x = ce ? read_x[7:0] :
                           consuming ? sx[7:0]+8'd1 : read_x[7:0]-8'd1;
    // Split texture shading from blending. Capture the old pixel and
    // all controls on ce, then commit exactly once on the next master
    // edge, even during a pause. The build row holds its read port on
    // that edge. The final possible fragment at 2121 still commits
    // before the row switches back to scanout at 2124.
    // GBATEK DS 3D Rear-Plane. Borrow the idle texture port before
    // drawing. Even cycles request a depth pair from slot 3, odd cycles
    // its colors from slot 2. Read at 2..257, write at 4..259, well
    // before the first depth test. Rotate writes instead of reads so
    // even an odd X offset still takes exactly one request per pixel.
    logic bitmap;
    logic [7:0] image_y, bias;
    logic [31:0] depths;
    logic [15:0] odd_rgb;
    always_ff @(posedge clk) if (ce) begin
        if (line_cycle == 0) begin
            bitmap <= clear_image;
            image_y <= target[7:0] + image_offset[15:8];
            bias <= image_offset[7:0] + 8'd2;
        end
        if (line_cycle[0]) depths <= tex_data[0];
        else odd_rgb <= tex_data[0][31:16];
    end
    wire read_image = bitmap && line_cycle >= 2 && line_cycle < 258;
    assign tex_addr[0] = read_image ? {1'b1,~line_cycle[0],image_y,line_cycle[7:1]} : sample_addr[0];
    assign tex_addr[2:1] = sample_addr[2:1];
    wire [15:0] zf = line_cycle[0] ? depths[31:16] : depths[15:0];
    wire [15:0] rgba = line_cycle[0] ? odd_rgb : tex_data[0][15:0];
    wire fill_image = bitmap && line_cycle >= 4 && line_cycle < 260;
    wire clear_row = fill_image || (line_cycle < 256 && !(line_cycle == 0 ? clear_image : bitmap));
    wire [41:0] background = fill_image ? {rear[41:36],zf,{5{rgba[15]}},rgba[14:0]} : rear;
    wire paint = pipe_valid[LATENCY-1] && depth_pass &&
                 opacity > threshold && !duplicate && shadow_pass;
    // Only a translucent write needs a second polygon ID. Reuse its
    // slot on opaque writes for eligibility and the five-bit factor.
    wire [5:0] auxiliary = translucent ? id : {tag[9],factors[LATENCY-4]};
    logic [7:0] write_x;
    wire [23:0] next_z = clear_row ? expand_depth(background[34:20]) :
                         preserve && translucent ? old_z : new_z;
    logic [43:0] meta_q;
    logic [14:0] source_q, dest_q;
    logic [4:0] opacity_q;
    logic mix_q;
    always_ff @(posedge clk) begin
        write_x <= fill_image ? line_cycle[7:0]-bias : clear_row ? line_cycle[7:0] : address;
        meta_q <= {next_z[8:0],clear_row ? {8'd0,background[41:15]} :
            {translucent,auxiliary,outline,fog,next_z[23:9],new_alpha}};
        source_q <= clear_row ? background[14:0] : shaded_rgb;
        dest_q <= prior[14:0];
        opacity_q <= opacity;
        mix_q <= !clear_row && mix_on;
    end
    wire [58:0] write_data;
    assign write_data[58:15] = meta_q;
    for (genvar n=0; n<15; n+=5) begin : g_blend
        wire [5:0] src = {source_q[n+:5],|source_q[n+:5]};
        wire [5:0] dst = {dest_q[n+:5],|dest_q[n+:5]};
        wire [10:0] amount = src*({6'd0,opacity_q}+1'b1) + dst*(11'd31-{6'd0,opacity_q});
        assign write_data[n+:5] = mix_q ? amount[10:6] : source_q[n+:5];
        wire unused = &{1'b0,amount[5:0]};
    end
    // LCD reset starts on line zero, so rows zero and one have not
    // been built yet. Until a row is ready, show transparent GX and
    // use rear-plane ID and Z when it serves as an edge neighbor.
    logic [3:0] ready_rows;
    always_ff @(posedge clk) begin
        if (reset) ready_rows <= 0;
        else if (ce && line_cycle == 2124 && target < 192)
            ready_rows[build] <= 1;
    end
    wire [58:0] rear_cell = {{9{&rear[34:20]}},8'd0,rear};
    logic [3:0][30:0] left;
    for (genvar n=0; n<4; n++) begin : g_line
        wire render = build == n && line_cycle < 2124;
        wire [7:0] fetch_x = render ? pipe_data[LATENCY-2][29:22] : display_x;
        logic pending = 0;
        always_ff @(posedge clk) pending <= ce && build == n && (clear_row || paint);
        nds_video_raster_row storage (
            .clk, .read_en(ce || !render), .read_x(fetch_x), .q(taps[n]),
            .write_en(pending),
            .write_x, .data(write_data)
        );
        always_ff @(posedge clk) begin
            if (enabled_q) samples[n] <= ready_rows[n] ? taps[n] :
                {rear_cell[58:36],1'b0,rear[34:20],20'd0};
            if (ce) left[n] <= metadata(taps[n]);
        end
    end
    wire [8:0] sy = line_cycle < 2124 ? line : line == 262 ? 9'd0 : line + 9'd1;
    wire [1:0] row = sy[1:0];
    wire [58:0] center = samples[row];
    wire [30:0] border = metadata(rear_cell);
    wire [3:0][30:0] neighbor = {
        sx == 0   ? border : left[row],
        sx == 255 ? border : metadata(taps[row]),
        sy == 0   ? border : metadata(samples[row-2'd1]),
        sy == 191 ? border : metadata(samples[row+2'd1])};
    logic [3:0] farther, different, exterior;
    for (genvar n=0; n<4; n++) begin : g_neighbor
        assign farther[n] = neighbor[n][23:0] > {center[34:20],center[58:50]};
        assign different[n] = neighbor[n][29:24] != center[41:36];
        assign exterior[n] = !neighbor[n][30] || different[n];
    end
    assign mark = center[42] && !sx[8] && |(farther & different);
    // Ignore depth gradients within one opaque surface. A deeper
    // rear plane still exposes an edge even when it shares the ID.
    assign smooth_edge = center[42] && !sx[8] && !center[49] && center[48] && |(farther & exterior);

    // Retain the previous successful pixel, not a second depth buffer.
    // The building row cannot be visible. Only an opaque filled write
    // can expose a saved pixel, so clears need no second memory write.
    (* ramstyle = "M20K, no_rw_check" *) logic [19:0] backing [0:1023];
    logic [19:0] under_q;
    logic save;
    always_ff @(posedge clk) begin
        save <= !reset && ce && paint;
        under_q <= prior[19:0];
        if (save) backing[{build,write_x}] <= under_q;
        if (ce) under <= backing[{row,read_x[7:0]}];
    end
    // The first free edge after the read sees the center in taps.
    // Fetch fog density on that edge, before the right neighbor
    // replaces it. The off-screen flag still blanks the finished pixel.
    assign center_z = taps[row][34:20];
    assign center_rgb = taps[row][14:0];
    assign center_group = taps[row][41:39];
    assign coverage = taps[row][47:43];
    assign scanout = sx[8] ? 0 : {center[35],center[19:0]};
    wire unused = &{1'b0,center[47:43],z};
endmodule
