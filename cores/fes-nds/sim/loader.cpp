// SPDX-License-Identifier: GPL-3.0-or-later
// Probe enters through the host aperture and returns both signatures there.
// The simulated Bank B begins empty. It is never preloaded or inspected.
#include "Vnds_loader.h"
#include "image.h"
#include <array>
#include <initializer_list>
#include <iostream>
#include <memory>
#include <random>
#include <unordered_map>

constexpr uint32_t mem=0x40000000, card=0x60000000, save=0x40800000, flash=0x40900000;
constexpr uint32_t load=0x4c4f4144, run=0x52554e21, stop=0x53544f50;
enum Channels { AR=1, AW=2, W=4, R=8, B=16, all=31 };

struct Test {
    Vnds_loader d;
    std::mt19937 rng{0xaba9};
    std::unordered_map<uint32_t,uint32_t> bank;
    bool ar=false, aw=false, w=false, lower=false;
    static bool gx(uint32_t a) { return a>=0x00a00000 && a<0x00b00000; }
    uint32_t addr=0, strobes=0;
    std::array<uint32_t,8> payload{};
    unsigned writes=0, reads=0, guest_cycles=0, card_reads=0;

    Test() {
        d.execution_hold=0;
        d.host_read=d.host_write=d.host_stop=d.memory_ready=0;
        d.keys=d.pen_down=d.lid_closed=d.mic_sample=0;
        d.touch_x=d.touch_y=256;
        d.rtc_bcd=0x24010101000000ull;
        d.axi_bresp=d.axi_rresp=0;
        d.reset=d.axi_reset=1;
        step();
        d.axi_reset=0;
        step();
        d.reset=0;
    }

    bool step(unsigned allow=all, bool wrong_last=false) {
        d.clk=0;
        d.ce=(rng()&15)!=0 || d.host_stop || d.reset || d.axi_reset || !d.memory_ready;
        d.axi_arready=bool(allow&AR);
        d.axi_awready=bool(allow&AW);
        d.axi_wready=bool(allow&W);
        d.axi_rvalid=ar && (allow&R);
        d.axi_rlast=(!lower)!=wrong_last;
        d.axi_bvalid=aw && w && (allow&B);
        if (d.axi_rvalid) for (int i=0; i<8; ++i) d.axi_rdata[i]=bank[addr+4*i];
        d.eval();
        bool accepted=(d.host_read || d.host_write || d.host_stop) && !d.host_waitrequest;
        const bool revoke=d.host_stop || d.reset || d.axi_reset || !d.memory_ready;
        const bool running=d.running;
        if (revoke) check(!d.guest_ce,"guest enabled during revocation");
        if (d.guest_ce) {
            check(d.running && !d.memory_fault && !d.fault && !d.unmapped,"guest fault");
            ++guest_cycles;
        }
        check(!d.drained || (!ar && !aw && !w && !d.running),"early drain");
        check(!(d.axi_arvalid && (d.axi_awvalid || d.axi_wvalid)),"concurrent AXI owners");
        if (d.axi_arready && d.axi_arvalid) {
            check(!ar && !aw && !w && !(d.axi_araddr&31),"invalid AR");
            ar=true;
            addr=d.axi_araddr;
            lower=gx(addr);
            check(d.axi_arlen==unsigned(lower) && !(lower && (addr&32)),
                  "invalid read length or GX pair alignment");
            ++reads;
            if (d.running && addr>=0x20000000) ++card_reads;
        }
        if (d.axi_awready && d.axi_awvalid) {
            check(!ar && !aw && !(d.axi_awaddr&31) && !d.axi_awlen,"invalid AW");
            aw=true;
            addr=d.axi_awaddr;
        }
        if (d.axi_wready && d.axi_wvalid) {
            check(!ar && !w && d.axi_wlast && d.axi_wstrb,"invalid W");
            w=true;
            strobes=d.axi_wstrb;
            for (int i=0; i<8; ++i) payload[i]=d.axi_wdata[i];
        }
        if (d.axi_rvalid && d.axi_rready) {
            if (d.axi_rlast) ar=false;
            else if (lower) addr+=32;
            lower=false;
        }
        if (d.axi_bvalid && d.axi_bready) {
            if (!d.axi_bresp) for (unsigned i=0; i<32; ++i) if ((strobes>>i)&1) {
                unsigned lane=i/4, mask=255u<<((i%4)*8);
                auto& dest=bank[addr+4*lane];
                dest=(dest&~mask) | (payload[lane]&mask);
            }
            w=aw=false;
            ++writes;
        }
        d.clk=1;
        d.eval();
        if (running && revoke)
            check(!d.running && d.pc==Image::start,"stale PC after revocation");
        if (!running && d.running)
            check(d.pc==Image::start,"processors missed the registered reset");
        if (d.host_stop && accepted)
            check(!d.running && d.drained && d.pc==Image::start,"early STOP reply");
        check(bool(d.host_readdatavalid)==(accepted && d.host_read),"stale host read reply");
        return accepted;
    }

