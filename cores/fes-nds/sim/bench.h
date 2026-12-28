// SPDX-License-Identifier: GPL-3.0-or-later
#pragma once
#include "Vnds_io.h"
#include <array>
#include <cstdint>
#include <stdexcept>
#include <string>

struct Access {
    uint32_t addr = 0, data = 0;
    uint8_t strobe = 0;
};

inline void check(bool condition, const char* message) {
    if (!condition) throw std::runtime_error(message);
}

struct Bench {
    Vnds_io dut;
    unsigned cycle = 0;
    static constexpr unsigned scanline = 355 * 6, frame = scanline * 263;

    void reset() {
        dut.clk = 0;
        dut.ce = dut.sleep_tick = 0;
        dut.reset = 1;
        dut.rtc_pin_low = 0;
        dut.keys = dut.lid_closed = dut.pen_down = 0;
        dut.touch_x = dut.touch_y = 0;
        dut.mic_sample = 0;
        dut.firmware_data = dut.firmware_present = 0;
        dut.external_events = dut.swap_read = 0;
        dut.addr = dut.wdata = 0;
        dut.valid = dut.wstrb = 0;
        dut.eval();
        dut.clk = 1;
        dut.eval();
        dut.reset = 0;
        cycle = 0;
    }

    std::array<uint32_t, 2> step(Access a = {}, Access b = {}, bool ce = true) {
        // The machine has a master clock between bus enables. This is
        // the second phase of a packed VRAM access.
        if (ce && dut.ce) {
            dut.ce = 0;
            dut.clk = 0;
            dut.eval();
            dut.clk = 1;
            dut.eval();
        }
        dut.clk = 0;
        dut.ce = ce;
        dut.valid = (a.addr != 0) | ((b.addr != 0) << 1);
        dut.addr = a.addr | (uint64_t(b.addr) << 32);
        dut.wdata = a.data | (uint64_t(b.data) << 32);
        dut.wstrb = a.strobe | (b.strobe << 4);
        dut.eval();
        check(!dut.stall, "single-beat bench stalled");
        if (dut.hit != dut.valid) {
            uint32_t bad = ((dut.hit ^ dut.valid) & 1) ? a.addr : b.addr;
            throw std::runtime_error("unexpected address decode at " + std::to_string(bad));
        }
        auto data = dut.rdata;
        dut.clk = 1;
        dut.eval();
        if (ce) cycle = (cycle + 1) % frame;
        return {uint32_t(data), uint32_t(data >> 32)};
    }

    void next_frame() {
        while (cycle != 0) step();
    }
};
