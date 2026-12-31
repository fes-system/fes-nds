// SPDX-License-Identifier: GPL-3.0-or-later
// Boot original dual-CPU guests through the single Bank B user port.
// Upload through the stopped host port, model both memories independently,
// and check the published HPS capture and host readback after STOP.
#include "image.h"
#include "panels.h"
#include <array>
#include <bitset>
#include <iostream>
#include <memory>
#include <optional>
#include <random>

#ifdef NDS_BOARD_GUEST
#include "board_guest.h"
#else
#include "Vnds_session.h"

struct SessionPort {
    Vnds_session dut;

    SessionPort() {
        dut.execution_hold = dut.computer_keys = 0;
        dut.avs_burstcount = 1;
        dut.beacon_valid = 0;
    }
    void falling(bool pause, uint32_t) {
        dut.clk = 0;
        dut.pause = pause;
        dut.eval();
    }
    void rising() {
        dut.clk = 1;
        dut.eval();
    }
};
#endif

struct Session : SessionPort {
    enum class Guest { Probe, Save, Cube, Panels, Beacon, Parquet, DsiMemory, Handoff };
    const Guest guest;
    bool dsi() const { return guest == Guest::DsiMemory || guest == Guest::Handoff; }
    Bytes ram = Bytes(0x435000), rom;
    static constexpr uint32_t extra_base = 0x01400000, nwram_base = 0x00440000;
    Bytes extra, nwram;
    // Bank B is independent of the HPS capture window even though the
    // first FV56 slot has the same relative offset as the GX store.
    static constexpr uint32_t gx_base = 0x00a00000, gx_size = 0x100000;
    static constexpr unsigned gx_bank_beats = (gx_size/2)/32;
    Bytes gx = Bytes(gx_size);
    std::bitset<gx_size/32> gx_written, gx_read;
    std::bitset<2> adjacent_banks, delayed_banks;
    unsigned gx_bursts = 0, gx_reads = 0, gx_writes = 0;
    unsigned gx_first = 0, gx_adjacent = 0;
    bool lower = false;
    static bool gx_address(uint32_t a) { return a >= gx_base && a < gx_base+gx_size; }
    static constexpr uint32_t grant = 0x30000000, slot = 0x200000;
    static constexpr uint32_t frame_base(unsigned sequence) {
        return 0xa00000 + ((sequence-1)%3)*slot;
    }
    Bytes hps = Bytes(0x1100000);
    uint32_t win_offset = 0;
    unsigned beats = 0, responses = 0;
    bool accepted = false, restarting = true;
    Bytes save = Bytes(65536, 0xff), flash = Bytes(0x40000, 0xff);
    std::mt19937 rng{0x9a71};
    unsigned clocks = 0, cycles = 0, pixels = 0, samples = 0;
    unsigned reads = 0, writes = 0, card = 0, firmware = 0, programmed = 0;
    bool ar = false, aw = false, w = false;
    uint32_t address = 0, strobes = 0;
    std::array<uint32_t, 8> lanes{};
    unsigned response = 0;
    static constexpr unsigned frame = 2*2130*263;

