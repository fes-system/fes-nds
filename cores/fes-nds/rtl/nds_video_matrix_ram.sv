// SPDX-License-Identifier: GPL-3.0-or-later
// One GX row or column bank. An enabled read prefetches the next dot
// product's operand. The caller never consumes a colliding read.
module nds_video_matrix_ram #(
    parameter int BITS = 4
) (
    input  logic clk, ce, write,
    input  logic [BITS-1:0] rd, wr,
    input  logic [31:0] data,
    output logic [31:0] q
);
    (* ramstyle = "MLAB, no_rw_check" *) logic [31:0] words [0:(1<<BITS)-1];
    always_ff @(posedge clk) begin
        if (ce && write) words[wr] <= data;
        if (ce) q <= words[rd];
    end
endmodule
