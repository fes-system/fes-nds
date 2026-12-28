// SPDX-License-Identifier: GPL-3.0-or-later
// Compare the ARM9 private memory port with a byte-addressed store model.
#include "Vnds_tcm.h"
#include <array>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <random>

namespace {
enum Bank { Miss, Data, Code };
constexpr uint32_t base = 0x02000000;
constexpr unsigned dtcm = 0x4000, itcm = 0x8000;

struct Test {
    Vnds_tcm d;
    std::array<uint8_t,dtcm> data{};
    std::array<uint8_t,itcm> code{};
    std::mt19937 rng{0x9c7a6};
    unsigned cycles = 0, enables = 0;

    void check(const char* what, uint32_t got, uint32_t want) const {
        if (got == want) return;
        std::fprintf(stderr, "FAIL TCM cycle %u addr=%08x lanes=%x fetch=%d ce=%d "
                     "%s=%08x expected=%08x\n", cycles,d.addr,d.wstrb,d.fetch,d.ce,what,got,want);
        std::exit(1);
    }

    void edge(Bank bank, bool ce, bool ready) {
        ++cycles;
        enables += ce;
        d.ce = ce;
        d.clk = 0;
        d.eval();
        check("hit",d.hit,bank != Miss);
        check("ready",d.ready,ready);
        if (ready) {
            auto p = bank == Code ? &code[d.addr % itcm] : &data[d.addr % dtcm];
            uint32_t value = 0;
            for (unsigned lane=0; lane<4; ++lane) {
                if (ce && (d.wstrb & (1u << lane))) p[lane] = d.wdata >> (8*lane);
                value |= uint32_t(p[lane]) << (8*lane);
            }
            if (!d.wstrb) check("rdata",d.rdata,value);
        }
        d.clk = 1;
        d.eval();
    }

    // Ordinary store or unprefetched read. No implicit idle edges.
    // Stall either enabled edge independently.
    void access(Bank bank, uint32_t addr, unsigned lanes=0, bool fetch=false,
                unsigned before=0, unsigned after=0) {
        d.valid = 1;
        d.addr = addr;
        d.wdata = rng();
        d.wstrb = lanes;
        d.fetch = fetch;
        bool store = lanes && bank != Miss;
        for (unsigned i=0; i<before; ++i) edge(bank,false,store);
        edge(bank,true,store);
        if (bank != Miss && !lanes) {
            for (unsigned i=0; i<after; ++i) edge(bank,false,true);
            edge(bank,true,true);
        }
    }

    void reset(bool ce) {
        d.reset = 1;
        d.wdata ^= 0xffffffffu;
        edge(Miss,ce,false);
        d.reset = 0;
    }

    void execute(bool thumb_low=false) {
        d.valid = d.fetch = 0;
        d.wstrb = 15; // Idle payload must never write the predicted word.
        d.thumb_low = thumb_low;
        edge(Miss,false,false);
        edge(Miss,true,false);
        d.thumb_low = 0;
    }

    void sequential(uint32_t addr, unsigned stalls=0) {
        d.valid = d.fetch = 1;
        d.addr = addr;
        d.wstrb = 0;
        for (unsigned i=0; i<stalls; ++i) edge(Code,false,true);
        edge(Code,true,true);
    }

    void retained() {
        d.cp15_itcm = 0x20; // main RAM outside ITCM, DTCM starts at base
        unsigned start = enables;
        access(Code,0,0,true);
        const unsigned cold = enables - start;
        check("cold fetch enables",cold,2);
        execute();
        edge(Miss,true,false); // MUL_WB leaves the read port idle
        start = enables;
        sequential(4,3);
        check("fetch after multiply",enables-start,cold-1);

        execute(true); // Thumb load in low half, predict same word
        access(Miss,base+0x20000,0,false,2);
        edge(Miss,true,false); // external data request held through wait
        edge(Miss,true,false);
        start = enables;
        sequential(4,2);
        check("fetch after external load",enables-start,cold-1);
        execute();
        access(Miss,base+0x20000,15);
        sequential(8);

        // A redirect misses. A DTCM read at the same physical offset
        // and a masked ITCM write must each replace the prediction.
        execute();
        edge(Miss,true,false);
        access(Code,16,0,true);
        execute();
        edge(Miss,true,false);
        access(Data,base+20);
        access(Code,20,0,true);
        execute();
        edge(Miss,true,false);
        access(Code,itcm+24,8);
        access(Code,24,0,true);
        d.cp15_itcm = 0x22;
    }

    void stream() {
        // Enter through a high mirror. Thumb's second half has the
        // same aligned address, then the physical ITCM word wraps.
        access(Code,0x01ff7ff8,0,true);
        execute();
        sequential(0x01ff7ffc);
        execute(true);
        sequential(0x01ff7ffc,3);
        execute();
        sequential(0x01ff8000);
        execute();
        access(Code,0x01ff8008,0,true); // wrong target must wait
        d.valid = d.fetch = 0;
        edge(Miss,false,false); // a disabled clock alone cannot prefetch
        access(Code,0x01ff800c,0,true);

        // Stores replace an early result, even through a different alias
        // and with a read on the very next clock before the store commits.
        for (unsigned lanes=1; lanes<=15; ++lanes) {
            access(Code,base,0,true);
            execute();
            access(Code,base+itcm+4,lanes);
            access(Code,base+4,0,true);
        }
        execute();
        d.itcm_load = 1;
        access(Data,base+8); // overlapping data port, different physical bank
        d.itcm_load = 0;
        access(Code,base,0,true);
        execute();
        edge(Miss,true,false);
        d.cp15_itcm = 0x20;
        access(Miss,base+4,0,true); // old prediction outside new aperture
        d.cp15_itcm = 0x22;
        access(Code,base+4,0,true);
        execute();
        edge(Miss,true,false);
        reset(false);
        access(Code,base+8,0,true);
    }

