// SPDX-License-Identifier: GPL-3.0-or-later
#include "Vnds_aux.h"
#include <algorithm>
#include <cstdint>
#include <cstdio>
#include <random>
#include <stdexcept>

static constexpr int arm9 = 0, arm7 = 1;
static constexpr uint32_t timer = 0x04000100, keys = 0x04000130, spi = 0x040001c0;
static constexpr uint32_t divcnt = 0x04000280, sqrtcnt = 0x040002b0;

static void check(bool ok, const char* message) {
    if (!ok) throw std::runtime_error(message);
}

struct Bench {
    Vnds_aux d;
    uint64_t events;

    uint32_t step(int cpu = arm9, uint32_t addr = 0, uint32_t data = 0,
                  unsigned strobe = 0, bool ce = true, bool miss = false) {
        d.clk = 0;
        d.ce = ce;
        d.valid = addr ? 1u << cpu : 0;
        d.addr = uint64_t(addr) << (32 * cpu);
        d.wdata = uint64_t(data) << (32 * cpu);
        d.wstrb = strobe << (4 * cpu);
        d.eval();
        check(d.hit == (miss ? 0 : d.valid), "address decode");
        events = d.events;
        uint32_t result = d.rdata >> (32 * cpu);
        d.clk = 1;
        d.eval();
        return result;
    }
    void reset() {
        d.firmware_present = d.firmware_data = 0;
        d.sleep_tick = 0;
        d.reset = 1;
        d.keys = d.touch_x = d.touch_y = d.pen_down = 0;
        d.mic_sample = 0;
        step(0, 0, 0, 0, false);
        d.reset = 0;
    }
    void write64(uint32_t addr, uint64_t data) {
        step(arm9, addr, data, 15);
        step(arm9, addr + 4, data >> 32, 15);
    }
    uint64_t read64(uint32_t addr) {
        uint64_t lo = step(arm9, addr);
        return lo | (uint64_t(step(arm9, addr + 4)) << 32);
    }
};

static constexpr unsigned timer_periods[] = {1, 64, 256, 1024};

static void timers(Bench& b) {
    for (unsigned scale = 0; scale < 4; ++scale) {
        b.reset();
        b.step(arm9, timer, 0x00c4ffff | (scale << 16), 15);
        b.step(arm9, timer, 0, 4, false);
        check(!b.events, "timer advanced when ce=0");
        for (unsigned n = 1; n <= 2 * timer_periods[scale]; ++n) {
            check(b.step(arm9, timer) == (0x00c0ffff | (scale << 16)), "timer 0 control");
            check(b.events == (n % timer_periods[scale] ? 0 : 8), "timer period");
        }
    }
    for (int cpu : {arm7, arm9}) {
        b.reset();
        for (int i = 3; i > 0; --i) b.step(cpu, timer + i * 4, 0x00c7ffff, 15);
        b.step(cpu, timer, 0x0080fffd, 15);
        check((b.step(cpu, timer) & 0xffff) == 0xfffd, "timer start");
        b.step(cpu, timer, 0x42, 1);
        check(!b.events, "early overflow");
        check((b.step(cpu, timer) & 0xffff) == 0xffff, "reload changed running timer");
        check(b.events == (uint64_t(0x70) << (cpu * 32)), "timer carry and IRQ");
        check((b.step(cpu, timer) & 0xffff) == 0xff42, "byte reload");
        b.step(cpu, timer, 0, 4);
        uint32_t frozen = b.step(cpu, timer);
        check(b.step(cpu, timer) == frozen, "stop");
        check(!b.step(1 - cpu, timer), "timer CPU isolation");
    }
}

