// SPDX-License-Identifier: GPL-3.0-or-later
// Platform Designer endpoint for a standalone DE25 DS. The existing
// minimal scanout and the session use the same 100 MHz peripheral clock.
// Only the HDMI pixel raster crosses clocks inside this component.
module fes_de25_nds #(
    parameter [127:0] BUILD_ID = 128'd0
) (
    input  wire clk_sys, reset_n, scanout_reset_n, window_reset_n, pixel_clk, pixel_reset_n,
    input  wire video_ready, stream_ready, clock_fault,
    output wire [23:0] video_rgb,
    output wire video_de, video_hs, video_vs,
    output wire signed [15:0] audio_left, audio_right,
    output wire exec_reset,

    // DS loader, input and status. Single-beat byte offsets, no mailbox.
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
    wire hdmi_vsync_toggle, hdmi_line16_toggle;
    // Each XRGB8888 lane contributes only its low 24 bits. Clear the
    // unused bytes before the 4096-entry FIFO so synthesis can drop them.
    wire [127:0] rgb_data = avm_readdata & {4{32'h00ff_ffff}};
    fes_de25_min_scanout #(.BUILD_ID(BUILD_ID)) display (
        .clk_sys, .reset_n(scanout_reset_n), .pixel_clk, .pixel_reset_n,
        .display_ready(video_ready), .stream_ready, .clock_fault, .crop_960(1'b0),
        .address(scanout_address), .read(scanout_read), .write(scanout_write),
        .byteenable(scanout_byteenable), .writedata(scanout_writedata),
        .readdata(scanout_readdata), .readdatavalid(scanout_readdatavalid),
        .writeresponsevalid(scanout_writeresponsevalid), .response(scanout_response),
        .waitrequest(scanout_waitrequest),
        .avm_address, .avm_burstcount, .avm_read, .avm_byteenable,
        .avm_waitrequest, .avm_readdata(rgb_data), .avm_readdatavalid, .avm_response,
        .video_rgb, .video_de, .video_hs, .video_vs, .hdmi_vsync_toggle, .hdmi_line16_toggle,
        .scanout_running(), .scanout_drained(), .scanout_pending(),
        .scanout_sequence(), .scanout_underflows(), .scanout_errors()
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
    assign exec_reset = !reset_n || axi_reset || !running || !grant_valid ||
                        !memory_ready || memory_fault;
    nds_session session (
        .clk(clk_sys), .reset(!reset_n), .axi_reset, .memory_ready, .pause(1'b0),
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
