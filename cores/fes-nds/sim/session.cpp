// SPDX-License-Identifier: GPL-3.0-or-later
// Boot original dual-CPU guests through the single Bank B user port.
// Upload through the stopped host port, model both memories independently,
// and check the published HPS capture and host readback after STOP.
#include "Vnds_session.h"
#include "image.h"
#include <array>
#include <iostream>
#include <memory>
#include <random>

struct Session {
    enum class Guest { Probe, Save, Cube };
    const Guest guest;
    Vnds_session dut;
    Bytes ram = Bytes(0x435000), rom;
    static constexpr uint32_t grant = 0x30000000, slot = 0x200000;
    Bytes hps = Bytes(0x1100000);
    uint32_t win_offset = 0;
    unsigned beats = 0, responses = 0;
    bool accepted = false, restarting = true;
    Bytes save = Bytes(65536, 0xff);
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
        if (guest == Guest::Probe) store(image.ram, 0x430018, word(image.ram, 0x400004));
        check(!(image.rom.size() & 3), "diagnostic alignment");
        rom.resize(image.rom.size());
        dut.rtc_bcd = 0x24010101000000ull;
        dut.pen_down = dut.keys = dut.lid_closed = dut.mic_sample = 0;
        dut.touch_x = dut.touch_y = 256;
        dut.axi_rresp = dut.axi_bresp = 0;
        dut.axi_rlast = 1;
        dut.window_reset_n = dut.grant_valid = 0;
        dut.host_read = dut.host_write = dut.beacon_valid = dut.fault_clear = 0;
        dut.memory_ready = 1;
        dut.reset = dut.axi_reset = 1;
        step();
        dut.window_reset_n = 1;
        dut.axi_reset = 0;
        step();
        dut.reset = 0;
        host(12, image.rom.size());
        host(16, 8); // 64 KiB EEPROM and erased, synthetic firmware
        host(8, 0x4c4f4144);
        // Model starts with cleared RAM and a blank save. Stage all nonzero
        // words, including the two CPU segments, bootstrap and boot records.
        for (size_t i = 0; i < image.ram.size(); i += 4) {
            uint32_t value = word(image.ram,i);
            if (value) host(0x40000000+i, value);
        }
        for (size_t i = 0; i < rom.size(); i += 4) host(0x60000000+i, word(image.rom,i));
        check(dut.loaded && rom == image.rom && ram == image.ram, "host upload failed");
        writes = 0;
        host(8, 0x52554e21);
        for (int i = 0; i < 50; ++i) step();
        check(dut.running && !cycles && !dut.win_write, "guest ran before HPS grant");
        dut.grant_base = grant;
        dut.grant_valid = 1;
        // Hold the first HPS write, then reset the whole response path.
        // The abandoned request must disappear before the next grant.
        for (int i = 0; i < 100 && !dut.win_write; ++i) step();
        check(dut.win_write && !dut.window_idle, "missing stalled capture write");
        dut.window_reset_n = dut.grant_valid = 0;
        for (int i = 0; i < 4; ++i) step();
        dut.window_reset_n = 1;
        for (int i = 0; i < 20; ++i) step();
        check(dut.window_idle && !dut.win_write && !cycles, "guard held stale HPS traffic");
        dut.grant_valid = 1;
        restarting = false;
    }

    uint32_t host(uint32_t addr, uint32_t data = 0, bool write = true) {
        dut.host_address = addr;
        dut.host_write = write;
        dut.host_read = !write;
        dut.host_byteenable = 15;
        dut.host_writedata = data;
        for (int i = 0; i < 200; ++i) {
            step();
            if (accepted) break;
        }
        dut.host_read = dut.host_write = 0;
        check(accepted && !dut.host_error && (write || dut.host_readdatavalid), "host port failed");
        return dut.host_readdata;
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
        if (a >= 0x00800000 && a < 0x00810000) return word(save, a-0x00800000);
        if (a >= 0x00900000 && a < 0x00940000) return 0xffffffff;
        check(a >= 0x20000000 && a < 0x20000000+rom.size()+31, "bad AXI read");
        a -= 0x20000000;
        return a+4 <= rom.size() ? word(rom, a) : 0xffffffff;
    }

    void write() {
        for (unsigned i = 0; i < 8; ++i) {
            uint32_t mask = (strobes >> (4*i)) & 15, a = address+4*i;
            if (!mask) continue;
            if (!dut.running && a >= 0x20000000) store(rom, a-0x20000000, lanes[i], mask);
            else if (!dut.running && a >= 0x430000 && a < 0x435000) store(ram,a,lanes[i],mask);
            else if (a < 0x418000) store(ram, a, lanes[i], mask);
            else {
                check(a >= 0x00800000 && a < 0x00810000, "write outside RAM or save");
                store(save, a-0x00800000, lanes[i], mask);
                programmed += __builtin_popcount(mask);
            }
        }
        ++writes;
    }

    void step() {
        ++clocks;
        const auto random = rng();
        dut.clk = 0;
        dut.pause = restarting || clocks % 271 == 0;
        dut.win_waitrequest = restarting || (random & 3) == 0;
        dut.win_writeresponsevalid = responses && (random & 0x100);
        dut.axi_arready = (random & 0x18) != 0;
        dut.axi_awready = (random & 0x20) != 0;
        dut.axi_wready = (random & 0x40) != 0;
        dut.axi_rvalid = ar && clocks >= response;
        dut.axi_bvalid = aw && w && clocks >= response;
        if (dut.axi_rvalid)
            for (int i = 0; i < 8; ++i) dut.axi_rdata[i] = read(address+4*i);
        dut.eval();
        accepted = (dut.host_write || dut.host_read) && !dut.host_waitrequest;
        capture();
        if (dut.guest_ce) ++cycles;
        if (dut.axi_arvalid && dut.axi_arready) {
            check(!ar && !aw && !w && !dut.axi_arlen && !(dut.axi_araddr & 31), "bad AR");
            ar = true;
            address = dut.axi_araddr;
            ++reads;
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
        if (dut.axi_rvalid && dut.axi_rready) ar = false;
        if (dut.axi_bvalid && dut.axi_bready) {
            write();
            aw = w = false;
        }
        dut.clk = 1;
        dut.eval();
        check(!dut.memory_fault && !dut.fault && !dut.unmapped, "machine or memory fault");
        samples += dut.sample_valid;
        if (dut.pixel_valid) {
            check(pixels%(256*192) == unsigned(dut.pixel_y*256+dut.pixel_x), "raster order");
            if (guest == Guest::Save && cycles > frame)
                check(dut.top_rgb == 0x3e0 && dut.bottom_rgb == 0x3e0, "guest did not verify save");
            ++pixels;
        }
    }

    void run() {
        const unsigned frames = guest == Guest::Probe ? 1 : guest == Guest::Save ? 2 : 3;
        clocks = 0;
        while (cycles < frame*frames && clocks < 2*frame*frames) step();
        std::cout << (guest == Guest::Probe ? "Probe" : guest == Guest::Save ? "Save" : "Cube")
                  << " AXI clocks=" << clocks
                  << " CPU enables=" << cycles << " pixels=" << pixels << " samples=" << samples
                  << " line reads=" << reads << " writes=" << writes << " card lines=" << card
                  << " save bytes=" << programmed << " firmware lines=" << firmware << "\n";
        check(cycles == frame*frames && pixels == 256*192*frames && samples == (560190*frames)/1024,
              "wrong guest or output cadence");
        check(reads && writes && firmware == 1, "cold firmware or RAM path skipped");
        const unsigned header = 0xa00000 + frames*slot - 64;
        check(word(hps,header) == frames && word(hps,header+4) == (192<<16 | 512) &&
              word(hps,header+44) == 0x36355646 && word(hps,header+40) == frames,
              "bad frame commit, geometry or FV56 signature");
        check(word(hps,0x1015000) >= 6*frames && word(hps,0x1015004) == 0x324d4350,
              "missing stereo PCM2 blocks");
        host(8, 0x53544f50);
        for (int i = 0; i < 500 && !dut.window_idle; ++i) step();
        check(dut.window_idle && dut.drained && !beats && !responses, "stop did not drain");
        dut.grant_valid = 0;
        if (guest == Guest::Probe) {
            auto a = host(0x40010000,0,false), b = host(0x40010004,0,false);
            std::cout << "probe ARM9=0x" << std::hex << a << " ARM7=0x" << b << std::dec << "\n";
            check(a == 0x39534150 && b == 0x37534150 && card >= 16, "guest probe failure");
        } else if (guest == Guest::Save) {
            for (unsigned y = 0; y < 192; ++y) for (unsigned x = 0; x < 512; x += 2)
                check(word(hps,0xc00000+1600*y+2*x) == 0x07e007e0, "bad RGB565 guest pixels");
            check(programmed == 256, "incorrect number of save writes");
            for (unsigned i = 0x7f80; i < 0x8080; i += 4)
                check(host(0x40800000+i,0,false) == word(save,i), "save readback failed");
            for (unsigned i = 0; i < save.size(); ++i)
                check(save[i] == (i >= 0x7f80 && i < 0x8080 ?
                      uint8_t(0x53 + 37*(i-0x7f80)) : 0xff), "wrong backup content");
        } else {
            check(host(0x40010000,0,false) == 3 && host(0x4001001c,0,false) == 0,
                  "missing Cube guest commits or geometry loss");
        }
    }

    // Compare the third committed FV56 slot with the direct machine's
    // unscaled capture of the same guest. PPM stacks the panels vertically.
    void check_cube(const std::string& path) const {
        const std::string header = "P6\n256 384\n255\n";
        const auto size = header.size() + 256*384*3;
        const Bytes raw = read_file(path, size);
        check(raw.size() == size && std::equal(header.begin(), header.end(), raw.begin()),
              "expected a raw 256x384 machine capture");
        for (unsigned y = 0; y < 192; ++y) for (unsigned x = 0; x < 512; ++x) {
            const auto idx = header.size() + 3*((y + 192*(x/256))*256 + x%256);
            const unsigned r = raw[idx]>>3, g = raw[idx+1]>>3, b = raw[idx+2]>>3;
            const unsigned expected = (r<<11) | (g<<6) | ((g>>4)<<5) | b;
            const auto addr = 0xa00000 + 2*slot + 1600*y + 2*x;
            const unsigned actual = hps[addr] | (hps[addr+1]<<8);
            check(actual == expected, "Cube FV56 pixel mismatch at " +
                  std::to_string(x) + "," + std::to_string(y));
        }
    }
};

int main(int argc, char** argv) try {
    check(argc == 5, "usage: Vnds_session probe.nds save.nds cube.nds cube.ppm");
    std::make_unique<Session>(argv[1], Session::Guest::Probe)->run();
    std::make_unique<Session>(argv[2], Session::Guest::Save)->run();
    auto cube = std::make_unique<Session>(argv[3], Session::Guest::Cube);
    cube->run();
    cube->check_cube(argv[4]);
    std::cout << "PASS host upload, AXI guest boot, IRQ, card DMA, EEPROM readback, "
                 "98304 Cube pixels via FV56, PCM2 and drain\n";
} catch (const std::exception& e) {
    std::cerr << "FAIL " << e.what() << "\n";
    return 1;
}
