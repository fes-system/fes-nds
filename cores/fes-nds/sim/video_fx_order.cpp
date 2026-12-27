// SPDX-License-Identifier: GPL-3.0-or-later
// Compare GX fan ordering and VBlank latency with an independent stable sort.
#include "Vnds_video_fx_order.h"
#include <algorithm>
#include <cstdio>
#include <random>
#include <stdexcept>
#include <tuple>
#include <vector>

struct Fan {
    unsigned first, count, top, bottom;
    bool translucent;
};

int main() {
    Vnds_video_fx_order d;
    std::mt19937 rng{0x4e4453};
    auto step = [&](bool enable=true) {
        d.ce = enable;
        d.clk = 0;
        d.eval();
        d.clk = 1;
        d.eval();
    };
    d.reset = 1;
    d.front = 0;
    d.store = d.swap = 0;
    step();
    d.reset = 0;
    unsigned lists=0, indices=0, worst=0;
    auto run = [&](unsigned size, unsigned maxFan, bool manual) {
        std::vector<Fan> fans;
        d.manual = manual;
        for (unsigned i=0; i<size;) {
            unsigned n = std::min(size-i, 1u+unsigned(rng()%maxFan));
            unsigned top=rng()%16, bottom=top+rng()%8;
            fans.push_back({i,n,top,bottom,bool(rng()%2)});
            d.translucent = fans.back().translucent;
            d.polygons = fans.size();
            d.first_index = i;
            d.store = 1;
            for (unsigned j=0; j<n; ++j) {
                d.length = i++;
                d.top_y = top;
                d.bottom_y = bottom;
                step();
            }
        }
        d.length = size;
        d.polygons = fans.size();
        d.store = 0;
        d.swap = 1;
        step();
        d.swap = 0;
        d.front ^= 1;
        auto key = [&](const Fan& f) {
            if (manual && f.translucent) return std::make_tuple(true,0u,0u);
            return std::make_tuple(f.translucent,f.bottom,f.top);
        };
        std::stable_sort(fans.begin(),fans.end(),[&](const Fan& a, const Fan& b) {
            return key(a)<key(b);
        });
        unsigned cycles=0;
        while (d.busy) {
            if (++cycles>132608) throw std::runtime_error("sort overran VBlank budget");
            // Another list can already be in progress on the other bank.
            d.store = cycles<=512;
            d.polygons = cycles;
            d.first_index = d.length = cycles-1;
            d.translucent = 0;
            d.top_y = d.bottom_y = 0;
            if (!(rng()%19)) step(false);
            step();
        }
        d.store = 0;
        if (cycles != fans.size()*((fans.size()+1)/2+2)+size)
            throw std::runtime_error("unexpected sorting latency");
        worst = std::max(worst,cycles);
        unsigned position=0;
        for (const auto& f : fans) {
            for (unsigned i=0; i<f.count; ++i) {
                d.request = position++;
                step();
                if (d.index != f.first+i) throw std::runtime_error("incorrect triangle order");
                ++indices;
            }
        }
        ++lists;
    };
    for (bool manual : {false,true}) {
        for (unsigned size : {0,1,2,3,255,256,257,511,512}) run(size,1,manual);
        for (unsigned i=0; i<128; ++i) run(rng()%513,8,manual);
    }
    std::printf("PASS GX fan sort, %u lists, %u indices, longest %u enables\n",lists,indices,worst);
}