    Session(const std::string& path, Guest program) : guest(program) {
        Image image(read_file(path, Image::max_size));
        if (dsi()) {
            extra.assign(12u << 20, 0xce);
            nwram.assign(768u << 10, 0xd7);
        }
        if (guest == Guest::Probe) store(image.ram, 0x430018, word(image.ram, 0x400004));
        check(!(image.rom.size() & 3), "diagnostic alignment");
        rom.resize(image.rom.size());
        dut.axi_rresp = dut.axi_bresp = 0;
        dut.window_reset_n = dut.window_read = dut.window_write = 0;
        dut.avs_read = dut.avs_write = 0;
        dut.memory_ready = 1;
        dut.reset = dut.axi_reset = 1;
        step();
        dut.window_reset_n = 1;
        dut.axi_reset = 0;
        step();
        dut.reset = 0;
        check(host(0,0,false) == 0x4e445331, "loader ID");
        access(8,0x52554e21,true,true); // not loaded, must propagate the error
        access(0x30,0x01000000,true);
        access(0x34,0x240101,true);
        access(0x20,0x2000,true); // keep paused across launch and grant setup
        access(0x24,0x01000100,true);
        check(window(0) == 0x44325748 && window(4) == 0x10000, "HPS window identity");
        stage(image);
        wait_window(stopped);
        window(0x10,grant);
        window(0x18,span);
        window(0x0c,1,true); // zero generation
        window(0x1c,1);
        window(0x10,grant+1);
        window(0x0c,1,true); // unaligned
        window(0x10,grant);
        window(0x18,span/2);
        window(0x0c,1,true); // short span
        check(!dut.grant_valid && window(0x24) == 0x400, "malformed grant accepted");
        window(0x0c,2);
        if (guest == Guest::Probe) {
            // RUN has returned, but the control synchronizer still reports
            // a held guest. An accepted CLEAR must win without a single tick.
            restarting = false;
            access(0x20,0,true);
            launch(3);
            window(0x0c,2);
            for (int i = 0; i < 32; ++i) {
                step();
                check(!cycles && !dut.win_write, "guest raced window withdrawal");
            }
            check(dut.running && !dut.grant_valid, "late CLEAR lost");
            host(8,0x53544f50);
            wait_window(stopped);
            stage(image);
            replace_grant();
            restarting = true;
            access(0x20,0x2000,true);
            stage(image);
        }
        launch(1);

        // Hold the first HPS write, then reset the whole response path.
        // The abandoned request must disappear before the next grant.
        for (int i = 0; i < 100 && !dut.win_write; ++i) step();
        check(dut.win_write && !dut.window_idle, "missing stalled capture write");
#ifdef NDS_BOARD_GUEST
        interrupt_video([this] { step(); });
#endif
        reject_changes(1); // paused is still running
        dut.window_reset_n = 0;
        for (int i = 0; i < 4; ++i) step();
        dut.window_reset_n = 1;
        restarting = false;
        access(0x20,0,true); // grant loss alone must hold the guest
        for (int i = 0; i < 50; ++i) step();
        check(dut.running && !dut.grant_valid && !cycles && !dut.win_write && dut.window_idle,
              "guest or capture ran after grant loss");
        check(!window(0x10) && !window(0x1c) && !window(0x24), "stale window epoch");
        host(8,0x53544f50);
        wait_window(stopped);
        access(0x20,0x2000,true);
        // Take one guest through a complete reload with stale memory.
        // Leave an extra byte outside the file to catch a padded AXI store.
        if (guest == Guest::Save) {
            std::fill(ram.begin(),ram.end(),0xa5);
            std::fill(save.begin(),save.end(),0xa5);
            std::fill(flash.begin(),flash.end(),0xa5);
            image.rom.insert(image.rom.end(),{0x12,0x34,0x56});
            rom.assign(image.rom.size()+1,0xa5);
            stage(image,true);
            check(rom.back() == 0xa5 && ram[0x418000] == 0xa5 && ram[0x42ffff] == 0xa5,
                  "upload crossed a memory window");
        } else stage(image);
        launch(2);
        for (int i = 0; i < 80; ++i) step();
        access(8,0x53544f51,true,true); // one bit from STOP
        check(!cycles && access(0x2c,0,false) == 12, "host pause or grant status");
        if (guest == Guest::Panels) {
            access(0x24,0x81000100,true); // hold pen and A at startup
            access(0x20,1,true);
        } else access(0x20,0,true);
    }

