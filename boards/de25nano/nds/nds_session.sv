// SPDX-License-Identifier: GPL-3.0-or-later
// DE25 user-side integration. Clock, calibration, host routing and grants
// come from the surrounding shell. The Bank B and HPS memory ports are
// independent. Addresses on both external ports here are byte addresses.
module nds_session (

    input  logic clk, reset, axi_reset, memory_ready, pause, execution_hold,
    input  logic [13:0] computer_keys,
    input  logic avs_read, avs_write, avs_burstcount,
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
    output logic [63:0] pc, // ARM7 above ARM9, as on the host port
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

    input  logic window_reset_n,
    input  logic [5:0] window_address,
    input  logic window_read, window_write,
    input  logic [3:0] window_byteenable,
    input  logic [31:0] window_writedata,
    output logic [31:0] window_readdata,
    output logic window_readdatavalid, window_writeresponsevalid, window_waitrequest,
    output logic [1:0] window_response,
    output logic grant_valid,
    input  logic beacon_valid,
    input  logic [31:0] beacon_word,
    output logic [2:0] fault_port,
    output logic fault_no_grant, fault_outside, window_idle,
    output logic [31:0] win_address,
    output logic [7:0] win_burstcount,
    output logic win_read, win_write,
    output logic [127:0] win_writedata,
    output logic [15:0] win_byteenable,
    input  logic win_waitrequest, win_writeresponsevalid
);
    // 67,027,964 master enables per 100,000,000 user clocks. AXI and
    // capture always run at the user clock. A pause consumes no guest time.
    // Store phase - 32,972,036. The sign bit alone selects the next
    // enable, so the low bits feed only the adder. The reachable range
    // [-32,972,036, 67,027,963] fits a signed 27-bit register.
    (* altera_attribute = "-name ALLOW_REGISTER_RETIMING OFF" *)
    logic signed [26:0] fraction;
    logic [63:0] clocks;
    logic p0_reset, p0_drained, idle;
    logic [31:0] grant_base;
    logic fault_clear;
    // Both sides of the common window controller use the same free-running
    // clock and reset epoch. A paused CPU still owns the DMA window.
    fes_de25_hps_window_control window_control (
        .clk_sys(clk), .reset_n(window_reset_n),
        .address(window_address), .read(window_read), .write(window_write),
        .byteenable(window_byteenable), .writedata(window_writedata),
        .readdata(window_readdata), .readdatavalid(window_readdatavalid),
        .writeresponsevalid(window_writeresponsevalid),
        .response(window_response), .waitrequest(window_waitrequest),
        .machine_clk(clk), .machine_reset_n(window_reset_n),
        .grant_valid, .grant_base, .fault_clear,
        .machine_held(!running), .machine_drained(drained && window_idle),
        .fault_port, .fault_no_grant, .fault_outside
    );
    logic host_read, host_write, host_stop, host_waitrequest, host_readdatavalid, host_error;
    logic [31:0] host_address, host_writedata, host_readdata;
    logic [3:0] host_byteenable;
    logic [55:0] rtc_bcd;
    logic signed [11:0] mic_sample;
    logic [11:0] keys, touch_x, touch_y;
    logic pen_down, lid_closed, user_pause;
    wire [10:0] diag_index;
    wire [63:0] diag_word, true_pc;
    assign pc = diag_word[31:24] == 8'hdb ? diag_word : true_pc;
    nds_host_port port (
        .diag_index,
        .clk, .reset(reset || axi_reset),
        .avs_read, .avs_write, .avs_burstcount, .avs_address, .avs_writedata,
        .avs_byteenable, .avs_waitrequest, .avs_readdatavalid, .avs_writeresponsevalid,
        .avs_response, .avs_readdata,
        .host_read, .host_write, .host_stop, .host_address, .host_writedata, .host_byteenable,
        .host_waitrequest, .host_readdatavalid, .host_error, .host_readdata,
        .rtc_bcd, .mic_sample, .keys, .touch_x, .touch_y, .pen_down, .lid_closed,
        .pause(user_pause), .drained, .window_idle, .grant_valid, .running,
        .memory_fault, .pc
    );
    // The control block samples held through three flops. CLEAR can
    // therefore still succeed just after RUN. Allow those three cycles
    // plus three for withdrawal to cross back before starting the writers.
    logic [5:0] started;
    // Keep grant history at this register. Retiming it into separate
    // block inputs splits the feedback and the guest hold condition.
    (* altera_attribute = "-name ALLOW_REGISTER_RETIMING OFF" *)
    logic armed;
    always_ff @(posedge clk) begin
        // A CLEAR and a new GRANT can both fit inside that interval.
        // Bind this run to the uninterrupted grant present at launch.
        // Once it drops, only a stopped machine can arm another run.
        if (reset || axi_reset || !grant_valid) armed <= 0;
        else if (!running) armed <= 1;
        if (reset || axi_reset || !running || !grant_valid) started <= 0;
        else started <= {started[4:0],1'b1};
    end
    wire hold = reset || axi_reset || execution_hold || !running || !memory_ready ||
                !grant_valid || !armed || !started[5] || memory_fault;
    wire active = !hold && !p0_reset && !pause && !user_pause;
    wire tick = !fraction[26];
    wire ce = active && tick;
    always_ff @(posedge clk) begin
        if (axi_reset) clocks <= 0;
        else clocks <= clocks + 1'd1;
        if (hold) fraction <= -27'sd32972036;
        else if (active) fraction <= fraction + (tick ? -27'sd32972036 : 27'sd67027964);
    end

    // Keep an arriving sample intact even if pause takes effect on
    // that edge. Silence the held HDMI pair while guest time is frozen.
    wire signed [15:0] native_left, native_right;
    assign left = active || sample_valid ? native_left : 16'sd0;
    assign right = active || sample_valid ? native_right : 16'sd0;

    // Match sim/machine.cpp. Advance even with M up, once per guest
    // audio sample. Pause and sleep stop samples, STOP restarts the seed.
    // Leave the loader's signed mic register independent and readable.
    logic [15:0] noise;
    logic blowing;
    always_ff @(posedge clk) begin
        if (hold) begin
            noise <= 16'hace1;
            blowing <= 0;
        end else begin
            if (sample_valid)
                noise <= (noise >> 1) ^ (noise[0] ? 16'hb400 : 16'd0);
            if (!computer_keys[13]) blowing <= 0;
            else if (sample_valid) blowing <= 1;
        end
    end
    wire signed [11:0] mic_input = blowing ? $signed(noise[11:0]) : mic_sample;

    nds_loader loader (
        .diag_index, .diag_word,
        .clk, .reset, .axi_reset, .ce, .memory_ready,
        // A late CLEAR after RUN still uses the grant-epoch interlock
        // above. Before RUN, reject an absent or unsynchronized grant.
        .execution_hold(execution_hold || (!running && !grant_valid)),
        .host_read, .host_write, .host_stop, .host_address, .host_writedata, .host_byteenable,
        .host_waitrequest, .host_readdatavalid, .host_error, .host_readdata,
        .running, .loaded, .rtc_bcd, .mic_sample(mic_input), .keys(keys | computer_keys[11:0]),
        .touch_x, .touch_y, .pen_down, .lid_closed(lid_closed || computer_keys[12]),
        .sample_valid, .left(native_left), .right(native_right),
        .pixel_valid, .pixel_x, .pixel_y, .top_rgb, .bottom_rgb,
        .fault, .unmapped, .pc(true_pc), .guest_ce, .drained, .memory_fault,
        .axi_araddr, .axi_awaddr, .axi_arlen, .axi_awlen,
        .axi_arvalid, .axi_awvalid, .axi_wvalid, .axi_wlast,
        .axi_arready, .axi_awready, .axi_wready, .axi_wdata, .axi_wstrb,
        .axi_bvalid, .axi_rvalid, .axi_rlast, .axi_bresp, .axi_rresp, .axi_rdata,
        .axi_bready, .axi_rready
    );

    logic [27:0] raw_address, p0_address;
    logic [7:0] raw_burstcount, p0_burstcount;
    logic raw_write, raw_waitrequest, p0_write, p0_waitrequest;
    logic [127:0] raw_writedata, p0_writedata;
    logic [15:0] raw_byteenable, p0_byteenable;
    nds_display display (
        .clk, .reset(p0_reset), .pixel_valid, .pixel_x, .pixel_y, .top_rgb, .bottom_rgb,
        .clocks, .beacon_valid, .beacon_word,
        .avm_address(raw_address), .avm_burstcount(raw_burstcount), .avm_write(raw_write),
        .avm_writedata(raw_writedata), .avm_byteenable(raw_byteenable), .avm_waitrequest(raw_waitrequest)
    );
    // The guest holds each native stereo pair until the next sample.
    // The shared writer samples that pair at 48 kHz on a 100 MHz clock.
    fes_de25_pcm_capture pcm (
        .clk, .reset(p0_reset), .clocks,
        .left_sample(active ? native_left : 16'sd0), .right_sample(active ? native_right : 16'sd0),
        .s_address(raw_address), .s_burstcount(raw_burstcount), .s_write(raw_write),
        .s_writedata(raw_writedata), .s_byteenable(raw_byteenable), .s_waitrequest(raw_waitrequest),
        .m_address(p0_address), .m_burstcount(p0_burstcount), .m_write(p0_write),
        .m_writedata(p0_writedata), .m_byteenable(p0_byteenable), .m_waitrequest(p0_waitrequest)
    );
    fes_de25_hps_window_capture window (
        .reset_n(window_reset_n), .hold, .grant_valid, .grant_base, .fault_clear,
        .fault_port, .fault_no_grant, .fault_outside,
        .p0_clk(clk), .p0_reset, .p0_drained, .p0_address, .p0_burstcount, .p0_waitrequest,
        .p0_write, .p0_writedata, .p0_byteenable,
        .win_address, .win_burstcount, .win_read, .win_write, .win_writedata, .win_byteenable,
        .win_waitrequest, .win_writeresponsevalid, .window_idle(idle)
    );
    assign window_idle = p0_reset && p0_drained && idle;
endmodule
