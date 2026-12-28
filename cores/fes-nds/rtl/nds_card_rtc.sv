// SPDX-License-Identifier: GPL-3.0-or-later
// GBATEK DS Real-Time Clock and ABLIC S-35190A, sections on register
// configuration and INT output. ARM7 serial pins, active-high chip select.
// The wrapper supplies packed BCD YY MM DD weekday hh mm ss at reset.
module nds_card_rtc #(parameter int HZ = 33513982) (
    input  logic clk, reset, ce,
    input  logic [55:0] rtc_bcd,
    input  logic wr,
    input  logic [7:0] data,
    output logic [7:0] pins,
    output logic irq, pin_low
);
    function automatic [7:0] inc(input [7:0] x);
        inc = x + (x[3:0] == 9 ? 8'd7 : 8'd1);
    endfunction
    function automatic [7:0] month_length(input [7:0] m, input leap);
        case (m)
            8'h02: month_length = leap ? 8'h29 : 8'h28;
            8'h04,8'h06,8'h09,8'h11: month_length = 8'h30;
            default: month_length = 8'h31;
        endcase
    endfunction

    logic [7:0] year, month, day, weekday, hour, minute, second;
    logic [7:0] port, status2, adjustment, scratch;
    logic [3:1] status1;
    logic [1:0] flags;
    logic [23:0] alarm1, alarm2;
    // Both polarities of the 32768 Hz signal need a half-cycle. At the
    // accelerated test clock retain exact seconds and 1/128 s resolution.
    localparam logic [31:0] RATE = HZ >= 65536 ? 65536 : HZ >= 128 ? 128 : 1;
    logic [31:0] fraction;
    logic [15:0] phase;
    wire [31:0] advanced = fraction + RATE;
    wire [16:0] next_phase = {1'b0,phase} + 17'(65536 / RATE);
    wire tick = advanced >= HZ && next_phase[16];
    wire leap = year[1] == year[4] && !year[0]; // BCD 2000..2099
    wire pm = hour >= 8'h12;
    wire [7:0] hour12 = hour - (hour[3:0] < 2 ? 8'h18 : 8'h12);
    wire [7:0] hour_out = (pm && !status1[1] ? hour12 : hour) | (pm ? 8'h40 : 0);

    // Data bytes are LSB first. Both documented command bit orders are
    // recognized. Snapshot the whole response before clocking out bit zero.
    logic [6:0] incoming;
    logic [2:0] bit_no, reg_no, byte_no;
    logic have_command, reading, sio;
    logic [55:0] response, snapshot;
    logic [47:0] staged;
    wire [7:0] packet = {data[0],incoming};
    wire [7:0] reversed = {packet[0],packet[1],packet[2],packet[3],
                           packet[4],packet[5],packet[6],packet[7]};
    wire [7:0] command = packet[3:0] == 6 ? packet : reversed;
    wire selected = data[6] && data[2];
    wire clocking_pins = wr && selected && port[2] && port[6] && port[5] && data[5];
    wire rising = clocking_pins && !port[1] && data[1];
    wire received = rising && data[4] && bit_no == 7;
    wire write_byte = received && have_command && !reading;
    assign pins = {port[7:1],port[4] ? port[0] : sio};

    always_comb begin
        case (command[6:4])
            0: snapshot = {48'd0,2'b00,flags,status1,1'b0};
            1: snapshot = status2[2] ? {32'd0,alarm1} : {48'd0,alarm1[23:16]};
            2: snapshot = {second,minute,hour_out,weekday,day,month,year};
            3: snapshot = {48'd0,adjustment};
            4: snapshot = {48'd0,status2};
            5: snapshot = {32'd0,alarm2};
            6: snapshot = {32'd0,second,minute,hour_out};
            7: snapshot = {48'd0,scratch};
        endcase
    end
    always_ff @(posedge clk) begin
        if (reset) begin
            port <= 0;
            have_command <= 0;
            incoming <= 0;
            staged <= 0;
            response <= 0;
            bit_no <= 0;
            reg_no <= 0;
            byte_no <= 0;
            reading <= 0;
            sio <= 0;
        end else if (ce && wr) begin
            port <= data;
            if (!selected) begin
                have_command <= 0;
                bit_no <= 0;
                byte_no <= 0;
                reading <= 0;
                sio <= 0;
            end else if (rising && data[4]) begin
                bit_no <= bit_no + 1'b1;
                incoming <= packet[7:1];
                if (received && !have_command && command[3:0] == 6) begin
                    have_command <= 1;
                    reg_no <= command[6:4];
                    reading <= command[7];
                    response <= snapshot;
                end else if (write_byte && byte_no != 7) begin
                    staged <= {packet,staged[47:8]};
                    byte_no <= byte_no + 1'b1;
                end
            end else if (clocking_pins && port[1] && !data[1] && reading) begin
                sio <= response[0];
                response <= {1'b0,response[55:1]};
            end
        end
    end

    // Commit the entire calendar on its last byte. An interrupted write
    // neither mixes old and new date fields nor resets the divider.
    wire single_write = write_byte && byte_no == 0;
    wire reset_clock = single_write && reg_no == 0 && packet[0];
    wire write_calendar = write_byte && reg_no == 2 && byte_no == 6;
    wire write_time = write_calendar || (write_byte && reg_no == 6 && byte_no == 2);
    // S-35190A table 12. Clear reserved bits before checking each counter.
    // The highest valid BCD tens digit is implicit in the upper bound.
    function automatic [7:0] checked_bcd(input [7:0] value, lo, hi);
        checked_bcd = value < lo || value > hi || value[3:0] > 9 ? lo : value;
    endfunction
    wire [7:0] year_in = checked_bcd(staged[7:0],0,8'h99);
    wire [7:0] month_in = checked_bcd(staged[15:8] & 8'h1f,1,8'h12);
    wire [7:0] day_in = checked_bcd(staged[23:16] & 8'h3f,1,8'h31);
    // Dates like April 31 advance to May 1. December cannot overflow here.
    wire leap_in = year_in[1] == year_in[4] && !year_in[0];
    wire short_month = day_in > month_length(month_in,leap_in);
    wire [7:0] hour_in = checked_bcd({2'd0,staged[37:32]},0,status1[1] ? 8'h23 : 8'h11);
    wire [7:0] hour_pm = hour_in + (hour_in[3:0] >= 8 ? 8'h18 : 8'h12);
    // Invalid seconds carry on the first tick, including for both alarms.
    wire last_second = second >= 8'h59 || second[3:0] > 9;
    always_ff @(posedge clk) begin
        if (reset || (ce && (write_time || reset_clock))) begin
            fraction <= 0;
            phase <= 0;
        end else if (ce) begin
            if (advanced >= HZ) begin
                fraction <= advanced - HZ;
                phase <= next_phase[15:0];
            end else fraction <= advanced;
        end
    end
    always_ff @(posedge clk) begin
        if (reset) begin
            {year,month,day,weekday,hour,minute,second} <= rtc_bcd;
        end else if (ce) begin
            if (reset_clock) begin
                {year,month,day,weekday,hour,minute,second} <= 56'h00010100000000;
            end else if (write_time) begin
                if (write_calendar) begin
                    year <= year_in;
                    month <= short_month ? inc(month_in) : month_in;
                    day <= short_month ? 1 : day_in;
                    weekday <= staged[26:24] == 7 ? 0 : {5'd0,staged[26:24]};
                end
                hour <= !status1[1] && staged[38] ? hour_pm : hour_in;
                minute <= checked_bcd(staged[47:40] & 8'h7f,0,8'h59);
                second <= packet & 8'h7f;
            end else if (tick) begin
                second <= last_second ? 0 : inc(second);
                if (last_second) begin
                    minute <= minute == 8'h59 ? 0 : inc(minute);
                    if (minute == 8'h59) begin
                        hour <= hour == 8'h23 ? 0 : inc(hour);
                        if (hour == 8'h23) begin
                            weekday <= weekday == 6 ? 8'd0 : weekday + 8'd1;
                            if (day == month_length(month,leap)) begin
                                day <= 1;
                                month <= month == 8'h12 ? 1 : inc(month);
                                if (month == 8'h12) year <= year == 8'h99 ? 0 : inc(year);
                            end else day <= inc(day);
                        end
                    end
                end
            end
        end
    end

    function automatic matches_alarm(input [23:0] alarm);
        matches_alarm = (!alarm[7] || alarm[6:0] == weekday[6:0]) &&
                        (!alarm[15] || alarm[14:8] == hour_out[6:0]) &&
                        (!alarm[23] || alarm[22:16] == minute[6:0]);
    endfunction
    logic minute_carry, held1, held2, was_low;
    wire [3:0] mode = status2[3:0];
    wire mode_write = single_write && reg_no == 4;
    wire alarm1_fire = minute_carry && mode == 4 && matches_alarm(alarm1);
    wire alarm2_fire = minute_carry && status2[6] && matches_alarm(alarm2);
    wire [4:0] tones = {phase[11],phase[12],phase[13],phase[14],phase[15]};
    wire selected_tone = (mode == 1 || mode == 5) && |(tones & alarm1[20:16]);
    // Both interrupt sources drive one active-low pin. Reading status
    // clears the flags, whereas disabling a latched source releases the pin.
    assign pin_low = held1 || held2 || selected_tone || (mode[3] && phase[0]);
    assign irq = pin_low && !was_low;
    always_ff @(posedge clk) begin
        if (reset || (ce && reset_clock)) begin
            status1 <= reset ? 3'd1 : packet[3:1];
            status2 <= 0;
            flags <= 0;
            alarm1 <= 0;
            alarm2 <= 0;
            adjustment <= 0;
            scratch <= 0;
            minute_carry <= 0;
            held1 <= 0;
            held2 <= 0;
            was_low <= 0;
        end else if (ce) begin
            minute_carry <= tick && !write_time && last_second;
            was_low <= pin_low;
            if (mode_write && packet[3:0] != mode) held1 <= 0;
            else if (alarm1_fire || (minute_carry && (mode == 2 || mode == 6 ||
                                                      mode == 3 || mode == 7))) held1 <= 1;
            else if ((mode == 3 && second == 8'h30) || (mode == 7 && |phase[15:9])) held1 <= 0;
            if (mode_write && !packet[6]) held2 <= 0;
            else if (alarm2_fire) held2 <= 1;
            if (received && !have_command && command == 8'h86) flags <= 0;
            if (alarm1_fire) flags[0] <= 1;
            if (alarm2_fire) flags[1] <= 1;
            if (single_write) case (reg_no)
                0: status1 <= packet[3:1];
                1: if (!status2[2]) alarm1[23:16] <= packet;
                3: adjustment <= packet;
                4: status2 <= packet;
                7: scratch <= packet;
                default: ;
            endcase
            if (write_byte && byte_no == 2) begin
                if (reg_no == 1 && status2[2]) alarm1 <= {packet,staged[47:40],staged[39:32] & 8'h87};
                if (reg_no == 5) alarm2 <= {packet,staged[47:40],staged[39:32] & 8'h87};
            end
        end
    end
endmodule
