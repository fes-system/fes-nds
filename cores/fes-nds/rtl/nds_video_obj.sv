// SPDX-License-Identifier: GPL-3.0-or-later
// Sprite evaluation runs one scanline ahead. A smaller priority wins, then
// lower OAM index. nds_machine leaves at least one free clock between bus
// enables. Use it for the second read and commit writes exactly once.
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
    localparam logic [2:0] IDLE=0, SKIP=1, ATTR=2, MATRIX=3, DRAW=4, CROP=5;
    logic [2:0] state;
    logic [63:0] fetched;
    logic [7:0] number;
    // On the first line after reset, clear the unprimed building bank
    // before evaluation. Later lines erase the opposite bank as it scans.
    logic cold;
    wire deadline = line_cycle >= (cold ? 12'd2122 : 12'd2126);
    wire start_row = line_cycle == (cold ? 12'd255 : 12'd0) && (line < 191 || line == 262);
    logic [47:0] attr;
    logic [2:0] matrix_step;
    logic [3:0][15:0] matrix;
    // Prefetch the next entry during DRAW, including the final MATRIX
    // return or CROP tick when only one destination column is visible.
    wire [6:0] fetch_number = start_row ? 7'd0 : state == MATRIX && !matrix_step[2] ?
                              {attr[29:25], matrix_step[1:0]} : number[6:0];
    wire [7:0] next_y = line == 262 ? 8'd0 : line[7:0] + 8'd1;
    wire [7:0] sample_y = fetched[12] ? next_y - {4'd0,next_my} : next_y;
    wire [7:0] row = sample_y - fetched[7:0];
    wire affine = attr[8];
    wire bitmap = attr[11:10] == 3;
    wire eight = attr[13];

    // Read the CPU entry on the enabled clock. The following clock
    // fetches the sprite entry and commits a merged word. A concurrent
    // fetch of the same entry always sees the old CPU read, including
    // during an extended pause, independent of RAM collision behavior.
    logic pending = 0;
    logic [9:2] cpu_addr;
    logic [6:0] sprite_addr;
    logic [31:0] data;
    logic [1:0] lanes;
    logic [63:0] cpu_hold;
    logic [31:0] lo_q, hi_q;
    wire [63:0] entries_q = {hi_q,lo_q};
    wire [6:0] entry_index = ce ? addr[9:3] : sprite_addr;
    always_ff @(posedge clk) begin
        pending <= ce;
        if (ce) begin
            cpu_addr <= addr;
            sprite_addr <= fetch_number;
            data <= wdata;
            lanes <= oam && powered && write ? half_en : 0;
        end
        if (pending) cpu_hold <= entries_q;
    end
    (* ramstyle = "MLAB, no_rw_check" *) logic [31:0] entries_lo [0:127];
    (* ramstyle = "MLAB, no_rw_check" *) logic [31:0] entries_hi [0:127];
    wire [31:0] old_word = cpu_addr[2] ? hi_q : lo_q;
    wire [31:0] merged = {lanes[1] ? data[31:16] : old_word[31:16],
                          lanes[0] ? data[15:0] : old_word[15:0]};
    always_ff @(posedge clk) begin
        if (pending && |lanes && !cpu_addr[2]) entries_lo[cpu_addr[9:3]] <= merged;
        if (pending && |lanes &&  cpu_addr[2]) entries_hi[cpu_addr[9:3]] <= merged;
        lo_q <= entries_lo[entry_index];
        hi_q <= entries_hi[entry_index];
    end
    wire [63:0] cpu_q = pending ? entries_q : cpu_hold;
    assign fetched = cpu_addr[9:3] == sprite_addr ? cpu_hold : entries_q;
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
    wire last = u + 8'd1 == span || dest == 9'd255;
    wire [2:0] double_field = {2'd0, &fetched[9:8]};
    // A field spans at most 128 pixels. Crossing either 256-pixel
    // boundary clips the right edge or wraps a negative X onto the left.
    wire clipped = fetched[23:16] > (8'hff << (w + double_field));
    wire absent = fetched[9:8] == 2 || fetched[15:14] == 3 ||
                  row >= (8'd1 << (h + double_field)) || (fetched[24] && !clipped);

    // DS OBJ processing budget (NITRO table 5-8). The five MATRIX
    // steps account for ten setup cycles. Charge the destination field,
    // including transparent and overlapping texels, before priority.
    logic [11:0] budget;
    wire charge = state == SKIP || state == CROP || state == MATRIX || state == DRAW;
    wire two_left = |budget[11:1];
    wire active = state == DRAW && !dest[8] && display[12] && powered &&
                  !deadline && (two_left || (!affine && budget[0]));
    always_ff @(posedge clk) begin
        if (reset) budget <= 0;
        else if (ce) begin
            if (start_row) budget <= display[23] ? 12'd1530 : 12'd2124;
            else if (charge)
                budget <= two_left ? budget - (state == DRAW && !affine ? 12'd1 : 12'd2) : 0;
        end
    end

    always_ff @(posedge clk) begin
        if (reset) begin
            cold <= 1;
            state <= IDLE;
            number <= 0;
        end else if (ce) begin
            if (line_cycle == 2129) cold <= 0;
            if (start_row) begin
                state <= ATTR;
                number <= 0;
            end else if (deadline || budget == 0) state <= IDLE;
            else if (state == ATTR || (state == DRAW && last)) begin
                // The old sprite still issues its final pixel on this
                // edge. Charge a skipped or clipped entry separately.
                if (number[7]) state <= IDLE;
                else begin
                    number <= number + 1'b1;
                    state <= absent ? SKIP : clipped ? CROP : fetched[8] ? MATRIX : DRAW;
                    attr <= fetched[47:0];
                    width_log <= w;
                    height_log <= h;
                    // Preserve the full-field origin for flips and rotation.
                    u <= fetched[24] ? -fetched[23:16] : 8'd0;
                    v <= row;
                    matrix_step <= 0;
                end
            end else case (state)
                SKIP: state <= ATTR;
                CROP: state <= affine ? MATRIX : DRAW;
                MATRIX: begin
                    if (matrix_step != 0) matrix[matrix_step[1:0]-2'd1] <= fetched[63:48];
                    if (matrix_step == 4) state <= DRAW;
                    matrix_step <= matrix_step + 1'b1;
                end
                DRAW: u <= u + 1'b1;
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
    // Sprite coordinates change only on ce. Register them on the free
    // edge to separate affine rotation from tile address generation.
    // The bank and texel metadata still sample together on the next ce.
    logic [5:0] x, y;
    always_ff @(posedge clk) begin
        if (!ce) begin
            x <= affine ? sx[5:0] : attr[28] ? width_px[5:0]-1'b1-u[5:0] : u[5:0];
            y <= affine ? sy[5:0] : attr[29] ? height_px[5:0]-1'b1-v[5:0] : v[5:0];
        end
    end

    wire [9:0] name = attr[41:32];
    // In 2D mode 8bpp tiles occupy aligned pairs of 32-byte slots.
    wire [9:0] tile_name = {name[9:1],name[0] && (display[4] || !eight)};
    wire [17:0] tile_base = {3'd0,tile_name,5'd0} << (display[4] ? display[21:20] : 0);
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
    logic draw_q, inside_q, eight_q, mosaic_q;
    logic [1:0] type_q, prio_q;
    logic [3:0] bank_q;
    logic [2:0] lane_q;
    logic [7:0] dest_q;
    always_ff @(posedge clk) begin
        if (reset) draw_q <= 0;
        else if (ce) begin
            // An affine reference outside the source is transparent
            // inside the destination field. Keep its mosaic metadata
            // just like index zero, including for the OBJ window.
            draw_q <= active && (inside_obj || attr[12]);
            inside_q <= inside_obj;
            type_q <= attr[11:10];
            prio_q <= attr[43:42];
            bank_q <= attr[47:44];
            lane_q <= {request[1:0],x[0]};
            eight_q <= eight;
            mosaic_q <= attr[12];
            dest_q <= dest[7:0];
        end
    end
    // The free edge returns the previous enabled read, even when the
    // CPU writes that word or the next enable stalls. Keep bank decode
    // out of the priority and first-pixel forwarding paths.
    logic [31:0] texel;
    always_ff @(posedge clk) if (pending) texel <= obj_data;
    wire [15:0] raw = lane_q[2] ? texel[31:16] : texel[15:0];
    wire [7:0] idx = eight_q ? texel[{lane_q[2:1],3'b0} +: 8] :
                               {bank_q,texel[{lane_q,2'b0} +: 4]};
    wire opaque = inside_q && (type_q == 3 ? raw[15] && |bank_q :
                                eight_q ? |idx : |idx[3:0]);
    wire build = line != 262 && !line[0];
    wire [7:0] scan_x = line_cycle >= 2124 ? 8'd0 : dot + 8'd1;
    logic [27:0] prior;
    logic [27:0] updated;
    always_comb begin
        updated = prior;
        // Transparent samples still carry mosaic and priority in holes.
        if (type_q == 2) begin
            if (!updated[25]) {updated[27],updated[25]} = {mosaic_q,opaque};
        end else if (!updated[24] || (opaque && prio_q < updated[23:22])) begin
            updated[26] = mosaic_q;
            updated[24:0] = {opaque, prio_q, type_q == 1, type_q == 3, bank_q, eight_q,
                             type_q == 3 ? raw[14:0] : {7'd0,idx}};
        end
    end
    // One 512-word RAM holds both lines. Read the building line for
    // priority on ce. Read the opposite line on the free clock while
    // committing the previous texel. The ports never hit the same row.
    (* ramstyle = "M20K, no_rw_check" *) logic [27:0] pixels [0:511];
    logic [8:0] scan_addr, write_addr;
    logic [27:0] line_q, write_data;
    logic write_pixel, forward_pixel;
    wire clear_line = line_cycle < 256 && (cold || (line >= 191 && line < 262));
    // Phase 1 consumes dot+1. Dot has already been used, so retire
    // its word on ce. Line 262 has no visible scan. Clear bank 1
    // explicitly there while preparing bank 0 for the next frame.
    wire erase = ce && (line == 262 ? line_cycle < 256 :
                        line < 192 && line_cycle < 1536 && latch_dot);
    wire [8:0] erase_addr = {!build,line == 262 ? line_cycle[7:0] : dot};
    wire [8:0] read_addr = ce ? {build,dest[7:0]} : scan_addr;
    logic [27:0] first_pixel;
    wire first_write = draw_q && dest_q == 0;
    always_ff @(posedge clk) begin
        if (ce) begin
            scan_addr <= {!build,scan_x};
            if (line_cycle == 0) first_pixel <= 0;
            else if (first_write) first_pixel <= updated;
            write_addr <= {build,clear_line ? line_cycle[7:0] : dest_q};
            write_data <= clear_line ? 28'd0 : updated;
            write_pixel <= clear_line || draw_q;
            // Two adjacent sprites may end and start on the same pixel.
            forward_pixel <= draw_q && dest[7:0] == dest_q;
        end
        if (pending) prior <= forward_pixel ? write_data : line_q;
    end
    always_ff @(posedge clk) begin
        if (erase || (pending && write_pixel))
            pixels[erase ? erase_addr : write_addr] <= erase ? 28'd0 : write_data;
        line_q <= pixels[read_addr];
    end
    // Horizontal mosaic acts on the resolved OBJ scanline. A non-mosaic
    // pixel or higher-priority sprite breaks the current horizontal run.
    // The last two draws can overlap prefetch of dot zero. Mirror that
    // word, including its final update for the phase-1 window lookup.
    // X=0 can first issue at most at 2124. Issuing it at 2125 would
    // need 2123 preceding charges and no saved tick. Unclipped normal
    // widths and misses are even, and clips and affine save ticks.
    wire [27:0] current = line_cycle >= 2124 ? (first_write ? updated : first_pixel) :
                          cold ? 28'd0 : line_q;
    logic [27:0] held;
    wire replace_color = block_start || !current[26] || !held[26] ||
                         current[23:22] < held[23:22];
    wire replace_window = block_start || !current[27] || !held[27];
    // The window participates in phase 1. Palette lookup only consumes
    // color in phase 5, so use the resolved phase-1 mosaic sample. This
    // also separates the tile RAM read from extended palette addressing.
    assign pixel[24:0] = held[24:0];
    assign pixel[25] = replace_window ? current[25] : held[25];
    always_ff @(posedge clk) begin
        if (reset) held <= 0;
        else if (ce && latch_dot) begin
            held[27:25] <= {current[27:26],pixel[25]};
            if (replace_color) held[24:0] <= current[24:0];
        end
    end
    wire unused = &{1'b0,display,attr,rise[0],rot_x[7:0],rot_y[7:0]};
endmodule
