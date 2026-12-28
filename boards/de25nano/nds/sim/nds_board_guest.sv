// SPDX-License-Identifier: GPL-3.0-or-later
// Keep the session bench loader, AXI and HPS bus names. Observe guest
// outputs without adding debug ports to the deployable component.
module nds_board_guest (
    input  logic clk, reset, axi_reset, memory_ready,
    input  logic avs_read, avs_write,
    input  logic [5:0] avs_address,
    input  logic [31:0] avs_writedata,
    input  logic [3:0] avs_byteenable,
    output logic avs_waitrequest, avs_readdatavalid, avs_writeresponsevalid,
    output logic [1:0] avs_response,
    output logic [31:0] avs_readdata,
    output logic running, loaded, drained, memory_fault,

    output logic sample_valid,
    output logic signed [15:0] left, right,
    output logic pixel_valid,
    output logic [7:0] pixel_x, pixel_y,
    output logic [14:0] top_rgb, bottom_rgb,
    output logic [1:0] fault, unmapped,
    output logic guest_ce,

    output logic [29:0] axi_araddr, axi_awaddr,
    output logic [7:0] axi_arlen, axi_awlen,
    output logic axi_arvalid, axi_awvalid, axi_wvalid, axi_wlast,
    input  logic axi_arready, axi_awready, axi_wready,
    output logic [255:0] axi_wdata,
    output logic [31:0] axi_wstrb,
    input  logic axi_bvalid, axi_rvalid, axi_rlast,
    input  logic [1:0] axi_bresp, axi_rresp,
    input  logic [255:0] axi_rdata,
    output logic axi_bready, axi_rready,

    // The test drives one reset epoch into the scanout's async beacon
    // reset and synchronous crop register, matching the board bridge.
    /* verilator lint_off SYNCASYNCNET */
    input  logic window_reset_n,
    /* verilator lint_on SYNCASYNCNET */
    input  logic [5:0] window_address,
    input  logic window_read, window_write,
    input  logic [3:0] window_byteenable,
    input  logic [31:0] window_writedata,
    output logic [31:0] window_readdata,
    output logic window_readdatavalid, window_writeresponsevalid, window_waitrequest,
    output logic [1:0] window_response,
    output logic grant_valid,
    output logic fault_no_grant, fault_outside, window_idle,
    output logic [31:0] win_address,
    output logic [7:0] win_burstcount,
    output logic win_read, win_write,
    output logic [127:0] win_writedata,
    output logic [15:0] win_byteenable,
    input  logic win_waitrequest, win_writeresponsevalid,
    input  logic pixel_clk, audio_clk, clock_fault, video_ready, stream_ready,
    input  logic [4:0] computer_address,
    input  logic computer_read, computer_write,
    input  logic [31:0] computer_writedata,
    output logic [31:0] computer_readdata,
    output logic computer_readdatavalid, computer_writeresponsevalid, computer_waitrequest,
    output logic [1:0] computer_response,
    input  logic [6:0] scanout_address,
    input  logic scanout_read, scanout_write,
    input  logic [31:0] scanout_writedata,
    output logic [31:0] scanout_readdata,
    output logic scanout_readdatavalid, scanout_writeresponsevalid, scanout_waitrequest,
    output logic [1:0] scanout_response,
    output logic [31:0] avm_address,
    output logic [6:0] avm_burstcount,
    output logic avm_read,
    output logic [15:0] avm_byteenable,
    input  logic avm_waitrequest,
    input  logic [127:0] avm_readdata,
    input  logic avm_readdatavalid,
    output logic [23:0] video_rgb,
    output logic video_de, video_vs, video_hs, exec_reset,
    output logic ddram_clk, HDMI_MCLK, HDMI_SCLK, HDMI_LRCLK, HDMI_I2S,
    output logic beacon_valid,
    output logic [31:0] beacon_word
);
    fes_de25_nds #(.BUILD_ID(128'hfedcba9876543210aaccddf088774411)) dut (
        .clk_sys(clk), .reset_n(!reset), .scanout_reset_n(window_reset_n),
        .window_reset_n, .pixel_reset_n(window_reset_n),
        .loader_address(avs_address), .loader_read(avs_read), .loader_write(avs_write),
        .loader_writedata(avs_writedata), .loader_byteenable(avs_byteenable),
        .loader_waitrequest(avs_waitrequest), .loader_readdata(avs_readdata),
        .loader_readdatavalid(avs_readdatavalid), .loader_writeresponsevalid(avs_writeresponsevalid),
        .loader_response(avs_response), .audio_left(left), .audio_right(right),
        .win_readdata('0), .win_readdatavalid(1'b0), .win_response(2'b0),
        .computer_byteenable(4'hf), .scanout_byteenable(4'hf), .avm_response(2'b0), .*
    );
    fes_de25_machine_audio serial (
        .source_clk(ddram_clk), .audio_clk, .locked(!reset), .hold(exec_reset), .fault(clock_fault),
        .left_sample(left), .right_sample(right), .*
    );
    // Independent unsigned phase model. Check the enable before any
    // memory stalls, including the first cycle after either kind of pause.
    logic [27:0] phase;
    wire [27:0] total = phase + 28'd67027964;
    always @(posedge clk) begin
        if (dut.session.hold) phase <= 0;
        else if (dut.session.active)
            phase <= total >= 28'd100000000 ? total - 28'd100000000 : total;
        if (!reset && !axi_reset)
            assert (dut.session.ce == (dut.session.active && total >= 28'd100000000));
    end

    always @(posedge clk) begin
        // This guest is driven only through touch. No stale HID snapshot.
        if (!reset && running) assert (dut.hid == 0);
        if (!reset && !axi_reset && sample_valid)
            assert ({left,right} == {dut.session.native_left,dut.session.native_right});
        if (!reset && !axi_reset && !sample_valid && !dut.session.active)
            assert ({left,right} == 0);
    end
    assign running = dut.session.running;
    assign loaded = dut.session.loaded;
    assign drained = dut.session.drained;
    assign memory_fault = dut.session.memory_fault;
    assign sample_valid = dut.session.sample_valid;
    assign pixel_valid = dut.session.pixel_valid;
    assign pixel_x = dut.session.pixel_x;
    assign pixel_y = dut.session.pixel_y;
    assign top_rgb = dut.session.top_rgb;
    assign bottom_rgb = dut.session.bottom_rgb;
    assign fault = dut.session.fault;
    assign unmapped = dut.session.unmapped;
    assign guest_ce = dut.session.guest_ce;
    assign grant_valid = dut.session.grant_valid;
    assign fault_no_grant = dut.session.fault_no_grant;
    assign fault_outside = dut.session.fault_outside;
    assign window_idle = dut.session.window_idle;
    assign beacon_valid = dut.session.beacon_valid;
    assign beacon_word = dut.session.beacon_word;
endmodule
