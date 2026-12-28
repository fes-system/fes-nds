// SPDX-License-Identifier: GPL-3.0-or-later
// GBATEK DS 3D Texture Attributes, Formats, Coordinates and Blending.
// The coordinate and texture fetch stages can serve different triangles.
// The pipeline accepts one new set of barycentric weights per enabled cycle.
module nds_video_texture (
    input  logic clk, reset, ce, setup, single_dot,
    input  logic [4:0] exponent,
    input  logic [2:0][47:0] vertex, // aligned reciprocal W, T, S
    input  logic [2:0][15:0] weights,
    input  logic [29:0] image,
    input  logic [12:0] palette,
    input  logic enable, highlight,
    input  logic [1:0] mode,
    input  logic [31:0][14:0] toon_table,
    output logic compressed,
    output logic [2:0][18:2] tex_addr,
    input  logic [2:0][31:0] tex_data,
    input  logic [19:0] fragment,
    output logic [19:0] shaded,
    input  logic w_buffer,
    input  logic [23:0] z_in,
    output logic [23:0] depth
);
    // SETUP supplies a new material as often as every second enable.
    // The first DRAW follows one enable later. Its coordinates finish
    // division at SETUP+15, in time for the bank read at SETUP+16.
    // Replay each setup after 15 enables. Keep its material for every
    // following pixel until the next setup reaches the same stage.
    (* ramstyle = "MLAB, no_rw_check" *) logic [45:0] materials [0:15];
    logic [3:0] cursor;
    logic [14:0] pending;
    logic [29:0] cfg;
    logic [12:0] palette_addr, pal;
    logic sample_active, sample_decal, sample_toon;
    logic palette_active, palette_decal, palette_toon;
    logic active, decal_q, toon_q, direct_format, transparent_zero;
    logic [2:0] format;
    logic compressed_q, material_present;
    assign compressed = material_present && sample_active && cfg[28:26] == 5;

    always_ff @(posedge clk) begin
        if (ce && setup) materials[cursor] <= {image,palette,enable && image[28:26] != 0,
                                               mode == 1,mode == 2};
        if (ce && pending[14])
            {cfg,palette_addr,sample_active,sample_decal,sample_toon} <= materials[cursor + 4'd1];
    end
    always_ff @(posedge clk) begin
        if (reset) begin
            cursor <= 0;
            pending <= 0;
            material_present <= 0;
        end else if (ce) begin
            cursor <= cursor + 1'b1;
            pending <= {pending[13:0],setup};
            if (pending[14]) material_present <= 1;
        end
    end

    // Texture and descriptor reads, palette lookup and final shading
    // can now belong to different polygons. Each keeps its own flags.
    always_ff @(posedge clk) if (ce) begin
        {transparent_zero,format} <= cfg[29:26];
        pal <= palette_addr;
        compressed_q <= compressed;
        direct_format <= format == 7;
        {palette_active,palette_decal,palette_toon} <= {sample_active,sample_decal,sample_toon};
        {active,decal_q,toon_q} <= {palette_active,palette_decal,palette_toon};
    end

    // GX has already aligned the reciprocals. Keep S and T biased by 2048
    // texels so both coordinate lanes can use simple unsigned division.
    logic [4:0] exponent_q, draw_exponent;
    // This one-hot shift is data. Keep draw_exponent[4] in the LUTs so
    // it cannot drive opposite clear polarities on the two bit ranges.
    (* altera_attribute = "-name ALLOW_SYNCH_CTRL_USAGE OFF" *)
    logic [23:0] scale;
    logic [2:0][15:0] inv_w, corrected;
    logic [1:0][2:0][15:0] st, draw_st;
    always_ff @(posedge clk) begin
        // A plain face can be followed by SETUP at DRAW+1. A pixel
        // needs its scale at DRAW+2 and through the following free
        // edge, when the divider consumes the upper scale bits.
        if (ce) begin
            // The final DRAW uses S/T at DRAW+2. The next SETUP
            // can update the input registers at DRAW+1.
            draw_st <= st;
            draw_exponent <= exponent_q;
            scale <= 24'd1 << draw_exponent;
        end
        if (ce && setup) begin
            exponent_q <= exponent;
            for (int n=0; n<3; n++) begin
                // A dot takes S,T directly from vertex zero. Normalize
                // its factor to one even if the other W values are tiny.
                inv_w[n] <= single_dot && n == 0 ? 16'h8000 : vertex[n][47:32];
                st[0][n] <= vertex[n][15:0] ^ 16'h8000;
                st[1][n] <= vertex[n][31:16] ^ 16'h8000;
            end
        end
    end
    for (genvar n=0; n<3; n++) begin : g_weight
        wire [31:0] w = weights[n]*inv_w[n] + 32'd16384;
        always_ff @(posedge clk) if (ce) corrected[n] <= w[30:15];
        wire unused = &{1'b0,w[31],w[14:0]};
    end

    // Interpolate U/W and V/W, divide by the interpolated 1/W. Discard
    // four fractional bits in the numerator. Each stage emits one bit.
    // Flat W and dot faces use linear depth. A later SETUP can switch
    // modes before this pixel retires. Carry its mode with the divisor,
    // including the free edge that computes the first quotient bit.
    logic [13:0] perspective;
    logic [13:0][15:0] divisor;
    always_ff @(posedge clk) begin
        if (ce) begin
            perspective <= {perspective[12:0],w_buffer};
            divisor[0] <= corrected[0]+corrected[1]+corrected[2];
            divisor[13:1] <= divisor[12:0];
        end
    end
    // divisor is approximately 2^(15+exponent) * sum(weight/W).
    // Divide 2^(15+exponent) by it to recover all 24 W bits. Linear
    // depths rotate through the same registers once, returning intact.
    function automatic [39:0] divide_step(input logic [39:0] q, input logic [15:0] d,
                                         input logic saturate, use_w);
        // For an in-range result the prior remainder is below d.
        // Subtracting d after doubling therefore fits signed 17 bits.
        logic [16:0] diff;
        begin
            diff = q[39:23] - {1'b0,d};
            divide_step = {diff[16] ? q[38:23] : diff[15:0], q[22:0],
                           use_w ? (saturate || !diff[16]) : q[23]};
        end
    endfunction
    logic [23:0] first;
    logic [14:0][39:0] partial;
    logic [13:0] overflow;
    // Saturate on an exponent outside 24 bits or a quotient outside
    // 24 bits. This also covers a rounded-zero divisor.
    wire sat = ~|scale || {1'b0,scale[23:9]} >= divisor[0];
    always_ff @(posedge clk) begin
        if (!ce) begin
            partial[0] <= divide_step({1'b0,scale[23:9],first},divisor[0],sat,perspective[0]);
            overflow[0] <= sat;
        end else begin
            first <= w_buffer ? {scale[8:0],15'd0} : z_in;
            overflow[13:1] <= overflow[12:0];
        end
    end
    // Nine intermediate stages use the free edge following an enable.
    // A longer pause repeats the same step from unchanged operands.
    // One initial bit, nine pairs and five singles still retire at DRAW+17.
    for (genvar i=1; i<=14; i++) begin : g_depth
        wire [39:0] step = divide_step(partial[i-1],divisor[i-1],overflow[i-1],perspective[i-1]);
        if (i <= 9) begin : g_pair
            logic [39:0] mid;
            always_ff @(posedge clk) begin
                if (ce) mid <= step;
                else partial[i] <= divide_step(mid,divisor[i],overflow[i],perspective[i]);
            end
        end else begin : g_single
            always_ff @(posedge clk) if (ce) partial[i] <= step;
        end
    end
    assign depth = partial[14][23:0];

    logic [1:0][9:0] uv;
    logic [1:0][12:0][27:0] rems;
    logic [1:0][12:0][11:0] quot;
    for (genvar axis=0; axis<2; axis++) begin : g_coords
        wire [31:0] weighted = corrected[0]*draw_st[axis][0] +
                               corrected[1]*draw_st[axis][1] +
                               corrected[2]*draw_st[axis][2];
        always_ff @(posedge clk) begin
            if (ce) begin
                rems[axis][0] <= weighted[31:4];
                quot[axis][0] <= 0;
                for (int stage=0; stage<12; stage++) begin
                    if (rems[axis][stage] >= ({12'd0,divisor[stage]} << (11-stage))) begin
                        rems[axis][stage+1] <= rems[axis][stage] - ({12'd0,divisor[stage]} << (11-stage));
                        quot[axis][stage+1] <= {quot[axis][stage][10:0],1'b1};
                    end else begin
                        rems[axis][stage+1] <= rems[axis][stage];
                        quot[axis][stage+1] <= {quot[axis][stage][10:0],1'b0};
                    end
                end
            end
        end
        wire [11:0] coord = quot[axis][12] ^ 12'h800;
        wire [3:0] bits = 4'd3 + {1'b0,cfg[20+3*axis+:3]};
        wire [11:0] bound = 12'd1 << bits;
        wire [9:0] mask = bound[9:0] - 1'b1;
        wire mirror = cfg[18+axis] && |(coord & bound);
        assign uv[axis] = cfg[16+axis] ? ((coord[9:0] ^ {10{mirror}}) & mask) :
                          coord[11] ? 0 : coord >= bound ? mask : coord[9:0];
        wire unused = &{1'b0,weighted[3:0],rems[axis][12]};
    end

    wire [3:0] pitch = 4'd3 + {1'b0,cfg[22:20]};
    wire [19:0] linear = ({10'd0,uv[1]} << pitch) + {10'd0,uv[0]};
    wire [18:0] block_offset = ({11'd0,uv[1][9:2]} << pitch) + {9'd0,uv[0][9:2],2'd0};
    logic [18:0] offset;
    always_comb begin
        case (cfg[28:26])
            2: offset = {1'b0,linear[19:2]};
            3: offset = linear[19:1];
            5: offset = block_offset;
            7: offset = {linear[17:0],1'b0};
            default: offset = linear[18:0];
        endcase
    end
    wire [18:0] address = {cfg[15:0],3'b0} + offset;
    assign tex_addr[0] = address[18:2];
    // Compressed blocks in slots 0 and 2 have matching halfword
    // descriptors in the lower and upper halves of slot 1 respectively.
    assign tex_addr[1] = {2'b01,address[18],address[16:3]};
    logic [2:0] lane;
    logic [3:0] block_lane;
    logic [1:0] sub_index;
    always_ff @(posedge clk) begin
        if (ce) begin
            lane <= address[2:0];
            block_lane <= {uv[1][1:0],uv[0][1:0]};
            sub_index <= uv[0][1:0];
        end
    end

    wire [15:0] raw = lane[1] ? tex_data[0][31:16] : tex_data[0][15:0];
    wire [7:0] octet = lane[0] ? raw[15:8] : raw[7:0];
    wire [1:0] packed_index = tex_data[0][{block_lane,1'b0}+:2];
    wire [15:0] descriptor = lane[2] ? tex_data[1][31:16] : tex_data[1][15:0];
    wire [1:0] compression = descriptor[15:14];
    logic [7:0] index;
    logic [4:0] alpha;
    always_comb begin
        index = 0;
        alpha = 31;
        case (format)
            1: begin index = {3'd0,octet[4:0]}; alpha = {octet[7:5],octet[7:6]}; end
            2: index = {6'd0,octet[{sub_index,1'b0}+:2]};
            3: index = {4'd0,sub_index[0] ? octet[7:4] : octet[3:0]};
            4: index = octet;
            5: begin
                index = {6'd0,packed_index[1] && !compression[0],packed_index[0]};
                if (!compression[1] && packed_index == 3) alpha = 0;
            end
            6: begin index = {5'd0,octet[2:0]}; alpha = octet[7:3]; end
            7: alpha = {5{raw[15]}};
            default: ;
        endcase
        if (transparent_zero && format >= 2 && format <= 4 && index == 0) alpha = 0;
    end
    wire [16:0] palette_base = format == 2 ? {1'b0,pal,3'd0} : {pal,4'd0};
    wire [16:0] palette_address = palette_base + {8'd0,index,1'b0} +
                                  (compressed_q ? {1'b0,descriptor[13:0],2'd0} : 17'd0);
    assign tex_addr[2] = {2'd0,palette_address[16:2]};
    logic [4:0] alpha_q;
    logic [14:0] direct_q;
    logic [3:0] mix_first;
    logic upper;
    always_ff @(posedge clk) begin
        if (ce) begin
            alpha_q <= alpha;
            direct_q <= raw[14:0];
            upper <= palette_address[1];
            mix_first <= 0;
            if (compressed_q && compression[0] && packed_index[1])
                mix_first <= !compression[1] ? 4 : packed_index[0] ? 3 : 5;
        end
    end

    // Expand 5-bit channels before applying the DS modulation/decal
    // equations. Truncate to the 5-bit precision of this line buffer.
    function automatic [5:0] expand(input logic [4:0] c);
        expand = {c,|c};
    endfunction
    function automatic [5:0] modulate(input logic [5:0] a, input logic [4:0] b);
        logic [12:0] unused_amount;
        begin
            unused_amount = ({7'd0,a}+1'b1)*({7'd0,expand(b)}+1'b1)-1'b1;
            modulate = unused_amount[11:6];
        end
    endfunction
    wire [5:0] opacity = modulate(expand(fragment[19:15]),alpha_q);
    assign shaded[19:15] = !active || decal_q ? fragment[19:15] : opacity[5:1];
    // NITRO Programming Manual, tables 6-12/6-13. Highlight modulates
    // each channel by vertex red and adds the per-channel table offset.
    wire [14:0] toon = toon_table[fragment[4:0]];
    for (genvar n=0; n<15; n+=5) begin : g_color
        wire [4:0] c0 = tex_data[2][n+:5];
        wire [4:0] c1 = tex_data[2][16+n+:5];
        wire [8:0] mixed = c0 * mix_first + c1 * (9'd8 - {5'd0,mix_first});
        wire [4:0] texel = direct_format ? direct_q[n+:5] : mix_first != 0 ?
                           mixed[7:3] : upper ? c1 : c0;
        // The bank returns the palette word on the free master edge
        // after CE and holds it through pauses. Split palette selection
        // from shading without delaying the enabled raster write.
        logic [5:0] channel;
        always_ff @(posedge clk) if (!ce) channel <= expand(texel);
        wire [4:0] base = fragment[n+:5];
        wire [11:0] decal_amount = channel*expand(alpha_q) +
                                  expand(base)*(12'd63-{6'd0,expand(alpha_q)});
        wire [4:0] decal_color = alpha_q == 0 ? base : alpha_q == 31 ? channel[5:1] : decal_amount[11:7];
        wire [4:0] entry = toon[n+:5];
        wire [4:0] intensity = !toon_q ? base : highlight ? fragment[4:0] : entry;
        wire [5:0] lit = active ? modulate(channel,intensity) : expand(intensity);
        wire [6:0] sum = {1'b0,lit} + (toon_q && highlight ? {1'b0,expand(entry)} : 7'd0);
        assign shaded[n+:5] = active && decal_q ? decal_color : sum[6] ? 31 : sum[5:1];
        wire unused = &{1'b0,mixed,decal_amount,sum[0]};
    end
    wire unused = &{1'b0,palette_address[0],tex_data[2],partial[14][39:24],opacity[0]};
endmodule
