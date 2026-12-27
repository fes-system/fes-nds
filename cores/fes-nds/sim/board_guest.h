// SPDX-License-Identifier: GPL-3.0-or-later
#pragma once
#include "Vnds_board_guest.h"
#include "image.h"
#include <array>
#include <deque>
#include <iostream>
#include <optional>

// Board adapter for the session bench. The guest pauses through loader
// controls on this path. Its Bank B and capture models stay unchanged.
struct SessionPort {
    Vnds_board_guest dut;
    static constexpr unsigned width = 1280, height = 720;
    static constexpr uint32_t framebuffer = 0x20400000;
    std::vector<uint32_t> scan = std::vector<uint32_t>(width*height, 0xff123456);
    std::deque<unsigned> pending;
    std::array<uint16_t, 512*192> raw{};
    unsigned raw_pixels = 0, visible = 0, bursts = 0;
    unsigned pixel_phase = 0, audio_phase = 0, raster = 0, next_line = 725;
    bool last_sclk = false, last_lr = false, aligned = false;
    unsigned bits = 0, audible = 0;
    uint32_t serial = 0;
    std::array<uint32_t, 4> recent{};
    unsigned sample = 0;

    SessionPort() {
        dut.computer_read = dut.computer_write = 0;
        dut.clock_fault = 0;
        dut.stream_ready = dut.video_ready = 1;
        dut.pixel_clk = dut.audio_clk = 0;
        dut.scanout_write = dut.scanout_read = 0;
        dut.avm_readdatavalid = dut.avm_waitrequest = 0;
    }

    // A GPO write only stores a request. Wait for its own GPI toggle,
    // a good signature and a successful command result before proceeding.
    uint32_t toggle = 0;
    template<class Step> uint32_t computer(Step step, unsigned offset,
                                           std::optional<uint32_t> value = {}) {
        dut.computer_address = offset;
        dut.computer_writedata = value.value_or(0);
        dut.computer_write = value.has_value();
        dut.computer_read = !value;
        step();
        dut.computer_write = dut.computer_read = 0;
        check(!dut.computer_waitrequest && !dut.computer_response &&
              dut.computer_readdatavalid == !value &&
              dut.computer_writeresponsevalid == value.has_value(), "computer register access");
        return dut.computer_readdata;
    }

    template<class Step> void command(Step step, uint32_t request) {
        toggle ^= 0x80000000;
        computer(step, 12, request | toggle);
        for (unsigned i = 0; i < 128; ++i) {
            const auto response = computer(step, 16);
            if ((response & 0x800000) != (toggle >> 8)) continue;
            check(response == (0xf5000000 | (toggle >> 8)), "computer command rejected");
            return;
        }
        check(false, "computer command timeout");
    }

    template<class Step> void release_computer(Step step) {
        check(computer(step, 0) == 0x44325a58 && computer(step, 4) == 0x10001 &&
              computer(step, 8) == 1 && computer(step, 24) == 1, "transport or HDMI unavailable");
        command(step, 0x14000000); // quiesce the standard session display
        command(step, 0x13000001); // configure the supported layout
        command(step, 0x02000001); // release execution
    }

    template<class Step> void interrupt_video(Step step) {
        // HDMI loss must leave the capture transaction and its grant intact.
        dut.clock_fault = 1;
        dut.stream_ready = dut.video_ready = 0;
        for (int i = 0; i < 30; ++i) {
            step();
            check(dut.win_write && dut.grant_valid && dut.running && !dut.window_idle,
                  "lost capture on HDMI fault");
        }
        dut.clock_fault = 0;
        dut.stream_ready = dut.video_ready = 1;
    }

    // Sample on each rising BCLK. LRCLK changes one bit before the MSB.
    // The CDC requests the next stereo pair once per 48 kHz frame. Allow
    // the lead time and one full serialization interval at the native rate.
    void audio() {
        if (!last_sclk && dut.HDMI_SCLK) {
            if (last_lr != dut.HDMI_LRCLK) {
                if (aligned) check(bits == 31 && !dut.HDMI_I2S, "I2S slot length or delay bit");
                aligned = true;
                if (!dut.HDMI_LRCLK) {
                    if (serial) {
                        check(std::find(recent.begin(),recent.end(),serial) != recent.end(),
                              "I2S stereo pair did not match guest audio");
                        ++audible;
                    }
                    serial = 0;
                }
                bits = 0;
            } else if (bits++ < 16) {
                serial = (serial << 1) | dut.HDMI_I2S;
            } else check(!dut.HDMI_I2S, "I2S padding");
            last_lr = dut.HDMI_LRCLK;
        }
        last_sclk = dut.HDMI_SCLK;
    }

    // Advance 74.25 MHz pixel and 12.288 MHz audio clocks independently
    // on both halves of each 100 MHz user clock.
    void half(bool high) {
        dut.clk = high;
        bool pixel = false;
        if ((pixel_phase += 74250) >= 100000) {
            pixel_phase -= 100000;
            dut.pixel_clk = !dut.pixel_clk;
            pixel = dut.pixel_clk;
        }
        if ((audio_phase += 12288) >= 100000) {
            audio_phase -= 100000;
            dut.audio_clk = !dut.audio_clk;
        }
        dut.eval();
        check(dut.ddram_clk == high && dut.HDMI_MCLK == dut.audio_clk, "clock routing");
        audio();
        if (pixel && dut.video_de) {
            check(dut.video_rgb == (scan[visible % scan.size()] & 0xffffff), "720p RGB mismatch");
            ++visible;
        }
    }

