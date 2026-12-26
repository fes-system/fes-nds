// SPDX-License-Identifier: GPL-3.0-or-later
// Serial backup store. Change save_kind only while in reset.
// 0=64K, 1=512 bytes, 2=8K EEPROM. 3/4/5=256K/512K/1M flash.
module nds_card_backup (
    input  logic clk, reset, ce, enabled, hold_cs, start,
    input  logic [1:0] rate,
    input  logic [2:0] save_kind,
    input  logic [7:0] tx,
    output logic busy,
    output logic [7:0] rx,
    output logic save_valid, save_write,
    output logic [19:0] save_addr,
    output logic [7:0] save_wdata,
    input  logic save_ready,
    input  logic [7:0] save_rdata
);
    typedef enum logic [3:0] {COMMAND, UPPER, HIGH, LOW, DUMMY, TRANSFER, STATUS,
                              SET_STATUS, IGNORE} phase_t;
    phase_t phase;
    logic [9:0] ticks;
    logic [7:0] data, opcode;
    logic hold, wel, writing, programmed;
    logic [1:0] protect;
    logic [19:0] address, mask;
    logic [7:0] page;
    logic [15:0] erase_left;
    logic erasing;
    wire flash = save_kind >= 3;
    wire tiny = save_kind == 1;
    always_comb begin
        case (save_kind)
            1: begin mask = 20'h001ff; page = 8'h0f; end
            2: begin mask = 20'h01fff; page = 8'h1f; end
            3: begin mask = 20'h3ffff; page = 8'hff; end
            4: begin mask = 20'h7ffff; page = 8'hff; end
            5: begin mask = 20'hfffff; page = 8'hff; end
            default: begin mask = 20'h0ffff; page = 8'h7f; end
        endcase
    end
    wire blocked = protect == 3 || (protect == 2 && save_addr > (mask >> 1)) ||
                   (protect == 1 && save_addr > (mask - (mask >> 2) - 1'b1));
    wire erase_command = flash && (opcode == 8'hdb || opcode == 8'hd8 || opcode == 8'h20);
    wire program_read = flash && opcode == 2 && !programmed;
    assign busy = ticks != 0;
    assign save_addr = address & mask;
    assign save_write = erasing || (writing && wel && !blocked && !program_read);
    assign save_valid = !reset && (erasing || (ticks == 1 && phase == TRANSFER &&
                                      (!writing || (wel && !blocked))));
    assign save_wdata = erasing ? 8'hff : data;

    always_ff @(posedge clk) begin
        if (reset) begin
            phase <= COMMAND;
            ticks <= 0;
            wel <= 0;
            writing <= 0;
            protect <= 0;
            hold <= 0;
            address <= 0;
            data <= 0;
            opcode <= 0;
            rx <= 0;
            programmed <= 0;
            erasing <= 0;
            erase_left <= 0;
        end else if (ce) begin
            // Erase advances independently of the serial status poll.
            if (erasing && save_ready) begin
                erase_left <= erase_left - 1'b1;
                address <= address + 1'b1;
                if (erase_left == 0) erasing <= 0;
            end
            if (!busy) begin
                if (!enabled) begin
                    if (phase == TRANSFER && writing) wel <= 0;
                    phase <= COMMAND;
                end else if (start) begin
                    ticks <= 10'd64 << rate;
                    data <= tx;
                    hold <= hold_cs;
                    programmed <= 0;
                end
            end else if (ticks > 1) ticks <= ticks - 1'b1;
            else if (erasing || !save_valid || save_ready) begin
                ticks <= 0;
                rx <= 8'hff;
                case (phase)
                    COMMAND: begin
                        opcode <= data;
                        phase <= IGNORE;
                        if (data == 5) phase <= STATUS;
                        else if (!erasing) case (data)
                            8'h06,8'h04: wel <= data == 8'h06;
                            8'h01: phase <= SET_STATUS;
                            8'h03,8'h02,8'h0b,8'h0a,8'hdb,8'hd8,8'h20: begin
                                if (data == 2 || data == 3 || flash ||
                                    (tiny && (data == 10 || data == 11))) begin
                                    writing <= data == 2 || data == 10;
                                    phase <= tiny ? LOW : flash ? UPPER : HIGH;
                                    address <= {11'b0,tiny && data[3],8'b0};
                                end
                            end
                            default: ;
                        endcase
                    end
                    STATUS: rx <= {{4{tiny}},protect,wel,erasing};
                    SET_STATUS: if (wel) begin
                        protect <= data[3:2];
                        wel <= 0;
                    end
                    UPPER: begin
                        address[19:16] <= data[3:0];
                        phase <= HIGH;
                    end
                    HIGH: begin
                        address[15:8] <= data;
                        phase <= LOW;
                    end
                    LOW: begin
                        if (erase_command) begin
                            if (wel && !blocked) begin
                                erasing <= 1;
                                erase_left <= opcode == 8'hdb ? 16'h00ff :
                                              opcode == 8'h20 ? 16'h0fff : 16'hffff;
                                address[7:0] <= 0;
                                if (opcode != 8'hdb) address[11:8] <= 0;
                                if (opcode == 8'hd8) address[15:12] <= 0;
                            end
                            wel <= 0;
                            phase <= IGNORE;
                        end else begin
                            address[7:0] <= data;
                            phase <= flash && opcode == 11 ? DUMMY : TRANSFER;
                        end
                    end
                    DUMMY: phase <= TRANSFER;
                    TRANSFER: if (writing) begin
                        if (wel && !blocked && program_read) begin
                            // NOR page program can only clear stored bits.
                            data <= data & save_rdata;
                            programmed <= 1;
                            ticks <= 1;
                        end else begin
                            address[7:0] <= (address[7:0] & ~page) | ((address[7:0] + 1'b1) & page);
                            if (!hold) wel <= 0;
                        end
                    end else begin
                        rx <= save_rdata;
                        address <= address + 1'b1;
                    end
                    default: ;
                endcase
                if (!hold && !(phase == TRANSFER && writing && wel && !blocked && program_read))
                    phase <= COMMAND;
            end
        end
    end
endmodule
