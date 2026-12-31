// SPDX-License-Identifier: GPL-3.0-or-later
// Single-clock stopped-machine loader. Host controls and memory windows
// are documented in loader.md. The host supplies a validated direct image.
`include "generated/fes_de25_nds_loader.vh"
module nds_loader (
    input  logic clk, reset, axi_reset, ce, memory_ready, execution_hold,
    input  logic host_read, host_write, host_stop,
    input  logic [31:0] host_address, host_writedata,
    input  logic [3:0] host_byteenable,
    output logic host_waitrequest, host_readdatavalid, host_error,
    output logic [31:0] host_readdata,
    output logic running, loaded,

    input  logic [55:0] rtc_bcd,
    input  logic signed [11:0] mic_sample,
    input  logic [11:0] keys, touch_x, touch_y,
    input  logic pen_down, lid_closed,
    output logic sample_valid,
    output logic signed [15:0] left, right,
    output logic pixel_valid,
    output logic [7:0] pixel_x, pixel_y,
    output logic [14:0] top_rgb, bottom_rgb,
    output logic [1:0] fault, unmapped,
    output logic [1:0][31:0] pc,
    output logic guest_ce, drained,
    // Preserve the sticky fault register itself across fitting. Moving
    // it into the fault decoder splits one reset load across several LUTs.
    (* altera_attribute = "-name ALLOW_REGISTER_RETIMING OFF" *)
    output logic memory_fault,

    output logic [29:0] axi_araddr, axi_awaddr,
    output logic [7:0] axi_arlen, axi_awlen,
    output logic axi_arvalid, axi_awvalid, axi_wvalid, axi_wlast,
    input  logic axi_arready, axi_awready, axi_wready,
    output logic [255:0] axi_wdata,
    output logic [31:0] axi_wstrb,
    input  logic axi_bvalid, axi_rvalid, axi_rlast,
    input  logic [1:0] axi_bresp, axi_rresp,
    input  logic [255:0] axi_rdata,
    output logic axi_bready, axi_rready
);
    localparam logic [2:0] IDLE=0, READ_ADDR=1, READ_DATA=2, WRITE=3, WRITE_RESP=4;
    logic [2:0] state;
    logic dsi_memory;
    logic loading, firmware_present, guest_drained, guest_fault, save_incomplete;
    logic [2:0] save_kind;
    logic [7:0] rom_size_code;
    // Keep every card-size bit at the loader boundary. Bank B release
    // checks need to identify the reset path for all 30 bits individually.
    (* altera_attribute = "-name ALLOW_REGISTER_RETIMING OFF" *)
    logic [29:0] rom_bytes;
    logic [29:0] progress;
    logic [3:0] covered;
    logic [15:0] boot_bytes;
    wire active = state != IDLE;
    wire request = host_read || host_write || host_stop;
    wire control = !active && host_write && !host_read && &host_byteenable;
    wire command = control && host_address == `FES_DE25_NDS_LOADER_CMD_OFFSET;
    // The host port presents exactly one request type. A running guest
    // must lose its first enable on STOP, even if the reply needs to wait.
    // FES Execution Hold can arrive independently of the loader. Stop
    // through the normal drain path without cancelling a staged image.
    wire stop = !active && (host_stop || (execution_hold && running));
    wire hold = reset || axi_reset || !memory_ready;
    // Revoke new transfers and enables immediately. The registered run
    // bit resets the guest on the following edge, before STOP replies.
    wire backing_reset = !running || stop || hold || guest_fault;
    assign drained = !active && guest_drained && !running;
    wire stopped = drained && !hold;
    assign loaded = stopped && loading && !memory_fault && &boot_bytes && progress == rom_bytes;

    // One owner until the last response. The guest has its own drain logic
    // and may need AXI handshakes even after its reset is asserted.
    localparam logic [63:0] ENTRY = 64'h027ffa00_027ff900;
    logic [1:0][31:0] guest_pc;
    // A one-clock reset lets the host read while the CPUs are taking
    // their registered reset. Never expose the previous session's PCs.
    assign pc = running ? guest_pc : ENTRY;
    logic [29:0] g_araddr, g_awaddr;
    logic [7:0] g_arlen, g_awlen;
    logic g_arvalid, g_awvalid, g_wvalid, g_wlast, g_bready, g_rready, g_response_fault;
    logic [255:0] g_wdata;
    logic [31:0] g_wstrb;
    nds_system guest (
        .dsi_memory,
        .clk, .running, .backing_reset, .axi_reset, .ce, .entry(ENTRY),
        .rom_bytes, .rom_size_code, .save_kind, .firmware_present, .rtc_bcd,
        .mic_sample, .keys, .touch_x, .touch_y, .pen_down, .lid_closed,
        .sample_valid, .left, .right, .pixel_valid, .pixel_x, .pixel_y, .top_rgb, .bottom_rgb,
        .fault, .unmapped, .pc(guest_pc), .guest_ce, .drained(guest_drained), .memory_fault(guest_fault), .save_incomplete,
        .response_fault(g_response_fault),
        .axi_araddr(g_araddr), .axi_awaddr(g_awaddr), .axi_arlen(g_arlen), .axi_awlen(g_awlen),
        .axi_arvalid(g_arvalid), .axi_awvalid(g_awvalid), .axi_wvalid(g_wvalid), .axi_wlast(g_wlast),
        .axi_arready(axi_arready && !active), .axi_awready(axi_awready && !active),
        .axi_wready(axi_wready && !active), .axi_wdata(g_wdata), .axi_wstrb(g_wstrb),
        .axi_bvalid(axi_bvalid && !active), .axi_rvalid(axi_rvalid && !active),
        .axi_rlast, .axi_bresp, .axi_rresp, .axi_rdata,
        .axi_bready(g_bready), .axi_rready(g_rready)
    );

    // Byte offsets in Bank B appear at host base 0x40000000. Check the
    // full host address before dropping the window bits. Never map holes.
    wire [29:0] address = host_address[29:0];
    wire [29:0] card_offset = {1'b0,address[28:0]};
    wire card = address[29] && card_offset < rom_bytes;
    logic [29:0] save_end;
    always_comb case (save_kind)
        1: save_end = 'h800200;
        2: save_end = 'h802000;
        3: save_end = 'h840000;
        4: save_end = 'h880000;
        5: save_end = 'h900000;
        default: save_end = 'h810000;
    endcase
    wire dsi_ram = dsi_memory && ((address >= 'h440000 && address < 'h500000) ||
                                  (address >= 'h1400000 && address < 'h2000000));
    wire window = host_address[31:30] == 1 && address[1:0] == 0 &&
                  (dsi_ram || address < 'h418000 || (address >= 'h430000 && address < 'h435000) ||
                   (address >= 'h800000 && address < save_end) ||
                   (address >= 'h900000 && address < 'h940000) || card);
    logic [3:0] lanes;
    always_comb begin
        lanes = 4'hf;
        if (card) case (rom_bytes - card_offset)
            1: lanes = 1;
            2: lanes = 3;
            3: lanes = 7;
            default: ;
        endcase
    end
    // A word-only host may fill the unused bytes of the last card word
    // with ff. Partial writes must still select only in-range lanes.
    wire [3:0] ff_lanes = {&host_writedata[31:24], &host_writedata[23:16],
                           &host_writedata[15:8], &host_writedata[7:0]};
    wire padded_word = &host_byteenable && &(lanes | ff_lanes);
    wire can_write = loading && |host_byteenable &&
                     (!(|(host_byteenable & ~lanes)) || padded_word) &&
                     (!card || card_offset == progress);
    wire start = stopped && window && (host_read != host_write) && (host_read || can_write);
    wire configure_size = control && host_address == `FES_DE25_NDS_LOADER_CARD_BYTES_OFFSET &&
                          host_writedata >= `FES_DE25_NDS_LOADER_CARD_MIN_BYTES &&
                          host_writedata <= `FES_DE25_NDS_LOADER_CARD_MAX_BYTES;
    wire configure_media = control && host_address == `FES_DE25_NDS_LOADER_MEDIA_OFFSET &&
                           host_writedata[31:4] == 0 && host_writedata[2:0] <= 5;
    wire begin_load = stopped && command && rom_bytes != 0 &&
                      host_writedata == `FES_DE25_NDS_LOADER_CMD_LOAD;
    wire launch = loaded && !execution_hold && command &&
                  host_writedata == `FES_DE25_NDS_LOADER_CMD_RUN;

    // The host can withdraw a request on reset. Never let a later transfer
    // consume its reply, or release AW/W early if only one channel fired.
    logic [29:0] saved_addr;
    logic [31:0] saved_data;
    logic [3:0] saved_be, saved_lanes;
    logic write, abandoned, bad_read;
    // A unit-code write starts a stopped-machine clear. Drain each full AXI
    // beat before reusing its address, including on reset or cancellation.
    logic clearing;
    logic [19:0] clear_line;
    wire last_clear = clear_line == 20'hfffff;
    // Keep the address and data handshakes as separate, directly
    // reset Bank B loads. A retimed clear can hide the pending flag.
    (* altera_attribute = "-name ALLOW_REGISTER_RETIMING OFF" *)
    logic aw_pending, w_pending;
    // Keep the original host mask for request identity during AXI stalls.
    wire [3:0] write_lanes = saved_be & saved_lanes;
    wire same = host_address == {2'b01,saved_addr} && host_read != host_write &&
                write == host_write && (!write || (saved_data == host_writedata &&
                saved_be == host_byteenable));
    assign axi_araddr = active ? {saved_addr[29:5],5'd0} : g_araddr;
    assign axi_awaddr = clearing ? {5'd0,clear_line,5'd0} : active ? {saved_addr[29:5],5'd0} : g_awaddr;
    assign axi_arlen = active ? 0 : g_arlen;
    assign axi_awlen = active ? 0 : g_awlen;
    assign axi_wlast = active || g_wlast;
    assign axi_arvalid = active ? !axi_reset && state == READ_ADDR : g_arvalid;
    assign axi_awvalid = active ? !axi_reset && state == WRITE && aw_pending : g_awvalid;
    assign axi_wvalid = active ? !axi_reset && state == WRITE && w_pending : g_wvalid;
    assign axi_wdata = clearing ? '0 : active ? {8{saved_data}} : g_wdata;
    assign axi_wstrb = clearing ? '1 : active ? {28'd0,write_lanes} << {saved_addr[4:2],2'd0} : g_wstrb;
    assign axi_bready = active ? !axi_reset && state == WRITE_RESP : g_bready;
    assign axi_rready = active ? !axi_reset && state == READ_DATA : g_rready;
    wire take_r = active && axi_rready && axi_rvalid;
    wire finish = (take_r && axi_rlast) || (active && axi_bready && axi_bvalid);
    wire failed = write ? |axi_bresp : bad_read || |axi_rresp;
    // STOP freezes the guest before it drains. Observe the shared AXI
    // handshakes here too, including a failed response on the STOP edge.
    // Host transfers have one beat. The guest checks its own beat
    // count through the final response, including after a STOP.
    wire response_fault = g_response_fault || (active && axi_bvalid && axi_bready && |axi_bresp) ||
                          (take_r && (!axi_rlast || |axi_rresp));
    wire reject = active && !clearing && (abandoned || !same || hold);
    wire start_clear = finish && write && !failed && !reject && !clearing &&
                       saved_addr == 30'h20000010 && write_lanes[2] && saved_data[23:17] == 7'd1;
    always_ff @(posedge clk) begin
        // The shared port reset cancels both AXI endpoints. Clear the
        // live transaction flags with state so that port release never
        // acts as their clock enable. A warm reset still drains below.
        if (axi_reset) begin
            state <= IDLE;
            clearing <= 0;
            aw_pending <= 0;
            w_pending <= 0;
            abandoned <= 0;
            bad_read <= 0;
        end else if (start) begin
            saved_addr <= address;
            saved_data <= host_writedata;
            saved_be <= host_byteenable;
            saved_lanes <= lanes;
            write <= host_write;
            aw_pending <= 1;
            w_pending <= 1;
            abandoned <= 0;
            bad_read <= 0;
            state <= host_write ? WRITE : READ_ADDR;
        end else if (active) begin
            if (reject || (clearing && hold)) abandoned <= 1;
            if (take_r && !axi_rlast) bad_read <= 1;
            if (state == READ_ADDR && axi_arready) state <= READ_DATA;
            if (state == WRITE) begin
                if (axi_awready) aw_pending <= 0;
                if (axi_wready) w_pending <= 0;
                if ((!aw_pending || axi_awready) && (!w_pending || axi_wready))
                    state <= WRITE_RESP;
            end
            if (finish) begin
                state <= IDLE;
                clearing <= 0;
                if (start_clear || (clearing && !last_clear && !failed && !hold && !abandoned && !host_stop)) begin
                    state <= WRITE;
                    clearing <= 1;
                    aw_pending <= 1;
                    w_pending <= 1;
                    if (start_clear) clear_line <= 20'h22000; // WRAM-A/B/C at 0x440000
                    else if (clear_line == 20'h27fff) clear_line <= 20'ha0000; // upper 12 MiB
                    else clear_line <= clear_line + 1'b1;
                end
            end
        end
    end

    // Avalon-style host response. STOP first freezes the guest, then waits
    // until ownership can return to the host before acknowledging the word.
    assign host_waitrequest = clearing || reset || axi_reset || (!running && !guest_drained) ||
                              (active ? !finish || reject : start || (stop && running));
    wire accept = request && !host_waitrequest;
    wire config_write = stopped && (configure_size || configure_media);
    wire reg_write_ok = config_write || begin_load || launch || (stop && memory_ready && !memory_fault);
    logic [31:0] reg_value;
    logic reg_read_ok;
    always_comb begin
        reg_read_ok = host_read && !host_write;
        case (host_address)
            `FES_DE25_NDS_LOADER_ID_OFFSET: reg_value = `FES_DE25_NDS_LOADER_ID;
            `FES_DE25_NDS_LOADER_VERSION_OFFSET: reg_value = `FES_DE25_NDS_LOADER_VERSION;
            `FES_DE25_NDS_LOADER_STATUS_OFFSET:
                reg_value = {26'd0,loading,drained,loaded,memory_fault,running,memory_ready};
            `FES_DE25_NDS_LOADER_CARD_BYTES_OFFSET: reg_value = {2'd0,rom_bytes};
            `FES_DE25_NDS_LOADER_MEDIA_OFFSET: reg_value = {28'd0,firmware_present,save_kind};
            `FES_DE25_NDS_LOADER_PROGRESS_OFFSET: reg_value = {2'd0,progress};
            default: begin reg_read_ok = 0; reg_value = '1; end
        endcase
    end
    wire error = active ? failed : !(reg_write_ok || reg_read_ok);
    wire [31:0] word = axi_rdata[{saved_addr[4:2],5'd0}+:32];
    wire [31:0] read_mask = {{8{saved_lanes[3]}},{8{saved_lanes[2]}},
                             {8{saved_lanes[1]}},{8{saved_lanes[0]}}};
    always_ff @(posedge clk) begin
        host_error <= accept && error;
        host_readdatavalid <= accept && host_read;
        if (accept && host_read)
            host_readdata <= error ? '1 : active ? word | ~read_mask : reg_value;
    end

    // Stage completion counts successful responses, never issued commands.
    // The host validates the file and stages the complete RAM image. Here
    // require the card prefix and every byte of both reset and entry words.
    always_ff @(posedge clk) begin
        if (axi_reset) begin
            rom_bytes <= 0;
            save_kind <= 0;
            firmware_present <= 0;
        end else if (config_write) begin
            if (configure_size) rom_bytes <= host_writedata[29:0];
            if (configure_media) begin
                save_kind <= host_writedata[2:0];
                firmware_present <= host_writedata[3];
            end
        end
        // A short diagnostic upload can omit the ID. Never reuse a
        // previous card's size in a new staging transaction.
        if (hold || begin_load || stop) dsi_memory <= 0;
        if (hold || begin_load || stop) rom_size_code <= 8'h07;
        if (reset || axi_reset || begin_load) begin
            memory_fault <= 0;
            running <= 0;
        end else begin
            if (stop || guest_fault || !memory_ready) running <= 0;
            if (launch) running <= 1;
            // AXI drain covers the issued beat, not the rest of a pending
            // page write or erase. Preserve faults through calibration loss.
            if (guest_fault || response_fault || (stop && running && save_incomplete) ||
                (!memory_ready && (running || !guest_drained || active))) memory_fault <= 1;
        end
        if (hold || begin_load || config_write || stop || guest_fault || launch ||
            reject || (accept && error &&
                       (active || (host_write && host_address != `FES_DE25_NDS_LOADER_CMD_OFFSET)))) begin
            loading <= begin_load;
            progress <= 0;
            covered <= 0;
            boot_bytes <= 0;
        end else if (!clearing && finish && write && !failed) begin
            if (saved_addr[29]) begin
                if ((covered | write_lanes) == saved_lanes) begin
                    progress <= saved_lanes == 15 ? progress + 30'd4 : rom_bytes;
                    covered <= 0;
                end else covered <= covered | write_lanes;
            end
            case (saved_addr)
                // The direct boot record identifies the physical ROM.
                // Its capacity can exceed the exact, trimmed upload size.
                // Unit codes 2 and 3 select DSi cartridge memory.
                30'h20000010: if (write_lanes[2]) dsi_memory <= saved_data[23:17] == 7'd1;
                'h3ff800: if (saved_be[1]) rom_size_code <= saved_data[15:8];
                'h3ff900: boot_bytes[3:0]   <= boot_bytes[3:0] | saved_be;
                'h3ffa00: boot_bytes[7:4]   <= boot_bytes[7:4] | saved_be;
                'h3ffe24: boot_bytes[11:8]  <= boot_bytes[11:8] | saved_be;
                'h3ffe34: boot_bytes[15:12] <= boot_bytes[15:12] | saved_be;
                default: ;
            endcase
        end
    end
endmodule
