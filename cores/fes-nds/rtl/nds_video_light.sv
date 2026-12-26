// SPDX-License-Identifier: GPL-3.0-or-later
// GBATEK DS 3D Lighting. The matrix unit emits signed Q12 components for
// LIGHT_VECTOR and NORMAL. Only a new NORMAL evaluates the active material.
module nds_video_light (
    input  logic clk, reset, ce, accept,
    input  logic [7:0] opcode,
    input  logic [31:0] param,
    input  logic [4:0] arg,
    input  logic [3:0] enabled,
    input  logic normal_ready, light_ready,
    input  logic [2:0][12:0] vector,
    output logic busy,
    output logic [14:0] color
);
    logic [2:0][12:0] normal;
    logic [3:0][2:0][12:0] directions;
    logic [3:0][14:0] light_color;
    logic [14:0] diffuse, ambient, specular, emission;
    logic use_table, uploaded;
    logic [1:0] vector_id;

    // Launch one enabled light per cycle. The command queue waits for all
    // contributions to reach the vertex color before accepting another op.
    logic [3:0] todo, pipe;
    wire [1:0] index = todo[0] ? 0 : todo[1] ? 1 : todo[2] ? 2 : 3;
    assign busy = |todo || |pipe;
    always_ff @(posedge clk) begin
        if (reset) begin
            diffuse <= 0;
            ambient <= 0;
            specular <= 0;
            emission <= 0;
            use_table <= 0;
            uploaded <= 0;
            directions <= 0;
            light_color <= 0;
            vector_id <= 0;
            normal <= 0;
            todo <= 0;
            pipe <= 0;
        end else if (ce) begin
            if (accept) case (opcode)
                'h30: begin
                    diffuse <= param[14:0];
                    ambient <= param[30:16];
                end
                'h31: begin
                    specular <= param[14:0];
                    emission <= param[30:16];
                    use_table <= param[15];
                end
                'h32: vector_id <= param[31:30];
                'h33: light_color[param[31:30]] <= param[14:0];
                'h34: if (&arg) uploaded <= 1;
                default: ;
            endcase
            if (light_ready) directions[vector_id] <= vector;
            if (normal_ready) normal <= vector;
            todo <= normal_ready ? enabled : todo & (todo - 1'b1);
            pipe <= {pipe[2:0],|todo};
        end
    end

    // Clamp a signed Q24 dot product to [0,1) and keep nine fraction bits.
    function automatic [8:0] level(input logic signed [27:0] q24);
        if (q24 <= 0) level = 0;
        else if (|q24[26:24]) level = '1;
        else level = q24[23:15];
    endfunction
    wire [2:0][12:0] dir = directions[index];
    logic signed [27:0] dot;
    // The view direction is always (0,0,-1). The negative half-vector dot
    // product can therefore share all three multiplies with diffuse lighting.
    wire signed [27:0] nz = {{3{normal[2][12]}},normal[2],12'd0};
    wire [8:0] half_level = level((dot + nz) >>> 1);
    logic [14:0] light0, light1;
    logic [8:0] diffuse1, diffuse2, linear2;
    logic [17:0] square1;
    (* ramstyle = "MLAB" *) logic [31:0] shine_ram [0:31];
    logic [31:0] shine_word;
    logic [1:0] lane;
    wire [8:0] shine2 = !use_table ? linear2 :
                        uploaded ? {shine_word[{lane,3'b000}+:8],1'b0} : 9'd0;
    always_ff @(posedge clk) begin
        if (ce) begin
            dot <= -($signed(dir[0]) * $signed(normal[0]) +
                     $signed(dir[1]) * $signed(normal[1]) +
                     $signed(dir[2]) * $signed(normal[2]));
            light0 <= light_color[index];

            diffuse1 <= level(dot);
            square1 <= half_level * half_level;
            light1 <= light0;

            if (accept && opcode == 'h34) shine_ram[arg] <= param;
            shine_word <= shine_ram[square1[17:13]];
            lane <= square1[12:11];
            linear2 <= square1[17:9];
            diffuse2 <= diffuse1;
        end
    end

    // Keep 14 fractional bits (light / 32 and level / 512) until the last
    // addition. Contributions are nonnegative, so saturation can be early.
    for (genvar n=0; n<15; n+=5) begin : g_channel
        logic [9:0] d2, s2, a2, a3;
        logic [18:0] d3, s3, acc;
        wire [20:0] sum = {2'd0,acc} + {2'd0,d3} + {2'd0,s3} + {2'd0,a3,9'd0};
        assign color[n+:5] = acc[18:14];
        always_ff @(posedge clk) begin
            if (ce) begin
                d2 <= diffuse[n+:5] * light1[n+:5];
                s2 <= specular[n+:5] * light1[n+:5];
                a2 <= ambient[n+:5] * light1[n+:5];

                d3 <= d2 * diffuse2;
                s3 <= s2 * shine2;
                a3 <= a2;
            end
            if (reset) acc <= {5'd31,14'd0};
            else if (ce) begin
                if (accept && (opcode == 'h20 || (opcode == 'h30 && param[15])))
                    acc <= {param[n+:5],14'd0};
                else if (normal_ready) acc <= {emission[n+:5],14'd0};
                else if (pipe[3]) acc <= |sum[20:19] ? '1 : sum[18:0];
            end
        end
    end
    wire unused = &{1'b0,square1[8:0]};
endmodule
