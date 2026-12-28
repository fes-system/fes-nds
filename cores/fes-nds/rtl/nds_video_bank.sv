// SPDX-License-Identifier: GPL-3.0-or-later
// GBATEK, DS Memory Control - VRAM. One physical bank, one CPU port,
// one renderer port. Switching MST changes only the address decoder.
module nds_video_bank #(
    parameter int ID = 0  // A..I
) (
    input  logic clk, ce,
    input  logic [5:0] control,
    input  logic arm7, cpu_access,
    input  logic [23:2] addr,
    input  logic [31:0] wdata,
    input  logic [3:0] wstrb,
    output logic [31:0] rdata,
    input  logic [11:0][18:2] fetch,
    output logic [11:0][31:0] result,
    input  logic capture, compressed,
    input  logic [18:1] dest,
    input  logic [15:0] sample
);
    localparam int N = ID < 4 ? 17 : ID == 4 ? 16 : ID == 7 ? 15 : 14;
    // LCDC slots in units of 16 KiB.
    localparam logic [5:0] SLOT = 6'(ID < 4 ? ID*8 : ID == 4 ? 32 :
                                       ID < 8 ? ID+31 : 40);
    localparam logic [5:0] DECODE = 6'h3f << (N-14);
    logic [2:0] mst;
    logic [1:0] ofs;
    logic [5:0] base;
    logic [3:0] target;
    logic [18:2] render;
    logic selected;
    localparam bit ARM7_RAM = ID == 2 || ID == 3;

    assign mst = control[2:0];
    assign ofs = control[4:3];

    // Target 0..3 corresponds to the four CPU-visible 2 MiB windows.
    // 4 is LCDC, 5..8 are the renderer's extended palette buses.
    // 9..11 serve GX texture, block descriptors and texture palettes.
    // With compressed data, slot 1 is dedicated to descriptors.
    always_comb begin
        target = 15;
        base = 0;
        case (mst)
            0: begin target = 4; base = SLOT; end
            1: begin
                target = ID >= 7 ? 1 : 0;
                if (ID < 4) base = {1'b0, ofs, 3'b000};
                if (ID == 5 || ID == 6) base = {3'b0, ofs[1], 1'b0, ofs[0]};
                if (ID == 8) base = 2;
            end
            2: begin
                if (ID < 2) begin target = 2; base = {2'b0, ofs[0], 3'b0}; end
                if (ID == 4) target = 2;
                if (ID == 5 || ID == 6) begin
                    target = 2;
                    base = {3'b0, ofs[1], 1'b0, ofs[0]};
                end
                if (ID == 7) target = 6;
                if (ID == 8) target = 3;
            end
            3: begin
                if (ID < 4) begin
                    target = compressed && ofs == 1 ? 10 : 9;
                    base = {1'b0,ofs,3'd0};
                end else if (ID <= 6) begin
                    target = 11;
                    if (ID != 4) base = {3'd0,ofs[1],1'b0,ofs[0]};
                end else if (ID == 8) target = 8;
            end
            4: begin
                if (ID == 2) target = 1;
                if (ID == 3) target = 3;
                if (ID >= 4 && ID <= 6) begin
                    target = 5;
                    if (ID != 4) base[0] = ofs[0];
                end
            end
            5: if (ID == 5 || ID == 6) target = 7;
            default: ;
        endcase
        selected = 0;
        if (cpu_access && control[5]) begin
            if (arm7)
                selected = ARM7_RAM && mst == 2 && addr[17] == ofs[0];
            else case (target)
                0: selected = addr[23:21] == 0 && ({1'b0, addr[18:14]} & DECODE) == base;
                1: selected = addr[23:21] == 1 && ({3'b0, addr[16:14]} & DECODE) == base;
                2: selected = addr[23:21] == 2 && ({2'b0, addr[17:14]} & DECODE) == base;
                3: selected = addr[23:21] == 3;
                4: selected = addr[23:20] == 8 && (addr[19:14] & DECODE) == base;
                default: ;
            endcase
        end
    end

    logic cpu_match;
    logic [11:0] tag;
    wire save = capture && control[5] && target == 4 && ID < 4 && dest[18:17] == 2'(ID);
    assign render = save ? dest[18:2] : target < 12 ? fetch[target] : '0;

    // nds_machine issues bus enables at most every second clock. Both
    // ports read on ce. Commit the merged words on the following clock
    // even if the guest is paused, or the bank remapped in the meantime.
    logic pending = 0;
    logic [N-1:2] cpu_addr, video_addr;
    // Only C and D mapped as ARM7 work RAM accept byte stores.
    // ARM9 writes still require a complete halfword on each lane.
    wire [3:0] byte_en = ARM7_RAM && arm7 ? wstrb :
        {{2{&wstrb[3:2]}}, {2{&wstrb[1:0]}}};
    logic [3:0] lanes;
    logic [31:0] data;
    logic [15:0] pixel;
    logic save_q, upper;
    always_ff @(posedge clk) begin
        pending <= ce;
        if (ce) begin
            cpu_match <= selected;
            cpu_addr <= addr[N-1:2];
            video_addr <= render[N-1:2];
            lanes <= selected ? byte_en : 0;
            data <= wdata;
            pixel <= sample;
            save_q <= save;
            upper <= dest[1];
            for (int j = 0; j < 12; j++)
                tag[j] <= control[5] && target == 4'(j) &&
                          ({1'b0, render[18:14]} & DECODE) == base;
        end
    end

    // Three 2048x10 M20K lanes store the low 15 bits of each halfword.
    // Four adjacent words share one byte containing their high bits.
    // For a 128 KiB bank this takes 48 + 4 blocks instead of 64.
    logic [37:0] cpu_q, video_q, cpu_next, video_next;
    wire same_row = cpu_addr[N-1:4] == video_addr[N-1:4];
    wire same_word = cpu_addr == video_addr;
    for (genvar h=0; h<2; h++) begin : g_half
        // A collision is merged into the CPU write. Capture wins on
        // the overlapping half only. The other half can still change.
        wire take_pixel = save_q && upper == h;
        wire [14:0] merged_data = {
            lanes[2*h+1] ? data[16*h+8+:7] : cpu_q[15*h+8+:7],
            lanes[2*h]   ? data[16*h+:8]   : cpu_q[15*h+:8]
        };
        assign cpu_next[15*h+:15] = take_pixel && same_word ? pixel[14:0] : merged_data;
        assign video_next[15*h+:15] = take_pixel ? pixel[14:0] : video_q[15*h+:15];
        for (genvar k=0; k<4; k++) begin : g_slot
            localparam int BIT = 30 + 2*k + h;
            wire put = take_pixel && video_addr[3:2] == k;
            assign cpu_next[BIT] = put && same_row ? pixel[15] :
                lanes[2*h+1] && cpu_addr[3:2] == k ? data[16*h+15] : cpu_q[BIT];
            assign video_next[BIT] = put ? pixel[15] : video_q[BIT];
        end
    end

    // Each physical RAM sees two independent ports. Never request a
    // simultaneous write to one entry. Discard both read outputs on a
    // write cycle, so no RAM read-during-write mode is required.
    for (genvar i=0; i<4; i++) begin : g_lane
        localparam int LO = i == 3 ? 4 : 2;
        localparam int WIDTH = i == 3 ? 8 : 10;
        wire [N-1:LO] a = ce ? addr[N-1:LO] : cpu_addr[N-1:LO];
        wire [N-1:LO] b = ce ? render[N-1:LO] : video_addr[N-1:LO];
        wire merged = |lanes && (i == 3 ? same_row : same_word);
        nds_video_bank_ram #(.WIDTH(WIDTH), .DEPTH_LOG(N-LO)) storage (
            .clk, .addr_a(a), .addr_b(b),
            .write_a(pending && |lanes), .write_b(pending && save_q && !merged),
            .data_a(cpu_next[10*i+:WIDTH]), .data_b(video_next[10*i+:WIDTH]),
            .q_a(cpu_q[10*i+:WIDTH]), .q_b(video_q[10*i+:WIDTH])
        );
    end

    function automatic [31:0] unpack(input logic [37:0] q, input logic [1:0] slot);
        logic [3:0][1:0] msb;
        msb = q[37:30];
        unpack = {msb[slot][1],q[29:15],msb[slot][0],q[14:0]};
    endfunction
    wire [31:0] cpu_word = unpack(cpu_q,cpu_addr[3:2]);
    wire [31:0] video_word = unpack(video_q,video_addr[3:2]);
    logic [31:0] cpu_hold, video_hold;
    always_ff @(posedge clk) begin
        if (pending) begin
            cpu_hold <= cpu_word;
            video_hold <= video_word;
        end
    end
    assign rdata = cpu_match ? (pending ? cpu_word : cpu_hold) : '0;
    for (genvar j = 0; j < 12; j++) begin : g_output
        assign result[j] = tag[j] ? (pending ? video_word : video_hold) : '0;
    end
endmodule