    void stage(const Image& image, bool full = false) {
        check((host(4,0,false)&0x17) == 0x11, "loader not ready and drained");
        host(12, image.rom.size());
        host(16, 8); // 64 KiB EEPROM and erased, synthetic firmware
        host(8, 0x4c4f4144);
        // Verify after all writes so aliases cannot pass by reading back
        // the most recent write. The short runs start from a cleared model
        // and never execute before retrying an interrupted launch.
        const Bytes blank_save(save.size(),0xff), blank_flash(flash.size(),0xff);
        for (bool verify : {false,true}) {
            auto transfer = [&](uint32_t base, const Bytes& src, size_t first, size_t end) {
                for (size_t i = first; i < end; i += 4) {
                    uint32_t value = 0xffffffff;
                    if (i+4 <= end) value = word(src,i);
                    else for (size_t j=end; j>i; --j) value = (value<<8) | src[j-1];
                    if (!full && !value && base == 0x40000000) continue;
                    if (verify) check(host(base+i,0,false) == value, "upload readback");
                    else host(base+i,value);
                }
            };
            transfer(0x40000000,image.ram,0,0x418000);
            transfer(0x40000000,image.ram,0x430000,0x435000);
            if (full) {
                transfer(0x40800000,blank_save,0,blank_save.size());
                transfer(0x40900000,blank_flash,0,blank_flash.size());
            }
            transfer(0x60000000,image.rom,0,image.rom.size());
            for (const auto& region : image.extended)
                transfer(0x40000000+region.offset,region.bytes,0,region.bytes.size());
        }
        if (guest == Guest::DsiMemory)
            check(std::all_of(extra.begin(),extra.end(),[](auto b){ return b == 0; }) &&
                  std::all_of(nwram.begin(),nwram.end(),[](auto b){ return b == 0; }),
                  "DSi launch reused dirty extended memory");
        check(dut.loaded && std::equal(image.rom.begin(),image.rom.end(),rom.begin()) &&
              std::equal(image.ram.begin(),image.ram.begin()+0x418000,ram.begin()) &&
              std::equal(image.ram.begin()+0x430000,image.ram.end(),ram.begin()+0x430000) &&
              save == blank_save && flash == blank_flash, "host upload failed");
        check((host(4,0,false)&0x3f) == 0x39 && host(20,0,false) == image.rom.size(),
              "upload status or file length");
        // Exclude upload verification and the previous launch's cold firmware read.
        reads = card = writes = firmware = 0;
        gx_bursts = gx_reads = gx_writes = gx_adjacent = 0;
        gx_written.reset();
        gx_read.reset();
        adjacent_banks.reset();
        delayed_banks.reset();
    }

    // The window control slave responds on the accepting edge.
    static constexpr uint32_t span = 0x10000000, stopped = 6, granted = 1, faulted = 8;
    uint32_t window(unsigned reg, std::optional<uint32_t> data = {}, bool error = false) {
        dut.window_address = reg;
        dut.window_byteenable = 15;
        dut.window_writedata = data.value_or(0);
        dut.window_write = data.has_value();
        dut.window_read = !data;
        step();
        dut.window_read = dut.window_write = 0;
        check(!dut.window_waitrequest && dut.window_readdatavalid == !data &&
              dut.window_writeresponsevalid == data.has_value() &&
              dut.window_response == (error ? 2 : 0), "window control response");
        return dut.window_readdata;
    }

    void wait_window(uint32_t status) {
        for (int i = 0; i < 500; ++i)
            if (window(8) == status && dut.grant_valid == (status & granted)) return;
        check(false, "window status or synchronized grant timeout");
    }

    void publish(uint32_t generation) {
        wait_window(stopped); // held and drained
        window(0x10,grant);
        window(0x18,span);
        window(0x1c,generation);
        window(0x0c,1);
        wait_window(stopped | granted);
        check(access(0x2c,0,false) == 7, "grant missing from host status");
    }

    void launch(uint32_t generation) {
        publish(generation);
#ifdef NDS_BOARD_GUEST
        if (generation == 1) {
            access(8,0x52554e21,true,true); // GP hold blocks RUN even after grant
            check(!dut.running && dut.loaded && !cycles, "GP hold lost staging");
            release_computer([this] { step(); });
        }
#endif
        host(8,0x52554e21);
    }

    void replace_grant() {
        // The two Avalon slaves are independent. Present RUN, then clear
        // the grant on the same edge that the loader takes the command.
        publish(4);
        dut.avs_address = 8;
        dut.avs_write = 1;
        dut.avs_writedata = 0x52554e21;
        dut.avs_byteenable = 15;
        step();
        check(accepted, "RUN stalled");
        dut.avs_write = 0;
        window(0x0c,2);
        check(dut.running, "CLEAR missed RUN");
        // Before the held status crosses back, publish another base.
        window(0x10,grant+4096);
        check(dut.avs_writeresponsevalid && !dut.avs_response, "RUN failed");
        window(0x1c,5);
        window(0x0c,1);
        for (int i = 0; i < 80; ++i) {
            step();
            check(!cycles && !dut.win_write, "old guest used replacement grant");
        }
        check(dut.grant_valid && dut.running && dut.window_idle, "grant replacement missed");
        host(8,0x53544f50);
        wait_window(stopped | granted);
        window(0x0c,2);
        wait_window(stopped);
    }

