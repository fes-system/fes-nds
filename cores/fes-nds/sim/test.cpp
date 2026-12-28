// SPDX-License-Identifier: GPL-3.0-or-later
#include "bench.h"
#include "fifo_random.h"
#include <iostream>

constexpr uint32_t STAT = 0x04000004, SYNC = 0x04000180, FIFO = 0x04000184,
    SEND = 0x04000188, RECV = 0x04100000, IME = 0x04000208, IE = 0x04000210,
    FLAGS = 0x04000214, POWER = 0x04000304;

static void ipc(Bench& b) {
    b.reset();
    b.step({SYNC, 0x4a00, 2}, {SYNC, 0x4500, 3});
    auto r = b.step({SYNC}, {SYNC});
    check(r[0] == 0x4a05 && r[1] == 0x450a, "crossed sync nibbles");
    b.step({SYNC, 0x6100, 2}, {SYNC, 0x6200, 2}, false);
    check(b.step({SYNC}, {FLAGS})[0] == 0x4a05, "stalled write");
    check(b.step({FLAGS}, {FLAGS}) == std::array<uint32_t, 2>{0,0}, "stalled sync");
    b.step({SYNC, 0x6100, 2}, {SYNC, 0x6200, 2});
    check(b.step({FLAGS}, {FLAGS}) == std::array<uint32_t, 2>{0x10000,0x10000},
          "both sync flags pending while masked");
    check(!b.dut.irq, "masked IRQ");
    b.step({IE, 0x70000, 4}, {IE, 0x70000, 4});
    b.step({IME, 1, 1}, {IME, 1, 1});
    check(b.dut.irq == 3, "pending interrupts reach both processors");
    b.step({FLAGS, ~0u, 3}, {FLAGS, ~0u, 4});
    check(b.dut.irq == 1, "IF byte strobes");
    b.step({FLAGS, ~0u, 15}, {SYNC, 0x2000, 2});
    check(b.dut.irq == 1, "new event wins simultaneous IF clear");
    b.step({FLAGS, ~0u, 15}, {FIFO, 0x8400, 2});
    b.step({FIFO, 0x8004, 3});
    check(b.step({FLAGS})[0] == 0x20000, "enable send-empty edge");
    b.step({FLAGS, 0x20000, 4});
    check(!b.step({FLAGS})[0], "no repeat interrupt while empty");
    for (unsigned i = 0; i < 16; ++i) b.step({SEND, i + 1, 15});
    check(b.dut.irq == 2, "receive interrupt");
    b.step({SEND, 42, 15}, {FLAGS, 0x40000, 4});
    r = b.step({FIFO}, {FIFO});
    check(r[0] == 0xc106 && r[1] == 0x8601 && !b.dut.irq, "full, overflow and IRQ clear");
    b.step({FIFO, 0xc000, 2}, {RECV}, false);
    check(b.step({FIFO}, {RECV})[1] == 1, "stalled pop");
    b.step({FIFO, 0xc000, 2});
    check(b.step({FIFO})[0] == 0x8104, "error W1C preserves low byte");
    for (unsigned i = 2; i <= 16; ++i) check(b.step({}, {RECV})[1] == i, "FIFO order");
    check(b.dut.irq == 1, "last pop raises send-empty");
    check(b.step({}, {RECV})[1] == 16, "empty returns last word");
    check(b.step({}, {FIFO})[1] == 0xc501, "underflow");
    b.step({FIFO, 8, 1});
    check(!b.step({}, {RECV})[1], "sender flush clears history");
    b.step({SEND, 3, 15});
    b.reset();
    check(b.step({FIFO}, {FIFO}) == std::array<uint32_t, 2>{0x101,0x101} && !b.dut.irq,
          "reset in flight");
}

