// SPDX-License-Identifier: GPL-3.0-or-later
// One pair of independent synchronous RAM ports. The bank merges
// same-address writes before they reach this module. Read data is only
// consumed in the read phase, when neither write enable can be asserted.
module nds_video_bank_ram #(
    parameter int WIDTH = 10,
    parameter int DEPTH_LOG = 15
) (
    input logic clk,
    input logic [DEPTH_LOG-1:0] addr_a, addr_b,
    input logic write_a, write_b,
    input logic [WIDTH-1:0] data_a, data_b,
    output logic [WIDTH-1:0] q_a, q_b
);
    (* ramstyle = "M20K, no_rw_check" *) reg [WIDTH-1:0] ram [0:(1<<DEPTH_LOG)-1];
    always @(posedge clk) begin
        if (write_a) ram[addr_a] <= data_a;
        q_a <= ram[addr_a];
    end
    always @(posedge clk) begin
        if (write_b) ram[addr_b] <= data_b;
        q_b <= ram[addr_b];
    end
endmodule
