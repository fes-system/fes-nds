// SPDX-License-Identifier: GPL-3.0-or-later
// Exercise the two physical ports, including read-before-write responses.
// -GID=n -CFLAGS -DBANK_ID=n selects a different physical bank.
#include "Vnds_video_bank.h"
#include <array>
#include <cstdint>
#include <iostream>
#include <random>
#include <stdexcept>
#include <string>

#ifndef BANK_ID
#define BANK_ID 0
#endif

namespace {
constexpr unsigned id = BANK_ID;
static_assert(id < 9);
constexpr unsigned words = id < 4 ? 32768 : id == 4 ? 16384 : id == 7 ? 8192 : 4096;
constexpr unsigned target = id < 4 ? 4 : id < 7 ? 0 : 1;
constexpr unsigned offset = id < 4 ? id*32768 : id == 8 ? 8192 : 0;
constexpr unsigned cpu_base = (id < 4 ? 0x800000 : id < 7 ? 0 : 0x200000)/4 + offset;
constexpr unsigned mask[] = {0,0xffff,0xffff0000,0xffffffff};

struct Test {
    Vnds_video_bank dut;
    std::array<uint32_t,words> memory{};
    std::mt19937 rng{0x9ca8321u + id};
    unsigned operations = 0;

    void clock() {
        dut.clk = 0;
        dut.eval();
        dut.clk = 1;
        dut.eval();
    }

    void access(unsigned a, unsigned b, unsigned lanes, bool capture, unsigned upper,
                bool verify = true, bool cpu = true) {
        // A-D are in LCDC mode. E-I are mapped to their BG apertures.
        // Attempt a capture even where the bank must ignore it.
        dut.ce = 1;
        dut.control = id < 4 ? 32 : 33;
        dut.arm7 = dut.compressed = 0;
        dut.cpu_access = cpu;
        dut.addr = cpu_base + a;
        constexpr unsigned strobes[] = {0, 3, 12, 15};
        dut.wstrb = strobes[lanes];
        dut.wdata = rng();
        dut.capture = capture;
        dut.dest = 2*(offset + b) + upper;
        dut.sample = rng() & 65535;
        for (int i=0; i<7; ++i) dut.fetch[i] = 0;
        constexpr unsigned bit = target*17;
        uint64_t fetch = uint64_t(offset+b) << (bit%32);
        dut.fetch[bit/32] = uint32_t(fetch);
        dut.fetch[bit/32+1] = fetch>>32;
        auto prior_cpu = cpu ? memory[a] : 0;
        auto prior_video = memory[b];
        auto check = [&](const char* phase) {
            if (!verify) return;
            bool good = dut.rdata == prior_cpu;
            for (unsigned i=0; i<12; ++i)
                good &= dut.result[i] == (i == target ? prior_video : 0);
            if (!good)
                throw std::runtime_error(std::string(phase) + " at operation " +
                    std::to_string(operations) + ", CPU word " + std::to_string(a) +
                    ", video word " + std::to_string(b));
        };
        clock();
        check("read before write");
        if (cpu) memory[a] = (memory[a] & ~mask[lanes]) | (dut.wdata & mask[lanes]);
        if (capture && id < 4)
            memory[b] = (memory[b] & ~mask[1u<<upper]) | (uint32_t(dut.sample) << (16*upper));
        // The bank must finish accepted writes from registered inputs.
        // Change the mapping, data, masks and both addresses immediately.
        dut.ce = 0;
        dut.control = 0;
        dut.addr ^= words-1;
        dut.dest ^= 2*words-1;
        dut.wstrb ^= 15;
        dut.capture ^= 1;
        dut.wdata ^= ~0u;
        dut.sample ^= 65535;
        clock();
        check("writeback");
        for (unsigned i=rng()%3; i; --i) {
            clock();
            check("stalled response");
        }
        ++operations;
    }
};
} // namespace

int main() try {
    Test t;
    for (unsigned i=0; i<words; ++i) t.access(i,i,3,false,0,false);
    // Cover every pair of slots in one packed byte, on its neighboring
    // rows, and across the first 2048-word block boundary.
    for (unsigned i=2044; i<2052; ++i)
        for (unsigned j=2044; j<2052; ++j)
            for (unsigned lanes=0; lanes<4; ++lanes)
                for (unsigned high=0; high<2; ++high) {
                    t.access(i,j,lanes,true,high);
                    t.access(j,i,0,false,0);
                }
    for (unsigned n=0; n<50000; ++n) {
        unsigned a = t.rng()%words, b = t.rng()%words;
        switch (n%4) {
            case 0: b = a; break;
            case 1: b = a ^ (1+t.rng()%3); break;
            case 2: b = (a+1)%words; break;
        }
        unsigned lanes = t.rng()%4;
        bool capture = t.rng()%4 != 0;
        unsigned high = t.rng()%2;
        t.access(a,b,lanes,capture,high,true,n%7 != 0);
        t.access(b,a,0,false,0);
    }
    for (unsigned i=0; i<words; ++i) t.access(i,words-1-i,0,false,0);
    std::cout << "PASS VRAM " << char('A'+id) << ", " << t.operations
              << " dual-port transfers, old data and packed writeback\n";
} catch (const std::exception& e) {
    std::cerr << "FAIL VRAM " << char('A'+id) << ": " << e.what() << '\n';
    return 1;
}
