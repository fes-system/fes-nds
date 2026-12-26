// SPDX-License-Identifier: GPL-3.0-or-later
// GBATEK DS 3D Toon, Edge, Fog. Edge marking replaces RGB before fog
// blends the resolved pixel, including the rear plane, for 2D composition.
module nds_video_fx (
    input  logic clk, reset, ce,
    input  logic write,
    input  logic [11:2] addr,
    input  logic [31:0] wdata,
    input  logic [3:0] wstrb,
    input  logic [11:5] control,
    input  logic [35:0] scanout, // fog flag, Z, alpha, RGB
    input  logic [3:0] mark,     // boundary flag, polygon ID / 8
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
    wire [14:0] z = scanout[34:20];
    wire [14:0] distance = z < fog_offset ? 15'd0 : z - fog_offset;
    wire [3:0] shift = control[11:8];
    wire [24:0] scaled = {10'd0,distance} << shift;
    wire beyond = |scaled[24:15] || (shift > 10 && |distance);
    wire [4:0] hi = beyond ? 31 : scaled[14:10];
    wire [4:0] lo = beyond || hi == 0 ? hi : hi - 1'b1;
    wire [10:0] t = {1'b0,scaled[9:0]};
    wire [10:0] complement = 11'd1024 - t;
    wire [16:0] interp = density[lo] * complement + density[hi] * t;
    wire [7:0] amount = &interp[16:10] ? 8'd128 : {1'b0,interp[16:10]};
    wire [14:0] rgb = control[5] && mark[3] ? edge_color[mark[2:0]] : scanout[14:0];
    wire [19:0] rgba = {scanout[19:15],rgb};
    for (genvar n=0; n<20; n+=5) begin : g_fog
        wire [4:0] base = rgba[n+:5];
        wire [4:0] fog = fog_color[n+:5];
        // RGB expands to six bits, alpha stays at five.
        wire [5:0] a = {base,n != 15 && |base};
        wire [5:0] b = {fog,n != 15 && |fog};
        wire [7:0] kept = 8'd128 - amount;
        wire [12:0] mixed = a * kept + b * amount;
        wire apply_fog = control[7] && scanout[35] && (n == 15 || !control[6]);
        assign pixel[n+:5] = apply_fog ? mixed[12:8] : base;
        wire unused = &{1'b0,mixed[7:0]};
    end
    wire unused = &{1'b0,interp[9:0],wdata};
endmodule
