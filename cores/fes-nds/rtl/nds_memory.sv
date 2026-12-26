// SPDX-License-Identifier: GPL-3.0-or-later
// Translate the DS views to compact byte offsets in the backing store.
// See GBATEK "DS Memory Maps" and "DS Memory Control - WRAM".
module nds_memory #(parameter bit ARM7 = 0) (
    input logic [31:0] addr,
    input logic fetch, dma,
    input logic [1:0] wramcnt,
    input logic dtcm_enable, itcm_enable,
    input logic [31:0] cp15_dtcm, cp15_itcm,
    output logic mapped, readonly,
    output logic [22:0] offset
);
    // Each TCM wraps inside its configured virtual region. Instruction
    // fetches never use DTCM and DMA cannot see either local memory.
    function automatic logic inside_tcm(input logic [31:0] a, cfg);
        logic [31:0] region_mask;
        region_mask = 32'hfffffe00 << cfg[5:1];
        inside_tcm = ((a ^ (cfg & 32'hfffff000)) & region_mask) == 0;
    endfunction

    always_comb begin
        mapped = 1;
        readonly = 0;
        offset = 0;
        if (!ARM7 && !dma && !fetch && dtcm_enable && inside_tcm(addr, cp15_dtcm))
            offset = 23'h420000 | {9'b0,addr[13:0]};
        else if (!ARM7 && !dma && itcm_enable && inside_tcm(addr, cp15_itcm))
            offset = 23'h418000 | {8'b0,addr[14:0]};
        else if (addr[31:24] == 8'h02)
            offset = {1'b0,addr[21:0]};
        else if (addr[31:24] == 8'h03) begin
            if (ARM7 && (addr[23] || wramcnt == 0))
                offset = 23'h400000 | {7'b0,addr[15:0]};
            else if (!ARM7 && wramcnt == 3) mapped = 0;
            else begin
                offset = 23'h410000 | {8'b0,addr[14:0]};
                if (wramcnt == 1 || wramcnt == 2) offset[14] = wramcnt[0] ^ ARM7;
            end
        end else if (ARM7 && addr < 32'h4000) begin
            offset = 23'h430000 | {9'b0,addr[13:0]};
            readonly = 1;
        end else if (!ARM7 && addr[31:12] == 20'hffff0) begin
            offset = 23'h434000 | {11'b0,addr[11:0]};
            readonly = 1;
        end else mapped = 0;
    end
endmodule