static void inputs(Bench& b) {
    b.reset();
    b.dut.keys = 0xfff;
    b.dut.lid_closed = b.dut.pen_down = 1;
    auto keys = b.step({0x04000130}, {0x04000130});
    check(keys[0] == 0 && keys[1] == 0, "active-low buttons");
    check(b.step({}, {0x04000134})[1] == 0xbc0000, "lid, pen and XY");
    b.dut.keys = 0;
    b.dut.lid_closed = b.dut.pen_down = 0;
    b.step({}, {}, false);
    check(b.step({}, {0x04000134})[1] == 0x7f0000, "released input");
    b.step({}, {0x04000134, 0xffff, 3});
    check(b.step({}, {0x04000134})[1] == 0x7fc1ff, "RCNT and EXTKEYIN");
    constexpr unsigned rcnt = 0x04000134;
    b.step({}, {rcnt, 0x8000, 3});
    check(b.step({}, {rcnt})[1] == 0x7f8004, "idle RTC SI input");
    b.dut.rtc_pin_low = 1;
    b.step({}, {rcnt, 4, 1});
    check(b.step({}, {rcnt})[1] == 0x7f8000, "asserted RTC overrides SI latch");
    b.step({}, {rcnt, 0x44, 1});
    check(b.step({}, {rcnt})[1] == 0x7f8044, "SI output readback");
    b.dut.rtc_pin_low = 0;
    b.step({}, {rcnt, 0x40, 1});
    check(b.step({}, {rcnt})[1] == 0x7f8040, "SI driven low");
    b.step({}, {rcnt, 0xc100, 3});
    check(b.step({}, {rcnt})[1] == 0x7fc100, "SI outside GPIO mode");
    auto flags = b.step({FLAGS}, {FLAGS});
    check(flags[0] == 0 && flags[1] == 0x400000, "ARM7 lid-open edge");
    b.step({}, {FLAGS, 0x400000, 4});
    check(!b.step({}, {FLAGS})[1], "held-open lid");

    b.dut.lid_closed = 1;
    b.step({}, {IE, 0x400000, 5});
    b.dut.sleep_tick = 1;
    b.dut.external_events = (uint64_t(0x88) << 32) | 8;
    b.step({}, {}, false);
    check(!b.dut.resume_request, "masked RTC woke system");
    b.dut.external_events = 0;
    b.dut.lid_closed = 0;
    b.step({}, {}, false);
    check(b.dut.resume_request && !b.dut.irq, "lid wake with IME clear");
    b.dut.sleep_tick = 0;
    check(b.step({FLAGS}, {FLAGS}) == std::array<uint32_t, 2>{0,0x400080},
          "ARM7 RTC and lid events latch during sleep");
    b.step({}, {FLAGS, 0x400080, 5});
    check(!b.dut.resume_request, "lid wake after acknowledgement");
}

static void sleep_keypad(Bench& b) {
    constexpr uint32_t keys = 0x04000130, keypad = 1u << 12;
    b.reset();
    b.dut.lid_closed = 1;
    b.step({keys, 0x40010000, 12}, {keys, 0xc0030000, 12}); // A vs A and B
    b.step({IE, keypad, 2}, {IE, keypad, 2});
    b.dut.keys = 0xc01;
    b.dut.pen_down = 1;
    b.dut.sleep_tick = 1;
    b.step({}, {keys, 0x40010000, 12}, false);
    check(!b.dut.resume_request && !b.dut.wake, "touch, XY, partial chord or frozen KEYCNT");
    b.dut.keys = 3;
    b.dut.sleep_tick = 0;
    b.step({}, {}, false);
    check(!b.dut.resume_request && !b.dut.wake, "keypad changed during host pause");
    b.dut.sleep_tick = 1;
    b.dut.eval();
    check(b.dut.resume_request, "ARM7 keypad did not wake on matching edge");
    b.step({}, {}, false);
    check(b.dut.resume_request && !b.dut.irq && b.dut.wake == 2, "keypad wake with IME clear");
    b.dut.sleep_tick = 0;
    check(b.step({FLAGS}, {FLAGS}) == std::array<uint32_t,2>{0,keypad}, "sleep keypad IF");
    b.step({}, {FLAGS, keypad, 2});
    check(!b.dut.resume_request, "held chord repeated after acknowledgement");

    // Rearm on release while asleep. IF still latches with IE masked.
    b.step({}, {IE, 0, 2});
    b.dut.sleep_tick = 1;
    b.dut.keys = 0;
    b.step({}, {}, false);
    b.dut.keys = 3;
    b.step({}, {}, false);
    check(!b.dut.resume_request, "masked keypad woke system");
    b.dut.sleep_tick = 0;
    check(b.step({}, {FLAGS})[1] == keypad, "masked keypad did not rearm");
}

static void sleep_rtc(Bench& b) {
    b.reset();
    b.dut.lid_closed = 1;
    b.step({}, {IE, 0x88, 1});
    b.dut.sleep_tick = 1;
    b.dut.external_events = uint64_t(8) << 32;
    b.step({}, {}, false);
    check(!b.dut.resume_request, "timer woke system");
    b.dut.external_events = uint64_t(0x80) << 32;
    b.dut.eval();
    check(b.dut.resume_request, "ARM7 RTC did not wake on interrupt edge");
    b.step({}, {}, false);
    b.dut.external_events = 0;
    b.dut.sleep_tick = 0;
    check(b.step({}, {FLAGS})[1] == 0x80 && b.dut.resume_request && !b.dut.irq,
          "pending RTC wake with IME clear");
    b.step({}, {FLAGS, 0x80, 1});
    check(!b.dut.resume_request, "RTC wake after acknowledgement");
}

