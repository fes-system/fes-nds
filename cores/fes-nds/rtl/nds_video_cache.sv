// SPDX-License-Identifier: GPL-3.0-or-later
// One immutable front list per frame. The scanner can queue references
// to the same triangle on several rows before the rasterizer reads it.
module nds_video_cache (
    input  logic clk, reset, flush,
    input  logic valid, last, empty, rectangle,
    input  logic [12:0] index,
    input  logic [7:0] row,
    output logic ready,
    output logic load_valid,
    output logic [12:0] load_index,
    input  logic load_ready,
    input  logic [379:0] load_data,
    output logic q_valid, q_last, q_empty, q_rectangle,
    output logic [7:0] q_row,
    input  logic pop,
    output logic [379:0] payload
);
    // At most 192*8192 tickets between flushes. Ticket zero invalidates
    // a slot. The most recent ticket for that slot pins every earlier
    // reference, since the rasterizer consumes them strictly in order.
    logic [20:0] issued, retired;
    wire [20:0] ticket = issued + 21'd1;
    wire cancel = reset || flush;
    localparam logic [1:0] CLEAR=0, IDLE=1, CHECK=2, LOAD=3;
    logic [1:0] state;
    logic [8:0] clear_slot;
    logic [7:0] row_q;
    logic last_q, empty_q, rectangle_q;
    wire [8:0] slot = load_index[8:0];

    // Reserve room on admission. Only one lookup is outstanding, so
    // neither a cache hit nor a returning load needs to wait for space.
    wire full = issued[5:0] == {~retired[5],retired[4:0]};
    assign ready = !cancel && state == IDLE && !full;
    wire accept = valid && ready;
    (* ramstyle = "MLAB, no_rw_check" *) logic [24:0] tags [0:511];
    logic [24:0] tag;
    wire hit = |tag[20:0] && tag[24:21] == load_index[12:9];
    wire pinned = tag[20:0] > retired;
    assign load_valid = !cancel && state == LOAD;
    wire fill = load_valid && load_ready;
    wire push = fill || (!cancel && state == CHECK && (empty_q || hit));
    always_ff @(posedge clk) begin
        if (accept) begin
            tag <= tags[index[8:0]];
            load_index <= index;
            row_q <= row;
            last_q <= last;
            empty_q <= empty;
            rectangle_q <= rectangle;
        end
        if (!cancel && (state == CLEAR || (push && !empty_q)))
            tags[state == CLEAR ? clear_slot : slot] <= state == CLEAR ? 25'd0 :
                                                       {load_index[12:9],ticket};
    end
    always_ff @(posedge clk) begin
        if (cancel) begin
            state <= CLEAR;
            clear_slot <= 0;
        end else case (state)
            CLEAR: begin
                clear_slot <= clear_slot + 9'd1;
                if (&clear_slot) state <= IDLE;
            end
            IDLE: if (accept) state <= CHECK;
            CHECK: begin
                if (hit || empty_q) state <= IDLE;
                else if (!pinned) state <= LOAD;
            end
            LOAD: if (fill) state <= IDLE;
        endcase
    end

    // The head is independent of the producer, even during a conflict
    // with an older queued alias. The slot is released on the pop edge,
    // so a refill can never write the word being read on that edge.
    (* ramstyle = "MLAB, no_rw_check" *) logic [19:0] queue [0:31];
    (* ramstyle = "M20K, no_rw_check" *) logic [379:0] data [0:511];
    wire [8:0] head_slot;
    assign {q_row,q_last,q_empty,q_rectangle,head_slot} = queue[retired[4:0]];
    assign q_valid = !cancel && issued[5:0] != retired[5:0];
    wire take = pop && q_valid;
    always_ff @(posedge clk) begin
        if (push) queue[issued[4:0]] <= {row_q,last_q,empty_q,rectangle_q,slot};
        if (fill) data[slot] <= load_data;
        if (take && !q_empty) payload <= data[head_slot];
        if (cancel) begin
            issued <= 0;
            retired <= 0;
        end else begin
            if (push) issued <= ticket;
            if (take) retired <= retired + 21'd1;
        end
    end
endmodule
