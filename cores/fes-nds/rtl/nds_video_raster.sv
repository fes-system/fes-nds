// SPDX-License-Identifier: GPL-3.0-or-later
// One line of Z/color storage is scanned out while the other is rendered.
// Test positive-area triangles at pixel centers. Triangle setup supplies
// a fixed-point reciprocal, avoiding per-pixel division.
module nds_video_raster (
    input  logic clk, reset, ce,
    input  logic [8:0] line,
    input  logic [11:0] line_cycle,
    input  logic [8:0] read_x,
    input  logic [8:0] list_length,
    output logic [7:0] list_index,
    input  logic [378:0] polygon,
    input  logic texturing,
    output logic compressed,
    output logic [2:0][18:2] tex_addr,
    input  logic [2:0][31:0] tex_data,
    input  logic [34:0] rear,
    input  logic blend,
    input  logic [4:0] threshold,
    output logic late,
    output logic [19:0] pixel
);
    localparam logic [2:0] IDLE=0, FETCH=1, SETUP=2, DRAW=3, DRAIN=4;
    logic [2:0] state;
    logic [4:0] drain;
    wire build = line != 262 && !line[0];
    wire [8:0] target = line == 262 ? 9'd0 : line + 9'd1;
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
    logic [2:0] covered;
    logic [2:0][15:0] weight_q;
    logic [1:0][15:0] weights;
    logic [2:0][29:0] attrib, attrib_q;
    logic equal_z, write_z;
    logic [4:0] alpha;
    logic [24:0] inverse;

    for (genvar n=0; n<3; n++) begin : g_edge
        localparam int P = (n+1)%3, Q = (n+2)%3;
        wire signed [9:0] dx = $signed({1'b0,vertex[Q][47:39]}) - $signed({1'b0,vertex[P][47:39]});
        wire signed [9:0] dy = $signed({1'b0,vertex[Q][38:30]}) - $signed({1'b0,vertex[P][38:30]});
        wire signed [10:0] u = $signed({1'b0,x_min,1'b1}) - $signed({1'b0,vertex[P][47:39],1'b0});
        wire signed [10:0] v = $signed({1'b0,target,1'b1}) - $signed({1'b0,vertex[P][38:30],1'b0});
        logic signed [20:0] delta;
        logic signed [10:0] stride;
        logic inclusive;
        always_ff @(posedge clk) begin
            if (ce && state == SETUP) begin
                delta <= dx * v - dy * u;
                stride <= -$signed({dy,1'b0});
                inclusive <= dy < 0 || (dy == 0 && dx > 0);
                attrib[n] <= vertex[n][29:0];
            end else if (ce && state == DRAW)
                delta <= delta + {{10{stride[10]}},stride};
        end
        assign covered[n] = delta > 0 || (delta == 0 && inclusive);
        // delta is twice the triangle sub-area. Reduce to unsigned Q1.15.
        if (n < 2) begin : g_weight
            wire [41:0] fraction = delta[16:0] * inverse;
            assign weights[n] = fraction[25:10];
            wire unused = &{1'b0,fraction};
        end
    end

    // Keep uniform colors and coplanar depths exact despite truncation.
    wire [15:0] third_weight = 16'd32768 - weights[0] - weights[1];
    wire intersects = target >= y_min && target < y_max && x_min < x_max &&
                      polygon[173:169] > threshold;
    wire last = {1'b0,list_index}+9'd1 == list_length;
    assign late = line_cycle == 2104 && state != IDLE && !(state == DRAIN && last);
    always_ff @(posedge clk) begin
        if (reset) begin
            state <= IDLE;
            list_index <= 0;
        end else if (ce) begin
            if (line_cycle == 255 && target < 192 && list_length != 0) begin
                list_index <= 0;
                state <= FETCH;
            end else if (line_cycle >= 2104)
                state <= IDLE;
            else case (state)
                FETCH: state <= SETUP;
                SETUP: begin
                    if (intersects) begin
                        state <= DRAW;
                        x <= x_min;
                        inverse <= polygon[168:144];
                        alpha <= polygon[173:169];
                        equal_z <= polygon[175];
                        write_z <= polygon[174];
                    end else begin
                        list_index <= list_index + 1'b1;
                        state <= last ? IDLE : FETCH;
                    end
                end
                DRAW: begin
                    x <= x + 1'b1;
                    if (x + 1'b1 == x_max) begin
                        // Finish all reads and depth updates before the
                        // next primitive can revisit this span.
                        drain <= 16;
                        state <= DRAIN;
                    end
                end
                DRAIN: begin
                    drain <= drain - 1'b1;
                    if (drain == 0) begin
                        list_index <= list_index + 1'b1;
                        state <= last ? IDLE : FETCH;
                    end
                end
                default: ;
            endcase
        end
    end

    logic valid_1, valid_2;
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
    logic [LATENCY-1:0][44:0] pipe_data;
    logic [LATENCY-1:0] pipe_valid;
    always_ff @(posedge clk) begin
        if (reset) pipe_valid <= 0;
        else if (ce) begin
            pipe_valid <= {pipe_valid[LATENCY-2:0],valid_2};
            pipe_data <= {pipe_data[LATENCY-2:0],
                           x_2,depth,equal_2,write_2,alpha_2,color};
        end
    end
    wire [44:0] fragment = pipe_data[LATENCY-1];
    wire [7:0] address = fragment[44:37];
    wire [14:0] new_z = fragment[36:22];
    wire equal_test = fragment[21];
    wire preserve = !fragment[20];
    logic [19:0] shaded;
    nds_video_texture sampler (
        .clk, .ce, .setup(state == SETUP),
        .vertex(polygon[334:176]), .weights(weight_q),
        .image(polygon[364:335]), .palette(polygon[377:365]),
        .enable(texturing), .decal(polygon[378]), .compressed,
        .tex_addr, .tex_data, .fragment(fragment[19:0]), .shaded
    );
    wire [4:0] opacity = shaded[19:15];
    wire [14:0] shaded_rgb = shaded[14:0];
    logic [1:0][34:0] samples;
    wire [34:0] prior = samples[build];
    wire [14:0] old_z = prior[34:20];
    wire [4:0] old_alpha = prior[19:15];
    wire [14:0] difference = new_z < old_z ? old_z - new_z : new_z - old_z;
    wire depth_pass = equal_test ? difference <= 1 : new_z < old_z;
    wire mix_on = blend && old_alpha != 0 && opacity < 31;
    wire [4:0] new_alpha = mix_on && old_alpha > opacity ? old_alpha : opacity;
    logic [14:0] mixed;
    for (genvar n=0; n<15; n+=5) begin : g_color
        wire [20:0] c = attrib_q[0][n+:5]*weight_q[0] +
                        attrib_q[1][n+:5]*weight_q[1] +
                        attrib_q[2][n+:5]*weight_q[2] + 21'd16384;
        always_ff @(posedge clk) if (ce) color[n+:5] <= c[19:15];
        wire [9:0] amount = shaded_rgb[n+:5]*({5'd0,opacity}+1'b1) +
                            prior[n+:5]*(10'd31-{5'd0,opacity});
        assign mixed[n+:5] = mix_on ? amount[9:5] : shaded_rgb[n+:5];
        wire unused = &{1'b0,c,amount};
    end
    always_ff @(posedge clk) begin
        if (reset) begin
            valid_1 <= 0;
            valid_2 <= 0;
        end else if (ce) begin
            valid_1 <= state == DRAW && &covered;
            attrib_q <= attrib;
            weight_q <= {third_weight,weights};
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

    for (genvar n=0; n<2; n++) begin : g_line
        logic [34:0] buffer [0:255];
        always_ff @(posedge clk) begin
            if (ce) begin
                samples[n] <= buffer[build == n && line_cycle < 2124 ?
                                     pipe_data[LATENCY-2][44:37] : read_x[7:0]];
                if (build == n && line_cycle < 256)
                    buffer[line_cycle[7:0]] <= rear;
                else if (build == n && pipe_valid[LATENCY-1] && depth_pass && opacity > threshold)
                    buffer[address] <= {preserve && opacity < 31 ? old_z : new_z, new_alpha, mixed};
            end
        end
    end
    logic transparent;
    always_ff @(posedge clk) if (ce) transparent <= read_x[8];
    wire [34:0] scanout = samples[line_cycle >= 2124 ? build : !build];
    assign pixel = transparent ? 0 : scanout[19:0];
    wire unused = &{1'b0,scanout[34:20],z};
endmodule
