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
    input  logic [1:0] half_en,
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
                selected = (ID == 2 || ID == 3) && mst == 2 && addr[17] == ofs[0];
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

    logic [31:0] ram [0:(1<<(N-2))-1];
    logic [31:0] cpu_q, video_q;
    logic cpu_match;
    logic [11:0] tag;
    wire save = capture && control[5] && target == 4 && ID < 4 && dest[18:17] == 2'(ID);
    assign render = save ? dest[18:2] : target < 12 ? fetch[target] : '0;
    always_ff @(posedge clk) begin
        if (ce) begin
            cpu_match <= selected;
            if (selected) begin
                if (half_en[0]) ram[addr[N-1:2]][15:0] <= wdata[15:0];
                if (half_en[1]) ram[addr[N-1:2]][31:16] <= wdata[31:16];
                cpu_q <= ram[addr[N-1:2]];
            end
            if (save && !dest[1]) ram[render[N-1:2]][15:0] <= sample;
            if (save && dest[1]) ram[render[N-1:2]][31:16] <= sample;
            video_q <= ram[render[N-1:2]];
            for (int j = 0; j < 12; j++)
                tag[j] <= control[5] && target == 4'(j) &&
                          ({1'b0, render[18:14]} & DECODE) == base;
        end
    end
    assign rdata = cpu_match ? cpu_q : '0;
    for (genvar j = 0; j < 12; j++) begin : g_output
        assign result[j] = tag[j] ? video_q : '0;
    end
endmodule
