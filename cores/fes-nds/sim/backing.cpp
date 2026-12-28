// SPDX-License-Identifier: GPL-3.0-or-later
// Independent sparse memory images on the AXI and guest sides. All traffic
// and checks use public ports, including cache residency and reset checks.
#include "Vnds_backing.h"
#include <array>
#include <cstdint>
#include <iostream>
#include <random>
#include <stdexcept>
#include <unordered_map>

constexpr uint32_t rom = 0x20000000, save = 0x00800000, firmware = 0x00900000;
constexpr uint32_t gxBase = 0x00a00000, gxLimit = 0x00a40000;
enum Channel { AR=1, AW=2, W=4, R=8, B=16, all=31 };

static void check(bool ok, const char* message) {
    if (!ok) throw std::runtime_error(message);
}

struct Memory {
    std::unordered_map<uint32_t,uint8_t> changes;
    uint8_t byte(uint32_t addr) const {
        auto it = changes.find(addr);
        if (it != changes.end()) return it->second;
        uint32_t v = (addr ^ 0x2497b375) * 0x9e3779b9u;
        return (v ^ (v>>13)) >> 24;
    }
    uint32_t word(uint32_t addr) const {
        uint32_t value = 0;
        for (int i=0; i<4; ++i) value |= uint32_t(byte(addr+i)) << (8*i);
        return value;
    }
    void store(uint32_t addr, uint32_t data, unsigned lanes) {
        for (int i=0; i<4; ++i) if ((lanes>>i)&1) changes[addr+i] = data >> (8*i);
    }
};

struct Bench {
    Vnds_backing d;
    Memory external, reference;
    std::mt19937 rnd{0x9b7ac4};
    bool ar=false, aw=false, w=false;
    uint32_t read_addr=0, write_addr=0, strb=0;
    std::array<uint32_t,8> data{};
    unsigned held=0, reads=0, writes=0;
    unsigned nr=0, nc=0, ns=0, ng=0, stalls=0;

    Bench() {
        d.reset = d.axi_reset = 1;
        d.rom_bytes = rom;
        d.mem_valid = d.rom_valid = d.save_valid = d.firmware_present = d.gx_valid = 0;
        d.axi_rresp = d.axi_bresp = 0;
        d.axi_rlast = 1;
        tick(false);
        d.reset = d.axi_reset = 0;
    }
    void ram(uint32_t addr, unsigned mask=0, uint32_t value=0) {
        d.mem_valid=1; d.mem_addr=addr; d.mem_wstrb=mask; d.mem_wdata=value;
    }
    void card(uint32_t addr) {
        d.rom_valid=1; d.rom_addr=addr;
    }
    void backup(unsigned addr, bool write=false, uint8_t value=0) {
        d.save_valid=1; d.save_addr=addr; d.save_write=write; d.save_wdata=value;
    }
    void flash(unsigned addr) {
        d.firmware_present=1; d.firmware_addr=addr;
    }
    void geometry(unsigned index, bool write=false) {
        check(index<8192 && !d.gx_valid,"overlapping GX requests");
        d.gx_valid=1; d.gx_addr=index; d.gx_write=write;
        for (int i=0; i<8; ++i) d.gx_wdata[i]=rnd();
    }
    void reset(bool controller=false) {
        d.mem_valid=d.rom_valid=d.save_valid=d.firmware_present=d.gx_valid=0;
        d.reset=1;
        d.axi_reset=controller;
        tick(false,0);
        d.reset=d.axi_reset=0;
    }

