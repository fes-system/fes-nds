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
    output logic save_valid, save_write, save_incomplete,
    output logic [19:0] save_addr,
    output logic [7:0] save_wdata,
    input  logic save_ready,
    input  logic [7:0] save_rdata
);
    typedef enum logic [3:0] {COMMAND, UPPER, HIGH, LOW, DUMMY, TRANSFER, STATUS,
                              SET_STATUS, COMMIT, IGNORE, ID_MAKER, ID_TYPE, ID_SIZE} phase_t;
    phase_t phase;
    logic [9:0] ticks;
    logic [7:0] data, opcode;
    logic hold, wel, writing, programmed, has_payload, release_cs, inhibit, srwd;
    logic [1:0] protect;
    logic [19:0] address, mask;
    logic [7:0] page;
    logic [15:0] erase_left;
    logic erasing, asleep, sleep_reject;
    // The M45PE flash stays deselected during the 30 us wake interval.
    // Reuse the program timer. There can be no writes while asleep.
    localparam logic [13:0] WAKE_TICKS = 14'd1006;
    // Approximate the internal page/status write interval as 8192 bus
    // cycles (~244 us). A stalled write stays busy beyond that minimum.
    localparam logic [13:0] WRITE_TICKS = 14'd8192;
    logic [13:0] write_left;
    logic flushing, byte_ready;
    logic [7:0] first, bytes_left, buffered;
    wire wip = erasing || flushing || write_left != 0;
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
    // Include pending deselection after the last non-held byte. STOP
    // samples this before reset clears the cursor and backend valid.
    // An open page has issued no stores and is safe to abandon.
    wire deselect = !busy && (release_cs || !enabled);
    // A data write can start the next command on the B9 deselect edge.
    wire enter_sleep = deselect && phase == COMMIT && opcode == 8'hb9;
    wire page_write = phase == TRANSFER && writing && has_payload;
    assign save_incomplete = erasing || flushing || (deselect && wel && !blocked &&
                              ((phase == COMMIT && erase_command) || page_write));
    assign save_addr = address & mask;
    assign save_write = erasing || (flushing && byte_ready);
    assign save_valid = !reset && (save_write || (ticks == 1 && phase == TRANSFER &&
                                      (!writing || (wel && !blocked && program_read))));
    assign save_wdata = erasing ? 8'hff : buffered;

    // One contiguous run in a circular page. Later data replaces earlier
    // data on wrap. NOR masks each byte against the unchanged backing
    // store, so a discarded byte cannot clear bits in its replacement.
    wire [7:0] next_byte = (address[7:0] & ~page) | ((address[7:0] + 1'b1) & page);
    (* ramstyle = "MLAB, no_rw_check" *) logic [7:0] buffer [0:255];
    always_ff @(posedge clk) begin
        if (!reset && ce && ticks == 1 && phase == TRANSFER &&
            writing && wel && !blocked && !program_read)
            buffer[address[7:0]] <= data;
        buffered <= buffer[address[7:0]];
    end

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
            flushing <= 0;
            byte_ready <= 0;
            first <= 0;
            bytes_left <= 0;
            asleep <= 0;
            sleep_reject <= 0;
            erase_left <= 0;
            write_left <= 0;
            has_payload <= 0;
            release_cs <= 0;
            inhibit <= 0;
            srwd <= 0;
        end else if (ce) begin
            if (write_left != 0) begin
                write_left <= write_left - 1'b1;
                if (write_left == 1) asleep <= 0;
            end
            // Prefetch each buffered byte, then hold the store until
            // accepted. Status polling cannot advance or replace this data.
            if (flushing) begin
                if (!byte_ready) byte_ready <= 1;
                else if (save_ready) begin
                    byte_ready <= 0;
                    bytes_left <= bytes_left - 1'b1;
                    address[7:0] <= next_byte;
                    if (bytes_left == 0) flushing <= 0;
                end
            end
            // Erase advances independently of the serial status poll.
            if (erasing && save_ready) begin
                erase_left <= erase_left - 1'b1;
                address <= address + 1'b1;
                if (erase_left == 0) erasing <= 0;
            end
            if (!enabled) hold <= 0;
            if (!busy) begin
                // A clear HOLD bit applies to the *next* byte. A completed
                // non-held byte or disabling AUXSPI ends the transaction.
                // Wait for any outstanding backend beat before committing.
                if (deselect) begin
                    if (phase == COMMIT) begin
                        case (opcode)
                            8'hb9: asleep <= 1;
                            8'hab: if (asleep) write_left <= WAKE_TICKS;
                            8'h06,8'h04: wel <= opcode == 8'h06;
                            8'h01: if (wel) begin
                                protect <= data[3:2];
                                srwd <= data[7] && !flash && !tiny;
                                wel <= 0;
                                write_left <= WRITE_TICKS;
                            end
                            default: if (erase_command && wel) begin
                                wel <= 0;
                                if (!blocked) begin
                                    erasing <= 1;
                                    erase_left <= opcode == 8'hdb ? 16'h00ff :
                                                  opcode == 8'h20 ? 16'h0fff : 16'hffff;
                                end
                            end
                        endcase
                    end else if (page_write && wel) begin
                        wel <= 0;
                        if (!blocked) begin
                            write_left <= WRITE_TICKS;
                            address[7:0] <= first;
                            flushing <= 1;
                        end
                    end
                    phase <= COMMAND;
                    release_cs <= 0;
                end
                if (enabled && start) begin
                    ticks <= 10'd64 << rate;
                    data <= tx;
                    hold <= hold_cs;
                    programmed <= 0;
                    inhibit <= wip;
                    // Decide at the first bit, even if wake completes mid-byte.
                    sleep_reject <= (asleep || enter_sleep) && tx != 8'hab;
                end
            end else if (ticks > 1) ticks <= ticks - 1'b1;
            else if (erasing || flushing || !save_valid || save_ready) begin
                ticks <= 0;
                release_cs <= !hold || !enabled;
                rx <= 8'hff;
                case (phase)
                    COMMAND: begin
                        opcode <= data;
                        has_payload <= 0;
                        phase <= IGNORE;
                        if (sleep_reject) phase <= IGNORE;
                        else if (data == 5) phase <= STATUS;
                        else if (!inhibit && !wip) case (data)
                            8'hb9,8'hab: if (flash) phase <= COMMIT;
                            8'h9f: if (flash) phase <= ID_MAKER;
                            8'h06,8'h04: phase <= COMMIT;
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
                    // Three JEDEC bytes for M45PE20, M45PE40 or M45PE80.
                    ID_MAKER: begin rx <= 8'h20; phase <= ID_TYPE; end
                    ID_TYPE: begin rx <= 8'h40; phase <= ID_SIZE; end
                    ID_SIZE: begin
                        rx <= save_kind == 3 ? 8'h12 : save_kind == 4 ? 8'h13 : 8'h14;
                        phase <= IGNORE;
                    end
                    STATUS: rx <= {tiny || srwd, {3{tiny}}, protect, wel, wip};
                    SET_STATUS: phase <= COMMIT;
                    COMMIT: phase <= IGNORE; // extra bytes on a fixed-length command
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
                            address[7:0] <= 0;
                            if (opcode != 8'hdb) address[11:8] <= 0;
                            if (opcode == 8'hd8) address[15:12] <= 0;
                            phase <= COMMIT;
                        end else begin
                            address[7:0] <= data;
                            first <= data;
                            bytes_left <= 0;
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
                            release_cs <= 0;
                        end else begin
                            // Count minus one saturates at the page mask.
                            if (has_payload && bytes_left != page) bytes_left <= bytes_left + 1'b1;
                            has_payload <= 1;
                            address[7:0] <= next_byte;
                        end
                    end else begin
                        rx <= save_rdata;
                        address <= address + 1'b1;
                    end
                    default: ;
                endcase
            end
        end
    end
endmodule
