// SPDX-License-Identifier: GPL-3.0-or-later
// NITRO Programming Manual 6.2.7. Stable polygon sort, preserving fan order.
// One copy and 19 binary radix passes take 20*(polygons+2) enabled clocks
// after SWAP. Even 2048 groups finish in 41000 clocks of a short VBlank.
module nds_video_fx_order (
    input  logic clk, reset, ce,
    input  logic front, store, swap, translucent, manual, rectangle, shadow,
    input  logic [11:0] polygons,
    input  logic [12:0] length,
    input  logic [8:0] top_y, bottom_y,
    input  logic [12:0] first_index,
    input  logic [10:0] request,
    output logic busy,
    output logic [12:0] ordered_first,
    output logic [2:0] ordered_count_minus_one,
    output logic [8:0] ordered_top, ordered_bottom,
    output logic ordered_rectangle, ordered_shadow
);
    // Every accepted member updates its polygon. Clipping a quad can
    // produce at most eight triangles, including across an index wrap
    // in the low three bits. Keep the actual bounds even in manual mode.
    wire [10:0] group_index = polygons[10:0] - 11'd1;
    wire [2:0] span = length[2:0] - first_index[2:0];
    wire [37:0] group_data = {shadow, rectangle, manual && translucent,
                              translucent, bottom_y, top_y, first_index, span};

    (* ramstyle = "M20K, no_rw_check" *) logic [37:0] groups0 [0:2047];
    (* ramstyle = "M20K, no_rw_check" *) logic [37:0] groups1 [0:2047];
    (* ramstyle = "M20K, no_rw_check" *) logic [37:0] scratch [0:2047];
    logic [37:0] item0, item1, temp, payload;
    logic [11:0] total, cursor;
    logic [4:0] pass;
    logic read_valid, write_valid, front_q, digit, following;
    logic [10:0] low, high, zeros;
    wire [10:0] dest = digit ? high : low;
    wire [10:0] address = busy ? cursor[10:0] : request;
    wire scatter = busy && write_valid && !swap;
    wire to_front = scatter && pass[0];

    // Even passes read the front and write scratch. Odd passes go back
    // to the front. The GX writer always owns the other bank. Ignore
    // read data from a bank being written, including stale pipeline data.
    always_ff @(posedge clk) begin
        if (ce && !reset) begin
            item0 <= groups0[address];
            item1 <= groups1[address];
            temp <= scratch[address];
            if (front ? store : to_front)
                groups0[front ? group_index : dest] <= front ? group_data : payload;
            if (front ? to_front : store)
                groups1[front ? dest : group_index] <= front ? payload : group_data;
            if (scatter && !pass[0])
                scratch[dest] <= payload;
        end
    end
    // A valid request with busy low returns its group after one CE.
    // Reset cancels every request. Like the payload, the read selector
    // can clock through reset without using the reset net as an enable.
    always_ff @(posedge clk) if (ce) front_q <= front;
    wire [37:0] ordered = front_q ? item1 : item0;
    assign {ordered_shadow, ordered_rectangle} = ordered[37:36];
    assign {ordered_bottom, ordered_top, ordered_first, ordered_count_minus_one} = ordered[33:0];

    // Pass zero copies in submission order, counting zeroes for bit 0.
    // Thereafter each pass stably partitions one bit and simultaneously
    // counts zeroes for the next. Higher bits take precedence, so the
    // final key is (translucent, bottom, top), with manual translucents
    // tied. The order of ties always remains the order of submission.
    wire [37:0] source = pass[0] ? temp : ordered;
    wire [20:0] key = {1'b0, source[34], source[35] ? 18'd0 : source[33:16], 1'b0};
    always_ff @(posedge clk) if (ce) begin
        payload <= source;
        {following, digit} <= key[pass+:2];
    end

    // The address for an empty high bucket may wrap at 2048. Such a
    // bucket has no writes. Only the read cursor needs the terminal bit.
    wire [10:0] next_zeros = zeros + {10'd0,!following};
    always_ff @(posedge clk) begin
        if (reset) begin
            busy <= 0;
            pass <= 0;
            read_valid <= 0;
            write_valid <= 0;
        end else if (ce) begin
            if (swap) begin
                busy <= polygons != 0 && length != 0;
                total <= polygons;
                cursor <= 0;
                pass <= 0;
                low <= 0;
                high <= 0;
                zeros <= 0;
                read_valid <= 0;
                write_valid <= 0;
            end else if (busy) begin
                read_valid <= cursor != total;
                write_valid <= read_valid;
                if (cursor != total) cursor <= cursor + 1'b1;
                if (write_valid) begin
                    if (!read_valid) begin
                        // The final scatter includes the last count.
                        busy <= pass != 19;
                        pass <= pass == 19 ? 0 : pass + 1'b1;
                        cursor <= 0;
                        low <= 0;
                        high <= next_zeros;
                        zeros <= 0;
                    end else begin
                        zeros <= next_zeros;
                        if (digit) high <= high + 1'b1;
                        else low <= low + 1'b1;
                    end
                end
            end
        end
    end
endmodule
