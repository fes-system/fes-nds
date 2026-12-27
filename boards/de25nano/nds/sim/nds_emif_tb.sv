// SPDX-License-Identifier: GPL-3.0-or-later
// Independent 50 and 100 MHz edges. Only the vendor controller is mocked.
module nds_emif_tb;
    logic clock50 = 0, ddram_clk = 0, ninit_done = 1, board_ok = 1;
    wire cal_reset_n, axi_reset, memory_ready;
    logic run_ddram = 1;
    initial forever begin
        #5;
        if (run_ddram) ddram_clk = !ddram_clk;
    end
    initial begin
        #2;
        forever #10 clock50 = !clock50;
    end
    fes_de25_top_reset board_reset (
        .clk(clock50), .ninit_done, .pll_locked(board_ok), .reset_n(cal_reset_n)
    );

    logic [29:0] axi_araddr, axi_awaddr;
    logic [7:0] axi_arlen, axi_awlen;
    logic axi_arvalid, axi_awvalid, axi_wvalid, axi_wlast, axi_bready, axi_rready;
    wire axi_arready, axi_awready, axi_wready, axi_bvalid, axi_rvalid, axi_rlast;
    logic [255:0] axi_wdata;
    logic [31:0] axi_wstrb;
    wire [1:0] axi_bresp, axi_rresp;
    wire [255:0] axi_rdata;
    wire LPDDR4B_CS_n, LPDDR4B_CKE, LPDDR4B_CK, LPDDR4B_CK_n, LPDDR4B_RESET_n;
    wire [5:0] LPDDR4B_CA;
    wire [31:0] LPDDR4B_DQ;
    wire [3:0] LPDDR4B_DQS, LPDDR4B_DQS_n, LPDDR4B_DM;
    logic LPDDR4B_RZQ, LPDDR4B_REFCLK_p;
    nds_emif dut (.*);

    `define AXI(field) dut.bank.memory.emif_lpddr4b_s0_axi4_``field
    `define CAL(field) dut.bank.memory.emif_lpddr4b_s0_axi4lite_``field

    task automatic user_tick(input logic ready);
        @(posedge ddram_clk);
        #1;
        if (memory_ready !== ready) $fatal(1, "unexpected memory_ready at %t", $time);
        if (!dut.bank.memory.fabric100_clk || axi_reset !== !dut.bank.memory.reset_reset_n)
            $fatal(1, "wrong AXI reset or clock");
    endtask

    task automatic cal_tick;
        @(posedge clock50);
        #1;
        if (!dut.bank.memory.control50_clk || `CAL(reset_n_reset_n) !== cal_reset_n)
            $fatal(1, "wrong calibration reset or clock");
    endtask

    task automatic release_port;
        ninit_done = 0;
        user_tick(0);
        if (!axi_reset) $fatal(1, "early AXI release");
        user_tick(0);
        if (axi_reset) $fatal(1, "late AXI release");
        wait (cal_reset_n);
        #1;
    endtask

    // Delay both channels. A bad response must never end the polling loop.
    task automatic reply(input logic [1:0] resp, input logic [31:0] status,
                         input logic held = 0);
        wait (`CAL(arvalid));
        repeat (3) begin
            cal_tick();
            if (!`CAL(arvalid) || `CAL(araddr) != 27'h5000400 || `CAL(rready) ||
                memory_ready || axi_reset !== held) $fatal(1, "stalled calibration address");
        end
        `CAL(arready) = 1;
        cal_tick();
        `CAL(arready) = 0;
        repeat (2) begin
            cal_tick();
            if (`CAL(arvalid) || !`CAL(rready) || memory_ready || axi_reset !== held)
                $fatal(1, "stalled calibration read");
        end
        `CAL(rdata) = status;
        `CAL(rresp) = resp;
        `CAL(rvalid) = 1;
        cal_tick();
        `CAL(rvalid) = 0;
        if (`CAL(rready) || memory_ready) $fatal(1, "premature calibration");
    endtask

    // Exercise every response code and independent channel backpressure.
    task automatic check_wires;
        for (int i=0; i<64; i++) begin
            axi_awaddr = 30'h2ab4_1200; axi_awlen = 8'h35;
            axi_araddr = 30'h1987_6520; axi_arlen = 8'ha7;
            axi_awvalid = i[0]; axi_wvalid = i[1]; axi_wlast = i[2]; axi_arvalid = i[3];
            axi_bready = i[4]; axi_rready = i[5];
            axi_wstrb = 32'hf008_c57a;
            for (int j=0; j<8; j++) begin
                axi_wdata[32*j+:32] = 32'hac38_dc40 + i + j;
                `AXI(rdata)[32*j+:32] = 32'h69f2_3e07 - i - j;
            end
            `AXI(awready) = i[1]; `AXI(wready) = i[2]; `AXI(arready) = !i[4];
            `AXI(bvalid) = i[5]; `AXI(bresp) = i[3:2];
            `AXI(rvalid) = !i[3]; `AXI(rlast) = i[4]; `AXI(rresp) = i[1:0];
            LPDDR4B_RZQ = i[0]; LPDDR4B_REFCLK_p = i[1];
            #1;
            if ({`AXI(awaddr),`AXI(awlen),`AXI(awvalid),`AXI(wdata),`AXI(wstrb),`AXI(wlast),
                 `AXI(wvalid),`AXI(bready),`AXI(araddr),`AXI(arlen),`AXI(arvalid),`AXI(rready)}
                !== {axi_awaddr,axi_awlen,axi_awvalid,axi_wdata,axi_wstrb,axi_wlast,
                     axi_wvalid,axi_bready,axi_araddr,axi_arlen,axi_arvalid,axi_rready})
                $fatal(1, "session to controller");
            if ({axi_awready,axi_wready,axi_arready,axi_bvalid,axi_bresp,
                 axi_rdata,axi_rvalid,axi_rlast,axi_rresp}
                !== {i[1],i[2],!i[4],i[5],i[3:2],`AXI(rdata),!i[3],i[4],i[1:0]})
                $fatal(1, "controller to session");
            if ({LPDDR4B_CS_n,LPDDR4B_CKE,LPDDR4B_CA,LPDDR4B_DQ,LPDDR4B_DQS,LPDDR4B_DQS_n,
                 LPDDR4B_DM,LPDDR4B_CK,LPDDR4B_CK_n,LPDDR4B_RESET_n}
                !== {i[0],!i[0],6'h35,32'had83_a947,4'h3,4'hc,4'h9,i[1],!i[1],1'b1})
                $fatal(1, "Bank B pins");
        end
    endtask

    initial begin
        #5000;
        $fatal(1, "calibration timeout");
    end
    initial begin
        `AXI(ctrl_ready_reset_n) = 1;
        `CAL(arready) = 0;
        `CAL(rvalid) = 0;
        #1;
        if (memory_ready) $fatal(1, "ready before the first clock");
        cal_tick();
        user_tick(0);
        if (!axi_reset || cal_reset_n) $fatal(1, "initial reset polarity");
        if ({`AXI(awburst),`AXI(arburst),`AXI(awsize),`AXI(arsize)} !== {2'b01,2'b01,3'd5,3'd5} ||
            {`AXI(awid),`AXI(arid),`AXI(awlock),`AXI(arlock),`AXI(awqos),`AXI(arqos),
             `AXI(awuser),`AXI(aruser),`AXI(awprot),`AXI(arprot)} !== '0)
            $fatal(1, "AXI burst or sidebands");
        if ({`CAL(awaddr),`CAL(awprot),`CAL(awvalid),`CAL(arprot),`CAL(wdata),
             `CAL(wstrb),`CAL(wvalid),`CAL(bready)} !== '0) $fatal(1, "calibration tie-offs");
        release_port();
        reply(1,1);
        reply(2,1);
        reply(3,'1);
        reply(0,32'hffff_fffe);
        reply(0,1);
        user_tick(0);
        user_tick(0);
        user_tick(1);
        repeat (12) begin
            cal_tick();
            if (`CAL(arvalid) || !memory_ready) $fatal(1, "polling after success");
        end
        check_wires();
        @(negedge ddram_clk);
        `AXI(ctrl_ready_reset_n) = 0;
        #1;
        if (!memory_ready) $fatal(1, "combinational controller stop");
        user_tick(0);
        if (axi_reset) $fatal(1, "controller stall reset AXI");
        check_wires();
        @(negedge ddram_clk);
        `AXI(ctrl_ready_reset_n) = 1;
        #1;
        if (memory_ready) $fatal(1, "combinational controller start");
        user_tick(1);

        // A calibration reset revokes readiness through its synchronizer
        // while in-flight AXI transactions retain their reset epoch.
        board_ok = 0;
        user_tick(1);
        user_tick(1);
        user_tick(0);
        if (axi_reset) $fatal(1, "calibration reset reached AXI");
        check_wires();
        board_ok = 1;
        reply(0,1);
        repeat (2) user_tick(0);
        user_tick(1);

        // Configuration loss asserts both ends of the port immediately.
        ninit_done = 1;
        #1;
        if (!axi_reset || cal_reset_n || memory_ready) $fatal(1, "configuration lost");
        release_port();
        `AXI(ctrl_ready_reset_n) = 0;
        reply(0,1);
        repeat (5) user_tick(0);
        `AXI(ctrl_ready_reset_n) = 1;
        user_tick(1);

        // Pulse configuration reset entirely between user edges. Complete
        // a new calibration while the AXI clock is still stopped.
        @(negedge ddram_clk);
        run_ddram = 0;
        ninit_done = 1;
        #1;
        if (!axi_reset || dut.bank.memory.reset_reset_n || memory_ready || cal_reset_n)
            $fatal(1, "stopped clock configuration loss");
        ninit_done = 0;
        reply(0,1,1);
        if (!axi_reset || dut.bank.memory.reset_reset_n || memory_ready)
            $fatal(1, "AXI released without a user edge");
        run_ddram = 1;
        release_port();
        repeat (2) user_tick(0);
        user_tick(1);
        $display("PASS Bank B reset, calibration retries, synchronized readiness, AXI responses and pins");
        $finish;
    end
    `undef AXI
    `undef CAL
endmodule
