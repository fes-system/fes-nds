// SPDX-License-Identifier: GPL-3.0-or-later
// NITRO Programming Manual 6.2.7. Sort whole polygons, keeping all the
// triangles of a clipped fan together. Opaque polygons are always first.
// Search even and odd entries together so 512 independent polygons take
// at most 512 * (1 + 256 + 1 + 1) = 132608 enables, inside VBlank.
module nds_video_fx_order (
    input  logic clk, reset, ce,
    input  logic front, store, swap, translucent, manual,
    input  logic [9:0] polygons, length,
    input  logic [8:0] top_y, bottom_y, first_index, request,
    output logic [8:0] index,
    output logic busy
);
    // Primary sort by maximum LCD Y, then minimum LCD Y. The original
    // index breaks ties and is the only key for manual translucent lists.
    wire [17:0] y_key = translucent && manual ? 0 : {bottom_y,top_y};
    wire [36:0] group_data = {translucent,y_key,first_index,length[8:0]};
    wire [8:0] group_index = polygons[8:0] - 9'd1;
    // The rasterizer sees a zero list length throughout EMIT.
    (* ramstyle = "MLAB, no_rw_check" *) logic [8:0] ordered [0:511];
    logic [36:0] best [0:1];
    logic [36:0] winner;
    logic [27:0] previous;
    logic [9:0] total, produced;
    logic [8:0] scan, pairs, offset;
    logic unpaired;
    localparam logic [2:0] IDLE=0, PRIME=1, SEARCH=2, SELECT_BEST=3, EMIT=4;
    logic [2:0] state;
    assign busy = state != IDLE;
    wire [8:0] triangle = winner[17:9] + offset;
    wire final_pair = scan == pairs;

    // At module scope Quartus can infer both simple dual-port MLABs.
    // The back list accepts one write while the front reads a pair.
    (* ramstyle = "MLAB, no_rw_check" *) logic [36:0] even_groups [0:511];
    (* ramstyle = "MLAB, no_rw_check" *) logic [36:0] odd_groups [0:511];
    logic [36:0] even_item, odd_item;
    always_ff @(posedge clk) begin
        if (ce) begin
            if (store && !group_index[0]) even_groups[{!front,group_index[8:1]}] <= group_data;
            if (store &&  group_index[0]) odd_groups[{!front,group_index[8:1]}] <= group_data;
            if (state == PRIME || state == SEARCH) begin
                even_item <= even_groups[{front,scan[7:0]}];
                odd_item <= odd_groups[{front,scan[7:0]}];
            end
        end
    end

    for (genvar n=0; n<2; n++) begin : g_half
        wire [36:0] item = n == 0 ? even_item : odd_item;
        always_ff @(posedge clk) begin
            if (ce) begin
                if (state == PRIME) best[n] <= '1;
                // The last odd entry may still hold an older list.
                if (state == SEARCH && !(n == 1 && final_pair && unpaired) &&
                    (produced == 0 || item[36:9] > previous) && item[36:9] < best[n][36:9])
                    best[n] <= item;
            end
        end
    end

    always_ff @(posedge clk) begin
        if (ce) begin
            if (state == EMIT) ordered[produced[8:0]] <= triangle;
            index <= ordered[request];
        end
    end

    // Append the winning polygon's contiguous range to the rasterizer's
    // indirection RAM before searching above the last emitted key.
    always_ff @(posedge clk) begin
        if (reset) state <= IDLE;
        else if (ce) begin
            if (swap) begin
                pairs <= polygons[9:1] + {8'd0,polygons[0]};
                unpaired <= polygons[0];
                total <= length;
                produced <= 0;
                scan <= 0;
                state <= length == 0 ? IDLE : PRIME;
            end else case (state)
                PRIME: begin
                    scan <= 1;
                    state <= SEARCH;
                end
                SEARCH: begin
                    scan <= scan + 1'b1;
                    if (final_pair) state <= SELECT_BEST;
                end
                SELECT_BEST: begin
                    winner <= best[0][36:9] < best[1][36:9] ? best[0] : best[1];
                    offset <= 0;
                    state <= EMIT;
                end
                EMIT: begin
                    produced <= produced + 1'b1;
                    offset <= offset + 1'b1;
                    if (triangle == winner[8:0]) begin
                        previous <= winner[36:9];
                        scan <= 0;
                        state <= produced + 1'b1 == total ? IDLE : PRIME;
                    end
                end
                default: ;
            endcase
        end
    end
endmodule
