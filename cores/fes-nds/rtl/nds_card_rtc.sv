// SPDX-License-Identifier: GPL-3.0-or-later
// GBATEK, DS Real Time Clock. ARM7 serial pins, active-high chip select.
// The wrapper supplies packed BCD YY MM DD weekday hh mm ss at reset.
module nds_card_rtc #(parameter int HZ = 33513982) (
    input  logic clk, reset, ce,
    input  logic [55:0] rtc_bcd,
    input  logic wr,
    input  logic [7:0] data,
    output logic [7:0] pins,
    output logic irq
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
    logic [31:0] subticks;
    wire tick = subticks == HZ-1;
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
    wire [7:0] packet = {data[0],incoming};
    wire [7:0] reversed = {packet[0],packet[1],packet[2],packet[3],
                           packet[4],packet[5],packet[6],packet[7]};
    wire [7:0] command = packet[3:0] == 6 ? packet : reversed;
    wire [7:0] hour_in = (packet & 8'h3f) +
        (!status1[1] && packet[6] ? (packet[3:0] >= 8 ? 8'h18 : 8'h12) : 0);
    wire rising = wr && port[2] && data[2] && !port[1] && data[1];
    wire received = rising && data[4] && bit_no == 7;
    wire write_byte = received && have_command && !reading;
    assign pins = {port[7:1],port[4] ? port[0] : sio};

    always_comb begin
        case (command[6:4])
            0: snapshot = {48'd0,2'b00,flags,status1,1'b0};
            1: snapshot = {32'd0,alarm1};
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
            response <= 0;
            bit_no <= 0;
            reg_no <= 0;
            byte_no <= 0;
            reading <= 0;
            sio <= 0;
        end else if (ce && wr) begin
            port <= data;
            if (!data[2]) begin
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
                end else if (write_byte && byte_no != 7) byte_no <= byte_no + 1'b1;
            end else if (port[1] && !data[1] && reading) begin
                sio <= response[0];
                response <= {1'b0,response[55:1]};
            end
        end
    end

    wire reset_clock = write_byte && reg_no == 0 && packet[0];
    wire [2:0] date_index = reg_no == 6 ? byte_no + 3'd4 : byte_no;
    always_ff @(posedge clk) begin
        if (reset) begin
            {year,month,day,weekday,hour,minute,second} <= rtc_bcd;
            subticks <= 0;
        end else if (ce) begin
            if (reset_clock) begin
                {year,month,day,weekday,hour,minute,second} <= 56'h00010100000000;
                subticks <= 0;
            end else if (write_byte && (reg_no == 2 || (reg_no == 6 && byte_no < 3))) begin
                subticks <= 0;
                case (date_index)
                    0: year <= packet;
                    1: month <= packet & 8'h1f;
                    2: day <= packet & 8'h3f;
                    3: weekday <= packet & 8'h07;
                    4: hour <= hour_in;
                    5: minute <= packet & 8'h7f;
                    6: second <= packet & 8'h7f;
                    default: ;
                endcase
            end else if (tick) begin
                subticks <= 0;
                second <= second == 8'h59 ? 0 : inc(second);
                if (second == 8'h59) begin
                    minute <= minute == 8'h59 ? 0 : inc(minute);
                    if (minute == 8'h59) begin
                        hour <= hour == 8'h23 ? 0 : inc(hour);
                        if (hour == 8'h23) begin
                            weekday <= weekday == 6 ? 0 : weekday + 1'b1;
                            if (day == month_length(month,leap)) begin
                                day <= 1;
                                month <= month == 8'h12 ? 1 : inc(month);
                                if (month == 8'h12) year <= year == 8'h99 ? 0 : inc(year);
                            end else day <= inc(day);
                        end
                    end
                end
            end else subticks <= subticks + 1'b1;
        end
    end

    function automatic matches_alarm(input [23:0] alarm);
        matches_alarm = (!alarm[7] || alarm[6:0] == weekday[6:0]) &&
                        (!alarm[15] || alarm[14:8] == hour_out[6:0]) &&
                        (!alarm[23] || alarm[22:16] == minute[6:0]);
    endfunction
    logic check_alarm;
    wire per_minute = status2[3:0] == 2 || status2[3:0] == 3 ||
                      status2[3:0] == 6 || status2[3:0] == 7;
    wire event1 = check_alarm && (per_minute || (status2[3:0] == 4 && matches_alarm(alarm1)));
    wire event2 = check_alarm && status2[6] && matches_alarm(alarm2);
    assign irq = event1 || event2;
    always_ff @(posedge clk) begin
        if (reset || (ce && reset_clock)) begin
            status1 <= 3'd1;
            status2 <= 0;
            flags <= 0;
            alarm1 <= 0;
            alarm2 <= 0;
            adjustment <= 0;
            scratch <= 0;
            check_alarm <= 0;
        end else if (ce) begin
            check_alarm <= tick && second == 8'h59;
            if (received && !have_command && command == 8'h86) flags <= 0;
            if (event1) flags[0] <= 1;
            if (event2) flags[1] <= 1;
            if (write_byte) case (reg_no)
                0: status1 <= packet[3:1];
                1: if (byte_no < 3) alarm1[{byte_no[1:0],3'b000} +: 8] <= packet;
                3: adjustment <= packet;
                4: status2 <= packet;
                5: if (byte_no < 3) alarm2[{byte_no[1:0],3'b000} +: 8] <= packet;
                7: scratch <= packet;
                default: ;
            endcase
        end
    end
endmodule
