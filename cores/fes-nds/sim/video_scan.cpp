// SPDX-License-Identifier: GPL-3.0-or-later
// Drive the sorted table as a free-running one-clock synchronous RAM.
#include "Vnds_video_scan.h"
#include <algorithm>
#include <cstdio>
#include <random>
#include <stdexcept>
#include <tuple>
#include <vector>

struct Fan {
    unsigned first, count, top, bottom;
    bool rectangle, shadow;
};
using List = std::vector<Fan>;

int main() {
    Vnds_video_scan d;
    std::mt19937 rng{0x5343414e};
    unsigned scans=0, entries=0, misses=0, stalls=0, worst=0;
    auto step = [&](const List& list,bool ready,bool start=false,unsigned row=0,bool reset=false) {
        d.reset = reset;
        d.start = start;
        d.ready = ready;
        // Only the start edge supplies the correct scan arguments.
        d.groups = start ? list.size() : 2048-list.size();
        d.row = start ? row : rng()%256;
        d.clk = 0;
        d.eval();
        if ((reset || start) && d.valid) throw std::runtime_error("old stream survived cancel");
        if (start && d.request) throw std::runtime_error("did not request group zero");
        if ((d.last && !d.valid) || (d.empty && !d.last)) throw std::runtime_error("bad flags");
        auto beat = std::make_tuple(bool(d.valid),bool(d.last),bool(d.empty),
                                    unsigned(d.index),bool(d.rectangle));
        unsigned address = d.request;
        d.clk = 1;
        d.eval();
        // Poison unused table entries with an always-visible shadow.
        Fan f = address<list.size() ? list[address] : Fan{8184,8,0,511,true,true};
        d.ordered_first = f.first;
        d.ordered_count_minus_one = f.count-1;
        d.ordered_top = f.top;
        d.ordered_bottom = f.bottom;
        d.ordered_rectangle = f.rectangle;
        d.ordered_shadow = f.shadow;
        return beat;
    };
    auto idle = [&](const List& list) {
        for (int i=0; i<5; ++i)
            if (std::get<0>(step(list,i!=0))) throw std::runtime_error("output after end");
    };
    auto verify = [&](const List& list,unsigned row,bool stall) {
        std::vector<std::pair<unsigned,bool>> want;
        unsigned skipped=0;
        for (auto f : list) {
            if (!f.shadow && (row<f.top || row>f.bottom)) {
                ++skipped;
                continue;
            }
            for (unsigned i=0; i<f.count; ++i) want.emplace_back(f.first+i,f.rectangle);
        }
        auto prev = step(list,true,true,row);
        bool blocked=false;
        unsigned pos=0, clocks=0, waited=0, hold=stall ? 11 : 0;
        while (true) {
            if (++clocks>20000) throw std::runtime_error("stuck scan");
            bool terminal = pos+1>=want.size();
            bool ready = !stall || rng()%3!=0;
            if (terminal && hold) ready=false;
            auto beat = step(list,ready);
            if (blocked && beat!=prev) throw std::runtime_error("unstable blocked entry");
            prev = beat;
            auto [valid,last,empty,index,rect] = beat;
            blocked = valid && !ready;
            if (!valid) continue;
            if (last!=terminal || empty!=want.empty() ||
                (!empty && want.at(pos)!=std::make_pair(index,rect))) {
                std::fprintf(stderr,"scan %u row %u entry %u got index %u rect %d last %d empty %d\n",
                             scans,row,pos,index,rect,last,empty);
                throw std::runtime_error("wrong triangle or end marker");
            }
            if (blocked) {
                if (terminal && hold) --hold;
                ++waited;
                continue;
            }
            if (last) break;
            ++pos;
        }
        // One clock per missed group or emitted triangle plus the final
        // handoff, even across consecutive singleton and eight-member fans.
        if (clocks!=skipped+want.size()+1+waited) throw std::runtime_error("scan throughput");
        idle(list);
        worst = std::max(worst,clocks-waited);
        entries += want.size();
        misses += skipped;
        stalls += waited;
        ++scans;
    };

    step({},false,false,0,true);
    const List edges{{3,1,0,0,false,false},{1,2,7,9,true,false},{4,8,256,511,false,false},
                     {12,2,511,511,true,true},{0,1,9,511,false,false}};
    for (bool stall : {false,true}) {
        verify({},0,stall);
        for (unsigned row : {0,1,6,7,8,9,10,191,255}) verify(edges,row,stall);
        for (unsigned fan=1; fan<=8; ++fan) {
            List full;
            for (unsigned i=0; i<2048; i+=fan) {
                unsigned n=std::min(fan,2048-i);
                full.push_back({i,n,191,191,n==2,false});
            }
            verify(full,191,stall);
            verify(full,190,stall);
            for (auto& f : full) f.shadow=true;
            verify(full,0,stall);
        }
        // Synthetic table spanning all 13 index bits in 2048 groups.
        // The middle fan crosses 4095 and the held last member is 8191.
        List wide;
        for (unsigned g=0, first=0; g<2048; ++g) {
            unsigned n=g==0 ? 3 : g==2047 ? 5 : 4;
            wide.push_back({first,n,190+(g&1),191,false,false});
            first+=n;
        }
        verify(wide,191,stall);
        verify(wide,190,stall);
        for (unsigned trial=0; trial<256; ++trial) {
            List list;
            unsigned size=rng()%2049;
            for (unsigned i=0; i<size;) {
                unsigned n=std::min(1u+unsigned(rng()%8),size-i);
                unsigned lo=rng()%512, hi=rng()%512;
                list.push_back({i,n,std::min(lo,hi),std::max(lo,hi),
                                n==2 && bool(rng()%2),rng()%7==0});
                i+=n;
            }
            std::shuffle(list.begin(),list.end(),rng);
            verify(list,rng()%192,stall);
        }
    }

    // Supersede an active fan, a run of misses, a blocked member, a
    // blocked last entry and an empty marker. Reset wins a joint start.
    const List old{{0,8,5,5,false,false},{8,2,12,16,true,false},{10,1,0,4,false,false}};
    for (bool reset : {false,true}) {
        for (unsigned accepted : {0u,2u,5u,8u,9u,10u}) {
            step(old,true,true,5);
            for (unsigned i=0; i<accepted; ++i) step(old,true);
            if (accepted==2 || accepted==10) {
                for (int i=0; i<4; ++i)
                    if (!std::get<0>(step(old,false))) throw std::runtime_error("missing blocked entry");
            }
            if (reset) {
                step(old,true,accepted%2,5,true);
                idle(old);
            }
            verify(edges,8,true);
        }
        step(old,false,true,191);
        for (int i=0; i<3; ++i) step(old,false);
        if (!std::get<2>(step(old,false))) throw std::runtime_error("missing empty marker");
        if (reset) {
            step(old,false,true,5,true);
            idle(old);
        }
        verify(edges,0,false);
    }
    if (worst!=8193) throw std::runtime_error("missing full capacity");
    std::printf("PASS GX row scan, %u scans, %u triangles, %u skipped groups, %u stalls, "
                "longest %u unstalled clocks, replacement and reset\n",
                scans,entries,misses,stalls,worst);
}
