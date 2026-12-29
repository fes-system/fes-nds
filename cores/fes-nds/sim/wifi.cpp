// SPDX-License-Identifier: GPL-3.0-or-later
#include "Vnds_wifi.h"
#include <cstdint>
#include <cstdio>
#include <stdexcept>

static constexpr uint32_t io = 0x04808000, ram = 0x04804000;

static void check(bool ok, const char* message) {
    if (!ok) throw std::runtime_error(message);
}

struct Bench {
    Vnds_wifi d;
    unsigned interrupts = 0;

    uint32_t step(uint32_t address = 0, uint32_t data = 0, unsigned strobe = 0,
                  bool ce = true) {
        d.clk = 0;
        d.ce = 0;
        d.valid = address != 0;
        d.addr = address;
        d.wdata = data;
        d.wstrb = strobe;
        d.eval();
        if (ce) {
            d.clk = 1;
            d.eval();
            d.clk = 0;
            d.ce = 1;
            d.eval();
        }
        check(d.hit == (!d.reset && (address & 0xffff0003u) == 0x04800000),
              "Wi-Fi window decode");
        if (d.irq && ce) ++interrupts;
        uint32_t value = d.rdata;
        d.clk = 1;
        d.eval();
        return value;
    }
    void reset() {
        d.power = 1;
        d.reset = 1;
        step(0, 0, 0, false);
        d.reset = 0;
        interrupts = 0;
    }
    void idle(int cycles) {
        while (cycles--) step();
    }
    void wr(unsigned reg, uint16_t data) {
        step(io + (reg & ~3u), uint32_t(data) << ((reg & 2) * 8), (reg & 2) ? 12 : 3);
    }
    uint16_t rd(unsigned reg) {
        return step(io + (reg & ~3u)) >> ((reg & 2) * 8);
    }
    void serial(unsigned command) {
        wr(0x158, command);
        check(rd(0x15e) == 1, "BB command did not start");
        idle(8);
        check(!rd(0x15e), "BB command did not finish");
    }
};

static void register_readback(Bench& b) {
    b.reset();
    struct Word { unsigned offset, mask, initial; };
    const Word words[] = {
        {0x058, 0x0fff1ffe, 0}, {0x05c, 0x00000fff, 0},
        {0x060, 0x1ffe0000, 0}, {0x064, 0x00000fff, 0},
        {0x068, 0x00001ffe, 0}, {0x06c, 0x00000fff, 0},
        {0x074, 0x0fff1ffe, 0}, {0x120, 0xffff81ff, 0x48400048},
        {0x124, 0x0000ffff, 0}, {0x128, 0x0000ffff, 0},
        {0x130, 0x8fff0fff, 0x80640142}, {0x134, 0x0000ffff, 0x0000ffff},
        {0x140, 0xffffffff, 0x24430000},
    };
    b.wr(4, 1);
    b.wr(6, 0xffff);
    check(b.rd(6) == 0x7f && (b.rd(4) & 1), "mode configuration changed mode");
    for (unsigned pattern : {0xffffu, 0x5a5au, 0xa5a5u}) {
        for (auto w : words) {
            b.wr(w.offset, pattern);
            b.wr(w.offset + 2, pattern);
        }
        for (auto w : words)
            check(b.step(io + w.offset) == ((pattern * 0x10001u) & w.mask),
                  "Wi-Fi buffer/configuration register readback");
    }
    b.wr(4, 0x4000);
    check(!b.rd(6), "mode configuration reset");
    for (auto w : words)
        check(b.step(io + w.offset) == (0xa5a5a5a5u & w.mask), "soft reset lost configuration");
    b.d.power = 0;
    b.step();
    b.d.power = 1;
    for (auto w : words)
        check(b.step(io + w.offset) == w.initial, "Wi-Fi power reset");
}

static void defaults_and_ram(Bench& b) {
    b.reset();
    for (unsigned page : {0, 1, 6, 7, 8, 9, 14, 15})
        check(b.step(0x04800000 + 4096 * page) == 0x1440, "original DS ID mirror");
    b.step(0x04810000);
    b.step(0x047ffffc);
    b.step(io + 1);
    check(b.step(io + 0x2000) == 0, "reserved page");
    check(b.rd(0x36) == 1 && b.rd(0x38) == 3 && b.rd(0x3c) == 0x200 &&
          b.rd(0x19c) == 4 && b.rd(0x214) == 9, "power defaults");
    check(b.step(io + 0x50) == 0x48004000 && b.rd(0x2c) == 0x707 &&
          !b.rd(0xb6) && !b.rd(0x10), "idle defaults");
    b.step(io + 0x18, 0x98761234, 15);
    b.wr(0x1c, 0xab54);
    b.wr(0x2a, 0xffff);
    b.wr(0x28, 0xffff);
    b.wr(0x56, 0xffff);
    b.wr(4, 0x2001);
    check(!b.rd(0x56) && b.rd(4) == 1 && b.step(io + 0x28) == 0x07ff000f &&
          b.rd(0x1c) == 0xab54 && b.step(io + 0x18) == 0x98761234, "mode bit 13");
    b.wr(0x12, 0x1234);
    b.wr(4, 0x4000);
    check(!b.rd(0x1c) && !b.step(io + 0x18) && !b.step(io + 0x28) &&
          b.rd(0x12) == 0x1234, "selective soft reset");

    for (unsigned i = 0; i < 8192; i += 4) b.step(ram + i, 0xabcd0000 | i, 15);
    for (unsigned i = 0; i < 8192; i += 4)
        check(b.step(ram + 0x8000 + i) == (0xabcd0000 | i), "8 KiB alias");
    b.step(ram, 0x55667788, 3);
    check(b.step(ram + 0x8000) == 0xabcd7788, "forward low half through alias");
    check(b.step(ram + 4) == 0xabcd0004, "adjacent word after low write");
    b.step(ram + 8, 0, 15, false);
    b.step(ram + 0x8000, 0x43210000, 12);
    check(b.step(ram) == 0x43217788 && b.step(ram + 8) == 0xabcd0008,
          "forward high half and ignore paused write");
    b.step(ram, 0, 5);
    b.step(ram, 0, 15, false);
    check(b.step(ram) == 0x43217788, "halfword writes and CE");
    b.wr(0x220, 2);
    b.step(ram, 0, 15);
    check(!b.step(ram + 0x8000), "locked RAM");
    b.wr(0x220, 0);
    b.d.power = 0;
    b.step(ram, 0, 15);
    check(!b.step(ram) && !b.rd(0), "unpowered access");
    b.d.power = 1;
    check(b.step(ram) == 0x43217788 && !b.rd(0x12), "RAM retention and power reset");
    uint16_t a = b.rd(0x44), c = b.rd(0x44);
    check(a != c && c < 2048, "latched random register");
}

