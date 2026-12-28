// SPDX-License-Identifier: GPL-3.0-or-later
// Independent per-slot reference counts, a FIFO oracle and an immutable
// synthetic front list. No access to internal RAMs or ticket counters.
#include "Vnds_video_cache.h"
#include <array>
#include <cstdio>
#include <deque>
#include <random>
#include <stdexcept>
#include <vector>

struct Item {
    unsigned index, row;
    bool rectangle=false, last=false, empty=false;
};

struct Bench {
    Vnds_video_cache d;
    std::mt19937 rng{0x47584348};
    std::deque<Item> queue;
    std::array<int,512> resident;
    std::array<unsigned,512> refs;
    std::array<unsigned,12> expected;
    unsigned ticks=0, frame=0, loads=0, hits=0, pops=0, simultaneous=0;
    int pending=-1;
    bool blocked=false, held=false, sampled=false;

    void require(bool ok,const char* why) {
        if (ok) return;
        std::fprintf(stderr,"clock %u frame %u queued %zu pending %d\n",
                     ticks,frame,queue.size(),pending);
        throw std::runtime_error(why);
    }

    unsigned word(unsigned triangle,unsigned lane) const {
        unsigned value=(triangle+8192*frame)*0x9e3779b9u+lane*0x3e617bf9u;
        return (value^(value>>13)) & (lane==11 ? 0x0fffffffu : 0xffffffffu);
    }

    bool step(const Item* input=nullptr,bool pop=false,bool complete=true,
              bool flush=false,bool reset=false) {
        ++ticks;
        d.reset=reset;
        d.flush=flush;
        d.valid=input!=nullptr;
        d.index=input ? input->index : ticks%8192;
        d.row=input ? input->row : ticks%256;
        d.rectangle=input && input->rectangle;
        d.last=input && input->last;
        d.empty=input && input->empty;
        d.pop=pop;
        d.load_ready=complete;
        for (unsigned i=0; i<12; ++i)
            d.load_data[i]=complete && pending>=0 ? word(pending,i) : word(ticks,i);
        d.clk=0;
        d.eval();
        bool accept=input && d.ready;
        if (reset || flush) {
            require(!d.q_valid && !d.ready && !d.load_valid,"handshake during cancellation");
            queue.clear();
            resident.fill(-1);
            refs.fill(0);
            pending=-1;
            ++frame;
        } else {
            require(!blocked || d.q_valid,"blocked head disappeared");
            require(!held || d.load_valid,"load withdrawn early");
            if (d.load_valid) {
                require(d.load_index==pending,"spurious or unstable load");
                unsigned slot=pending%512;
                require(!refs[slot],"conflict with an unconsumed slot");
                if (complete) {
                    if (pop && d.q_valid && !d.q_empty) ++simultaneous;
                    resident[slot]=pending;
                    ++refs[slot];
                    pending=-1;
                    ++loads;
                }
            }
            if (d.q_valid) {
                require(!queue.empty(),"stale FIFO entry");
                auto f=queue.front();
                require(d.q_row==f.row && d.q_last==f.last && d.q_empty==f.empty &&
                        d.q_rectangle==f.rectangle,"head metadata or ordering");
                unsigned slot=f.index%512;
                if (!f.empty)
                    require(refs[slot] && resident[slot]==int(f.index),"missing head payload");
                if (pop) {
                    if (!f.empty) {
                        --refs[slot];
                        sampled=true;
                        for (unsigned i=0; i<12; ++i) expected[i]=word(f.index,i);
                    }
                    queue.pop_front();
                    ++pops;
                }
            }
            if (accept) {
                require(pending<0,"admission past outstanding load");
                queue.push_back(*input);
                if (!input->empty) {
                    unsigned slot=input->index%512;
                    if (resident[slot]==int(input->index)) {
                        ++refs[slot];
                        ++hits;
                    } else pending=input->index;
                }
            }
        }
        blocked=d.q_valid && !pop;
        held=d.load_valid && !complete;
        d.clk=1;
        d.eval();
        if (sampled) for (unsigned i=0; i<12; ++i)
            require(d.payload[i]==expected[i],"wrong payload or change without pop");
        return accept;
    }

    void clear(bool reset=false,bool complete=true) {
        step(nullptr,true,complete,!reset,reset);
        for (unsigned i=0; i<512; ++i) {
            require(!d.q_valid && !d.load_valid && !d.ready,"clear leaked a transaction");
            step(nullptr,true);
        }
        require(d.ready,"clear overran 512 clocks");
    }

    void send(Item f) {
        for (unsigned i=0; i<8; ++i) if (step(&f)) return;
        require(false,"unexpected admission stall");
    }

