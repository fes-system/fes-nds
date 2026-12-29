// SPDX-License-Identifier: GPL-3.0-or-later
// GBATEK DS Wifi. Original DS local register interface in the idle state.
// There is no RF link, packet processing, or access to host interfaces.
module nds_wifi (
    input  logic clk, reset, ce, power, valid,
    input  logic [31:0] addr, wdata,
    input  logic [3:0] wstrb,
    output logic hit, irq,
    output logic [31:0] rdata
);
    assign hit = valid && !reset && addr[31:16] == 16'h0480 && addr[1:0] == 0;
    wire active = hit && power;
    wire [11:0] port = addr[11:0];
    logic regs, ram_access;
    logic [15:0] ram_disable;
    always_comb begin
        regs = 0;
        ram_access = 0;
        case (addr[15:12])
            0,1,6,7,8,9,14,15: regs = active;
            4,5,12,13: ram_access = active && ram_disable[1:0] == 0;
            default: ;
        endcase
    end

    // Both waitstate regions share the same 8 KiB. STRB is ignored and
    // neither a soft reset nor a power transition writes the array.
    // Both ARM7 and its DMA controller change their requests only on
    // bus enables. Use the intervening edge for a synchronous read,
    // including the first read following a write to the same address.
    (* ramstyle = "M20K, no_rw_check" *) logic [15:0] ram_lo [0:2047];
    (* ramstyle = "M20K, no_rw_check" *) logic [15:0] ram_hi [0:2047];
    logic [15:0] lo_q, hi_q;
    wire lo = &wstrb[1:0], hi = &wstrb[3:2];
    always_ff @(posedge clk) begin
        if (ce && ram_access && lo) ram_lo[addr[12:2]] <= wdata[15:0];
        if (ce && ram_access && hi) ram_hi[addr[12:2]] <= wdata[31:16];
        if (!ce && ram_access) begin
            lo_q <= ram_lo[addr[12:2]];
            hi_q <= ram_hi[addr[12:2]];
        end
    end

    wire wr = regs && (lo || hi);
    wire [31:0] mask = {{16{hi}}, {16{lo}}};
    wire [31:0] merged = (wdata & mask) | (rdata & ~mask);
    wire mode_write = regs && lo && port == 12'h004;
    logic [15:0] mode, flags, enables, power_force, power_ack;
    logic [1:0] power_us, power_misc;
    logic [2:0] power_tx;
    logic off, pending, state_bit, started;
    logic [10:0] random_value, random_latch;
    // Local readback while offline. No packet engine advances these cursors.
    logic [6:0] mode_config;
    logic [31:0] rx_address;
    logic [31:0] rx_remaining;
    logic [31:0] rx_hole;
    logic [31:0] rx_skip;
    logic [31:0] tx_address;
    logic [31:0] tx_remaining;
    logic [31:0] tx_hole;
    logic [31:0] config_120;
    logic [31:0] config_124;
    logic [31:0] config_128;
    logic [31:0] config_130;
    logic [31:0] pre_beacon;
    logic [31:0] config_140;
    logic [31:0] tx_control, aid, retry, rx_range, rx_crop;
    logic [47:0] mac, bssid;
    logic [15:0] rx_control, filter, timer_config;
    logic [11:0] rx_write;
    logic [3:0] filter2;
    logic [1:0] config_d4;
    logic preamble, command_enable;

    // Model the chip oscillator divided by 22 with a fractional accumulator
    // at 33,513,982 enabled system cycles per second.
    logic count_on, compare_on;
    logic [63:0] us_count, us_compare;
    logic [25:0] phase;
    wire [25:0] advanced = phase + 26'd1000000;
    wire tick = advanced >= 26'd33513982;
    wire [25:0] remainder = tick ? advanced - 26'd33513982 : advanced;
    wire count_write = wr && (port == 12'h0f8 || port == 12'h0fc);
    wire increment = tick && count_on && !power_us[0] && !count_write;
    wire [63:0] advanced_count = us_count + 1'b1;
    wire compare_event = (increment && compare_on && advanced_count == us_compare)
                       || (regs && hi && port == 12'h0e8 && wdata[17]);

    // The primary IF bit sees only a rising edge of the enabled Wi-Fi flags.
    logic previous;
    wire asserted = |(flags & enables);
    assign irq = power && !reset && asserted && !previous;
    wire request = regs && lo && port == 12'h03c && wdata[1] &&
                   mode[0] && power_us == 0 && !pending;
    wire ack = regs && lo && port == 12'h2d0 && pending && wdata[15:0] == 0;
    wire wakeup = off && (request || (ack && !power_force[0]));
    wire [15:0] clear_flags = regs && lo && port == 12'h010 ? wdata[15:0] : 0;
    wire [15:0] set_flags = regs && lo && port == 12'h21c ? wdata[15:0] & 16'hfbff : 0;

    // Local serial control latches. Busy is bounded in system cycles and
    // does not attempt to reproduce analog startup or wire timing.
    logic [15:0] bb_mode, bb_power, rf_control;
    logic [7:0] bb_write, bb_read, bb_q;
    (* ramstyle = "MLAB" *) logic [7:0] bb [0:127];
    logic [127:0] bb_valid;
    logic [2:0] bb_busy;
    logic [5:0] rf_busy;
    logic [31:0] rf_data;
    wire [6:0] index_bb = wdata[6:0];
    wire bb_start = regs && lo && port == 12'h158 && bb_busy == 0 &&
                    !power_us[0] && bb_power == 0;
    wire bb_rw = !wdata[7] && ((index_bb >= 1 && index_bb <= 12)
              || (index_bb >= 19 && index_bb <= 21) || (index_bb >= 27 && index_bb <= 38)
              || (index_bb >= 40 && index_bb <= 76) || (index_bb >= 78 && index_bb <= 92)
              || (index_bb >= 98 && index_bb <= 99) || index_bb == 101
              || (index_bb >= 103 && index_bb <= 104));
    wire bb_store = bb_start && wdata[15:12] == 5 && bb_rw;
    always_ff @(posedge clk) begin
        if (ce && bb_store) bb[index_bb] <= hi ? wdata[23:16] : bb_write;
        if (!ce && bb_start) bb_q <= bb[index_bb];
    end

    always_ff @(posedge clk) begin
        if (reset || (ce && !power)) begin
            mode <= 0;
            flags <= 0;
            enables <= 0;
            previous <= 0;
            power_us <= 1;
            power_tx <= 3;
            power_force <= 0;
            power_ack <= 0;
            power_misc <= 0;
            off <= 1;
            state_bit <= 0;
            pending <= 0;
            started <= 0;
            random_value <= 1;
            random_latch <= 1;
            ram_disable <= 0;
            rx_control <= 0;
            rx_write <= 0;
            rx_crop <= 32'h0602_0004;
            command_enable <= 1;
            phase <= 0;
            us_count <= 0;
            us_compare <= 64'hffff_ffff_ffff_fc00;
            count_on <= 0;
            compare_on <= 0;
            bb_mode <= 16'h0100;
            bb_power <= 16'h800d;
            bb_write <= 0;
            bb_read <= 8'hb5;
            bb_valid <= 0;
            bb_busy <= 0;
            rf_control <= 16'h0018;
            rf_data <= 32'hc008_0800;
            rf_busy <= 0;
        end else if (ce) begin
            previous <= asserted;
            flags <= (flags & ~clear_flags) | set_flags | {1'b0,compare_event,2'b0,wakeup,11'b0};
            random_value <= {random_value[9:0], random_value[10] ^ random_value[0]};
            if (regs && port == 12'h044 && wstrb == 0) random_latch <= random_value;
            phase <= count_on && !power_us[0] ? remainder : 0;
            if (increment) us_count <= advanced_count;
            if (bb_busy != 0) bb_busy <= bb_busy - 1'b1;
            if (rf_busy != 0) rf_busy <= rf_busy - 1'b1;
            if (bb_start) begin
                bb_busy <= 4;
                if (bb_store) bb_valid[index_bb] <= 1;
                if (wdata[15:12] == 6) begin
                    case (wdata[7:0])
                        8'h00: bb_read <= 8'h6d;
                        8'h5d: bb_read <= 1;
                        8'h64: bb_read <= 8'hff;
                        default: bb_read <= bb_rw && bb_valid[index_bb] ? bb_q : 0;
                    endcase
                end
            end
            if (wr) case (port)
                12'h004: if (lo) begin
                    mode <= wdata[15:0] & 16'h9fff;
                    if (wdata[13]) rx_write <= 0;
                    if (wdata[0]) started <= 1;
                end
                12'h010: enables <= merged[31:16];
                12'h030: rx_control <= merged[15:0] & 16'hff0e;
                12'h034: power_us <= merged[17:16];
                12'h038: power_tx <= merged[2:0];
                12'h03c: if (lo) begin
                    state_bit <= wdata[0];
                    if (request) off <= 0;
                end
                12'h040: if (lo) begin
                    power_force <= wdata[15:0] & 16'h8001;
                    if (wdata[15] && !pending) begin
                        if (wdata[0]) begin
                            off <= 1;
                            started <= 1;
                        end else pending <= off;
                    end
                end
                12'h048: power_misc <= merged[1:0];
                12'h054: rx_write <= merged[27:16];
                12'h0d8: rx_crop <= merged & 32'hffff_0fff;
                12'h0e8: begin
                    count_on <= merged[0];
                    compare_on <= merged[16];
                end
                12'h0ec: command_enable <= merged[16];
                12'h0f0: us_compare[31:0] <= merged & 32'hffff_fc00;
                12'h0f4: us_compare[63:32] <= merged;
                12'h0f8: us_count[31:0] <= merged;
                12'h0fc: us_count[63:32] <= merged;
                12'h158: if (hi) bb_write <= wdata[23:16];
                12'h160: bb_mode <= merged[15:0] & 16'h4100;
                12'h168: bb_power <= merged[15:0] & 16'h800f;
                12'h17c: if (rf_busy == 0) begin
                    rf_data <= merged;
                    if (lo && !power_us[0]) rf_busy <= rf_control[5:0];
                end
                12'h184: rf_control <= merged[15:0] & 16'h413f;
                12'h220: ram_disable <= merged[15:0];
                12'h2d0: if (lo && pending) begin
                    power_ack <= wdata[15:0];
                    if (ack) begin
                        pending <= 0;
                        off <= power_force[0];
                    end
                end
                default: ;
            endcase
        end
    end

    // Buffer and configuration latches survive W_MODE_RST bit 14.
    always_ff @(posedge clk) begin
        if (reset || (ce && !power)) begin
            rx_address <= 0;
            rx_remaining <= 0;
            rx_hole <= 0;
            rx_skip <= 0;
            tx_address <= 0;
            tx_remaining <= 0;
            tx_hole <= 0;
            config_120 <= 32'h48400048;
            config_124 <= 0;
            config_128 <= 0;
            config_130 <= 32'h80640142;
            pre_beacon <= 32'h0000ffff;
            config_140 <= 32'h24430000;
        end else if (ce && wr) case (port)
            12'h058: begin
                if (lo) rx_address[15:0] <= wdata[15:0] & 16'h1ffe;
                if (hi) rx_address[31:16] <= wdata[31:16] & 16'h0fff;
            end
            12'h05c: if (lo) rx_remaining[15:0] <= wdata[15:0] & 16'h0fff;
            12'h060: if (hi) rx_hole[31:16] <= wdata[31:16] & 16'h1ffe;
            12'h064: if (lo) rx_skip[15:0] <= wdata[15:0] & 16'h0fff;
            12'h068: if (lo) tx_address[15:0] <= wdata[15:0] & 16'h1ffe;
            12'h06c: if (lo) tx_remaining[15:0] <= wdata[15:0] & 16'h0fff;
            12'h074: begin
                if (lo) tx_hole[15:0] <= wdata[15:0] & 16'h1ffe;
                if (hi) tx_hole[31:16] <= wdata[31:16] & 16'h0fff;
            end
            12'h120: begin
                if (lo) config_120[15:0] <= wdata[15:0] & 16'h81ff;
                if (hi) config_120[31:16] <= wdata[31:16];
            end
            12'h124: if (lo) config_124[15:0] <= wdata[15:0];
            12'h128: if (lo) config_128[15:0] <= wdata[15:0];
            12'h130: begin
                if (lo) config_130[15:0] <= wdata[15:0] & 16'h0fff;
                if (hi) config_130[31:16] <= wdata[31:16] & 16'h8fff;
            end
            12'h134: if (lo) pre_beacon[15:0] <= wdata[15:0];
            12'h140: begin
                if (lo) config_140[15:0] <= wdata[15:0];
                if (hi) config_140[31:16] <= wdata[31:16];
            end
            default: ;
        endcase
    end

    // W_MODE_RST bit 14 restores a subset of the configuration latches.
    always_ff @(posedge clk) begin
        if (reset || (ce && (!power || (mode_write && wdata[14])))) begin
            mode_config <= 0;
            tx_control <= 0;
            mac <= 0;
            bssid <= 0;
            aid <= 0;
            retry <= 32'h0707;
            rx_range <= 32'h4800_4000;
            preamble <= 1;
            filter <= 16'h0401;
            config_d4 <= 1;
            filter2 <= 8;
            timer_config <= 16'h3f03;
        end else if (ce && wr) case (port)
            12'h004: mode_config <= merged[22:16];
            12'h008: tx_control <= merged;
            12'h018: mac[31:0] <= merged;
            12'h01c: mac[47:32] <= merged[15:0];
            12'h020: bssid[31:0] <= merged;
            12'h024: bssid[47:32] <= merged[15:0];
            12'h028: aid <= merged & 32'h07ff_000f;
            12'h02c: retry <= merged & 32'h0001_ffff;
            12'h050: rx_range <= merged;
            12'h0bc: preamble <= merged[0];
            12'h0d0: filter <= merged[15:0] & 16'h1fff;
            12'h0d4: config_d4 <= merged[1:0];
            12'h0e0: filter2 <= merged[3:0];
            12'h0ec: timer_config <= merged[15:0] & 16'h3f1f;
            default: ;
        endcase
    end

    always_comb begin
        rdata = 0;
        if (ram_access) rdata = {hi_q,lo_q};
        if (regs) case (port)
            12'h000: rdata = 32'h1440;
            12'h004: rdata = {9'd0,mode_config,mode};
            12'h008: rdata = tx_control;
            12'h010: rdata = {enables,flags};
            12'h018: rdata = mac[31:0];
            12'h01c: rdata = {16'd0,mac[47:32]};
            12'h020: rdata = bssid[31:0];
            12'h024: rdata = {16'd0,bssid[47:32]};
            12'h028: rdata = aid;
            12'h02c: rdata = retry;
            12'h030: rdata = {16'd0,rx_control};
            12'h034: rdata = {14'd0,power_us,14'd0,started,1'b0};
            12'h038: rdata = {29'd0,power_tx};
            12'h03c: rdata = {22'd0,off,pending,7'd0,state_bit};
            12'h040: rdata = {16'd0,power_force};
            12'h044: rdata = {21'd0,random_latch};
            12'h048: rdata = {30'd0,power_misc};
            12'h050: rdata = rx_range;
            12'h054: rdata = {4'd0,rx_write,16'd0};
            12'h058: rdata = rx_address;
            12'h05c: rdata = rx_remaining;
            12'h060: rdata = rx_hole;
            12'h064: rdata = rx_skip;
            12'h068: rdata = tx_address;
            12'h06c: rdata = tx_remaining;
            12'h074: rdata = tx_hole;
            12'h0bc: rdata = {31'd0,preamble};
            12'h0d0: rdata = {16'd0,filter};
            12'h0d4: rdata = {30'd0,config_d4};
            12'h0d8: rdata = rx_crop;
            12'h0e0: rdata = {28'd0,filter2};
            12'h0e8: rdata = {15'd0,compare_on,15'd0,count_on};
            12'h0ec: rdata = {15'd0,command_enable,timer_config};
            12'h0f0: rdata = us_compare[31:0];
            12'h0f4: rdata = us_compare[63:32];
            12'h0f8: rdata = us_count[31:0];
            12'h0fc: rdata = us_count[63:32];
            12'h120: rdata = config_120;
            12'h124: rdata = config_124;
            12'h128: rdata = config_128;
            12'h130: rdata = config_130;
            12'h134: rdata = pre_beacon;
            12'h140: rdata = config_140;
            12'h158: rdata = {24'd0,bb_read};
            12'h15c: rdata = {15'd0,|bb_busy,8'd0,bb_read};
            12'h160: rdata = {16'd0,bb_mode};
            12'h168: rdata = {16'd0,bb_power};
            12'h17c: rdata = rf_data;
            12'h180: rdata = {31'd0,|rf_busy};
            12'h184: rdata = {16'd0,rf_control};
            12'h19c: rdata = started ? 32'h46 : 32'h04;
            12'h214: rdata = 32'h09;
            12'h21c: rdata = {16'd0,flags};
            12'h220: rdata = {16'd0,ram_disable};
            12'h2d0: rdata = pending ? {16'd0,power_ack} : 0;
            default: ;
        endcase
    end
endmodule