// Bracket an overflow without assuming which write wins on the edge
// itself. A reload change must leave the running count and divider alone.
static void timer_edges(Bench& b) {
    for (int cpu : {arm9, arm7}) {
        for (unsigned scale = 0; scale < 4; ++scale) {
            const unsigned p = timer_periods[scale];
            b.reset();
            b.step(cpu, timer + 12, 0x00c5ffff, 15);
            b.step(cpu, timer + 8, 0x0086fffe, 15); // Silent carry into timer 3.
            b.step(cpu, timer + 4, 0x00c7fffe, 15);
            b.step(cpu, timer, 0x00c0fffd | (scale << 16), 15);

            // Periods in prescaled ticks become 3, 2, 4 and 4.
            const uint64_t irq[] = {0, 0x08, 0x18, 0x08, 0x58};
            unsigned carries = 0;
            for (unsigned n = 1; n <= 13 * p; ++n) {
                if (n == 3 * p || n == 13 * p) {
                    b.d.sleep_tick = 1;
                    b.step(cpu, timer, 0, 15, false);
                    check(!b.events, "timer fired in sleep");
                    b.d.sleep_tick = 0;
                }
                if (n == 3 * p - 1) b.step(cpu, timer, 0xfe, 1);
                else if (n == 3 * p + 1) b.step(cpu, timer, 0xfffc, 3);
                else b.step();

                const bool overflow = n == 3 * p || n == 5 * p || n == 9 * p || n == 13 * p;
                const auto expected = overflow ? irq[++carries] : 0;
                check(b.events == (expected << (32 * cpu)), "timer reload or cascade IRQ timing");
                if (!overflow) continue;
                auto peek = [&](unsigned i) {
                    return b.step(cpu, timer + 4 * i, 0, 0, false) & 0xffff;
                };
                check(peek(0) == (carries == 1 ? 0xfffeu : 0xfffcu), "timer overflow reload");
                check(peek(1) == 0xfffe + (carries & 1), "first cascade count");
                check(peek(2) == 0xfffe + ((carries >> 1) & 1), "second cascade count");
            }
        }
    }
}

static void keypad(Bench& b) {
    b.reset();
    b.step(arm9, keys, 0x40030000, 12); // A or B
    b.step(arm7, keys, 0x00030000, 4);
    b.step(arm7, keys, 0xfc000000, 8);  // A and B, reserved bits ignored
    b.d.keys = 0xc01;
    check(b.step(arm7, keys) == 0xc00303fe && b.events == 0x1000, "keypad OR");
    b.d.keys = 3;
    b.step();
    check(b.events == (uint64_t(1) << 44), "keypad AND");
    b.step();
    check(!b.events, "held keys retriggered");
    b.d.keys = 0;
    b.step();
    b.d.keys = 2;
    b.step();
    check(b.events == 0x1000, "keypad release");
}

// Reference uses a wider signed domain even for INT64_MIN / -1.
static void math(Bench& b) {
    b.reset();
    b.step(arm7, divcnt, 0, 0, true, true);
    b.step(arm9, divcnt + 32, 0, 15, true, true);
    b.step(arm9, divcnt + 16, 0x12345678, 15);
    b.step(arm9, divcnt + 16, 0xabaabbcc, 5);
    check(b.step(arm9, divcnt + 16) == 0x12aa56cc, "operand byte enables");
    std::mt19937_64 random(0x4e4453);
    const uint64_t edges[] = {0, 1, UINT64_MAX, 0x80000000, 1ull << 63,
                              1ull << 32, 0x7fffffff, INT64_MAX};
    for (unsigned i = 0; i < 4096; ++i) {
        unsigned mode = i % 4;
        uint64_t num = i < 256 ? edges[(i / 4) % 8] : random();
        uint64_t den = i < 256 ? edges[i / 32] : random();
        uint64_t arg = i < 16 ? edges[i / 2] : random();
        b.write64(divcnt + 16, num);
        b.write64(divcnt + 24, den);
        b.write64(sqrtcnt + 8, arg);
        b.step(arm9, divcnt, mode, 3);
        b.step(arm9, sqrtcnt, i & 1, 3);
        for (unsigned j = 0; j < 13; ++j)
            check(b.step(arm9, sqrtcnt) == (0x8000 | (i & 1)), "short square root");
        check(b.step(arm9, sqrtcnt) == (i & 1), "long square root");
        auto root = b.step(arm9, sqrtcnt + 4);
        if (!(i & 1)) arg = uint32_t(arg);
        uint64_t next = uint64_t(root) + 1;
        check(uint64_t(root) * root <= arg && (root == UINT32_MAX || next * next > arg),
              "square root");
        unsigned flags = mode | (den == 0 ? 0x4000 : 0);
        b.step(arm9, divcnt, 0, 3, false);
        for (int j = 16; j < (mode ? 34 : 18); ++j)
            check(b.step(arm9, divcnt) == (flags | 0x8000), "short divide");
        check(b.step(arm9, divcnt) == flags, "long divide or DIV0 flag");

        __int128 n = mode ? int64_t(num) : int32_t(num);
        __int128 d = mode == 2 ? int64_t(den) : int32_t(den);
        uint64_t q = d ? n / d : (n < 0 ? 1 : -1);
        if (!d && !mode) q ^= 0xffffffff00000000ull;
        uint64_t r = d ? n % d : n;
        check(b.read64(divcnt + 32) == q, "quotient");
        check(b.read64(divcnt + 40) == r, "remainder");
    }
}

