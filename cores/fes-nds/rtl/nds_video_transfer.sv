// SPDX-License-Identifier: GPL-3.0-or-later
// Each GX list entry occupies two 32-byte beats in Bank B. Transactions
// and completions use the free-running clock, independent of guest CE.
module nds_video_transfer (
    input  logic clk, reset, flush, front,
    input  logic store_pending, store,
    input  logic [10:0] store_index,
    input  logic [379:0] store_data,
    output logic store_ready,
    input  logic load_valid,
    input  logic [10:0] load_index,
    output logic load_ready,
    output logic [379:0] load_data,
    output logic gx_valid, gx_write,
    output logic [12:0] gx_addr,
    output logic [255:0] gx_wdata,
    input  logic gx_ready,
    input  logic [255:0] gx_rdata
);
    logic active, writing, upper, stale;
    logic [11:0] entry;
    logic [379:0] packet;
    assign gx_valid = active && !reset;
    assign gx_write = active && writing;
    assign gx_addr = {entry,upper};
    assign gx_wdata = !gx_write ? 256'd0 :
                      upper ? {132'd0,packet[379:256]} : packet[255:0];

    // Every read returns to idle. Reserve that slot for a pending GX
    // store or swap until the next guest enable, even under continuous
    // reads. A held load gets first turn after a completed store.
    assign store_ready = !reset && !active;
    wire take_store = store_ready && store;
    wire last_write = gx_write && upper && gx_ready;
    wire take_load = load_valid && !flush &&
                     (last_write || (!active && !store_pending && !store));
    assign load_ready = load_valid && gx_valid && !writing && upper &&
                        gx_ready && !stale && !flush;
    assign load_data = {gx_rdata[123:0],packet[255:0]};

    // Share the store register with the low read beat. Nothing observes
    // this sample until the first response has advanced us to upper.
    always_ff @(posedge clk) begin
        if (take_store) packet <= store_data;
        else if (active && !writing && !upper) packet[255:0] <= gx_rdata;
    end
    always_ff @(posedge clk) begin
        if (reset) begin
            active <= 0;
            writing <= 0;
            upper <= 0;
            stale <= 0;
        end else if (take_store || take_load) begin
            active <= 1;
            writing <= take_store;
            entry <= take_store ? {!front,store_index} : {front,load_index};
            upper <= 0;
            stale <= 0;
        end else if (active) begin
            // A flush cannot withdraw a presented beat. Drain the old
            // read without issuing its other half. Writes always finish
            // both halves in the bank sampled at store acceptance.
            if (flush && !writing) stale <= 1;
            if (gx_ready) begin
                if (upper || (!writing && (flush || stale))) active <= 0;
                else upper <= 1;
            end
        end
    end
endmodule