    void reject_changes(uint32_t generation) {
        wait_window(granted);
        window(0x10,grant+4096,true);
        window(0x1c,generation+1,true);
        window(0x0c,2,true);
        check(window(0x10) == grant && window(0x1c) == generation &&
              window(0x24) == 0x400 && window(8) == (granted | faulted) &&
              dut.grant_valid, "running window changed");
    }

    uint32_t access(uint32_t addr, uint32_t data, bool write, bool error = false) {
        dut.avs_address = addr;
        dut.avs_write = write;
        dut.avs_read = !write;
        dut.avs_byteenable = 15;
        dut.avs_writedata = data;
        for (int i = 0; i < 200; ++i) {
            step();
            if (accepted) break;
        }
        check(accepted, "Avalon request stalled");
        dut.avs_read = dut.avs_write = 0;
        const auto before = cycles;
        const int limit = dsi() && addr == 0x1c && write &&
                          cursor == 0x60000014 ? 8000000 : 200;
        for (int i = 0; i < limit && !dut.avs_readdatavalid && !dut.avs_writeresponsevalid; ++i)
            step();
        if (addr == 8 && write && data == 0x53544f50)
            check(cycles == before && !dut.running && dut.drained && !ar && !aw && !w,
                  "STOP allowed another guest enable or replied before drain");
        check(dut.avs_readdatavalid == !write && dut.avs_writeresponsevalid == write &&
              dut.avs_response == (error ? 2 : 0), "Avalon response");
        return dut.avs_readdata;
    }

    uint32_t cursor = 0;
    uint32_t host(uint32_t addr, uint32_t data = 0, bool write = true) {
        if (addr < 0x18) return access(addr,data,write);
        if (cursor != addr) access(0x18,addr,true);
        const auto value = access(0x1c,data,write);
        cursor = addr + 4;
        return value;
    }

    void capture() {
        check(!dut.win_read && !dut.fault_no_grant && !dut.fault_outside, "capture grant fault");
        if (dut.win_writeresponsevalid) --responses;
        if (!dut.win_write || dut.win_waitrequest) return;
        check(dut.grant_valid, "write before grant");
        if (!beats) {
            beats = dut.win_burstcount;
            win_offset = dut.win_address-grant;
            check(beats && !(win_offset&15) && win_offset >= 0xa00000 &&
                  win_offset <= hps.size()-16*beats, "capture outside HPS region");
        }
        for (unsigned i = 0; i < 4; ++i)
            store(hps,win_offset+4*i,dut.win_writedata[i],(dut.win_byteenable>>(4*i))&15);
        win_offset += 16;
        if (!--beats) ++responses;
    }

    uint32_t read(uint32_t a) {
        if (a < ram.size()) return word(ram, a);
        if (a >= extra_base && a-extra_base < extra.size()) return word(extra, a-extra_base);
        if (a >= nwram_base && a-nwram_base < nwram.size()) return word(nwram, a-nwram_base);
        if (a >= 0x00800000 && a < 0x00810000) return word(save, a-0x00800000);
        if (a >= 0x00900000 && a < 0x00940000) return word(flash, a-0x00900000);
        if (gx_address(a)) return word(gx, a-gx_base);
        check(a >= 0x20000000 && a < 0x20000000+rom.size()+31, "bad AXI read");
        a -= 0x20000000;
        return a+4 <= rom.size() ? word(rom, a) : 0xffffffff;
    }