static void power_and_serial(Bench& b) {
    b.reset();
    check(b.rd(0x160) == 0x100 && b.rd(0x168) == 0x800d &&
          b.rd(0x15c) == 0xb5, "BB defaults");
    b.wr(0x158, 0x6000);
    check(!b.rd(0x15e), "BB disabled");
    b.wr(0x36, 0);
    b.wr(0x158, 0x6000);
    check(!b.rd(0x15e), "BB powerdown");
    b.wr(0x168, 0);
    b.serial(0x6000);
    check(b.rd(0x15c) == 0x6d, "BB chip ID");
    b.wr(0x15a, 0x34af);
    b.serial(0x5001);
    b.serial(0x5000);
    b.serial(0x6001);
    check(b.rd(0x15c) == 0xaf, "BB stored byte");
    b.serial(0x6000);
    check(b.rd(0x15c) == 0x6d, "BB chip ID is read only");
    b.serial(0x500d);
    b.serial(0x600d);
    check(!b.rd(0x15c), "BB reserved index");
    check(b.rd(0x184) == 24 && b.step(io + 0x17c) == 0xc0080800, "RF defaults");
    b.wr(0x17e, 0x0123);
    check(!b.rd(0x180), "RF low data should only latch");
    b.wr(0x17c, 0x0023);
    check(b.rd(0x180) == 1, "RF transfer did not start");
    b.idle(24);
    check(!b.rd(0x180) && b.step(io + 0x17c) == 0x01230023, "RF serial latches");
    b.wr(0x184, 0xffff);
    check(b.rd(0x184) == 0x413f, "RF mask");

    b.wr(0x12, 0x800);
    b.wr(4, 1);
    b.wr(0x3c, 2);
    check(b.rd(0x3c) == 0 && b.rd(0x10) == 0x800 && b.interrupts == 1, "wake event");
    b.wr(0x40, 0x8001);
    check(b.rd(0x3c) == 0x200 && b.rd(0x19c) == 0x46, "forced sleep");
    b.wr(0x40, 0x8000);
    b.wr(0x2d0, 1);
    check(b.rd(0x3c) == 0x300 && b.rd(0x2d0) == 1, "pending forced wake");
    b.wr(0x2d0, 0);
    check(!b.rd(0x3c) && b.interrupts == 1, "acknowledged forced wake");
}

static void clocks_and_interrupts(Bench& b) {
    b.reset();
    b.wr(0x21c, 0xffff);
    check(b.rd(0x10) == 0xfbff && !b.interrupts, "masked interrupt flags");
    b.wr(0x12, 0xffff);
    b.step(0, 0, 0, false);
    b.wr(0x10, 0x800);
    b.wr(0x21c, 0x800);
    b.idle(3);
    check(b.interrupts == 1, "primary interrupt is edge triggered");
    b.wr(0x10, 0xffff);
    b.wr(0xea, 2);
    check(b.rd(0x10) == 0x4000 && !b.rd(0xea) && b.interrupts == 2, "forced compare");
    b.wr(0x10, 0xffff);
    b.wr(0xe8, 1);
    b.idle(100);
    check(!b.step(io + 0xf8), "oscillator gated");
    b.wr(0x36, 0);
    b.idle(335140);
    b.wr(0xe8, 0);
    check(b.step(io + 0xf8) == 10000, "fractional microsecond clock");
    b.step(io + 0xf8, 0xffffffff, 15);
    b.step(io + 0xf0, 0x3ff, 15);
    b.step(io + 0xf4, 1, 15);
    check(!b.step(io + 0xf0), "compare resolution");
    b.step(io + 0xe8, 0x10001, 15);
    b.idle(33);
    for (int i = 0; i < 40; ++i) b.step(0, 0, 0, false);
    check(b.step(io + 0x10, 0xffff, 3) == 0xffff0000, "early compare");
    check(b.rd(0x10) == 0x4000 && b.interrupts == 3, "compare wins over W1C");
    check(!b.step(io + 0xf8) && b.step(io + 0xfc) == 1, "64-bit carry");
}

int main() {
    try {
        Bench b;
        register_readback(b);
        defaults_and_ram(b);
        power_and_serial(b);
        clocks_and_interrupts(b);
        std::puts("PASS DS ARM7 offline Wi-Fi RAM, power, serial latches, US counter and IRQ");
        return 0;
    } catch (const std::exception& e) {
        std::fprintf(stderr, "Wi-Fi failure: %s\n", e.what());
        return 1;
    }
}