    void tick(bool enable=true, unsigned allow=all) {
        d.clk=0;
        if (d.axi_reset) {
            ar=aw=w=false;
            held=0;
        }
        d.axi_arready=!!(allow&AR);
        d.axi_awready=!!(allow&AW);
        d.axi_wready=!!(allow&W);
        d.axi_rvalid=ar && (allow&R);
        d.axi_bvalid=aw && w && (allow&B);
        if (ar) for (int i=0; i<8; ++i) d.axi_rdata[i]=external.word(read_addr+4*i);
        d.bus_ce=0;
        d.eval();
        d.bus_ce=enable && d.firmware_ready && !d.fault;
        d.eval();
        if (d.firmware_present && d.firmware_ready)
            check(d.firmware_data==reference.byte(firmware+d.firmware_addr),"firmware byte");
        if (d.axi_reset)
            check(!d.axi_awvalid && !d.axi_wvalid && !d.axi_arvalid,"controller reset");
        if (d.drained) check(!ar && !aw && !w && !held,"drain reported during a transfer");
        check(!d.axi_arlen && !d.axi_awlen && d.axi_wlast,"wrong line length");
        check(!(d.axi_arvalid && (d.axi_awvalid || d.axi_wvalid)),"concurrent AXI owners");

        // Remember each independently stalled address or write payload.
        if (held&AR) check(d.axi_arvalid && d.axi_araddr==read_addr,"AR changed under stall");
        if (held&AW) check(d.axi_awvalid && d.axi_awaddr==write_addr,"AW changed under stall");
        if (held&W) {
            check(d.axi_wvalid && strb==d.axi_wstrb,"WSTRB changed under stall");
            for (int i=0; i<8; ++i) check(data[i]==d.axi_wdata[i],"WDATA changed under stall");
        }
        held=0;
        if (d.axi_arvalid) {
            check(!ar && !aw && !w && !(d.axi_araddr&31),"invalid read command");
            read_addr=d.axi_araddr;
            if (d.axi_arready) { ar=true; ++reads; }
            else held|=AR;
        }
        if (d.axi_awvalid) {
            bool gxRange=d.axi_awaddr>=gxBase && d.axi_awaddr<gxLimit;
            check(!ar && !aw && !(d.axi_awaddr&31) && (d.axi_awaddr<firmware || gxRange),"invalid write address");
            write_addr=d.axi_awaddr;
            if (d.axi_awready) aw=true;
            else held|=AW;
        }
        if (d.axi_wvalid) {
            check(!ar && !w && d.axi_wstrb,"invalid write payload");
            strb=d.axi_wstrb;
            for (int i=0; i<8; ++i) data[i]=d.axi_wdata[i];
            if (d.axi_wready) w=true;
            else held|=W;
        }
        stalls+=held!=0;
        if (d.axi_rvalid && d.axi_rready && d.axi_rlast) ar=false;
        if (d.axi_bvalid && d.axi_bready) {
            if (!d.axi_bresp) for (int i=0; i<8; ++i)
                external.store(write_addr+4*i,data[i],(strb>>(4*i))&15);
            aw=w=false;
            ++writes;
        }

        bool m=d.mem_ready, c=d.rom_ready, s=d.save_ready, g=d.gx_ready;
        if (g) {
            check(d.gx_valid && !d.reset && !d.axi_reset && !d.fault,"spurious GX completion");
            uint32_t a=gxBase+32*d.gx_addr;
            if (d.gx_write) {
                check(d.axi_bvalid && d.axi_bready && !d.axi_bresp && write_addr==a && strb==0xffffffffu,
                      "early, failed or misdirected GX write");
                for (int i=0; i<8; ++i) {
                    check(data[i]==d.gx_wdata[i] && external.word(a+4*i)==data[i],"GX write lane");
                    reference.store(a+4*i,data[i],15);
                }
            } else {
                check(d.axi_rvalid && d.axi_rready && d.axi_rlast && !d.axi_rresp && read_addr==a,
                      "early, failed or misdirected GX read");
                for (int i=0; i<8; ++i)
                    check(d.gx_rdata[i]==reference.word(a+4*i),"GX read lane");
            }
            ++ng;
        }
        check(m+c+s<=1,"multiple guest responses");
        if (m || c || s) check(!d.reset && !d.fault && d.firmware_ready,"unusable guest response");
        if (d.bus_ce && m) {
            check(d.mem_valid,"stale RAM response");
            uint32_t a=d.mem_addr;
            if (d.mem_wstrb) {
                reference.store(a,d.mem_wdata,d.mem_wstrb);
                check(external.word(a)==reference.word(a),"premature RAM write ack or wrong byte mask");
            } else check(d.mem_rdata==reference.word(a),"RAM word");
            ++nr;
        }
        if (d.bus_ce && c) {
            check(d.rom_valid,"stale ROM response");
            uint64_t a=d.rom_addr;
            uint32_t expected=0;
            for (unsigned i=0; i<4; ++i) {
                unsigned byte=a+i<d.rom_bytes && a+i<rom ? reference.byte(rom+a+i) : 0xff;
                expected|=byte<<(8*i);
            }
            check(d.rom_rdata==expected,"ROM word or bounds");
            ++nc;
        }
        if (d.bus_ce && s) {
            check(d.save_valid,"stale save response");
            uint32_t a=save+d.save_addr;
            if (d.save_write) {
                reference.store(a,d.save_wdata,1);
                check(external.byte(a)==d.save_wdata,"premature save write ack or wrong lane");
            } else check(d.save_rdata==reference.byte(a),"save byte");
            ++ns;
        }
        d.clk=1;
        d.eval();
        if (d.bus_ce && m) d.mem_valid=0;
        if (d.bus_ce && c) d.rom_valid=0;
        if (d.bus_ce && s) d.save_valid=0;
        if (g) d.gx_valid=0;
    }