    void write() {
        if (gx_address(address)) {
            check(strobes == 0xffffffffu, "partial GX AXI beat");
            for (unsigned i=0; i<8; ++i) store(gx,address-gx_base+4*i,lanes[i]);
            gx_written.set((address-gx_base)/32);
            ++gx_writes;
            return;
        }
        for (unsigned i = 0; i < 8; ++i) {
            uint32_t mask = (strobes >> (4*i)) & 15, a = address+4*i;
            if (!mask) continue;
            if (!dut.running && a >= 0x20000000) store(rom, a-0x20000000, lanes[i], mask);
            else if (!dut.running && a >= 0x00900000 && a < 0x00940000)
                store(flash,a-0x00900000,lanes[i],mask);
            else if (!dut.running && a >= 0x430000 && a < 0x435000) store(ram,a,lanes[i],mask);
            else if (a >= extra_base && a-extra_base < extra.size())
                store(extra, a-extra_base, lanes[i], mask);
            else if (a >= nwram_base && a-nwram_base < nwram.size())
                store(nwram, a-nwram_base, lanes[i], mask);
            else if (a < 0x418000) store(ram, a, lanes[i], mask);
            else {
                check(a >= 0x00800000 && a < 0x00810000, "write outside RAM or save");
                store(save, a-0x00800000, lanes[i], mask);
                if (dut.running) programmed += __builtin_popcount(mask);
            }
        }
        ++writes;
    }

    void step() {
        ++clocks;
        const auto random = rng();
        dut.win_waitrequest = restarting || (random & 3) == 0;
        dut.win_writeresponsevalid = responses && (random & 0x100);
        dut.axi_arready = (random & 0x18) != 0;
        dut.axi_awready = (random & 0x20) != 0;
        dut.axi_wready = (random & 0x40) != 0;
        dut.axi_rvalid = ar && clocks >= response;
        dut.axi_rlast = !lower;
        dut.axi_bvalid = aw && w && clocks >= response;
        if (dut.axi_rvalid)
            for (int i = 0; i < 8; ++i) dut.axi_rdata[i] = read(address+4*i);
        falling(restarting || clocks % 271 == 0, random);
        accepted = (dut.avs_write || dut.avs_read) && !dut.avs_waitrequest;
        capture();
        if (dut.guest_ce) ++cycles;
        if (dut.axi_arvalid && dut.axi_arready) {
            check(!ar && !aw && !w && !(dut.axi_araddr & 31), "bad AR");
            ar = true;
            address = dut.axi_araddr;
            lower = gx_address(address);
            check(dut.axi_arlen == unsigned(lower) && !(lower && (address & 32)),
                  "bad AXI read length or GX pair alignment");
            if (lower) {
                unsigned beat = (address-gx_base)/32;
                check(gx_written[beat] && gx_written[beat+1], "GX read before complete triangle");
                ++gx_bursts;
            } else ++reads;
            if (address >= 0x20000000) ++card;
            if (address == 0x00900000) ++firmware;
            response = clocks + 4 + ((random >> 8) & 15);
        }
        if (dut.axi_awvalid && dut.axi_awready) {
            check(!aw && !ar && !dut.axi_awlen && !(dut.axi_awaddr & 31), "bad AW");
            aw = true;
            address = dut.axi_awaddr;
            response = clocks + 2 + ((random >> 12) & 7);
        }
        if (dut.axi_wvalid && dut.axi_wready) {
            check(!w && !ar && dut.axi_wlast && dut.axi_wstrb, "bad W");
            w = true;
            strobes = dut.axi_wstrb;
            for (int i = 0; i < 8; ++i) lanes[i] = dut.axi_wdata[i];
            response = clocks + 2 + ((random >> 12) & 7);
        }
        if (dut.axi_rvalid && dut.axi_rready) {
            if (gx_address(address)) {
                gx_read.set((address-gx_base)/32);
                ++gx_reads;
                if (!lower) {
                    const bool adjacent = clocks == gx_first+1;
                    gx_adjacent += adjacent;
                    (adjacent ? adjacent_banks : delayed_banks).set((address-gx_base)/(gx_size/2));
                }
            }
            if (lower) {
                // Alternate immediate and delayed upper halves. No second AR.
                gx_first = clocks;
                lower = false;
                address += 32;
                response = clocks + 1 + ((gx_bursts & 1) ? 0 : 1 + ((random >> 8) & 15));
            } else ar = false;
        }
        if (dut.axi_bvalid && dut.axi_bready) {
            write();
            aw = w = false;
        }
        rising();
        check(!dut.memory_fault && !dut.fault && !dut.unmapped, "machine or memory fault");
        samples += dut.sample_valid;
        if (dut.pixel_valid) {
            check(pixels%(256*192) == unsigned(dut.pixel_y*256+dut.pixel_x), "raster order");
            if (guest == Guest::Save && cycles > frame)
                check(dut.top_rgb == 0x3e0 && dut.bottom_rgb == 0x3e0, "guest did not verify save");
            if (guest == Guest::Panels && cycles > frame) {
                unsigned x = dut.pixel_x/8, y = dut.pixel_y/8;
                unsigned keys = cycles > 2*frame ? 2 : 5;
                check(dut.top_rgb == expected(0,x,y,keys) && dut.bottom_rgb == expected(1,x,y,keys),
                      "host A, X or pen state missed the guest");
            }
            ++pixels;
        }
    }

