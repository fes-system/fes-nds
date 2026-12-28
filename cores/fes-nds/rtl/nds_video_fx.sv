// SPDX-License-Identifier: GPL-3.0-or-later
// GBATEK DS 3D Toon, Edge, Fog. Edge marking replaces RGB before fog
// blends the resolved pixel, including the rear plane, for 2D composition.
module nds_video_fx (
    input  logic clk, reset, ce,
    input  logic write,
    input  logic [11:2] addr,
    input  logic [31:0] wdata,
    input  logic [3:0] wstrb,
    input  logic [11:4] control,
    input  logic [14:0] center_z, center_rgb,
    input  logic [2:0] center_group,
    input  logic [4:0] coverage,
    input  logic [19:0] under,
    input  logic [20:0] scanout, // fog flag, alpha, RGB
    input  logic mark, smooth_edge,
    output logic [31:0][14:0] toon_table,
    output logic [19:0] pixel
);
    logic [7:0][14:0] edge_color;
    logic [31:0][6:0] density;
    logic [19:0] fog_color;
    logic [14:0] fog_offset;

    // Aligned MMIO words hold two RGB555 entries or four 7-bit densities.
    // These are write-only registers. Byte writes preserve adjacent entries.
    always_ff @(posedge clk) begin
        if (reset) begin
            toon_table <= 0;
            edge_color <= 0;
            density <= 0;
            fog_color <= 0;
            fog_offset <= 0;
        end else if (ce && write) begin
            for (int i=0; i<2; i++) begin
                if (addr[11:6] == 6'h0e) begin
                    if (wstrb[2*i])   toon_table[{addr[5:2],i[0]}][7:0]  <= wdata[16*i+:8];
                    if (wstrb[2*i+1]) toon_table[{addr[5:2],i[0]}][14:8] <= wdata[16*i+8+:7];
                end
                if (addr[11:4] == 8'h33) begin
                    if (wstrb[2*i])   edge_color[{addr[3:2],i[0]}][7:0]  <= wdata[16*i+:8];
                    if (wstrb[2*i+1]) edge_color[{addr[3:2],i[0]}][14:8] <= wdata[16*i+8+:7];
                end
            end
            if (addr[11:5] == 7'h1b)
                for (int i=0; i<4; i++)
                    if (wstrb[i]) density[{addr[4:2],i[1:0]}] <= wdata[8*i+:7];
            if ({addr,2'b0} == 12'h358) begin
                if (wstrb[0]) fog_color[7:0] <= wdata[7:0];
                if (wstrb[1]) fog_color[14:8] <= wdata[14:8];
                if (wstrb[2]) fog_color[19:15] <= wdata[20:16];
            end
            if ({addr,2'b0} == 12'h35c) begin
                if (wstrb[0]) fog_offset[7:0] <= wdata[7:0];
                if (wstrb[1]) fog_offset[14:8] <= wdata[14:8];
            end
        end
    end

    // The first density applies through offset + one interval. Normalize
    // the distance to intervals with ten fractional bits for interpolation.
    wire [15:0] distance = {1'b0,center_z} - {1'b0,fog_offset};
    wire [3:0] shift = control[11:8];
    wire [24:0] scaled = {10'd0,distance[14:0]} << shift;
    wire beyond = |scaled[24:15] || (shift > 10 && |distance[14:0]);
    wire [4:0] index = scaled[14:10];
    // Choose both endpoints in parallel. Below the offset or beyond
    // the table, identical endpoints make the fractional part irrelevant.
    wire [31:0][6:0] preceding = {density[30:0],density[0]};
    wire [6:0] limit = distance[15] ? density[0] : density[31];
    // Capture only on the first free edge. A longer pause must keep
    // this center pixel even as the read port fetches its neighbor.
    logic center_pending;
    logic [6:0] lo, hi;
    logic [9:0] fraction;
    always_ff @(posedge clk) begin
        center_pending <= ce;
        if (center_pending) begin
            lo <= distance[15] || beyond ? limit : preceding[index];
            hi <= distance[15] || beyond ? limit : density[index];
            fraction <= scaled[9:0];
        end
    end
    wire [10:0] complement = 11'd1024 - {1'b0,fraction};
    wire [16:0] interp = lo * complement + hi * fraction;
    wire [6:0] amount = interp[16:10];
    // NITRO Table 6-20. Resolve both possible edge colors on the
    // first free edge, before the right neighbor selects the outline.
    // A transparent destination affects only alpha. Edge marking
    // uses half coverage independent of the slope.
    wire [19:0] front = {5'd31,center_rgb};
    wire [19:0] ink = {5'd31,edge_color[center_group]};
    logic [14:0] ink_q;
    logic [19:0] soft_rgb, soft_ink;
    always_ff @(posedge clk) if (center_pending) ink_q <= ink[14:0];
    for (genvar n=0; n<20; n+=5) begin : g_aa
        wire [5:0] a = {front[n+:5],n != 15 && |front[n+:5]};
        wire [5:0] b = {under[n+:5],n != 15 && |under[n+:5]};
        wire [5:0] c = {ink[n+:5],n != 15 && |ink[n+:5]};
        wire signed [6:0] delta = $signed({1'b0,b}) - $signed({1'b0,a});
        wire signed [11:0] weighted = delta * $signed({1'b0,~coverage});
        wire [11:0] mixed = {1'b0,a,5'd0} + $unsigned(weighted);
        wire [6:0] half_sum = {1'b0,c} + {1'b0,b};
        wire transparent = n != 15 && under[19:15] == 0;
        always_ff @(posedge clk) if (center_pending) begin
            soft_rgb[n+:5] <= transparent ? front[n+:5] : mixed[10:6];
            soft_ink[n+:5] <= transparent ? ink[n+:5] : half_sum[6:2];
        end
        wire unused = &{1'b0,mixed[11],mixed[5:0],half_sum[1:0]};
    end
    wire outline = control[5] && mark;
    wire [19:0] rgba = control[4] && smooth_edge ? (outline ? soft_ink : soft_rgb) :
                       outline ? {scanout[19:15],ink_q} : scanout[19:0];
    for (genvar n=0; n<20; n+=5) begin : g_fog
        wire [4:0] base = rgba[n+:5];
        wire [4:0] fog = fog_color[n+:5];
        // RGB expands to six bits, alpha stays at five.
        wire [5:0] a = {base,n != 15 && |base};
        wire [5:0] b = {fog,n != 15 && |fog};
        // Blend as a signed difference. A table value of 127 means
        // full fog, so that endpoint bypasses interpolation rounding.
        wire signed [6:0] delta = $signed({1'b0,b}) - $signed({1'b0,a});
        wire signed [13:0] weighted = delta * $signed({1'b0,amount});
        wire [13:0] mixed = {1'b0,a,7'd0} + $unsigned(weighted);
        wire apply_fog = control[7] && scanout[20] && (n == 15 || !control[6]);
        assign pixel[n+:5] = !apply_fog ? base : &amount ? fog : mixed[12:8];
        wire unused = &{1'b0,mixed[13],mixed[7:0]};
    end
    wire unused = &{1'b0,interp[9:0],wdata};
endmodule