    void finish() {
        for (int n=0; n<128; ++n) {
            tick();
            if (!d.mem_valid && !d.rom_valid && !d.save_valid && !d.gx_valid && d.firmware_ready && d.drained) return;
        }
        throw std::runtime_error("timeout waiting for bridge");
    }
};

static void cache(Bench& b) {
    // At the normal 2:1 master/bus ratio each hot word must consume one
    // bus slot. A sequential line fetch serves eight consecutive ARM words.
    unsigned before=b.reads;
    for (unsigned i=0; i<128; ++i) { b.ram(i*4); b.finish(); }
    check(b.reads==before+16,"sequential line fill count");
    for (unsigned i=0; i<128; ++i) {
        b.ram(i*4);
        b.tick(false);
        b.tick();
        check(!b.d.mem_valid,"hot instruction read waited an extra bus slot");
    }
    for (unsigned i=0; i<8; ++i) for (unsigned mask=1; mask<=15; ++mask) {
        b.ram(i*4,mask,b.rnd()); b.finish();
        b.ram(i*4); b.finish();
    }
    check(b.reads==before+16,"write-through line lost");
    b.ram(0x2000); b.finish(); // conflict with address zero
    b.ram(0,5,0xaabbddee); b.finish(); // a miss must not update the colliding tag
    b.ram(0x2000); b.finish();
    b.ram(0); b.finish();
    check(b.reads==before+18,"conflict or write miss allocation");
    for (unsigned a : {0x3ffffcu,0x400000u,0x410000u,0x430000u,0x434000u,0x7ffffcu}) {
        b.ram(a); b.finish();
    }
    b.card(rom-4); b.finish();
    for (unsigned n=1; n<=3; ++n) {
        // Fresh AXI reply, then a cache hit on each half of a line.
        const unsigned last=0x120+0x40*n+(n&1)*16;
        b.d.rom_bytes=last+n;
        before=b.reads;
        b.card(last); b.finish();
        b.card(last); b.finish();
        b.card(last+4); b.finish();
        check(b.reads==before+1,"trimmed line refill or open bus");
    }
    b.d.rom_bytes=0x120;
    b.card(0x11c); b.finish();
    before=b.reads;
    for (unsigned a : {0x120u,0x124u,rom,0xfffffffcu}) { b.card(a); b.finish(); }
    b.d.rom_bytes=0;
    b.card(0); b.finish();
    check(b.reads==before,"out-of-image ROM access reached AXI");
    b.d.rom_bytes=rom;
    b.backup(0xfffe0); b.finish();
    for (unsigned a=0xfffe0; a<0x100000; ++a) {
        b.backup(a,true,b.rnd()); b.finish();
        b.backup(a); b.finish();
    }
    check(b.reads==before+1,"save line failed to retain byte writes");
}

