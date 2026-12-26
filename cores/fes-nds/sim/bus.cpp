// SPDX-License-Identifier: GPL-3.0-or-later
// Drive both CPU ports and the external, byte-addressed memory interface.
// All BIOS-region test words are synthetic markers.
#include "Vnds_bus.h"
#include <algorithm>
#include <cstdint>
#include <cstdio>
#include <stdexcept>
#include <vector>

constexpr int arm9 = 0, arm7 = 1;
constexpr uint32_t main_ram = 0x02000000, shared = 0x03000000, local7 = 0x03800000;
constexpr uint32_t wramcnt = 0x04000244, wramstat = 0x04000240;
constexpr uint32_t ime = 0x04000208, ie = 0x04000210, flags = 0x04000214;
constexpr uint32_t dma(int channel) { return 0x040000b0 + channel * 12; }
constexpr uint32_t enable = 1u << 31, irq = 1u << 30, words = 1u << 26;
constexpr uint32_t repeat = 1u << 25, fixed_source = 2u << 23, reload_dest = 3u << 21;

static void check(bool ok, const char* message) {
    if (!ok) throw std::runtime_error(message);
}

struct Access {
    uint32_t addr = 0, data = 0;
    uint8_t strobe = 0;
    bool fetch = false;
};

struct Bus {
    Vnds_bus d;
    std::vector<uint32_t> memory = std::vector<uint32_t>(0x435000 / 4);
    std::vector<uint32_t> writes;
    Access held;
    bool waiting;
    unsigned cycle;
    uint64_t result;

    uint32_t& ram(uint32_t offset) { return memory.at(offset / 4); }

    void reset() {
        d.reset = 1;
        d.ce = d.valid = d.fetch = d.wstrb = d.mem_ready = 0;
        d.addr = d.wdata = d.mem_rdata = 0;
        d.itcm_enable = d.dtcm_enable = d.cp15_dtcm = d.cp15_itcm = 0;
        d.save_kind = 0;
        d.rom_ready = d.save_ready = d.firmware_present = 0;
        d.rom_rdata = d.save_rdata = d.firmware_data = d.rtc_bcd = 0;
        d.keys = d.touch_x = d.touch_y = d.pen_down = d.lid_closed = 0;
        d.clk = 0;
        d.eval();
        d.clk = 1;
        d.eval();
        d.reset = 0;
        cycle = 0;
        waiting = false;
        writes.clear();
        std::fill(memory.begin(), memory.end(), 0);
    }

    // Return the accepted CPU mask. Check the memory contract on every
    // cycle, including DMA beats that do not acknowledge either CPU.
    unsigned step(Access a = {}, Access b = {}, bool ready = true, bool ce = true) {
        d.clk = 0;
        d.ce = ce;
        d.mem_ready = ready;
        d.valid = (a.addr != 0) | ((b.addr != 0) << 1);
        d.fetch = a.fetch | (b.fetch << 1);
        d.addr = a.addr | (uint64_t(b.addr) << 32);
        d.wdata = a.data | (uint64_t(b.data) << 32);
        d.wstrb = a.strobe | (b.strobe << 4);
        d.eval();
        if (waiting)
            check(d.mem_valid && held.addr == d.mem_addr && held.data == d.mem_wdata &&
                  held.strobe == d.mem_wstrb, "memory grant changed under wait");
        if (d.mem_valid) {
            check((d.mem_addr & 3) == 0, "unaligned external request");
            d.mem_rdata = ram(d.mem_addr);
            d.eval();
            held = {d.mem_addr, d.mem_wdata, d.mem_wstrb};
            if (ready && ce && d.mem_wstrb) {
                writes.push_back(d.mem_addr);
                auto& value = ram(d.mem_addr);
                for (int i = 0; i < 4; ++i) {
                    if (!(d.mem_wstrb & (1u << i))) continue;
                    uint32_t mask = 255u << (8 * i);
                    value = (value & ~mask) | (d.mem_wdata & mask);
                }
            }
        }
        if (ce) waiting = d.mem_valid && !ready;
        auto accepted = ce ? d.ready : 0;
        check(!(d.ready & d.hold_cpu), "CPU accepted while held");
        result = d.rdata;
        d.clk = 1;
        d.eval();
        cycle += ce;
        return accepted;
    }

    uint32_t access(int cpu, uint32_t addr, uint32_t data = 0, uint8_t strobe = 0,
                    bool fetch = false) {
        Access op{addr, data, strobe, fetch};
        check((cpu == arm9 ? step(op) : step({}, op)) == (1u << cpu), "CPU not ready");
        return result >> (cpu * 32);
    }

    void until(unsigned target) {
        check(cycle <= target, "missed event boundary");
        while (cycle < target) step();
    }

    void drain() {
        check(d.hold_cpu, "DMA did not start");
        for (int i = 0; i < 200 && d.hold_cpu; ++i) step({}, {}, i % 3 == 2);
        check(!d.hold_cpu && !waiting, "DMA completion timeout");
    }

