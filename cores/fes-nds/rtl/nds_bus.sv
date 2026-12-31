// SPDX-License-Identifier: GPL-3.0-or-later
// One bus enable per system tick. Port 0 is ARM9, port 1 ARM7. DMA can
// preempt a CPU between requests, but never takes over a stalled request.
module nds_bus (
    input logic dsi_memory,
    output logic gx_hold, gx_valid, gx_write,
    output logic [14:0] gx_addr,
    output logic [255:0] gx_wdata,
    input  logic gx_ready,
    input  logic [255:0] gx_rdata,
    output logic rom_valid,
    output logic [31:0] rom_addr,
    input  logic rom_ready,
    input  logic [31:0] rom_rdata,
    input  logic [7:0] rom_size_code,
    output logic save_valid, save_write, save_incomplete,
    input logic [2:0] save_kind,
    output logic [19:0] save_addr,
    output logic [7:0] save_wdata,
    input  logic save_ready,
    input  logic [7:0] save_rdata,
    input  logic [55:0] rtc_bcd,
    input logic firmware_present,
    input logic [7:0] firmware_data,
    output logic [17:0] firmware_addr,
    input logic clk, reset, ce, cpu_ce,
    output logic local9, reply9, bus_ce, sleeping,
    input logic [1:0] valid, lock_next,
    input logic [1:0][31:0] addr, wdata,
    input logic [1:0][3:0] wstrb,
    output logic [1:0] ready, irq, unmapped, hold_cpu,
    output logic [1:0][31:0] rdata, transaction_addr,
    output logic [1:0] transaction_valid, transaction_write,
    input logic fetch9, thumb_low9,
    input logic dtcm_enable, itcm_enable, dtcm_load, itcm_load,
    input logic [31:0] cp15_dtcm, cp15_itcm,
    output logic mem_valid,
    output logic [24:0] mem_addr,
    output logic [3:0] mem_wstrb,
    output logic [31:0] mem_wdata,
    input logic mem_ready,
    input logic [31:0] mem_rdata,
    input logic [1:0][31:0] cpu_ram_data,
    input logic signed [11:0] mic_sample,
    input logic [11:0] keys, touch_x, touch_y,
    input logic pen_down, lid_closed,
    output logic sample_valid,
    output logic signed [15:0] left, right,
    output logic pixel_valid,
    output logic [7:0] pixel_x, pixel_y,
    output logic [14:0] top_rgb, bottom_rgb
);
    logic expanded;
    logic [4:0][31:0] slot_map;
    logic [23:0] slot_protect;
    logic [1:0][2:0][31:0] bank_range;
    logic [1:0] dsi_hit;
    logic [1:0][31:0] dsi_read;
    logic [1:0] dma_active, queued, use_dma, cpu_wait, req, done;
    logic [1:0] io_sel, io_hit, io_stall, dma_hit, unused_wake, post, wramcnt;
    logic [1:0][31:0] a, d, events, dma_addr, dma_data, dma_read, io_data;
    logic [1:0][3:0] lanes, dma_lanes, dma_irq;
    logic display_req, display_first, line_start;
    logic vblank, hblank, halt7, gx_request;
    logic [1:0] mem_req, candidate;
    logic [1:0][24:0] offset;
    logic locked, turn;
    logic [1:0] owner, grant;
    logic [1:0] card_hit, card_dma;
    logic [1:0][31:0] card_data, card_events;
    logic rtc_pin_low;
    logic audio_hit, audio_req, audio_mapped, audio_ro;
    logic [3:0] audio_strobe;
    logic [31:0] audio_payload;
    wire audio_ram = audio_mapped && !(audio_ro && |audio_strobe);
    logic [24:0] audio_offset;
    logic [31:0] audio_data, audio_addr, audio_read;
    logic [24:0] saved_addr;

    logic [1:0][31:0] response;
    logic local_ready;
    logic [31:0] local_data;
    // ce keeps the RTC and lid detector running. A pending transfer may
    // finish in the backing store while asleep. Only bus_ce can retire it.
    // Shutdown also stops guest clocks, but PM bit 6 stays set while
    // SPI is stopped. Only guest reset can release it. Leave ownership
    // and draining of issued transfers with the backing port and loader.
    logic lid_sleep, power_off;
    assign sleeping = lid_sleep || power_off;
    assign bus_ce = ce && !sleeping;
    wire sleep_tick = ce && sleeping;
    wire arm9_ce = cpu_ce && !sleeping;
    logic resume_request, local_write9;
    nds_tcm tcm (
        .clk, .reset, .ce(arm9_ce), .valid(valid[0]), .fetch(fetch9), .thumb_low(thumb_low9),
        .addr(addr[0]), .wdata(wdata[0]), .wstrb(wstrb[0]),
        .dtcm_enable, .itcm_enable, .dtcm_load, .itcm_load, .cp15_dtcm, .cp15_itcm,
        .hit(local9), .write_hit(local_write9), .ready(local_ready), .rdata(local_data)
    );
    logic wifi_hit, wifi_irq, wifi_power, speaker_power, wifi_reply7;
    logic [31:0] wifi_data;
    nds_wifi wifi (
        .clk, .reset, .ce(bus_ce), .power(wifi_power), .valid(io_sel[1]), .addr(a[1]),
        .wdata(d[1]), .wstrb(lanes[1]), .hit(wifi_hit), .irq(wifi_irq), .rdata(wifi_data)
    );
    nds_card card (
        .wifi_power, .speaker_power,
        .rom_valid, .rom_addr, .rom_ready, .rom_rdata, .rom_size_code,
        .save_kind, .save_valid, .save_write, .save_incomplete, .save_addr, .save_wdata, .save_ready, .save_rdata, .rtc_bcd,
        .clk, .reset, .ce(bus_ce), .sleep_tick, .valid(io_sel), .addr(a), .wdata(d), .wstrb(lanes),
        .rtc_pin_low, .hit(card_hit), .dma_req(card_dma), .rdata(card_data), .events(card_events)
    );

    // Physical speakers, downstream of the DAC and internal sound capture.
    // On the original DS mute only works with the amplifier enabled.
    // Approximate its faint disabled output at 1/64 level. Preserve a
    // sample coincident with lid sleep, then silence the held DAC value.
    logic signed [15:0] dac_left, dac_right;
    logic [1:0] amplifier;
    wire mute = !speaker_power || (&amplifier) || power_off || (lid_sleep && !sample_valid);
    assign left = mute ? 16'sd0 : amplifier[0] ? dac_left : dac_left >>> 6;
    assign right = mute ? 16'sd0 : amplifier[0] ? dac_right : dac_right >>> 6;
    // ARM7 and its DMA present the next address before the intervening
    // master edge. Sound registers change only on bus enables. Sample
    // the channel mux here, leaving RAM and live input reads untouched.
    always_ff @(posedge clk)
        if (!bus_ce) audio_data <= audio_read;
    nds_audio sound (
        .clk, .reset, .ce(bus_ce), .valid(io_sel[1]), .addr(a[1]), .wdata(d[1]), .wstrb(lanes[1]),
        .hit(audio_hit), .rdata(audio_read), .mem_valid(audio_req), .mem_addr(audio_addr),
        .mem_wstrb(audio_strobe), .mem_wdata(audio_payload),
        .mem_ready(!audio_ram || (grant == 2 && mem_ready)),
        .mem_rdata(audio_mapped ? mem_rdata : 0), .sample_valid, .left(dac_left), .right(dac_right)
    );
    nds_memory #(.ARM7(1)) audio_memory (
        .addr(audio_addr), .wramcnt, .expanded, .slot_map, .bank_range(bank_range[1]),
        .mapped(audio_mapped), .readonly(audio_ro), .offset(audio_offset)
    );

    logic [31:0] vram9_data;
    logic vram9_reply;
    wire [1:0] swap_ram;
    // An ARM9 swap can read through a load-mode TCM and complete its
    // write privately before the next bus tick. Hold a stalled read as
    // usual, but reserve a second beat only for an external write.
    wire [1:0] swap_read = lock_next & ~use_dma & {1'b1, !local_write9};
    nds_io peripherals (
        .gx_hold, .gx_valid, .gx_write, .gx_addr, .gx_wdata, .gx_ready, .gx_rdata,
        .rtc_pin_low, .swap_read, .display_req, .display_first, .line_start, .vram9_data, .vram9_reply,
        .firmware_present, .firmware_data, .firmware_addr,
        .clk, .reset, .ce(bus_ce), .sleep_tick, .valid(io_sel), .addr(a), .wdata(d), .wstrb(lanes),
        .rdata(io_data), .hit(io_hit), .stall(io_stall), .irq, .wake(unused_wake), .resume_request, .amplifier, .power_off,
        .external_events(events), .wramcnt, .gx_request, .vblank_start(vblank), .hblank_start(hblank),
        .mic_sample, .keys, .pen_down, .lid_closed, .touch_x, .touch_y,
        .pixel_valid, .pixel_x, .pixel_y, .top_rgb, .bottom_rgb
    );

    // ARM7 HALTCNT. Halt waits for any enabled interrupt. In system
    // sleep, only enabled hinge, keypad and RTC events can wake ARM7.
    wire haltcnt = io_sel[1] && a[1] == 32'h04000300 && lanes[1][1];
    always_ff @(posedge clk) begin
        if (reset) begin
            halt7 <= 0;
            lid_sleep <= 0;
        end else if (ce) begin
            if (resume_request) lid_sleep <= 0;
            else if (haltcnt && d[1][15:14] == 3) lid_sleep <= 1;
            if (unused_wake[1]) halt7 <= 0;
            else if (bus_ce && haltcnt && d[1][15:14] == 2) halt7 <= 1;
        end
    end

    // A private ARM9 cycle takes only the CPU off the shared bus.
    // Its DMA controller can still contend for the external port.
    wire private9 = !use_dma[0] && (local9 || reply9);
    for (genvar i = 0; i < 2; i++) begin : port
        logic mapped, readonly;
        // A pending ARM9 reply retires between bus ticks. Like TCM it
        // does not issue another request or wait for a new DMA grant.
        wire off_bus = i == 0 ? (local9 || reply9) : wifi_reply7;
        wire boot_flag = a[i] == 32'h04000300;
        assign use_dma[i] = dma_active[i] && !cpu_wait[i];
        wire dma_hold = !cpu_wait[i] && (dma_active[i] || queued[i]);
        wire halted = i == 1 && halt7;
        wire presented = !reset && (use_dma[i] || (valid[i] && !dma_hold && !halted));
        wire external_access = use_dma[i] || !off_bus;
        assign hold_cpu[i] = (!off_bus && dma_hold) || halted;
        assign req[i] = presented && external_access;
        assign a[i] = use_dma[i] ? dma_addr[i] : addr[i];
        assign d[i] = use_dma[i] ? dma_data[i] : wdata[i];
        assign lanes[i] = use_dma[i] ? dma_lanes[i] : wstrb[i];

        always_ff @(posedge clk) begin
            if (reset) begin
                cpu_wait[i] <= 0;
                post[i] <= 1;
            end else if (bus_ce) begin
                if (!(i == 1 && wifi_reply7))
                    cpu_wait[i] <= !use_dma[i] && req[i] && (!done[i] || swap_read[i]);
                if (io_sel[i] && boot_flag && lanes[i][0]) post[i] <= d[i][0];
            end
        end
        nds_dma #(.ARM7(i==1)) dma (
            .display_req, .display_first, .line_start, .wifi_irq,
            .clk, .reset, .ce(bus_ce), .vblank, .hblank, .gx_request, .card(card_dma[i]),
            .sel(io_sel[i]), .addr(a[i]), .wdata(d[i]), .wstrb(lanes[i]),
            .hit(dma_hit[i]), .rdata(dma_read[i]), .events(dma_irq[i]),
            .busy(dma_active[i]), .queued(queued[i]), .bus_addr(dma_addr[i]),
            .bus_wdata(dma_data[i]), .bus_wstrb(dma_lanes[i]),
            .ack(use_dma[i] && done[i]), .bus_rdata(response[i])
        );
        assign events[i] = card_events[i] | {7'd0, (i == 1 && wifi_irq), 12'd0, dma_irq[i], 8'd0};
        wire scfg = {a[i][31:2],2'b00} == 32'h04004008;
        wire [29:0] reg_word = a[i][31:2];
        wire mbk = reg_word >= 30'h1001010 && reg_word <= 30'h1001018;
        wire [3:0] reg_index = a[i][5:2];
        assign dsi_hit[i] = dsi_memory && (scfg || mbk);
        always_comb begin
            dsi_read[i] = {16'b0,expanded,15'b0};
            if (mbk) begin
                case (reg_index)
                    0,1,2,3,4: dsi_read[i] = slot_map[reg_index[2:0]];
                    5: dsi_read[i] = bank_range[i][0];
                    6: dsi_read[i] = bank_range[i][1];
                    7: dsi_read[i] = bank_range[i][2];
                    default: dsi_read[i] = {8'd0,slot_protect};
                endcase
            end
        end
        wire ctrl_write = dsi_memory && bus_ce && io_sel[i] && done[i];
        if (i == 0) begin : global_map
            always_ff @(posedge clk)
                if (reset) expanded <= 0;
                else if (ctrl_write && scfg && lanes[i][1]) expanded <= d[i][15:14] == 2;
            for (genvar n=0; n<5; n++) begin : slot_word
                for (genvar k=0; k<4; k++) begin : slot_byte
                    localparam int LOCK_BIT = n == 0 ? k : 4 + 4*n + k;
                    always_ff @(posedge clk)
                        if (reset) slot_map[n][8*k+:8] <= 0;
                        else if (ctrl_write && mbk && reg_index == n && lanes[i][k] && !slot_protect[LOCK_BIT])
                            slot_map[n][8*k+:8] <= d[i][8*k+:8] & (n == 0 ? 8'h8d : 8'h9f);
                end
            end
        end else begin : protect_map
            for (genvar k=0; k<3; k++) begin : protect_byte
                always_ff @(posedge clk)
                    if (reset) slot_protect[8*k+:8] <= 0;
                    else if (ctrl_write && mbk && reg_index == 8 && lanes[i][k])
                        slot_protect[8*k+:8] <= d[i][8*k+:8] & (k == 0 ? 8'h0f : 8'hff);
            end
        end
        for (genvar n=0; n<3; n++) begin : local_range
            localparam logic [31:0] MASK = n == 0 ? 32'h1ff03ff0 : 32'h1ff83ff8;
            for (genvar k=0; k<4; k++) begin : range_byte
                always_ff @(posedge clk)
                    if (reset) bank_range[i][n][8*k+:8] <= 0;
                    else if (ctrl_write && mbk && reg_index == 5+n && lanes[i][k])
                        bank_range[i][n][8*k+:8] <= d[i][8*k+:8] & MASK[8*k+:8];
            end
        end
        logic legacy_hit, page_hit, saved_hit, page_valid;
        logic [24:0] legacy_offset, page_offset;
        logic [24:14] saved_page;
        logic [23:14] saved_tag;
        logic unused_page_ro;
        wire wram_access = dsi_memory && a[i][31:24] == 8'h03;
        nds_memory #(.ARM7(i==1)) memory (
            .addr(a[i]), .wramcnt, .expanded, .slot_map('0), .bank_range('0),
            .mapped(legacy_hit), .readonly, .offset(legacy_offset)
        );
        nds_memory #(.ARM7(i==1)) wram_page (
            .addr({8'h03,a[i][23:14],14'd0}), .wramcnt, .expanded(1'b0),
            .slot_map, .bank_range(bank_range[i]), .mapped(page_hit),
            .readonly(unused_page_ro), .offset(page_offset)
        );
        wire unused_low_page = |page_offset[13:0];
        // MMIO updates retire on a bus edge. Sample the resulting map on
        // the intervening master edge, before arbitration on the next beat.
        // ARM9 can change page during that interval: retry its first access
        // when the tag differs. Issued backing transfers retain ownership.
        always_ff @(posedge clk) begin
            page_valid <= !reset && !bus_ce;
            saved_tag <= a[i][23:14];
            saved_hit <= page_hit;
            saved_page <= page_offset[24:14];
        end
        wire wait_page = wram_access && !(locked && owner == i) &&
                         (!page_valid || saved_tag != a[i][23:14]);
        assign mapped = wram_access ? saved_hit : legacy_hit;
        assign offset[i] = wram_access ? {saved_page,a[i][13:0]} : legacy_offset;
        // WRAMCNT may change on the other port during a memory wait.
        wire ram = mapped || (locked && owner == i);
        assign swap_ram[i] = swap_read[i] && !readonly;
        // Select the contender from its address space before the tag
        // comparison. Only a confirmed mapping can issue a transfer.
        assign candidate[i] = presented && (wram_access || ram) && !(readonly && |lanes[i]);
        assign mem_req[i] = candidate[i] && ram && !wait_page && external_access;
        assign io_sel[i] = req[i] && !wait_page && !ram;
        assign done[i] = req[i] && !wait_page && (mem_req[i] ? (grant == i && mem_ready) : !io_stall[i]);
        wire [31:0] peripheral = dsi_hit[i] ? dsi_read[i] : io_hit[i] ? io_data[i] : dma_hit[i] ?
                          dma_read[i] : card_hit[i] ? card_data[i] : i == 1 && audio_hit ?
                          audio_data : boot_flag ? {31'd0, post[i]} : 0;
        assign response[i] = ram ? mem_rdata : i == 1 && wifi_hit ? wifi_data : peripheral;
        if (i == 0) begin : arm9
            // Capture side-effecting reads exactly once on the bus tick.
            // Retire on the next enabled ARM9 edge, before the next bus
            // tick. cpu_wait keeps SWP ownership through the write.
            logic [31:0] payload;
            // VRAM already has a registered reply. Take it directly
            // so instructions in LCDC mode keep their fetch cadence.
            wire read_io = !ram && !vram9_reply && !(|lanes[i]);
            always_ff @(posedge clk) begin
                if (reset) reply9 <= 0;
                else if (arm9_ce) reply9 <= bus_ce && done[i] && !use_dma[i] && read_io;
                if (bus_ce) payload <= peripheral;
            end
            assign ready[i] = reply9 || (local9 ? local_ready : done[i] && !use_dma[i] && !read_io);
            assign rdata[i] = reply9 ? payload : local9 ? local_data :
                              vram9_reply ? vram9_data : cpu_ram_data[i];
        end else begin : arm7
            // Capture the Wi-Fi register or RAM word on its only read strobe.
            // ARM7 consumes the saved word on the next bus tick. DMA can
            // use that tick and continues to receive its own live response.
            logic [31:0] wifi_payload;
            wire wifi_read = wifi_hit && !(|lanes[i]) && !use_dma[i];
            always_ff @(posedge clk) begin
                if (reset) wifi_reply7 <= 0;
                else if (bus_ce) begin
                    wifi_reply7 <= done[i] && wifi_read;
                    if (done[i] && wifi_read) wifi_payload <= wifi_data;
                end
            end
            assign ready[i] = wifi_reply7 || (done[i] && !use_dma[i] && !wifi_read);
            assign rdata[i] = wifi_reply7 ? wifi_payload : ram ? cpu_ram_data[i] : peripheral;
        end
        assign transaction_addr[i] = a[i];
        assign transaction_valid[i] = done[i] && io_sel[i];
        assign transaction_write[i] = |lanes[i];
        assign unmapped[i] = io_sel[i] && done[i] && !dsi_hit[i] && !io_hit[i] && !dma_hit[i] &&
                             !card_hit[i] && !(i == 1 && (audio_hit || wifi_hit)) && !boot_flag;
    end

    // Audio has priority. Use the other slots round-robin for CPU/DMA
    // traffic and lock the grant through waits.
    wire sound_access = audio_req && audio_ram;
    // Consider both candidates in parallel with ARM9 TCM decode.
    // Select ARM7 last so a late private hit need not pass through
    // the audio and held-address muxes on the way to the cache.
    wire slot7 = !locked && !sound_access && candidate[1];
    wire take7 = slot7 && (turn || !candidate[0] || private9);
    assign grant = locked ? owner : {sound_access,take7};
    assign mem_valid = !reset && (locked || sound_access || (take7 ? mem_req[1] : mem_req[0]));
    assign mem_addr = take7 ? offset[1] : locked ? saved_addr :
                      sound_access ? audio_offset : offset[0];
    assign mem_wstrb = grant[0] ? lanes[1] : grant[1] ? audio_strobe : lanes[0];
    assign mem_wdata = grant[0] ? d[1] : grant[1] ? audio_payload : d[0];

    always_ff @(posedge clk) begin
        if (reset) begin
            turn <= 0;
            owner <= 0;
            locked <= 0;
            saved_addr <= 0;
        end else if (bus_ce && !mem_valid && (|mem_req)) begin
            // A tentative WRAM contender can still miss its page. The
            // other port gets the next beat while the tag is refreshed.
            turn <= mem_req[1];
        end else if (bus_ce && mem_valid) begin
            owner <= grant;
            // A successful SWP read reserves its physical word for the
            // write beat, even if a DMA or audio request arrives meanwhile.
            locked <= !mem_ready || (grant != 2 && swap_ram[grant[0]]);
            if (!locked) saved_addr <= mem_addr;
            if (mem_ready && grant != 2) turn <= !grant[0];
        end
    end
endmodule
