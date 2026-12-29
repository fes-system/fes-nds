// SPDX-License-Identifier: GPL-3.0-or-later
// Translate the DS views to compact byte offsets in the backing store.
// See GBATEK "DS Memory Maps" and "DS Memory Control - WRAM".
module nds_memory #(parameter bit ARM7 = 0) (
    input logic [31:0] addr,
    input logic [1:0] wramcnt,
    input logic expanded,
    input logic [31:0] slots_a, range_a,
    output logic mapped, readonly,
    output logic [24:0] offset
);
    wire unused = &{1'b0, range_a[31:29], range_a[19:14], range_a[3:0]};
    always_comb begin
        mapped = 1;
        readonly = 0;
        offset = 0;
        if (addr[31:24] == 8'h02 || (expanded && (addr[31:24] == 8'h0c || addr[31:24] == 8'h0d))) begin
            offset = {3'b0,addr[21:0]};
            if (expanded && addr[23:22] != 0)
                offset = {1'b1,addr[23:0]};
        end else if (addr[31:24] == 8'h03) begin
            if (ARM7 && (addr[23] || wramcnt == 0))
                offset = 25'h400000 | {9'b0,addr[15:0]};
            else if (!ARM7 && wramcnt == 3) mapped = 0;
            else begin
                offset = 25'h410000 | {10'b0,addr[14:0]};
                if (wramcnt == 1 || wramcnt == 2) offset[14] = wramcnt[0] ^ ARM7;
            end
            if ({1'b0,addr[23:16]} >= {1'b0,range_a[11:4]} &&
                {1'b0,addr[23:16]} < range_a[28:20]) begin
                mapped = 0;
                for (int n=3; n>=0; n--) begin
                    if (slots_a[n*8+7] && slots_a[n*8] == ARM7 &&
                        slots_a[n*8+2+:2] == (addr[17:16] & {range_a[13:12]==3,range_a[13]})) begin
                        mapped = 1;
                        offset = {7'h11,2'(n),addr[15:0]};
                    end
                end
            end
        end else if (ARM7 && addr < 32'h4000) begin
            offset = 25'h430000 | {11'b0,addr[13:0]};
            readonly = 1;
        end else if (!ARM7 && addr[31:12] == 20'hffff0) begin
            offset = 25'h434000 | {13'b0,addr[11:0]};
            readonly = 1;
        end else mapped = 0;
    end
endmodule
