// SPDX-License-Identifier: GPL-3.0-or-later
// Translate the DS views to compact byte offsets in the backing store.
// See GBATEK "DS Memory Maps" and "DS Memory Control - WRAM".
module nds_memory #(parameter bit ARM7 = 0) (
    input logic [31:0] addr,
    input logic [1:0] wramcnt,
    output logic mapped, readonly,
    output logic [22:0] offset
);
    always_comb begin
        mapped = 1;
        readonly = 0;
        offset = 0;
        if (addr[31:24] == 8'h02)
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
