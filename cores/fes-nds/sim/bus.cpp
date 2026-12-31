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
        d.itcm_load = d.dtcm_load = d.lock_next = 0;
        d.ce = d.valid = d.fetch9 = d.thumb_low9 = d.cpu_ce = d.wstrb = d.mem_ready = 0;
        d.addr = d.wdata = d.cpu_ram_data = d.mem_rdata = 0;
        d.itcm_enable = d.dtcm_enable = d.cp15_dtcm = d.cp15_itcm = 0;
        d.rom_size_code = 0x1f;
        d.save_kind = 0;
        d.rom_ready = d.save_ready = d.firmware_present = 0;
        d.rom_rdata = d.save_rdata = d.firmware_data = d.rtc_bcd = 0;
        d.mic_sample = d.keys = d.touch_x = d.touch_y = d.pen_down = d.lid_closed = 0;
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

    void retire9() {
        d.clk = d.ce = 0;
        d.cpu_ce = 1;
        d.eval();
        check(d.reply9 && (d.ready & 1) && !(d.hold_cpu & 1), "missing ARM9 reply");
        result = (result & 0xffffffff00000000ull) | uint32_t(d.rdata);
        d.clk = 1;
        d.eval();
        check(!d.reply9, "ARM9 reply repeated");
    }

    // Return the CPU mask completed on this bus tick and, by default,
    // the following ARM9 edge. DMA uses only the raw bus response.
    unsigned step(Access a = {}, Access b = {}, bool ready = true, bool ce = true,
                  bool retire = true) {
        // Between bus enables VRAM commits the previous write and Wi-Fi
        // samples the next ARM7 or DMA request for a synchronous read.
        d.valid = (a.addr != 0) | ((b.addr != 0) << 1);
        d.fetch9 = a.fetch;
        d.addr = a.addr | (uint64_t(b.addr) << 32);
        d.wdata = a.data | (uint64_t(b.data) << 32);
        d.wstrb = a.strobe | (b.strobe << 4);
        if (ce) {
            d.cpu_ce = d.ce = 0;
            d.clk = 0;
            d.eval();
            d.clk = 1;
            d.eval();
        }
        d.clk = 0;
        d.cpu_ce = d.ce = ce;
        d.mem_ready = ready;
        d.eval();
        // The slow enable still ticks while asleep. Backing storage and
        // both CPUs may retire only when the machine exposes bus_ce.
        const bool active = d.bus_ce;
        check(active == (ce && !d.sleeping), "incorrect sleeping bus enable");
        if (waiting)
            check(d.mem_valid && held.addr == d.mem_addr && held.data == d.mem_wdata &&
                  held.strobe == d.mem_wstrb, "memory grant changed under wait");
        if (d.mem_valid) {
            check((d.mem_addr & 3) == 0, "unaligned external request");
            d.mem_rdata = ram(d.mem_addr);
            auto line = d.mem_addr & ~31u;
            d.cpu_ram_data = uint64_t(ram(line | (b.addr & 28u))) << 32 | ram(line | (a.addr & 28u));
            d.eval();
            held = {d.mem_addr, d.mem_wdata, d.mem_wstrb};
            if (ready && active && d.mem_wstrb) {
                writes.push_back(d.mem_addr);
                auto& value = ram(d.mem_addr);
                for (int i = 0; i < 4; ++i) {
                    if (!(d.mem_wstrb & (1u << i))) continue;
                    uint32_t mask = 255u << (8 * i);
                    value = (value & ~mask) | (d.mem_wdata & mask);
                }
            }
        }
        if (active) waiting = d.mem_valid && !ready;
        auto accepted = active ? d.ready : 0;
        check(!(d.ready & d.hold_cpu), "CPU accepted while held");
        result = d.rdata;
        d.clk = 1;
        d.eval();
        cycle += active;
        if (ce && !d.sleeping && d.reply9) {
            check(!(accepted & 1) && !a.strobe && a.addr, "unexpected ARM9 reply");
            if (retire) {
                retire9();
                accepted |= 1;
            }
        }
        return accepted;
    }

    uint32_t access(int cpu, uint32_t addr, uint32_t data = 0, uint8_t strobe = 0,
                    bool fetch = false) {
        Access op{addr, data, strobe, fetch};
        auto accepted = cpu == arm9 ? step(op) : step({}, op);
        if (!accepted && cpu == arm9 && d.local9 && !strobe) accepted = step(op);
        if (cpu == arm7 && (addr >> 16) == 0x0480 && !(addr & 3) && !strobe) {
            check(!accepted, "early ARM7 Wi-Fi reply");
            accepted = step({}, op);
        }
        check(accepted == (1u << cpu), "CPU not ready");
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
        b.d.lock_next = 1u << cpu;
        check(b.access(cpu, address) == 0x55aabbcc, "SWP BIOS read");
        b.d.lock_next = 0;
        b.access(cpu, address, 0x654321, 15);
        check(b.writes.size() == before &&
              b.access(cpu, address, 0, 0, true) == 0x55aabbcc, "BIOS write escaped");
    }

    b.d.dtcm_enable = b.d.itcm_enable = 1;
    b.d.cp15_dtcm = main_ram | 0x0a;
    b.d.cp15_itcm = 0x20;
    b.access(arm9, main_ram + 0x200, 0x55aa, 15);
    b.access(arm9, 0x01000040, 0xabcdef, 15);
    check(b.access(arm9, main_ram+0x200) == 0x55aa, "DTCM load");
    b.access(arm9, main_ram+0x200, 0x11000000, 8);
    check(b.access(arm9, main_ram+0x200) == 0x110055aa, "TCM write strobes");
    check(b.access(arm9, 0x8040, 0, 0, true) == 0xabcdef, "ITCM physical wrap");
    check(b.access(arm9, main_ram + 0x200, 0, 0, true) == 0x12345678 &&
          b.access(arm7, main_ram + 0x200) == 0x12345678, "DTCM leaked into code or ARM7");
    b.d.dtcm_load = 1;
    b.access(arm9, main_ram + 0x200, 0x66cc, 15);
    check(b.access(arm9, main_ram + 0x200) == 0x12345678, "DTCM load mode obscured source");
    b.d.dtcm_load = 0;
    check(b.access(arm9, main_ram + 0x200) == 0x66cc, "DTCM load missed target");
    b.d.itcm_load = 1;
    b.d.cp15_itcm = 0x22; // zero-based 64 MiB region over main RAM
    b.access(arm9, main_ram + 0x200, 0xc3005522, 15);
    check(b.access(arm9, main_ram + 0x200) == 0x66cc, "ITCM load mode overwrote DTCM");
    check(b.access(arm9, main_ram + 0x200, 0, 0, true) == 0x12345678, "fetch leaked through to DTCM");
    b.d.itcm_load = 0;
    check(b.access(arm9, main_ram + 0x200) == 0xc3005522, "DTCM obscured ITCM");
    b.access(arm9, main_ram + 0x200, 0x11887766, 10);
    check(b.access(arm9, main_ram + 0x200, 0, 0, true) == 0x11007722, "ITCM overlap byte masks");
    b.d.itcm_load = 1;
    check(b.access(arm9, main_ram + 0x200) == 0x66cc, "ITCM store leaked to DTCM");
    b.access(arm9, main_ram + 0x4200, 0x1357, 15);
    check(b.access(arm9, main_ram + 0x4200, 0, 0, true) == 0, "ITCM load mode obscured code");
    b.d.itcm_load = 0;
    check(b.access(arm9, main_ram + 0x4200, 0, 0, true) == 0x1357, "ITCM load missed target");
    b.d.cp15_itcm = 0x20;
    b.access(arm9, 0x8044, 0x8acde123, 15);
    b.setup(arm9, 0, main_ram + 0x200, main_ram + 0x204);
    b.access(arm9, dma(0) + 8, enable | words | 1, 15);
    check(b.d.hold_cpu, "DMA grant missing");
    // Run private cycles concurrent with DMA, including an external wait.
    Access fetch{0x8040, 0, 0, true};
    check(!b.step(fetch) && !b.d.mem_wstrb, "TCM synchronous read");
    check(!b.step(fetch, {}, false, false), "TCM advanced with ce low");
    check(b.step(fetch, {}, false) == 1 && uint32_t(b.result) == 0xabcdef,
          "DMA wait blocked local execution");
    b.step({}, {}, false); // Execute while DMA still holds the external grant.
    check(b.step({0x8044, 0, 0, true}, {}, false) == 1 && uint32_t(b.result) == 0x8acde123,
          "DMA wait blocked sequential ITCM fetch");
    check(b.step({main_ram+0x204, 0x88aa, 15}, {}, false) == 1, "concurrent DTCM store");
    b.step({}, {}, false); // Return to the external port while DMA still waits.
    b.drain();
    check(b.ram(0x204) == 0x12345678 && b.access(arm9, main_ram+0x204) == 0x88aa,
          "DMA and DTCM interfered");
}

