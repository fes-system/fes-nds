// SPDX-License-Identifier: GPL-3.0-or-later
// Independent GX polygon ordering, fan metadata and VBlank deadline checks.
#include "Vnds_video_fx_order.h"
#include <algorithm>
#include <cstdio>
#include <numeric>
#include <random>
#include <stdexcept>
#include <tuple>
#include <vector>

struct Fan {
    unsigned first, count, top, bottom;
    bool translucent, rectangle, shadow;
};
using List = std::vector<Fan>;

static unsigned sizeOf(const List& list) {
    return list.empty() ? 0 : list.back().first + list.back().count;
}

int main() {
    constexpr unsigned maxCycles = 20*(2048+2);
    static_assert(maxCycles < (69-9)*2130); // shortest VBlank before row zero
    Vnds_video_fx_order d;
    std::mt19937 rng{0x4e4453};
    unsigned lists=0, groups=0, triangles=0, worst=0;
    auto step = [&](bool enable=true) {
        d.ce = enable;
        d.clk = 0;
        d.eval();
        d.clk = 1;
        d.eval();
    };
    auto reset = [&](bool enable) {
        d.reset = 1;
        step(enable);
        d.front = d.reset = d.swap = d.store = 0;
        if (d.busy) throw std::runtime_error("reset failed to cancel sort");
    };
    reset(false);
    auto make = [&](unsigned size, unsigned maxFan, bool tied=false) {
        List list;
        for (unsigned i=0; i<size;) {
            unsigned n = std::min(size-i, tied ? maxFan : 1+unsigned(rng()%maxFan));
            unsigned top = tied ? 511 : rng()%512;
            unsigned bottom = tied ? 511 : top + rng()%(512-top);
            list.push_back({i,n,top,bottom,tied || bool(rng()%2),n==2 && bool(rng()%2),bool(rng()%2)});
            i += n;
        }
        return list;
    };
    // Each accepted triangle overwrites its own group's record. Only
    // the final store has the complete bounds and rectangle decision.
    auto store = [&](const List& list, unsigned group, unsigned index, bool manual) {
        const auto& f = list.at(group);
        bool last = index+1 == f.first+f.count;
        d.store = 1;
        d.polygons = group+1;
        d.first_index = f.first;
        d.length = index;
        d.manual = manual;
        d.translucent = f.translucent;
        d.shadow = f.shadow;
        d.rectangle = last && f.rectangle;
        d.top_y = last ? f.top : f.bottom;
        d.bottom_y = f.bottom;
    };
    auto fill = [&](const List& list, bool manual) {
        for (unsigned g=0; g<list.size(); ++g) {
            for (unsigned i=0; i<list[g].count; ++i) {
                store(list,g,list[g].first+i,manual);
                step();
            }
        }
        d.store = 0;
    };
    auto swap = [&](const List& list) {
        d.store = 0;
        d.polygons = list.size();
        d.length = sizeOf(list);
        d.swap = 1;
        bool active = d.busy;
        step(false);
        if (d.busy != active) throw std::runtime_error("paused swap accepted");
        step();
        d.swap = 0;
        d.front ^= 1;
        if (bool(d.busy) != !list.empty()) throw std::runtime_error("wrong swap state");
    };
    auto verify = [&](List list, bool manual, const List& back=List{}) {
        swap(list);
        auto key = [&](const Fan& f) {
            if (manual && f.translucent) return std::make_tuple(true,0u,0u);
            return std::make_tuple(f.translucent,f.bottom,f.top);
        };
        std::stable_sort(list.begin(),list.end(),[&](const Fan& a, const Fan& b) {
            return key(a)<key(b);
        });
        const unsigned expected = list.empty() ? 0 : 20*(list.size()+2);
        unsigned cycles=0, group=0, index=0;
        while (d.busy) {
            if (++cycles>expected) throw std::runtime_error("sort overran expected VBlank cost");
            d.request = rng()%2048;
            d.manual = !manual;
            d.store = 0;
            // Spread concurrent stores across every pass, including the
            // last scatter, then consume the new bank without rewriting it.
            if (index < cycles*sizeOf(back)/expected) {
                store(back,group,index,!manual);
                if (++index == back[group].first+back[group].count) ++group;
            }
            if (!(rng()%19) || cycles==expected) {
                step(false);
                if (!d.busy) throw std::runtime_error("paused final scatter accepted");
            }
            step();
        }
        d.store = 0;
        if (cycles != expected || group != back.size() || index != sizeOf(back))
            throw std::runtime_error("short sort or incomplete back bank");
        worst = std::max(worst,cycles);
        // Request in arbitrary order, starting on the first idle CE.
        std::vector<unsigned> order(list.size());
        std::iota(order.begin(),order.end(),0);
        std::shuffle(order.begin(),order.end(),rng);
        for (auto q : order) {
            d.request = q;
            step();
            auto check = [&]() {
                const auto& f = list[q];
                if (d.busy || d.ordered_first!=f.first || d.ordered_count_minus_one+1u!=f.count ||
                    d.ordered_top!=f.top || d.ordered_bottom!=f.bottom ||
                    d.ordered_rectangle!=f.rectangle || d.ordered_shadow!=f.shadow) {
                    std::fprintf(stderr,"list %u, slot %u, expected first %u got %u\n",
                                 lists,q,f.first,unsigned(d.ordered_first));
                    throw std::runtime_error("incorrect group or paused read");
                }
            };
            check();
            d.request = q^2047;
            for (unsigned j=rng()%3; j; --j) {
                step(false);
                check();
            }
            ++groups;
            triangles += list[q].count;
        }
        ++lists;
    };
    for (bool manual : {false,true}) {
        for (unsigned size : {0,1,2,3,4,5,255,256,257,511,512,513,1023,1024,1025,2047,2048}) {
            auto list = make(size,1);
            fill(list,manual);
            verify(list,manual);
        }
        for (unsigned i=0; i<128; ++i) {
            auto list = make(rng()%2049,8);
            fill(list,manual);
            verify(list,manual);
        }
        for (unsigned n=1; n<=8; ++n) {
            auto list = make(2048,n,true);
            auto back = make(2048,n);
            fill(list,manual);
            verify(list,manual,back);
            verify(back,!manual);
        }
        // A full empty-high-bucket pass has 2048 zeroes. A lone one on
        // the next pass makes the last address and final count observable.
        List edge;
        for (unsigned i=0; i<2048; ++i)
            edge.push_back({i,1,i==0 ? 2u : 0u,2,false,false,false});
        fill(edge,manual);
        verify(edge,manual);

        // Stress both RAMs beyond the guest's vertex budget. The first
        // short fan places group 1024 at 4095. The final singleton starts
        // at 8190, making the largest representable length on swap.
        List wide;
        constexpr unsigned counts[] = {2,8,5,1};
        for (unsigned g=0; g<2048; ++g) {
            unsigned n=g ? counts[g%4] : 1;
            unsigned top=rng()%512, bottom=top+rng()%(512-top);
            wide.push_back({sizeOf(wide),n,top,bottom,bool(g&2),n==2,bool(g&4)});
        }
        auto tied=make(8191,4,true);
        fill(wide,manual);
        verify(wide,manual,tied);
        verify(tied,!manual);
    }

    // Interrupt both RAM directions with delayed reads/writes pending.
    // Restart from a short list so stale, partially sorted tails cannot win.
    const List full = make(2048,1);
    const List small = make(13,8);
    for (unsigned clocks : {0,1,2,2049,2050,2052,4099,40999}) {
        fill(full,false);
        swap(full);
        for (unsigned i=0; i<clocks; ++i) step();
        if (!d.busy) throw std::runtime_error("sort ended before reset");
        reset(clocks%2);
        fill(small,true);
        verify(small,true);
    }
    fill(full,true);
    swap(full);
    fill(small,false);
    verify(small,false); // replace a sort in progress
    if (worst != maxCycles) throw std::runtime_error("missing full-list latency case");
    std::printf("PASS GX fan sort, %u lists, %u groups, %u triangles, longest %u enables, concurrent banks and reset\n",
                lists,groups,triangles,worst);
}