static void pen_irq(Bench& b) {
    b.reset();
    constexpr unsigned spi = 0x040001c0;
    auto pen_up = [&] { return (b.step({}, {0x04000134})[1] >> 22) & 1; };
    auto transfer = [&](unsigned byte, bool hold = true) {
        b.step({}, {spi, hold ? 0x8a01u : 0x8201u, 3});
        b.step({}, {spi, byte << 16, 4});
        for (int i = 0; i < 128; ++i) b.step();
    };

    b.dut.pen_down = 1;
    check(!pen_up(), "PENIRQ enabled at reset");
    for (unsigned mode : {1, 2, 3, 0}) {
        transfer(0xd0 | mode);
        transfer(0);
        transfer(0, false);
        b.step({}, {spi, 0, 3});
        check(pen_up() == (mode & 1), "TSC2046 PD0 controls EXTKEYIN after deselect");
        b.dut.pen_down = 0;
        check(pen_up(), "released pen");
        b.dut.pen_down = 1;
        check(pen_up() == (mode & 1), "PENIRQ mode persists on re-touch");
    }

    // The released pen distinguishes the conversion level from idle.
    b.dut.pen_down = 0;
    transfer(0x90);
    check(!pen_up(), "Y measurement pulls PENIRQ low");
    transfer(0);
    check(!pen_up(), "12-bit measurement in progress");
    transfer(0xd8); // start 8-bit X while clocking out 12-bit Y
    check(!pen_up(), "X measurement overlaps Y reply");
    transfer(0);
    check(pen_up(), "8-bit measurement complete");
    transfer(0, false);
    b.dut.pen_down = 1;
    transfer(0xe4);
    check(pen_up(), "AUX measurement holds PENIRQ high");
    transfer(0);
    transfer(0, false);
    check(!pen_up(), "AUX conversion restores pen sense");
}

static void raster(Bench& b) {
    b.reset();
    b.step({STAT, 0x06b8, 3}, {STAT, 0x0138, 3});  // compare 262 and 1
    for (unsigned i = 1; i < Bench::frame; ++i) {
        unsigned y = i / Bench::scanline, h = i % Bench::scanline;
        if ((i % 119) == 0) {
            b.step({}, {}, false);
            check(!b.dut.pixel_valid, "pixel while paused");
        }
        auto r = b.step({STAT}, {STAT});
        unsigned common = (y << 16) | (y >= 192 && y < 262);
        check(r[0] == (common | 0x06b8 | ((y == 262) << 2) | ((h >= 1606) << 1)), "ARM9 raster");
        check(r[1] == (common | 0x0138 | ((y == 1) << 2) | ((h >= 1613) << 1)), "ARM7 raster");
        bool dot = y < 192 && h < 1536 && h % 6 == 5;
        check(b.dut.pixel_valid == dot, "dot enable");
        if (dot) check(b.dut.pixel_x == h/6 && b.dut.pixel_y == y &&
                       b.dut.top_rgb == 0x7fff && b.dut.bottom_rgb == 0x7fff, "LCD off");
    }
    check(b.cycle == 0 && b.step({STAT})[0] == 0x06b8, "frame wrap");
    check(b.step({FLAGS}, {FLAGS}) == std::array<uint32_t, 2>{7,7}, "display events");
}

