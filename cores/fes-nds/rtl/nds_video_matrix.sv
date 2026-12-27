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
    logic [3:0] state, step;
    logic [1:0] mode;
    logic [7:0] operation;

    // Projection and texture each have current, saved and working slots.
    // PUSH/STORE may alias the first two. Never overwrite either until
    // the entire replacement has been computed. Tag 3 denotes identity.
    // Saved values survive a warm reset just like the modelview stack.
    logic [1:0] projection, texture;
    logic [1:0] saved_projection = 0, saved_texture = 0;
    logic proj_short, tex_short;
    logic saved_proj_short = 0, saved_tex_short = 0;
    function automatic logic [1:0] spare(input logic [1:0] live, saved);
        if (live != 0 && saved != 0) spare = 0;
        else if (live != 1 && saved != 1) spare = 1;
        else spare = 2;
    endfunction
    wire [1:0] new_proj = spare(projection,saved_projection);
    wire [1:0] new_tex = spare(texture,saved_texture);
    // Position, direction and clip each have two slots. Reset and short
    // loads synthesize identity entries without clearing the memories.
    logic position, direction, clip;
    logic pos_identity, dir_identity, clip_identity;
    logic pos_short, dir_short;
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
    wire [3:0] next_step = step + 4'd1;
    logic [3:0] entry;
    wire [3:0] short_index = arg[3:0] + arg[3:0]/4'd3;
    always_comb begin
        case (opcode)
            'h17,'h19,'h1a: entry = short_index;
            'h1b: entry = {arg[1:0],arg[1:0]};
            'h1c: entry = {2'd3,arg[1:0]};
            default: entry = arg[3:0];
        endcase
    end

    // Stream each operand or result into its inactive slot. The two
    // right-hand banks allow a simultaneous position/direction transfer
    // for LOAD, SAVE and RESTORE. Column reads supply the four multipliers.
    // A slots 0..2 and 4..6 hold projection and texture, 3/7 direction.
    // B slots 0/1 hold position and 2/3 clip. Each row has its own RAM.
    wire command = state == IDLE && accept && !box_start;
    wire loading = command && (opcode == 'h16 || opcode == 'h17);
    wire operand = command && opcode >= 'h18 && opcode <= 'h1c;
    wire writing = loading || state == MULT;
    wire wr_pos = modelview && (writing || state == RESTORE);
    wire wr_dir = (loading && mode == 2) || state == DIRECTION ||
                  (state == RESTORE && modelview);
    wire wr_aux = writing && !modelview;
    wire [3:0] index = state == IDLE ? entry : step;
    wire [31:0] value;
    wire [31:0] input_a = loading ? param : state == RESTORE ? stack_q[63:32] : value;
    wire [31:0] input_b = loading ? param : state == RESTORE ? stack_q[31:0] : value;
    wire [2:0] dst_a = wr_dir ? {!direction,2'd3} :
                       mode == 0 ? {1'b0,new_proj} : {1'b1,new_tex};
    wire [1:0] dst_b = wr_pos ? {1'b0,!position} : {1'b1,!clip};
    wire vector_op = operation == 'h72 || operation == 'h21 || operation == 'h32;
    wire use_dir = state == DIRECTION || state == SAVE || (state == TRANSFORM && vector_op);
    wire use_tex = state == TEX || (state == MULT && mode == 3);
    wire use_clip = state == TRANSFORM && !vector_op;
    wire constant_a = use_dir ? dir_identity || (dir_short && step[1:0] == 3) :
                      use_tex ? texture == 3 || (tex_short && step[1:0] == 3) :
                                projection == 3 || (proj_short && step[1:0] == 3);
    wire constant_b = use_clip ? clip_identity : pos_identity || (pos_short && step[1:0] == 3);

    logic [3:0][31:0] col_a, col_b;
    wire [1:0] dst_row = operand ? 2'd2 : {1'b0,!position};

    // Fetch on the preceding bus enable. The intervening free clock
    // still registers the products, so command latency is unchanged.
    // On a transition to a new operation its first column and row are 0.
    wire [3:0] read_step = state == IDLE || state == LOAD ||
                           (state == RESTORE && !modelview) ||
                           (state == TRANSFORM && step == 3) ? 4'd0 : next_step;
    wire start_direction = state == MULT && step == 15 && mode == 2 && operation != 'h1b;
    wire start_clip = state == LOAD || (state == RESTORE && (!modelview || step == 15)) ||
                      ((state == MULT || state == DIRECTION) && step == 15 && !start_direction);
    wire [1:0] read_pos = {1'b0,position ^ (modelview && state != DIRECTION)};
    wire [1:0] src_row = start_clip ? read_pos : state == CLIP ? {1'b0,position} : 2'd2;
    wire read_clip = state == IDLE ? box_start || opcode == 'h71 ||
                     (opcode >= 'h23 && opcode <= 'h28) : use_clip;
    wire [1:0] src_b = read_clip ? {1'b1,clip} : {1'b0,position};
    logic [2:0] src_a;
    always_comb begin
        src_a = use_dir ? {direction,2'd3} :
                use_tex ? {1'b1,texture} : {1'b0,projection};
        if (state == IDLE) begin
            case (opcode)
                'h11,'h13,'h21,'h32,'h72: src_a = {direction,2'd3};
                'h22: src_a = {1'b1,texture};
                default: src_a = mode == 3 ? {1'b1,texture} : {1'b0,projection};
            endcase
        end else if (state == TRANSFORM && step == 3) src_a = {1'b1,texture};
        else if (start_direction) src_a = {direction,2'd3};
        else if (start_clip) begin
            src_a = {1'b0,projection};
            if (mode == 0) src_a = {1'b0,state == RESTORE ? saved_projection : new_proj};
        end
    end
    logic [3:0][43:0] terms;
    for (genvar n=0; n<4; ++n) begin : dot
        // A live multiply reads its active slot or its distinct operand
        // buffer. At a handoff, the last write (row 3, or the end of a
        // short operand) cannot collide with the first useful read.
        (* ramstyle = "MLAB, no_rw_check" *) logic [31:0] a [0:31];
        (* ramstyle = "MLAB, no_rw_check" *) logic [31:0] b [0:15];
        // Position is also a left operand for the clip rebuild. Keep
        // a transposed copy beside the incoming multiply operand.
        (* ramstyle = "MLAB, no_rw_check" *) logic [31:0] left [0:15];
        logic [31:0] a_q, b_q, left_q;
        always_ff @(posedge clk) begin
            if (ce && !reset) begin
                a_q <= a[{src_a,read_step[1:0]}];
                b_q <= b[{src_b,read_step[1:0]}];
                left_q <= left[{src_row,read_step[3:2]}];
                if ((wr_aux || wr_dir) && index[3:2] == n)
                    a[{dst_a,index[1:0]}] <= input_a;
                if ((wr_pos || state == CLIP) && index[3:2] == n)
                    b[{dst_b,index[1:0]}] <= input_b;
                if ((operand || wr_pos) && index[1:0] == n)
                    left[{dst_row,index[3:2]}] <= operand ? param : input_b;
            end
        end
        wire [31:0] column_unit = step[1:0] == n ? 4096 : 0;
        assign col_a[n] = constant_a ? column_unit : a_q;
        assign col_b[n] = constant_b ? column_unit : b_q;
        wire [31:0] rhs = use_clip || (state == MULT && modelview) ? col_b[n] : col_a[n];
        wire [31:0] row_unit = step[3:2] == n ? 4096 : 0;
        logic [31:0] row;
        logic row_default;
        always_comb begin
            if (state == CLIP) row_default = pos_identity || (pos_short && n == 3);
            else case (operation)
                'h19: row_default = n == 3;
                'h1a: row_default = n == 3 || step[3:2] == 3;
                'h1b: row_default = n == 3 || step[3:2] != n;
                'h1c: row_default = n == 3 || step[3:2] != 3;
                default: row_default = 0;
            endcase
            row = row_default ? row_unit : left_q;
            if (state == TRANSFORM || state == TEX) row = coords[n];
            if (n == 3 && state == TEX && operation != 'h22) row = 0;
        end
        // One free clock between bus enables. Keep fractional carries
        // through the sum, discarding only bits above bit 43.
        always_ff @(posedge clk)
            if (!ce) terms[n] <= $signed(row) * $signed(rhs);
    end
    wire [43:0] total = (terms[0] + terms[1]) + (terms[2] + terms[3]);
    assign value = total[43:12];

    // Transfer matching position and direction entries through one port.
    // Prime the first pair on POP/RESTORE acceptance.
    wire [8:0] stack_word = state == IDLE ? {stack_addr,4'd0} :
                            {slot,state == RESTORE ? next_step : step};
    always_ff @(posedge clk) begin
        if (ce && !reset) begin
            if (state == SAVE) stack[stack_word] <= {col_a[step[3:2]],col_b[step[3:2]]};
            else stack_q <= stack[stack_word];
        end
    end

    // A separate read port exposes only committed matrices to MMIO,
    // including throughout RESTORE while both replacements are built.
    // Each write targets the opposite slot from that matrix's read.
    (* ramstyle = "MLAB, no_rw_check" *) logic [31:0] readback [0:63];
    always_ff @(posedge clk)
        if (ce && !reset && (wr_dir || state == CLIP))
            readback[{wr_dir,wr_dir ? !direction : !clip,index}] <= wr_dir ? input_a : input_b;
    wire [3:0] vec_index = addr[5:2] + addr[5:2]/4'd3;
    wire read_dir = addr[11:6] == 6'h1a;
    wire [3:0] word_index = read_dir ? vec_index : addr[5:2];
    wire [31:0] rd_word = readback[{read_dir,read_dir ? direction : clip,word_index}];
    always_comb begin
        rdata = 0;
        if (addr[11:6] == 6'h19 || (read_dir && addr[5:2] < 9)) begin
            rdata = rd_word;
            if (read_dir ? dir_identity : clip_identity)
                rdata = word_index[3:2] == word_index[1:0] ? 4096 : 0;
        end
        if (addr[11:4] == 8'h62) rdata = pos_result[addr[3:2]];
        if (addr == 'h18c) rdata = vec_result[1:0];
        if (addr == 'h18d) rdata = {16'd0,vec_result[2]};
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
    wire identity_load = state == LOAD && operation == 'h15;
    wire short_load = state == LOAD && operation == 'h17;
    always_ff @(posedge clk) begin
        if (reset) begin
            state <= IDLE;
            mode <= 0;
            operation <= 0;
            step <= 0;
            projection <= 3;
            texture <= 3;
            position <= 0;
            direction <= 0;
            clip <= 0;
            pos_identity <= 1;
            dir_identity <= 1;
            clip_identity <= 1;
            proj_short <= 0;
            tex_short <= 0;
            pos_short <= 0;
            dir_short <= 0;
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
                                saved_proj_short <= proj_short;
                                if (opcode == 'h11) begin
                                    if (proj_level) error_flag <= 1;
                                    proj_level <= !proj_level;
                                end
                            end else begin
                                saved_texture <= texture;
                                saved_tex_short <= tex_short;
                            end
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
                    step <= next_step;
                    if (step == 15) begin
                        position <= !position;
                        pos_identity <= 0;
                        pos_short <= 0;
                        state <= CLIP;
                    end
                end else begin
                    if (mode == 0) begin
                        projection <= saved_projection;
                        proj_short <= saved_proj_short;
                    end else begin
                        texture <= saved_texture;
                        tex_short <= saved_tex_short;
                    end
                    state <= CLIP;
                end
                LOAD,MULT,DIRECTION: begin
                    step <= next_step;
                    if (step == 15 || state == LOAD) begin
                        state <= CLIP;
                        step <= 0;
                        if (mode == 0) begin
                            projection <= identity_load ? 2'd3 : new_proj;
                            proj_short <= short_load;
                        end else if (mode == 3) begin
                            texture <= identity_load ? 2'd3 : new_tex;
                            tex_short <= short_load;
                        end else if (state != DIRECTION) begin
                            position <= !position;
                            pos_identity <= identity_load;
                            pos_short <= short_load;
                            if (start_direction) state <= DIRECTION;
                        end
                        if (state == DIRECTION || (mode == 2 && state == LOAD)) begin
                            direction <= !direction;
                            dir_identity <= identity_load;
                            dir_short <= short_load;
                        end
                    end
                end
                CLIP: begin
                    step <= next_step;
                    if (step == 15) begin
                        clip <= !clip;
                        clip_identity <= 0;
                        if (restoring && modelview) begin
                            direction <= !direction;
                            dir_identity <= 0;
                            dir_short <= 0;
                        end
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
    wire unused = &{1'b0,total,arg[4]};
endmodule
