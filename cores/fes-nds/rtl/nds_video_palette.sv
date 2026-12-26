// SPDX-License-Identifier: GPL-3.0-or-later
// The CPU and renderer share one palette read port. nds_machine leaves
// at least one free edge between bus enables. Use it for the pixel read
// and the whole-word writeback. A same-address pixel sees the old word.
module nds_video_palette (
    input  logic clk, ce,
    input  logic [7:0] cpu_addr, pixel_addr,
    input  logic [31:0] wdata,
    input  logic [1:0] half_en,
    output logic [31:0] cpu_data, pixel_data
);
    (* ramstyle = "M20K, no_rw_check" *) logic [31:0] palette [0:255];
    logic pending = 0;
    logic [7:0] cpu, pixel;
    logic [31:0] data, q, held;
    logic [1:0] lanes;
    wire [31:0] merged = {lanes[1] ? data[31:16] : q[31:16],
                          lanes[0] ? data[15:0] : q[15:0]};
    always_ff @(posedge clk) begin
        pending <= ce;
        if (ce) begin
            cpu <= cpu_addr;
            pixel <= pixel_addr;
            lanes <= half_en;
            data <= wdata;
        end
        if (pending) held <= q;
    end
    always_ff @(posedge clk) begin
        if (ce || pending) q <= palette[ce ? cpu_addr : pixel];
        if (pending && |lanes) palette[cpu] <= merged;
    end
    assign cpu_data = pending ? q : held;
    assign pixel_data = cpu == pixel ? held : q;
endmodule
