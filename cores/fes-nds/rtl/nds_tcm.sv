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
    logic pending;
    logic [31:0] instructions [0:8191];
    logic [31:0] data [0:4095];
    logic [31:0] i_word, d_word;
    assign hit = !reset && valid && (dtcm || itcm);
    assign ready = hit && (write || pending);
    assign rdata = dtcm ? d_word : i_word;
    always_ff @(posedge clk) begin
        if (reset) pending <= 0;
        else if (ce) pending <= hit && !ready;
        if (ce && hit && !pending) begin
            if (dtcm) d_word <= data[addr[13:2]];
            else i_word <= instructions[addr[14:2]];
            for (int n = 0; n < 4; n++) begin
                if (wstrb[n]) begin
                    if (dtcm) data[addr[13:2]][8*n+:8] <= wdata[8*n+:8];
                    else instructions[addr[14:2]][8*n+:8] <= wdata[8*n+:8];
                end
            end
        end
    end
endmodule
