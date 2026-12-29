// SPDX-License-Identifier: GPL-3.0-or-later
// One bus enable per system tick. Port 0 is ARM9, port 1 ARM7. DMA can
// preempt a CPU between requests, but never takes over a stalled request.
module nds_bus (
    input logic [1:0][31:0] diag_pc, output logic [63:0] diag_word,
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
    output logic [22:0] mem_addr,
    output logic [3:0] mem_wstrb,
    output logic [31:0] mem_wdata,
    input logic mem_ready,
    input logic [31:0] mem_rdata,
    input logic signed [11:0] mic_sample,
    input logic [11:0] keys, touch_x, touch_y,
    input logic pen_down, lid_closed,
    output logic sample_valid,
    output logic signed [15:0] left, right,
    output logic pixel_valid,
    output logic [7:0] pixel_x, pixel_y,
    output logic [14:0] top_rgb, bottom_rgb
);
    logic [1:0] dma_active, queued, use_dma, cpu_wait, req, done;
    logic [1:0] io_sel, io_hit, io_stall, dma_hit, unused_wake, post, wramcnt;
    logic [1:0][31:0] a, d, events, dma_addr, dma_data, dma_read, io_data;
    logic [1:0][3:0] lanes, dma_lanes, dma_irq;
    logic display_req, display_first, line_start;
    logic vblank, hblank, halt7, gx_request;
    logic [1:0] mem_req, candidate;
    logic [1:0][22:0] offset;
    logic locked, turn;
    logic [1:0] owner, grant;
    logic [1:0] card_hit, card_dma;
    logic [1:0][31:0] card_data, card_events;
    logic rtc_pin_low;
    logic audio_hit, audio_req, audio_mapped, audio_ro;
    logic [3:0] audio_strobe;
    logic [31:0] audio_payload;
    wire audio_ram = audio_mapped && !(audio_ro && |audio_strobe);
    logic [22:0] audio_offset;
    logic [31:0] audio_data, audio_addr, audio_read;
    logic [22:0] saved_addr;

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
    logic wifi_hit, wifi_irq, wifi_power, speaker_power;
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
        .addr(audio_addr), .wramcnt,
        .mapped(audio_mapped), .readonly(audio_ro), .offset(audio_offset)
    );

    logic [31:0] vram9_data;
    logic vram9_reply;
    wire [1:0] swap_ram;
    // An ARM9 swap can read through a load-mode TCM and complete its
    // write privately before the next bus tick. Hold a stalled read as
    // usual, but reserve a second beat only for an external write.
    wire [1:0] swap_read = lock_next & ~use_dma & {1'b1, !local_write9};
    logic [1:0][9:0] diag_if;
    nds_io peripherals (
        .diag_if,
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
        wire off_bus = i == 0 && (local9 || reply9);
        wire boot_flag = a[i] == 32'h04000300;
        assign use_dma[i] = dma_active[i] && !cpu_wait[i];
        wire dma_hold = !cpu_wait[i] && (dma_active[i] || queued[i]);
        wire halted = i == 1 && halt7;
        wire presented = !reset && (use_dma[i] || (valid[i] && !dma_hold && !halted));
        wire external_access = i != 0 || !private9;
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
        nds_memory #(.ARM7(i==1)) memory (
            .addr(a[i]), .wramcnt,
            .mapped, .readonly, .offset(offset[i])
        );
        // WRAMCNT may change on the other port during a memory wait.
        wire ram = mapped || (locked && owner == i);
        assign swap_ram[i] = swap_read[i] && !readonly;
        assign candidate[i] = presented && ram && !(readonly && |lanes[i]);
        assign mem_req[i] = candidate[i] && external_access;
        assign io_sel[i] = req[i] && !ram;
        assign done[i] = req[i] && (mem_req[i] ? (grant == i && mem_ready) : !io_stall[i]);
        wire [31:0] peripheral = io_hit[i] ? io_data[i] : dma_hit[i] ?
                          dma_read[i] : card_hit[i] ? card_data[i] : i == 1 && audio_hit ?
                          audio_data : i == 1 && wifi_hit ? wifi_data : boot_flag ? {31'd0, post[i]} : 0;
        assign response[i] = ram ? mem_rdata : peripheral;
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
                              vram9_reply ? vram9_data : mem_rdata;
        end else begin : arm7
            assign ready[i] = done[i] && !use_dma[i];
            assign rdata[i] = response[i];
        end
        assign transaction_addr[i] = a[i];
        assign transaction_valid[i] = done[i] && io_sel[i];
        assign transaction_write[i] = |lanes[i];
        assign unmapped[i] = io_sel[i] && done[i] && !io_hit[i] && !dma_hit[i] &&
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
    assign mem_valid = !reset && (locked || sound_access || |mem_req);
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
        end else if (bus_ce && mem_valid) begin
            owner <= grant;
            // A successful SWP read reserves its physical word for the
            // write beat, even if a DMA or audio request arrives meanwhile.
            locked <= !mem_ready || (grant != 2 && swap_ram[grant[0]]);
            if (!locked) saved_addr <= mem_addr;
            if (mem_ready && grant != 2) turn <= !grant[0];
        end
    end
    // Diagnostic only. No path from the monitor to the machine.
    // 100 MHz counter. Trigger on first ARM7 VRAM entry after boot.
    logic [31:0] stamp;
    logic [25:0] post_ticks;
    logic armed, triggered, frozen, wrapped, missed;
    logic [7:0] head, mark;
    logic [1:0][31:0] tap_a, tap_d, tap_pc;
    logic [1:0][3:0] tap_lanes;
    logic [1:0] tap_req, tap_unmapped;
    logic [21:0] flags, old_flags;
    logic [1:0][31:0] old_read;
    logic [1:0][15:0] old_port;
    logic [1:0] last_read;
    logic [31:0] stamp_q;
    logic [1:0] take;
    logic [1:0][31:0] meta;

    always_ff @(posedge clk) begin
        tap_a <= a;
        tap_pc <= diag_pc;
        tap_req <= transaction_valid & {2{bus_ce}};
        tap_unmapped <= unmapped;
        tap_lanes <= lanes;
        for (int j=0; j<2; j++)
            tap_d[j] <= |lanes[j] ? d[j] : response[j];
        flags <= {wifi_irq,wifi_power,diag_if};
        old_flags <= flags;
        stamp_q <= stamp;
    end
    for (genvar n=0; n<2; n++) begin : sample_port
        wire [31:0] adr = tap_a[n];
        wire [15:0] low = adr[15:0];
        wire wr = |tap_lanes[n];
        wire radio_page = n==1 && adr[31:16]==16'h0480;
        wire radio = radio_page && !adr[14];
        wire ipc = adr==32'h04100000 || adr==32'h04000188 ||
                   adr==32'h04000180 || adr==32'h04000184;
        wire ctrl = adr==32'h04000304 || adr==32'h04000204 ||
                    adr==32'h04000210 ||
                    (adr==32'h04000214 && (tap_d[n]&32'h01070000)!=0) ||
                    adr==32'h04000240;
        wire watched = tap_req[n] && (radio || ipc || ctrl);
        wire repeated = last_read[n] && old_port[n]==low && old_read[n]==tap_d[n];
        // Suppress SPI payload and identical polling. Keep IPC and radio state transitions.
        always_ff @(posedge clk) begin
            take[n] <= watched && (wr || !repeated || adr==32'h04100000);
            meta[n] <= {1'b0,n==1,radio_page,adr[20],tap_lanes[n],tap_unmapped[n],
                        flags[21:20],flags[10*n+9 -: 5],low};
            if (reset) last_read[n] <= 0;
            else if (watched) begin
                last_read[n] <= !wr;
                old_read[n] <= tap_d[n];
                old_port[n] <= low;
            end
        end
    end
    logic [1:0][31:0] data_q, pc_q;
    logic [21:0] state_q;
    logic changed, notice;
    logic [31:0] when_q;
    always_ff @(posedge clk) begin
        pc_q <= tap_pc;
        for (int n=0; n<2; n++)
            data_q[n] <= tap_d[n];
        when_q <= stamp_q;
        state_q <= flags;
        changed <= ((flags^old_flags)&22'h3cf0ff)!=0;
        notice <= armed && tap_pc[1][31:24]==8'h06;
    end
    // Accumulate both CPUs through a short arbitration pipeline. Keep
    // simultaneous-side and IRQ observations visible even if a slot is lost.
    wire fire = !triggered && notice;
    wire event_hit = fire || |take || changed;
    logic [127:0] event_q, block;
    logic push;
    wire [31:0] event_info = {1'b1, fire, take, 6'd0, state_q};
    always_ff @(posedge clk) begin
        if (fire || !(|take))
            event_q <= {event_info,pc_q[0],pc_q[1],when_q};
        else if (take[1]) event_q <= {meta[1],data_q[1],pc_q[1],when_q};
        else event_q <= {meta[0],data_q[0],pc_q[0],when_q};
        push <= event_hit && !frozen && !reset;
        if (reset) begin
            stamp <= 0;
            armed <= 0;
            triggered <= 0;
            post_ticks <= 0;
            missed <= 0;
            frozen <= 0;
            wrapped <= 0;
            head <= 0;
            mark <= 0;
        end else begin
            stamp <= stamp+1'b1;
            if (stamp[30]) armed <= 1;
            if (push) begin
                head <= head+1'b1;
                if (&head) wrapped <= 1;
            end
            if (fire) begin
                triggered <= 1;
                mark <= head+8'(push);
                missed <= |take;
            end else if (triggered && !frozen) begin
                post_ticks <= post_ticks+1'b1;
                if (&take) missed <= 1;
                if (post_ticks==26'd29999999 || (push && head==mark+8'd190)) frozen <= 1;
            end
        end
    end

    // 20.48 us per word, indexed by the free-running system clock.
    // Read the tag on both sides of each data read, rejecting split slots.
    wire [10:0] diag_index = stamp[21:11];
    logic [10:0] index_q, index_p;
    always_ff @(posedge clk) begin
        index_q <= diag_index;
        index_p <= index_q;
    end
    // M20K is fully allocated. Write first, then read the frozen ring.
    (* ramstyle = "MLAB, no_rw_check" *) logic [127:0] ring [0:255];
    always_ff @(posedge clk) begin
        if (push && !reset) ring[head] <= event_q;
        block <= ring[diag_index[9:2]];
    end
    wire [31:0] header = {8'hdb,wrapped,missed,1'b0,mark,1'b0,head,4'd3};
    logic [31:0] readback;
    always_ff @(posedge clk) begin
        readback <= index_q[10] ? header : block[32*index_q[1:0] +: 32];
        diag_word <= frozen && !push && !reset ? {readback,8'hdb,index_p,13'h14a3} : 64'd0;
    end

endmodule