    void request(uint32_t a, bool wr, uint32_t value=0, unsigned mask=15) {
        d.host_address=a; d.host_writedata=value; d.host_byteenable=mask;
        d.host_stop=wr && a==8 && value==stop && mask==15;
        d.host_write=wr && !d.host_stop; d.host_read=!wr;
    }
    uint32_t finish(bool error=false) {
        for (int i=0; i<256; ++i) {
            if (!step(rng()&all)) continue;
            check(bool(d.host_error)==error,"host response at "+std::to_string(d.host_address));
            d.host_read=d.host_write=d.host_stop=0;
            return d.host_readdata;
        }
        throw std::runtime_error("host stalled");
    }
    uint32_t read(uint32_t a, bool error=false) {
        request(a,false); return finish(error);
    }
    void write(uint32_t a, uint32_t value, unsigned mask=15, bool error=false) {
        request(a,true,value,mask); finish(error);
    }

    void edges() {
        check(read(0)==0x4e445331 && !(read(4)&1),"ID or calibration");
        check(read(8)==0x00010000,"loader version before calibration");
        write(8,load,15,true);
        d.memory_ready=1;
        write(8,run,15,true);
        write(12,511,15,true);
        write(12,0x20000001,15,true);
        write(12,515);
        write(16,1); // 512-byte save
        write(8,load);
        write(8,run,15,true);
        check(!d.running && !d.loaded,"premature release");
        write(save+508,0x1234abcd);
        write(save+508,0x5687ef09,5);
        check(read(save+508)==0x1287ab09,"masked save");
        write(flash+0x3fffc,0x01020304);
        check(read(flash+0x3fffc)==0x01020304,"profile end");
        unsigned before=reads+writes;
        for (unsigned a : {mem+1,mem+0x418000,mem+0x42fffc,mem+0x435000,
                           save+512,flash+0x40000,card+516,0x80000000u})
            check(read(a,true)==0xffffffff,"unauthorized read");
        // Both GX banks are private, including the last word of each.
        for (unsigned offset : {0xa00000u,0xa7fffcu,0xa80000u,0xaffffcu}) {
            write(8,load);
            check(read(mem+offset,true)==0xffffffff,"host read a GX bank");
            write(mem+offset,0x12345678,15,true);
        }
        write(8,load);
        write(card+4,0,15,true);
        check(read(20)==0 && !d.loaded && reads+writes==before,"blocked address reached AXI");
        write(8,load);
        write(card,0x12345678,5);
        check(read(20)==0,"partial word advanced card");
        check(read(8)==0x00010000,"loader version during LOAD");
        write(card,0xdeadbeef,10);
        check(read(20)==4 && read(card)==0xde34be78,"card lane tracking");
        for (unsigned i=4; i<512; i+=4) write(card+i,i);
        write(card+512,0xab3412,7);
        check(read(20)==515 && read(card+512)==0xffab3412,"masked card tail");
        write(8,run,15,true);
        check(!d.running && !d.loaded,"missing bootstrap ignored");
        write(card+512,0xff000000,8,true);

        // A host reset or calibration loss cannot cancel a split AXI write.
        for (unsigned first : {unsigned(AW),unsigned(W)}) {
            write(8,load);
            request(mem+0x80,true,0xac000000|first);
            check(!step() && !step(first),"early host write");
            check(aw==(first==AW) && w==(first==W),"missing split");
            d.host_write=0;
            d.reset=first==AW;
            d.memory_ready=first!=W;
            step(0);
            d.reset=0;
            d.memory_ready=1;
            request(mem+0x80,false);
            check(!step(AW|W) && !step(0) && !d.drained,"host command escaped drain");
            check(finish()==(0xac000000|first) && !d.loaded,"split store lost or replayed");
        }
        request(mem+0x80,false);
        check(!step() && !step(AR) && ar,"missing host read");
        d.host_read=0;
        step(0);
        check(read(save+508)==0x1287ab09,"abandoned host read leaked");

        write(8,load);
        d.axi_bresp=2;
        write(card,0x55,15,true);
        d.axi_bresp=0;
        check(d.memory_fault && !d.loaded && read(20)==0,"failed B counted");
        write(8,run,15,true);
        write(8,load);
        d.axi_rresp=3;
        read(mem+0x80,true);
        d.axi_rresp=0;
        check(d.memory_fault && !d.loaded,"failed R ignored");
        write(8,load);
        request(mem+4,false);
        check(!step() && !step() && ar,"missing read command");
        check(!step(all,true) && ar,"malformed R accepted");
        finish(true);
        check(d.memory_fault && d.drained,"malformed R failed to drain");
        // Only a joint controller reset cancels a split host write.
        // Neither the missing beat nor an old response may reappear.
        for (unsigned first : {unsigned(AW),unsigned(W)}) {
            write(8,load);
            request(mem+0x80,true,0xbad00000|first);
            check(!step() && !step(first),"early host response before AXI reset");
            check(aw==(first==AW) && w==(first==W),"split before AXI reset");
            d.axi_reset=1;
            check(!step() && !d.axi_awvalid && !d.axi_wvalid && !d.axi_bready,
                  "AXI transfer on controller reset");
            aw=w=false; // the controller also dropped its partial write
            d.host_write=0;
            d.axi_reset=0;
            step();
            check(!aw && !w && d.drained && !d.memory_fault && !d.loaded,
                  "stale split survived controller reset");
            write(12,515);
            write(16,1);
            write(8,load);
            write(mem+0x80,0xfed00000|first);
            check(read(mem+0x80)==(0xfed00000|first),"first store after AXI reset");
        }
        check(guest_cycles==0,"guest ran during staging");
    }