// Both DISPSTAT ports observe one counter. Adjustments take effect
// between lines, including a write accepted on the last bus enable.
static void vcount(Bench& b) {
    b.reset();
    b.step({STAT, 0xd020, 3}, {STAT, 0xcd20, 3});  // compare 208 and 205
    b.step({IE, 4, 1}, {IE, 4, 1});
    b.step({IME, 1, 1}, {IME, 1, 1});
    auto inspect = [&](unsigned y, unsigned match) {
        auto r = b.step({STAT}, {STAT}, false);
        check((r[0] >> 16) == y && (r[1] >> 16) == y, "shared VCOUNT");
        check((r[0] & 7) == (1u | ((match & 1) << 2)) &&
              (r[1] & 7) == (1u | ((match & 2) << 1)), "VBlank and LYC");
        check(b.dut.irq == match, "VCOUNT interrupt");
    };
    auto end = [&](Access arm9 = {}, Access arm7 = {}) {
        while (b.cycle % Bench::scanline != Bench::scanline-1) b.step();
        b.step({}, {}, false);
        check(!b.dut.vblank_start && !b.dut.hblank_start && !b.dut.line_start,
              "display DMA triggered in VBlank");
        b.step(arm9, arm7);
    };
    while (b.cycle < 201*Bench::scanline) b.step();
    end({STAT, 208u<<16, 12});  // old line outside safe interval
    inspect(202, 0);
    end();
    end();
    b.step({STAT, 208u<<16, 12});
    b.step({}, {STAT, 206u<<16, 12}, false);
    inspect(204, 0);
    end();
    inspect(208, 1);  // skipped 205 must never set ARM7 IF
    b.step({FLAGS, 4, 1});
    end({}, {STAT, 205u<<16, 12});
    inspect(205, 2);
    b.step({}, {FLAGS, 4, 1});
    b.step({STAT, 212u<<16 | 0xd020, 15});
    b.step({}, {STAT, 213u<<16, 12});  // unsafe target
    end();
    inspect(212, 0);
    b.step({}, {STAT, 202u<<16, 12});
    end();
    inspect(202, 0);
    end();
    inspect(203, 0);  // the override is consumed exactly once
    end({STAT, 207u<<16, 12}, {STAT, 211u<<16, 12});
    inspect(207, 0);  // deterministic simultaneous writes
    for (unsigned y = 207; y < 262; ++y) end();
    while (b.cycle % Bench::scanline != Bench::scanline-1) b.step();
    b.step({}, {}, false);
    check(b.dut.line_start && !b.dut.vblank_start, "missing line-zero DMA");
    b.step();
    check(b.step({STAT}, {STAT}) == std::array<uint32_t, 2>{0xd020,0xcd20},
          "VCOUNT adjustment survived wrap");
}

static void video(Bench& b) {
    b.reset();
    b.step({POWER, 0x8203, 3});
    b.step({0x04000240, 0x009c0081, 5});  // Mode 4 ignores the C offset bits.
    // One asymmetric tile, two palette banks, every combination of flips.
    for (unsigned side = 0; side < 2; ++side) {
        uint32_t io = 0x04000000 + 0x1000*side;
        uint32_t vram = 0x06000000 + 0x200000*side;
        uint32_t pal = 0x05000000 + 0x400*side;
        for (unsigned i = 0; i < 32; ++i)
            b.step({pal + (i & ~1u)*2, (i + side*128) << ((i&1)*16), uint8_t(i&1 ? 12 : 3)});
        for (unsigned y = 0; y < 8; ++y) {
            uint32_t row = 0;
            for (unsigned x = 0; x < 8; ++x) row |= ((x + 3*y) & 15) << (x*4);
            b.step({vram + 4*y, row, 15});
        }
        for (unsigned i = 0; i < 1024; i += 2) {
            uint32_t entry = ((i & 2) << 10) | ((i & 32) << 7);
            b.step({vram + 0x800 + i*2, entry | ((entry | 0x400) << 16), 15});
        }
        b.step({io + 8, 0x100, 3});
        b.step({io + 16, side ? 0x00fe00fdu : 0x00030002u, 15});
        // A-only DISPCNT bits must not blank engine B.
        b.step({io, side ? 0x3f4f0108u : 0x10100u, 15});
        check(b.step({io})[0] == 0x10100, "engine-specific DISPCNT");
    }
    for (unsigned swap = 0; swap < 2; ++swap) {
        if (swap) b.step({POWER, 0x0203, 3});
        b.next_frame();
        unsigned count = 0;
        for (unsigned i = 0; i < Bench::frame; ++i) {
            b.step();
            if (!b.dut.pixel_valid) continue;
            for (unsigned s = 0; s < 2; ++s) {
                unsigned x = (count % 256 + (s ? 253 : 2)) & 255;
                unsigned y = (count / 256 + (s ? 254 : 3)) & 255;
                unsigned u = (x & 7) ^ (x & 8 ? 7 : 0);
                unsigned v = (y & 7) ^ (x & 16 ? 7 : 0);
                unsigned c = (u + 3*v) & 15;
                unsigned expected = 128*s + c + ((c && (y & 8)) ? 16 : 0);
                check((s == swap ? b.dut.top_rgb : b.dut.bottom_rgb) == expected, "text BG pixel");
            }
            ++count;
        }
        check(count == 256*192, "visible pixel count");
    }
}

int main() try {
    Bench b;
    ipc(b);
    random_fifo(b);
    std::cout << "PASS IPC, IRQ and 10000 dual-port FIFO trials\n";
    inputs(b);
    sleep_keypad(b);
    sleep_rtc(b);
    pen_irq(b);
    raster(b);
    vcount(b);
    video(b);
    std::cout << "PASS 263-line LCD timing, both 256x192 panels and display swap\n";
} catch (const std::exception& e) {
    std::cerr << "FAIL " << e.what() << '\n';
    return 1;
}