    // Keep requests stable through backpressure. In rate mode the
    // scanner is always valid and the consumer pops every other clock.
    unsigned run(const std::vector<Item>& items,bool rate=false) {
        unsigned next=0, clocks=0;
        bool offer=false;
        while (next<items.size() || !queue.empty()) {
            require(clocks<100+100*items.size(),"no progress");
            if (next<items.size() && (rate || rng()%4)) offer=true;
            bool pop=rate ? clocks%2==0 : rng()%5==0;
            if (step(offer ? &items[next] : nullptr,pop,rate || rng()%3==0)) {
                ++next;
                offer=false;
            }
            ++clocks;
        }
        require(!d.q_valid && pending<0,"stale reply");
        for (auto count : refs) require(!count,"unretired slot reference");
        return clocks;
    }
};

int main() {
    Bench b;
    b.clear(true);
    // The last hit, not the initial fill, pins slot 7. A conflicting
    // triangle waits even while the rasterizer drains one item per clock.
    for (unsigned row=0; row<24; ++row) b.send({7,row,bool(row%2),true});
    b.send({519,24,false,true});
    for (unsigned i=0; i<24; ++i) {
        b.step();
        b.require(b.d.q_valid && !b.d.load_valid,"blocked producer stalled the head");
        b.step(nullptr,true);
    }
    b.run({});
    b.require(b.loads==2 && b.hits==23,"repeated-hit traffic");

    // Read one payload on the same edge that the next slot is written.
    b.send({3,25});
    b.send({511,25,true,true});
    b.step(nullptr,false,false);
    b.step(nullptr,true);
    b.step(nullptr,true);
    b.require(b.simultaneous && b.queue.empty(),"independent read/write ports");
    b.run({{3,26,false,true,true},{3,27,true,true},{1023,28},{1535,28,false,true}});

    // A flush can coincide with a returning miss, a stalled request or
    // an unconsumed hit. Probe both endpoints of the tag clear afterwards.
    for (bool reset : {false,true}) for (bool complete : {false,true}) {
        b.send({3,29});
        b.send({777,29,false,true});
        for (int i=0; i<9; ++i) b.step(nullptr,false,false);
        b.require(b.d.load_valid && b.d.q_valid,"missing pending request or head");
        b.clear(reset,complete);
        unsigned before=b.loads;
        b.run({{0,0},{3,0},{511,0},{1023,0},{511,0,false,true}});
        b.require(b.loads==before+5,"stale frame hit");
    }
    b.step(nullptr,false,true,true);
    for (int i=0; i<173; ++i) b.step();
    b.clear(true);
    std::vector<Item> hot;
    for (unsigned i=0; i<512; ++i) hot.push_back({i,0,bool(i%3),i==511});
    b.run(hot);
    for (unsigned i=0; i<512; ++i) hot.push_back({511,1,bool(i%5),i==511});
    unsigned before=b.loads;
    unsigned cycles=b.run(hot,true);
    b.require(cycles==2*hot.size()+1 && b.loads==before,"hot stream throughput");
    // Fill every queue slot. The next request must wait without changing
    // the head. Drain continuously across the pointer wrap.
    for (unsigned i=0; i<32; ++i) b.send({i,2,i==0,i==31});
    b.step();
    Item waiting{512,3,false,true};
    for (unsigned i=0; i<24; ++i) b.require(!b.step(&waiting),"FIFO overflow");
    b.run({waiting},true);

    // The high two index bits independently distinguish slot 511 aliases.
    b.clear();
    before=b.loads;
    b.run({{2047,0},{4095,0},{8191,0},{8191,0},{6143,0},{2047,0,false,true}});
    b.require(b.loads-before==5,"high tag alias or lost hit");

    // At 8192 entries, rows 64 and 128 first reuse the entries whose
    // tickets crossed bits 19 and 20. A truncated ticket looks invalid.
    // Each reversal reuses 512 entries of the preceding row.
    for (unsigned width : {2048u,8192u}) {
        b.clear();
        std::vector<Item> rows;
        rows.reserve(192*width);
        for (unsigned y=0; y<192; ++y)
            for (unsigned i=0; i<width; ++i)
                rows.push_back({y%2 ? width-1-i : i,y,bool(b.rng()%2),i==width-1});
        before=b.loads;
        b.run(rows);
        b.require(b.loads-before==192*width-191*512,"full frame miss count");
    }
    std::printf("PASS GX cache, 192 rows each at 2048 and 8192 entries, %u clocks, %u pops, %u hits, %u fills, "
                "%u concurrent reads/writes, 1024 hot entries in %u clocks\n",
                b.ticks,b.pops,b.hits,b.loads,b.simultaneous,cycles);
}
