// SPDX-License-Identifier: GPL-3.0-or-later
// Queue i belongs to sender i and receiver 1-i.
// See GBATEK, "DS Inter Process Communication (IPC)".
module nds_ipc (
    input  logic clk, reset, ce,
    input  logic [1:0] sync_write, send_word, read_word,
    input  logic [1:0][1:0] control_write,
    input  logic [1:0][31:0] wdata,
    output logic [1:0][15:0] sync_value, control,
    output logic [1:0][31:0] receive,
    output logic [1:0][2:0] events
);
    logic [1:0][3:0] sync_out;
    logic [1:0] sync_enable, enabled, tx_ie, rx_ie, error_flag;
    logic [1:0] empty, full, next_empty, overflow, underflow;

    for (genvar i = 0; i < 2; i++) begin : endpoint
        localparam int PEER = 1-i;
        (* ramstyle = "MLAB" *) logic [31:0] words [0:15];
        logic [31:0] last_word;
        logic [3:0] head, tail;
        logic [4:0] count, next_count;

        assign empty[i] = count == 0;
        assign full[i] = count == 16;
        assign receive[PEER] = empty[i] ? last_word : words[head];
        wire clear_queue = control_write[i][0] && wdata[i][3];
        wire send = send_word[i] && enabled[i];
        wire take = read_word[PEER] && enabled[PEER];
        wire push = send && !full[i];
        wire pop = take && !empty[i];
        assign overflow[i] = send && full[i];
        assign underflow[PEER] = take && empty[i];

        // Simultaneous accesses see the old queue. No bypass or full-queue
        // replacement. A flush also resets the receiver's empty-read value.
        always_comb begin
            next_count = count;
            if (clear_queue) next_count = 0;
            else if (push && !pop) next_count = count + 1'b1;
            else if (pop && !push) next_count = count - 1'b1;
        end
        assign next_empty[i] = next_count == 0;

        always_ff @(posedge clk) begin
            if (reset || (ce && clear_queue)) begin
                count <= 0;
                head <= 0;
                tail <= 0;
                last_word <= 0;
            end else if (ce) begin
                count <= next_count;
                if (push) begin
                    words[tail] <= wdata[i];
                    tail <= tail + 1'b1;
                end
                if (pop) begin
                    last_word <= words[head];
                    head <= head + 1'b1;
                end
            end
        end

        assign sync_value[i] = {1'b0, sync_enable[i], 2'b0, sync_out[i], 4'b0, sync_out[PEER]};
        assign control[i] = {enabled[i], error_flag[i], 3'b0, rx_ie[i], full[PEER], empty[PEER],
                             5'b0, tx_ie[i], full[i], empty[i]};
        wire tx_next = control_write[i][0] ? wdata[i][2]  : tx_ie[i];
        wire rx_next = control_write[i][1] ? wdata[i][10] : rx_ie[i];

        // IF[18:16]. Enabling an already true FIFO condition is also an edge.
        assign events[i][0] = sync_write[PEER] && wdata[PEER][13] && sync_enable[i];
        assign events[i][1] = (tx_next && next_empty[i]) && !(tx_ie[i] && empty[i]);
        assign events[i][2] = (rx_next && !next_empty[PEER]) && !(rx_ie[i] && !empty[PEER]);

        always_ff @(posedge clk) begin
            if (reset) begin
                sync_out[i] <= 0;
                sync_enable[i] <= 0;
                enabled[i] <= 0;
                tx_ie[i] <= 0;
                rx_ie[i] <= 0;
                error_flag[i] <= 0;
            end else if (ce) begin
                if (sync_write[i]) begin
                    sync_out[i] <= wdata[i][11:8];
                    sync_enable[i] <= wdata[i][14];
                end
                if (control_write[i][1]) enabled[i] <= wdata[i][15];
                tx_ie[i] <= tx_next;
                rx_ie[i] <= rx_next;
                if (overflow[i] || underflow[i]) error_flag[i] <= 1;
                else if (control_write[i][1] && wdata[i][14]) error_flag[i] <= 0;
            end
        end
    end
endmodule
