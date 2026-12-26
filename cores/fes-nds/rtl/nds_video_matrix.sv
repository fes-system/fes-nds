// SPDX-License-Identifier: GPL-3.0-or-later
// GBATEK DS 3D Matrix Load/Multiply, Vertex Lists, Tests. Row-vector
// fixed-point math. Reuse one four-term dot product for matrix products,
// clip-matrix maintenance and vertex transformation.
module nds_video_matrix (
    input  logic clk, reset, ce,
    input  logic accept,
    input  logic [7:0] opcode,
    input  logic [31:0] param,
    input  logic [4:0] arg,
    input  logic last, clear_error,
    input  logic [11:2] addr,
    output logic [31:0] rdata,
    output logic busy, stack_busy, test_busy, error_flag,
    output logic [4:0] stack_level,
    output logic proj_level,
    output logic vertex,
    output logic [33:0] point,
    input  logic [1:0] tex_mode,
    output logic [52:0] texture_vertex
);
    localparam logic [3:0] IDLE=0, LOAD=1, MULT=2, DIRECTION=3, CLIP=4,
        RESTORE=5, TRANSFORM=6, SETUP=7, DIVIDE=8, RESULT=9, TEX=10;
    typedef logic [15:0][31:0] matrix_t;
    typedef logic [3:0][31:0] vector_t;
    function automatic matrix_t identity();
        identity = 0;
        for (int i=0; i<16; i+=5) identity[i] = 4096;
    endfunction
    logic [3:0] state, step;
    logic [1:0] mode;
    logic [7:0] operation;
    matrix_t projection, position, direction, texture, clip, lhs, product;
    matrix_t saved_projection, saved_texture;
    logic [1023:0] stack [0:31];
    logic [1023:0] stack_q;
    logic [5:0] sp;
    vector_t coords, transformed, pos_result;
    logic [2:0][15:0] vec_result;
    logic [31:0] viewport;
    logic [15:0] vx, vy, vz;
    logic [1:0][15:0] texcoord, tex_origin;
    wire [5:0] after_pop = sp - param[5:0];
    wire [4:0] stack_addr = opcode == 'h11 ? sp[4:0] :
                            opcode == 'h12 ? after_pop[4:0] : param[4:0];
    wire modelview = mode == 1 || mode == 2;
    assign stack_level = sp[4:0];
    assign stack_busy = state == RESTORE;
    assign test_busy = busy && (operation == 'h71 || operation == 'h72);
    assign busy = state != IDLE;
    assign vertex = state == RESULT;
    always_ff @(posedge clk) begin
        if (ce && accept && modelview) begin
            if (opcode == 'h11 || opcode == 'h13)
                stack[stack_addr] <= {direction,position};
            stack_q <= stack[stack_addr];
        end
    end

    wire [3:0] vec_index = addr[5:2] + addr[5:2]/4'd3;
    always_comb begin
        rdata = 0;
        if (addr[11:6] == 6'h19) rdata = clip[addr[5:2]];
        if (addr[11:6] == 6'h1a && addr[5:2] < 9)
            rdata = direction[vec_index];
        if (addr[11:4] == 8'h62) rdata = pos_result[addr[3:2]];
        if (addr == 'h18c) rdata = vec_result[1:0];
        if (addr == 'h18d) rdata = {16'd0,vec_result[2]};
    end

    matrix_t rhs;
    vector_t row;
    always_comb begin
        case (mode)
            0: rhs = projection;
            3: rhs = texture;
            default: rhs = position;
        endcase
        row = lhs[step[3:2]*4 +: 4];
        if (state == DIRECTION) rhs = direction;
        if (state == CLIP) begin
            row = position[step[3:2]*4 +: 4];
            rhs = projection;
        end
        if (state == TEX) begin
            row = coords;
            if (operation != 'h22) row[3] = 0;
            rhs = texture;
        end
        if (state == TRANSFORM) begin
            row = coords;
            rhs = operation == 'h72 ? direction : clip;
        end
    end
    wire signed [63:0] total =
        $signed(row[0]) * $signed(rhs[{2'd0,step[1:0]}]) +
        $signed(row[1]) * $signed(rhs[{2'd1,step[1:0]}]) +
        $signed(row[2]) * $signed(rhs[{2'd2,step[1:0]}]) +
        $signed(row[3]) * $signed(rhs[{2'd3,step[1:0]}]);
    wire [31:0] value = total[43:12];
    matrix_t updated;
    always_comb begin
        updated = product;
        updated[step] = value;
        if (state == LOAD) updated = lhs;
    end

    logic [15:0] x, y, z;
    always_comb begin
        x = vx;
        y = vy;
        z = vz;
        case (opcode)
            'h23,'h71: begin
                if (!last) begin x = param[15:0]; y = param[31:16]; end
                else z = param[15:0];
            end
            'h24: begin
                x = {param[9:0],6'd0};
                y = {param[19:10],6'd0};
                z = {param[29:20],6'd0};
            end
            'h25: begin x = param[15:0]; y = param[31:16]; end
            'h26: begin x = param[15:0]; z = param[31:16]; end
            'h27: begin y = param[15:0]; z = param[31:16]; end
            'h28: begin
                x = vx + {{6{param[9]}},param[9:0]};
                y = vy + {{6{param[19]}},param[19:10]};
                z = vz + {{6{param[29]}},param[29:20]};
            end
            default: ;
        endcase
    end
    matrix_t incoming;
    wire [3:0] short_index = arg[3:0] + arg[3:0]/4'd3;
    always_comb begin
        incoming = arg == 0 ? identity() : lhs;
        case (opcode)
            'h16,'h18: incoming[arg[3:0]] = param;
            'h17,'h19,'h1a: incoming[short_index] = param;
            'h1b: incoming[{arg[1:0],arg[1:0]}] = param;
            'h1c: incoming[{2'd3,arg[1:0]}] = param;
            default: ;
        endcase
    end

    // Form (axis+w)/(2*w) with sixteen fractional bits. Reject vertices
    // outside the homogeneous volume. Edge clipping needs extra vertices.
    logic [2:0][31:0] rems;
    logic [2:0][15:0] fractions;
    logic [2:0] unity;
    logic good;
    wire [31:0] w = transformed[3];
    wire [31:0] denom = w << 1;
    // Keep 1/W in normalized form for perspective-correct interpolation.
    // The mantissa represents 2^exponent / W in unsigned Q1.15.
    logic [4:0] exponent;
    logic [31:0] w_rem;
    logic [15:0] mantissa;
    always_comb begin
        exponent = 0;
        for (int n=0; n<31; n++)
            if (w[n]) exponent = 5'(n);
    end
    assign texture_vertex = {exponent,mantissa,texcoord};
    logic [2:0][31:0] initial_rem;
    logic [2:0] valid_coord;
    logic [2:0][32:0] doubled;
    for (genvar n=0; n<3; n++) begin : g_axis
        assign initial_rem[n] = transformed[n] + w;
        assign valid_coord[n] = initial_rem[n] <= denom;
        assign doubled[n] = {rems[n],1'b0};
    end
    wire [8:0] width_px = {1'b0,viewport[23:16]} - {1'b0,viewport[7:0]} + 1'b1;
    wire [8:0] height_px = {1'b0,viewport[31:24]} - {1'b0,viewport[15:8]} + 1'b1;
    wire [24:0] x_scaled = fractions[0] * width_px;
    wire [24:0] y_scaled = fractions[1] * height_px;
    wire [8:0] screen_x = {1'b0,viewport[7:0]} + (unity[0] ? width_px : x_scaled[24:16]);
    wire [8:0] screen_y = 9'd192 - {1'b0,viewport[15:8]} - (unity[1] ? height_px : y_scaled[24:16]);
    assign point = {good,screen_x,screen_y,unity[2] ? 15'h7fff : fractions[2][15:1]};

    always_ff @(posedge clk) begin
        if (reset) begin
            state <= IDLE;
            mode <= 0;
            operation <= 0;
            step <= 0;
            projection <= identity();
            position <= identity();
            direction <= identity();
            texture <= identity();
            clip <= identity();
            viewport <= 32'hbfff0000;
            sp <= 0;
            proj_level <= 0;
            error_flag <= 0;
            texcoord <= 0;
            tex_origin <= 0;
            vx <= 0;
            vy <= 0;
            vz <= 0;
            pos_result <= 0;
            vec_result <= 0;
        end else if (ce) begin
            if (clear_error) begin
                error_flag <= 0;
                proj_level <= 0;
            end
            case (state)
                IDLE: if (accept) begin
                    step <= 0;
                    operation <= opcode;
                    case (opcode)
                        'h10: mode <= param[1:0];
                        'h11,'h13: begin
                            if (modelview) begin
                                if (stack_addr == 31 || (opcode == 'h11 && sp[5]))
                                    error_flag <= 1;
                                if (opcode == 'h11) sp <= sp + 1'b1;
                            end else if (mode == 0) begin
                                saved_projection <= projection;
                                if (opcode == 'h11) begin
                                    if (proj_level) error_flag <= 1;
                                    proj_level <= !proj_level;
                                end
                            end else saved_texture <= texture;
                        end
                        'h12,'h14: begin
                            state <= RESTORE;
                            if (modelview) begin
                                if (stack_addr == 31 || (opcode == 'h12 && after_pop[5]))
                                    error_flag <= 1;
                                if (opcode == 'h12) sp <= after_pop;
                            end else if (mode == 0 && opcode == 'h12) begin
                                if (!proj_level) error_flag <= 1;
                                proj_level <= !proj_level;
                            end
                        end
                        'h15,'h16,'h17,'h18,'h19,'h1a,'h1b,'h1c: begin
                            lhs <= incoming;
                            if (last) state <= (opcode <= 'h17) ? LOAD : MULT;
                        end
                        'h22: begin
                            tex_origin <= param;
                            texcoord <= param;
                            if (tex_mode == 1) begin
                                coords <= {32'd1,32'd1,{{16{param[31]}},param[31:16]},
                                           {{16{param[15]}},param[15:0]}};
                                state <= TEX;
                            end
                        end
                        'h23,'h24,'h25,'h26,'h27,'h28,'h71: begin
                            vx <= x; vy <= y; vz <= z;
                            if (last) begin
                                coords <= {32'd4096,{{16{z[15]}},z},{{16{y[15]}},y},{{16{x[15]}},x}};
                                state <= TRANSFORM;
                            end
                        end
                        'h21,'h72: begin
                            coords <= {32'd0,{{19{param[29]}},param[29:20],3'd0},
                                      {{19{param[19]}},param[19:10],3'd0},
                                      {{19{param[9]}},param[9:0],3'd0}};
                            if (opcode == 'h72) state <= TRANSFORM;
                            else if (tex_mode == 2) state <= TEX;
                        end
                        'h60: viewport <= param;
                        default: ;
                    endcase
                end
                RESTORE: begin
                    if (mode == 0) projection <= saved_projection;
                    else if (mode == 3) texture <= saved_texture;
                    else {direction,position} <= stack_q;
                    state <= CLIP;
                end
                LOAD,MULT,DIRECTION: begin
                    product[step] <= value;
                    step <= step + 1'b1;
                    if (step == 15 || state == LOAD) begin
                        state <= CLIP;
                        step <= 0;
                        if (mode == 0) projection <= updated;
                        else if (mode == 3) texture <= updated;
                        else if (state == DIRECTION) direction <= updated;
                        else begin
                            position <= updated;
                            if (mode == 2 && state == LOAD) direction <= updated;
                            else if (mode == 2 && operation != 'h1b) state <= DIRECTION;
                        end
                    end
                end
                CLIP: begin
                    clip[step] <= value;
                    step <= step + 1'b1;
                    if (step == 15) state <= IDLE;
                end
                TRANSFORM: begin
                    transformed[step[1:0]] <= value;
                    if (operation == 'h71) pos_result[step[1:0]] <= value;
                    if (operation == 'h72 && step < 3)
                        vec_result[step[1:0]] <= {{3{value[12]}},value[12:0]};
                    step <= step + 1'b1;
                    if (step == 3) begin
                        state <= operation >= 'h71 ? IDLE : tex_mode == 3 ? TEX : SETUP;
                        step <= 0;
                    end
                end
                TEX: begin
                    // Matrix entries use 12 fractional bits. The output is
                    // signed 12.4; source modes 2/3 add the TEXCOORD offset.
                    texcoord[step[0]] <= operation == 'h22 ? value[15:0] :
                                         value[23:8] + tex_origin[step[0]];
                    step <= step + 1'b1;
                    if (step == 1) state <= operation == 'h21 || operation == 'h22 ? IDLE : SETUP;
                end
                SETUP: begin
                    good <= &valid_coord && !w[31] && |w;
                    rems <= initial_rem;
                    w_rem <= 32'd1 << exponent;
                    for (int n=0; n<3; n++) unity[n] <= initial_rem[n] == denom;
                    step <= 0;
                    state <= DIVIDE;
                end
                DIVIDE: begin
                    mantissa <= {mantissa[14:0],w_rem >= w};
                    w_rem <= (w_rem - (w_rem >= w ? w : 0)) << 1;
                    for (int n=0; n<3; n++) begin
                        fractions[n] <= {fractions[n][14:0], doubled[n] >= {1'b0,denom}};
                        rems[n] <= doubled[n][31:0] - (doubled[n] >= {1'b0,denom} ? denom : 0);
                    end
                    step <= step + 1'b1;
                    if (step == 15) state <= RESULT;
                end
                default: state <= IDLE;
            endcase
        end
    end
    wire unused = &{1'b0,total,x_scaled[15:0],y_scaled[15:0]};
endmodule
