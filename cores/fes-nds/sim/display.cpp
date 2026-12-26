// SPDX-License-Identifier: GPL-3.0-or-later
#include "Vnds_display.h"
#include <array>
#include <cstdint>
#include <iostream>
#include <random>
#include <stdexcept>
#include <vector>

static void check(bool ok, const char* message) {
    if (!ok) throw std::runtime_error(message);
}

struct Display {
    static constexpr unsigned base = 0xa0000, slot = 0x20000;
    using Beat = std::array<uint32_t, 4>;
    Vnds_display dut;
    std::mt19937 rng{0x565};
    std::vector<Beat> ram = std::vector<Beat>(3*slot);
    unsigned remaining = 0, address = 0, waits = 0, commits = 0;

    static unsigned color(int x, int y, int frame, int panel) {
        return (y*257 + x + frame*1253 + panel*15487) & 32767;
    }
    static unsigned expected(unsigned rgb) {
        const auto r = rgb&31, g = (rgb>>5)&31, b = rgb>>10;
        return (r<<11) | ((g*2 + (g>=16))<<5) | b;
    }

    void tick(bool block = false) {
        ++dut.clocks;
        dut.avm_waitrequest = block || (rng() & 3) == 0;
        dut.clk = 0;
        dut.eval();
        if (dut.avm_write && dut.avm_waitrequest) ++waits;
        if (dut.avm_write && !dut.avm_waitrequest) {
            if (!remaining) {
                address = dut.avm_address - base;
                remaining = dut.avm_burstcount;
                check(remaining && address < ram.size() && remaining <= ram.size()-address &&
                      (address&255)+remaining <= 256, "burst outside window or crossing page");
            }
            auto offset = address%slot;
            check((offset < 19200 && offset%100 < 64) ||
                  (offset >= 0x1fffc && offset <= 0x1fffe), "write outside row or header");
            for (int i = 0; i < 16; ++i) if ((dut.avm_byteenable >> i) & 1) {
                uint32_t mask = 255u << (8*(i%4));
                auto& word = ram.at(address)[i/4];
                word = (word & ~mask) | (dut.avm_writedata[i/4] & mask);
            }
            if (offset == 0x1fffc && ram[address][0]) ++commits;
            ++address;
            --remaining;
        }
        dut.clk = 1;
        dut.eval();
    }

    void send(unsigned frame, bool overrun = false) {
        const auto before = commits;
        for (int y = 0; y < 192; ++y) {
            bool stop = overrun && y >= 4 && y < 10;
            dut.pixel_y = y;
            for (int x = 0; x < 256; ++x) {
                dut.pixel_valid = 1;
                dut.pixel_x = x;
                dut.top_rgb = color(x,y,frame,0);
                dut.bottom_rgb = color(x,y,frame,1);
                tick(stop);
                dut.pixel_valid = 0;
                for (int i = 0; i < 11; ++i) tick(stop);
            }
            for (int i = 0; i < 12*99; ++i) tick(stop);
        }
        for (int i = 0; i < 500; ++i) tick();
        check(!remaining && commits == before+!overrun, "partial, missing or duplicate commit");
        unsigned start = ((frame-1)%3)*slot;
        const auto& header = ram[start+0x1fffc];
        const auto& signature = ram[start+0x1fffe];
        if (overrun) {
            check(!header[0] && !signature[3], "partial frame remained visible");
            return;
        }
        check(header[0] == frame && header[1] == (512 | 192<<16) &&
              signature[2] == frame && signature[3] == 0x36355646, "bad FV56 descriptor");
        for (int y = 0; y < 192; ++y) for (int x = 0; x < 512; ++x) {
            auto word = ram[start+y*100+x/8];
            auto pixel = uint16_t(word[(x%8)/2] >> ((x&1)*16));
            check(pixel == expected(color(x%256,y,frame,x/256)), "raw RGB or panel order mismatch");
        }
    }
};

int main() try {
    Display display;
    display.dut.reset = 1;
    display.tick();
    display.dut.reset = 0;
    for (int i = 0; i < 100; ++i) display.tick();
    display.send(1);
    display.send(2,true);
    display.send(3);
    display.send(4);
    check(display.waits > 10000, "capture backpressure coverage");
    std::cout << "PASS 294912 FV56 pixels, three slots, aborted frame, recovery, "
              << display.waits << " wait cycles\n";
} catch (const std::exception& e) {
    std::cerr << "FAIL " << e.what() << "\n";
    return 1;
}
