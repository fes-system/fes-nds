// SPDX-License-Identifier: GPL-3.0-or-later
// Translate the DS views to compact byte offsets in the backing store.
// See GBATEK "DS Memory Maps" and "DS Memory Control - WRAM".
module nds_memory #(parameter bit ARM7 = 0) (
    input logic [31:0] addr,
    input logic [1:0] wramcnt,
    input logic expanded,
    input logic [4:0][31:0] slot_map,
    input logic [2:0][31:0] bank_range,
    output logic mapped, readonly,
    output logic [24:0] offset
);
    // Keep the address-dependent part of a range test shallow: compare
    // three three-bit groups in parallel. The exclusive end has one
    // additional bit and may extend beyond the whole 16 MiB window.
    function automatic logic below(input logic [8:0] page, bound);
        logic [2:0] lt;
        logic [2:1] eq;
        for (int n=0; n<3; n++) begin
            lt[n] = page[3*n+:3] < bound[3*n+:3];
            if (n != 0) eq[n] = page[3*n+:3] == bound[3*n+:3];
        end
        return lt[2] || (eq[2] && lt[1]) || (eq[2] && eq[1] && lt[0]);
    endfunction
    wire [31:0] range_a = bank_range[0], slots_a = slot_map[0];
    wire unused_a = &{1'b0,range_a[31:29],range_a[19:14],range_a[3:0]};
    wire [1:0] bc_window, bc_hit;
    wire [1:0][24:0] bc_offset;
    for (genvar bank=0; bank<2; bank++) begin : bc
        wire [31:0] window = bank_range[bank+1];
        wire [63:0] slots = {slot_map[2+2*bank],slot_map[1+2*bank]};
        wire unused_bc = &{1'b0,window[31:29],window[18:14],window[2:0],(slots & 64'h6060606060606060)};
        wire [2:0] slot = addr[17:15] & (3'd7 >> (3'd3 - {1'b0,window[13:12]}));
        assign bc_window[bank] = !below(addr[23:15],window[11:3]) &&
                                 (window[28] || below(addr[23:15],window[27:19]));
        logic [7:0] hits;
        for (genvar n=0; n<8; n++) begin : match_slot
            assign hits[n] = slots[8*n+7] && slots[8*n+:2] == {1'b0,ARM7} && slots[8*n+2+:3] == slot;
        end
        assign bc_hit[bank] = |hits;
        logic [2:0] physical;
        always_comb begin
            physical = 0;
            for (int n=7; n>=0; n--) if (hits[n]) physical = 3'(n);
        end
        assign bc_offset[bank] = {7'(18+bank),physical,addr[14:0]};
    end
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
            for (int bank=1; bank>=0; bank--) begin
                if (bc_window[bank]) begin
                    mapped = bc_hit[bank];
                    offset = bc_offset[bank];
                end
            end
            if (!below({addr[23:16],1'b0},{range_a[11:4],1'b0}) &&
                (range_a[28] || below({addr[23:16],1'b0},{range_a[27:20],1'b0}))) begin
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
        // Every mapped page is naturally aligned and preserves its low
        // twelve address bits. Cache word selection need not wait for
        // bank-range comparison, even when a window contains an empty slot.
        offset[11:0] = addr[11:0];
    end
endmodule