// Exercise every high RAM bit folded into the set. All 64 banks
// below alias the same physical set, as do the ROM and save probes.
static void ram_tags(Bench& b) {
    b.reset();
    unsigned before=b.reads;
    for (unsigned bank=0; bank<64; ++bank) {
        const unsigned addr=(bank<<17) | (bank<<5);
        b.ram(addr); b.finish();
        check(b.reads==++before,"colliding RAM bank looked like a hit");
        for (unsigned offset : {28u,4u,16u,12u}) {
            b.ram(addr+offset);
            b.tick(false); b.tick();
            check(!b.d.mem_valid && b.reads==before,"RAM set reconstruction lost a hot word");
        }
    }
    b.card(0x1000); b.finish();
    b.ram(0); b.finish();
    b.backup(0x800); b.finish();
    b.ram(0); b.finish();
    check(b.reads==before+4,"RAM, card and backup tags must remain distinct");
}

static void firmware_wait(Bench& b) {
    b.reset();
    b.ram(0x400004); b.flash(0x3ffff);
    b.tick(); b.tick();
    check(b.ar && b.read_addr==firmware+0x3ffe0 && b.d.mem_valid,"simultaneous firmware and RAM");
    b.tick();
    check(b.d.firmware_ready,"firmware held machine after reply");
    b.tick(); b.tick(); b.tick(); // RAM read address
    check(b.ar && b.read_addr==0x400000,"RAM starved after firmware");
    b.tick(false); // leave RAM reply pending
    b.flash(0x22);
    for (int i=0; i<20; ++i) b.tick(false);
    check(b.d.firmware_ready && b.d.mem_ready && b.d.mem_valid,"blocked reply or firmware deadlock");
    b.finish();
    unsigned reads=b.reads;
    b.ram(0x400014); b.tick();
    check(b.d.mem_valid && !b.d.axi_arvalid,"firmware miss retained sampled pair");
    b.tick();
    check(!b.d.mem_valid && b.reads==reads,"firmware refill interrupted pending upper half");
    b.flash(0x200);
    b.tick(); b.tick();
    b.flash(0x300); // ignore a stale line even with no bus enable
    b.tick(false);
    check(!b.d.firmware_ready,"stale firmware ready");
    b.finish();
}

static void halves(Bench& b) {
    for (unsigned first : {4u,20u}) {
        b.reset();
        unsigned reads=b.reads;
        b.ram(first);
        b.tick(); b.tick();
        if (first==20) b.tick(true,0); // stalled AR
        b.tick();
        check(b.ar,"missing line read");
        if (first==20) {
            b.tick(true,0); // stalled R
            check(b.d.mem_valid && !b.d.mem_ready,"reply before refill data");
            b.tick(false); // R
            b.tick(false); // deposit while paused
            b.tick(false);
            check(b.d.mem_ready && b.d.mem_valid,"paused refill dropped reply");
        } else b.tick(); // R
        b.tick(); // guest reply
        check(!b.d.mem_valid,"line fill delayed reply");
        // No intervening lookup clock, even across byte 16. Read all
        // eight words starting in the half opposite the refill request.
        for (unsigned i=0; i<8; ++i) {
            b.ram((first^16)^(i*4)); b.tick();
            check(!b.d.mem_valid,"post-refill RAM word missed first bus slot");
        }
        check(b.reads==reads+1,"second AXI read for adjacent half");

        // Put RAM first in the rotation. The out-of-range card request
        // samples the same set on the opposite half without evicting it.
        b.backup(0x28); b.finish();
        b.card(rom+0x1000+(first^16)); b.tick(false);
        b.ram(first,5,0xaabbddee); b.tick();
        b.tick(false,W); b.tick(false,AW); b.finish();
        b.tick(false);
        b.ram(first); b.finish();
        b.ram(first^16); b.finish();
        check(b.reads==reads+2,"masked store lost a half");

        // Interrupt the deposit edge with a new image at a colliding tag.
        unsigned next=first+0x2000;
        b.tick(false);
        b.ram(next);
        for (int n=0; n<3 && !b.ar; ++n) b.tick();
        check(b.ar && b.read_addr==(next&~31u),"missing read before interrupted fill");
        b.tick(false);
        check(b.d.mem_ready && b.d.mem_valid,"no pending reply at reset");
        b.reset(first==20);
        for (unsigned addr : {next,next^16}) {
            b.external.store(addr,0x35a70000+addr,15);
            b.reference.store(addr,0x35a70000+addr,15);
        }
        b.ram(next^16); b.finish();
        b.ram(next); b.finish();
        check(b.reads==reads+4,"partial fill survived reset");
    }
}

