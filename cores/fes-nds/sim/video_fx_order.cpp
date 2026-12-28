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
    // At most nine of the 69 lines before row zero can be skipped.
    constexpr unsigned maxCycles = 67584;
    static_assert(maxCycles < (69-9)*2130);
    Vnds_video_fx_order d;
    std::mt19937 rng{0x4e4453};
    std::mt19937 requests{0x46524e54};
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
    auto swap = [&](unsigned groups, unsigned size) {
        d.polygons = groups;
        d.length = size;
        d.store = 0;
        d.swap = 1;
        step(false);
        if (d.busy) throw std::runtime_error("paused swap accepted");
        step();
        d.swap = 0;
        d.front ^= 1;
    };
    unsigned lists=0, indices=0, worst=0;
    auto run = [&](unsigned size, unsigned maxFan, bool manual, bool tied=false) {
        std::vector<Fan> fans;
        d.manual = manual;
        for (unsigned i=0; i<size;) {
            unsigned n = std::min(size-i, tied ? maxFan : 1u+unsigned(rng()%maxFan));
            unsigned top=tied ? 128 : rng()%16, bottom=tied ? 192 : top+rng()%8;
            // Exercise the all-ones key on the last automatic singleton.
            if (tied && maxFan==1 && !manual) top = bottom = 511;
            fans.push_back({i,n,top,bottom,tied || bool(rng()%2)});
            d.translucent = fans.back().translucent;
            d.polygons = fans.size();
            d.first_index = i;
            d.store = 1;
            for (unsigned j=0; j<n; ++j) {
                // Only the last store can identify a two-triangle rectangle.
                d.rectangle = n==2 && j==1;
                d.length = i++;
                d.top_y = top;
                d.bottom_y = bottom;
                step();
            }
        }
        swap(fans.size(),size);
        auto key = [&](const Fan& f) {
            if (manual && f.translucent) return std::make_tuple(true,0u,0u);
            return std::make_tuple(f.translucent,f.bottom,f.top);
        };
        std::stable_sort(fans.begin(),fans.end(),[&](const Fan& a, const Fan& b) {
            return key(a)<key(b);
        });
        unsigned cycles=0;
        while (d.busy) {
            if (++cycles>maxCycles) throw std::runtime_error("sort overran VBlank budget");
            // Another list can already be in progress on the other bank.
            d.store = cycles<=512;
            if (d.store) {
                d.polygons = cycles;
                d.first_index = d.length = cycles-1;
                d.translucent = 0;
                d.rectangle = 0;
                d.top_y = d.bottom_y = 127-((cycles-1)&127);
            }
            if (!(rng()%19)) step(false);
            step();
        }
        d.store = 0;
        if (cycles != fans.size()*((fans.size()+3)/4+3)+size)
            throw std::runtime_error("unexpected sorting latency");
        worst = std::max(worst,cycles);
        unsigned position=0;
        for (const auto& f : fans) {
            for (unsigned i=0; i<f.count; ++i) {
                d.request = position++;
                step();
                if (d.index != f.first+i) throw std::runtime_error("incorrect triangle order");
                if (d.ordered_rectangle != (f.count==2))
                    throw std::runtime_error("rectangle flag lost across fan or leaked to next polygon");
                ++indices;
            }
        }
        ++lists;
        if (maxFan!=1 || size<511) return;

        // Consume the bank filled during the first 512 sort cycles,
        // without rewriting it. Interrupt SEARCH, both registered
        // reductions and EMIT, including reset with CE low.
        swap(512,512);
        if (tied || size==(manual ? 512u : 511u)) {
            unsigned beforeReset = tied ? (manual ? 130 : 129) : (manual ? 131 : 17);
            for (unsigned i=0; i<beforeReset; ++i) step();
            if (!d.busy) throw std::runtime_error("sort stopped before reset");
            d.reset = 1;
            step(manual);
            d.reset = d.front = 0;
            if (d.busy) throw std::runtime_error("reset failed to cancel sort");
            return;
        }
        for (unsigned i=0; i<maxCycles; ++i) {
            if (!d.busy) throw std::runtime_error("short concurrent sort");
            d.request = requests()&511;
            if (!(requests()%13)) step(false);
            step();
        }
        if (d.busy) throw std::runtime_error("long concurrent sort");
        // Four descending runs of 128 Y coordinates. An odd stride
        // permutes all 512 requests, including both ends of each bank.
        unsigned start=requests(), stride=requests()|1;
        for (unsigned i=0; i<512; ++i) {
            unsigned q=(start+stride*i)&511;
            d.request = q;
            step();
            d.request = q^511;
            for (unsigned j=requests()%4; j>0; --j) step(false);
            if (d.index!=127-q/4+(q%4)*128 || d.ordered_rectangle)
                throw std::runtime_error("concurrent bank order or paused read");
        }
    };
    for (bool manual : {false,true}) {
        for (unsigned size : {0,1,2,3,4,5,255,256,257,509,510,511,512}) run(size,1,manual);
        for (unsigned i=0; i<128; ++i) run(rng()%513,8,manual);
    }
    // Equal translucent keys force stable submission order across all
    // lanes. Stale opaque entries would win an improperly masked tail.
    for (bool manual : {false,true})
        for (unsigned fan=1; fan<=512; ++fan) run(512,fan,manual,true);
    if (worst != maxCycles) throw std::runtime_error("missing full-list latency case");
    std::printf("PASS GX fan sort, %u lists, %u indices, longest %u enables, both concurrent banks and reset\n",
                lists,indices,worst);
}
