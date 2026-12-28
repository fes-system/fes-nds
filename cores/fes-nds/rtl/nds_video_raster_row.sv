// SPDX-License-Identifier: GPL-3.0-or-later
// One synchronous read and one write per rolling row. During clear,
// read data is unused. Within a triangle consecutive fragments advance
// in X, and the pipeline drains before another triangle can revisit X.
module nds_video_raster_row (
    input  logic clk, read_en, write_en,
    input  logic [7:0] read_x, write_x,
    input  logic [58:0] data,
    output logic [58:0] q
);
    // Keep the four shallow rows in MLABs so the two geometry lists
    // can use the deep M20Ks. Read and write never need forwarding.
    (* ramstyle = "MLAB, no_rw_check" *) logic [58:0] ram [0:255];
    always_ff @(posedge clk) begin
        if (write_en) ram[write_x] <= data;
        if (read_en) q <= ram[read_x];
    end
endmodule