// Both calculators restart on a write, including the last busy edge.
// Observe the port with ce low so no poll consumes a system cycle.
static void math_timing(Bench& b) {
    constexpr uint32_t num = divcnt + 16, den = divcnt + 24, quo = divcnt + 32, rem = divcnt + 40;
    constexpr uint32_t arg = sqrtcnt + 8, root = sqrtcnt + 4;
    auto peek = [&](uint32_t addr) {
        auto result = b.step(arm9, addr, 0, 0, false);
        check(!b.events, "interrupt pulse during pause");
        return result;
    };
    for (unsigned mode : {0u, 1u, 2u}) {
        b.reset();
        const int cycles = mode ? 34 : 18;
        b.step(arm9, divcnt, mode, 3);
        b.write64(num, -29);
        b.write64(den, 5);
        b.step(arm9, sqrtcnt, mode & 1, 3);
        b.write64(arg, 81);
        b.step(arm7, spi, 0xc100, 3);
        for (int i = 0; i < cycles; ++i) b.step();
        check(peek(quo) == uint32_t(-5) && peek(rem) == uint32_t(-4) && peek(root) == 9,
              "arithmetic setup");

        // Count backwards to a common completion edge. Timer 0 and
        // ARM7 SPI generate the only two interrupts on that edge.
        for (int left = 68; left >= 0; --left) {
            if (left == 64) b.step(arm7, spi, 0x050000, 4);
            else if (left == 2 * cycles) b.step(arm9, num, uint32_t(-47), 15);
            else if (left == cycles) b.step(arm9, den, 7, 1);
            else if (left == 26) b.step(arm9, arg, 121, 15);
            else if (left == 13) b.step(arm9, arg, 144, 1);
            else if (left == 12) b.step(arm9, timer, 0x00c0fff4, 15);
            else b.step();
            check(b.events == (left ? 0 : (1ull << 55) | 8), "math and interrupt overlap");
            check(peek(divcnt) == (mode | (left && left <= 2 * cycles ? 0x8000 : 0)),
                  "division restart boundary");
            check(peek(sqrtcnt) == ((mode & 1) | (left && left <= 26 ? 0x8000 : 0)),
                  "square root restart boundary");
            // An unaccepted parameter write must not restart either operation.
            b.step(arm9, left & 1 ? arg : den, 0, 15, false);
        }
        check(peek(quo) == uint32_t(-6) && peek(quo + 4) == UINT32_MAX &&
              peek(rem) == uint32_t(-5) && peek(rem + 4) == UINT32_MAX && peek(root) == 12,
              "restarted results unavailable when busy cleared");
    }
}

