// SPDX-License-Identifier: GPL-3.0-or-later
// NITRO Programming Manual 6.2.7. Sort whole polygons, keeping all the
// triangles of a clipped fan together. Opaque polygons are always first.
// Four lanes and two registered reductions take at most
// 512 * (1 + 128 + 2 + 1) = 67584 enables, even in a shortened VBlank.
module nds_video_fx_order (
    input  logic clk, reset, ce,
    input  logic front, store, swap, translucent, manual, rectangle,
    input  logic [9:0] polygons, length,
    input  logic [8:0] top_y, bottom_y, first_index, request,
    output logic [8:0] index,
    output logic busy, ordered_rectangle
);
    // Primary sort by maximum LCD Y, then minimum LCD Y. The original
    // index breaks ties and is the only key for manual translucent lists.
    wire [17:0] y_key = translucent && manual ? 0 : {bottom_y,top_y};
    // The final fan store knows whether all four projected corners form
    // a rectangle. Carry this bit to every member, outside the sort key.
    wire [37:0] group_data = {rectangle,translucent,y_key,first_index,length[8:0]};
    wire [8:0] group_index = polygons[8:0] - 9'd1;
    // The rasterizer sees a zero list length throughout EMIT.
    (* ramstyle = "MLAB, no_rw_check" *) logic [9:0] ordered [0:511];
    logic [37:0] best [0:3];
    logic [37:0] finalist [0:1];
    logic [37:0] winner;
    logic [27:0] previous;
    logic [9:0] total, produced;
    logic [8:0] offset;
    logic [7:0] scan, batches;
    logic [3:0] last_valid;
    localparam logic [2:0] IDLE=0, PRIME=1, SEARCH=2, REDUCE=3, SELECT_BEST=4, EMIT=5;
    logic [2:0] state;
    assign busy = state != IDLE;
    wire [8:0] triangle = winner[17:9] + offset;
    wire final_batch = scan == batches;

    // Keep the four simple dual-port memories at module scope for Quartus.
    // The high address bit selects opposite lists for reading and writing.
    (* ramstyle = "MLAB, no_rw_check" *) logic [37:0] groups0 [0:255];
    (* ramstyle = "MLAB, no_rw_check" *) logic [37:0] groups1 [0:255];
    (* ramstyle = "MLAB, no_rw_check" *) logic [37:0] groups2 [0:255];
    (* ramstyle = "MLAB, no_rw_check" *) logic [37:0] groups3 [0:255];
    logic [37:0] item0, item1, item2, item3;
    wire [7:0] write_addr = {!front,group_index[8:2]};
    wire [7:0] read_addr = {front,scan[6:0]};
    always_ff @(posedge clk) begin
        if (ce) begin
            if (store && group_index[1:0] == 0) groups0[write_addr] <= group_data;
            if (store && group_index[1:0] == 1) groups1[write_addr] <= group_data;
            if (store && group_index[1:0] == 2) groups2[write_addr] <= group_data;
            if (store && group_index[1:0] == 3) groups3[write_addr] <= group_data;
            if (state == PRIME || state == SEARCH) begin
                item0 <= groups0[read_addr];
                item1 <= groups1[read_addr];
                item2 <= groups2[read_addr];
                item3 <= groups3[read_addr];
            end
        end
    end

    for (genvar n=0; n<4; n++) begin : g_lane
        wire [37:0] item = n == 0 ? item0 : n == 1 ? item1 : n == 2 ? item2 : item3;
        always_ff @(posedge clk) begin
            if (ce) begin
                // The all-ones key can also name translucent index 511
                // at Y=511. Its fan has no room for a second triangle,
                // so a tied sentinel must also describe a singleton.
                if (state == PRIME) best[n] <= {1'b0,{37{1'b1}}};
                // Unwritten lanes in the last batch hold older polygons.
                if (state == SEARCH && (!final_batch || last_valid[n]) &&
                    (produced == 0 || item[36:9] > previous) && item[36:9] < best[n][36:9])
                    best[n] <= item;
            end
        end
    end

    // One compare and mux per stage between registers.
    function automatic [37:0] earlier(input logic [37:0] a, b);
        earlier = a[36:9] < b[36:9] ? a : b;
    endfunction

    always_ff @(posedge clk) begin
        if (ce) begin
            if (state == EMIT) ordered[produced[8:0]] <= {winner[37],triangle};
            {ordered_rectangle,index} <= ordered[request];
        end
    end

    // Append the winning polygon's contiguous range to the rasterizer's
    // indirection RAM before searching above the last emitted key.
    always_ff @(posedge clk) begin
        if (reset) state <= IDLE;
        else if (ce) begin
            if (swap) begin
                batches <= polygons[9:2] + {7'd0,|polygons[1:0]};
                case (polygons[1:0])
                    1: last_valid <= 4'b0001;
                    2: last_valid <= 4'b0011;
                    3: last_valid <= 4'b0111;
                    default: last_valid <= 4'b1111;
                endcase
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
                    if (final_batch) state <= REDUCE;
                end
                REDUCE: begin
                    finalist[0] <= earlier(best[0],best[1]);
                    finalist[1] <= earlier(best[2],best[3]);
                    state <= SELECT_BEST;
                end
                SELECT_BEST: begin
                    winner <= earlier(finalist[0],finalist[1]);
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
