// SPDX-License-Identifier: GPL-3.0-or-later
// ARM7 SOUND registers and streaming playback. One ce is one DS system
// clock. Memory requests and responses are accepted on ce && mem_ready.
module nds_audio (
    input  logic clk, reset, ce,
    input  logic valid,
    input  logic [31:0] addr, wdata,
    input  logic [3:0] wstrb,
    output logic hit,
    output logic [31:0] rdata,
    output logic mem_valid,
    output logic [31:0] mem_addr,
    input  logic mem_ready,
    input  logic [31:0] mem_rdata,
    output logic sample_valid,
    output logic signed [15:0] left, right
);
    logic [15:0][31:0] control;
    logic [15:0][15:0] samples;
    logic [15:0][24:0] word_addr;
    logic [15:0] request, decoded;
    logic [15:0][27:0] adpcm_source;
    logic [22:0] adpcm_result;
    logic [9:0] cycle;
    logic [15:0] master;
    logic [9:0] bias;
    wire access = valid && !reset && addr[1:0] == 0;
    wire channel_access = access && addr[31:8] == 24'h040004;
    wire master_access = access && addr == 32'h0400_0500;
    wire bias_access = access && addr == 32'h0400_0504;
    wire [3:0] channel = addr[7:4];

    assign hit = channel_access || master_access || bias_access;
    always_comb begin
        rdata = 0;
        if (channel_access && addr[3:2] == 0) rdata = control[channel];
        if (master_access) rdata = {16'd0, master};
        if (bias_access) rdata = {22'd0, bias};
    end
    always_ff @(posedge clk) begin
        if (reset) begin
            master <= 0;
            bias <= 10'h200;
            cycle <= 0;
        end else if (ce) begin
            cycle <= cycle + 1'b1;
            if (master_access && wstrb[0]) master[7:0] <= wdata[7:0] & 8'h7f;
            if (master_access && wstrb[1]) master[15:8] <= wdata[15:8] & 8'hbf;
            if (bias_access && wstrb[0]) bias[7:0] <= wdata[7:0];
            if (bias_access && wstrb[1]) bias[9:8] <= wdata[9:8];
        end
    end

    // A rotating grant is held across memory wait states. If software
    // stops the requesting channel, drain and discard the outstanding word.
    logic [3:0] grant;
    logic discarded;
    wire stop = channel_access && channel == grant && addr[3:2] == 0 &&
                wstrb[3] && !wdata[31];
    always_ff @(posedge clk) begin
        if (reset) begin
            mem_valid <= 0;
            mem_addr <= 0;
            grant <= 0;
            discarded <= 0;
        end else if (ce) begin
            if (mem_valid) begin
                if (stop) discarded <= 1;
                if (mem_ready) begin
                    mem_valid <= 0;
                    grant <= grant + 1'b1;
                end
            end else if (request[grant] && !stop) begin
                mem_valid <= 1;
                mem_addr <= {5'd0, word_addr[grant], 2'd0};
                discarded <= 0;
            end else grant <= grant + 1'b1;
        end
    end

    for (genvar i = 0; i < 16; i++) begin : voice
        nds_audio_channel #(.NUMBER(i)) ch (
            .clk, .reset, .ce, .reg_id(addr[3:2]), .wdata,
            .wstrb(channel_access && channel == i ? wstrb : 4'd0),
            .control(control[i]), .request(request[i]), .word_addr(word_addr[i]),
            .accept(mem_valid && mem_ready && !discarded && grant == i),
            .word_data(mem_rdata), .adpcm_source(adpcm_source[i]),
            .decoded(decoded[i]), .adpcm_result, .sample(samples[i])
        );
    end

    nds_audio_adpcm decoder (
        .clk, .reset, .ce, .channel(cycle[3:0]), .source(adpcm_source[cycle[3:0]]),
        .decoded, .result(adpcm_result)
    );
    nds_audio_mixer mixer (
        .clk, .reset, .ce, .cycle, .samples,
        .volume(control[cycle[3:0]][6:0]), .divider(control[cycle[3:0]][9:8]),
        .pan(control[cycle[3:0]][22:16]), .master_volume(master[6:0]),
        .routing(master[13:8]), .master_enable(master[15]), .bias, .sample_valid, .left, .right
    );
endmodule