static void refill_ports(Bench& b) {
    b.reset();
    unsigned reads=b.reads;
    b.d.rom_bytes=0x13;
    b.card(12); b.finish();
    b.card(16); b.tick();
    check(!b.d.rom_valid && b.reads==reads+1,"trimmed card word stalled after refill");
    b.d.rom_bytes=rom;
    b.backup(23); b.finish();
    b.backup(3); b.tick();
    check(!b.d.save_valid && b.reads==reads+2,"save byte stalled after refill");

    // Give save priority, then let its request arrive during a RAM
    // miss. The deposit must read RAM's low row, not the live save set.
    // Mixing that save tag with RAM's high data would return a false hit.
    b.card(rom); b.tick();
    b.ram(0x4010); b.tick(); b.tick(); b.tick();
    check(b.ar && b.read_addr==0x4000,"missing RAM refill before grant change");
    b.backup(23);
    b.tick(); b.tick();
    check(!b.d.mem_valid && b.d.save_valid,"late save stole refill response");
    b.tick();
    check(b.d.save_valid && !b.d.axi_arvalid,"late save used wrong sampled set");
    b.tick();
    check(!b.d.save_valid && b.reads==reads+3,"late save lost resident row");

    // A write to the newly filled high half must still wait for B.
    b.ram(0x4020); b.finish();
    b.ram(0x4030,6,0x76543210); b.tick();
    b.tick(true,W); b.tick(true,AW); b.tick(true,0);
    check(b.aw && b.w && b.d.mem_valid && !b.d.mem_ready,"retained pair bypassed B");
    b.tick(); b.tick();
    check(!b.d.mem_valid,"write reply delayed");
    b.ram(0x4030); b.tick();
    check(b.d.mem_valid && !b.d.axi_arvalid,"write retained pre-merge data");
    b.tick();
    check(!b.d.mem_valid && b.reads==reads+4,"masked write lost refilled line");
}

// On the board an ARM9 execute tick can be immediately followed by
// the next bus tick. No address is available to sample in between.
static void gaps(Bench& b) {
    auto idle = [&](unsigned clocks) {
        for (unsigned i=0; i<clocks; ++i) {
            b.tick(i&1);
            check(b.d.drained && !b.d.mem_ready && !b.d.rom_ready && !b.d.save_ready,
                  "idle clocks produced a transfer");
        }
    };
    b.reset();
    unsigned reads=b.reads;
    for (unsigned a : {0u,32u}) {
        idle(3);
        b.ram(a); b.tick();
        check(b.d.mem_valid,"cold line acknowledged on first clock");
        b.finish();
    }
    // A one-clock open-bus read samples just the low half of set 0.
    b.card(rom+0x1000); b.tick();
    check(!b.d.rom_valid,"open bus stalled");
    idle(1);
    b.ram(16); b.tick();
    check(b.d.mem_valid && !b.d.axi_arvalid,"unsampled half hit or refilled");
    b.tick();
    check(!b.d.mem_valid,"neighbour missing on second clock");
    for (unsigned i=0; i<32; ++i) {
        idle(1+i%7);
        b.ram((i&7)*4); b.tick();
        check(!b.d.mem_valid,"hot ARM9 fetch stalled after execute");
    }
    idle(4);
    b.ram(32); b.tick();
    check(b.d.mem_valid && !b.d.axi_arvalid,"same tag, different set hit or refilled");
    b.tick();
    check(!b.d.mem_valid && b.reads==reads+2,"resident set switch lost a cycle");

    // A masked store must not complete from either retained half.
    idle(1);
    b.ram(48,9,0x76543210); b.tick();
    b.tick(false,AW); b.tick(false,W); b.tick(true,0);
    check(b.d.mem_valid && b.aw && b.w,"hit bypassed pending write");
    b.finish();
    idle(2);
    b.ram(48); b.finish();
    idle(1);
    b.ram(32); b.tick();
    check(!b.d.mem_valid && b.reads==reads+2,"store evicted neighbouring row");

    // A hot RAM word must yield to the next owners. The card shares
    // RAM's set but has a different tag. The save byte has another set.
    idle(3);
    b.ram(48); b.card(0x1020); b.backup(13); b.tick();
    check(b.d.mem_valid && b.d.rom_valid && b.d.save_valid,"false hit on colliding card tag");
    for (int n=0; n<12 && b.d.rom_valid; ++n) b.tick();
    check(!b.d.rom_valid && b.d.mem_valid && b.d.save_valid,"idle gap rotated card grant");
    for (int n=0; n<12 && b.d.save_valid; ++n) b.tick();
    check(!b.d.save_valid && b.d.mem_valid,"save lost priority after card");
    b.finish();
    check(b.reads==reads+5,"colliding card did not displace RAM");

    b.ram(32); b.finish();
    idle(2);
    b.flash(64); b.ram(48); b.tick();
    check(!b.d.mem_ready && b.d.mem_valid,"hot fetch bypassed firmware miss");
    b.finish();
    check(b.reads==reads+6,"firmware pause lost resident RAM");
    idle(1);
    b.reset();
    b.external.store(48,0xddaaffcc,15);
    b.reference.store(48,0xddaaffcc,15);
    b.ram(48); b.finish();
    check(b.reads==reads+7,"retained row survived reset");
}

