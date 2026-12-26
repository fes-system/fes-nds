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
    wire [13:0] index = dtcm ? {2'b10,addr[13:2]} : {1'b0,addr[14:2]};
    logic pending;
    assign hit = !reset && valid && (dtcm || itcm);
    assign ready = hit && (write || pending);
    wire issue = ce && hit && !pending;

    // Three 10-bit lanes and a two-bit tail allow full-word M20K writes
    // without dedicating a physical byte enable to each guest byte.
    (* ramstyle = "M20K, no_rw_check" *) logic [29:0] body [0:12287];
    (* ramstyle = "M20K, no_rw_check" *) logic [1:0] tail [0:12287];
    logic [29:0] body_q;
    logic [1:0] tail_q;
    logic commit = 0;
    logic [13:0] dest;
    logic [3:0] mask;
    logic [31:0] data, merged, forwarded;
    logic collision;

    // A read or a second partial store at the committing address must
    // consume the previously merged word, regardless of RAM collision mode.
    assign rdata = collision ? forwarded : {tail_q,body_q};
    for (genvar n = 0; n < 4; n++) begin : g_byte
        assign merged[n*8+:8] = mask[n] ? data[n*8+:8] : rdata[n*8+:8];
    end

    always_ff @(posedge clk) begin
        if (reset) pending <= 0;
        else if (ce) pending <= hit && !ready;
        if (issue) begin
            body_q <= body[index];
            tail_q <= tail[index];
            collision <= commit && index == dest;
            forwarded <= merged;
            dest <= index;
            data <= wdata;
            mask <= wstrb;
        end
        // The CPU has already completed this store. Pausing, remapping
        // the region or resetting the guest must not cancel the write.
        commit <= issue && write;
        if (commit) begin
            body[dest] <= merged[29:0];
            tail[dest] <= merged[31:30];
        end
    end
endmodule