    void tails() {
        constexpr unsigned at=0x21c; // final word of a 32-byte AXI beat
        constexpr uint32_t data=0x78563412;
        auto prefix=[&] {
            write(8,load);
            for (unsigned i=0; i<at; i+=4) write(card+i,i);
        };
        for (unsigned n=1; n<=3; ++n) {
            const unsigned lanes=(1u<<n)-1;
            const uint32_t padding=0xffffffffu<<(8*n), padded=data|padding;
            write(12,at+n);
            prefix();
            for (unsigned a : {0x3ff900,0x3ffa00,0x3ffe24,0x3ffe34}) write(mem+a,0);
            request(card+at,true,padded);
            check(!step() && !step(W) && w && !step(AW) && aw && !step(0) && !d.loaded,
                  "padded word completed before B");
            finish();
            check(strobes==(lanes<<28) && d.loaded && read(20)==at+n &&
                  read(card+at)==padded,"padded card tail");
            write(card+at+4,0xffffffff,15,true);
            check(!(read(4)&32) && read(20)==0,"accepted extra padded word");
            // Widen the read window to see the untouched zero bytes.
            write(12,at+4);
            check(read(card+at)==(data&~padding),"padding reached backing storage");
            write(12,at+n);

            for (unsigned mask=1; mask<=lanes; ++mask) {
                prefix();
                write(card+at,data,mask);
                check(strobes==(mask<<28) && read(20)==(mask==lanes ? at+n : at),
                      "partial tail advanced incorrectly");
                if (mask!=lanes) write(card+at,data,lanes^mask);
                check(read(20)==at+n && read(card+at)==padded,"split card tail");
            }
            auto invalid=[&](uint32_t value, unsigned mask) {
                prefix();
                unsigned before=writes;
                write(card+at,value,mask,true);
                check(writes==before && read(20)==0 && !(read(4)&32),
                      "bad tail reached AXI or retained staging");
            };
            for (unsigned bit=8*n; bit<32; ++bit) invalid(padded^(1u<<bit),15);
            for (unsigned mask=0; mask<15; ++mask)
                if (!mask || (mask&~lanes)) invalid(padded,mask);

            // A changed host mask is still a withdrawal even when it
            // would produce the same AXI strobes as the original word.
            prefix();
            request(card+at,true,padded);
            check(!step() && !step(AW) && aw,"missing padded AW");
            d.host_byteenable=lanes;
            check(!step(W) && !step(B) && d.drained,"changed tail mask acknowledged");
            finish(true);
            check(!(read(4)&32) && read(20)==0,"changed tail mask retained staging");
        }
    }