static void arbitration(Bench& b) {
    for (unsigned first : {0u,16u}) {
        b.reset();
        b.ram(first); b.finish();
        b.backup(0x28); b.finish(); // RAM has priority again
        unsigned reads=b.reads;
        b.card(0x1000+(first^16)); b.tick(false); // same set, other half
        b.ram(first); b.tick();
        check(b.d.mem_valid && b.d.rom_valid && !b.d.axi_arvalid,"premature half or AXI request");
        b.tick();
        check(!b.d.mem_valid && b.d.rom_valid && b.reads==reads,"RAM hit lost priority");
        b.finish();
        check(b.reads==reads+1,"card read lost or repeated");
    }
}

static void resets(Bench& b) {
    // Reset after AW only, W only, both, and neither. Warm reset drops the
    // guest reply and drains the already launched store exactly once.
    for (unsigned subset : {0u,unsigned(AW),unsigned(W),unsigned(AW|W)}) {
        b.reset();
        uint32_t addr=0x105c, value=b.rnd();
        b.ram(addr,9,value);
        b.tick();
        b.tick(false,subset);
        check(b.aw==bool(subset&AW) && b.w==bool(subset&W),"write split not exercised");
        unsigned before=b.writes;
        b.reset();
        check(!b.d.drained && !b.d.firmware_ready,"warm reset forgot pending write");
        b.ram(addr);
        b.reference.store(addr,value,9);
        b.finish();
        check(b.writes==before+1,"write lost or replayed across reset");
    }
    b.backup(7,true,0xee);
    b.tick(); b.tick(false,W);
    b.reset(true); // both endpoints abandon an incomplete transfer
    b.backup(7); b.finish();
    for (bool accepted : {false,true}) {
        b.reset();
        b.ram(0x460);
        b.tick(); b.tick(); b.tick(false,accepted ? AR : 0);
        b.reset();
        b.ram(0x480);
        b.finish();
    }
    // A loader can reuse an address after reset and drain.
    b.reset();
    check(b.d.drained,"quiescent reset failed");
    b.reference.store(0x480,0x1234abcd,15);
    b.external.store(0x480,0x1234abcd,15);
    b.ram(0x480); b.finish();
}

static void errors(Bench& b) {
    for (int error=0; error<4; ++error) {
        b.reset();
        if (error==0) { b.d.axi_bresp=2; b.backup(27,true,0x42); }
        if (error==1) { b.d.axi_rresp=3; b.ram(4); }
        if (error==2) { b.d.axi_rresp=2; b.flash(0x12); }
        if (error==3) { b.d.axi_rlast=0; b.card(0); }
        for (int n=0; n<12 && !b.d.fault; ++n) b.tick();
        check(b.d.fault && !b.d.firmware_ready,"missing AXI fault");
        b.d.axi_rresp=b.d.axi_bresp=0;
        b.d.axi_rlast=1;
        for (int i=0; i<6; ++i) b.tick();
        check(b.d.fault && b.d.drained && !b.d.mem_ready && !b.d.save_ready && !b.d.rom_ready,
              "failed response escaped or AXI remained stuck");
    }
    b.reset();
    b.ram(4); b.finish();
}