    void falling(bool, uint32_t random) {
        dut.avm_waitrequest = (random & 3) == 2;
        dut.avm_readdatavalid = !pending.empty() && (random & 0xe000);
        if (dut.avm_readdatavalid) {
            for (unsigned i = 0; i < 4; ++i) dut.avm_readdata[i] = scan.at(pending.front()+i);
            pending.pop_front();
        }
        half(false);
        if (dut.avm_read && !dut.avm_waitrequest) {
            const unsigned addr = dut.avm_address, n = dut.avm_burstcount;
            check(n && n <= 64 && !(addr & 15) && (addr & 4095) + 16*n <= 4096 &&
                  dut.avm_byteenable == 0xffff && addr >= framebuffer &&
                  addr-framebuffer <= 4*scan.size()-16*n, "invalid scanout burst");
            for (unsigned i = 0; i < n; ++i) pending.push_back((addr-framebuffer)/4 + 4*i);
            check(pending.size() <= 511, "scanout outstanding overflow");
            ++bursts;
        }
    }

    void rising() {
        half(true);
        if (!dut.window_reset_n) {
            check(dut.window_waitrequest && dut.scanout_waitrequest, "slave escaped reset");
            raster = 0;
            next_line = 725;
        } else if (dut.beacon_valid) {
            if (next_line == 725) ++raster;
            check(dut.beacon_word == (raster << 10 | next_line), "raster beacon sequence");
            next_line = next_line == 725 ? 0 : next_line == 704 ? 725 : next_line+16;
        }
        if (dut.sample_valid)
            recent[sample++ % recent.size()] = uint32_t(dut.left) << 16 | dut.right;
        if (dut.pixel_valid && raw_pixels < raw.size()) {
            auto rgb565 = [](unsigned c) {
                return ((c & 31) << 11) | ((c & 0x3e0) << 1) | ((c & 0x200) >> 4) | (c >> 10);
            };
            const unsigned i = dut.pixel_y*512 + dut.pixel_x;
            raw.at(i) = rgb565(dut.top_rgb);
            raw.at(i+256) = rgb565(dut.bottom_rgb);
            raw_pixels += 2;
        }
    }

    // Simulate the host consuming a committed raw frame and presenting a
    // separate XRGB8888 scanout buffer. Center both panels at integer 2x.
    template<class Step> void present(const Bytes& hps, Step step) {
        constexpr unsigned commit = 0xbfffc0;
        check(raw_pixels == raw.size() && word(hps,commit) == 1 && word(hps,commit+40) == 1 &&
              word(hps,commit+4) == (192 << 16 | 512) && word(hps,commit+44) == 0x36355646,
              "first FV56 commit");
        check(std::any_of(raw.begin(),raw.end(),[&](uint16_t c) { return c != raw[0]; }),
              "uniform Beacon frame");
        for (unsigned y = 0; y < 192; ++y) for (unsigned x = 0; x < 512; ++x) {
            const unsigned i = 0xa00000 + 1600*y + 2*x;
            const unsigned c = hps.at(i) | hps.at(i+1) << 8;
            check(c == raw[y*512+x], "committed FV56 pixel mismatch");
            const unsigned r = c >> 11, g = (c >> 5) & 63, b = c & 31;
            const unsigned rgb = 0xff000000 | ((r*255/31) << 16) | ((g*255/63) << 8) | b*255/31;
            const unsigned dst = (168+2*y)*width + 128 + 2*x;
            scan[dst] = scan[dst+1] = scan[dst+width] = scan[dst+width+1] = rgb;
        }
        command(step, 0x14000001); // enable the session display
        command(step, 0x14010001); // claim the full-width CPU presenter
        auto reg = [&](uint8_t offset, std::optional<uint32_t> value = {}) {
            dut.scanout_address = offset;
            dut.scanout_writedata = value.value_or(0);
            dut.scanout_write = value.has_value();
            dut.scanout_read = !value;
            step();
            check(!dut.scanout_waitrequest && !dut.scanout_response &&
                  dut.scanout_readdatavalid == dut.scanout_read &&
                  dut.scanout_writeresponsevalid == dut.scanout_write, "scanout register access");
            dut.scanout_write = dut.scanout_read = 0;
            return uint32_t(dut.scanout_readdata);
        };
        check(reg(0) == 0x44325343 && reg(4) == 0x10003, "scanout identity");
        check(reg(0x64) == 0x88774411 && reg(0x68) == 0xaaccddf0 &&
              reg(0x6c) == 0x76543210 && reg(0x70) == 0xfedcba98, "scanout build ID");
        reg(0x10, framebuffer-0x400000); // 8 MiB region, present slot 1
        reg(0x14, 0);
        reg(0x18, 0x800000);
        reg(0x1c, 19);
        reg(0x20, 0);
        reg(0x24, 1);
        reg(0x28, 1);
        reg(0x0c, 1);
    }

    void verify_board(const Bytes& hps) const {
        std::cout << "FV56 pixels=" << raw_pixels << " scanout bursts=" << bursts
                  << " 720p pixels=" << visible << " audible I2S pairs=" << audible << "\n";
        check(raster >= 2 && word(hps,0xbfffe4) == 0x52415354, "missing raster feedback");
        check(visible >= scan.size() && bursts, "incomplete scanout");
        check(audible > 5, "no stereo hit on I2S");
    }
};