static void fetch_grants(Bus& b) {
    b.reset();
    b.d.dtcm_enable = 1;
    b.d.cp15_dtcm = main_ram | 0x0a;
    const Access fetch{main_ram + 0x1c, 0, 0, true};
    b.ram(0x1c) = 0x12345678;
    b.ram(0x400004) = 0xaaaa5678;
    b.ram(0x80) = 0x11223344;
    b.setup(arm7, 3, local7 + 4, main_ram + 0x82);
    b.access(arm7, dma(3) + 8, enable | 1, 15);
    b.step(); // ARM7 DMA ready to read. ARM9 has the first turn.
    check(!b.step(fetch, {}, false) && b.held.addr == 0x1c && !b.held.strobe,
          "ARM9 fetch through DTCM lost to DMA");
    b.step(fetch, {}, true, false);
    check(b.step(fetch) == 1 && uint32_t(b.result) == 0x12345678, "stalled fetch data");
    b.step(); // ARM7 DMA source read gives priority back to ARM9.
    check(b.step({fetch.addr, 0xdeadbeef, 15}) == 1 && b.held.addr == 0x80 &&
          b.held.strobe == 12 && b.ram(0x80) == 0x56783344 && b.ram(0x1c) == 0x12345678,
          "DTCM store blocked or corrupted ARM7 DMA write");

    // A private read must not yield the shared port on behalf of ARM9 DMA.
    b.setup(arm9, 0, fetch.addr, main_ram + 0x100);
    b.access(arm9, dma(0) + 8, enable | words | 1, 15);
    b.step();
    const Access store7{local7 + 8, 0x99887766, 15};
    check(!b.step({fetch.addr}, store7) && b.held.addr == 0x1c && !b.held.strobe,
          "DTCM read suppressed ARM9 DMA");
    check(b.step({fetch.addr}, store7) == 3 && uint32_t(b.result) == 0xdeadbeef &&
          b.ram(0x400008) == store7.data, "parallel DTCM reply and ARM7 store");
    check(!b.step() && !b.d.hold_cpu && b.ram(0x100) == 0x12345678,
          "ARM9 DMA write lost or observed private data");
    std::puts("PASS contended ARM9 fetch, DTCM and both DMA ports");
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

static void swaps(Bus& b) {
    for (uint8_t mask : {15, 2}) {
        b.reset();
        // A load-mode region elsewhere must not weaken this reservation.
        b.d.cp15_dtcm = (main_ram + 0x8000) | 0x0a;
        b.d.dtcm_enable = b.d.dtcm_load = mask == 2;
        const uint32_t first = mask == 15 ? 0x11111111 : 0x1100;
        const uint32_t second = mask == 15 ? 0x22222222 : 0x2200;
        b.setup(arm9, 0, main_ram + 8, main_ram + 12);
        b.access(arm9, dma(0)+8, enable | words | (2u << 27) | 1, 15);
        b.ram(8) = 77;
        b.until(1605);
        // Both readers request the same unlocked word. HBlank triggers
        // a DMA on the same edge that the first read is accepted.
        b.d.lock_next = 3;
        check(b.step({main_ram}, {main_ram}) == 1 && uint32_t(b.result) == 0, "first swap");
        b.d.lock_next = 2;
        Access write{main_ram, first, mask};
        check(!b.step(write, {main_ram}, false), "swap write stall");
        check(b.step(write, {main_ram}) == 1 && b.ram(0) == first, "lost swap to DMA");
        check(b.step({}, {main_ram}) == 2 && b.result >> 32 == first, "both readers acquired lock");
        b.d.lock_next = 0;
        check(b.step({}, {main_ram, second, mask}) == 2 && b.ram(0) == second, "second swap");
        b.drain();
        check(b.ram(12) == 77, "DMA lost during swaps");
    }
}

static void tcm_swaps(Bus& b) {
    constexpr uint32_t source = 0x11223344, instruction = 0xe3a01009;
    constexpr Access fetch{main_ram + 0x8000, 0, 0, true};
    // A register reply takes the intervening ARM9 edge. The private
    // store then shares a bus tick with ARM7 reading the same register.
    // A stale video grant could drive the private payload into VRAMCNT.
    b.reset();
    b.access(arm9, wramstat, 0x00820080, 15);
    check(b.access(arm7, wramstat) == 0x301, "TCM SWP setup");
    b.d.cp15_dtcm = 0x0400000a;
    b.d.dtcm_enable = b.d.dtcm_load = 1;
    b.d.lock_next = 1;
    check(b.step({wramstat}, {wramstat}) == 1 && uint32_t(b.result) == 0x00820080,
          "TCM SWP register reply");
    b.d.lock_next = 0;
    check(b.step({wramstat,0x008a0080,15}, {wramstat}) == 3 && b.result >> 32 == 0x301,
          "TCM SWP register write blocked ARM7");
    b.d.dtcm_load = 0;
    check(b.access(arm9, wramstat) == 0x008a0080, "TCM SWP register store missed DTCM");
    b.d.dtcm_enable = 0;
    check(b.access(arm9, wramstat) == 0x00820080, "TCM SWP changed VRAMCNT");

    // Keep the accepted read address and any waiting ARM7 read on the
    // pins. The paired store retires on the intervening ARM9-only edge.
    auto private_write = [&](uint8_t mask) {
        auto& d = b.d;
        d.clk = d.ce = d.lock_next = 0;
        d.cpu_ce = 1;
        d.wdata = mask == 15 ? 0x614d29be : 0xa5a5a5a5;
        d.wstrb = mask;
        d.eval();
        check(d.local9 && !d.reply9 && (d.ready & 1) && !(d.hold_cpu & 1) && !d.bus_ce,
              "SWP private write did not retire on ARM9 edge");
        d.clk = 1;
        d.eval();
    };

    for (bool itcm : {false, true}) for (uint8_t mask : {15, 2}) {
        b.reset();
        b.d.cp15_dtcm = main_ram | 0x0a;
        b.d.cp15_itcm = 0x22; // zero-based 64 MiB region over main RAM
        b.d.dtcm_enable = b.d.dtcm_load = !itcm;
        b.d.itcm_enable = b.d.itcm_load = itcm;
        constexpr Access read{main_ram + 0x200};
        b.ram(0x200) = source;
        b.ram(0x8000) = instruction;
        b.access(arm9, read.addr, 0xbadc0ffe, 15);
        b.d.lock_next = 1;
        // Stall SWPB with ARM7 waiting for the same external word.
        const Access other = mask == 2 ? read : Access{};
        if (mask == 2)
            check(!b.step(read, other, false) && b.held.addr == 0x200 &&
                  !b.step(read, other, true, false), "TCM SWPB lost read wait");
        check(b.step(read, other) == 1 && uint32_t(b.result) == source, "TCM SWP source");
        private_write(mask);
        if (mask == 2)
            check(b.step(fetch, other) == 2 && b.result >> 32 == source,
                  "TCM SWPB blocked waiting ARM7 read");
        check(b.step(fetch) == 1 && b.held.addr == 0x8000 && uint32_t(b.result) == instruction,
              "TCM SWP reservation redirected next fetch");
        b.d.dtcm_load = b.d.itcm_load = 0;
        check(b.access(arm9, read.addr) == (mask == 15 ? 0x614d29be : 0xbadca5fe) &&
              b.ram(0x200) == source && b.writes.empty(), "TCM swap target or lanes");
    }

    // LCDC has its own reservation. ARM7 must get the video port as
    // soon as the VRAM reply is consumed and the private store retires.
    b.reset();
    constexpr Access lcdc{0x06800200};
    b.ram(0x8000) = instruction;
    b.access(arm9, wramstat, 0x00820080, 15);
    b.access(arm9, lcdc.addr, source, 15);
    b.d.cp15_dtcm = 0x0680000a;
    b.d.dtcm_enable = b.d.dtcm_load = 1;
    b.d.lock_next = 1;
    check(!b.step(lcdc) && b.step(lcdc, {wramstat}, true, true, false) == 1 &&
          !b.d.reply9 && uint32_t(b.result) == source, "TCM SWP VRAM read");
    private_write(15);
    check(b.step(fetch, {wramstat}) == 3 && b.result >> 32 == 0x301 &&
          uint32_t(b.result) == instruction, "TCM SWP retained video port");
    b.d.dtcm_load = 0;
    check(b.access(arm9, lcdc.addr) == 0x614d29be, "TCM SWP from VRAM lost private store");
    b.d.dtcm_enable = 0;
    check(!b.step(lcdc) && b.step(lcdc) == 1 && uint32_t(b.result) == source,
          "TCM SWP overwrote VRAM");
    std::puts("PASS ARM9 TCM load-mode swaps from RAM, VRAM and video registers under contention");
}

static void immediate(Bus& b) {
    b.reset();
    b.access(arm7, dma(0), main_ram + 0x40, 15);
    b.access(arm7, dma(3) + 4, local7 + 0x80, 15);
    check(b.access(arm7, dma(0)) == main_ram + 0x40 &&
          b.access(arm7, dma(3) + 4) == local7 + 0x80, "ARM7 back-to-back DMA register reads");
    b.access(arm7, dma(0), 0x60, 1);
    check(b.access(arm7, dma(0)) == main_ram + 0x60, "ARM7 DMA read after a byte write");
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
        check(b.access(cpu, dma(1)) == main_ram + 0x302 &&
              b.access(cpu, dma(1)+4) == main_ram + 0x400 &&
              b.access(cpu, dma(1)+8) == 3, "programmed DMA register readback");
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

static void geometry_dma(Bus& b) {
    constexpr uint32_t fifo = 0x04000400, stat = 0x04000600;
    constexpr uint32_t ctrl = enable | irq | words | (2u << 21) | (7u << 27);
    constexpr unsigned vblank = 192*2130, done = 1u << 11;
    auto count = [&]() { return (b.access(arm9, stat) >> 16) & 511; };
    auto prepare = [&]() {
        b.reset();
        b.access(arm9, 0x04000304, 0x820f, 3);
        b.access(arm9, 0x04000540, 0, 15); // SWAP_BUFFERS blocks until VBlank.
        for (int i = 0; i < 127; ++i) b.access(arm9, 0x04000480, i, 15);
        check(count() == 127, "geometry DMA threshold setup");
        b.setup(arm9, 3, main_ram, fifo);
        b.access(arm9, ie, done, 15);
        b.access(arm9, ime, 1, 1);
    };

    // Request drops after one identity command. DMA0 takes the bus in
    // HBlank, then DMA3 must finish all 112 words despite memory waits.
    prepare();
    for (unsigned i = 0; i < 113; ++i) b.ram(i*4) = 0x15;
    b.ram(512) = 42;
    b.setup(arm9, 0, main_ram + 512, main_ram + 516);
    b.access(arm9, dma(0)+8, enable | words | (2u << 27) | 1, 15);
    b.until(1560);
    b.access(arm9, dma(3)+8, ctrl | 113, 15);
    bool resumed = false;
    for (int i = 0; i < 640; ++i) {
        b.step({}, {}, i%3 != 0, i%7 != 0);
        if (b.ram(516) == 42 && b.held.addr < 112*4) resumed = true;
    }
    check(!b.d.hold_cpu && !b.waiting && count() == 127+112, "geometry DMA burst length");
    check(resumed && b.held.addr == 111*4, "geometry DMA priority or source position");
    check((b.access(arm9, dma(3)+8) & enable) && !(b.access(arm9, flags) & done),
          "geometry DMA completed before tail");
    b.until(vblank + 512);
    check(b.held.addr == 112*4 && !(b.access(arm9, dma(3)+8) & enable) &&
          b.d.irq == 1 && (b.access(arm9, flags) & done), "geometry DMA tail or IRQ");

    // Packed triples fill the 256 entries after 43 words. The 44th
    // destination must wait for room before the completion interrupt.
    prepare();
    for (unsigned i = 0; i < 44; ++i) b.ram(i*4) = 0x00151515;
    b.until(vblank - 300);
    b.access(arm9, dma(3)+8, ctrl | 44, 15);
    b.until(vblank - 50);
    for (; b.cycle < vblank; b.step()) {
        check((b.d.hold_cpu & 1) && b.held.addr == 43*4 && !b.d.irq &&
              uint32_t(b.d.transaction_addr) == fifo && !(b.d.transaction_valid & 1),
              "geometry DMA full FIFO backpressure");
    }
    b.drain();
    check(b.d.irq == 1 && !(b.access(arm9, dma(3)+8) & enable), "geometry DMA stalled IRQ");
}

static void display(Bus& b) {
    b.reset();
    b.ram(0) = 0x1234;
    b.setup(arm9, 1, main_ram, main_ram + 4);
    b.access(arm9, dma(1)+8, enable | words | (3u << 27) | 1, 15);
    b.until(2129);
    check(!b.d.hold_cpu, "early line trigger");
    b.step();
    b.drain();
    check(b.ram(4) == 0x1234, "start of display transfer");

    b.reset();
    constexpr unsigned frame = 2130*263;
    constexpr uint32_t fifo_control = enable | words | repeat | (2u << 21) | (4u << 27) | 4;
    auto color = [](unsigned i) { return (i*19+5) & 0x7fff; };
    for (unsigned i = 0; i < 256*192; i += 2)
        b.ram(i*2) = color(i) | color(i+1) << 16;
    b.access(arm9, 0x04000304, 0x820f, 3);
    b.access(arm9, 0x04000000, 3 << 16, 15);
    b.access(arm9, 0x04000240, 0x80, 1); // A as LCDC
    b.access(arm9, 0x04000064, 0xa2300000, 15); // Capture the same FIFO into A
    b.setup(arm9, 3, main_ram, 0x04000068);
    b.access(arm9, dma(3)+8, fifo_control, 15);
    while (b.cycle < frame-25) {
        b.step();
        check(!b.d.hold_cpu, "display request before frame boundary");
    }
    b.until(frame);
    unsigned samples = 0;
    while (b.cycle < frame + 192*2130) {
        // Hold the first read at byte 32 through cycle 99. The FIFO
        // empties at x15 and the next word arrives on x16 (cycle 101).
        bool stall = b.cycle >= frame+94 && b.cycle < frame+100;
        b.step({}, {}, !stall && b.cycle % 9 != 0);
        if (stall) check(b.waiting && b.held.addr == 32, "missed FIFO refill stall");
        if (!b.d.pixel_valid) continue;
        check(b.d.pixel_y*256u + b.d.pixel_x == samples, "FIFO scan order");
        check(b.d.top_rgb == color(samples), "display FIFO pixel mismatch");
        ++samples;
    }
    check(samples == 256*192, "short display FIFO frame");
    check(!(b.access(arm9, dma(3)+8) & enable), "display DMA still active at VBlank");
    const Access pair{0x06800020};
    check(!b.step(pair) && b.step(pair) == 1 &&
          (b.result & 0x7fff7fff) == b.ram(32), "FIFO capture lost refill pair");

    // The final burst requests at dot 247, phase 2 (cycle 1484).
    // Either hold its last read across VBlank, or finish the third
    // write at 2128 so the last grant would coincide with VBlank.
    for (bool in_flight : {true, false}) {
        constexpr uint32_t done = 1u << 11;
        const unsigned row = (in_flight ? 2 : 3)*frame + 191*2130;
        const unsigned offset = 256*192*2 - (in_flight ? 4 : 8);
        b.access(arm9, dma(3)+8, fifo_control | irq, 15);
        b.until(row + 1480);
        b.access(arm9, flags, done, 2);
        check(!(b.access(arm9, flags) & done), "display IRQ not cleared before last burst");
        b.until(row + (in_flight ? 1495 : 1492));
        while (b.cycle < row + (in_flight ? 2131 : 2127)) {
            b.step({}, {}, false);
            check(b.waiting && b.held.addr == offset && !b.held.strobe, "lost display DMA read");
        }
        b.step();
        check((b.d.transaction_valid & b.d.transaction_write & 1) &&
              uint32_t(b.d.transaction_addr) == 0x04000068, "missing display FIFO write");
        b.step();
        if (!in_flight) b.step(); // Enter VBlank.
        check(!(b.d.hold_cpu & 1) && !b.d.mem_valid, "new display DMA grant at VBlank");
        check(bool(b.access(arm9, flags) & done) == in_flight, "display DMA completion IRQ");
        check(!(b.access(arm9, dma(3)+8) & enable), "stalled display DMA still armed");
    }
}

static void sound_reads(Bus& b) {
    b.reset();
    constexpr uint32_t sound = 0x04000400;
    for (unsigned n=0; n<16; ++n)
        b.access(arm7, sound+16*n, (n<<16)|(n+1), 15);
    for (unsigned n=0; n<16; ++n) {
        Access read{sound+16*(15-n)};
        if (n&1) b.step({}, read, false, false);
        check(b.step({wramstat}, read) == 3 &&
              (b.result>>32) == (((15-n)<<16)|(16-n)), "ARM7 sound register select");
        check(b.access(arm7, read.addr+4) == 0, "write-only sound address");
    }
    // Master control and bias are contiguous. DMA takes both words
    // under memory waits and delivers its normal completion interrupt.
    b.access(arm7, sound+0x100, 0x807f, 3);
    b.access(arm7, sound+0x104, 0x123, 3);
    b.setup(arm7, 0, sound+0x100, main_ram+32);
    b.access(arm7, dma(0)+8, enable|irq|words|2, 15);
    b.drain();
    check(b.ram(32) == 0x807f && b.ram(36) == 0x123, "ARM7 sound DMA readback");
    check(b.access(arm7, flags) & (1<<8), "ARM7 sound DMA IRQ");
}

static void wireless(Bus& b) {
    b.reset();
    b.access(arm7, 0x04000304, 3, 1);
    constexpr uint32_t wifi = 0x04804000;
    b.access(arm7, wifi, 0xa123b456, 15);
    b.access(arm7, wifi + 4, 0x11223344, 15);
    b.access(arm7, wifi + 0x8000, 0x56780000, 12);
    check(b.access(arm7, wifi) == 0x5678b456 &&
          b.access(arm7, wifi + 0x8004) == 0x11223344, "Wi-Fi RAM CPU prefetch");
    check(!b.step({}, {wifi}) && (b.d.transaction_valid & 2) == 0,
          "pending Wi-Fi reply reissued the transaction");
    b.step({}, {wifi}, true, false);
    check(b.step({}, {wifi}) == 2 && uint32_t(b.result >> 32) == 0x5678b456,
          "Wi-Fi reply lost across stopped bus clock");
    b.setup(arm7, 0, wifi, main_ram + 32);
    b.access(arm7, dma(0)+8, enable | words | 2, 15);
    b.drain();
    check(b.ram(32) == 0x5678b456 && b.ram(36) == 0x11223344, "Wi-Fi RAM DMA prefetch");
    b.writes.clear();
    b.access(arm7, 0x04800010, 0x40000000, 12);
    b.ram(0) = 0xfeed1234;
    for (int ch = 0; ch < 4; ++ch) {
        b.setup(arm7, ch, main_ram, main_ram + 4 + ch*4);
        b.access(arm7, dma(ch)+8, enable | words | (3u << 28) | 1, 15);
    }
    b.access(arm7, 0x048000e8, 2u << 16, 12);
    b.step();
    b.drain();
    check(b.writes == std::vector<uint32_t>{4,12} && b.ram(4) == b.ram(0) &&
          b.ram(12) == b.ram(0), "Wi-Fi DMA channel selection");
}

static void replies(Bus& b) {
    constexpr uint32_t fifo = 0x04000184, send = 0x04000188, receive = 0x04100000;
    constexpr uint32_t a = 0x541289ef, c = 0x638d244e;
    b.reset();
    for (int cpu : {arm9, arm7}) b.access(cpu, fifo, 0x8000, 3);
    b.access(arm7, send, a, 15);
    b.access(arm7, send, c, 15);
    // Pop one word while ARM7 waits for RAM. Neither request advances
    // again across stopped clocks. The second word must still be there.
    check(!b.step({receive}, {main_ram}, false, true, false), "early IPC completion");
    for (int n = 0; n < 7; ++n) {
        b.step({receive}, {main_ram}, false, false);
        check(b.d.reply9 && !(b.d.transaction_valid & 1) &&
              uint32_t(b.result) == a, "unstable IPC reply");
    }
    b.retire9();
    check(uint32_t(b.result) == a && b.step({receive}, {main_ram}) == 3 &&
          uint32_t(b.result) == c, "IPC pop or RAM wait lost");

    // HBlank starts DMA on the exact tick of the IME read. The reply
    // returns once before DMA blocks the next CPU RAM request.
    constexpr uint32_t lcdc = 0x06800000;
    b.reset();
    b.access(arm9, wramstat, 0x00820080, 15);
    b.access(arm9, lcdc, a, 15);
    b.setup(arm9, 0, lcdc, main_ram+4);
    b.access(arm9, dma(0)+8, enable | words | irq | (2u << 27) | 1, 15);
    b.access(arm9, ie, 1u << 8, 15);
    b.access(arm9, ime, 1, 1);
    b.until(1605);
    check(!b.step({ime}, {}, true, true, false), "early IME reply");
    b.retire9();
    check(uint32_t(b.result) == 1 && !b.step({main_ram}), "DMA bypassed CPU hold");
    b.drain();
    check(b.ram(4) == a && (b.d.irq & 1) && (b.access(arm9, flags) & 0x100),
          "DMA raw video read or IRQ reply");

    // A competing ARM7 register access cannot split an ARM9 video
    // swap, either on a delayed register or the direct VRAM reply.
    b.access(arm7, wramstat);
    b.d.lock_next = 1;
    check(!b.step({wramstat}, {wramstat}, true, true, false), "early register SWP");
    b.step({wramstat}, {wramstat}, true, false);
    b.retire9();
    b.d.lock_next = 0;
    check(uint32_t(b.result) == 0x00820080 &&
          b.step({wramstat,0x008a0080,15}, {wramstat}) == 1 &&
          b.step({}, {wramstat}) == 2, "register SWP lost ownership");

    b.d.lock_next = 1;
    check(!b.step({lcdc}, {wramstat}) && b.step({lcdc}, {wramstat}, true, true, false) == 1 &&
          !b.d.reply9 && uint32_t(b.result) == a, "delayed VRAM swap read");
    b.d.lock_next = 0;
    check(b.step({lcdc,c,15}, {wramstat}) == 1 &&
          b.step({}, {wramstat}) == 2, "VRAM swap lost ownership");
    const Access fetch{lcdc, 0, 0, true};
    check(!b.step(fetch) && b.step(fetch, {}, true, true, false) == 1 &&
          !b.d.reply9 && uint32_t(b.result) == c, "VRAM fetch data or timing");

    check(!b.step({ime}, {}, true, true, false) && b.d.reply9, "missing IME reply");
    b.reset();
    check(!b.d.reply9 && !b.access(arm9, ime), "stale reply after stopped reset");
}

static void video_ports(Bus& b) {
    constexpr uint32_t vram = 0x06000000, pattern = 0xa127d038;
    b.reset();
    // C is mapped to ARM7. VRAMCNT and VRAMSTAT share an address but
    // have different meanings. The last ARM9 write gives ARM7 priority.
    b.access(arm9, wramstat, 0x00820080, 15);
    check(b.step({wramstat}, {wramstat}) == 2 && b.result >> 32 == 0x301,
          "ARM7 VRAMSTAT and WRAMSTAT");
    check(b.step({wramstat}) == 1 && uint32_t(b.result) == 0x00820080,
          "ARM9 VRAMCNT after contention");

    b.access(arm7, vram, pattern, 15);
    b.access(arm9, wramcnt, 2u << 24, 8);
    // Keep an unrelated ARM9 video register addressed throughout the
    // ARM7 address and data cycles. Neither waiting port can take its value.
    check(!b.step({wramcnt}, {vram}), "early ARM7 VRAM reply");
    check(b.step({wramcnt}, {vram}) == 2 && b.result >> 32 == pattern,
          "locked ARM7 VRAM read");
    check(b.step({wramcnt}) == 1 && uint32_t(b.result) == 2u << 24,
          "ARM9 WRAMCNT after VRAM reply");
    check(b.step({ime}, {wramstat}) == 3 && b.result == (uint64_t(0x201) << 32),
          "parallel nonvideo and video replies");

    // Bank A in LCDC mode belongs to ARM9. Alternate an instruction
    // fetch there with ARM7 reading C, pausing between address and data.
    const Access fetch{0x06800000, 0, 0, true};
    b.access(arm9, fetch.addr, ~pattern, 15);
    check(!b.step(fetch), "early ARM9 VRAM fetch reply");
    for (int i = 0; i < 5; ++i) b.step(fetch, {vram}, true, false);
    check(b.step(fetch, {vram}) == 1 && uint32_t(b.result) == ~pattern,
          "paused ARM9 VRAM fetch");
    check(!b.step({}, {vram}), "early ARM7 VRAM reply after fetch");
    for (int i = 0; i < 3; ++i) b.step({}, {vram}, true, false);
    check(b.step({}, {vram}) == 2 && b.result >> 32 == pattern,
          "paused ARM7 VRAM read after fetch");
}

static void vram_bytes(Bus& b) {
    b.reset();
    // Map C and D as distinct ARM7 work RAM. The last four words of
    // each bank share a byte containing all eight halfword high bits.
    b.access(arm9, wramstat, 0x8a820000, 12);
    auto offset = [](unsigned i) { return (i / 4) * 0x20000 + (i % 4) * 4; };
    uint32_t expected[8];
    for (unsigned i = 0; i < 8; ++i) {
        expected[i] = 0x874329ab ^ (i * 0x31557991u);
        b.access(arm7, 0x0601fff0 + offset(i), expected[i], 15);
    }
    for (unsigned i = 0; i < 8; ++i) {
        uint32_t addr = 0x0601fff0 + offset(i);
        for (unsigned lane = 0; lane < 4; ++lane) {
            b.access(arm7, addr, ~expected[i], 1u << lane);
            expected[i] ^= 0xffu << (8 * lane);
            check(!b.step({}, {addr}) && b.step({}, {addr}) == 2 &&
                  b.result >> 32 == expected[i], "ARM7 VRAM byte merge");
        }
    }

    // Switch both banks to LCDC. ARM9 must see the same packed data.
    b.access(arm9, wramstat, 0x80800000, 12);
    for (unsigned i = 0; i < 8; ++i) {
        uint32_t addr = 0x0685fff0 + offset(i);
        b.access(arm9, addr, ~expected[i], 1u << (i % 4));
        check(!b.step({addr}) && b.step({addr}) == 1 &&
              uint32_t(b.result) == expected[i], "ARM9 VRAM byte store ignored");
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

static void sleep_mode(Bus& b) {
    constexpr uint32_t lid = 1u << 22, haltcnt = 0x04000300;
    const Access sleep{haltcnt, 0xc000, 2}, store{main_ram, 0x13572468, 15};
    b.reset();
    b.d.lid_closed = 1;
    b.access(arm7, ie, lid, 4);
    b.access(arm7, 0x04000504, 0x220, 3); // nonzero DAC bias
    b.access(arm9, haltcnt, 0xc000, 2);
    b.access(arm7, haltcnt, 0xc000, 1);
    check(!b.d.sleeping, "lid close, wrong CPU or wrong byte entered sleep");
    b.until(1023);
    check(b.step(store, sleep, false) == 2 && b.d.sleeping, "ARM7 sleep entry");
    check(b.d.sample_valid && b.d.left && b.d.right, "lost sample at sleep entry");
    for (unsigned i=0; i<2200; ++i) {
        check(!b.step(store) && b.d.sleeping && !b.d.pixel_valid && !b.d.sample_valid &&
              !b.d.left && !b.d.right, "activity while asleep");
    }
    b.d.lid_closed = 0;
    check(!b.step(store, {}, true, false) && b.d.sleeping, "opened during host pause");
    check(!b.step(store) && !b.d.sleeping && !b.d.irq && b.writes.empty(),
          "wake with IME clear must not consume held transfer");
    check(b.step(store) == 1 && b.writes.size() == 1 && b.ram(0) == store.data, "lost held store");
    check(b.access(arm7, flags) == lid, "missing wake event");
    b.access(arm7, haltcnt, 0xc000, 2);
    check(!b.d.sleeping, "entered sleep with pending enabled lid interrupt");
    b.access(arm7, flags, lid, 4);
    check(!b.access(arm7, flags), "lid W1C or repeat event");

    // A reply already captured from a side-effecting read survives the
    // stopped ARM9 clocks. The second word must still be in the FIFO.
    constexpr uint32_t fifo = 0x04000184, send = 0x04000188, receive = 0x04100000;
    b.d.lid_closed = 1;
    for (int cpu : {arm9,arm7}) b.access(cpu, fifo, 0x8000, 3);
    b.access(arm7, send, 0x1234, 15);
    b.access(arm7, send, 0x5678, 15);
    check(b.step({receive}, sleep) == 2 && b.d.reply9 && b.d.sleeping, "pending IPC on sleep");
    b.step({receive});
    check(b.d.reply9 && uint32_t(b.result) == 0x1234, "ARM9 IPC reply advanced");
    b.d.lid_closed = 0;
    check(b.step({receive}) == 1 && uint32_t(b.result) == 0x1234 &&
          b.access(arm9, receive) == 0x5678, "IPC reply lost or repeated");

    b.reset();
    b.d.lid_closed = 1;
    b.access(arm7, ie, lid, 4);
    b.d.lid_closed = 0;
    b.access(arm7, haltcnt, 0xc000, 2);
    check(!b.d.sleeping && b.access(arm7, flags) == lid, "lost simultaneous wake");
    b.d.lid_closed = 1;
    b.access(arm7, ie, 0, 4);
    b.access(arm7, flags, lid, 4);
    b.access(arm7, haltcnt, 0xc000, 2);
    b.d.lid_closed = 0;
    b.step();
    b.step();
    check(b.d.sleeping, "masked lid woke system");
    b.reset();
    check(!b.d.sleeping && !b.access(arm7, flags), "sleep reset without enable");
}

static void key_sleep(Bus& b) {
    constexpr uint32_t key = 1u << 12, haltcnt = 0x04000300;
    b.reset();
    b.d.lid_closed = 1;
    b.access(arm7, ie, key, 2);
    b.access(arm7, 0x04000130, 0xc0030000, 12);
    b.access(arm7, haltcnt, 0xc000, 2);
    b.d.pen_down = 1;
    b.d.keys = 0xc01;
    b.step();
    check(b.d.sleeping, "partial chord woke bus");
    b.d.keys = 3;
    b.step({}, {}, true, false);
    check(b.d.sleeping, "paused key woke bus");
    b.step();
    check(!b.d.sleeping && !b.d.irq && b.access(arm7, flags) == key, "key wake via bus");
    b.access(arm7, flags, key, 2);
    b.access(arm7, haltcnt, 0xc000, 2);
    b.step();
    check(b.d.sleeping, "held chord repeated after W1C");
    b.d.keys = 1;
    b.step();
    b.d.keys = 3;
    b.step();
    check(!b.d.sleeping && b.access(arm7, flags) == key, "rearmed chord");
    b.d.keys = 0;
    b.access(arm7, flags, key, 2);
    b.d.keys = 3;
    b.access(arm7, haltcnt, 0xc000, 2);
    check(!b.d.sleeping && b.access(arm7, flags)==key, "key wake on sleep entry");
}

static void rtc_clock_output(Bus& b) {
    auto pin = [&](unsigned value) {
        b.access(arm7, 0x04000138, value, 3);
        b.until(b.cycle + 167);
    };
    pin(0x72);
    pin(0x76);
    // Status 2 mode 8 routes the 32.768 kHz signal to /INT.
    for (unsigned value : {0x46,8})
        for (int i=0; i<8; ++i) {
            pin(0x74 | ((value>>i)&1));
            pin(0x76 | ((value>>i)&1));
        }
    pin(0x72);
}

static void rtc_poll(Bus& b) {
    constexpr unsigned rcnt = 0x04000134, serial = 1u << 7;
    b.reset();
    b.access(arm7, rcnt, 0x8100, 3);
    rtc_clock_output(b);
    for (unsigned mode : {0x8100, 0x8000}) {
        // Only the upper byte changes. The SI direction stays input.
        b.access(arm7, rcnt, mode, 2);
        b.access(arm7, flags, serial, 1);
        unsigned edges = 0;
        bool prev = b.access(arm7, rcnt) & 4;
        for (int i=0; i<2048; ++i) {
            unsigned sample = b.access(arm7, rcnt);
            check((sample & 0xfffb) == mode, "RTC changed other RCNT bits");
            bool si = sample & 4;
            edges += prev && !si;
            prev = si;
        }
        check(edges == 2, "RTC input polling missed falling edges");
        check((b.access(arm7, flags) & serial) == (mode & 256 ? serial : 0),
              "RCNT interrupt enable affected SI or lost IF7");
    }
}

static void rtc_sleep(Bus& b) {
    for (unsigned rcnt : {0x8044,0x8144}) {
        b.reset();
        b.d.lid_closed = 1;
        b.access(arm7, 0x04000134, rcnt, 3);
        rtc_clock_output(b);
        // Clear setup edges between two RTC transitions, then sleep.
        b.until(8000);
        b.access(arm7, ie, 128, 1);
        b.access(arm7, flags, 128, 1);
        b.access(arm7, 0x04000300, 0xc000, 2);
        check(b.d.sleeping, "RTC early wake");
        for (int n=0; n<2048 && b.d.sleeping; ++n) b.step();
        if (rcnt & 256) check(!b.d.sleeping && !b.d.irq && b.access(arm7, flags)==128, "RTC wake");
        else check(b.d.sleeping, "RTC woke without RCNT");
    }
}

static void power_management(Bus& b) {
    constexpr uint32_t spi=0x040001c0, power=0x04000304, bias=0x04000504;
    auto byte = [&](unsigned control, unsigned value) {
        b.access(arm7,spi,control,3);
        b.access(arm7,spi,value<<16,4);
        b.until(b.cycle+64);
    };
    auto pm = [&](unsigned reg, unsigned value=0) {
        byte(0x8800,reg);
        byte(0x8000,value);
        return b.access(arm7,spi)>>16;
    };
    auto panel = [&](unsigned upper, unsigned lower) {
        for (int n=0;n<640;++n) {
            b.step();
            if (!b.d.pixel_valid) continue;
            check(b.d.top_rgb==upper && b.d.bottom_rgb==lower,"physical backlights or display swap");
            return;
        }
        throw std::runtime_error("backlight stopped raster");
    };
    auto stereo = [&](int expected) {
        b.until((b.cycle/1024+1)*1024);
        check(b.d.sample_valid && int16_t(b.d.left)==expected && int16_t(b.d.right)==expected,
              "speaker level or sample cadence");
    };

    b.reset();
    check(pm(0x80)==0x0d && b.access(arm7,power)==1,"PM and speaker defaults");
    b.access(arm9,power,0x8203,3);
    b.access(arm9,0x04000000,0x10000,15);
    b.access(arm9,0x04001000,0x10000,15);
    b.access(arm9,0x05000000,31,3);
    b.access(arm9,0x05000400,992,3);
    b.until(b.cycle+12); // allow both palette writes to reach the pixel pipeline
    panel(31,992);
    pm(0,5);
    panel(0,992);
    b.access(arm9,power,0x0203,3);
    panel(0,31);
    pm(0,9);
    panel(992,0);
    pm(0,1);
    panel(0,0);
    pm(4,0xbd); // mirrored PM0, LED bits, reserved bit 7
    check(pm(0x80)==0x3d,"power mirror or reserved bit");
    panel(992,31);

    // Nonzero bias produces sound even with SOUNDCNT master disabled.
    b.access(arm7,bias,0x220,3);
    stereo(2048);
    pm(0,0x0f);
    check(!b.d.left && !b.d.right,"mute left stale sample");
    stereo(0);
    pm(0,0x0c);
    stereo(32);
    b.access(arm7,bias,0x1e0,3);
    pm(0,0x0e);
    stereo(-32); // muted bit only acts with the amplifier enabled
    pm(0,0x0d);
    stereo(-2048);
    b.access(arm7,power,2,1);
    stereo(0);
    b.access(arm7,power,3,1);
    stereo(-2048);

    // A withdrawn shutdown byte must not latch. A complete one holds
    // the machine even across an enabled lid-open interrupt.
    b.d.lid_closed=1;
    b.access(arm7,ie,1u<<22,4);
    for (bool cancel : {true,false}) {
        byte(0x8800,0);
        b.access(arm7,spi,0x004d8000,7);
        b.until(b.cycle+63);
        check(!b.d.sleeping && b.d.left,"early shutdown");
        if (cancel) {
            b.access(arm7,spi,0,3);
            check(pm(0x80)==0x0d,"cancelled shutdown");
        } else b.step();
    }
    check(b.d.sleeping && !b.d.left && !b.d.right,"power off");
    b.d.lid_closed=0;
    for (int n=0;n<2200;++n)
        check(!b.step({main_ram,1,15}) && b.d.sleeping && !b.d.sample_valid &&
              !b.d.pixel_valid && !b.d.left && !b.d.right,"activity after shutdown");
    check(b.writes.empty(),"store escaped shutdown");
    b.reset(); // synchronous reset without ce
    check(!b.d.sleeping && pm(0x80)==0x0d && b.access(arm7,power)==1,"power reset");
    panel(0x7fff,0x7fff);
    stereo(0);

    // Mute the speakers while a looping PCM16 voice plays on the left.
    // The internal capture tap still has to write both samples unaltered.
    pm(0,0x0f);
    for (unsigned i=0;i<16;i+=4) b.ram(i)=0x20002000;
    b.access(arm7,0x04000500,0x807f,3);
    b.access(arm7,0x04000404,main_ram,15);
    b.access(arm7,0x04000408,0xfe00,15);
    b.access(arm7,0x0400040c,4,15);
    b.access(arm7,0x04000400,0xa800007f,15);
    for (int i=0;i<5;++i) stereo(0);
    b.access(arm7,0x04000510,main_ram+0x100,15);
    b.access(arm7,0x04000514,1,3);
    b.access(arm7,0x04000418,0xfe00,3);
    b.access(arm7,0x04000508,0x84,1);
    for (int i=0;i<3;++i) stereo(0);
    check(b.writes.size()==1 && b.ram(0x100)==0x20002000,"speaker mute affected capture");
    pm(0,0x0d);
    check(b.d.left==0x2000 && !b.d.right,"muted voice lost on release");
    std::puts("PASS PM lights after LCD swap, speaker mute and gain, capture, shutdown, lid and cold reset");
}

int main() {
    try {
        Bus b;
        maps(b);
        video_ports(b);
        vram_bytes(b);
        fetch_grants(b);
        contention(b);
        swaps(b);
        tcm_swaps(b);
        immediate(b);
        triggered(b);
        geometry_dma(b);
        display(b);
        sound_reads(b);
        wireless(b);
        replies(b);
        halt(b);
        sleep_mode(b);
        key_sleep(b);
        rtc_poll(b);
        rtc_sleep(b);
        power_management(b);
        std::puts("PASS: DS mappings, waits, TCM, BIOS, two DMA controllers, priority, repeat, display FIFO, Wi-Fi, HALT and system sleep");
    } catch (const std::exception& e) {
        std::fprintf(stderr, "FAIL: %s\n", e.what());
        return 1;
    }
}