static void gx_traffic(Bench& b) {
    b.reset();
    // This RAM line hashes to the same set as the first GX beat. Start
    // GX on the high-half deposit clock and hold the RAM response.
    constexpr unsigned hot=0xa00;
    b.ram(hot+4);
    b.tick(); b.tick(); b.tick(); b.tick(false);
    check(b.d.mem_ready && b.d.mem_valid,"expected held RAM response");
    unsigned reads=b.reads, writes=b.writes;
    for (bool write : {true,false}) for (unsigned index : {0u,1u,4095u,4096u,8191u}) {
        b.geometry(index,write);
        for (int i=0; i<32 && b.d.gx_valid; ++i) {
            b.tick(false,i%3==1 ? AR|W : all);
            check(b.d.mem_ready && !b.d.drained && b.d.mem_rdata==b.reference.word(hot+4),
                  "GX disturbed pending RAM reply");
        }
        check(!b.d.gx_valid,"GX blocked by held RAM reply");
    }
    b.tick();
    check(!b.d.mem_valid && b.reads==reads+5 && b.writes==writes+5,"GX range or beat count");

    // Keep serving all eight hot instruction words under AXI stalls.
    // The final guest and GX transfers complete on exactly the same edge.
    b.geometry(0);
    b.tick(false); b.tick(false);
    for (int i=0; i<8; ++i) {
        b.ram(hot+4*i);
        b.tick(true,i==7 ? R : 0);
        check(!b.d.mem_valid && bool(b.d.gx_valid)==(i!=7),"hot hit blocked by GX");
    }

    // A masked store arrives between W and AW. Give the guest only
    // this one bus edge. Both GX and firmware must subsequently progress
    // while the completed store waits for the next bus edge.
    b.geometry(4096,true); b.tick(false);
    b.ram(hot+20,6,0xdeadbeef);
    b.tick(true,W);
    check(b.w && !b.aw && b.d.mem_valid,"missing overlapping GX and guest stores");
    b.tick(false,AW); b.tick(false,B);
    check(!b.d.gx_valid && !b.d.drained,"queued store lost");
    b.flash(0x1234);
    b.geometry(4096);
    for (int i=0; i<20; ++i) b.tick(false);
    check(b.d.mem_ready && b.d.mem_valid && b.d.firmware_ready && !b.d.gx_valid,
          "guest store, firmware or GX starved while paused");
    b.tick();
    b.ram(hot+20); b.finish();
    check(b.reads==reads+8 && b.writes==writes+7,"GX evicted a guest cache line");

    // A miss can also become locked only during another client's beat.
    // Present competing GX requests at every idle slot, with no more CE.
    b.geometry(0); b.tick(false);
    b.ram(0x400000); b.tick(false,0); b.tick(true,AR);
    for (int i=0; i<24; ++i) {
        if (!b.d.gx_valid) b.geometry(i);
        b.tick(false);
    }
    check(b.d.mem_ready && b.d.mem_valid && b.d.mem_rdata==b.reference.word(0x400000),
          "one-shot guest miss phase-starved by GX");
    b.finish();
}