    void upload(const Image& image) {
        write(12,image.rom.size());
        write(16,0);
        write(8,load);
        check(!d.running && !d.memory_fault && !d.loaded,"load initialization");
        // Fresh model bytes are zero. Include the synthetic ARM7 IRQ vector
        // and postpone the last entry word to exercise launch fencing.
        for (unsigned a=0; a<image.ram.size(); a+=4) {
            uint32_t x=word(image.ram,a);
            if (a!=0x3ffe34 && (x || a==0x10000 || a==0x10004)) write(mem+a,x);
        }
        for (unsigned a=0; a<image.rom.size(); a+=4) {
            unsigned mask=0;
            uint32_t x=0;
            for (unsigned i=0; i<4 && a+i<image.rom.size(); ++i) {
                x|=uint32_t(image.rom[a+i])<<(8*i);
                mask|=1u<<i;
            }
            write(card+a,x,mask);
        }
        check(read(20)==image.rom.size() && !d.loaded,"missing ARM7 word not detected");
        write(8,run,15,true);
        write(mem+0x3ffe34,word(image.ram,0x3ffe34));
        check(d.loaded && (read(4)&8),"upload incomplete");
        check(read(card+0x10000)==0x91ed0000 && read(mem+0x430018)==0xe12fff1a,"payload readback");
        write(8,run,7,true);
        check(!d.running,"partial launch");
        write(8,run);
        check(d.running && !d.loaded,"launch rejected");
    }

    void card_ids() {
        // ARM9 requests a single ID word, polls DRQ, and stores the result
        // in main RAM. ARM7 stays in a self-branch.
        constexpr uint32_t program[] = {
            0xe3a00301,                         // mov r0,#0x04000000
            0xe3a01902, 0xe58011a0,             // AUX = 0x8000
            0xe3a01090, 0xe58011a8,             // CMD = 0x90
            0xe3a014a7, 0xe58011a4,             // CTRL = 0xa7000000
            0xe59011a4, 0xe3110502, 0x0afffffc, // wait for CTRL bit 23
            0xe2800601, 0xe5901010,             // load DATA at 0x04100010
            0xe3a00402, 0xe5801000, 0xeafffffe  // store at 0x02000000 and loop
        };
        write(12,512);
        for (unsigned code : {0x3f,0xfe,0x07}) {
            write(8,load);
            if (code != 7) write(mem+0x3ff800,code<<8,2);
            write(mem+0x3ff800,0x00c2,13); // other lanes must preserve size
            for (unsigned i=0; i<512; i+=4) write(card+i,0);
            unsigned at=mem+0x3ff900;
            for (auto word : program) { write(at,word); at+=4; }
            write(mem+0x3ffa00,0xeafffffe);
            write(mem+0x3ffe24,0x027ff900);
            write(mem+0x3ffe34,0x027ffa00);
            write(8,run);
            write(mem+0x3ff800,0x7fc2,15,true); // rejected while running
            const auto before=writes;
            for (int n=0; n<30000 && writes==before; ++n) step(rng()&all);
            check(writes==before+1 && uint32_t(d.pc)==0x027ff938,"chip ID guest timed out");
            write(8,stop);
            check(read(mem)==((code<<8)|0xc2),"wrong staged chip ID");
        }
    }