    void run() {
        d.dtcm_enable = d.itcm_enable = 1;
        d.dtcm_load = d.itcm_load = 0;
        d.cp15_dtcm = base | 0x0a;
        d.cp15_itcm = 0x0c;
        d.valid = d.fetch = d.wstrb = d.thumb_low = 0;
        d.addr = d.wdata = 0;
        reset(false);
        // No assumptions about power-on storage. Seed all physical bytes.
        for (unsigned i=0; i<dtcm; i+=4) access(Data,base+i,15);
        for (unsigned i=0; i<itcm; i+=4) access(Code,i,15);
        access(Miss,base-4);
        access(Miss,base+dtcm,15);
        access(Miss,base,0,true);
        access(Miss,itcm,15);
        for (unsigned i=0; i<dtcm; i+=4) access(Data,base+i);
        for (unsigned i=0; i<itcm; i+=4) access(Code,i);

        // All three physical words share a tail row. Chain overlapping
        // stores with no idle edge, then check every region independently.
        for (unsigned i : {0u, 4u, dtcm-4}) {
            for (unsigned lanes=1; lanes<=15; ++lanes) {
                access(Code,i,8);
                access(Code,i+dtcm,lanes);
                access(Data,base+i,15);
                access(Code,i,lanes);
                access(Data,base+i,8);
                access(Code,i+dtcm,8);
                access(Code,i,0,true);
                access(Code,i+dtcm);
                access(Data,base+i);
            }
        }

        d.cp15_dtcm = base | 0x10; // 128 KiB aperture
        d.cp15_itcm = 0x20;        // 32 MiB aperture ending just before DTCM
        for (Bank bank : {Data,Code}) {
            uint32_t a = bank == Data ? base+0x3ffc : 0x7ffc;
            uint32_t alias = a + (bank == Data ? dtcm : itcm);
            for (unsigned first=1; first<=15; ++first) {
                for (unsigned second=1; second<=15; ++second) {
                    for (uint32_t other : {a,alias}) {
                        access(bank,a,first);
                        access(bank,other,second);
                        access(bank,a,0,bank == Code);
                    }
                }
            }
            for (bool ce : {false,true}) {
                access(bank,a,5);
                reset(ce); // Acknowledged stores survive a synchronous reset.
                access(bank,alias,0,false,2,7);
                edge(bank,true,false); // Start a read, then cancel its reply.
                reset(ce);
                access(bank,a);
            }
            access(bank,a,10);
            access(bank,alias,3,false,5);
            access(bank,a,0,false,3,9);
            d.valid = 0;
            d.wstrb = 15;
            edge(Miss,true,false);
            d.valid = 1;
            edge(bank,false,true); // Reset before the CPU can complete a store.
            reset(false);
            access(bank,a);
        }

        // ARM946E-S TRM 2.3.12. An ITCM hit wins even for data.
        // ITCM load mode sends reads through to any readable DTCM.
        d.cp15_itcm = 0x22;
        for (unsigned mode=0; mode<16; ++mode) {
            d.dtcm_enable = mode & 1;
            d.itcm_enable = (mode >> 1) & 1;
            d.dtcm_load = (mode >> 2) & 1;
            d.itcm_load = mode >> 3;
            Bank write = d.itcm_enable ? Code : d.dtcm_enable ? Data : Miss;
            Bank fetch = d.itcm_enable && !d.itcm_load ? Code : Miss;
            Bank read = fetch == Code ? Code : d.dtcm_enable && !d.dtcm_load ? Data : Miss;
            uint32_t a = base + 4*mode;
            access(write,a,15);
            access(read,a);
            check("swap write target",d.write_hit,write != Miss);
            access(fetch,a,0,true);
        }
        d.dtcm_enable = d.itcm_enable = 1;
        d.dtcm_load = d.itcm_load = 0;
        for (unsigned i=0; i<16; ++i) {
            access(Code,base+4*i);
            access(Code,base+4*i,0,true);
        }
        access(Code,base+0x1fffc);
        access(Code,base+0x20000);
        access(Code,0x03fffffc,0,true);
        access(Miss,0x04000000);
        retained();
        stream();

        // Move the data aperture without disturbing its contents. Alternate
        // banks, including identical physical offsets with unrelated data.
        constexpr uint32_t moved = 0x027c0000;
        d.cp15_dtcm = moved | 0x0a;
        access(Code,base);
        d.itcm_enable = 0;
        for (unsigned i=0; i<16; ++i) access(Data,moved+4*i);
        access(Miss,base);
        for (unsigned i=0; i<10000; ++i) {
            unsigned offset = rng() & (dtcm-4);
            unsigned lanes = 1 + rng()%15;
            access(Data,moved+offset,lanes);
            d.itcm_enable = 1;
            access(Code,offset,16-lanes);
            access(Code,moved+offset,0,true,0,rng()%4);
            access(Code,moved+offset);
            d.itcm_enable = 0;
            access(Data,moved+offset,0,false,rng()%4);
        }
        for (unsigned i=0; i<dtcm; i+=4) access(Data,moved+i);
        d.itcm_enable = 1;
        for (unsigned i=0; i<itcm; i+=4) access(Code,i,0,true);
        std::printf("PASS TCM, %u cycles, sequential fetches, masks, mirrors, "
                    "load modes, stalls and reset\n",cycles);
    }
};
} // namespace

int main() {
    Test t;
    t.run();
}
