// SPDX-License-Identifier: GPL-3.0-or-later
// Private ARM9 memories. Neither a shared-memory wait nor a DMA grant
// blocks this port. Use idle execute ticks for sequential ITCM reads.
module nds_tcm (
    input logic clk, reset, ce, valid, fetch, thumb_low,
    input logic [31:0] addr, wdata,
    input logic [3:0] wstrb,
    input logic dtcm_enable, itcm_enable, dtcm_load, itcm_load,
    input logic [31:0] cp15_dtcm, cp15_itcm,
    output logic hit, ready, write_hit,
    output logic [31:0] rdata
);
    function automatic logic inside_tcm(input logic [31:0] a, cfg);
        logic [31:0] region_mask;
        region_mask = 32'hfffffe00 << cfg[5:1];
        inside_tcm = ((a ^ (cfg & 32'hfffff000)) & region_mask) == 0;
    endfunction

    wire write = |wstrb;
    wire data_range = !fetch && dtcm_enable && inside_tcm(addr, cp15_dtcm);
    wire code_range = itcm_enable && inside_tcm(addr, cp15_itcm);
    wire dtcm = data_range && (!dtcm_load || write);
    wire itcm = code_range && (!itcm_load || write);
    // Load mode bypasses reads only. During a swap read the arbiter
    // also needs to know where the matching store will go.
    assign write_hit = !reset && valid && (data_range || code_range);
    // Only one ARM9 access can win. Map the two physical memories into
    // disjoint ranges of one port, after CP15 mapping and mirroring.
    // ARM946E-S TRM 2.3.12. ITCM has priority on overlap. In ITCM
    // load mode its reads miss, allowing data reads to reach DTCM.
    logic [13:0] dest;
    logic pending, fetched, prefetched;
    // The enabled tick after an ITCM fetch normally executes the
    // instruction. Use its free read port for the next physical word,
    // or the same word for a Thumb instruction in the low half.
    wire prefetch = fetched && !valid && !reset;
    wire [12:0] next_word = dest[12:0] + {12'd0,!thumb_low};
    wire [13:0] target = itcm ? {1'b0,addr[14:2]} : {2'b10,addr[13:2]};
    wire [13:0] index = valid ? target : {1'b0,next_word};
    // A redirect or a CP15 write may have changed the request. Only
    // a live ITCM fetch of the sampled word can use the early result.
    wire early = prefetched && fetch && dest[12:0] == addr[14:2];
    assign hit = !reset && valid && (dtcm || itcm);
    assign ready = hit && (write || pending || early);
    wire issue = ce && (prefetch || (hit && (write || !(pending || early))));

    // Pack the upper two bits of each 16 KiB region at the same offset
    // into a single row. A 12288 x 2 memory occupied six M20Ks.
    (* ramstyle = "M20K, no_rw_check" *) logic [29:0] body [0:12287];
    (* ramstyle = "M20K, no_rw_check" *) logic [5:0] tails [0:4095];
    logic [29:0] body_q, forwarded;
    logic [5:0] tails_q, forwarded_tails;
    logic commit = 0;
    logic [3:0] mask;
    logic [31:0] data, merged;
    logic collision, row_collision;

    // Forward a whole tail row even if the next access belongs to
    // another region. It must preserve the two bits just written.
    wire [5:0] old_tails = row_collision ? forwarded_tails : tails_q;
    wire [1:0] upper = old_tails[{dest[13:12],1'b0}+:2];
    assign rdata = {upper,collision ? forwarded : body_q};
    for (genvar n = 0; n < 4; n++) begin : g_byte
        assign merged[n*8+:8] = mask[n] ? data[n*8+:8] : rdata[n*8+:8];
    end
    wire [5:0] next_tails;
    for (genvar n = 0; n < 3; n++) begin : g_tail
        assign next_tails[2*n+:2] = dest[13:12] == n ? merged[31:30] : old_tails[2*n+:2];
    end

    always_ff @(posedge clk) begin
        if (reset) begin
            pending <= 0;
            fetched <= 0;
            prefetched <= 0;
        end else if (ce) begin
            pending <= hit && !ready;
            fetched <= fetch && ready && !write;
            // MUL_WB and external data waits leave the RAM outputs intact.
            // Any fetch (even a remap miss) or local access ends their reuse.
            if (prefetch || hit || (valid && fetch)) prefetched <= prefetch;
        end
        if (issue) begin
            body_q <= body[index];
            tails_q <= tails[index[11:0]];
            // A prefetch follows a read. Only a demand access can
            // immediately follow a store and need forwarding.
            collision <= commit && valid && target == dest;
            row_collision <= commit && valid && target[11:0] == dest[11:0];
            forwarded <= merged[29:0];
            forwarded_tails <= next_tails;
            dest <= index;
            data <= wdata;
            mask <= wstrb;
        end
        // The CPU has already completed this store. Pausing, remapping
        // the region or resetting the guest must not cancel the write.
        commit <= issue && valid && write;
        if (commit) begin
            body[dest] <= merged[29:0];
            tails[dest[11:0]] <= next_tails;
        end
    end
endmodule
