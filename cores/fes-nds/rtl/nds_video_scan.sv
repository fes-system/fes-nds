// SPDX-License-Identifier: GPL-3.0-or-later
// Filter sorted GX groups for one LCD row. The sorter samples request on
// every rising edge, including the edge that starts or replaces a scan.
module nds_video_scan (
    input  logic clk, reset, start,
    input  logic [7:0] row,
    input  logic [11:0] groups,
    output logic [10:0] request,
    input  logic [12:0] ordered_first,
    input  logic [2:0] ordered_count_minus_one,
    input  logic [8:0] ordered_top, ordered_bottom,
    input  logic ordered_rectangle, ordered_shadow,
    output logic valid, last, empty,
    output logic [12:0] index,
    output logic rectangle,
    input  logic ready
);
    logic active, held;
    logic [8:0] y;
    logic [11:0] cursor, total;
    logic [2:0] member;
    wire done = cursor == total;
    // Include horizontal edges and dots. Off-row shadow groups still
    // participate in stencil transitions at raster SETUP.
    wire hit = ordered_shadow || (ordered_top <= y && y <= ordered_bottom);
    wire end_fan = member == ordered_count_minus_one;

    // Retain one member until the next hit proves it isn't last. Misses
    // can advance past a held member even if the FIFO is full. At end of
    // scan, emit that member or a single empty-row marker.
    assign valid = active && !reset && !start && (done || (held && hit));
    assign last = valid && done;
    assign empty = last && !held;
    wire space = !held || ready;
    wire advance = active && !done && (!hit || (space && end_fan));
    wire [11:0] next_cursor = cursor + 12'd1;
    // A stall or another member needs the same synchronous RAM word.
    assign request = start ? 11'd0 : advance ? next_cursor[10:0] : cursor[10:0];

    always_ff @(posedge clk) begin
        if (reset || start) begin
            active <= start && !reset;
            y <= {1'b0,row};
            total <= groups;
            cursor <= 0;
            member <= 0;
            held <= 0;
            index <= 0;
            rectangle <= 0;
        end else if (active) begin
            if (done) begin
                if (ready) active <= 0;
            end else begin
                if (advance) cursor <= next_cursor;
                if (hit && space) begin
                    held <= 1;
                    index <= ordered_first + {10'd0,member};
                    rectangle <= ordered_rectangle;
                    member <= end_fan ? 3'd0 : member + 3'd1;
                end
            end
        end
    end
endmodule
