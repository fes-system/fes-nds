// SPDX-License-Identifier: GPL-3.0-or-later
// Stream the immutable front list in row order while the guest builds
// the next list. Only list admission and raster consumption use CE.
// Sorting, prefetch and both directions of Bank B traffic keep running.
module nds_video_list (
    input  logic clk, reset, ce, vblank, front, store, swap,
    input  logic translucent, manual, rectangle, shadow,
    input  logic [11:0] polygons,
    input  logic [12:0] length,
    input  logic [8:0] top_y, bottom_y,
    input  logic [12:0] first_index,
    input  logic [379:0] store_data,
    input  logic [8:0] line,
    input  logic [11:0] line_cycle,
    input  logic list_read,
    output logic row_empty, polygon_last, polygon_rectangle,
    output logic [379:0] triangle,
    output logic gx_hold, gx_valid, gx_write,
    output logic [14:0] gx_addr,
    output logic [255:0] gx_wdata,
    input  logic gx_ready,
    input  logic [255:0] gx_rdata
);
    logic sorting, ordered_rectangle, ordered_shadow;
    logic [8:0] ordered_top, ordered_bottom;
    logic [10:0] request;
    logic [12:0] ordered_first;
    logic [2:0] ordered_count_minus_one;
    nds_video_fx_order order_ram (
        .clk, .reset, .ce(1'b1), .front, .store(ce && store), .swap(ce && swap),
        .translucent, .manual, .rectangle, .shadow, .polygons, .length,
        .top_y, .bottom_y, .first_index, .request, .busy(sorting),
        .ordered_first, .ordered_count_minus_one, .ordered_top, .ordered_bottom,
        .ordered_rectangle, .ordered_shadow
    );

    // A repeated frame reuses the already sorted groups. Restart even
    // when the previous scan was still catching up with a late row.
    logic [11:0] groups;
    logic [7:0] row;
    logic pending, valid, last, empty, ready, rect;
    logic [12:0] index;
    wire flush = ce && vblank;
    wire [8:0] target = line >= 261 ? line - 9'd261 : line + 9'd2;
    wire rendering = groups != 0 && target < 192;
    // When the rasterizer runs out of time, abandon unissued members
    // of the expired row. The cache drains any already admitted member
    // under its original row number, including a stalled Bank B load.
    wire behind = rendering && row < target[7:0];
    wire start = (pending || behind) && !sorting && groups != 0;
    wire [7:0] scan_row = behind ? target[7:0] : row;
    always_ff @(posedge clk) begin
        if (reset) begin
            groups <= 0;
            pending <= 0;
        end else if (flush) begin
            if (swap) groups <= polygons;
            row <= 0;
            pending <= 1;
        end else if (start) begin
            row <= scan_row;
            pending <= 0;
        end else if (last && ready && row != 191) begin
            pending <= 1;
            row <= row + 1'b1;
        end
    end
    nds_video_scan scan (
        .clk, .reset(reset || flush), .start, .row(scan_row), .groups, .request,
        .ordered_first, .ordered_count_minus_one, .ordered_top, .ordered_bottom,
        .ordered_rectangle, .ordered_shadow,
        .valid, .last, .empty, .index, .rectangle(rect), .ready
    );

    logic load_valid, load_ready, store_ready;
    logic [12:0] load_index;
    logic [379:0] load_data;
    logic q_valid, q_last, q_empty, q_rectangle;
    logic [7:0] q_row;
    wire head = q_valid && q_row == target[7:0];
    wire first = line_cycle == 0;
    wire read = list_read && !first && line_cycle < 2104;
    wire row_wait = rendering && (first || read) && !head;
    // At the deadline the rasterizer drops the rest of the row. Retire
    // those references on free clocks, never consuming a future row.
    wire drop = rendering && q_valid && q_row < target[7:0];
    wire take = rendering && ce && head && (first ? q_empty : read);
    assign row_empty = !rendering || q_empty;
    always_ff @(posedge clk) if (take) begin
        polygon_last <= q_last;
        polygon_rectangle <= q_rectangle;
    end
    nds_video_cache cache (
        .clk, .reset, .flush, .valid, .last, .empty, .rectangle(rect), .index, .row, .ready,
        .load_valid, .load_index, .load_ready, .load_data,
        .q_valid, .q_last, .q_empty, .q_rectangle, .q_row, .pop(take || drop), .payload(triangle)
    );

    // The guest always provides a free edge before the next bus CE.
    // Reserve the next idle transfer for a store or swap, except while
    // that very CE needs a load. Both grants hold until CE consumes them.
    wire writer = store || swap;
    always_ff @(posedge clk)
        gx_hold <= !reset && !ce && (row_wait || (writer && !store_ready));
    nds_video_transfer transfer (
        .clk, .reset, .flush, .front,
        .store_pending(writer && !row_wait), .store(ce && store),
        .store_index(length), .store_data, .store_ready,
        .load_valid, .load_index, .load_ready, .load_data,
        .gx_valid, .gx_write, .gx_addr, .gx_wdata, .gx_ready, .gx_rdata
    );
endmodule
