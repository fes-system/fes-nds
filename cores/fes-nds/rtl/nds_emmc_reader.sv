// SPDX-License-Identifier: GPL-3.0-or-later
// DSi ARM7 SD/MMC programmed single-block read (byte-addressed eMMC).
module nds_emmc_reader (
    input logic clk, reset, ce, valid,
    input logic [8:2] regnum,
    input logic [31:0] wdata, media_data,
    input logic [3:0] lanes,
    input logic media_ready,
    output logic media_valid, stall,
    output logic [31:0] media_addr, rdata
);
    logic [31:0] argument, address, status;
    logic [9:0] remaining, block_len;
    logic selected;
    wire cmd = regnum == 0;
    wire fifo16 = regnum == 7'h0c;
    wire fifo32 = regnum == 7'h43;
    wire [9:0] stride = fifo32 ? 10'd4 : 10'd2;
    assign media_valid = valid && !(|lanes) && remaining >= stride && (fifo16 || fifo32);
    assign stall = media_valid && !media_ready;
    assign media_addr = {address[31:2],2'b00};
    always_comb begin
        rdata = 0;
        case (regnum)
            0: rdata[16] = selected;
            1: rdata = argument;
            7: rdata = status | 32'h00800000;
            9: rdata[25:16] = block_len;
            7'h0c: rdata[15:0] = address[1] ? media_data[31:16] : media_data[15:0];
            7'h43: rdata = media_data;
            default: ;
        endcase
    end
    always_ff @(posedge clk) begin
        if (reset) begin
            selected <= 0;
            argument <= 0;
            address <= 0;
            remaining <= 0;
            status <= 0;
            block_len <= 0;
        end else if (ce && valid && !stall) begin
            for (int n=0; n<4; n++) begin
                if (lanes[n] && regnum == 1) argument[8*n+:8] <= wdata[8*n+:8];
                if (lanes[n] && regnum == 7) status[8*n+:8] <= status[8*n+:8] & wdata[8*n+:8];
            end
            if (cmd && lanes[2]) selected <= wdata[16];
            if (regnum == 9 && lanes[2]) block_len[7:0] <= wdata[23:16];
            if (regnum == 9 && lanes[3]) block_len[9:8] <= wdata[25:24];
            if (cmd && lanes[0]) begin
                if (selected && wdata[5:0] == 17 && block_len == 512 && argument[8:0] == 0) begin
                    remaining <= 512;
                    address <= argument;
                    status <= 32'h01000001;
                end else begin
                    remaining <= 0;
                    status <= 32'h00400000; // command timeout
                end
            end else if (media_valid) begin
                remaining <= remaining - stride;
                address <= address + {22'd0,stride};
                if (remaining == stride) status <= (status & ~32'h01000000) | 4;
            end
        end
    end
endmodule
