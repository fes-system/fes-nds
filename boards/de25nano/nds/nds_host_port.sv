// SPDX-License-Identifier: GPL-3.0-or-later
// A 64-byte Avalon-MM slave for a single-beat host clock bridge. The
// machine and this port share one clock. Only the loader accesses Bank B.
`include "generated/fes_de25_nds_loader.vh"
module nds_host_port (
    output logic [10:0] diag_index,
    input  logic clk, reset,
    input  logic [5:0] avs_address,
    input  logic avs_read, avs_write, avs_burstcount,
    input  logic [31:0] avs_writedata,
    input  logic [3:0] avs_byteenable,
    output logic avs_waitrequest, avs_readdatavalid, avs_writeresponsevalid,
    output logic [31:0] avs_readdata,
    output logic [1:0] avs_response,

    output logic host_read, host_write, host_stop,
    output logic [31:0] host_address, host_writedata,
    output logic [3:0] host_byteenable,
    input  logic host_waitrequest, host_readdatavalid, host_error,
    input  logic [31:0] host_readdata,

    output logic [55:0] rtc_bcd,
    output logic signed [11:0] mic_sample,
    output logic [11:0] keys, touch_x, touch_y,
    output logic pen_down, lid_closed,
    // Keep the host pause request at its readback register. The
    // session uses the same bit to gate progress on the user clock.
    (* altera_attribute = "-name ALLOW_REGISTER_RETIMING OFF" *)
    output logic pause,
    input  logic drained, window_idle, grant_valid, running, memory_fault,
    input  logic [63:0] pc
);
    localparam logic [1:0] IDLE=0, ISSUE=1, REPLY=2;
    logic [1:0] state;
    logic reading, increment;
    // Keep STOP at the port boundary shared by host writes and reset.
    (* altera_attribute = "-name ALLOW_REGISTER_RETIMING OFF" *)
    logic stopping;
    logic [31:0] cursor, time_low, local_data;
    logic writable;
    wire [31:0] data = avs_writedata;
    wire [31:0] offset = {26'd0,avs_address};
    wire indirect = offset == `FES_DE25_NDS_LOADER_DATA_OFFSET;
    wire forward = offset <= `FES_DE25_NDS_LOADER_PROGRESS_OFFSET || indirect;
    wire malformed = avs_read == avs_write || !avs_burstcount || |avs_address[1:0] ||
                     avs_byteenable == 0 || (indirect && cursor[31:30] != 2'b01);
    wire fail = host_error || host_readdatavalid != reading;
    assign avs_waitrequest = reset || state != IDLE;
    assign host_read = !reset && state == ISSUE && reading;
    assign host_write = !reset && state == ISSUE && !reading && !stopping;
    // STOP reaches every guest reset and clock enable. Decode it on
    // acceptance, then hold it as its own request until AXI drains.
    assign host_stop = !reset && stopping;

    // Neither a programmed cursor nor an increment at the end of the
    // aperture may alias the loader's command registers.
    always_comb begin
        writable = 0;
        case (offset)
            `FES_DE25_NDS_LOADER_CURSOR_OFFSET: begin
                local_data = cursor;
                writable = data[31:30] == 2'b01 && data[1:0] == 0;
            end
            `FES_DE25_NDS_LOADER_KEYS_OFFSET: begin
                local_data = {18'd0,pause,lid_closed,keys};
                writable = data[31:14] == 0;
            end
            `FES_DE25_NDS_LOADER_TOUCH_OFFSET: begin
                local_data = {pen_down,3'd0,touch_y,4'd0,touch_x};
                writable = {data[30:28],data[15:12]} == 0;
            end
            `FES_DE25_NDS_LOADER_MIC_OFFSET: begin
                local_data = {20'd0,mic_sample};
                writable = data[31:12] == 0;
            end
            `FES_DE25_NDS_LOADER_SESSION_STATUS_OFFSET:
                local_data = {27'd0,memory_fault,running,grant_valid,window_idle,drained};
            `FES_DE25_NDS_LOADER_RTC_LOW_OFFSET: begin local_data = time_low; writable = 1; end
            `FES_DE25_NDS_LOADER_RTC_HIGH_OFFSET: begin
                local_data = {8'd0,rtc_bcd[55:32]};
                writable = data[31:24] == 0;
            end
            `FES_DE25_NDS_LOADER_ARM9_PC_OFFSET: local_data = pc[31:0];
            `FES_DE25_NDS_LOADER_ARM7_PC_OFFSET: local_data = pc[63:32];
            default: local_data = '1;
        endcase
    end
    // A read of the diagnostic status rewinds the frozen event stream.
    always_ff @(posedge clk) begin
        if (reset || !running) diag_index <= 0;
        else if (state == IDLE && avs_read && !malformed) begin
            if (offset == 56) diag_index <= 0;
            if (offset == 60 && pc[31:24] == 8'hdb) diag_index <= {1'b0,diag_index[9:0]+1'b1};
        end
    end
    wire local_error = avs_write && (!writable || avs_byteenable != 4'hf);
    always_ff @(posedge clk) begin
        avs_readdatavalid <= 0;
        avs_writeresponsevalid <= 0;
        avs_response <= 0;
        if (reset) begin
            state <= IDLE;
            stopping <= 0;
            cursor <= `FES_DE25_NDS_LOADER_RAM_BASE;
            keys <= 0;
            lid_closed <= 0;
            pause <= 0;
            touch_x <= 0;
            touch_y <= 0;
            pen_down <= 0;
            mic_sample <= 0;
            time_low <= 0;
            rtc_bcd <= 0;
        end else case (state)
            IDLE: if (avs_read || avs_write) begin
                if (!malformed && forward) begin
                    host_address <= indirect ? cursor : offset;
                    host_byteenable <= avs_byteenable;
                    host_writedata <= data;
                    increment <= indirect;
                    reading <= avs_read;
                    stopping <= avs_write && &avs_byteenable &&
                                offset == `FES_DE25_NDS_LOADER_CMD_OFFSET &&
                                data == `FES_DE25_NDS_LOADER_CMD_STOP;
                    state <= ISSUE;
                end else begin
                    avs_readdatavalid <= avs_read;
                    avs_writeresponsevalid <= !avs_read;
                    avs_readdata <= malformed ? '1 : local_data;
                    if (malformed || local_error) avs_response <= 2;
                    else if (avs_write) case (offset)
                        `FES_DE25_NDS_LOADER_CURSOR_OFFSET: cursor <= data;
                        `FES_DE25_NDS_LOADER_KEYS_OFFSET: {pause,lid_closed,keys} <= data[13:0];
                        `FES_DE25_NDS_LOADER_TOUCH_OFFSET:
                            {pen_down,touch_y,touch_x} <= {data[31],data[27:16],data[11:0]};
                        `FES_DE25_NDS_LOADER_MIC_OFFSET: mic_sample <= data[11:0];
                        `FES_DE25_NDS_LOADER_RTC_LOW_OFFSET: time_low <= data;
                        `FES_DE25_NDS_LOADER_RTC_HIGH_OFFSET: rtc_bcd <= {data[23:0],time_low};
                        default: ;
                    endcase
                end
            end
            ISSUE: if (!host_waitrequest) begin
                stopping <= 0;
                state <= REPLY;
            end
            // STOP and stores may have failed while draining. Wait for
            // the registered response before acknowledging or advancing.
            REPLY: begin
                avs_readdatavalid <= reading;
                avs_writeresponsevalid <= !reading;
                avs_readdata <= fail ? '1 : host_readdata;
                if (fail) avs_response <= 2;
                else if (increment) cursor <= cursor + 32'd4;
                state <= IDLE;
            end
            default: state <= IDLE;
        endcase
    end
endmodule