static void gx_recovery(Bench& b) {
    for (unsigned subset : {0u,unsigned(AW),unsigned(W),unsigned(AW|W)}) {
        b.reset();
        unsigned writes=b.writes, completed=b.ng;
        b.geometry(8191,true);
        b.tick(false); b.tick(false,subset);
        check(b.aw==bool(subset&AW) && b.w==bool(subset&W),"GX split not exercised");
        // Poison the live request. The old payload must still reach
        // memory once, without acknowledging the new run's read.
        for (int i=0; i<8; ++i) {
            b.reference.store(gxLimit-32+4*i,b.d.gx_wdata[i],15);
            b.d.gx_wdata[i]^=0xffffffffu;
        }
        b.d.gx_addr=0;
        b.reset();
        check(!b.d.drained && !b.d.firmware_ready,"warm reset forgot GX write");
        b.geometry(8191); b.finish();
        check(b.writes==writes+1 && b.ng==completed+1,"stale GX reply or duplicate write");
    }
    for (bool accepted : {false,true}) {
        b.reset();
        unsigned writes=b.writes;
        b.geometry(2); b.tick(false);
        b.ram(0x100,15,b.rnd()); b.tick(true,accepted ? AR : 0);
        b.reset(); // the reserved guest store never reached AXI
        b.geometry(3); b.ram(0x100); b.finish();
        check(b.writes==writes,"queued guest store survived reset");
    }
    b.geometry(0,true); b.tick(false); b.tick(false,W);
    b.reset(true);
    b.geometry(0); b.finish();

    for (int error=0; error<3; ++error) {
        b.reset();
        unsigned completed=b.ng;
        b.geometry(42,error==0); b.tick(false); b.tick(false);
        if (error==0) b.d.axi_bresp=2;
        if (error==1) b.d.axi_rresp=3;
        if (error==2) b.d.axi_rlast=0;
        b.ram(0x104,15,b.rnd());
        b.tick();
        check(b.d.fault && !b.d.firmware_ready,"missing GX fault");
        unsigned reads=b.reads, writes=b.writes;
        b.d.axi_rresp=b.d.axi_bresp=0; b.d.axi_rlast=1;
        for (int i=0; i<10; ++i) b.tick();
        check(b.d.fault && b.d.drained && b.d.gx_valid && b.ng==completed &&
              b.d.mem_valid && b.reads==reads && b.writes==writes,"GX fault retried, leaked or stuck");
    }
    b.reset();
    b.geometry(42); b.finish();
}

static void mixed(Bench& b, bool with_gx=false) {
    unsigned target=4096, mem=b.nr, cart=b.nc, backup=b.ns;
    unsigned geometry=b.ng;
    b.d.rom_bytes=0x10003;
    b.flash(17);
    for (unsigned n=0; n<500000; ++n) {
        if (with_gx && !b.d.gx_valid) b.geometry(b.rnd()%8192,n&1);
        if (!b.d.mem_valid && b.nr-mem<target) {
            unsigned base=b.rnd()%2 ? 0x400000 : 0;
            unsigned address=base+(b.rnd()&0xffc);
            unsigned mask=b.rnd()%3 ? 0 : 1+b.rnd()%15;
            b.ram(address,mask,b.rnd());
        }
        if (!b.d.rom_valid && b.nc-cart<target) b.card(b.rnd()&0x1fffc);
        if (!b.d.save_valid && b.ns-backup<target) {
            unsigned address=b.rnd()&1023;
            bool write=b.rnd()&1;
            b.backup(address,write,b.rnd());
        }
        bool enable=(n&1) && (b.rnd()%4);
        b.tick(enable,b.rnd()&all);
        if (b.d.bus_ce && !(b.rnd()%17)) b.flash(b.rnd()&0x3ffff);
        if (b.nr-mem==target && b.nc-cart==target && b.ns-backup==target) {
            b.finish();
            if (with_gx) check(b.ng-geometry>=target,"GX starved under mixed traffic");
            check(b.external.changes==b.reference.changes,"unintended physical write");
            check(b.stalls>1000,"missing independent AXI backpressure");
            return;
        }
        check(b.nr-mem<=b.nc-cart+1 && b.nc-cart<=b.ns-backup+1 && b.ns-backup<=b.nr-mem+1,
              "round-robin starvation");
    }
    throw std::runtime_error("mixed traffic timeout");
}

int main() try {
    Bench b;
    cache(b);
    ram_tags(b);
    firmware_wait(b);
    resets(b);
    errors(b);
    mixed(b);
    halves(b);
    refill_ports(b);
    arbitration(b);
    gaps(b);
    gx_traffic(b);
    gx_recovery(b);
    mixed(b,true);
    std::cout << "PASS LPDDR4 bridge, 128 hot words in 128 bus slots, 32 hot fetches after gaps, "
              << "24576 mixed guest transfers, " << b.ng << " GX transfers, "
              << b.reads << " AXI reads, " << b.writes << " writes, " << b.stalls
              << " stalled cycles, firmware, coherency, reset drain and faults\n";
} catch (const std::exception& e) {
    std::cerr << "FAIL " << e.what() << '\n';
    return 1;
}