static void serial(Bench& b) {
    b.reset();
    b.step(arm9, spi, 0, 0, true, true);
    b.step(arm7, spi, 0xff0000, 4);
    check(b.step(arm7, spi) == 0, "disabled SPI");
    auto transfer = [&](unsigned control, unsigned byte) {
        b.step(arm7, spi, control, 3);
        b.step(arm7, spi, byte << 16, 4);
        const int clocks = 64 << (control & 3);
        for (int n = 1; n <= clocks; ++n) {
            check((b.step(arm7, spi) & 0xffff) == (control | 0x80), "SPI busy");
            bool irq = n == clocks && (control & 0x4000);
            check(b.events == (uint64_t(irq) << 55), "SPI completion IRQ");
        }
        auto result = b.step(arm7, spi);
        check((result & 0xffff) == control && !b.events, "SPI completed");
        return result >> 16;
    };
    b.d.pen_down = 1;
    b.d.touch_x = 0xdef;
    b.d.touch_y = 0x123;
    transfer(0xca01, 0xd0);
    check(transfer(0xca01, 0) == 0x6f, "touch high byte");
    check(transfer(0xca01, 0x90) == 0x78, "touch pipelined command");
    check(transfer(0xca01, 0) == 0x09 && transfer(0xc201, 0) == 0x18, "touch Y");
    // The sample is taken at command completion. 8-bit replies keep
    // the same leading zero and discard the bottom four ADC bits.
    b.d.touch_x = 0xdf7;
    transfer(0x8a01, 0xd9);
    b.d.touch_x = 0;
    check(transfer(0x8a01, 0) == 0x6f && transfer(0x8a01, 0x98) == 0x80, "8-bit X");
    check(transfer(0x8a01, 0) == 0x09 && transfer(0x8201, 0) == 0, "8-bit Y");
    b.d.pen_down = 0;
    b.d.touch_x = 0xfff;
    transfer(0x8a01, 0xd0);
    check(!transfer(0x8a01, 0) && !transfer(0x8201, 0), "released X");
    transfer(0x8a01, 0x90);
    check(transfer(0x8a01, 0) == 0x7f && transfer(0x8201, 0) == 0xf8, "released Y");
    transfer(0x8802, 0x03);
    transfer(0x8002, 0xff);
    transfer(0x8803, 0x87);
    check(transfer(0x8003, 0) == 3, "power gain mirror");

    auto power = [&](unsigned reg, unsigned data) {
        transfer(0x8800, reg);
        return transfer(0x8000, data);
    };
    auto adc = [&](int input, unsigned command) {
        b.d.mic_sample = input & 0xfff;
        transfer(0x8a01, command);
        // The reply must hold one conversion even if the input changes.
        b.d.mic_sample = (~input) & 0xfff;
        unsigned high = transfer(0x8a01, 0);
        return (high << 8) | transfer(0x8201, 0);
    };
    check(power(0x82, 0) == 0 && adc(2047, 0xe5) == 0x4000, "mic disabled at reset");
    power(2, 0xff);
    check(power(0x82, 0) == 1, "mic power mask");
    check(adc(-500, 0xe1) == 0x4000, "mic differential mode");
    for (int level = 0; level < 4; ++level) {
        power(3, level);
        const int scale = 1 << level;
        for (int v : {-2048, -1025, -511, -17, -1, 0, 1, 17, 511, 1024, 2047}) {
            unsigned expected = std::clamp(2048 + scale * v, 0, 4095);
            check(adc(v, 0xe5) == (expected << 3), "12-bit mic gain or clipping");
            check(adc(v, 0xed) == ((expected & 0xff0) << 3), "8-bit mic packing");
        }
    }
    power(2, 0);
    check(adc(-2048, 0xe5) == 0x4000, "mic disable did not restore silence");
    transfer(0x8900, 0x9f);
    check(transfer(0x8900, 0) == 0x20 && transfer(0x8900, 0) == 0x40 &&
          transfer(0x8100, 0) == 0x12, "flash ID");
    for (unsigned bank : {0xfe, 0xff}) {
        transfer(0x8900, 0x03);
        transfer(0x8900, 3);
        transfer(0x8900, bank);
        transfer(0x8900, 0);
        uint16_t crc = 0xffff;
        uint8_t settings[112];
        for (int i = 0; i < 112; ++i) {
            auto byte = transfer(0x8900, 0);
            settings[i] = byte;
            crc ^= byte;
            for (int j = 0; j < 8; ++j) crc = (crc >> 1) ^ ((crc & 1) ? 0xa001 : 0);
        }
        check(transfer(0x8900, 0) == (bank & 1) && transfer(0x8900, 0) == 0, "update count");
        check(transfer(0x8900, 0) == (crc & 255u) && transfer(0x8100, 0) == (crc >> 8u),
              "synthetic settings CRC");
        // Apply the guest's one-based conversion, including the last
        // pixel beyond the representable horizontal calibration range.
        auto half = [&](int i) { return settings[i] | settings[i+1] << 8; };
        for (int axis : {0, 1}) {
            int a1 = half(0x58+2*axis), a2 = half(0x5e + 2*axis);
            int p1 = settings[0x5c+axis], p2 = settings[0x62+axis];
            check(a2 > a1 && p1 == 1 && p2 == (axis ? 191 : 255), "touch reference points");
            for (int pixel = 0; pixel < (axis ? 192 : 256); ++pixel) {
                int raw = 256 + pixel*(axis ? 18 : 14);
                check((raw-a1)*(p2-p1)/(a2-a1) + p1-1 == pixel, "touchscreen pixel offset");
            }
        }
    }
}

int main() {
    try {
        Bench b;
        timers(b);
        timer_edges(b);
        keypad(b);
        math(b);
        math_timing(b);
        serial(b);
        std::puts("PASS: DS timers, keypad IRQ, 4096 DIV/SQRT pairs, restarts and IRQs, SPI touch, mic, power and settings");
    } catch (const std::exception& e) {
        std::fprintf(stderr, "FAIL: %s\n", e.what());
        return 1;
    }
}
