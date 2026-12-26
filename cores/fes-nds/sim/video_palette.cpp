// SPDX-License-Identifier: GPL-3.0-or-later
// Both clients read the old word. The CPU can sample immediately after
// posting, while the pixel pipeline samples just before the next CE edge.
#include "Vnds_video_palette.h"
#include <array>
#include <cstdint>
#include <iostream>
#include <random>
#include <stdexcept>
#include <string>

namespace {
struct Test {
    Vnds_video_palette d;
    std::array<uint32_t,256> memory{};
    std::mt19937 rng{0x83a67c01};
    uint32_t cpu_reply=0, pixel_reply=0;
    unsigned operations=0;
    bool pending=false;

    void check(const char* phase, uint32_t actual, uint32_t expected) const {
        if (pending && actual!=expected)
            throw std::runtime_error(std::string(phase)+" at operation "+
                std::to_string(operations)+", expected "+std::to_string(expected)+
                ", got "+std::to_string(actual));
    }

    void post(unsigned cpu, unsigned pixel, unsigned lanes, uint32_t data,
              unsigned idle_edges, bool verify=true) {
        d.cpu_addr=cpu;
        d.pixel_addr=pixel;
        d.half_en=lanes;
        d.wdata=data;
        d.ce=1;
        d.clk=0;
        d.eval();
        check("CPU before CE",d.cpu_data,cpu_reply);
        check("pixel before CE",d.pixel_data,pixel_reply);

        pending=verify;
        ++operations;
        cpu_reply=memory[cpu];
        pixel_reply=memory[pixel];
        constexpr uint32_t mask[]={0,0xffff,0xffff0000,0xffffffff};
        memory[cpu]=(cpu_reply & ~mask[lanes]) | (data & mask[lanes]);
        d.clk=1;
        d.eval();
        check("CPU after CE",d.cpu_data,cpu_reply);

        // Change every input before the free edge used for writeback.
        // Additional disabled edges must neither reissue nor corrupt data.
        d.ce=0;
        for (unsigned i=0; i<idle_edges; ++i) {
            d.cpu_addr=i ? rng()%256 : cpu^255;
            d.pixel_addr=i ? rng()%256 : pixel^255;
            d.half_en=i ? rng()%4 : lanes^3;
            d.wdata=i ? rng() : ~data;
            d.clk=0;
            d.eval();
            check("CPU before idle edge",d.cpu_data,cpu_reply);
            d.clk=1;
            d.eval();
            check("CPU after idle edge",d.cpu_data,cpu_reply);
        }
    }
};
} // namespace

int main() try {
    Test t;
    // Power-on RAM contents are unspecified. Initialize through the CPU.
    for (unsigned i=0; i<256; ++i) t.post(i,i,3,t.rng(),1,false);
    for (unsigned i=0; i<256; ++i) {
        t.post(i,255-i,0,0,1);
        for (unsigned lanes=0; lanes<4; ++lanes) {
            t.post(i,i,lanes,~t.memory[i],1);
            t.post(i,i,0,0,1);
        }
    }
    for (unsigned i=0; i<20000; ++i) {
        unsigned cpu=t.rng()%256;
        unsigned pixel=i%3 ? t.rng()%256 : cpu;
        unsigned lanes=t.rng()%4;
        unsigned idle=i%251 ? 1+t.rng()%9 : 127;
        t.post(cpu,pixel,lanes,t.rng(),idle);
    }
    for (unsigned i=0; i<256; ++i) t.post(i,255-i,0,0,1);
    t.post(0,0,0,0,1,false); // Sample the final outstanding pixel response.
    std::cout << "PASS palette, " << t.operations
              << " transfers, CPU hold, pixel latency and halfword writes\n";
} catch (const std::exception& e) {
    std::cerr << "FAIL palette: " << e.what() << '\n';
    return 1;
}