    // The guest sounds its first tap in frame three. Read the actual
    // interleaved samples from the PCM2 ring after capture arbitration.
    void check_beacon() const {
        const unsigned blocks = word(hps,0x1015000);
        check(blocks >= 18 && blocks < 64, "unexpected Beacon capture duration");
        bool audible = false;
        for (unsigned i = 0; i < blocks; ++i) {
            const auto offset = 0x1005000 + 1024*i;
            check(word(hps,offset) == i+1 && word(hps,offset+4) == 0x324d4350 &&
                  !word(hps,offset+16) && word(hps,offset+20) == 48000 &&
                  word(hps,offset+28) == 2, "PCM2 sequence, drops or format");
            uint32_t crc = 0xffffffff;
            for (unsigned j = 64; j < 576; ++j) {
                crc ^= hps[offset+j];
                for (unsigned bit = 0; bit < 8; ++bit)
                    crc = (crc >> 1) ^ ((crc & 1) ? 0xedb88320u : 0);
            }
            check(~crc == word(hps,offset+24), "PCM2 checksum");
            for (unsigned j = 64; j < 576; j += 4) {
                auto pair = word(hps,offset+j);
                if (i < 12) check(!pair, "early Beacon audio");
                if ((pair & 65535) && (pair >> 16)) audible = true;
            }
        }
        check(audible, "no stereo hit in PCM2");
    }

    void check_header(unsigned sequence) const {
        const unsigned header = frame_base(sequence) + slot - 64;
        check(word(hps,header) == sequence && word(hps,header+4) == (192<<16 | 512) &&
              word(hps,header+44) == 0x36355646 && word(hps,header+40) == sequence,
              "bad frame commit, geometry or FV56 signature at frame " + std::to_string(sequence));
    }

