// SPDX-License-Identifier: GPL-3.0-or-later
// FPGA-side DE25 LPDDR4 Bank B. One outstanding transaction, either a
// 64-byte GX read or a single 32-byte transfer. See backing.md.
module nds_backing (
    input  logic clk, reset, axi_reset, bus_ce,
    input  logic mem_valid,
    input  logic [24:0] mem_addr,
    input  logic [3:0] mem_wstrb,
    input  logic [31:0] mem_wdata,
    output logic mem_ready,
    output logic [31:0] mem_rdata,
    input logic [1:0][2:0] cpu_word,
    output logic [1:0][31:0] cpu_ram_data,
    input  logic rom_valid,
    input  logic [31:0] rom_addr,
    input  logic [29:0] rom_bytes,
    output logic rom_ready,
    output logic [31:0] rom_rdata,
    input  logic save_valid, save_write,
    input  logic [19:0] save_addr,
    input  logic [7:0] save_wdata,
    output logic save_ready,
    output logic [7:0] save_rdata,
    input  logic firmware_present,
    input  logic [17:0] firmware_addr,
    output logic firmware_ready,
    output logic [7:0] firmware_data,
    // Hold each uncached GX beat until gx_valid && gx_ready on clk.
    // A read starts at the even beat and immediately presents its
    // odd neighbour on the following cycle, including across VBlank.
    // This port runs even when the guest is paused or waiting for SPI.
    input  logic gx_valid, gx_write,
    input  logic [14:0] gx_addr,
    input  logic [255:0] gx_wdata,
    output logic gx_ready,
    output logic [255:0] gx_rdata,
    output logic drained, fault, response_fault,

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
    localparam logic [1:0] RAM=0, ROM=1, SAVE=2;
    localparam logic [2:0] IDLE=0, READ_ADDR=1, READ_DATA=2, WRITE=3, WRITE_RESP=4, READ_FIRST=5;
    logic [2:0] state;
    // Keep the AXI drain flag and its reset visible to the Bank B
    // release audit, including any duplicate the fitter makes.
    (* altera_attribute = "-name ALLOW_REGISTER_RETIMING OFF" *)
    logic discard;
    logic done, firmware;
    logic gx, gx_turn, queued, queued_write;
    logic [14:0] gx_index;
    logic [255:0] gx_payload;
    logic [31:0] held_word, held_mask;
    logic [1:0] turn, owner, selected;
    logic [29:0] request_addr, held_addr;
    logic [31:0] reply;
    logic aw_pending, w_pending;
    wire running = !axi_reset && !reset && !discard && !fault;
    assign drained = state == IDLE && !done && !queued;

    // The SPI byte port has no wait input. The surrounding shell gates
    // machine.ce with firmware_ready. A refill uses the free-running clock,
    // even while a completed machine response awaits its next bus enable.
    logic fw_valid;
    logic [17:5] fw_tag;
    logic [255:0] fw_line;
    wire fw_miss = firmware_present && (!fw_valid || fw_tag != firmware_addr[17:5]);
    assign firmware_ready = running && !fw_miss;
    assign firmware_data = fw_line[{firmware_addr[4:0],3'd0}+:8];

    // Arbitration advances on a guest transfer, including a cache hit.
    // Upper address bits and the entire word must be in the loaded image.
    wire any_request = mem_valid || rom_valid || save_valid;
    wire rom_outside = |rom_addr[31:29] || {1'b0,rom_addr[28:2],2'b00} >= rom_bytes;
    // The card holds the aligned address through a miss. Mask only its
    // reply, including a cached hit on a partially populated final word.
    wire final_word = rom_addr[29:2] == rom_bytes[29:2];
    logic [31:0] rom_fill;
    always_comb case (rom_bytes[1:0])
        1: rom_fill = 32'hffffff00;
        2: rom_fill = 32'hffff0000;
        3: rom_fill = 32'hff000000;
        default: rom_fill = 0;
    endcase
    always_comb begin
        case (turn)
            ROM: selected = rom_valid ? ROM : save_valid ? SAVE : RAM;
            SAVE: selected = save_valid ? SAVE : mem_valid ? RAM : ROM;
            default: selected = mem_valid ? RAM : rom_valid ? ROM : SAVE;
        endcase
        case (selected)
            ROM: request_addr = {1'b1,rom_addr[28:2],2'b00};
            SAVE: request_addr = {10'h008,save_addr};
            default: request_addr = {5'd0,mem_addr[24:2],2'b00};
        endcase
    end
    wire writing = selected == RAM ? |mem_wstrb : selected == SAVE && save_write;
    wire open_bus = selected == ROM && rom_outside;

    // Keep streams a cache length apart in different sets. The extra
    // four bits affect only the upper set bits, preserving 16-line runs.
    function automatic logic [7:0] line_set(input logic card, input logic [23:5] addr);
        line_set = addr[12:5] ^ {card,addr[23:17]} ^ {addr[16:13],4'b0};
    endfunction
    wire [7:0] set_index = line_set(request_addr[29],request_addr[23:5]);
    wire [7:0] held_index = line_set(held_addr[29],held_addr[23:5]);
    // Both halves carry the same tag. Each lookup reads one 16-byte row.
    (* ramstyle = "M20K, no_rw_check" *) logic [144:0] cache [0:511];
    logic [255:0] present;
    logic [144:0] row;
    logic [127:0] other;
    logic [7:0] row_index;
    logic row_present, sampled, row_half, paired, deposit;
    // GX has its own address and data registers and never touches cache.
    // Keep serving hits under its AXI stalls. A reserved miss or store
    // pins the guest's sampled row until it can take the external port.
    wire cache_slot = (state == IDLE || gx) && !queued;
    wire can_lookup = firmware_ready && cache_slot && !done;
    wire lookup = can_lookup && any_request;
    wire indexed = sampled && row_index == set_index;
    wire hit = indexed && row_present && row[144:128] == request_addr[29:13];
    // While accepting a hot read, sample its neighbour and retain the
    // current half for consecutive requests on either side of byte 16.
    wire pair_rows = indexed && !writing;
    wire sample_half = pair_rows ? !row_half : request_addr[4];
    wire current = row_half == request_addr[4];
    wire read_hit = lookup && !writing && (open_bus || (hit && (current || paired)));
    wire [1:0] dest = done ? owner : selected;
    wire ready = firmware_ready && (done || read_hit);
    // A RAM hit can acknowledge a DMA transfer on this same bus edge.
    // Undo the set hash on the resident tag so the late RAM address
    // needs just a line comparison, independent of the card address mux.
    // RAM has zeroes in physical bits 29:25. The inverse hash includes bit 23
    // for the upper DSi quarters.
    wire [7:0] ram_set = row_index ^ {1'b0,row[138:132]} ^ {row[131:128],4'b0};
    wire ram_hit = sampled && row_present && {5'd0, mem_addr[24:5]} == {row[144:128], ram_set} &&
                   (paired || row_half == mem_addr[4]);
    assign mem_ready = firmware_ready && (done ? owner == RAM :
        cache_slot && mem_valid && selected == RAM && !(|mem_wstrb) && ram_hit);
    assign rom_ready = ready && dest == ROM;
    assign save_ready = ready && dest == SAVE;

    // On a ready RAM hit, the selected word always comes from mem_addr.
    // Keep the ROM/save arbitration mux off the CPU fetch data path.
    // The card ports can share one word selector and extract a byte for save.
    wire [255:0] line_data = {other,row[127:0]};
    wire [2:0] ram_word = {row_half ^ mem_addr[4],mem_addr[3:2]};
    wire [2:0] card_word = {!current,request_addr[3:2]};
    wire [31:0] card_data = line_data[{card_word,5'd0}+:32];
    // RAM translation preserves the line's word index on both CPUs. A CPU
    // selects its own word alongside arbitration and consumes the result
    // only when its shared transfer completes. Misses use the AXI reply.
    for (genvar i=0; i<2; i++) begin : cpu_read
        wire [2:0] word_index = {row_half ^ cpu_word[i][2],cpu_word[i][1:0]};
        assign cpu_ram_data[i] = done ? reply : line_data[{word_index,5'd0}+:32];
    end
    assign mem_rdata = done ? reply : line_data[{ram_word,5'd0}+:32];
    assign rom_rdata = (done ? reply : open_bus ? 32'hffffffff : card_data) | (final_word ? rom_fill : 0);
    assign save_rdata = done ? reply[7:0] : card_data[{request_addr[1:0],3'd0}+:8];

    // A new winner may hit this set but need the unsampled half. Wait for
    // that row without issuing a redundant AXI read or rotating the grant.
    // External reads and writes start only from a locked guest request.
    wire launch = lookup && bus_ce && (writing || (indexed && !hit && !open_bus));
    // Reserve a locked guest request on bus_ce even if that pulse never
    // coincides with AXI idle. Alternate GX with the guest side at each
    // contested grant. A held guest reply doesn't compete for AXI.
    wire idle = running && state == IDLE;
    wire start_guest = idle && (queued || launch) && !(gx_valid && gx_turn);
    wire refill = idle && fw_miss && !queued && !(gx_valid && gx_turn);
    wire start_gx = idle && gx_valid && (gx_turn || !(queued || launch || fw_miss));
    wire send_write = start_gx ? gx_write : !refill && (queued ? queued_write : writing);
    // The two 512 KiB GX lists occupy Bank B 00a00000..00afffff.
    assign axi_araddr = gx ? {10'h00a,gx_index,5'd0} : {held_addr[29:5],5'd0};
    assign axi_awaddr = axi_araddr;
    assign axi_wdata = gx ? gx_payload : {8{held_word}};
    assign axi_wstrb = gx ? 32'hffffffff : held_mask;
    assign axi_awlen = 0;
    assign axi_arlen = {7'd0,gx};
    assign axi_wlast = 1;
    assign axi_arvalid = !axi_reset && state == READ_ADDR;
    assign axi_awvalid = !axi_reset && state == WRITE && aw_pending;
    assign axi_wvalid = !axi_reset && state == WRITE && w_pending;
    assign axi_bready = !axi_reset && state == WRITE_RESP;
    assign axi_rready = !axi_reset && (state == READ_DATA || state == READ_FIRST);
    wire take_r = axi_rvalid && axi_rready;
    wire take_b = axi_bvalid && axi_bready;
    wire finish = (take_r && axi_rlast) || take_b;
    // Count beats even during STOP drain. Only the first GX beat must
    // lack RLAST. A malformed response is also visible to the loader
    // when the guest is already held in reset.
    assign response_fault = (take_r && (axi_rlast != (state == READ_DATA) || |axi_rresp)) ||
                            (take_b && |axi_bresp);
    wire commit = running && finish && !response_fault;
    assign gx_ready = gx_valid && gx && running && !response_fault && (take_r || take_b);
    assign gx_rdata = axi_rdata;

    // Write through. No dirty evictions and no speculative write success.
    // The row sampled at launch stays pinned until its B response.
    wire update = commit && !gx && take_b && row_present && row[144:128] == held_addr[29:13];
    // Write data repeats across the beat. Only one half has enabled bytes.
    wire [15:0] mask = held_mask[31:16] | held_mask[15:0];
    logic [127:0] merged;
    for (genvar n=0; n<16; ++n) begin : lane
        assign merged[n*8+:8] = mask[n] ? held_word[(n%4)*8+:8] : row[n*8+:8];
    end
    // Commit the low half with R. While depositing the high half on the
    // first done cycle, read back the low row and retain the high data in
    // other. The RAM ports address distinct rows. No guest lookup can
    // coincide, even if a firmware refill starts or arbitration changes.
    wire fill = commit && !firmware && !gx && take_r;
    wire store_half = deposit || (update && held_addr[4]);
    wire [127:0] store_data = deposit ? other : update ? merged : axi_rdata[127:0];
    wire [7:0] read_index = deposit ? held_index : set_index;
    wire read_half = !deposit && sample_half;
    always_ff @(posedge clk) begin
        if (lookup || deposit) begin
            row <= cache[{read_index,read_half}];
            row_present <= deposit || present[set_index];
            row_index <= read_index;
            row_half <= read_half;
            paired <= deposit || pair_rows;
        end
        if (lookup) other <= row[127:0];
        if (fill) other <= axi_rdata[255:128];
        deposit <= fill;
        if (fill || update || (deposit && running))
            cache[{held_index,store_half}] <= {held_addr[29:13],store_data};
        if (axi_reset || reset) begin
            present <= 0;
            sampled <= 0;
        end else begin
            // Hold the pair through a paused reply or an ARM9 execute
            // gap. A firmware miss or new guest transaction invalidates it.
            sampled <= lookup || (firmware_ready && cache_slot && (sampled || deposit));
            if (deposit) present[held_index] <= 1;
        end
    end

    // Capture GX independently of the late guest grant. Neither packet
    // depends on live pins once AW or W can be presented, even on STOP.
    always_ff @(posedge clk) begin
        if (state == IDLE && gx_valid) begin
            gx_index <= gx_addr;
            if (gx_write) gx_payload <= gx_wdata;
        end
        if (refill || launch)
            held_addr <= refill ? {10'h009,2'b00,firmware_addr} : request_addr;
        if (launch) begin
            queued_write <= writing;
            held_word <= selected == SAVE ? {4{save_wdata}} : mem_wdata;
            held_mask <= selected == SAVE ? 32'd1 << save_addr[4:0] :
                         {28'd0,mem_wstrb} << {mem_addr[4:2],2'b00};
        end
    end

    // A guest reset invalidates all responses, but must never withdraw an
    // AXI VALID, even if only one of AW and W has reached the controller.
    // Only a simultaneous controller reset can abandon the transaction.
    always_ff @(posedge clk) begin
        if (axi_reset) begin
            state <= IDLE;
            discard <= 0;
            gx <= 0;
        end else begin
            if (reset && state != IDLE) discard <= 1;
            case (state)
                IDLE: if (refill || start_guest || start_gx) begin
                    firmware <= refill;
                    gx <= start_gx;
                    if (!send_write) state <= READ_ADDR;
                    else begin
                        state <= WRITE;
                        aw_pending <= 1;
                        w_pending <= 1;
                    end
                end
                READ_ADDR: if (axi_arready) state <= gx ? READ_FIRST : READ_DATA;
                WRITE: begin
                    if (axi_awready) aw_pending <= 0;
                    if (axi_wready) w_pending <= 0;
                    if ((!aw_pending || axi_awready) && (!w_pending || axi_wready))
                        state <= WRITE_RESP;
                end
                // An early last beat ends the transaction with a fault.
                // A missing last beat holds READ_DATA until the drain.
                default: if (finish) begin
                    state <= IDLE;
                    discard <= 0;
                end else if (take_r) state <= READ_DATA;
            endcase
        end
    end

    always_ff @(posedge clk) begin
        if (axi_reset || reset) begin
            turn <= RAM;
            queued <= 0;
            gx_turn <= 0;
            fw_valid <= 0;
            done <= 0;
            fault <= 0;
        end else begin
            if (response_fault && !discard) begin
                fault <= 1;
                done <= 0;
            end
            if (start_guest || response_fault) queued <= 0;
            else if (launch) queued <= 1;
            if (refill || start_guest || start_gx) gx_turn <= !start_gx;
            if (launch) owner <= selected;
            if (commit && firmware) begin
                fw_valid <= 1;
                fw_tag <= held_addr[17:5];
                fw_line <= axi_rdata;
            end
            if (commit && !firmware && !gx) begin
                done <= 1;
                reply <= take_b ? 32'd0 : owner == SAVE ? {24'd0,axi_rdata[{held_addr[4:0],3'd0}+:8]} :
                                        axi_rdata[{held_addr[4:2],5'd0}+:32];
            end
            if (bus_ce && ready) begin
                done <= 0;
                turn <= dest == SAVE ? RAM : dest + 1'b1;
            end
        end
    end
    wire unused = &{1'b0,mem_addr[1:0],rom_addr[1:0]};
endmodule