    void gx_stop(bool malformed) {
        // ARM9 submits one opaque triangle covering row zero, then spins.
        // The first read of the new front list follows the VBlank swap.
        constexpr uint32_t program[] = {
            0xe3a00301,                         // mov r0,#0x04000000
            0xe3a0100f, 0xe5801304,             // POWCNT1 = 15
            0xe3a0181f, 0xe38110c0, 0xe58014a4, // POLYGON_ATTR = 0x001f00c0
            0xe3a01000, 0xe5801500,             // begin triangles
            0xe3a02201, 0xe5802494,             // VTX_XY (0,1)
            0xe3a02a01, 0xe5802494,             // VTX_XY (1,0)
            0xe5801494, 0xe5801504,             // VTX_XY (0,0), end
            0xe5801540, 0xeafffffe              // swap, b .
        };
        write(12,512);
        write(16,0);
        write(8,load);
        for (unsigned i=0; i<512; i+=4) write(card+i,0);
        unsigned at=mem+0x3ff900;
        for (auto op : program) { write(at,op); at+=4; }
        write(mem+0x3ffa00,0xeafffffe);
        write(mem+0x3ffe24,0x027ff900);
        write(mem+0x3ffe34,0x027ffa00);
        write(8,run);
        const auto before=writes;
        for (unsigned i=0; i<2*2130*263 && !lower; ++i) step();
        // Reset selects bank zero for display. The first list is built
        // in bank one, at beat index 1 << 14.
        check(ar && lower && addr==0x00a80000 && writes==before+2,"missing upper-bank GX pair after swap");
        const auto first=addr;
        step(R);
        check(ar && !lower && addr==first+32 && d.running && !d.memory_fault,
              "GX lower beat ended burst or faulted");
        const auto enabled=guest_cycles;
        request(8,true,stop);
        for (int i=0; i<8; ++i)
            check(!step(all&~R) && !d.running && !d.drained && !d.memory_fault &&
                  !d.axi_arvalid && !d.axi_awvalid && !d.axi_wvalid,
                  "STOP did not wait for GX upper beat");
        if (malformed) {
            // Even while the guest is held reset, a missing RLAST on
            // the upper beat must be reported and drained to a real last.
            check(!step(R,true) && ar && d.memory_fault && !d.drained,"lost late GX error");
            check(!step(0) && !d.drained,"STOP acknowledged unterminated GX burst");
        }
        check(!step(R) && !ar && d.drained,"GX final beat did not drain before STOP");
        finish(malformed);
        check(d.pc==Image::start && !d.running && !d.pixel_valid && !d.sample_valid &&
              bool(d.memory_fault)==malformed && bool(read(4)&4)==malformed &&
              read(mem+0x3ff900)==program[0] && guest_cycles==enabled && writes==before+2,
              "late GX response escaped STOP or corrupted readback");
    }

    void spi_guest(unsigned kind, unsigned op, std::initializer_list<uint32_t> payload) {
        // ARM9 streams AUXSPI words until the zero terminator, then spins
        // at 027ff928. ARM7 stays in a self-branch.
        constexpr uint32_t program[] = {
            0xe3a00301, 0xe28f1020, // mov r0,#0x04000000; adr r1,commands
            0xe4912004, 0xe3520000, 0x0a000004, // next: ldr r2,[r1],#4; cmp r2,#0; beq done
            0xe58021a0,             // str r2,[r0,#0x1a0]
            0xe59021a0, 0xe3120080, // wait: ldr r2,[r0,#0x1a0]; tst r2,#128
            0x1afffffc, 0xeafffff7, // bne wait; b next
            0xeafffffe              // done: b .
        };
        write(12,512);
        write(16,kind);
        write(8,load);
        for (unsigned i=0; i<512; i+=4) write(card+i,0);
        for (unsigned i=0; i<256; i+=4) write(save+i,op==0xdb ? 0 : ~0u);
        unsigned at=mem+0x3ff900;
        auto emit=[&](uint32_t word) { write(at,word); at+=4; };
        for (auto word : program) emit(word);
        emit(0x6a000); // WREN followed by the command and address zero
        emit((op<<16)|0xa040);
        if (kind>=3) emit(0xa040);
        emit(0xa040);
        emit(payload.size() ? 0xa040 : 0xa000);
        for (auto word : payload) emit(word);
        emit(0);
        write(mem+0x3ffa00,0xeafffffe);
        write(mem+0x3ffe24,0x027ff900);
        write(mem+0x3ffe34,0x027ffa00);
        write(8,run);
    }

    void page_stop(unsigned kind) {
        for (bool held : {true,false}) {
            // Held CS leaves two payload bytes in the open page. The next
            // launch releases just one byte and must not flush the old tail.
            if (held) spi_guest(kind,2,{0x11a040,0x22a040});
            else spi_guest(kind,2,{0x33a000});
            auto before=writes;
            for (int n=0; n<30000 && uint32_t(d.pc)!=0x027ff928; ++n) step(rng()&all);
            check(uint32_t(d.pc)==0x027ff928,"SPI guest timed out");
            for (int n=0; n<60; ++n) step(); // still well inside the WIP timer
            write(8,stop);
            check(d.drained && !d.memory_fault && writes==before+!held,"premature or missing page write");
            check(read(save)==(held ? ~0u : 0xffffff33u),"uncommitted page data leaked into save");
        }

        // Interrupt a released page after AW of the second store.
        spi_guest(kind,2,{0x11a040,0x22a040,0x33a000});
        auto before=writes;
        for (int n=0; n<30000 && writes==before; ++n) step();
        for (int n=0; n<100 && !aw; ++n) step(AR|R|AW);
        check(aw && !w && addr==0x800000 && writes==before+1,"missing interrupted page store");
        request(8,true,stop);
        check(!step(0) && !step(W) && !d.drained,"early page STOP");
        finish(true);
        check(d.memory_fault && d.drained && (read(4)&4),"incomplete page not reported");
        check(read(save)==0xffff2211,"interrupted page failed to drain exactly one byte");
    }