    void run(const std::string& reference = {}) {
        const unsigned frames = guest == Guest::Probe ? 1 : guest == Guest::Save ? 2 :
                                guest == Guest::Parquet ? 4 : 3;
        clocks = 0;
        unsigned next = 1;
        bool switched = false, tested = false;
        while (cycles < frame*frames && clocks < 2*frame*frames) {
            if (!tested && cycles) {
                reject_changes(2);
                tested = true;
            }
            if (guest == Guest::Beacon && !switched && cycles >= frame) {
                access(0x24,0x85800480,true); // first target, hold for two frames
#ifdef NDS_BOARD_GUEST
                present(hps, [this] { step(); });
#endif
                switched = true;
            }
            if (guest == Guest::Panels && !switched && cycles >= frame) {
                // The first blank has latched A + pen. Switch to X alone
                // early in the second visible frame for the next poll.
                access(0x20,0x400,true);
                access(0x24,0,true);
                switched = true;
            }
            step();
            // Check the first commit in slot zero before Parquet wraps
            // the three-slot FV56 ring and replaces it with frame four.
            if (guest == Guest::Parquet && cycles == next*frame) check_header(next++);
        }
        std::cout << (guest == Guest::Probe ? "Probe" : guest == Guest::Save ? "Save" :
                      guest == Guest::Cube ? "Cube" : guest == Guest::Beacon ? "Beacon" :
                      guest == Guest::Parquet ? "Parquet" : guest == Guest::DsiMemory ? "DSi memory" :
                      guest == Guest::Handoff ? "DSi handoff" : "Panels")
                  << " AXI clocks=" << clocks
                  << " CPU enables=" << cycles << " pixels=" << pixels << " samples=" << samples
                  << " line reads=" << reads << " writes=" << writes << " card lines=" << card
                  << " GX bursts=" << gx_bursts << " GX read beats=" << gx_reads
                  << " adjacent=" << gx_adjacent << " GX writes=" << gx_writes
                  << " save bytes=" << programmed << " firmware lines=" << firmware << "\n";
        check(cycles == frame*frames && pixels == 256*192*frames && samples == (560190*frames)/1024,
              "wrong guest or output cadence");
        check(reads && (writes || guest == Guest::Panels || guest == Guest::Parquet) && firmware == 1,
              "cold firmware or RAM path skipped");
        if (guest == Guest::Cube) {
            // Three submitted lists, two visible rotations. Check both
            // beats of every triangle in both banks before stopping.
            check(gx_writes >= 3*12*2, "missing Cube GX writes");
            for (unsigned bank : {0u,gx_bank_beats}) for (unsigned beat=0; beat<24; ++beat)
                check(gx_read[bank+beat], "missing Cube GX read");
        } else if (guest == Guest::Parquet) {
            // First submit triangles to the upper bank, then quad
            // strips to the lower. Each quad occupies two slots.
            decltype(gx_written) expected;
            for (unsigned beat=0; beat<2048*2; ++beat) expected.set(gx_bank_beats+beat);
            for (unsigned beat=0; beat<4096*2; ++beat) expected.set(beat);
            check(gx_written == expected && gx_read == expected,
                  "Parquet did not round-trip exactly the 12288 expected GX beats");
        }
        if (guest == Guest::Parquet) check(next == frames+1, "missing Parquet frame commit");
        else check_header(frames);
        check(word(hps,0x1015000) >= 6*frames && word(hps,0x1015004) == 0x324d4350,
              "missing stereo PCM2 blocks");
#ifdef NDS_BOARD_GUEST
        verify_board(hps);
        access(0x20,0x2000,true);
        for (int i = 0; i < 32; ++i) {
            step();
            check(!dut.left && !dut.right, "audio while paused");
        }
#endif
        host(8, 0x53544f50);
        check(gx_reads == 2*gx_bursts, "incomplete GX read burst at STOP");
        if (guest == Guest::Parquet) check(gx_writes == 12288, "extra Parquet GX write through STOP");
        if (guest == Guest::Cube || guest == Guest::Parquet)
            check(adjacent_banks.all() && delayed_banks.all(), "missing adjacent or delayed GX beats");
        wait_window(stopped | granted | faulted);
        check(dut.window_idle && dut.drained && !beats && !responses, "stop did not drain");
        window(0x0c,2);
        wait_window(stopped);
        check(!window(0x24) && access(0x2c,0,false) == 3, "grant not released after STOP");
        if (guest == Guest::Probe) {
            auto a = host(0x40010000,0,false), b = host(0x40010004,0,false);
            std::cout << "probe ARM9=0x" << std::hex << a << " ARM7=0x" << b << std::dec << "\n";
            check(a == 0x39534150 && b == 0x37534150 && card >= 16, "guest probe failure");
        } else if (guest == Guest::Save) {
            for (unsigned y = 0; y < 192; ++y) for (unsigned x = 0; x < 512; x += 2)
                check(word(hps,0xc00000+1600*y+2*x) == 0x07e007e0, "bad RGB565 guest pixels");
            check(programmed == 256, "incorrect number of save writes");
            for (unsigned i = 0; i < save.size(); i += 4)
                check(host(0x40800000+i,0,false) == word(save,i), "save readback failed");
            for (unsigned i = 0; i < save.size(); ++i)
                check(save[i] == (i >= 0x7f80 && i < 0x8080 ?
                      uint8_t(0x53 + 37*(i-0x7f80)) : 0xff), "wrong backup content");
        } else if (guest == Guest::Beacon) {
            check(host(0x40010000,0,false) == 1 && host(0x4001000c,0,false) == 0x58048004 &&
                  host(0x40010010,0,false) == 3, "Beacon score, touch packet or frame");
            check_beacon();
        } else if (guest == Guest::Cube) {
            check(host(0x40010000,0,false) == 3 && host(0x4001001c,0,false) == 0,
                  "missing Cube guest commits or geometry loss");
        }
        if (dsi()) {
            const unsigned base = frame_base(frames);
            for (unsigned y=0; y<192; ++y) for (unsigned x=0; x<512; x+=2)
                check(word(hps,base+1600*y+2*x)==0x07e007e0, "DSi guest result");
        }
        if (guest == Guest::DsiMemory) {
            check(word(ram,0x14000)==17, "DSi first quarter");
            for (unsigned i=0; i<3; ++i)
                check(word(extra,0x14000+i*0x400000)==18+i, "DSi extended quarter");
            check(word(nwram,0)==0x7109cafe, "DSi physical WRAM-A reply");
        }
        if (guest == Guest::Cube || guest == Guest::Parquet)
            check_pixels(reference, frame_base(frames));
    }

