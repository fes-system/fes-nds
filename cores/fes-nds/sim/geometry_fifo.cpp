// SPDX-License-Identifier: GPL-3.0-or-later
// Check read-during-write forwarding independently of command execution.
#include "Vnds_video_fifo.h"
#include <cstdint>
#include <cstdio>
#include <deque>
#include <random>
#include <stdexcept>

int main() {
    Vnds_video_fifo d;
    std::deque<uint64_t> queue;
    std::mt19937 rng{0x4e4453};
    auto verify = [&]() {
        if (d.count != queue.size() || d.ready != (queue.size() != 256) ||
            d.expanding || d.test_pending)
            throw std::runtime_error("geometry FIFO status");
        if (!queue.empty() && (!d.last || d.arg ||
            queue.front() != ((uint64_t(d.opcode)<<32) | d.param)))
            throw std::runtime_error("geometry FIFO output");
    };
    auto step = [&](bool write, bool consume, bool enable = true) {
        d.ce = enable;
        d.write = write;
        d.consume = consume && !queue.empty();
        // Single-parameter COLOR, NORMAL, TEXCOORD and VTX_10.
        constexpr unsigned commands[] = {0x20,0x21,0x22,0x24};
        d.port = commands[rng()%4];
        d.wdata = rng();
        d.clk = 0;
        d.eval();
        if (d.reset) queue.clear();
        else {
            verify();
            if (enable) {
                if (write && queue.size() < 256)
                    queue.push_back((uint64_t(d.port)<<32) | d.wdata);
                if (d.consume) queue.pop_front();
            }
        }
        d.clk = 1;
        d.eval();
        verify();
    };
    d.reset = 1;
    step(false,false);
    d.reset = 0;
    step(true,false);
    for (int i=0; i<512; ++i) {
        step(true,true,false);
        step(true,true);
    }
    for (int i=0; i<256; ++i) step(true,false);
    step(true,true);
    for (int i=0; i<20000; ++i) step(rng()&1, rng()&1, rng()%4 != 0);
    while (!queue.empty()) step(false,true);
    step(true,false);
    d.reset = 1;
    step(true,true,false);
    d.reset = 0;
    step(true,false);
    step(false,true);
    std::puts("PASS geometry FIFO replacement, wrap, backpressure, paused clocks and reset");
}