    void flash_stop(bool interrupt, bool lose_calibration=false) {
        spi_guest(3,0xdb,{});
        unsigned target=writes+(interrupt ? 64 : 256);
        for (int n=0; n<30000 && writes<target; ++n) step(rng()&all);
        check(writes==target,"flash guest timeout");
        if (interrupt) {
            for (int n=0; n<100 && !aw; ++n) step(AR|R|AW);
            check(aw && !w && addr==0x800040,"missing interrupted erase store");
            request(8,true,stop);
            d.memory_ready=!lose_calibration;
            check(!step(0),"early flash STOP on address");
            d.memory_ready=1;
            check(!step(W) && !step(0) && !d.drained,"early flash STOP");
            finish(true);
            d.memory_ready=0;
            step();
            d.memory_ready=1;
            check(d.memory_fault && d.drained && (read(4)&4),"incomplete erase not reported");
            check(read(save+60)==0xffffffff && read(save+64)==0xff && read(save+68)==0,
                  "interrupted erase failed to drain exactly one byte");
        } else {
            for (int n=0; n<20; ++n) step(); // let the guest take the last byte reply
            write(8,stop);
            check(!d.memory_fault && d.drained,"completed erase reported a fault");
            for (unsigned i=0; i<256; i+=4) check(read(save+i)==0xffffffff,"incomplete page");
        }
    }

    void power_off() {
        // ARM7 sends PM0=0x4d at the slowest SPI rate. ARM9 waits for
        // that byte to start, then stores 0x5a to main RAM while W stalls.
        constexpr uint32_t main[] = {
            0xe3a00402, 0xe3a0105a, 0xe3a02060, // mov r0,#0x02000000; mov r1,#90; mov r2,#96
            0xe2522001, 0x1afffffd,             // wait: subs r2,r2,#1; bne wait
            0xe5801080, 0xeafffffe              // str r1,[r0,#128]; b .
        };
        constexpr uint32_t sub[] = {
            0xe3a00301, 0xe3a01b22, 0xe58011c0, // mov r0,#0x04000000; send index 0 with CS held
            0xe59021c0, 0xe3120080, 0x1afffffc, // poll SPICNT busy
            0xe59f1004, 0xe58011c0, 0xeafffffe, // ldr r1,cmd; str r1,[r0,#0x1c0]; b .
            0x004d8003
        };
        write(12,512);
        write(16,0);
        write(8,load);
        for (unsigned i=0;i<512;i+=4) write(card+i,0);
        unsigned at=mem+0x3ff900;
        for (auto op : main) { write(at,op); at+=4; }
        at=mem+0x3ffa00;
        for (auto op : sub) { write(at,op); at+=4; }
        write(mem+0x3ffe24,0x027ff900);
        write(mem+0x3ffe34,0x027ffa00);
        write(8,run);
        const unsigned before=writes;
        for (unsigned i=0;i<3000 && !aw;++i) step(AR|R|AW);
        check(aw && !w && addr==0x80,"missing split write before PM shutdown");
        bool visible=false;
        for (unsigned i=0;i<2500;++i) {
            step(0);
            visible |= d.pixel_valid;
        }
        check(visible,"guest stopped before split write");
        const auto pc=d.pc;
        for (unsigned i=0;i<3000;++i) {
            step(0);
            check(d.running && !d.drained && d.pc==pc && !d.pixel_valid && !d.sample_valid,
                  "PM shutdown released host ownership or advanced guest");
        }
        request(8,true,stop);
        check(!step(0) && !step(W) && !step(0) && !d.drained,"early STOP after PM shutdown");
        finish();
        check(!d.running && d.drained && !d.memory_fault && writes==before+1 &&
              read(mem+0x80)==0x5a,"lost or repeated write across PM shutdown");
        std::cout << "PASS ARM7 PM shutdown during ARM9 split write, STOP and readback\n";
    }