    // Compare the final committed FV56 slot with the direct machine's
    // unscaled capture of the same guest. PPM stacks the panels vertically.
    void check_pixels(const std::string& path, unsigned base) const {
        const std::string header = "P6\n256 384\n255\n";
        const auto size = header.size() + 256*384*3;
        const Bytes raw = read_file(path, size);
        check(raw.size() == size && std::equal(header.begin(), header.end(), raw.begin()),
              "expected a raw 256x384 machine capture");
        for (unsigned y = 0; y < 192; ++y) for (unsigned x = 0; x < 512; ++x) {
            const auto idx = header.size() + 3*((y + 192*(x/256))*256 + x%256);
            const unsigned r = raw[idx]>>3, g = raw[idx+1]>>3, b = raw[idx+2]>>3;
            const unsigned expected = (r<<11) | (g<<6) | ((g>>4)<<5) | b;
            const auto addr = base + 1600*y + 2*x;
            const unsigned actual = hps[addr] | (hps[addr+1]<<8);
            check(actual == expected, "FV56 pixel mismatch at " +
                  std::to_string(x) + "," + std::to_string(y));
        }
    }
};

int main(int argc, char** argv) try {
#ifdef NDS_BOARD_GUEST
    check(argc == 2, "usage: Vnds_board_guest touch.nds");
    std::make_unique<Session>(argv[1], Session::Guest::Beacon)->run();
    std::cout << "PASS GP hold/release, board loader, AXI boot, grant recovery, FV56, scanout, PCM2 and I2S\n";
#else
    if (argc == 3 && std::string(argv[1]) == "--dsi-handoff") {
        std::make_unique<Session>(argv[2], Session::Guest::Handoff)->run();
        std::cout << "PASS DSi direct entry, both cartridge segments and two green panels\n";
        return 0;
    }
    if (argc == 3 && std::string(argv[1]) == "--dsi-memory") {
        std::make_unique<Session>(argv[2], Session::Guest::DsiMemory)->run();
        std::cout << "PASS DSi loader, Bank B AXI, WRAM-A and dual-panel FV56\n";
        return 0;
    }
    check(argc == 9, "usage: Vnds_session probe.nds save.nds cube.nds cube.ppm panels.nds touch.nds "
                     "parquet.nds parquet.ppm");
    std::make_unique<Session>(argv[1], Session::Guest::Probe)->run();
    std::make_unique<Session>(argv[6], Session::Guest::Beacon)->run();
    std::make_unique<Session>(argv[5], Session::Guest::Panels)->run();
    std::make_unique<Session>(argv[2], Session::Guest::Save)->run();
    std::make_unique<Session>(argv[3], Session::Guest::Cube)->run(argv[4]);
    std::make_unique<Session>(argv[7], Session::Guest::Parquet)->run(argv[8]);
    std::cout << "PASS Avalon upload, A/X/pen, AXI guest boot, IRQ, card DMA, EEPROM readback, "
                 "12288 Parquet GX beats, 98304 pixels each for Cube and Parquet via FV56, "
                 "Beacon PCM2 audio, HPS grant recovery and drain\n";
#endif
} catch (const std::exception& e) {
    std::cerr << "FAIL " << e.what() << "\n";
    return 1;
}
