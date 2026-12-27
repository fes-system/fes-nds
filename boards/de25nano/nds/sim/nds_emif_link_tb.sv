// SPDX-License-Identifier: GPL-3.0-or-later
// Drive the stopped session through its 64-byte register slave. Only
// the controller is mocked. The real loader owns all Bank B requests.
module nds_emif_link_tb;
    logic clk = 0, clock50 = 0, ninit_done = 1, reset = 1;
    initial forever #5 clk = !clk;
    initial begin
        #2;
        forever #10 clock50 = !clock50;
    end
    wire cal_reset_n, axi_reset, memory_ready;
    fes_de25_top_reset board_reset (
        .clk(clock50), .ninit_done, .pll_locked(1'b1), .reset_n(cal_reset_n)
    );
    wire [29:0] axi_araddr, axi_awaddr;
    wire [7:0] axi_arlen, axi_awlen;
    wire axi_arvalid, axi_awvalid, axi_wvalid, axi_wlast, axi_bready, axi_rready;
    wire axi_arready, axi_awready, axi_wready, axi_bvalid, axi_rvalid, axi_rlast;
    wire [255:0] axi_wdata, axi_rdata;
    wire [31:0] axi_wstrb;
    wire [1:0] axi_bresp, axi_rresp;
    nds_emif bank_b (
        .ddram_clk(clk), .LPDDR4B_RZQ(1'b0), .LPDDR4B_REFCLK_p(1'b0),
        .LPDDR4B_CS_n(), .LPDDR4B_CA(), .LPDDR4B_CKE(), .LPDDR4B_DQ(),
        .LPDDR4B_DQS(), .LPDDR4B_DQS_n(), .LPDDR4B_DM(), .LPDDR4B_CK(),
        .LPDDR4B_CK_n(), .LPDDR4B_RESET_n(), .*
    );

    logic avs_read = 0, avs_write = 0;
    logic [5:0] avs_address;
    logic [31:0] avs_writedata;
    wire avs_waitrequest, avs_readdatavalid, avs_writeresponsevalid, running, guest_ce;
    wire [31:0] avs_readdata;
    wire [1:0] avs_response;
    nds_session session (
        .execution_hold(1'b0), .computer_keys('0), .pause(1'b0), .avs_burstcount(1'b1), .avs_byteenable(4'hf),
        .window_reset_n(!reset), .window_address('0), .window_read(1'b0), .window_write(1'b0),
        .window_byteenable('0), .window_writedata('0), .window_readdata(), .window_readdatavalid(),
        .window_writeresponsevalid(), .window_waitrequest(), .window_response(), .grant_valid(),
        .beacon_valid(1'b0), .beacon_word('0), .fault_port(), .fault_no_grant(), .fault_outside(),
        .window_idle(), .win_address(), .win_burstcount(), .win_read(), .win_write(),
        .win_writedata(), .win_byteenable(), .win_waitrequest(1'b0), .win_writeresponsevalid(1'b0),
        .loaded(), .drained(), .memory_fault(), .sample_valid(), .left(), .right(), .pixel_valid(),
        .pixel_x(), .pixel_y(), .top_rgb(), .bottom_rgb(), .fault(), .unmapped(), .pc(), .*
    );
    `define AXI(field) bank_b.bank.memory.emif_lpddr4b_s0_axi4_``field
    `define CAL(field) bank_b.bank.memory.emif_lpddr4b_s0_axi4lite_``field

    task automatic tick;
        @(posedge clk);
        #1;
        if (!bank_b.bank.memory.fabric100_clk || bank_b.bank.memory.control50_clk != clock50)
            $fatal(1, "controller clock");
        if (running || guest_ce) $fatal(1, "guest started while staging");
    endtask
    logic reading;
    task automatic request(input logic wr, input logic [5:0] addr, input logic [31:0] data);
        while (avs_waitrequest) tick();
        avs_address = addr;
        avs_writedata = data;
        avs_write = wr;
        reading = !wr;
        avs_read = reading;
        tick();
        avs_write = 0;
        avs_read = 0;
    endtask
    task automatic response(input logic error, input logic [31:0] data);
        while (!avs_readdatavalid && !avs_writeresponsevalid) tick();
        if (avs_readdatavalid !== reading || avs_writeresponsevalid !== !reading ||
            avs_response !== {error,1'b0} ||
            (avs_readdatavalid && avs_readdata !== (error ? '1 : data)))
            $fatal(1, "host offset %h response %h data %h", avs_address, avs_response, avs_readdata);
    endtask
    task automatic reg_word(input logic wr, input logic [5:0] addr, input logic [31:0] data);
        request(wr, addr, data);
        response(0, data);
    endtask

    // Last word of a 32-byte beat. Only the addressed lanes should move.
    localparam logic [31:0] CURSOR = 32'h4000_013c, WORD = 32'h5aed_3c18;
    logic [255:0] beat = 0;
    task automatic store(input logic data_first, withdraw, input logic [1:0] code);
        reg_word(1, 8, 32'h4c4f4144);
        reg_word(1, 'h18, CURSOR);
        request(1, 'h1c, WORD);
        while (!`AXI(awvalid) || !`AXI(wvalid)) tick();
        `AXI(awready) = !data_first;
        `AXI(wready) = data_first;
        `AXI(ctrl_ready_reset_n) = !withdraw;
        for (int i=0; i<2; i++) begin
            if (`AXI(awvalid) && (`AXI(awaddr) != 'h120 || `AXI(awlen) != 0))
                $fatal(1, "write address");
            if (`AXI(wready)) begin
                if (!`AXI(wlast) || `AXI(wstrb) != 32'hf0000000) $fatal(1, "write lanes");
                for (int b=0; b<32; b++)
                    if (`AXI(wstrb)[b]) beat[b*8+:8] = `AXI(wdata)[b*8+:8];
            end
            tick();
            `AXI(awready) = 0;
            `AXI(wready) = 0;
            if (i == 0) begin
                repeat (3) begin
                    if (axi_reset || memory_ready == withdraw || avs_writeresponsevalid ||
                        `AXI(awvalid) != data_first || `AXI(wvalid) == data_first)
                        $fatal(1, "lost split transaction");
                    tick();
                end
                `AXI(awready) = data_first;
                `AXI(wready) = !data_first;
            end
        end
        if (!`AXI(bready) || avs_writeresponsevalid) $fatal(1, "write before B");
        `AXI(bvalid) = 1;
        `AXI(bresp) = code;
        tick();
        `AXI(bvalid) = 0;
        response(withdraw || |code, 0);
        reg_word(0, 'h18, withdraw || |code ? CURSOR : CURSOR + 4);
        reg_word(0, 4, withdraw ? 'h14 : |code ? 'h15 : 'h31);
        `AXI(ctrl_ready_reset_n) = 1;
        tick();
    endtask

    task automatic load(input logic [1:0] code, input logic extra);
        reg_word(1, 8, 32'h4c4f4144);
        reg_word(1, 'h18, CURSOR);
        request(0, 'h1c, 0);
        while (!`AXI(arvalid)) tick();
        if (`AXI(araddr) != 'h120 || `AXI(arlen) != 0) $fatal(1, "read address");
        `AXI(arready) = 1;
        tick();
        `AXI(arready) = 0;
        `AXI(rvalid) = 1;
        `AXI(rresp) = code;
        `AXI(rdata) = beat;
        if (extra) begin
            `AXI(rlast) = 0;
            tick();
            if (!`AXI(rready) || avs_readdatavalid) $fatal(1, "early read completion");
        end
        `AXI(rlast) = 1;
        tick();
        `AXI(rvalid) = 0;
        response(extra || |code, WORD);
        reg_word(0, 'h18, extra || |code ? CURSOR : CURSOR + 4);
        reg_word(0, 4, extra || |code ? 'h15 : 'h31);
    endtask

    initial begin
        #5000;
        $fatal(1, "session timeout");
    end
    initial begin
        `CAL(arready) = 1;
        `CAL(rvalid) = 0;
        `CAL(rresp) = 0;
        `CAL(rdata) = 1;
        `AXI(ctrl_ready_reset_n) = 1;
        `AXI(awready) = 0;
        `AXI(wready) = 0;
        `AXI(bvalid) = 0;
        `AXI(arready) = 0;
        `AXI(rvalid) = 0;
        repeat (3) tick();
        ninit_done = 0;
        repeat (3) tick();
        reset = 0;
        tick();
        reg_word(0, 4, 'h10);
        wait (`CAL(arvalid));
        if (!`CAL(reset_n_reset_n) || `CAL(araddr) != 27'h5000400 ||
            {`CAL(awaddr),`CAL(awprot),`CAL(arprot),`CAL(awvalid),`CAL(wdata),
             `CAL(wstrb),`CAL(wvalid),`CAL(bready)} !== '0)
            $fatal(1, "calibration request");
        if ({`AXI(awburst),`AXI(arburst),`AXI(awsize),`AXI(arsize)} !== {2'b01,2'b01,3'd5,3'd5} ||
            {`AXI(awid),`AXI(arid),`AXI(awlock),`AXI(arlock),`AXI(awqos),`AXI(arqos),
             `AXI(awuser),`AXI(aruser),`AXI(awprot),`AXI(arprot)} !== '0)
            $fatal(1, "AXI burst or sidebands");
        wait (`CAL(rready));
        `CAL(rvalid) = 1;
        @(posedge clock50);
        #1;
        `CAL(rvalid) = 0;
        repeat (3) tick();
        reg_word(0, 4, 'h11);
        reg_word(1, 12, 512);
        store(0, 0, 0);
        // A warm reset must retain calibration and the controller epoch.
        reset = 1;
        repeat (2) begin
            tick();
            if (axi_reset || !memory_ready) $fatal(1, "warm reset reached Bank B");
        end
        reset = 0;
        tick();
        reg_word(0, 4, 'h11);
        load(0, 0);
        load(2, 0);
        load(0, 1);
        store(1, 0, 3);
        store(0, 1, 0);
        store(1, 1, 0);
        load(0, 0);
        $display("PASS stopped host through Bank B, warm reset, readback, errors, RLAST and split writes");
        $finish;
    end
    `undef AXI
    `undef CAL
endmodule
