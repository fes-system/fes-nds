// SPDX-License-Identifier: GPL-3.0-or-later
// Platform Designer endpoint for a standalone DE25 DS. The existing
// minimal scanout and the session use the same 100 MHz peripheral clock.
// Only the HDMI pixel raster crosses clocks inside this component.
`include "fes_application.vh"
module fes_de25_nds #(
    parameter [127:0] BUILD_ID = 128'd0
) (
    input  wire clk_sys, reset_n, scanout_reset_n, window_reset_n, pixel_clk, pixel_reset_n,
    input  wire video_ready, stream_ready, clock_fault,
    output wire [23:0] video_rgb,
    output wire video_de, video_hs, video_vs,
    output wire signed [15:0] audio_left, audio_right,
    output wire exec_reset,

    // Shared DE25 computer transport. All command logic uses clk_sys.
    input  wire [4:0] computer_address,
    input  wire computer_read, computer_write,
    input  wire [3:0] computer_byteenable,
    input  wire [31:0] computer_writedata,
    output wire [31:0] computer_readdata,
    output wire computer_readdatavalid, computer_writeresponsevalid, computer_waitrequest,
    output wire [1:0] computer_response,

    // DS loader, input and status. Single-beat byte offsets.
    input  wire [5:0] loader_address,
    input  wire loader_read, loader_write,
    input  wire [3:0] loader_byteenable,
    input  wire [31:0] loader_writedata,
    output wire [31:0] loader_readdata,
    output wire loader_readdatavalid, loader_writeresponsevalid, loader_waitrequest,
    output wire [1:0] loader_response,

    // The scanout guard owns the upper half of the 256-byte aperture.
    input  wire [6:0] scanout_address,
    input  wire scanout_read, scanout_write,
    input  wire [3:0] scanout_byteenable,
    input  wire [31:0] scanout_writedata,
    output wire [31:0] scanout_readdata,
    output wire scanout_readdatavalid, scanout_writeresponsevalid, scanout_waitrequest,
    output wire [1:0] scanout_response,
    output wire [31:0] avm_address,
    output wire [6:0] avm_burstcount,
    output wire avm_read,
    output wire [15:0] avm_byteenable,
    input  wire avm_waitrequest,
    input  wire [127:0] avm_readdata,
    input  wire avm_readdatavalid,
    input  wire [1:0] avm_response,

    // Independent HPS grant and 128-bit FV56 + PCM2 writer.
    input  wire [5:0] window_address,
    input  wire window_read, window_write,
    input  wire [3:0] window_byteenable,
    input  wire [31:0] window_writedata,
    output wire [31:0] window_readdata,
    output wire window_readdatavalid, window_writeresponsevalid, window_waitrequest,
    output wire [1:0] window_response,
    output wire [31:0] win_address,
    output wire [7:0] win_burstcount,
    output wire win_read, win_write,
    output wire [127:0] win_writedata,
    output wire [15:0] win_byteenable,
    input  wire win_waitrequest,
    input  wire [127:0] win_readdata,
    input  wire win_readdatavalid, win_writeresponsevalid,
    input  wire [1:0] win_response,

    // Direct conduit to nds_emif at the board top. No HPS interconnect.
    output wire ddram_clk,
    input  wire axi_reset, memory_ready,
    output wire [29:0] axi_araddr, axi_awaddr,
    output wire [7:0] axi_arlen, axi_awlen,
    output wire axi_arvalid, axi_awvalid, axi_wvalid, axi_wlast,
    input  wire axi_arready, axi_awready, axi_wready,
    output wire [255:0] axi_wdata,
    output wire [31:0] axi_wstrb,
    input  wire axi_bvalid, axi_rvalid, axi_rlast,
    input  wire [1:0] axi_bresp, axi_rresp,
    input  wire [255:0] axi_rdata,
    output wire axi_bready, axi_rready
);
    assign ddram_clk = clk_sys;
    // Pixel-domain readiness crosses through the transport synchronizer.
    // Once initialized, HDMI can stream even while EDID is being refreshed.
    logic video_initialized = 0;
    (* preserve, dont_merge *) logic video_ready_source = 0;
    always_ff @(posedge pixel_clk) begin
        if (!pixel_reset_n) video_initialized <= 0;
        else if (video_ready) video_initialized <= 1;
        video_ready_source <= pixel_reset_n && stream_ready && (video_ready || video_initialized);
    end

    wire [31:0] gpo, gpi;
    wire transport_ready, transport_fault, gp_hold;
    fes_de25_computer_transport transport (
        .clk(clk_sys), .reset_n, .video_ready(video_ready_source),
        .address(computer_address), .read(computer_read), .write(computer_write),
        .byteenable(computer_byteenable), .writedata(computer_writedata),
        .readdata(computer_readdata), .readdatavalid(computer_readdatavalid),
        .writeresponsevalid(computer_writeresponsevalid), .response(computer_response),
        .waitrequest(computer_waitrequest), .gpo, .gpi, .transport_ready, .faulted(transport_fault)
    );
    wire execution_hold = gp_hold || !transport_ready;
    wire [143:0] hid;
    wire [15:0] ports;
    wire display_request, display_response_valid, display_response_error, display_quiesced;
    wire [6:0] display_opcode;
    wire [7:0] display_index;
    wire [15:0] display_argument, display_response_data;
    fes_computer_mailbox_core #(
        .ENABLE_KEYBOARD(1), .ENABLE_PORTS(1), .ENABLE_AUDIO(1),
        .ENABLE_SESSION_DISPLAY(1), .ENABLE_HPS_DDR_WINDOW(1)
    ) mailbox_core (
        .clk(clk_sys), .gpo, .gpi, .build_id(BUILD_ID), .exec_reset(gp_hold),
        .keyboard_rows(hid), .controller_buttons(ports),
        .mouse_valid(), .mouse_dx(), .mouse_dy(), .mouse_buttons(), .mouse_ready(1'b0),
        .media_write_addr(), .media_write_data(), .media_write_enable(), .media_write_unit(),
        .media_write_ready(1'b0), .media_write_busy(1'b0), .media_changed(1'b0), .media_reset(1'b0),
        .media_frozen(), .media_read_req(), .media_read_addr(),
        .media_read_ready(1'b0), .media_read_data(8'd0),
        .save_ready(1'b0), .save_busy(1'b0), .save_size(15'd0),
        .unit0_state(), .unit0_size(), .unit1_state(), .unit1_size(),
        .display_request, .display_opcode, .display_index, .display_argument,
        .display_response_valid, .display_response_error, .display_response_data, .display_quiesced,
        .storage_request(), .storage_opcode(), .storage_index(), .storage_argument(),
        .storage_response_valid(1'b0), .storage_response_error(1'b0), .storage_response_data(16'd0),
        .execution_accepted()
    );

    // Both independent host pads may drive the same handheld. USB HID
    // uses Z X Backspace Enter, arrows, W Q A S, L for lid closed
    // and M for simulated microphone input.
    wire [7:0] pad = ports[7:0] | ports[15:8];
    wire [13:0] computer_keys =
        {hid[16], hid[15], hid[22], hid[4], hid[20], hid[26], hid[81], hid[82],
         hid[80], hid[79], hid[40], hid[42], hid[27], hid[29]} |
        {6'b0, pad[1], pad[0], pad[2], pad[3], pad[7], pad[6], pad[5], pad[4]};

    wire hdmi_vsync_toggle, hdmi_line16_toggle;
    // Each XRGB8888 lane contributes only its low 24 bits. Clear the
    // unused bytes before the 4096-entry FIFO so synthesis can drop them.
    wire [127:0] rgb_data = avm_readdata & {4{32'h00ff_ffff}};
    // The FES CPU HDMI worker selects full-width or tightly packed
    // 960-pixel scanout. Both the GP endpoint and scanner use clk_sys.
    // The kernel retains exclusive control of actual frame submission.
    wire presenter = display_request && display_opcode == 7'(`FES_APPLICATION_OPCODE_MENU_CONTROL)
                     && display_index == 1;
    wire presenter_invalid = display_argument != 0 &&
                             (display_argument[15:3] != 0 || !display_argument[0]);
    wire [15:0] presenter_result = presenter_invalid ? 16'(`FES_APPLICATION_ERROR_INVALID_ARGUMENT) :
        (display_argument != 0 && display_quiesced) ? 16'(`FES_APPLICATION_ERROR_INVALID_STATE) : 0;
    wire plane_valid, plane_error;
    wire [15:0] plane_data;
    assign display_response_valid = presenter || plane_valid;
    assign display_response_error = presenter ? |presenter_result : plane_error;
    assign display_response_data = presenter ? presenter_result : plane_data;
    logic crop_960;
    always_ff @(posedge clk_sys) begin
        if (!scanout_reset_n || display_quiesced) crop_960 <= 0;
        else if (presenter && !presenter_invalid) crop_960 <= display_argument[2];
    end

    // Report the shared CPU HDMI worker's existing 4:3 viewport.
    fes_de25_min_session_display #(
        .BUILD_ID(BUILD_ID), .PICTURE_LEFT(16'd160), .PICTURE_TOP(16'd0),
        .PICTURE_WIDTH(16'd960), .PICTURE_HEIGHT(16'd720)
    ) display (
        .machine_clk(clk_sys), .exec_reset(gp_hold),
        .request(display_request && !presenter), .opcode(display_opcode), .index(display_index),
        .argument(display_argument), .response_valid(plane_valid),
        .response_error(plane_error), .response_data(plane_data),
        .quiesced_sys(display_quiesced), .video(), .ui_active(), .locked(), .faulted(),
        .clk_sys, .reset_n(scanout_reset_n), .pixel_clk, .pixel_reset_n,
        .display_ready(video_ready), .stream_ready, .clock_fault(clock_fault || transport_fault), .crop_960,
        .address(scanout_address), .read(scanout_read), .write(scanout_write),
        .byteenable(scanout_byteenable), .writedata(scanout_writedata),
        .readdata(scanout_readdata), .readdatavalid(scanout_readdatavalid),
        .writeresponsevalid(scanout_writeresponsevalid), .response(scanout_response),
        .waitrequest(scanout_waitrequest),
        .avm_address, .avm_burstcount, .avm_read, .avm_byteenable,
        .avm_waitrequest, .avm_readdata(rgb_data), .avm_readdatavalid, .avm_response,
        .video_rgb, .video_de, .video_hs, .video_vs, .hdmi_vsync_toggle, .hdmi_line16_toggle
    );

    // Reconstruct the FES raster beacon from the two pixel-domain
    // toggles. The first active-line event in each frame is line zero.
    (* preserve, async_reg = "true", altera_attribute = "-name SYNCHRONIZER_IDENTIFICATION FORCED_IF_ASYNCHRONOUS" *)
    logic [1:0] hdmi_vsync_sync = 0, hdmi_line16_sync = 0;
    logic vsync_seen, line16_seen, beacon_valid;
    logic [21:0] beacon_frame;
    logic [9:0] beacon_v;
    always_ff @(posedge clk_sys) begin
        hdmi_vsync_sync <= {hdmi_vsync_sync[0], hdmi_vsync_toggle};
        hdmi_line16_sync <= {hdmi_line16_sync[0], hdmi_line16_toggle};
    end
    always_ff @(posedge clk_sys or negedge scanout_reset_n) begin
        if (!scanout_reset_n) begin
            vsync_seen <= 0;
            line16_seen <= 0;
            beacon_valid <= 0;
            beacon_frame <= 0;
            beacon_v <= 725;
        end else begin
            vsync_seen <= hdmi_vsync_sync[1];
            line16_seen <= hdmi_line16_sync[1];
            beacon_valid <= 1'b0;
            if (hdmi_vsync_sync[1] != vsync_seen) begin
                beacon_frame <= beacon_frame + 1'b1;
                beacon_v <= 725;
                beacon_valid <= 1'b1;
            end else if (hdmi_line16_sync[1] != line16_seen) begin
                beacon_v <= beacon_v >= 720 ? 10'd0 : beacon_v + 10'd16;
                beacon_valid <= 1'b1;
            end
        end
    end

    // The grant, writer and both ends of the window bridge share one
    // reset epoch. First HDMI lock releases it. Later HDMI loss does
    // not reset the bridge or abandon a write awaiting its response.
    wire window_wait, running, grant_valid, memory_fault;
    assign window_waitrequest = !window_reset_n || window_wait;
    assign exec_reset = execution_hold || !reset_n || axi_reset || !running || !grant_valid ||
                        !memory_ready || memory_fault;
    nds_session session (
        .clk(clk_sys), .reset(!reset_n), .axi_reset, .memory_ready, .pause(1'b0), .execution_hold, .computer_keys,
        .avs_burstcount(1'b1), .avs_address(loader_address),
        .avs_read(loader_read), .avs_write(loader_write),
        .avs_writedata(loader_writedata), .avs_byteenable(loader_byteenable),
        .avs_waitrequest(loader_waitrequest), .avs_readdata(loader_readdata),
        .avs_readdatavalid(loader_readdatavalid), .avs_writeresponsevalid(loader_writeresponsevalid),
        .avs_response(loader_response), .running, .memory_fault, .loaded(), .drained(),
        .left(audio_left), .right(audio_right), .sample_valid(),
        .pixel_valid(), .pixel_x(), .pixel_y(), .top_rgb(), .bottom_rgb(),
        .fault(), .unmapped(), .pc(), .guest_ce(),
        .axi_araddr, .axi_awaddr, .axi_arlen, .axi_awlen,
        .axi_arvalid, .axi_awvalid, .axi_wvalid, .axi_wlast,
        .axi_arready, .axi_awready, .axi_wready, .axi_wdata, .axi_wstrb,
        .axi_bvalid, .axi_rvalid, .axi_rlast, .axi_bresp, .axi_rresp, .axi_rdata,
        .axi_bready, .axi_rready,
        .window_reset_n, .window_address, .window_read, .window_write,
        .window_byteenable, .window_writedata, .window_readdata, .window_readdatavalid,
        .window_writeresponsevalid, .window_waitrequest(window_wait), .window_response,
        .grant_valid, .beacon_valid, .beacon_word({beacon_frame, beacon_v}),
        .fault_port(), .fault_no_grant(), .fault_outside(), .window_idle(),
        .win_address, .win_burstcount, .win_read, .win_write, .win_writedata,
        .win_byteenable, .win_waitrequest, .win_writeresponsevalid
    );
    // The shared capture master issues writes only and counts their responses.
    wire _unused = &{1'b0, win_readdata, win_readdatavalid, win_response};
endmodule