    void probe(const std::string& path) {
        Image image(read_file(path,Image::max_size));
        store(image.ram,0x430018,word(image.ram,0x400004));
        upload(image);
        // Reset a live machine while the first instruction line is pending.
        // Host readback cannot issue AR until the stale guest response drains.
        for (int n=0; !ar && n<100; ++n) step(AR);
        check(ar && addr==0x3ff900,"no initial instruction line");
        d.reset=1;
        step(0);
        d.reset=0;
        request(card+0x10000,false);
        check(!step(AR) && !d.drained,"guest reset exposed readback too early");
        check(finish()==0x91ed0000 && !d.running,"stale instruction response");
        // Lose calibration, reset both ends, or fail a read after the
        // processors have left their reset vectors. No further guest
        // enable may escape. Only the joint reset may drop a pending AR.
        for (int mode=0; mode<3; ++mode) {
            upload(image);
            for (int i=0; i<2000 && !(ar && d.pc!=Image::start); ++i) step();
            check(ar && d.pc!=Image::start,"no live instruction to interrupt");
            unsigned before=guest_cycles;
            if (mode==0) {
                d.memory_ready=0;
                step(0);
                d.memory_ready=1;
                check(!d.drained && ar,"calibration loss abandoned pending read");
                step(R);
            } else if (mode==1) {
                d.axi_reset=1;
                step(0);
                ar=false; // controller also reset
                d.axi_reset=0;
                step();
            } else {
                d.axi_rresp=2;
                step(R);
                d.axi_rresp=0;
                before=guest_cycles; // the error takes effect after the response edge
                step();
                step();
            }
            check(guest_cycles==before && !d.running && d.drained && d.pc==Image::start &&
                  bool(d.memory_fault)==(mode!=1),"reset or read failure lost CPU/port ownership");
        }
        // A failed B must reach the host both on the STOP edge and later
        // during the drain of a split AW/W. Also check a successful split.
        for (int mode=0; mode<3; ++mode) {
            upload(image);
            for (unsigned n=0; !aw && n<10000; ++n) step(AR|R|AW);
            check(aw && !w,"guest never wrote");
            unsigned before=writes;
            if (mode==2) step(W);
            d.axi_bresp=mode ? 2 : 0;
            request(8,true,stop);
            if (mode==2) check(!step(B) && !aw,"B missing on STOP");
            else check(!step(0) && !step(W) && !step(0) && !d.drained,"STOP acked before B");
            finish(mode!=0);
            d.axi_bresp=0;
            check(writes==before+1 && !d.running && d.drained,"STOP failed to drain");
            check(bool(read(4)&4)==(mode!=0),"STOP lost B response status");
            write(8,run,15,true);
        }
        upload(image);
        write(mem+0x10000,0xdeadbeef,15,true);
        read(card,true);
        check((read(4)&3)==3,"host probe stopped guest");
        unsigned start=guest_cycles;
        constexpr unsigned frame=2*2130*263;
        for (unsigned n=0; guest_cycles-start<frame && n<2*frame; ++n) step(rng()&all);
        check(guest_cycles-start==frame && d.running && card_reads>=16,"guest timeout");
        write(8,stop);
        check(d.drained && !d.running && !d.memory_fault,"final stop");
        uint32_t arm9=read(mem+0x10000), arm7=read(mem+0x10004);
        check(arm9==0x39534150 && arm7==0x37534150,"guest signatures");
        std::cout << "PASS host upload, padded card tails, bounds, split/reset drain, explicit launch, Probe ARM9=0x"
                  << std::hex << arm9 << " ARM7=0x" << arm7 << std::dec
                  << ", AXI reads=" << reads << " writes=" << writes << "\n";
    }
};

int main(int argc, char** argv) try {
    check(argc==2,"usage: Vnds_loader probe.nds");
    auto test=std::make_unique<Test>();
    test->edges();
    test->tails();
    test->page_stop(0);
    test->page_stop(3);
    test->flash_stop(true,true);
    test->flash_stop(true);
    test->flash_stop(false);
    test->power_off();
    test->probe(argv[1]);
    test->card_ids();
    test->gx_stop(false);
    test->gx_stop(true);
    std::cout << "PASS STOP between GX read beats, normal and malformed final drain\n";
} catch (const std::exception& e) {
    std::cerr << "FAIL " << e.what() << "\n";
    return 1;
}
