// SPDX-License-Identifier: GPL-3.0-or-later
// NITRO Programming Manual 6.2.7. Sort whole polygons, keeping all the
// triangles of a clipped fan together. Opaque polygons are always first.
// With 256 entries the worst case costs 66048 enables, inside VBlank.
module nds_video_fx_order (
    input  logic clk, reset, ce,
    input  logic front, store, swap, translucent, manual,
    input  logic [8:0] polygons, length, top_y, bottom_y,
    input  logic [7:0] first_index,
    input  logic [7:0] request,
    output logic [7:0] index,
    output logic busy
);
    // Primary sort by maximum LCD Y, then minimum LCD Y. The original
    // index breaks ties and is the only key for manual translucent lists.
    wire [17:0] y_key = translucent && manual ? 0 : {bottom_y,top_y};
    (* ramstyle = "MLAB, no_rw_check" *) logic [34:0] groups [0:511];
    (* ramstyle = "MLAB" *) logic [7:0] ordered [0:255];
    logic [34:0] item, best;
    logic [26:0] previous;
    logic [8:0] count, total, scan, produced;
    logic [7:0] offset;
    localparam logic [1:0] IDLE=0, PRIME=1, SEARCH=2, EMIT=3;
    logic [1:0] state;
    assign busy = state != IDLE;
    wire [7:0] triangle = best[15:8] + offset;
    always_ff @(posedge clk) begin
        if (ce) begin
            if (store)
                groups[{!front,polygons[7:0]-8'd1}] <=
                    {translucent,y_key,first_index,length[7:0]};
            if (state == PRIME || state == SEARCH)
                item <= groups[{front,scan[7:0]}];
            if (state == EMIT) ordered[produced[7:0]] <= triangle;
            index <= ordered[request];
        end
    end

    // Select the smallest key above the last emitted one, then append
    // that polygon's contiguous range to the rasterizer's indirection RAM.
    always_ff @(posedge clk) begin
        if (reset) state <= IDLE;
        else if (ce) begin
            if (swap) begin
                count <= polygons;
                total <= length;
                produced <= 0;
                scan <= 0;
                state <= length == 0 ? IDLE : PRIME;
            end else case (state)
                PRIME: begin
                    best <= '1;
                    scan <= 1;
                    state <= SEARCH;
                end
                SEARCH: begin
                    if ((produced == 0 || item[34:8] > previous) && item[34:8] < best[34:8])
                        best <= item;
                    scan <= scan + 1'b1;
                    offset <= 0;
                    if (scan == count) state <= EMIT;
                end
                EMIT: begin
                    produced <= produced + 1'b1;
                    offset <= offset + 1'b1;
                    if (triangle == best[7:0]) begin
                        previous <= best[34:8];
                        scan <= 0;
                        state <= produced + 1'b1 == total ? IDLE : PRIME;
                    end
                end
                default: ;
            endcase
        end
    end
endmodule
