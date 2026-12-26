// SPDX-License-Identifier: GPL-3.0-or-later
// GBATEK DS 3D geometry commands, status and rear plane. The front list
// stays immutable during scanout. SWAP_BUFFERS blocks subsequent commands
// until vertical blank. Each of the two lists holds 256 triangles.
module nds_video_gx (
    input  logic clk, reset, ce,
    input  logic [1:0] power,
    input  logic valid, write,
    input  logic [11:2] addr,
    input  logic [31:0] wdata,
    input  logic [3:0] wstrb,
    output logic ready, irq, request,
    output logic [31:0] rdata,
    input  logic [8:0] line,
    input  logic [11:0] line_cycle,
    input  logic [8:0] read_x,
    output logic compressed,
    output logic [2:0][18:2] tex_addr,
    input  logic [2:0][31:0] tex_data,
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
    logic fifo_ready, last, expanding;
    logic matrix_busy, vertex, test_busy, stack_busy, error_flag, proj_level;
    logic [4:0] stack_level;
    logic [33:0] point;
    logic [31:0] texture;
    logic [12:0] pal_base;
    logic [52:0] texture_vertex;
    localparam logic [1:0] IDLE=0, AREA=1, RECIP=2, SWAP=3;
    logic [1:0] state, irq_mode;
    wire empty = count == 0;
    wire busy = expanding || matrix_busy || state != IDLE || !empty;
    wire consume = power[1] && !empty && !matrix_busy && state == IDLE;
    assign request = power[1] && count < 128;
    assign irq = power[1] && ((irq_mode == 1 && request) || (irq_mode == 2 && empty));
    assign ready = !command || fifo_ready;
    nds_video_fifo command_fifo (
        .clk, .reset, .ce, .write(write && command), .port(addr[9:2]),
        .wdata, .ready(fifo_ready), .expanding, .count, .consume, .opcode, .param, .arg, .last
    );
    nds_video_matrix matrix (
        .clk, .reset, .ce, .accept(consume), .opcode, .param, .arg, .last,
        .clear_error(write && status && wstrb[1] && wdata[15]),
        .addr, .rdata(matrix_read), .busy(matrix_busy), .stack_busy, .test_busy,
        .error_flag, .stack_level, .proj_level, .vertex, .point,
        .tex_mode(texture[31:30]), .texture_vertex
    );

    logic [15:0] ctrl;
    logic [31:0] clear_color;
    logic [14:0] clear_depth;
    logic [4:0] alpha_test;
    logic [8:0] length, front_length;
    logic [11:0] polygons;
    logic [12:0] vertices;
    logic front, late;
    logic [7:0] index;
    logic [378:0] lists [0:511];
    logic [378:0] triangle;
    logic [19:0] scanout;
    assign pixel = power[0] ? scanout : '0;
    nds_video_raster raster (
        .clk, .reset, .ce, .line, .line_cycle, .read_x,
        .list_length(front_length), .list_index(index), .polygon(triangle),
        .rear({clear_depth,clear_color[20:16],clear_color[14:0]}),
        .texturing(ctrl[0]), .compressed, .tex_addr, .tex_data,
        .blend(ctrl[3]), .threshold(ctrl[2] ? alpha_test : 5'd0), .late, .pixel(scanout)
    );

    always_comb begin
        rdata = matrix_read;
        case (reg_addr)
            'h060: rdata = {16'd0, ctrl};
            'h600: rdata = {irq_mode,2'd0,busy,empty,count < 128,count,
                            error_flag,stack_busy,proj_level,stack_level,7'd0,test_busy};
            'h604: rdata = {3'd0,vertices,4'd0,polygons};
            default: ;
        endcase
    end

    // A vertex carries reciprocal W, S/T, validity, projected X/Y, Z and RGB.
    logic [14:0] color;
    logic [31:0] attr_pending, attr;
    logic [1:0] kind, n;
    logic flip, second_half;
    logic [101:0] p0, p1, p2, a, b, c, fourth;
    wire [101:0] v = {texture_vertex,point,color};
    wire signed [9:0] dx1 = $signed({1'b0,b[47:39]}) - $signed({1'b0,a[47:39]});
    wire signed [9:0] dy1 = $signed({1'b0,b[38:30]}) - $signed({1'b0,a[38:30]});
    wire signed [9:0] dx2 = $signed({1'b0,c[47:39]}) - $signed({1'b0,a[47:39]});
    wire signed [9:0] dy2 = $signed({1'b0,c[38:30]}) - $signed({1'b0,a[38:30]});
    wire signed [20:0] area = dx1 * dy2 - dy1 * dx2;
    wire visible = a[48] && b[48] && c[48] && area != 0 &&
                   (area < 0 ? attr[7] : attr[6]);
    logic [20:0] magnitude;
    logic [21:0] remainder;
    logic [24:0] reciprocal;
    logic [4:0] bit_no;
    wire quotient_bit = remainder >= {1'b0,magnitude};
    wire [24:0] quotient = {reciprocal[23:0],quotient_bit};
    wire [101:0] second = area < 0 ? c : b;
    wire [101:0] third  = area < 0 ? b : c;
    wire store = state == RECIP && bit_no == 24;
    wire skip = state == AREA && (!visible || length == 256);
    always_ff @(posedge clk) begin
        if (ce) begin
            triangle <= lists[{front,index}];
            if (store)
                lists[{!front,length[7:0]}] <= {attr[5:4] == 1, pal_base, texture[29:0],
                    third[101:49],second[101:49],a[101:49],
                    attr[14],attr[11],attr[20:16],quotient,third[47:0],second[47:0],a[47:0]};
        end
    end

    always_ff @(posedge clk) begin
        if (reset) begin
            state <= IDLE;
            ctrl <= 0;
            irq_mode <= 0;
            clear_color <= 0;
            clear_depth <= 0;
            alpha_test <= 0;
            color <= '1;
            texture <= 0;
            pal_base <= 0;
            attr_pending <= 0;
            attr <= 0;
            kind <= 0;
            n <= 0;
            flip <= 0;
            second_half <= 0;
            front <= 0;
            length <= 0;
            front_length <= 0;
            vertices <= 0;
            polygons <= 0;
        end else if (ce) begin
            if (write && valid) begin
                case (reg_addr)
                    'h060: ctrl <= (ctrl & ~mask[15:0]) | (wdata[15:0] & mask[15:0] & 16'h4fff)
                                  | (ctrl & 16'h3000 & ~wdata[15:0]);
                    'h340: if (power[0] && wstrb[0]) alpha_test <= wdata[4:0];
                    'h350: if (power[0]) clear_color <= (clear_color & ~mask) | (wdata & mask);
                    'h354: if (power[0]) clear_depth <= (clear_depth & ~mask[14:0]) |
                                                        (wdata[14:0] & mask[14:0]);
                    'h600: if (wstrb[3]) irq_mode <= wdata[31:30];
                    default: ;
                endcase
            end
            if (late) ctrl[12] <= 1;
            if (state == AREA && visible && length == 256) ctrl[13] <= 1;
            if (consume) begin
                case (opcode)
                    'h20: color <= param[14:0];
                    'h30: if (param[15]) color <= param[14:0];
                    'h29: attr_pending <= param;
                    'h2a: texture <= param;
                    'h2b: pal_base <= param[12:0];
                    'h40: begin
                        kind <= param[1:0];
                        attr <= attr_pending;
                        n <= 0;
                        flip <= 0;
                    end
                    'h50: state <= SWAP;
                    default: ;
                endcase
            end
            if (vertex) begin
                if (vertices < 6144) vertices <= vertices + 1'b1;
                if (n == 0) begin p0 <= v; n <= 1; end
                else if (n == 1) begin p1 <= v; n <= 2; end
                else if (n == 2 && kind[0]) begin p2 <= v; n <= 3; end
                else begin
                    a <= flip ? p1 : p0;
                    b <= flip ? p0 : p1;
                    c <= kind == 1 ? p2 : v;
                    fourth <= kind == 1 ? v : p2;
                    second_half <= kind[0];
                    if (kind[1]) begin
                        p0 <= kind[0] ? p2 : p1;
                        p1 <= v;
                        flip <= !kind[0] && !flip;
                        n <= 2;
                    end else n <= 0;
                    state <= AREA;
                end
            end
            if (state == AREA && !skip) begin
                state <= RECIP;
                bit_no <= 0;
                magnitude <= area < 0 ? -area : area;
                remainder <= 1;
                reciprocal <= 0;
                if (!second_half) polygons <= polygons + 1'b1;
            end
            if (state == RECIP) begin
                remainder <= (remainder - (quotient_bit ? {1'b0,magnitude} : 0)) << 1;
                reciprocal <= quotient;
                bit_no <= bit_no + 1'b1;
                if (store) length <= length + 1'b1;
            end
            if (store || skip) begin
                if (second_half) begin
                    b <= c;
                    c <= fourth;
                    second_half <= 0;
                    state <= AREA;
                end else state <= IDLE;
            end
            if (state == SWAP && vblank) begin
                front <= !front;
                front_length <= length;
                length <= 0;
                polygons <= 0;
                vertices <= 0;
                state <= IDLE;
            end
        end
    end
    wire unused = &{1'b0,attr,clear_color,reciprocal,second[48],third[48]};
endmodule
