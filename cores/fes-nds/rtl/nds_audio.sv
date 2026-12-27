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
    output logic [3:0] mem_wstrb,
    output logic [31:0] mem_wdata,
    input  logic mem_ready,
    input  logic [31:0] mem_rdata,
    output logic sample_valid,
    output logic signed [15:0] left, right
);
    logic [15:0][31:0] control;
    logic [15:0][15:0] samples;
    logic [17:0][24:0] word_addr;
    logic [17:0] request;
    logic [15:0] decoded;
    logic [1:0][7:0] capture_control;
    logic [1:0][24:0] destination;
    logic [1:0][31:0] captured;
    logic [1:0][16:0] mixed, direct;
    logic [1:0] addition;
    logic [15:0][27:0] adpcm_source;
    logic [22:0] adpcm_result;
    logic [9:0] cycle;
    logic [15:0] master;
    logic [9:0] bias;
    wire access = valid && !reset && addr[1:0] == 0;
    wire channel_access = access && addr[31:8] == 24'h040004;
    wire master_access = access && addr == 32'h0400_0500;
    wire bias_access = access && addr == 32'h0400_0504;
    wire capture_access = access && addr == 32'h0400_0508;
    wire buffer_access = access && addr[31:4] == 28'h0400051;
    wire [3:0] channel = addr[7:4];

    assign hit = channel_access || master_access || bias_access || capture_access || buffer_access;
    always_comb begin
        rdata = 0;
        if (channel_access && addr[3:2] == 0) rdata = control[channel];
        if (master_access) rdata = {16'd0, master};
        if (bias_access) rdata = {22'd0, bias};
        if (capture_access) rdata = {16'd0, capture_control};
        if (buffer_access && !addr[2]) rdata = {5'd0, destination[addr[3]], 2'd0};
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

    // A rotating grant covers 16 readers and 2 writers. Stopping a channel
    // drains the transaction already on the bus without advancing a restart.
    logic [4:0] grant;
    logic discarded;
    // Visit one slot per idle pair. When only the odd member requests
    // data, go straight to it. Four PCM16 streams at TMR=fffc need each
    // round to finish within 16 bus enables, regardless of slot parity.
    wire [3:0] next_pair = grant[4] ? 4'd0 : grant[4:1] + 1'b1;
    wire [4:0] odd_slot = {grant[4:1], 1'b1};
    logic [8:0] odd_first;
    for (genvar n = 0; n < 9; n++) begin : pair_request
        assign odd_first[n] = request[2*n+1] && !request[2*n];
    end
    wire [4:0] next_grant = !grant[0] && request[odd_slot] ? odd_slot :
                            {next_pair, odd_first[next_pair]};
    wire stop = grant[4] ?
        (capture_access && (grant[0] ? wstrb[1] && !wdata[15] : wstrb[0] && !wdata[7])) :
        (channel_access && channel == grant[3:0] && addr[3:2] == 0 && wstrb[3] && !wdata[31]);
    wire accepted = mem_valid && mem_ready && !discarded && !stop;
    assign mem_wstrb = {4{mem_valid && grant[4]}};
    always_ff @(posedge clk) begin
        if (reset) begin
            mem_valid <= 0;
            mem_addr <= 0;
            mem_wdata <= 0;
            grant <= 0;
            discarded <= 0;
        end else if (ce) begin
            if (mem_valid) begin
                if (stop) discarded <= 1;
                if (mem_ready) begin
                    mem_valid <= 0;
                    grant <= next_grant;
                end
            end else if (request[grant] && !stop) begin
                mem_valid <= 1;
                mem_addr <= {5'd0, word_addr[grant], 2'd0};
                mem_wdata <= grant[4] ? captured[grant[0]] : 0;
                discarded <= 0;
            end else grant <= next_grant;
        end
    end

    for (genvar i = 0; i < 16; i++) begin : voice
        nds_audio_channel #(.NUMBER(i)) ch (
            .clk, .reset, .ce, .reg_id(addr[3:2]), .wdata,
            .wstrb(channel_access && channel == i ? wstrb : 4'd0),
            .control(control[i]), .request(request[i]), .word_addr(word_addr[i]),
            .accept(accepted && grant == i),
            .word_data(mem_rdata), .adpcm_source(adpcm_source[i]),
            .decoded(decoded[i]), .adpcm_result, .sample(samples[i])
        );
    end

    for (genvar i = 0; i < 2; i++) begin : capture
        wire buffer_selected = buffer_access && addr[3] == i;
        wire timer_selected = channel_access && channel == 2*i+1 && addr[3:2] == 2;
        assign addition[i] = capture_control[i][7] && capture_control[i][0];
        nds_audio_capture recorder (
            .clk, .reset, .ce, .wdata(wdata[26:0]), .control_data(wdata[8*i+:8]),
            .control_write(capture_access && wstrb[i]),
            .destination_write(buffer_selected && !addr[2] ? wstrb : 4'd0),
            .length_write(buffer_selected && addr[2] ? wstrb[1:0] : 2'd0),
            .period_write(timer_selected ? wstrb[1:0] : 2'd0),
            .control(capture_control[i]), .destination(destination[i]),
            .mixed(mixed[i]), .direct(direct[i]), .request(request[16+i]),
            .word_addr(word_addr[16+i]), .word_data(captured[i]),
            .accept(accepted && grant == 16+i)
        );
    end

    nds_audio_adpcm decoder (
        .clk, .reset, .ce, .voices(adpcm_source),
        .decoded, .result(adpcm_result)
    );
    // Visit each odd channel before its even partner for pre-pan addition.
    wire [3:0] source_id = cycle[3:0] ^ 4'd1;
    nds_audio_mixer mixer (
        .clk, .reset, .ce, .cycle, .samples, .source_id,
        .addition, .even_enabled({control[2][31], control[0][31]}), .mixed, .direct,
        .volume(control[source_id][6:0]), .divider(control[source_id][9:8]),
        .pan(control[source_id][22:16]), .master_volume(master[6:0]),
        .routing(master[13:8]), .master_enable(master[15]), .bias, .sample_valid, .left, .right
    );
endmodule
