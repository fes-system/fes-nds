// SPDX-License-Identifier: GPL-3.0-or-later
// GBATEK DS 3D Geometry Commands. Translate packed command bytes and
// direct writes to the same 40-bit queue. A zero-argument command takes
// a queue slot without consuming a parameter word from the guest.
module nds_video_fifo (
    input  logic clk, reset, ce,
    input  logic write,
    input  logic [9:2] port,
    input  logic [31:0] wdata,
    output logic ready, expanding, test_pending, stack_pending,
    output logic [8:0] count,
    input  logic consume,
    output logic [7:0] opcode,
    output logic [31:0] param,
    output logic [4:0] arg,
    output logic last
);
    function automatic [5:0] words(input logic [7:0] op);
        case (op)
            'h00,'h11,'h15,'h41: words = 0;
            'h16,'h18: words = 16;
            'h17,'h19: words = 12;
            'h1a: words = 9;
            'h1b,'h1c,'h70: words = 3;
            'h23,'h71: words = 2;
            'h34: words = 32;
            default: words = 1;
        endcase
    endfunction
    logic [31:0] packet;
    logic [4:0] pos;
    logic [7:0] head, tail;
    (* ramstyle = "MLAB, no_rw_check" *) logic [39:0] fifo [0:255];
    logic [39:0] read_q, bypass_q;
    logic bypass;
    wire [5:0] length = words(packet[7:0]);
    wire direct = port >= 'h10;
    wire auto_word = packet != 0 && length == 0;
    wire issue = write && ready;
    wire push = auto_word ? packet[7:0] != 0 && !count[8] :
                           issue && (direct || packet != 0);
    wire [39:0] next_word = {direct && !auto_word ? port : packet[7:0], wdata};
    wire [7:0] read_addr = consume ? head+8'd1 : head;

    // A packed PUSH is already complete while zero-argument commands
    // ahead of it expand. Stop at a command still awaiting parameters.
    logic packed_push;
    always_comb begin
        packed_push = 0;
        for (int i=3; i>=0; i--)
            packed_push = packet[8*i+:8] == 'h11 ||
                          (words(packet[8*i+:8]) == 0 && packed_push);
    end
    // In-order consumption means only the newest PUSH/POP slot matters.
    // Its address cannot be reused until consumed, even in a full FIFO.
    // An insertion takes priority over removal on the same enabled edge.
    logic [7:0] last_stack;
    logic queued_stack;
    assign stack_pending = packed_push || queued_stack;
    always_ff @(posedge clk) begin
        if (reset) queued_stack <= 0;
        else if (ce) begin
            if (push && (next_word[39:32] == 'h11 || next_word[39:32] == 'h12)) begin
                queued_stack <= 1;
                last_stack <= tail;
            end else if (consume && head == last_stack) queued_stack <= 0;
        end
    end

    // A processor can poll GXSTAT immediately after issuing a test,
    // before its parameters have reached the head of the queue.
    logic [8:0] tests;
    logic partial_test;
    wire insert_test = push && next_word[39:32] >= 'h70 && next_word[39:32] <= 'h72;
    wire remove_test = consume && opcode >= 'h70 && opcode <= 'h72;
    assign test_pending = partial_test || tests != 0;
    always_ff @(posedge clk) begin
        if (reset) begin
            tests <= 0;
            partial_test <= 0;
        end else if (ce) begin
            if (insert_test && !remove_test) tests <= tests + 1'b1;
            if (remove_test && !insert_test) tests <= tests - 1'b1;
            if (remove_test) partial_test <= !last;
        end
    end

    assign ready = !auto_word && !count[8];
    assign expanding = auto_word;
    assign {opcode,param} = bypass ? bypass_q : read_q;
    assign last = {1'b0,arg}+6'd1 >= words(opcode);

    // Keep the RAM read independent of the bypass mux. Forward a
    // push into an empty queue or concurrent replacement of its last
    // entry regardless of the memory's read-during-write behaviour.
    always_ff @(posedge clk) begin
        if (ce && !reset) begin
            if (push) fifo[tail] <= next_word;
            read_q <= fifo[read_addr];
            bypass <= push && read_addr == tail;
            if (push) bypass_q <= next_word;
        end
    end

    always_ff @(posedge clk) begin
        if (reset) begin
            head <= 0;
            tail <= 0;
            packet <= 0;
            count <= 0;
            pos <= 0;
            arg <= 0;
        end else if (ce) begin
            if (auto_word && !count[8]) packet <= packet >> 8;
            else if (issue && !direct) begin
                if (packet == 0) packet <= wdata;
                else if ({1'b0,pos}+6'd1 == length) begin
                    packet <= packet >> 8;
                    pos <= 0;
                end else pos <= pos + 1'b1;
            end
            if (push) tail <= tail + 1'b1;
            if (consume) begin
                head <= read_addr;
                arg <= last ? 5'd0 : arg + 1'b1;
            end
            if (push && !consume) count <= count + 1'b1;
            if (consume && !push) count <= count - 1'b1;
        end
    end
endmodule
