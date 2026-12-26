// SPDX-License-Identifier: GPL-3.0-or-later
// GBATEK DS 3D Matrix Load/Multiply, Vertex Lists, Tests. Row-vector
// fixed-point math. Reuse one four-term dot product for matrix products,
// clip-matrix maintenance and vertex transformation.
module nds_video_matrix (
    input  logic clk, reset, ce,
    input  logic accept, box_start,
    input  logic [2:0][15:0] box_corner,
    input  logic [7:0] opcode,
    input  logic [31:0] param,
    input  logic [4:0] arg,
    input  logic last, clear_error,
    input  logic [11:2] addr,
    output logic [31:0] rdata,
    output logic busy, stack_busy, test_busy, error_flag,
    output logic [4:0] stack_level,
    output logic proj_level,
    output logic vertex, normal_ready, light_ready,
    output logic [3:0][31:0] transformed,
    output logic [31:0] viewport, texcoord,
    input  logic [1:0] tex_mode
);
    localparam logic [3:0] IDLE=0, LOAD=1, MULT=2, DIRECTION=3, CLIP=4,
        RESTORE=5, TRANSFORM=6, RESULT=7, TEX=8, SAVE=9;
    // Declare the packed word arrays directly. Yosys 0.52 otherwise
    // indexes a typedef of these arrays one bit at a time.
    function automatic logic [511:0] identity();
        identity = 0;
        for (int i=0; i<16; i+=5) identity[i*32+:32] = 4096;
    endfunction
    logic [3:0] state, step;
    logic [1:0] mode;
    logic [7:0] operation;
    logic [15:0][31:0] projection, position, direction, texture, clip, lhs;
    logic [14:0][31:0] product;
    logic [15:0][31:0] saved_projection, saved_texture;
    logic [63:0] stack [0:511];
    logic [63:0] stack_q;
    logic [4:0] slot;
    logic [5:0] sp;
    logic [3:0][31:0] coords, pos_result;
    logic [2:0][15:0] vec_result;
    logic [15:0] vx, vy, vz;
    logic [1:0][15:0] tex_origin;
    wire [5:0] after_pop = sp - param[5:0];
    wire [4:0] stack_addr = opcode == 'h11 ? sp[4:0] :
                            opcode == 'h12 ? after_pop[4:0] : param[4:0];
    wire modelview = mode == 1 || mode == 2;
    assign stack_level = sp[4:0];
    wire restoring = operation == 'h12 || operation == 'h14;
    assign stack_busy = state == SAVE || state == RESTORE || (state == CLIP && restoring);
    assign test_busy = busy && (operation == 'h71 || operation == 'h72);
    assign busy = state != IDLE;
    assign vertex = state == RESULT;
    // At step 3 the first three components are already registered. A
    // direction has W=0, so translation never affects either light input.
    wire vector_done = state == TRANSFORM && step == 3;
    assign normal_ready = vector_done && operation == 'h21;
    assign light_ready = vector_done && operation == 'h32;
    // Transfer matching position and direction entries through one port.
    // Prime the first pair on POP/RESTORE acceptance. The FIFO head and
    // stack pointer may both change before the following enabled edge.
    wire [3:0] next_step = step + 4'd1;
    wire [8:0] stack_word = state == IDLE ? {stack_addr,4'd0} :
                            {slot,state == RESTORE ? next_step : step};
    always_ff @(posedge clk) begin
        if (ce && !reset) begin
            if (state == SAVE) stack[stack_word] <= {direction[step],position[step]};
            else stack_q <= stack[stack_word];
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

    logic [15:0][31:0] rhs;
    logic [3:0][31:0] row;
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
            rhs = operation == 'h72 || operation == 'h21 || operation == 'h32 ?
                  direction : clip;
        end
    end
    // nds_machine leaves at least one free clock between bus enables.
    // Register the products there and sum on the existing result edge.
    // Bits above 43 cannot affect value. Keep all fractional bits until
    // after the sum so carries across the binary point survive.
    logic [3:0][43:0] terms;
    for (genvar n=0; n<4; ++n) begin : dot
        always_ff @(posedge clk)
            if (!ce) terms[n] <= $signed(row[n]) * $signed(rhs[{n[1:0],step[1:0]}]);
    end
    wire [43:0] total = (terms[0] + terms[1]) + (terms[2] + terms[3]);
    wire [31:0] value = total[43:12];
    wire [31:0] result_word = state == RESTORE ? stack_q[31:0] : value;
    // All computed matrices arrive in order. The first fifteen words
    // are staged while the final one goes directly to the destination.
    wire [15:0][31:0] updated = state == LOAD ? lhs : {result_word,product};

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
    logic [15:0][31:0] incoming;
    logic [3:0] entry;
    wire [3:0] short_index = arg[3:0] + arg[3:0]/4'd3;
    always_comb begin
        case (opcode)
            'h17,'h19,'h1a: entry = short_index;
            'h1b: entry = {arg[1:0],arg[1:0]};
            'h1c: entry = {2'd3,arg[1:0]};
            default: entry = arg[3:0];
        endcase
        incoming = arg == 0 && state != RESTORE ? identity() : lhs;
        if (state == RESTORE || opcode != 'h15)
            incoming[state == RESTORE ? step : entry] = state == RESTORE ? stack_q[63:32] : param;
    end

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
            if (state == MULT || state == DIRECTION || state == RESTORE || state == CLIP)
                product <= {result_word,product[14:1]};
            if (clear_error) begin
                error_flag <= 0;
                proj_level <= 0;
            end
            case (state)
                IDLE: if (box_start) begin
                    step <= 0;
                    operation <= 'h70;
                    coords[3] <= 4096;
                    for (int i=0; i<3; i++)
                        coords[i] <= {{16{box_corner[i][15]}},box_corner[i]};
                    state <= TRANSFORM;
                end else if (accept) begin
                    step <= 0;
                    operation <= opcode;
                    case (opcode)
                        'h10: mode <= param[1:0];
                        'h11,'h13: begin
                            if (modelview) begin
                                slot <= stack_addr;
                                state <= SAVE;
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
                                slot <= stack_addr;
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
                        'h21,'h32,'h72: begin
                            coords <= {32'd0,{{19{param[29]}},param[29:20],3'd0},
                                      {{19{param[19]}},param[19:10],3'd0},
                                      {{19{param[9]}},param[9:0],3'd0}};
                            state <= TRANSFORM;
                        end
                        'h60: viewport <= param;
                        default: ;
                    endcase
                end
                SAVE: begin
                    step <= next_step;
                    if (step == 15) state <= IDLE;
                end
                RESTORE: if (modelview) begin
                    // Reuse product for position and lhs for direction.
                    // Position is private while the clip matrix is rebuilt.
                    lhs <= incoming;
                    step <= next_step;
                    if (step == 15) begin
                        position <= updated;
                        state <= CLIP;
                    end
                end else begin
                    if (mode == 0) projection <= saved_projection;
                    else texture <= saved_texture;
                    state <= CLIP;
                end
                LOAD,MULT,DIRECTION: begin
                    step <= next_step;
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
                    step <= next_step;
                    if (step == 15) begin
                        // Publish both MMIO matrices on the same edge.
                        clip <= updated;
                        if (restoring && modelview) direction <= lhs;
                        state <= IDLE;
                    end
                end
                TRANSFORM: begin
                    transformed[step[1:0]] <= value;
                    if (operation == 'h71) pos_result[step[1:0]] <= value;
                    if (operation == 'h72 && step < 3)
                        vec_result[step[1:0]] <= {{3{value[12]}},value[12:0]};
                    step <= step + 1'b1;
                    if (step == 3) begin
                        // Texture mode 2 uses the original NORMAL components
                        // in coords, independently of the lighting transform.
                        if (normal_ready) state <= tex_mode == 2 ? TEX : IDLE;
                        else if (light_ready || operation >= 'h71) state <= IDLE;
                        else state <= tex_mode == 3 && operation != 'h70 ? TEX : RESULT;
                        step <= 0;
                    end
                end
                TEX: begin
                    // Matrix entries use 12 fractional bits. The output is
                    // signed 12.4; source modes 2/3 add the TEXCOORD offset.
                    texcoord[{step[0],4'd0}+:16] <= operation == 'h22 ? value[15:0] :
                                         value[23:8] + tex_origin[step[0]];
                    step <= step + 1'b1;
                    if (step == 1) state <= operation == 'h21 || operation == 'h22 ? IDLE : RESULT;
                end
                default: state <= IDLE;
            endcase
        end
    end
    wire unused = &{1'b0,total};
endmodule
