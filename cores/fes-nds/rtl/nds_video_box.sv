// SPDX-License-Identifier: GPL-3.0-or-later
// GBATEK DS 3D Tests. BOX_TEST checks six faces, not a solid volume.
// Submit each face as a quad to the existing transform and clip stages.
// No vertex or polygon list entries are allocated for a visibility test.
module nds_video_box (
    input logic clk, reset, ce, accept, last,
    input logic [4:0] arg,
    input logic [31:0] param,
    input logic matrix_busy, clipping, face_hit,
    output logic active, result, start,
    output logic [2:0][15:0] corner
);
    logic [2:0][15:0] origin, extent;
    logic [4:0] index;
    logic seen;
    // The first two corners are on the low side of the second axis.
    // 00, 01, 11, 10 walks the perimeter without crossing the face.
    wire u = index[1] ^ index[0];
    wire v = index[1];
    logic [2:0] upper;
    always_comb begin
        case (index[4:3])
            0: upper = {v,u,index[2]};
            1: upper = {v,index[2],u};
            default: upper = {index[2],v,u};
        endcase
        for (int i=0; i<3; i++)
            corner[i] = origin[i] + (upper[i] ? extent[i] : 16'd0);
    end
    wire idle = !matrix_busy && !clipping;
    assign start = active && idle && index < 24;
    always_ff @(posedge clk) begin
        if (reset) begin
            active <= 0;
            seen <= 0;
            result <= 0;
            index <= 0;
            origin <= 0;
            extent <= 0;
        end else if (ce) begin
            if (accept) begin
                case (arg)
                    0: origin[1:0] <= param;
                    1: {extent[0],origin[2]} <= param;
                    2: extent[2:1] <= param;
                    default: ;
                endcase
                if (last) begin
                    active <= 1;
                    seen <= 0;
                    index <= 0;
                end
            end
            if (start) index <= index + 1'b1;
            if (active && face_hit) seen <= 1;
            if (active && idle && index == 24) begin
                active <= 0;
                result <= seen;
            end
        end
    end
endmodule
