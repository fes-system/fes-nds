// SPDX-License-Identifier: GPL-3.0-or-later
// Sprite evaluation runs one scanline ahead. Each physical line buffer has
// one read and one write port. A smaller priority wins, then lower OAM index.
module nds_video_obj #(
    parameter bit SUB = 0
) (
    input  logic clk, reset, ce,
    input  logic [11:0] line_cycle,
    input  logic [8:0] line,
    input  logic [7:0] dot,
    input  logic [3:0] next_my,
    input  logic block_start, latch_dot,
    input  logic [31:0] display,
    input  logic powered, oam, write,
    input  logic [9:2] addr,
    input  logic [31:0] wdata,
    input  logic [1:0] half_en,
    output logic [31:0] rdata,
    output logic [18:2] obj_addr,
    input  logic [31:0] obj_data,
    output logic [25:0] pixel
);
    localparam logic [2:0] IDLE=0, LOOKUP=1, ATTR=2, MATRIX=3, DRAW=4;
    logic [2:0] state;
    logic [63:0] entries [0:127];
    logic [63:0] fetched, cpu_q;
    logic [6:0] number;
    logic [47:0] attr;
    logic [2:0] matrix_step;
    logic [3:0][15:0] matrix;
    wire [6:0] fetch_number = state == MATRIX ? {attr[29:25], matrix_step[1:0]} : number;
    wire [7:0] next_y = line == 262 ? 8'd0 : line[7:0] + 8'd1;
    wire [7:0] sample_y = fetched[12] ? next_y - {4'd0,next_my} : next_y;
    wire [7:0] row = sample_y - fetched[7:0];
    wire affine = attr[8];
    wire bitmap = attr[11:10] == 3;
    wire eight = attr[13];

    always_ff @(posedge clk) begin
        if (ce) begin
            if (oam && powered && write) begin
                if (half_en[0] && !addr[2]) entries[addr[9:3]][15:0] <= wdata[15:0];
                if (half_en[1] && !addr[2]) entries[addr[9:3]][31:16] <= wdata[31:16];
                if (half_en[0] && addr[2]) entries[addr[9:3]][47:32] <= wdata[15:0];
                if (half_en[1] && addr[2]) entries[addr[9:3]][63:48] <= wdata[31:16];
            end
            cpu_q <= entries[addr[9:3]];
            fetched <= entries[fetch_number];
        end
    end
    assign rdata = powered ? (addr[2] ? cpu_q[63:32] : cpu_q[31:0]) : 0;

    // Width and height as log2(pixel count), indexed by shape and size.
    logic [2:0] w, h, width_log, height_log;
    always_comb begin
        case ({fetched[15:14],fetched[31:30]})
            4: {w,h} = {3'd4,3'd3};
            5: {w,h} = {3'd5,3'd3};
            6: {w,h} = {3'd5,3'd4};
            7: {w,h} = {3'd6,3'd5};
            8: {w,h} = {3'd3,3'd4};
            9: {w,h} = {3'd3,3'd5};
            10: {w,h} = {3'd4,3'd5};
            11: {w,h} = {3'd5,3'd6};
            default: begin
                w = 3'd3 + {1'b0,fetched[31:30]};
                h = w;
            end
        endcase
    end
    logic [7:0] u, v;
    wire [7:0] width_px = 8'd1 << width_log;
    wire [7:0] height_px = 8'd1 << height_log;
    wire [7:0] span = width_px << (affine && attr[9]);
    wire [7:0] rise = height_px << (affine && attr[9]);
    wire [8:0] dest = attr[24:16] + {1'b0,u};
    wire last = u + 8'd1 == span;
    wire active = state == DRAW && !dest[8] && display[12] && powered && line_cycle < 2122;

    always_ff @(posedge clk) begin
        if (reset) begin
            state <= IDLE;
            number <= 0;
        end else if (ce) begin
            if (line_cycle == 255 && (line < 191 || line == 262)) begin
                state <= LOOKUP;
                number <= 0;
            end else if (line_cycle >= 2122) state <= IDLE;
            else case (state)
                LOOKUP: state <= ATTR;
                ATTR: begin
                    if (fetched[9:8] == 2 || fetched[15:14] == 3 ||
                        row >= (8'd1 << (h + {2'd0, &fetched[9:8]}))) begin
                        state <= number == 127 ? IDLE : LOOKUP;
                        number <= number + 1'b1;
                    end else begin
                        attr <= fetched[47:0];
                        width_log <= w;
                        height_log <= h;
                        u <= 0;
                        v <= row;
                        state <= fetched[8] ? MATRIX : DRAW;
                        matrix_step <= 0;
                    end
                end
                MATRIX: begin
                    if (matrix_step != 0) matrix[matrix_step[1:0]-2'd1] <= fetched[63:48];
                    if (matrix_step == 4) state <= DRAW;
                    matrix_step <= matrix_step + 1'b1;
                end
                DRAW: begin
                    u <= u + 1'b1;
                    if (last) begin
                        state <= number == 127 ? IDLE : LOOKUP;
                        number <= number + 1'b1;
                    end
                end
                default: ;
            endcase
        end
    end

    wire signed [8:0] dx = $signed({1'b0,u}) - $signed({2'd0,span[7:1]});
    wire signed [8:0] dy = $signed({1'b0,v}) - $signed({2'd0,rise[7:1]});
    wire signed [24:0] rot_x = dx * $signed(matrix[0]) + dy * $signed(matrix[1]);
    wire signed [24:0] rot_y = dx * $signed(matrix[2]) + dy * $signed(matrix[3]);
    wire [16:0] sx = rot_x[24:8] + {10'd0,width_px[7:1]};
    wire [16:0] sy = rot_y[24:8] + {10'd0,height_px[7:1]};
    wire inside_obj = !affine || (sx < {9'd0,width_px} && sy < {9'd0,height_px});
    wire [5:0] x = affine ? sx[5:0] : attr[28] ? width_px[5:0]-1'b1-u[5:0] : u[5:0];
    wire [5:0] y = affine ? sy[5:0] : attr[29] ? height_px[5:0]-1'b1-v[5:0] : v[5:0];

    wire [9:0] name = attr[41:32];
    wire [17:0] tile_base = {3'd0,name,5'd0} << (display[4] ? display[21:20] : 0);
    wire [17:0] tile_line = display[4] ?
        (({15'd0,y[5:3]} << width_log) << (eight ? 3 : 2)) : {5'd0,y[5:3],10'd0};
    wire [17:0] tile_offset = eight ? {9'd0,x[5:3],y[2:0],x[2:0]} :
                                      {10'd0,x[5:3],y[2:0],x[2:1]};
    logic [17:0] request;
    always_comb begin
        if (!bitmap) request = tile_base + tile_line + tile_offset;
        else if (display[6])
            request = ({1'b0,name,7'd0} << display[22]) +
                      ({11'd0,y,1'b0} << width_log) + {11'd0,x,1'b0};
        else if (display[5])
            request = {1'b0,name[9:5],3'd0,name[4:0],4'd0} + {3'd0,y,9'd0} + {11'd0,x,1'b0};
        else
            request = {1'b0,name[9:4],3'd0,name[3:0],4'd0} + {4'd0,y,8'd0} + {11'd0,x,1'b0};
        obj_addr = {1'b0,request[17:2]};
        if (SUB) obj_addr[17] = 0;
    end

    // Pipeline sprite metadata alongside the synchronous texel read.
    logic draw_q, eight_q, mosaic_q;
    logic [1:0] type_q, prio_q;
    logic [3:0] bank_q;
    logic [2:0] lane_q;
    logic [7:0] dest_q;
    always_ff @(posedge clk) begin
        if (reset) draw_q <= 0;
        else if (ce) begin
            draw_q <= active && inside_obj;
            type_q <= attr[11:10];
            prio_q <= attr[43:42];
            bank_q <= attr[47:44];
            lane_q <= {request[1:0],x[0]};
            eight_q <= eight;
            mosaic_q <= attr[12];
            dest_q <= dest[7:0];
        end
    end
    wire [15:0] raw = lane_q[2] ? obj_data[31:16] : obj_data[15:0];
    wire [7:0] idx = eight_q ? obj_data[{lane_q[2:1],3'b0} +: 8] :
                               {bank_q,obj_data[{lane_q,2'b0} +: 4]};
    wire opaque = type_q == 3 ? raw[15] && |bank_q : (eight_q ? |idx : |idx[3:0]);
    wire build = line != 262 && !line[0];
    wire [7:0] scan_x = line_cycle >= 2124 ? 8'd0 : dot + 8'd1;
    logic [1:0][27:0] prior;
    logic [27:0] updated;
    always_comb begin
        updated = prior[build];
        // Transparent samples still carry mosaic and priority in holes.
        if (type_q == 2) begin
            if (!updated[25]) {updated[27],updated[25]} = {mosaic_q,opaque};
        end else if (!updated[24] || (opaque && prio_q < updated[23:22])) begin
            updated[26] = mosaic_q;
            updated[24:0] = {opaque, prio_q, type_q == 1, type_q == 3, bank_q, eight_q,
                             type_q == 3 ? raw[14:0] : {7'd0,idx}};
        end
    end
    for (genvar n = 0; n < 2; n++) begin : g_line
        logic [27:0] pixels [0:255];
        always_ff @(posedge clk) begin
            if (ce) begin
                prior[n] <= pixels[build == n && line_cycle < 2124 ? dest[7:0] : scan_x];
                if (build == n && line_cycle < 256)
                    pixels[line_cycle[7:0]] <= 0;
                else if (build == n && draw_q)
                    pixels[dest_q] <= updated;
            end
        end
    end
    // Horizontal mosaic acts on the resolved OBJ scanline. A non-mosaic
    // pixel or higher-priority sprite breaks the current horizontal run.
    wire [27:0] current = prior[line_cycle >= 2124 ? build : !build];
    logic [27:0] held;
    wire replace_color = block_start || !current[26] || !held[26] ||
                         current[23:22] < held[23:22];
    wire replace_window = block_start || !current[27] || !held[27];
    assign pixel[24:0] = replace_color ? current[24:0] : held[24:0];
    assign pixel[25] = replace_window ? current[25] : held[25];
    always_ff @(posedge clk) begin
        if (reset) held <= 0;
        else if (ce && latch_dot) held <= {current[27:26],pixel};
    end
    wire unused = &{1'b0,display,attr,rise[0],rot_x[7:0],rot_y[7:0]};
endmodule
