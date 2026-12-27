// SPDX-License-Identifier: GPL-3.0-or-later
// Private ARM9 memories. Neither a shared-memory wait nor a DMA grant
// blocks this port. Loads take one synchronous RAM cycle before ready.
module nds_tcm (
    input logic clk, reset, ce, valid, fetch,
    input logic [31:0] addr, wdata,
    input logic [3:0] wstrb,
    input logic dtcm_enable, itcm_enable, dtcm_load, itcm_load,
    input logic [31:0] cp15_dtcm, cp15_itcm,
    output logic hit, ready,
    output logic [31:0] rdata
);
    function automatic logic inside_tcm(input logic [31:0] a, cfg);
        logic [31:0] region_mask;
        region_mask = 32'hfffffe00 << cfg[5:1];
        inside_tcm = ((a ^ (cfg & 32'hfffff000)) & region_mask) == 0;
    endfunction

    wire write = |wstrb;
    wire dtcm = !fetch && dtcm_enable && (!dtcm_load || write) && inside_tcm(addr, cp15_dtcm);
    wire itcm = itcm_enable && (!itcm_load || write) && inside_tcm(addr, cp15_itcm);
    // Only one ARM9 access can win. Map the two physical memories into
    // disjoint ranges of one port, after CP15 mapping and mirroring.
    // ARM946E-S TRM 2.3.12. ITCM has priority on overlap. In ITCM
    // load mode its reads miss, allowing data reads to reach DTCM.
    wire [13:0] index = itcm ? {1'b0,addr[14:2]} : {2'b10,addr[13:2]};
    logic pending;
    assign hit = !reset && valid && (dtcm || itcm);
    assign ready = hit && (write || pending);
    wire issue = ce && hit && !pending;

    // Pack the upper two bits of each 16 KiB region at the same offset
    // into a single row. A 12288 x 2 memory occupied six M20Ks.
    (* ramstyle = "M20K, no_rw_check" *) logic [29:0] body [0:12287];
    (* ramstyle = "M20K, no_rw_check" *) logic [5:0] tails [0:4095];
    logic [29:0] body_q, forwarded;
    logic [5:0] tails_q, forwarded_tails;
    logic commit = 0;
    logic [13:0] dest;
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
        if (reset) pending <= 0;
        else if (ce) pending <= hit && !ready;
        if (issue) begin
            body_q <= body[index];
            tails_q <= tails[index[11:0]];
            collision <= commit && index == dest;
            row_collision <= commit && index[11:0] == dest[11:0];
            forwarded <= merged[29:0];
            forwarded_tails <= next_tails;
            dest <= index;
            data <= wdata;
            mask <= wstrb;
        end
        // The CPU has already completed this store. Pausing, remapping
        // the region or resetting the guest must not cancel the write.
        commit <= issue && write;
        if (commit) begin
            body[dest] <= merged[29:0];
            tails[dest[11:0]] <= next_tails;
        end
    end
endmodule