    void setup(int cpu, int ch, uint32_t from, uint32_t to) {
        access(cpu, dma(ch), from, 15);
        access(cpu, dma(ch) + 4, to, 15);
    }
};

static void maps(Bus& b) {
    b.reset();
    b.access(arm9, main_ram + 0x200, 0x12345678, 15);
    check(b.access(arm7, 0x02c00200) == 0x12345678, "main RAM mirror");
    b.access(arm7, local7 + 4, 33, 15);
    check(b.access(arm7, 0x03ff0004) == 33, "private WRAM mirror");

    // WRAMCNT 0/1/2/3 gives ARM9 both/upper/lower/no banks, respectively.
    auto map = [&](unsigned mode) {
        b.access(arm9, wramcnt, mode << 24, 8);
        check((b.access(arm9, wramcnt) >> 24) == mode &&
              (b.access(arm7, wramstat) >> 8) == mode, "WRAMCNT and WRAMSTAT");
    };
    map(0);
    b.access(arm9, shared + 4, 11, 15);
    b.access(arm9, shared + 0x4004, 22, 15);
    check(b.access(arm7, shared + 4) == 33, "private WRAM on ARM7 deallocation");
    map(1);
    check(b.access(arm7, shared + 0x4004) == 11 &&
          b.access(arm9, shared + 4) == 22, "split WRAM mode 1");
    map(2);
    check(b.access(arm7, shared + 4) == 22 &&
          b.access(arm9, shared + 0x4004) == 11, "split WRAM mode 2");
    map(3);
    check(b.access(arm7, shared + 4) == 11 &&
          b.access(arm7, shared + 0x4004) == 22, "whole WRAM on ARM7");
    b.access(arm9, shared + 4, 99, 15);
    check(b.d.unmapped == 1 && b.ram(0x410004) == 11, "ARM9 deallocated WRAM");

    for (int cpu : {arm9, arm7}) {
        uint32_t address = cpu ? 0x00003ffc : 0xffff0ffc;
        uint32_t offset = cpu ? 0x433ffc : 0x434ffc;
        b.ram(offset) = 0x55aabbcc;
        size_t before = b.writes.size();
        b.access(cpu, address, 0x654321, 15);
        check(b.writes.size() == before &&
              b.access(cpu, address, 0, 0, true) == 0x55aabbcc, "BIOS write escaped");
    }

    b.d.dtcm_enable = b.d.itcm_enable = 1;
    b.d.cp15_dtcm = main_ram | 0x0a;
    b.d.cp15_itcm = 0x20;
    b.access(arm9, main_ram + 0x200, 0x55aa, 15);
    b.access(arm9, 0x01000040, 0xabcdef, 15);
    check(b.ram(0x420200) == 0x55aa && b.ram(0x418040) == 0xabcdef, "local TCM offsets");
    check(b.access(arm9, 0x8040, 0, 0, true) == 0xabcdef, "ITCM physical wrap");
    check(b.access(arm9, main_ram + 0x200, 0, 0, true) == 0x12345678 &&
          b.access(arm7, main_ram + 0x200) == 0x12345678, "DTCM leaked into code or ARM7");
    b.setup(arm9, 0, main_ram + 0x200, main_ram + 0x204);
    b.access(arm9, dma(0) + 8, enable | words | 1, 15);
    b.drain();
    check(b.ram(0x204) == 0x12345678 && !b.ram(0x420204), "DMA saw DTCM");
}

static void contention(Bus& b) {
    b.reset();
    Access a{main_ram, 1, 15}, c{local7, 2, 15};
    check(b.step(a, c, false) == 0, "unexpected grant");
    b.step(a, c, true, false);
    check(!b.ram(0) && !b.ram(0x400000), "memory advanced with ce low");
    for (unsigned i = 0; i < 8; ++i) {
        unsigned port = b.step(a, c);
        check(port == 1u << (i % 2), "CPU starvation");
        if (port == 1) a.addr += 4;
        else c.addr += 4;
    }
    check(b.ram(12) == 1 && b.ram(0x40000c) == 2, "wrong CPU write payload");

    // Reassign the ARM7 WRAM bank with a write already in flight.
    Access pending{shared + 0x4000, 0x5678, 15};
    check(!b.step({}, pending, false), "early completion");
    check(b.step({wramcnt, 1u << 24, 8}, pending, false) == 1, "MMIO blocked by WRAM wait");
    check(b.step({}, pending) == 2, "WRAM wait lost");
    check(b.ram(0x414000) == 0x5678 && !b.access(arm7, shared + 0x4000), "WRAM remap race");
}

