// SPDX-License-Identifier: GPL-3.0-or-later
// One synchronous read and one write per rolling row. During clear,
// read data is unused. Within a triangle consecutive fragments advance
// in X, and the pipeline drains before another triangle can revisit X.
module nds_video_raster_row (
    input  logic clk, read_en, write_en,
    input  logic [7:0] read_x, write_x,
    input  logic [49:0] data,
    output logic [49:0] q
);
    // The upper ten bits would occupy a second block for 2,560 bits.
    // Both lanes share the same synchronous addresses and enables.
    (* ramstyle = "M20K, no_rw_check" *) logic [39:0] ram [0:255];
    (* ramstyle = "MLAB, no_rw_check" *) logic [9:0] upper [0:255];
    always_ff @(posedge clk) begin
        if (write_en) begin
            ram[write_x] <= data[39:0];
            upper[write_x] <= data[49:40];
        end
        if (read_en) q <= {upper[read_x],ram[read_x]};
    end
endmodule
