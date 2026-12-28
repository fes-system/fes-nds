// SPDX-License-Identifier: GPL-3.0-or-later
// GBATEK DS 3D Vertex Lists, Clipping and Polygon Attributes.
// Keep convex polygons intact through all six homogeneous half-spaces.
// A plane consumes the old vertices from the head of a circular queue,
// appending intersections and surviving endpoints at the tail. A quad
// can grow to ten vertices. Only then divide by W and emit a triangle fan.
module nds_video_3d_clip (
    input  logic clk, reset, ce, spare,
    input  logic begin_list, vertex, far_enable, box_active, w_buffer,
    output logic face_hit,
    input  logic [1:0] kind,
    input  logic [3:0][31:0] transformed,
    input  logic [31:0] texcoord, viewport,
    input  logic [14:0] color,
    output logic busy, valid, first, repeated,
    output logic [3:0] added,
    output logic [31:0] nearest_w,
    output logic [2:0][18:0] subpixel,
    input  logic ready, prior_counted,
    output logic [2:0][110:0] triangle
);
    localparam logic [3:0] IDLE=0, LOAD=1, SELECT=2, EDGE=3, RATIO=4,
        INTERPOLATE=5, EMIT=6, COPY=7, PROJECT=8, DIVIDE=9, RESULT=10;
    localparam int PRECISION = 24;
    typedef logic [174:0] vertex_t; // RGB, T, S, W, Z, Y, X
    logic [3:0] state, rd, wr, remaining, position;
    logic [4:0] step;
    logic [2:0] plane;
    logic [1:0] n;
    logic flip, joined, reuse_pair, check_pair;
    logic [3:0][174:0] source;
    vertex_t previous, tail, head, intersection;
    // At only 16 entries, the full vertex width would occupy five M20Ks.
    (* ramstyle = "MLAB" *) vertex_t queue [0:15];
    wire [3:0] size = wr - rd;
    wire [1:0] load_index = position[1:0] ^ {1'b0,position[1] ? kind == 3 : flip};
    wire [174:0] incoming = source[load_index];
    wire [174:0] pushed = state == LOAD ? incoming : state == EMIT ? intersection : head;
    assign busy = state != IDLE;
    assign valid = state == RESULT && position >= 2;
    assign first = position == 2;

    logic [5:0] outside, any_out, all_out;
    // BOX_TEST only needs to know whether a face survives all planes.
    // Avoid projection and list emission for test geometry.
    assign face_hit = box_active && state == SELECT && size >= 3 && ~|all_out &&
                      (far_enable || !any_out[1]) && (plane == 6 || ~|any_out);

    // Plane order Z, Y, X. Negative distance means outside. Distances
    // need the guard bit even though the original coordinates are 32-bit.
    function automatic signed [32:0] distance(input logic [127:0] p, input logic [2:0] side);
        logic signed [31:0] axis, w;
        begin
            axis = side[2] ? p[31:0] : side[1] ? p[63:32] : p[95:64];
            w = p[127:96];
            distance = side[0] ? w - axis : w + axis;
        end
    endfunction
    for (genvar i=0; i<6; i++) begin : g_outside
        assign outside[i] = distance(incoming[127:0],3'(i)) < 0;
    end
    wire signed [32:0] d0 = distance(previous[127:0],plane);
    wire signed [32:0] d1 = distance(head[127:0],plane);
    // Endpoints exactly on a plane are emitted by COPY only.
    wire crosses = (d0 > 0 && d1 < 0) || (d0 < 0 && d1 > 0);
    wire pop = state == COPY || (state == RESULT && (!valid || ready));
    wire push = state == LOAD || state == EMIT || (state == COPY && d1 >= 0);
    always_ff @(posedge clk) begin
        if (ce) begin
            head <= queue[rd + {3'd0,pop}];
            if (push) begin
                queue[wr] <= pushed;
                tail <= pushed;
            end
        end
    end

    // Always walk from the inside endpoint to the outside endpoint so
    // adjacent faces traversing the same edge generate identical cuts.
    logic [32:0] divisor, remainder;
    logic [PRECISION-1:0] fraction;
    wire [33:0] doubled = {remainder,1'b0};
    wire ratio_bit = doubled >= {1'b0,divisor};
    function automatic signed [31:0] component(input vertex_t p, input logic [3:0] field);
        case (field)
            0,1,2,3: component = p[{1'b0,field[1:0],5'd0}+:32];
            4: component = {{16{p[143]}},p[143:128]};
            5: component = {{16{p[159]}},p[159:144]};
            6: component = {27'd0,p[164:160]};
            7: component = {27'd0,p[169:165]};
            default: component = {27'd0,p[174:170]};
        endcase
    endfunction
    wire signed [31:0] p0 = component(d0 < 0 ? head : previous,step[3:0]);
    wire signed [31:0] p1 = component(d0 < 0 ? previous : head,step[3:0]);
    wire signed [32:0] delta = p1 - p0;
    wire signed [57:0] product = delta * $signed({1'b0,fraction});
    wire [31:0] value = p0 + product[PRECISION+:32] + {31'd0,product[PRECISION-1]};
    wire [31:0] boundary = plane[0] ? value : -value;

    // Viewport projection and normalized reciprocal W for the texture unit.
    wire [31:0] w = head[127:96];
    wire [31:0] denom = w << 1;
    logic [2:0][31:0] rems;
    logic [2:0][15:0] fractions;
    logic [2:0] unity;
    logic [4:0] exponent;
    logic [31:0] w_rem;
    logic [15:0] mantissa;
    always_comb begin
        exponent = 0;
        for (int i=0; i<31; i++) if (w[i]) exponent = 5'(i);
    end
    logic [2:0][32:0] twice;
    for (genvar i=0; i<3; i++) begin : g_twice
        assign twice[i] = {rems[i],1'b0};
    end
    wire [8:0] width_px = {1'b0,viewport[23:16]} - {1'b0,viewport[7:0]} + 1'b1;
    wire [8:0] height_px = {1'b0,viewport[31:24]} - {1'b0,viewport[15:8]} + 1'b1;
    wire [24:0] x_scaled = fractions[0] * width_px;
    wire [24:0] y_scaled = fractions[1] * height_px;
    wire [8:0] x = {1'b0,viewport[7:0]} + (unity[0] ? width_px : x_scaled[24:16]);
    wire [8:0] y = 9'd192 - {1'b0,viewport[15:8]} - (unity[1] ? height_px : y_scaled[24:16]);
    wire [14:0] z = unity[2] ? 15'h7fff : fractions[2][15:1];
    // Keep the low nine bits until the fan can distinguish a flat W
    // from a gradient wholly inside one fog interval.
    wire [23:0] linear_w = |w[31:24] ? 24'hffffff : w[23:0];
    wire [110:0] screen = {linear_w[8:0],exponent,mantissa,head[159:128],!w[31] && |w,x,y,
                           w_buffer ? linear_w[23:9] : z,head[174:160]};
    // Keep nine fractional bits of viewport X,Y before the Y reversal.
    // Unity is an exact integer boundary. Clipping can introduce rounded
    // intersections, so leave their subpixel winding indeterminate.
    wire exact_x = unity[0] || !(|{rems[0],x_scaled[6:0]});
    wire exact_y = unity[1] || !(|{rems[1],y_scaled[6:0]});
    wire [18:0] fine = |any_out ? 19'd0 :
        {exact_x && exact_y, unity[0] ? 9'd0 : x_scaled[15:7],
                             unity[1] ? 9'd0 : y_scaled[15:7]};
    logic [110:0] origin, prior;
    assign triangle = {screen,prior,origin};

    // Both divides start with step zero on the free clock after an
    // enabled edge. Run the even step there and the odd step on ce.
    // Both last steps are odd, so only ce can advance the state,
    // consume a vertex or expose a result to the next stage.
    wire divide_step = spare && !step[0] && (state == RATIO || state == DIVIDE);
    always_ff @(posedge clk) begin
        if (reset) begin
            state <= IDLE;
            n <= 0;
            flip <= 0;
            joined <= 0;
        end else if (ce || divide_step) begin
            if (pop) rd <= rd + 1'b1;
            if (push) wr <= wr + 1'b1;
            // Compare original XYZW pairs on the first walk around
            // the face. Both paths start with the closing edge. Later
            // passes may introduce coincident cuts on ordinary faces.
            if (check_pair && (state == EDGE || state == PROJECT) &&
                previous[127:0] == head[127:0]) repeated <= 1;
            case (state)
                IDLE: begin
                    if (begin_list) begin
                        n <= 0;
                        flip <= 0;
                        joined <= 0;
                    end else if (vertex) begin
                        source[n] <= {color,texcoord,transformed};
                        n <= n + 1'b1;
                        if (n == {1'b1,kind[0]}) begin
                            state <= LOAD;
                            rd <= 0;
                            wr <= 0;
                            position <= 0;
                            plane <= 0;
                            any_out <= 0;
                            all_out <= '1;
                            // A culled face still supplies strip coordinates,
                            // but GX allocated no vertex RAM for that pair.
                            check_pair <= !kind[0];
                            repeated <= 0;
                            reuse_pair <= joined && prior_counted;
                            joined <= 0;
                        end
                    end
                end
                LOAD: begin
                    any_out <= any_out | outside;
                    all_out <= all_out & outside;
                    position <= position + 1'b1;
                    if (position[1:0] == {1'b1,kind[0]}) begin
                        if (kind[1]) begin
                            source[0] <= kind[0] ? source[2] : source[1];
                            source[1] <= kind[0] ? source[3] : source[2];
                            flip <= !kind[0] && !flip;
                            n <= 2;
                        end else n <= 0;
                        state <= SELECT;
                    end
                end
                SELECT: begin
                    if (face_hit || size < 3 || |all_out || (!far_enable && any_out[1]))
                        state <= IDLE;
                    else if (plane == 6 || ~|any_out) begin
                        added <= size - (reuse_pair && ~|any_out ? 4'd2 : 4'd0);
                        joined <= kind[1] && ~|any_out;
                        position <= 0;
                        previous <= tail;
                        state <= PROJECT;
                    end else if (any_out[plane]) begin
                        remaining <= size;
                        previous <= tail;
                        state <= EDGE;
                    end else plane <= plane + 1'b1;
                end
                EDGE: begin
                    if (crosses) begin
                        remainder <= d0 < 0 ? d1 : d0;
                        divisor <= d0 < 0 ? d1 - d0 : d0 - d1;
                        step <= 0;
                        state <= RATIO;
                    end else state <= COPY;
                end
                RATIO: begin
                    remainder <= doubled[32:0] - (ratio_bit ? divisor : 0);
                    fraction <= {fraction[PRECISION-2:0],ratio_bit};
                    step <= step + 1'b1;
                    if (step == 5'(PRECISION-1)) begin
                        step <= 0;
                        state <= INTERPOLATE;
                    end
                end
                INTERPOLATE: begin
                    case (step)
                        0,1,2: intersection[{1'b0,step[1:0],5'd0}+:32] <= value;
                        3: begin
                            // Snap the clipped component to +/-W exactly.
                            intersection[127:96] <= value;
                            if (plane[2]) intersection[31:0] <= boundary;
                            else if (plane[1]) intersection[63:32] <= boundary;
                            else intersection[95:64] <= boundary;
                        end
                        4: intersection[143:128] <= value[15:0];
                        5: intersection[159:144] <= value[15:0];
                        6: intersection[164:160] <= value[4:0];
                        7: intersection[169:165] <= value[4:0];
                        8: intersection[174:170] <= value[4:0];
                        default: ;
                    endcase
                    step <= step + 1'b1;
                    if (step == 8) state <= EMIT;
                end
                EMIT: state <= COPY;
                COPY: begin
                    previous <= head;
                    remaining <= remaining - 1'b1;
                    if (remaining == 1) begin
                        check_pair <= 0;
                        plane <= plane + 1'b1;
                        state <= SELECT;
                    end else state <= EDGE;
                end
                PROJECT: begin
                    previous <= head;
                    // Retain full precision for the inclusive 1-dot
                    // cutoff. The last fan triangle sees every vertex.
                    if (position == 0 || w < nearest_w) nearest_w <= w;
                    w_rem <= 32'd1 << exponent;
                    for (int i=0; i<3; i++) begin
                        rems[i] <= head[i*32+:32] + w;
                        unity[i] <= head[i*32+:32] == w;
                    end
                    step <= 0;
                    state <= DIVIDE;
                end
                DIVIDE: begin
                    mantissa <= {mantissa[14:0],w_rem >= w};
                    w_rem <= (w_rem - (w_rem >= w ? w : 0)) << 1;
                    for (int i=0; i<3; i++) begin
                        fractions[i] <= {fractions[i][14:0], twice[i] >= {1'b0,denom}};
                        rems[i] <= twice[i][31:0] - (twice[i] >= {1'b0,denom} ? denom : 0);
                    end
                    step <= step + 1'b1;
                    if (step == 15) state <= RESULT;
                end
                RESULT: if (!valid || ready) begin
                    // GX consumes these registered positions in AREA, one
                    // enable after accepting this triangle.
                    if (position == 0) begin
                        origin <= screen;
                        subpixel[0] <= fine;
                    end else begin
                        prior <= screen;
                        subpixel[1] <= subpixel[2];
                        subpixel[2] <= fine;
                    end
                    position <= position + 1'b1;
                    state <= size == 1 ? IDLE : PROJECT;
                end
                default: state <= IDLE;
            endcase
        end
    end
    wire unused = &{1'b0,product};
endmodule
