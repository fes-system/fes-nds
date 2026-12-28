// SPDX-License-Identifier: GPL-3.0-or-later
// GBATEK DS Cartridge I/O Ports. Direct-entry homebrew with a plain ROM
// image. ROM and EEPROM requests are accepted on ce && valid && ready.
module nds_card #(parameter int RTC_HZ = 33513982) (
    input  logic clk, reset, ce, sleep_tick,
    input  logic [1:0] valid,
    input  logic [1:0][31:0] addr, wdata,
    input  logic [1:0][3:0] wstrb,
    output logic [1:0] hit, dma_req,
    output logic [1:0][31:0] rdata, events,
    output logic rom_valid, wifi_power, speaker_power, rtc_pin_low,
    output logic [31:0] rom_addr,
    input  logic rom_ready,
    input  logic [31:0] rom_rdata,
    input  logic [7:0] rom_size_code,
    output logic save_valid, save_write, save_incomplete,
    input logic [2:0] save_kind,
    output logic [19:0] save_addr,
    output logic [7:0] save_wdata,
    input  logic save_ready,
    input  logic [7:0] save_rdata,
    input  logic [55:0] rtc_bcd
);
    localparam logic [31:0] AUX = 32'h040001a0, CTRL = 32'h040001a4,
        CMD0 = 32'h040001a8, CMD1 = 32'h040001ac, EXMEM = 32'h04000204,
        DATA = 32'h04100010, RTC = 32'h04000138;

    // EXMEM bits 0..6 belong to each CPU. ARM9 writes the shared bits.
    logic [1:0][6:0] timing;
    logic [15:7] shared;
    logic [1:0] power7;
    logic [5:0] wifi_wait;
    assign wifi_power = power7[1];
    assign speaker_power = power7[0];
    localparam logic [31:0] POWER = 32'h04000304;
    wire owner = shared[11];
    wire [31:0] a = addr[owner], data = wdata[owner];
    wire [3:0] be = wstrb[owner];
    wire [31:0] mask = {{8{be[3]}},{8{be[2]}},{8{be[1]}},{8{be[0]}}};
    wire request = valid[owner] && !reset;
    wire wr = request && |be;
    wire rtc_ce = ce || sleep_tick;
    wire rtc_write = ce && valid[1] && addr[1] == RTC && wstrb[1][0];
    logic [7:0] rtc_data;
    logic rtc_irq, rtc_irq_enabled;
    // The RTC shares the SIO SI pin. nds_io owns RCNT readback. Observe
    // the same ARM7 byte writes here to gate the falling-edge event.
    always_ff @(posedge clk) begin
        if (reset) rtc_irq_enabled <= 0;
        else if (ce && valid[1] && addr[1] == 32'h04000134 && wstrb[1][1])
            rtc_irq_enabled <= wdata[1][15:14] == 2'b10 && wdata[1][8];
    end
    nds_card_rtc #(.HZ(RTC_HZ)) clock_chip (
        .clk, .reset, .ce(rtc_ce), .rtc_bcd, .wr(rtc_write), .data(wdata[1][7:0]),
        .pins(rtc_data), .irq(rtc_irq), .pin_low(rtc_pin_low)
    );
    always_ff @(posedge clk) begin
        if (reset) begin
            timing <= 0;
            shared <= 9'h0c0;
            power7 <= 1;
            wifi_wait <= 6'h30;
        end else if (ce) begin
            for (int i = 0; i < 2; i++)
                if (valid[i] && addr[i] == EXMEM && wstrb[i][0])
                    timing[i] <= wdata[i][6:0];
            if (valid[1] && addr[1] == POWER && wstrb[1][0]) power7 <= wdata[1][1:0];
            if (valid[1] && addr[1] == EXMEM && wstrb[1][2] && power7[1])
                wifi_wait <= wdata[1][21:16];
            if (valid[0] && addr[0] == EXMEM) begin
                if (wstrb[0][0]) shared[7] <= wdata[0][7];
                if (wstrb[0][1]) shared[15:8] <= (wdata[0][15:8] & 8'h88) | 8'h60;
            end
        end
    end

    logic [15:0] aux;
    logic [31:0] control, command_lo, command_hi;
    // STOP samples save_incomplete even while inhibiting the bus.
    // An unaccepted AUX write cannot deselect the backup chip.
    wire [15:0] aux_next = ce && wr && a == AUX ?
        ((aux & ~mask[15:0]) | (data[15:0] & mask[15:0])) & 16'he043 : aux;
    wire [31:0] next_control = ((control & ~mask) | (data & mask)) & 32'h7f7f7fff
                             | (control & 32'h20000000);
    logic spi_busy;
    logic [7:0] spi_data;
    nds_card_backup backup (
        .clk, .reset, .ce, .enabled(aux_next[15] && aux_next[13]),
        .hold_cs(aux_next[6]), .rate(aux_next[1:0]),
        .start(wr && a == AUX && be[2]), .tx(data[23:16]),
        .busy(spi_busy), .rx(spi_data),
        .save_kind, .save_valid, .save_write, .save_incomplete, .save_addr, .save_wdata, .save_ready, .save_rdata
    );

    logic active, drq, slow;
    logic [6:0] delay_count;
    logic [12:0] words;
    logic [31:0] word_data;
    logic [7:0] command;
    // B7 is byte addressed. Keep the high three bytes of the last
    // aligned backing word, so a stream needs only one extra read.
    logic [1:0] byte_offset;
    logic [23:0] trailing;
    logic prime;
    wire [9:0] next_word = rom_addr[11:2] + 1'b1;
    wire [2:0] block_size = next_control[26:24];
    wire read_rom = command == 8'hb7 || command == 8'h00;
    wire chip_id = command == 8'hb8 || command == 8'h90;
    wire consume = request && be == 0 && a == DATA && drq;
    wire complete = active && ((words == 0 && delay_count == 0) || (words == 1 && consume));
    assign rom_valid = !reset && active && !drq && delay_count == 0 && words != 0 && read_rom;
    assign dma_req = !reset && drq ? (2'b01 << owner) : 2'd0;

    // One-word holding register. A delayed backend or a stalled DMA reader
    // cannot drop a word or advance the ROM address twice.
    always_ff @(posedge clk) begin
        if (reset) begin
            aux <= 0;
            control <= 0;
            command_lo <= 0;
            command_hi <= 0;
            command <= 0;
            byte_offset <= 0;
            trailing <= 0;
            prime <= 0;
            word_data <= 0;
            rom_addr <= 0;
            active <= 0;
            drq <= 0;
            slow <= 0;
            words <= 0;
            delay_count <= 0;
        end else if (ce) begin
            aux <= aux_next;
            if (wr && !active) case (a)
                CMD0: command_lo <= (command_lo & ~mask) | (data & mask);
                CMD1: command_hi <= (command_hi & ~mask) | (data & mask);
                CTRL: begin
                    control <= next_control;
                    if (be[3] && data[31] && aux[15] && !aux[13] && !data[30]) begin
                        active <= 1;
                        command <= command_lo[7:0];
                        byte_offset <= command_lo[7:0] == 8'hb7 ? command_hi[1:0] : 0;
                        prime <= command_lo[7:0] == 8'hb7 && |command_hi[1:0];
                        rom_addr <= {command_lo[15:8], command_lo[23:16],
                                     command_lo[31:24],command_hi[7:2],2'b00};
                        case (block_size)
                            0: words <= 0;
                            7: words <= 1;
                            default: words <= 13'd64 << block_size;
                        endcase
                        slow <= next_control[27];
                        delay_count <= next_control[27] ? 7'd95 : 7'd59;
                    end
                end
                default: ;
            endcase
            if (active) begin
                if (delay_count != 0) delay_count <= delay_count - 1'b1;
                else if (consume) begin
                    drq <= 0;
                    words <= words - 1'b1;
                    if (command == 8'hb7) rom_addr[11:2] <= next_word;
                    else rom_addr <= rom_addr + 4;
                    delay_count <= slow ? 7'd31 : 7'd19;
                end else if (!drq && words != 0 && (!read_rom || rom_ready)) begin
                    if (!read_rom) word_data <= chip_id ? {16'd0,rom_size_code,8'hc2} : 32'hffffffff;
                    else begin
                        trailing <= rom_rdata[31:8];
                        case (byte_offset)
                            1: word_data <= {rom_rdata[7:0], trailing};
                            2: word_data <= {rom_rdata[15:0], trailing[23:8]};
                            3: word_data <= {rom_rdata[23:0], trailing[23:16]};
                            default: word_data <= rom_rdata;
                        endcase
                    end
                    // Both the priming read and subsequent words wrap
                    // in the original 4 KiB page. Only DATA consumes a word.
                    if (prime) begin
                        rom_addr[11:2] <= next_word;
                        prime <= 0;
                    end else drq <= 1;
                end
                if (complete) active <= 0;
            end
        end
    end

    for (genvar i = 0; i < 2; i++) begin : port
        // Empty GBA slot. The selected CPU sees the multiplexed halfword
        // address on ROM reads and pull-ups on SRAM. Model the slow-bus
        // residue deterministically. The other CPU reads zero.
        wire [15:0] residue = timing[i][3:2] == 3 ? 16'hffff :
                              timing[i][3:2] == 0 ? 16'hfe08 : 16'h0000;
        wire [15:0] halfword = addr[i][16:1] | residue;
        always_comb begin
            hit[i] = valid[i] && !reset;
            rdata[i] = 0;
            events[i] = 0;
            events[i][7] = rtc_ce && !reset && i == 1 && rtc_irq_enabled && rtc_irq;
            events[i][19] = ce && !reset && owner == i && complete && aux[14];
            case (addr[i])
                POWER: begin
                    hit[i] = i == 1 && valid[i] && !reset;
                    if (i == 1) rdata[i] = {30'b0, power7};
                end
                EXMEM: rdata[i] = {10'd0, (i == 1 && power7[1]) ? wifi_wait : 6'd0,
                                   shared, timing[i]};
                RTC: begin
                    hit[i] = i == 1 && valid[i] && !reset;
                    if (i == 1) rdata[i] = {24'd0,rtc_data};
                end
                AUX: if (owner == i) rdata[i] = {8'd0,spi_data,aux[15:8],spi_busy,aux[6:0]};
                CTRL: if (owner == i) rdata[i] = {active,control[30:24],drq,control[22:0]};
                CMD0: if (owner == i) rdata[i] = command_lo;
                CMD1: if (owner == i) rdata[i] = command_hi;
                DATA: if (owner == i && drq) rdata[i] = word_data;
                default: begin
                    if (addr[i][31:25] == 7'h04) begin
                        if (shared[7] == i) rdata[i] = {halfword | 16'd1, halfword};
                    end else if (addr[i][31:24] == 8'h0a) begin
                        if (shared[7] == i) rdata[i] = '1;
                    end else hit[i] = 0;
                end
            endcase
        end
    end
endmodule