static void immediate(Bus& b) {
    b.reset();
    constexpr uint32_t fill = 0x040000e0;
    b.access(arm9, fill, 0x11223344, 15);
    b.access(arm9, fill, 0x00ee0000, 4);
    b.ram(0x400000) = 0xdeadbeef;
    b.setup(arm9, 0, fill, main_ram + 0x100);
    b.setup(arm7, 3, local7, main_ram + 0x200);
    b.access(arm9, ie, 1 << 8, 15);
    b.access(arm7, ie, 1 << 11, 15);
    for (int cpu : {arm9, arm7}) b.access(cpu, ime, 1, 1);
    uint32_t ctrl = enable | irq | words | fixed_source | 3;
    check(b.step({dma(0)+8, ctrl, 15}, {dma(3)+8, ctrl, 15}) == 3, "dual DMA enable");
    b.drain();
    check(b.d.irq == 3 && b.writes.size() == 6, "DMA interrupt delivery or beat count");
    for (int i = 0; i < 3; ++i) {
        check(b.ram(0x100 + i*4) == 0x11ee3344, "ARM9 DMA fill");
        check(b.ram(0x200 + i*4) == 0xdeadbeef, "ARM7 fixed source");
    }
    for (int cpu : {arm9, arm7}) {
        int ch = cpu == arm9 ? 0 : 3;
        uint32_t bit = 1u << (8 + ch);
        check(!(b.access(cpu, dma(ch) + 8) & enable), "one-shot DMA still enabled");
        check((b.access(cpu, flags) & 0xf00) == bit, "DMA IF source");
        b.access(cpu, flags, bit, 2);
        check(!(b.d.irq & (1 << cpu)), "DMA IF acknowledge");

        b.ram(0x300) = 0x22221111;
        b.ram(0x304) = 0x44443333;
        b.ram(0x400) = b.ram(0x404) = 0xaaaaaaaa;
        b.setup(cpu, 1, main_ram + 0x302, main_ram + 0x400);
        b.access(cpu, dma(1) + 8, enable | 3, 15);
        b.drain();
        check(b.ram(0x400) == 0x33332222 && b.ram(0x404) == 0xaaaa4444, "halfword lanes");
    }
}

static void triggered(Bus& b) {
    b.reset();
    // HBlank starts during a wait. Finish the CPU access before lending
    // the bus to the new DMA source read.
    b.ram(0) = 42;
    b.setup(arm9, 0, main_ram, main_ram + 4);
    b.access(arm9, dma(0) + 8, enable | words | (2u << 27) | 1, 15);
    b.until(1604);
    Access pending{main_ram + 8, 55, 15};
    for (int i = 0; i < 6; ++i) check(!b.step(pending, {}, false), "CPU wait lost to DMA");
    check(b.step(pending) == 1 && b.ram(8) == 55, "CPU preempted before ready");
    b.drain();
    check(b.ram(4) == 42, "HBlank DMA");

    // Simultaneous VBlank requests. Queue channel 3 first, and verify
    // that channel 0 still transfers both units before channel 3.
    b.reset();
    for (unsigned i = 0; i < 4; ++i) b.ram(4*i) = i + 1;
    for (int cpu : {arm9, arm7}) {
        uint32_t trigger = cpu == arm9 ? (1u << 27) : (1u << 28);
        for (int ch : {3, 0}) {
            b.setup(cpu, ch, main_ram, main_ram + 0x100 + 0x100 * cpu + ch * 16);
            b.access(cpu, dma(ch) + 8, enable | words | repeat | reload_dest | trigger | 2, 15);
        }
    }
    for (unsigned pass = 0; pass < 2; ++pass) {
        b.writes.clear();
        b.until((192 + 263 * pass) * 2130);
        check(b.writes.empty(), "premature VBlank trigger");
        b.drain();
        for (int cpu : {arm9, arm7}) {
            uint32_t base = 0x100 + 0x100 * cpu;
            std::vector<uint32_t> order;
            for (auto off : b.writes) if (off / 256 == base / 256) order.push_back(off);
            check(order == std::vector<uint32_t>{base, base+4, base+48, base+52}, "priority or reload");
            for (auto off : order) check(b.ram(off) == 2*pass + 1 + ((off >> 2) & 1), "repeat source");
        }
    }
}

static void halt(Bus& b) {
    b.reset();
    b.access(arm7, 0x04000130, 0x40010000, 12);
    b.access(arm7, ie, 1 << 12, 15);
    b.access(arm7, 0x04000300, 0x8000, 2);
    check(b.d.hold_cpu == 2, "HALTCNT");
    b.d.keys = 2;
    check(b.step({main_ram}, {main_ram}) == 1 && b.d.hold_cpu == 2, "halt isolation");
    b.d.keys = 1;
    b.step();
    b.step();
    check(!b.d.hold_cpu && !b.d.irq, "ARM7 must wake even with IME clear");
    check(b.access(arm7, flags) & (1 << 12), "key wake event lost");
}

int main() {
    try {
        Bus b;
        maps(b);
        contention(b);
        immediate(b);
        triggered(b);
        halt(b);
        std::puts("PASS: DS mappings, waits, TCM, BIOS, two DMA controllers, priority, repeat and HALT");
    } catch (const std::exception& e) {
        std::fprintf(stderr, "FAIL: %s\n", e.what());
        return 1;
    }
}
