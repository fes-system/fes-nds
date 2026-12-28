// SPDX-License-Identifier: GPL-3.0-or-later
// Two-beat GX transfers through public ports, including VBlank cancellation.
#include "Vnds_video_transfer.h"
#include <array>
#include <cstdio>
#include <random>
#include <stdexcept>

using Packet = std::array<unsigned,12>;
constexpr unsigned bankEntries=8192;

static void check(bool ok, const char* message) {
    if (!ok) throw std::runtime_error(message);
}

struct Bench {
    Vnds_video_transfer d;
    std::mt19937 rng{0x4e4453};
    unsigned reads=0, writes=0, waits=0;

    Bench() {
        d.clk=d.front=d.gx_ready=d.flush=d.store=d.store_pending=d.load_valid=0;
        reset();
    }

    Packet pattern() {
        Packet p;
        for (auto& word : p) word=rng();
        p[11]&=0x0fffffff;
        return p;
    }

    void idle() {
        d.eval();
        check(d.store_ready && !d.gx_valid && !d.load_ready,"missing idle slot");
    }

    void edge(bool ack=false, bool flush=false, const Packet* reply=nullptr) {
        d.gx_ready=ack;
        d.flush=flush;
        d.eval();
        check(bool(d.load_ready)==(reply!=nullptr),"missing, early or stale load reply");
        if (reply) {
            for (unsigned i=0; i<12; ++i)
                check(d.load_data[i]==(*reply)[i],"wrong assembled record");
            ++reads;
        }
        d.clk=1;
        d.eval();
        d.clk=d.gx_ready=d.store=d.flush=0;
        if (flush) d.front^=1;
        d.eval();
    }

    void reset() {
        d.reset=1;
        edge();
        d.reset=d.store_pending=d.load_valid=d.front=0;
        idle();
    }

    void put(unsigned index, const Packet& p, bool flush=false) {
        d.store=1;
        d.store_index=index;
        for (unsigned i=0; i<12; ++i) d.store_data[i]=p[i];
        idle();
        edge(false,flush);
        d.store_index=index^(bankEntries-1);
        for (unsigned i=0; i<12; ++i) d.store_data[i]=0;
    }

    // A flush can hit either a stalled beat or the response edge. The
    // new request can have exactly the same index on the opposite bank.
    enum Flush { None, Stall, Reply };
    void beat(bool write, unsigned entry, unsigned half, const Packet& p,
              Flush when=None, bool retire=false) {
        unsigned delay=when==Stall ? 2+rng()%8 : rng()%8;
        std::array<unsigned,8> held{};
        for (unsigned i=0; i<=delay; ++i) {
            bool ack=i==delay;
            bool flush=(when==Stall && i==0) || (when==Reply && ack);
            for (unsigned j=0; j<8; ++j) {
                unsigned k=8*half+j;
                d.gx_rdata[j]=ack && k<12 ? p[k] : rng();
                if (k==11) d.gx_rdata[j]|=0xf0000000; // upper padding is ignored
            }
            d.gx_ready=ack;
            d.flush=flush;
            d.eval();
            check(d.gx_valid && bool(d.gx_write)==write && d.gx_addr==2*entry+half,
                  "dropped, reordered or misaddressed beat");
            check(!d.store_ready,"accepted a second store while busy");
            for (unsigned j=0; j<8; ++j) {
                unsigned k=8*half+j;
                if (write) check(d.gx_wdata[j]==(k<12 ? p[k] : 0),"wrong store lane or padding");
                if (i) check(d.gx_wdata[j]==held[j],"payload changed under stall");
                held[j]=d.gx_wdata[j];
            }
            if (!ack) ++waits;
            edge(ack,flush,ack && retire ? &p : nullptr);
        }
        if (write && half) ++writes;
    }

    void read(unsigned entry, const Packet& p) {
        beat(false,entry,0,p);
        beat(false,entry,1,p,None,true);
        idle();
    }
};

static void interrupted(Bench& b) {
    auto& d=b.d;
    for (auto cut : {Bench::Stall,Bench::Reply}) for (unsigned half : {0u,1u}) {
        auto old=b.pattern(), fresh=b.pattern();
        unsigned bank=d.front;
        unsigned slot=bankEntries*bank+bankEntries-1;
        d.load_index=bankEntries-1;
        d.load_valid=1;
        b.edge();
        if (half) b.beat(false,slot,0,old);
        b.beat(false,slot,half,old,cut);
        // A VBlank during the first beat cancels the cache reply but
        // cannot retract the second beat of the in-flight AXI read.
        if (!half) b.beat(false,slot,1,old);
        b.idle();
        b.edge();
        b.read(slot^bankEntries,fresh);
        d.load_valid=0;

        // A store always uses the bank captured on its acceptance. A
        // load held at the last write response cannot cross that flush.
        auto p=b.pattern();
        unsigned target=bankEntries*!d.front;
        b.put(0,p);
        b.beat(true,target,0,p,half ? Bench::None : cut);
        if (half && cut==Bench::Reply) d.load_valid=1;
        b.beat(true,target,1,p,half ? cut : Bench::None);
        b.idle();
        d.load_valid=0;
        b.edge();
        b.idle();
    }
    // Simultaneous store and flush at idle. A second flush before the
    // final ACK must still leave both beats bound to the initial bank.
    unsigned slot=bankEntries*!d.front+1024;
    auto p=b.pattern();
    b.put(1024,p,true);
    b.beat(true,slot,0,p,Bench::Stall);
    b.beat(true,slot,1,p);
    b.idle();
    for (bool write : {false,true}) for (bool upper : {false,true}) {
        p=b.pattern();
        if (write) b.put(7,p);
        else {
            d.load_valid=1;
            d.load_index=7;
            b.edge();
        }
        if (upper) b.beat(write,bankEntries*(d.front^write)+7,0,p);
        b.edge();
        check(d.gx_valid && !d.store_ready,"reset test did not interrupt a beat");
        b.reset();
    }
}

int main() try {
    Bench b;
    interrupted(b);
    auto& d=b.d;
    for (unsigned bank=0; bank<2; ++bank) {
        d.load_valid=1;
        for (unsigned index=0; index<bankEntries; ++index) {
            // Both clients stay pending. Simulate waiting for guest CE
            // after a read, then let an enabled store use that slot.
            d.store_pending=1;
            d.load_index=index;
            for (unsigned n=index%5; n; --n) {
                b.idle();
                b.edge();
            }
            auto p=b.pattern();
            unsigned dest=bankEntries*(1-bank)+index;
            b.put(index,p);
            b.beat(true,dest,0,p);
            b.beat(true,dest,1,p);
            b.read(bankEntries*bank+index,b.pattern());
        }
        // A waiting swap reserves the idle slot. Never start the old
        // read on the CE that flushes it.
        d.store_pending=0;
        b.edge(false,true);
        b.idle();
        d.load_valid=0;
    }
    std::printf("PASS GX transfer, %u stores, %u loads, %u wait clocks, flush, reset and fairness\n",
                b.writes,b.reads,b.waits);
} catch (const std::exception& e) {
    std::fprintf(stderr,"FAIL %s\n",e.what());
    return 1;
}
