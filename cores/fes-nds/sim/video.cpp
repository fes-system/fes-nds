// SPDX-License-Identifier: GPL-3.0-or-later
// Drive the physical VRAM through the ARM ports. Never inspect a DUT memory.
#include "Vnds_video.h"
#include "gx_store.h"
#include <cstdint>
#include <iostream>
#include <random>
#include <stdexcept>
#include <string>
#include <utility>
#include <vector>

constexpr uint32_t io = 0x04000000, banks = io + 0x240, power = io + 0x304,
    pal = 0x05000000, bg = 0x06000000, ob = 0x06400000, lcdc = 0x06800000,
    oam = 0x07000000;
constexpr uint32_t red = 31, green = 31 << 5, blue = 31 << 10;
constexpr unsigned offsets[] = {0,0x20000,0x40000,0x60000,0x80000,
                               0x90000,0x94000,0x98000,0xa0000,0xa4000};
static void check(bool ok, const char* message) {
    if (!ok) throw std::runtime_error(message);
}
struct Video {
    Vnds_video dut;
    GXStore gx;
    unsigned clock = 0;
    unsigned gx_reads = 0;
    unsigned next_store = 0; // nonzero while checking one contiguous GX list
    void step(bool enable = true) {
        // The free master edge samples GX hold for the upcoming enable.
        // After a manual line jump it must see the new counters too.
        if (enable && (dut.ce || dut.line!=clock/2130 || dut.line_cycle!=clock%2130))
            step(false);
        for (unsigned wait=0; enable && dut.gx_hold; ++wait) {
            // A jump can leave most of a 192-row scan to discard.
            if (wait==4*1024*1024)
                throw std::runtime_error("GX hold at video clock "+std::to_string(clock));
            step(false);
        }
        dut.ce = enable;
        dut.line_cycle = clock % 2130;
        dut.line = clock / 2130;
        dut.raster_line = dut.line_cycle < 2124 ? dut.line : (dut.line + 1) % 263;
        dut.clk = 0;
        dut.eval();
        gx.drive(dut);
        if (dut.gx_ready && !dut.gx_write) ++gx_reads;
        if (next_store && dut.gx_ready && dut.gx_write) {
            check(dut.gx_addr == next_store, "GX list bank or beat order");
            ++next_store;
        }
        dut.clk = 1;
        dut.eval();
        if (enable) clock = (clock+1) % (2130*263);
    }
    void blank(unsigned first=261) {
        while (clock%2130) step();
        // Even when reusing the front list, restart its row scan at
        // the VBlank boundary before jumping to the pre-render lines.
        // Drive a whole dot to preserve the six-phase pixel clock.
        if (clock<192*2130 || clock>first*2130) {
            clock=192*2130-6;
            while (clock<192*2130) step();
        }
        clock=first*2130;
    }
    void reset() {
        dut.reset = 1;
        dut.valid = dut.arm7 = 0;
        dut.addr = dut.addr7 = dut.wdata = dut.wstrb = 0;
        step(false);
        clock = 0;
        dut.reset = 0;
    }
    void write(uint32_t addr, uint32_t value, uint8_t mask = 15, bool arm7 = false) {
        (arm7 ? dut.addr7 : dut.addr) = addr;
        dut.wdata = value;
        dut.wstrb = mask;
        dut.arm7 = arm7;
        dut.valid = 1;
        for (unsigned i = 0; ; ++i) {
            step(false);
            check(dut.hit && i < 2048, "store missed or stalled");
            if (dut.ready) break;
            step();
        }
        step();
        dut.valid = 0;
    }
    void expect(uint32_t addr, uint32_t expected, bool arm7 = false) {
        dut.arm7 = arm7;
        (arm7 ? dut.addr7 : dut.addr) = addr;
        dut.wstrb = 0;
        dut.valid = 1;
        bool memory = addr >= pal;
        if (memory) {
            step(false);
            check(!dut.ready, "memory read accepted without an address cycle");
            step();
        }
        step(false);
        check(dut.hit && dut.ready, "unacknowledged read");
        auto data = arm7 ? dut.rdata7 : dut.rdata;
        if (data != expected)
            throw std::runtime_error("read " + std::to_string(addr) + " got " +
                std::to_string(data) + " expected " + std::to_string(expected));
        step();
        dut.valid = 0;
    }
    template<class Expected>
    void frame(const char* label, Expected expected, unsigned lines = 192) {
        // Prime two GX rows and the first line's sprites and tile maps.
        blank();
        do step(); while (clock);
        unsigned count = 0;
        for (unsigned i = 0; i < 2130*lines; i++) {
            if (i % 43 == 5) {
                step(false);
                step(false);
                check(!dut.pixel_valid, "duplicate dot on stall");
            }
            step();
            if (!dut.pixel_valid) continue;
            unsigned x = count % 256, y = count / 256;
            check(dut.pixel_x == x && dut.pixel_y == y, "pixel coordinates");
            unsigned want = expected(x,y);
            if (dut.top_rgb != want)
                throw std::runtime_error(std::string(label) + " (" + std::to_string(x) + "," +
                    std::to_string(y) + ") got " + std::to_string(dut.top_rgb) +
                    " expected " + std::to_string(want));
            ++count;
        }
        check(count == lines*256, "pixel count");
    }
};

static void memory(Video& v) {
    v.reset();
    v.write(power,0x8203);
    v.write(banks,0x80808080);
    v.write(banks+4,0x00808080);
    v.write(banks+8,0x8080);
    for (unsigned n = 0; n < 9; ++n) {
        v.write(lcdc+offsets[n], 1u << n);
        v.write(lcdc+offsets[n+1]-4, 0x12000000u + n);
    }
    for (unsigned n = 0; n < 9; ++n) {
        v.expect(lcdc+offsets[n], 1u << n);
        v.expect(lcdc+offsets[n+1]-4, 0x12000000u + n);
    }
    // A + B share the first 128 KiB. C and D become the two ARM7 banks.
    v.write(banks,0x8a828181);
    v.expect(bg,3);
    v.expect(lcdc,0);
    v.expect(banks,3,true);
    v.expect(bg,4,true);
    v.expect(bg+0x20000,8,true);
    v.write(bg+0x20000,0xcafef00d,15,true);
    v.write(bg,0xdec0adde);
    v.write(bg,0xf00d,3);
    v.write(bg,0,1);
    v.write(banks,0x80808080);
    v.expect(lcdc,0xdec0f00d);
    v.expect(lcdc+0x20000,0xdec0f00d);
    v.expect(lcdc+0x60000,0xcafef00d);
    v.expect(bg,0,true);
    v.write(banks+4,0x00999181);
    v.expect(bg,16);
    v.expect(bg+0x10000,32);
    v.expect(bg+0x14000,64);
    v.write(banks+8,0x8181);
    v.expect(bg+0x200000,128);
    v.expect(bg+0x208000,256);
    for (auto base : {pal,oam}) {
        for (unsigned i = 0; i < 2048; i+=4) v.write(base+i,0xa5a50000+i);
        for (unsigned i = 0; i < 2048; i+=4) v.expect(base+i,0xa5a50000+i);
        v.write(base,0x12340000,12);
        v.write(base,0x0000abcd,3);
        v.write(base,0,2);
        v.expect(base,0x1234abcd);
    }
}

static void packed_vram(Video& v) {
    v.reset();
    v.write(banks,0x80808080);
    v.write(banks+4,0x00808080);
    v.write(banks+8,0x8080);
    std::mt19937 rng(0x06238a9);
    std::vector<uint32_t> memory(offsets[9]/4);
    for (unsigned i=0; i<memory.size(); ++i) {
        memory[i] = rng();
        v.write(lcdc+4*i,memory[i]);
    }
    // Sample all nine banks independently. Partial byte lanes must
    // leave the corresponding halfword unchanged, including bit 15.
    for (unsigned bank=0; bank<9; ++bank) {
        unsigned start = offsets[bank]/4, words = offsets[bank+1]/4-start;
        for (unsigned n=0; n<2048; ++n) {
            unsigned i = start + rng()%words;
            uint32_t data = rng();
            unsigned strobe = 1+rng()%15;
            v.write(lcdc+4*i,data,strobe);
            uint32_t mask = ((strobe&3)==3 ? 0xffffu : 0u) |
                            ((strobe&12)==12 ? 0xffff0000u : 0u);
            memory[i] = (memory[i]&~mask) | (data&mask);
            if (n%7==0) v.step(false);
            v.expect(lcdc+4*i,memory[i]);
        }
    }
    // Isolate retained data across remaps and writes to adjacent words.
    v.write(banks,0x8a828181);
    v.write(banks+4,0x00999181);
    v.write(banks+8,0x8181);
    v.write(banks,0x80808080);
    v.write(banks+4,0x00808080);
    v.write(banks+8,0x8080);
    for (unsigned i=0; i<memory.size(); ++i) v.expect(lcdc+4*i,memory[i]);
}

static void framebuffer(Video& v) {
    v.reset();
    v.write(power,0x8203);
    v.write(banks,0x00800000);
    v.write(io,0xa0000); // LCDC block C.
    auto sample = [](unsigned x, unsigned y){ return (x + 773*y) & 32767; };
    for (unsigned y = 0; y < 192; ++y)
        for (unsigned x = 0; x < 256; x+=2)
            v.write(lcdc+0x40000+512*y+2*x, sample(x,y) | (sample(x+1,y)<<16) | 0x80008000);
    v.frame("LCDC",sample);
    // Re-map the same physical data to engine B BG2 with a reflected X axis.
    v.write(power,0x0203);
    v.write(banks,0x00840000);
    v.write(io+0x1000,0x10405);
    v.write(io+0x100c,0x4084,3);
    v.write(io+0x1020,0xff00);
    v.write(io+0x1024,0x01000000);
    v.write(io+0x1028,255*256);
    v.frame("B direct affine",[&](unsigned x,unsigned y){return sample(255-x,y);});
    v.write(io+0x100c,0x40c4,3);
    v.write(io+0x104c,0xff,1);
    v.expect(io+0x104c,0); // Write-only
    v.frame("B affine mosaic",[&](unsigned x,unsigned y) {
        return sample(255-(x&~15u),y&~15u);
    },33);
}

static void affine_lines(Video& v, bool mosaic) {
    v.reset();
    v.write(power,0x8203);
    v.write(banks,0x00840081); // A and C, one direct bitmap per engine
    auto color = [](unsigned engine,unsigned x,unsigned y) {
        return (engine<<14) | (y<<7) | (x&127);
    };
    for (unsigned e=0; e<2; ++e) {
        unsigned regs=io+0x1000*e;
        for (unsigned y=0; y<32; ++y) for (unsigned x=0; x<128; x+=2)
            v.write(bg+0x200000*e+256*y+2*x,
                    0x80008000 | color(e,x,y) | (color(e,x+1,y)<<16));
        v.write(regs,0x12c05);
        // Only B's BG3 uses vertical mosaic. PB and PD change inside
        // four-line blocks. BG2 on the same display still steps every row.
        v.write(regs+0x0c,e && mosaic ? 0x20c42084 : 0x20842084);
        if (mosaic) v.write(regs+0x4c,0x30);
        v.write(regs+0x40,128);
        v.write(regs+0x44,192);
        v.write(regs+0x48,0x00080004); // BG2 on left and BG3 on right
        v.write(regs+0x20,0x01800100); // X starts at 2.25, advances by 1.5
        v.write(regs+0x24,0x01000000);
        v.write(regs+0x28,0x240);
        v.write(regs+0x2c,4<<8);
        v.write(regs+0x30,0xff800100); // X starts at 10, advances by -0.5
        v.write(regs+0x34,0x01000000);
        v.write(regs+0x38,10<<8);
        v.write(regs+0x3c,8<<8);
    }
    v.blank();
    do v.step(); while (v.clock);
    unsigned count=0;
    while (v.clock<8*2130) {
        // Rewriting the integer byte preserves the programmed fraction
        // of 0x40 even after the live value has reached 0xc0.
        if (v.clock==2*2130+1700) v.write(io+0x28,17<<8,2);
        else if (v.clock==2*2130+1701) v.write(io+0x1030,0x00800000,12);
        else if (v.clock==3*2130+63*6) v.write(io+0x2c,23<<8);
        else if (v.clock==4*2130+1700) v.write(io+0x1034,0xff000000,12);
        else {
            if (v.clock%2130==1605) { v.step(false); v.step(false); }
            v.step();
        }
        if (!v.dut.pixel_valid) continue;
        unsigned x=count%256, y=count/256;
        check(v.dut.pixel_x==x && v.dut.pixel_y==y,"affine scan coordinates");
        constexpr unsigned ax[] = {2,3,5,17,18,20,21,23};
        constexpr unsigned bx[] = {10,9,9,8,9,9,10,10};
        // The mid-line write on A reaches the next pixel. New PB/PD
        // values on B affect future steps without moving prior rows.
        unsigned ay = y<3 || (y==3 && x<64) ? y+4 : y+20;
        unsigned top = mosaic ? y-y%4 : y;
        unsigned by = top<=5 ? top+8 : 18-top;
        unsigned a = x<128 ? color(0,x+ax[y],ay) : color(0,x+(20-y)/2,y+8);
        unsigned b = x<128 ? color(1,x+2+3*y/2,y+4) : color(1,x+bx[top],by);
        check(v.dut.top_rgb==a,"A affine reference update");
        check(v.dut.bottom_rgb==b,mosaic ? "B affine mosaic step update" : "B affine step update");
        ++count;
    }
    check(count==8*256,"affine scan length");
    v.frame("A affine reload",[&](unsigned x,unsigned y) {
        return x<128 ? color(0,x+17+3*y/2,y+23) : color(0,x+(20-y)/2,y+8);
    },4);
    v.write(power,0x0203);
    v.frame("B affine reload",[&](unsigned x,unsigned y) {
        unsigned top = mosaic ? y-y%4 : y;
        return x<128 ? color(1,x+2+3*y/2,y+4) : color(1,x+10+top/2,8-top);
    },4);
}

static void capture(Video& v) {
    v.reset();
    v.write(power,0x8203);
    v.write(banks,0x8080);
    v.write(io,0x10000);
    v.write(pal,green);
    v.write(io+0x64,0x80310000);
    v.frame("capture backdrop",[](unsigned,unsigned){return green;});
    v.expect(io+0x64,0x00310000);
    for (unsigned i = 0; i < 256*192; i += 2)
        v.expect(lcdc+0x20000+i*2,(green|0x8000)*0x10001);
    v.write(io,0x60000);
    v.write(io+0x64,0xa0000000); // 128x128 from block B into A
    v.write(lcdc+32768,0x12345678);
    v.frame("capture copy",[](unsigned,unsigned){return green;});
    v.expect(lcdc+32764,(green|0x8000)*0x10001);
    v.expect(lcdc+32768,0x12345678);
    v.write(io,0x30000);
    for (unsigned i = 0; i < 8; i+=2) v.write(io+0x68,i + ((i+1)<<16));
    v.frame("main display FIFO",[](unsigned x,unsigned){return x<8 ? x : 0;},1);
}

static void capture_boundary(Video& v, bool armed, bool high_byte) {
    v.reset();
    v.write(power,0x8203);
    v.write(banks,0x80);
    v.write(io,0x10000);
    v.write(pal,green);
    v.write(lcdc,0x12345678);
    v.write(io+0x64,armed ? 0x80300000 : 0x00300000);
    v.blank(262);
    while (v.clock<263*2130-1) v.step();
    // The enabled edge entering line 0 also accepts a register store.
    // A masked high byte must preserve the previous capture enable.
    v.step(false);
    v.write(io+0x64,armed ? 0x00000003 : 0x80000003,high_byte ? 9 : 1);
    v.step(false);
    bool enable=high_byte ? !armed : armed;
    v.expect(io+0x64,enable ? 0x80300003 : 0x00300003);
    while (v.clock<12) v.step();
    v.expect(lcdc,enable ? (green|0x8000)*0x10001 : 0x12345678);
    while (v.clock%2130) v.step();
    v.clock=191*2130;
    while (v.clock<192*2130) v.step();
    v.expect(io+0x64,0x00300003);
}

static void master_brightness(Video& v) {
    v.reset();
    v.write(power,0x8203);
    v.write(io,0x20000);
    v.write(banks,0x80);
    auto ramp=[](unsigned x) {
        return (x&31) | ((3*x&31)<<5) | ((31-(x&31))<<10);
    };
    for (unsigned x=0; x<256; x+=2)
        v.write(lcdc+2*x,ramp(x) | (ramp(x+1)<<16));
    for (unsigned mode : {1u,2u}) for (unsigned factor=0; factor<32; ++factor) {
        v.write(io+0x6c,(mode<<14)|factor);
        v.frame("LCDC master brightness",[&](unsigned x,unsigned) {
            unsigned result=0;
            for (unsigned shift=0; shift<15; shift+=5) {
                unsigned c=2*((ramp(x)>>shift)&31);
                unsigned f=factor<16 ? factor : 16;
                unsigned value=mode==1 ? c+(63-c)*f/16 : c-c*f/16;
                result|=(value/2)<<shift;
            }
            return result;
        },1);
    }
    // Engine B backdrop. Five-bit arithmetic would produce 23 instead of 24.
    v.write(power,0x0203);
    v.write(io+0x1000,0x10000);
    v.write(pal+0x400,2*0x421);
    v.write(io+0x106c,0x400c);
    v.frame("B master brightness",[](unsigned,unsigned){return 24*0x421;},1);
}

// GBATEK, DS Window Glitches. Both vertical comparators see the low
// eight bits even during lines 256..262. Use WININ's effect permission
// to turn a black backdrop white inside each window.
static void window_vertical(Video& v) {
    for (unsigned pattern = 0; pattern < 4; ++pattern) {
        v.reset();
        v.write(power,0x8203);
        for (auto r : {io, io+0x1000}) {
            v.write(r,pattern == 1 ? 0x10000 : 0x16000);
            v.write(r+0x40,0x80000080); // WIN0 on left, WIN1 on right
            v.write(r+0x44,r == io ? 0x070b0109 : 0x0204060b);
            if (pattern == 2) v.write(r+0x44,0x0404fa08);
            if (pattern == 3) v.write(r+0x44,0x0404fa03);
            v.write(r+0x48,0x2020);
            v.write(r+0x50,0xa0);
            v.write(r+0x54,16);
        }
        v.write(pal,0);
        v.write(pal+0x400,0);
        v.blank(248);
        do {
            // The workaround enables both windows after LY 262 has begun.
            if (pattern == 1 && v.clock == 262*2130+128) {
                v.write(io,0x16000);
                v.write(io+0x1000,0x16000);
            }
            if (v.clock%2130 == 2123) v.step(false);
            v.step();
        } while (v.clock);
        unsigned count=0;
        while (v.clock < 12*2130) {
            v.step();
            if (!v.dut.pixel_valid) continue;
            unsigned x=count%256, y=count/256;
            bool a = x<128 ? (pattern == 0 || y>=1) && y<9 : y>=7 && y<11;
            // WIN1 opens and closes during VBlank, then again at LY 2..3.
            bool b = x<128 ? (pattern == 0 || y>=6) && y<11 : y>=2 && y<4;
            if (pattern == 2) a=b=x<128 && y<8; // Y=250 wraps, equal bounds stay empty.
            if (pattern == 3) a=b=false; // Y=3 closes both left edges at LY 259.
            check(v.dut.top_rgb == (a ? 0x7fff : 0), "A vertical window latch");
            check(v.dut.bottom_rgb == (b ? 0x7fff : 0), "B vertical window latch");
            ++count;
        }
        check(count==12*256,"window scan length");
    }
}

// NITRO DISPCNT bit 7. A request during active display is readable
// immediately. Only the transition to white waits three line starts.
static void forced_blank(Video& v) {
    v.reset();
    v.write(power,0x8203);
    v.write(pal,green);
    v.write(pal+0x400,blue);
    v.write(io,0x10000);
    v.write(io+0x1000,0x10000);
    while (v.clock%2130) v.step();
    unsigned count=0;
    while (v.clock<15*2130) {
        switch (v.clock) {
            case 2*2130+384: v.write(io,0x80,1); break;
            case 2*2130+385: v.expect(io,0x10080); break;
            case 3*2130+1535: v.write(io+0x1000,0x80,1); break;
            case 4*2130+432: v.write(io,0x10080); break; // no restart
            case 4*2130+2129:
                for (int i=0; i<10; ++i) v.step(false);
                v.step();
                break;
            case 6*2130+384: v.write(io,0,1); break;
            case 7*2130+12: v.write(io+0x1000,0,1); break;
            case 8*2130+144: v.write(io,0x80,1); break;
            case 9*2130+144: v.write(io,0,1); break; // cancel before onset
            case 10*2130+1800: v.write(io+0x1000,0x80,1); break;
            case 11*2130+2129: v.write(io+0x1000,0,1); break;
            default: v.step();
        }
        if (!v.dut.pixel_valid) continue;
        unsigned x=count%256, y=1+count/256;
        check(v.dut.pixel_x==x && v.dut.pixel_y==y, "forced blank lost sync");
        bool a=y==5 || (y==6 && x<64);
        bool b=y==6 || (y==7 && x<2) || y==11;
        check(v.dut.top_rgb==(a ? 0x7fffu : green), "main forced blank transition");
        check(v.dut.bottom_rgb==(b ? 0x7fffu : blue), "sub forced blank transition");
        ++count;
    }
    check(count==14*256, "forced blank pixel count");
}

// NITRO 5.6.1, Note 2. Compare HBlank and post-close WINxH writes
// over a 5x3 mosaic. Its grid stays screen-relative as the map wraps.
static void window_horizontal(Video& v) {
    v.reset();
    v.write(power,0x8203);
    v.write(banks,0x00840081);
    for (unsigned p : {0,1}) {
        unsigned regs=io+0x1000*p, tiles=bg+0x200000*p;
        for (unsigned i=0; i<=128; i+=2)
            v.write(pal+0x400*p+2*i,i | ((i+1)<<16));
        for (unsigned i=0; i<128; i+=4)
            v.write(tiles+i,0x04030201+i*0x01010101);
        for (unsigned row : {0,31})
            for (unsigned b=0; b<64; b+=4)
                v.write(tiles+2048+64*row+b,b==60 ? 1u<<16 : 0);
        v.write(regs+8,0x1c0);
        v.write(regs+0x10,0x00ff00fc);
        v.write(regs+0x4c,0x24);
        v.write(regs+0x40,0xe900u<<(16*p)); // A uses WIN0, B uses WIN1
        v.write(regs+0x44,7u<<(16*p));
        v.write(regs+0x48,1u<<(8*p));
        v.write(regs,0x10100 | (0x2000u<<p));
    }
    v.blank();
    do v.step(); while (v.clock);
    auto move = [&](unsigned bounds) {
        v.write(io+0x40,bounds);
        v.write(io+0x1040,bounds<<16);
    };
    unsigned count=0;
    while (v.clock < 7*2130) {
        if (v.clock==1620 || v.clock==4*2130+3 || v.clock==5*2130+1620) move(0x0c23);
        if (v.clock==2*2130+1620) move(0xe900);
        if (v.clock==4*2130+1620) move(0); // Equal bounds never open.
        // On row 6, A moves during phase 0 of dot 19. B writes
        // one tick later on the sampling edge for pixel 20.
        if (v.clock==6*2130+19*6) move(0x1c23);
        if (v.clock%2130==1535 || v.clock%2130==2) v.step(false);
        v.step();
        if (!v.dut.pixel_valid) continue;
        unsigned x=count%256, y=count/256;
        bool inside = y==0 || y==3 ? x>=233 : y==1 ? x<35 : y!=5 && x>=12 && x<35;
        unsigned u=(252+x-x%5)%256, w=(255+y-y%3)%256;
        unsigned color=inside ? 1+u%8+8*(w%8)+(u>=248 ? 64 : 0) : 0;
        bool moved=y==6 && x<28;
        check(v.dut.top_rgb==(moved && x>=20 ? 0 : color),"A WIN0 right edge");
        check(v.dut.bottom_rgb==(moved && x>=21 ? 0 : color),"B WIN1 right edge");
        ++count;
    }
    check(count==7*256,"horizontal window scan length");
}

// Enter VBlank lines 204 -> 208, 208 -> 204, then 204 -> 205 normally.
// A opens on the actual line (left) and the sequential line (right).
// B closes its already open right window on the actual line.
static void window_vcount(Video& v) {
    for (unsigned to : {208u,204u,205u}) {
        unsigned from = to == 204 ? 208 : 204;
        uint32_t right = ((from+1)<<24) | (100<<16);
        v.reset();
        v.clock = (from-1)*2130;
        v.write(power,0x8203);
        for (auto r : {io, io+0x1000}) {
            v.write(r,0x16000);
            v.write(r+0x40,0x80000080);
            uint32_t other = r == io ? right : (from<<24) | (to<<16);
            v.write(r+0x44,other | (to<<8) | 100);
            v.write(r+0x48,0x2020);
            v.write(r+0x50,0xa0);
            v.write(r+0x54,16);
        }
        v.write(pal,0);
        v.write(pal+0x400,0);
        while (v.clock < from*2130+2123) v.step();
        v.step(false);
        v.write(io+0x44,right | 0xc964); // Same-edge write misses the sample.
        while (v.clock < from*2130+2129) v.step();
        v.write(io+0x1000,0x10000); // Disable after sampling.
        v.clock = to*2130;
        v.step(false);
        v.write(io+0x1000,0x16000);
        v.write(io+0x1044,0xc964c964); // Don't reopen B on the repeated line.
        while (v.clock < 214*2130) v.step();
        v.frame("A VCOUNT window",[&](unsigned x,unsigned) {
            check(v.dut.bottom_rgb == (x<128 ? 0x7fff : 0),"B VCOUNT window");
            return x<128 || to<=from+1 ? 0x7fff : 0;
        },1);
    }
}

// GBATEK, The OBJ Window. Both DISPCNT enables are required. The
// window sprite for line 2 has already been evaluated before HBlank.
static void obj_window_enable(Video& v) {
    for (unsigned mode=0; mode<4; ++mode) {
        v.reset();
        v.write(power,0x8203);
        v.write(banks,0x84008200); // Engine A OBJ in B, Engine B OBJ in D.
        for (unsigned panel : {0,1}) {
            unsigned r=io+0x1000*panel, entries=oam+0x400*panel;
            v.write(pal+0x400*panel,green);
            v.write(ob+0x200000*panel,0x11111111);
            v.write(entries,0x00080802); // Window at x=8..15, y=2.
            v.write(entries+4,0);
            for (unsigned i=1; i<128; ++i) v.write(entries+8*i,0x200);
            v.write(r,mode==0 ? 0x13000 : 0x1b000);
            v.write(r+0x40,4); // WIN0 keeps the outside region enabled.
            v.write(r+0x44,0x0203);
            v.write(r+0x48,0x20000020); // Brighten only WIN0 and OBJ window.
            v.write(r+0x50,0xa0);
            v.write(r+0x54,16);
        }
        while (v.clock<2130+1700) v.step();
        // Mode 0 swaps bit 12 for bit 15 without ever enabling both.
        // The others clear just OBJ, clear just its window, or keep both.
        unsigned flags=mode==2 ? 0x3000 : mode==3 ? 0xb000 : 0xa000;
        for (auto r : {io, io+0x1000}) {
            v.step(false);
            v.write(r,flags,2);
        }
        unsigned count=0;
        while (v.clock<3*2130) {
            v.step();
            if (!v.dut.pixel_valid) continue;
            bool light=count<4 || (mode==3 && count>=8 && count<16);
            unsigned want=light ? 0x7fff : green;
            check(v.dut.top_rgb==want,"A OBJ window enables");
            check(v.dut.bottom_rgb==want,"B OBJ window enables");
            ++count;
        }
        check(count==256,"OBJ window scan length");
    }
}

static void window_blend(Video& v) {
    v.reset();
    v.write(power,0x820f);
    v.write(io,0x12108);
    v.write(io+0x350,0x000f0000|red); // Translucent 3D rear plane.
    v.write(io+0x354,0x7fff);
    v.write(pal,blue);
    v.write(io+0x40,0x2080);
    v.write(io+0x44,0x0103);
    auto inside=[](unsigned x,unsigned y){return x>=32 && x<128 && y>=1 && y<3;};
    v.write(io+0x48,0x00210001); // WIN0 allows BG0 but disables effects.
    v.write(io+0x50,0x2041); // Backdrop as second target.
    constexpr unsigned purple=15|(15<<10);
    v.frame("3D window alpha",[](unsigned,unsigned){return purple;},4);
    v.write(io+0x48,0x00210000);
    v.frame("3D window hidden",[&](unsigned x,unsigned y){
        return inside(x,y) ? blue : purple;
    },4);
    v.write(io+0x48,0x00210001);
    v.write(io+0x50,0x0081); // No second target. Brightness still obeys WIN0.
    v.write(io+0x54,16);
    v.frame("3D window brighten",[&](unsigned x,unsigned y){
        return inside(x,y) ? red : 0x7fffu;
    },4);
    // NITRO Programming Manual, Table 5-17. Full 3D alpha still
    // selects blending ahead of brightness when target 2 is adjacent.
    v.write(io+0x350,0x001f0000|red);
    v.write(io+0x50,0x2081);
    v.frame("opaque 3D over target 2",[](unsigned,unsigned){return red;},4);
    v.write(io+0x50,0x20c1);
    v.frame("opaque 3D before darken",[](unsigned,unsigned){return red;},4);
    v.write(io+0x50,0x00c1);
    v.frame("opaque 3D without target 2",[&](unsigned x,unsigned y){
        return inside(x,y) ? red : 0u;
    },4);
    v.write(io+0x350,red);
    v.write(io+0x50,0x2081);
    v.frame("transparent 3D cutout",[](unsigned,unsigned){return blue;},4);
    v.write(io+0x350,0x000f0000|red);
    // A translucent sprite displaces BG0 across the window boundary.
    v.write(banks,0x82);
    for (unsigned n=1; n<128; ++n) v.write(oam+n*8,0x200);
    v.write(oam,(124u<<16)|0x0401);
    v.write(oam+4,0);
    v.write(pal+0x200,green<<16);
    for (unsigned n=0; n<8; ++n) v.write(ob+4*n,0x11111111);
    v.write(io+0x48,0x00310011);
    v.write(io+0x50,0x08082100);
    v.write(io,0x13108);
    v.frame("OBJ over 3D window",[&](unsigned x,unsigned y){
        if (x>=124 && x<132 && y>=1) return inside(x,y) ? green : 15u+15*32;
        return purple;
    },4);
    // Move the sprite behind BG0. As an unselected second layer it
    // blocks blending with the backdrop, so brightness can apply again.
    v.write(oam+4,0x0400);
    v.write(io+0x350,0x001f0000|red);
    v.write(io+0x50,0x2081);
    v.frame("opaque 3D over non-target OBJ",[&](unsigned x,unsigned y){
        bool blocked=x>=124 && x<132 && y>=1;
        return blocked && !inside(x,y) ? 0x7fffu : red;
    },4);
}

static void cross_bank_text(Video& v) {
    // BG2 issues the character fetch one bus tick after its map fetch.
    // The map in B alternates tile numbers 16 and 32 in D, exercising
    // both halves of each map word across ordinary and paused ticks.
    v.reset();
    v.write(power,0x8203);
    v.write(banks,0x99008900);
    v.write(io,0x16010400); // screen base 2, character base 6
    v.write(io+12,0x80);
    v.write(pal,red<<16);
    v.write(pal+4,green);
    for (unsigned i=0; i<64; i+=4) {
        v.write(bg+0x20000+i,0x00200010);
        v.write(bg+0x60000+16*64+i,0x01010101);
        v.write(bg+0x60000+32*64+i,0x02020202);
    }
    v.frame("B map to D tiles",[](unsigned x,unsigned){return x&8 ? green : red;},8);
}

static void layers(Video& v) {
    v.reset();
    v.write(power,0x8203);
    v.write(banks,0x8281); // A BG + A OBJ.
    v.write(io,0x10f00);
    v.write(io+8,0x02810180);
    v.write(io+12,0x04830382);
    v.write(pal,red<<16);
    v.write(pal+4,(blue<<16)|green);
    v.write(pal+8,0x7fff);
    for (unsigned n = 1; n <= 4; ++n) {
        for (unsigned i = 0; i < 16; ++i) v.write(bg+n*64+i*4,n*0x01010101);
        for (unsigned i = 0; i < 512; ++i) v.write(bg+n*2048+i*4,n*0x10001);
    }
    // Two windows expose different layers. Outside both, BG3 wins.
    v.write(io+0x40,0x40800040);
    v.write(io+0x44,0x00c000c0);
    v.write(io+0x48,0x00080402);
    v.write(io,0x16f00);
    v.frame("windows",[](unsigned x,unsigned){return x<64 ? green : x<128 ? blue : 0x7fff;},8);
    v.write(io,0x10f00);
    v.write(io+0x50,0x08080241);
    v.frame("alpha",[](unsigned,unsigned){return 15+15*32;},8);
    v.write(io+0x50,0);
    v.write(io+0x6c,0x8010);
    v.frame("master darken",[](unsigned,unsigned){return 0;},8);
    v.write(io+0x6c,0);
    v.write(io,0x10e00);
    v.frame("priority",[](unsigned,unsigned){return green;},8);
    v.write(io,0x10f00);
    v.write(bg+64,0); // Zero is transparent in 8bpp text.
    v.frame("transparency",[](unsigned x,unsigned y){return x%8<4 && y%8==0 ? green : red;},10);
    v.write(bg+64,0x01010101);

    // Non-affine and affine sprites. OBJ wins ties against BG0.
    for (unsigned n = 0; n < 128; ++n) {
        v.write(oam+n*8,0x200);
        v.write(oam+n*8+4,0);
    }
    v.write(pal+0x200,green<<16);
    v.write(pal+0x204,blue);
    for (unsigned n = 0; n < 8; ++n) v.write(ob+n*4,0x22221111);
    v.write(oam,(16u<<16)|1); // y=1, x=16
    v.write(oam+4,0x01000000); // matrix 0 PA
    v.write(oam+8,(28u<<16)|0x0102); // affine, y=2, x=28
    v.write(oam+28,0x01000000); // matrix 0 PD
    v.write(io,0x11f10);
    v.frame("sprites",[](unsigned x, unsigned y){
        if (x>=16 && x<24 && y>=1 && y<9) return x<20 ? green : blue;
        if (x>=28 && x<36 && y>=2 && y<10) return x<32 ? green : blue;
        return red;
    },12);
    v.write(oam,(12u<<16)|0x0401); // semi-transparent OBJ
    v.write(io+0x50,0x08080100);
    v.frame("sprite alpha",[](unsigned x, unsigned y){
        if (x>=12 && x<20 && y>=1) return x<16 ? 15u+15*32 : 15u+15*1024;
        if (x>=28 && x<36 && y>=2) return x<32 ? green : blue;
        return red;
    },6);

    // In 2D mode an odd 8bpp tile number aliases the preceding even
    // slot. In 1D mode a 32-byte boundary can select the second half.
    v.write(io+0x50,0);
    v.write(oam,0x2000);
    v.write(oam+4,1);
    v.write(oam+8,0x200);
    for (unsigned n = 0; n < 24; ++n)
        v.write(ob+n*4,n>=8 && n<16 ? 0x02020202 : 0x01010101);
    v.write(io,0x11f00);
    v.frame("2D OBJ slot alignment",[](unsigned x,unsigned y){
        return x>=8 ? red : y<4 ? green : blue;
    },8);
    v.write(io,0x11f10);
    v.frame("1D OBJ half tile",[](unsigned x,unsigned y){
        return x>=8 ? red : y<4 ? blue : green;
    },8);
    v.write(oam,0); // 4bpp, still using tile 1
    for (unsigned n = 0; n < 16; ++n)
        v.write(ob+n*4,n<8 ? 0x11111111 : 0x22222222);
    v.write(io,0x11f00);
    v.frame("2D OBJ 4bpp odd tile",[](unsigned x,unsigned){
        return x<8 ? blue : red;
    },8);
}

static void mosaic(Video& v) {
    v.reset();
    v.write(power,0x8203);
    v.write(banks,0x84008281); // BG A, OBJ A, OBJ B
    // A repeating 16x16 design spans four text tiles. Start near tile
    // edges so that both tile number and texel depend on the block origin.
    auto pattern = [](unsigned x,unsigned y) { return 1+(x%16+16*(y%16))%255; };
    for (unsigned i=0; i<256; i+=2) v.write(pal+2*i,i | ((i+1)<<16));
    for (unsigned i=0; i<4; i++) {
        for (unsigned y=0; y<8; y++) for (unsigned x=0; x<8; x+=4) {
            uint32_t data = 0;
            for (unsigned n=0; n<4; n++)
                data |= pattern(x+n+8*(i%2),y+8*(i/2)) << (8*n);
            v.write(bg+i*64+y*8+x,data);
        }
        v.write(io+0x10+i*4,5 | (6<<16));
    }
    for (unsigned i=0; i<1024; i+=2)
        v.write(bg+2048+2*i,(i&32) ? 0x30002 : 0x10000);
    v.write(io+8,0x018001c0); // BG0 on, BG1 off for mosaic
    v.write(io+12,0x01c001c0);
    v.write(io+0x4c,0x24,1); // 5x3 BG blocks
    v.write(io+0x4c,0x3200,2); // 3x4 OBJ blocks, preserve BG
    v.write(io+0x4c,0xffff0000,12);
    v.expect(io+0x4c,0);
    v.write(io+0x40,128);
    v.write(io+0x44,192);
    v.write(io+0x48,0x00020001);
    v.write(io,0x12300);
    v.frame("BG0 mosaic and BG1 plain",[&](unsigned x,unsigned y) {
        return x<128 ? pattern(x-x%5+5,y-y%3+6) : pattern(x+5,y+6);
    },18);
    v.write(io+8,0x01c001c0);
    for (unsigned n=1; n<=3; n++) {
        v.write(io,0x10000 | (0x100<<n));
        v.frame("mosaic text",[&](unsigned x,unsigned y) {
            return pattern(x-x%5+5,y-y%3+6);
        },18);
    }
    v.write(io+0x4c,0,1);
    v.frame("1x1 mosaic",[&](unsigned x,unsigned y) { return pattern(x+5,y+6); },10);

    // Independent OBJ grids. Include a flipped sprite, an affine sprite
    // and one with mosaic disabled. A transparent column should cause
    // the whole corresponding mosaic block to show the backdrop.
    auto texel = [](unsigned x,unsigned y) { return x==4 ? 0u : 1+x+8*y; };
    for (unsigned panel=0; panel<2; panel++) {
        unsigned entries = oam+panel*0x400;
        unsigned colors = pal+panel*0x400;
        unsigned tiles = ob+panel*0x200000;
        for (unsigned i=0; i<128; ++i) {
            v.write(entries+i*8,0x200);
            v.write(entries+i*8+4,i==0 || i==3 ? 0x01000000 : 0);
        }
        v.write(entries+0,(5u<<16)|0x3000);
        v.write(entries+8,(28u<<16)|0x10003000);
        v.write(entries+16,(44u<<16)|0x3100);
        v.write(entries+24,(64u<<16)|0x2000);
        v.write(colors,0);
        for (unsigned i=0; i<=64; i+=2)
            v.write(colors+0x200+2*i,i | ((i+1)<<16));
        for (unsigned i=0; i<64; i+=4) {
            uint32_t data = 0;
            for (unsigned n=0; n<4; n++)
                data |= texel(i%8+n,i/8) << (8*n);
            v.write(tiles+i,data);
        }
        v.write(io+panel*0x1000,0x11010);
    }
    v.write(io+0x104c,0x1400,2);
    for (unsigned panel=0; panel<2; panel++) {
        v.write(power,panel ? 0x0203 : 0x8203);
        unsigned w = panel ? 5 : 3, h = panel ? 2 : 4;
        v.frame("OBJ mosaic",[&](unsigned x,unsigned y) {
            if (y>=8) return 0u;
            if (x>=64 && x<72) return texel(x-64,y);
            for (unsigned origin : {5u,28u,44u}) if (x>=origin && x<origin+8) {
                unsigned u = x-x%w < origin ? 0 : x-x%w-origin;
                return texel(origin == 28 ? 7-u : u,y-y%h);
            }
            return 0u;
        },10);
    }
    // A higher-priority OBJ begins inside a block. Also use a mosaic
    // sprite as a window that reveals the scrolled text through its mask.
    v.write(power,0x8203);
    v.write(io,0x19110);
    v.write(io+0x48,0x01100000);
    v.write(oam,(80u<<16)|0x3000);
    v.write(oam+4,0x0400,3);
    v.write(oam+8,(82u<<16)|0x3000);
    v.write(oam+12,2,3);
    v.write(oam+16,(95u<<16)|0x3800);
    v.write(oam+24,0x200);
    for (unsigned i=0; i<16; i++) v.write(ob+64+i*4,0x40404040);
    v.frame("mosaic priority and OBJ window",[&](unsigned x,unsigned y) {
        if (x==80 || x==81) return texel(x-80,y-y%4);
        if (x>=82 && x<90) return 64u;
        if ((x>=95 && x<99) || x==102) return pattern(x+5,y+6);
        return 0u;
    },8);
}

// The same 8x8 image in a 16x16 field, first padded with index zero,
// then centered by a double-size identity transform. The transparent
// margin participates in mosaic on either side of the visible image.
static void affine_obj_mosaic(Video& v) {
    for (unsigned panel : {0,1}) {
        v.reset();
        v.write(power,panel ? 0x0203 : 0x8203);
        v.write(banks,0x84008200); // B and D hold OBJ tiles
        unsigned regs=io+0x1000*panel, entries=oam+0x400*panel, tiles=ob+0x200000*panel;
        unsigned ext=lcdc+offsets[panel ? 8 : 5]+3*512;
        v.write(banks+4+4*panel,0x8000); // F or I, extended OBJ palette 3
        v.write(ext,red<<16);
        v.write(ext+4,green);
        v.write(banks+4+4*panel,panel ? 0x8300 : 0x8500);
        v.write(pal+0x400*panel,blue);
        for (unsigned n=0; n<128; ++n) {
            v.write(entries+n*8,0x200);
            v.write(entries+n*8+4,0);
        }
        v.write(entries,0x40003000); // 16x16, tile 2
        v.write(entries+4,0x01003002); // PA
        v.write(entries+8,(32u<<16)|0x3300);
        v.write(entries+12,0x3000);
        v.write(entries+16,(64u<<16)|0x3b00); // OBJ window
        v.write(entries+20,0x3000);
        v.write(entries+24,(96u<<16)|0x2300); // mosaic off
        v.write(entries+28,0x01003000); // PD
        for (unsigned i=0; i<64; i+=4) {
            unsigned color=i&4 ? 0x02020202 : 0x01010101;
            v.write(tiles+i,color);
            for (unsigned n=0; n<4; ++n) {
                unsigned x=(n%2)*8+i%8, y=(n/2)*8+i/8;
                unsigned pad=y<4 || y>=12 ? 0 : x==4 ? 0x01010101 : x==8 ? 0x02020202 : 0;
                v.write(tiles+64+n*64+i,pad);
            }
        }
        v.write(regs,0x80019010);
        v.write(regs+0x48,0x20100000); // brighten backdrop through OBJ window
        v.write(regs+0x50,0xa0);
        v.write(regs+0x54,16);
        for (unsigned width : {1,8,5,16}) {
            v.write(regs+0x4c,(width-1)<<8);
            v.frame("affine OBJ mosaic",[&](unsigned x,unsigned y) {
                if (y<4 || y>=12 || x>=112 || x%32>=16) return blue;
                unsigned sample=x>=96 ? x : x-x%width;
                if (sample%32<4 || sample%32>=12) return blue;
                if (x>=64 && x<80) return 0x7fffu;
                return sample%32<8 ? red : green;
            },16);
        }
    }
}

// Charge overlapping black objects before a red 8x8 marker. Engine A
// may render through HBlank, engine B must leave HBlank free.
static void obj_budget(Video& v) {
    v.reset();
    v.write(power,0x8203);
    v.write(banks,0x84008200); // B and D hold OBJ tiles
    for (unsigned p : {0,1}) {
        unsigned entries=oam+0x400*p, tiles=ob+0x200000*p;
        v.write(io+0x1000*p,0x11010 | (p<<23));
        v.write(pal+0x400*p,0);
        v.write(pal+0x400*p+0x200,0);
        v.write(pal+0x400*p+0x204,red);
        for (unsigned i=0; i<520; ++i) v.write(tiles+4*i,i<512 ? 0x11111111 : 0x22222222);
        for (unsigned i=0; i<128; ++i) {
            v.write(entries+8*i,0x200);
            v.write(entries+8*i+4,0); // Matrix 0 samples the sprite center.
        }
    }
    constexpr unsigned normal=0xc0400000, affine=normal|0x100, doubled=normal|0x300;
    auto row = [&](unsigned count,unsigned mode,bool full,bool shortened,
                   unsigned extra=0,unsigned edge=0) {
        for (unsigned p : {0,1}) {
            unsigned entries=oam+0x400*p;
            for (unsigned i=0; i<36; ++i) {
                unsigned marker=count+extra;
                v.write(entries+8*i,i<count ? mode : i<marker ? edge :
                        i==marker ? 0x00c00000 : 0x200);
                v.write(entries+8*i+4,i==marker ? 64 : 0);
            }
        }
        v.frame("A OBJ budget",[&](unsigned x,unsigned) {
            unsigned color=x>=192 && x<200 ? red : 0;
            check(v.dut.bottom_rgb==(shortened ? color : 0),"B OBJ budget");
            return full ? color : 0;
        },1);
    };
    // At either boundary each field overlaps just one pixel. Spending
    // DRAW ticks on the other 63 or 127 would miss the red marker.
    for (unsigned edge : {255u,449u}) row(29,0xc0000000|(edge<<16),true,true);
    for (unsigned edge : {255u,385u}) row(14,0xc0000300|(edge<<16),true,true);
    row(23,normal,true,true);
    row(24,normal,true,false);  // 24*64 > 1530
    row(33,normal,true,false);  // 33*64+8 fits with OAM prefetch
    // Spend 33*64+8+2, then issue the last two marker pixels at
    // x=0,1 during the prefetch for the next row.
    v.write(oam+33*8,64u<<16);
    v.write(oam+33*8+4,0);
    v.write(oam+35*8,0);
    v.write(oam+35*8+4,64);
    v.frame("A OBJ final pixels",[](unsigned x,unsigned) {
        return x<2 ? red : 0;
    },1);
    // The phase-1 window needs the final write at x=0 on the same
    // edge. Unlike palette color it cannot wait until phase 5.
    v.write(oam+35*8,0x800);
    v.write(io,0x19010);
    v.write(io+0x48,0x20100000);
    v.write(io+0x50,0xa0);
    v.write(io+0x54,16);
    v.frame("A OBJ final window",[](unsigned x,unsigned) {
        return x<2 ? 0x7fffu : 0;
    },1);
    v.write(io+0x50,0);
    v.write(io+0x54,0);
    v.write(io+0x48,0);
    v.write(io,0x11010);
    row(34,normal,false,false);
    row(12,affine,true,false);  // 12*(10+2*64)
    row(15,affine,true,false);
    row(16,affine,false,false); // 16*138 > 2124
    row(6,doubled,true,false);
    row(8,doubled,false,false); // 8*266 > 2124
    // 11*138 leaves 12 cycles with HBlank free. A missed row or a
    // fully hidden X costs two. X=-60 and X=252 leave four pixels each.
    row(11,affine,true,true,2,normal|80);
    row(11,affine,true,false,6,normal|80);
    row(11,affine,true,true,2,0xc1c00000);
    row(11,affine,true,false,2,0xc1c400ff);
    row(11,affine,true,false,2,0xc0fc0000);
    row(23,normal,true,true,2,0xc1c400ff); // Y=-1, wraps onto this row.
    row(11,affine,true,false,6,0xc1c00000); // X=-64, entirely hidden.

    // A write in HBlank of line 1 must not change the prepared line 2
    // with OH=1. The next evaluation picks up the hidden marker.
    row(22,normal,true,true);
    while (v.clock < 2130+1620) v.step();
    v.write(oam+0x400+8*22,0x200);
    unsigned count=0;
    while (v.clock < 4*2130) {
        v.step();
        if (!v.dut.pixel_valid || v.dut.pixel_y < 2) continue;
        unsigned x=v.dut.pixel_x, color=x>=192 && x<200 ? red : 0;
        check(v.dut.top_rgb==color,"unchanged OH=0 marker");
        check(v.dut.bottom_rgb==(v.dut.pixel_y==2 ? color : 0),"OH=1 HBlank write");
        ++count;
    }
    check(count==512,"OH=1 marker lines");

    // Consecutive draws target x=127. The previous black pixel wins
    // the equal-priority tie even though its RAM write is still pending.
    row(1,normal,true,true);
    for (unsigned p : {0,1}) v.write(oam+0x400*p+8,127u<<16);
    v.frame("A OBJ adjacent edge",[&](unsigned x,unsigned) {
        unsigned color=x>=128 && x<135 ? red : 0;
        check(v.dut.bottom_rgb==color,"B OBJ adjacent edge");
        return color;
    },1);
}

static void strip_count(Video& v) {
    v.reset();
    v.write(power,0x820f);
    v.write(io+0x4a4,0x1f0080); // front faces only
    auto xy = [&](int x, int y) {
        v.write(io+0x494,(uint32_t(y)<<16)|uint16_t(x));
    };
    auto count = [&](unsigned vertices, unsigned polygons) {
        for (int i=0; i<600; ++i) v.step();
        v.expect(io+0x600,0x06000000);
        v.expect(io+0x604,(vertices<<16)|polygons);
    };

    // The first triangle faces away. Its two strip endpoints are still
    // needed for assembly, but the next face must allocate all three.
    v.write(io+0x500,2);
    xy(-4096,4096); xy(4096,4096); xy(-4096,-4096);
    count(0,0);
    xy(-4096,0);
    count(3,1);

    // Reversing the strip culls a whole quad. The next quad adds four
    // vertices, then adjacent visible quads share their common pair.
    v.write(io+0x500,3);
    auto pair = [&](int x) { xy(x,4096); xy(x,-4096); };
    pair(-4096); pair(0); pair(-2048);
    count(7,2);
    pair(2048);
    count(11,3);
    pair(4096);
    count(13,4);
}

static void ram_count_timing(Video& v) {
    for (bool swap : {false,true}) {
        v.reset();
        v.write(power,0x820f);
        v.write(io+0x4a4,0x1f00c0);
        v.write(io+0x500,0);
        v.write(io+0x494,0x1000f000);
        v.write(io+0x494,0xf000f000);
        v.write(io+0x494,0x10001000);
        v.write(io+0x504,0);
        for (unsigned i=0; i<600; ++i) v.step();
        v.expect(io+0x604,0x00030001);
        if (swap) v.write(io+0x540,0);
        v.blank(192);

        // Each read samples before advancing one CE. Pause just before
        // the tenth edge, then check both sides of the transition.
        for (unsigned i=0; i<9; ++i) v.expect(io+0x604,0x00030001);
        for (unsigned i=0; i<16; ++i) v.step(false);
        v.expect(io+0x604,0x00030001);
        v.expect(io+0x604,swap ? 0 : 0x00030001);
    }
}

static void polygon_limits(Video& v, bool strips) {
    v.reset();
    v.write(power,0x820f);
    v.write(io,0x10108);
    v.write(pal,blue);
    v.write(io+0x350,0x1f0000|blue);
    v.write(io+0x354,0x7fff);
    v.write(io+0x4a4,0x1f00c0);
    constexpr unsigned back = 1u<<14; // first list, 8192 triangles per bank
    v.next_store = back;
    auto xy = [&](int x,int y) {
        v.write(io+0x494,(uint32_t(y)<<16)|uint16_t(x));
    };
    // Each group of 64 quads covers a band of 4x3 tiles. The first
    // 2048 triangles are shades of red, all following tiles green.
    const unsigned quads = strips ? 2046 : 1533;
    auto color = [](unsigned band) { return (band<16 ? red : green) | ((band&15)<<10); };
    for (unsigned band=0; band*64<quads; ++band) {
        v.write(io+0x500,strips ? 3 : 1);
        v.write(io+0x480,color(band));
        int top = 4096-128*int(band);
        for (unsigned col=0; col<64 && band*64+col<quads; ++col) {
            int left = 128*int(col)-4096;
            if (!strips || !col) {
                xy(left,top);
                xy(left,top-128);
            }
            xy(left+128,strips ? top : top-128);
            xy(left+128,strips ? top-128 : top);
        }
        v.write(io+0x504,0);
    }

    // Each clipped diamond adds eight vertices and six triangles.
    // With strips the first fan spans indices 4092..4097 and the last
    // starts above 4095. Each occupies a separate 32x24 viewport.
    auto diamond = [&](unsigned n) {
        v.write(io+0x580,0x5f1f4800+n*0x00200020); // y=96..119
        v.write(io+0x500,1);
        v.write(io+0x480,n==0 ? red : n==1 ? green : 0x7fff);
        xy(-6144,0); xy(0,-6144); xy(6144,0); xy(0,6144);
        v.write(io+0x504,0);
    };
    const unsigned fans = strips ? 2 : 1;
    for (unsigned i=0; i<fans; ++i) diamond(i);
    auto counts = [&](unsigned flags) {
        v.expect(io+0x600,0x06000000);
        v.expect(io+0x604,strips ? (4172u<<16)|2048 : (6140u<<16)|1534);
        v.expect(io+0x60,flags);
        check(v.next_store == back+2*(2*quads+6*fans), "partial or missing GX fan");
    };
    for (unsigned i=0; i<16000; ++i) v.step(); // drain even a full FIFO of vertex pairs
    counts(0);
    // The strips share one pair per join, leaving ample vertex space
    // but no polygon slots. Independent quads leave just four vertices
    // free with many polygon slots. Neither may accept part of the fan.
    diamond(fans);
    for (unsigned i=0; i<1200; ++i) v.step();
    counts(0x2000);
    v.write(io+0x60,0x2000,2);
    v.write(io+0x540,0);
    v.frame(strips ? "polygon limit" : "vertex limit",[=](unsigned x,unsigned y) {
        if (y<96) return (y/3)*64+x/4 < quads ? color(y/3) : blue;
        if (y>=120 || x>=32*fans) return blue;
        unsigned u=x%32, t=y-96;
        unsigned dx=u<16 ? 31-2*u : 2*u-31;
        unsigned dy=t<12 ? 23-2*t : 2*t-23;
        return 3*dx+4*dy<144 ? (x<32 ? red : green) : blue;
    },122);
    v.expect(io+0x604,0);
    v.expect(io+0x60,0);
    v.next_store = 0;
}

static void box_test(Video& v) {
    v.reset();
    v.write(power,0x820f);
    v.write(io+0x4a4,0x1f30c0); // Accept far intersections and one-dot faces
    v.write(io+0x500,1);
    v.write(io+0x504,0);
    auto pair = [](int x, int y) { return uint16_t(x) | (uint32_t(y) << 16); };
    auto status = [&] {
        v.dut.addr = io+0x600;
        v.dut.wstrb = 0;
        v.dut.valid = 1;
        v.step(false);
        auto value = v.dut.rdata;
        v.step();
        v.dut.valid = 0;
        return value;
    };
    auto test = [&](int x, int y, int z, int w, int h, int d, bool expected, bool packed) {
        auto port = packed ? io+0x400 : io+0x5c0;
        if (packed) v.write(port,0x70);
        v.write(port,pair(x,y));
        v.write(port,pair(z,w));
        v.write(port,pair(h,d));
        check(status() & 1, "box test did not report busy on issue");
        unsigned polls = 0;
        while (status() & 1) check(++polls < 12000, "box test timeout");
        check(polls >= 100, "test ended before all six faces");
        v.expect(io+0x600,0x06000000u | (expected ? 2 : 0));
        v.expect(io+0x604,0); // tests allocate no polygons
    };
    test(-256,-256,-256,512,512,512,true,false);
    test(5000,0,0,512,512,512,false,true);
    test(4000,-512,-512,512,1024,1024,true,false);
    test(-5000,-5000,-5000,10000,10000,10000,false,true); // encloses the view
    test(-5000,-5000,0,10000,10000,512,true,false); // no original corner inside
    test(-64,-64,4200,128,128,128,false,false);
    v.write(io+0x470,uint32_t(-5000)); // Translate into view
    v.write(io+0x470,0);
    v.write(io+0x470,0);
    test(5000,0,0,512,512,512,true,true);
    test(0,0,0,512,512,512,false,false);
}

// A vertical segment exactly on +W survives clipping and covers the
// requested row in the sorted table. Raster rejects it at X=256. Check
// RAM_COUNT in each caller to catch a miss dropped before admission.
static void right_edge_miss(Video& v,unsigned row,unsigned bottom) {
    v.write(io+0x580,((191-row)<<24)|0x00ff0000|(bottom<<8));
    for (auto xy : {0x10001000u,0xf0001000u,0xf0001000u}) {
        v.write(io+0x48c,xy);
        v.write(io+0x48c,0);
    }
}

static void raster_budget(Video& v) {
    v.reset();
    v.write(power,0x820f);
    v.write(io,0x10108);
    v.write(pal,blue);
    v.write(io+0x354,0x7fff);
    v.write(io+0x4a4,0x1f00c0);
    v.write(io+0x500,0);
    auto vertex = [&](uint32_t xy) {
        v.write(io+0x48c,xy);
        v.write(io+0x48c,0);
    };
    // Alternate narrow wedges at opposite ends of the top scanlines.
    // Each bounding box spans all 256 pixels. The final triangle
    // must reach every gap between them without a deadline miss.
    v.write(io+0x480,red);
    for (unsigned i=0; i<20; ++i) {
        vertex(i%2 ? 0x1000f000 : 0x10001000);
        vertex(0xf000f000);
        vertex(0xf0001000);
    }
    v.write(io+0x480,green);
    vertex(0x1000f000);
    vertex(0x10001000);
    vertex(0xf0001000);
    v.write(io+0x504,0);
    for (int i=0; i<4000; ++i) v.step();
    v.expect(io+0x604,0x003f0015);
    v.expect(io+0x60,0);
    v.write(io+0x540,0);
    while (v.clock%2130) v.step();
    v.clock=191*2130;
    while (v.clock<193*2130) v.step(); // include time for list sorting
    v.frame("scanline budget",[](unsigned x,unsigned y) {
        unsigned edge = x < 128 ? x : 255-x;
        return 3*(2*edge+1)<4*(2*y+1) ? red : green;
    },24);
    v.expect(io+0x60,0);

    // Direct format with texturing disabled. Each span costs one SETUP
    // plus its DRAWs. 6*257 + 108 + 1 + 197 = 1848. Column 196 reaches
    // the pipeline on DRAW 2104. Column 197 is too late.
    for (unsigned width : {197u,198u}) {
        v.reset();
        v.write(power,0x820f);
        v.write(io,0x10108);
        v.write(pal,blue);
        v.write(io+0x354,0x7fff);
        v.write(io+0x4a4,0x1f00c0);
        v.write(io+0x4a8,7u<<26);
        v.write(io+0x500,0);
        for (unsigned i=0; i<8; ++i) {
            v.write(io+0x580,0xbf000000 | ((i==7 ? width-1 : i==6 ? 106 : 255)<<16));
            v.write(io+0x480,i==7 ? green : red);
            for (auto xy : {0x1000f000u,0x10001000u,0xf0000000u}) {
                v.write(io+0x48c,xy);
                v.write(io+0x48c,i==7 ? 0 : 0x800);
            }
        }
        v.write(io+0x504,0);
        for (int i=0; i<1800; ++i) v.step();
        v.expect(io+0x604,0x00180008);
        v.write(io+0x540,0);
        while (v.clock%2130) v.step();
        v.clock=191*2130;
        while (v.clock<192*2130) v.step();
        v.frame("last raster cycle",[](unsigned x,unsigned) {
            return x<197 ? green : red;
        },1);
        v.expect(io+0x60,width==197 ? 0 : 0x1000);
    }

    // Reach DRAW 2104 exactly, then exceed it by one. With all misses
    // first, 255 fit during clear. A visible first span blocks that scan.
    // Both formats cost (505-255) + 6*(1+256) + 1 + 55 = 1848.
    // A visible first span hides 256 misses, including one on its final
    // DRAW. (505-256) + 6*(1+256) + 1 + 56 = 1848. Start it at row 2
    // so frame() stalls CE repeatedly during those prefetched skips.
    struct Budget { bool sampler, leading; unsigned misses, limit; };
    for (auto budget : {
             Budget{true,true,505,55}, Budget{false,true,505,55},
             Budget{true,false,505,56}, Budget{false,false,506,56},
             Budget{false,false,505,56}})
    for (unsigned extra : {0u,1u}) {
        unsigned row = !budget.leading && budget.misses==505 ? 2 : 0;
        unsigned top = (191-row)<<24;
        v.reset();
        v.write(power,0x820f);
        v.write(io,0x10108);
        v.write(pal,blue);
        v.write(io+0x354,0x7fff);
        v.write(io+0x4a4,0x1f00c0);
        v.write(io+0x4a8,budget.sampler ? 7u<<26 : 0);
        v.write(io+0x500,0);
        for (unsigned i=0; i<512; ++i) {
            // At maximum Y=191 the first span ties the misses and
            // retains submission order. Other spans have maximum Y=192.
            if (!budget.leading && !i) v.write(io+0x580,top|0xff0100);
            else if (i<budget.misses+!budget.leading) {
                right_edge_miss(v,row,1);
                continue;
            } else v.write(io+0x580,top | ((i==511 ? budget.limit+extra-1 : 255)<<16));
            v.write(io+0x480,i==511 ? green : red);
            for (auto xy : {0x1000f000u,0x10001000u,0xf0000000u}) {
                v.write(io+0x48c,xy);
                v.write(io+0x48c,i==511 ? 0 : 0x800);
            }
        }
        v.write(io+0x504,0);
        for (int i=0; i<6000; ++i) v.step();
        v.expect(io+0x604,0x06000200);
        v.write(io+0x540,0);
        while (v.clock%2130) v.step();
        v.clock=191*2130;
        while (v.clock<261*2130) v.step();
        // The former 506-miss plain deadline now fits both widths.
        bool recovered = budget.misses==506;
        v.frame("raster skip deadline",[&](unsigned x,unsigned y) {
            if (y<row) return blue;
            return x<budget.limit+(recovered ? extra : 0) ? green : red;
        },row+1);
        v.expect(io+0x60,extra && !recovered ? 0x1000 : 0);
    }
}

static void texture_setup(Video& v) {
    v.reset();
    v.write(power,0x820f);
    v.write(io,0x10108);
    v.write(io+0x60,1);
    v.write(pal,blue);
    v.write(io+0x354,0x7fff);
    v.write(io+0x4a4,0x1f00c0);
    v.write(io+0x480,0x7fff);
    v.write(io+0x488,0);
    v.write(io+0x4ac,0);
}

static void texture_swap(Video& v,unsigned expected) {
    v.write(io+0x504,0);
    for (int i=0; i<10000; ++i) v.step();
    v.expect(io+0x604,expected);
    v.write(io+0x540,0);
    while (v.clock%2130) v.step();
    v.clock=191*2130;
    while (v.clock<193*2130) v.step();
}

static void textured_tiles(Video& v) {
    // Four overlapping layers of 64x64 quads. Each tile has a unique
    // direct texel, so a stale material or a missing fan half is visible.
    texture_setup(v);
    v.write(banks,0x80);
    for (unsigned i=0; i<48; ++i) v.write(lcdc+8*i,0x8001+i);
    v.write(banks,0x83);
    v.write(io+0x500,1);
    for (unsigned i=0; i<48; ++i) {
        unsigned x=i%4*64, y=i%12/4*64;
        v.write(io+0x580,x|((128-y)<<8)|((63+x)<<16)|((191-y)<<24));
        v.write(io+0x4a8,(7u<<26)|i);
        for (auto xy : {0x1000f000u,0x10001000u,0xf0001000u,0xf000f000u}) {
            v.write(io+0x48c,xy);
            v.write(io+0x48c,(3-i/12)*256);
        }
    }
    texture_swap(v,0x00c00030);
    v.frame("textured layers",[](unsigned x,unsigned y) {
        return 37+4*(y/64)+x/64;
    });
    v.expect(io+0x60,1);
}

static void texture_hold(Video& v) {
    // Three adjacent spans at SETUP 257, 259 and 271. All three are
    // already in flight when the first texture read arrives at 273.
    texture_setup(v);
    v.write(banks,0x80);
    v.write(lcdc,0x8000|red);
    v.write(lcdc+8,0x8000|blue);
    v.write(lcdc+16,0x8000|green);
    v.write(banks,0x83);
    v.write(io+0x500,0);
    unsigned x=0, index=0;
    for (unsigned w : {1u,11u,12u}) {
        v.write(io+0x580,0xbf000000|((x+w-1)<<16)|x);
        v.write(io+0x4a8,(7u<<26)|index++);
        for (auto xy : {0x1000f000u,0x10001000u,0xf0000000u}) {
            v.write(io+0x48c,xy);
            v.write(io+0x48c,0);
        }
        x+=w;
    }
    texture_swap(v,0x00090003);
    v.blank();
    while (v.clock%2130<258) v.step();
    v.write(io+0x60,0); // Only the second span samples disabled.
    while (v.clock%2130<270) v.step();
    v.write(io+0x60,1);
    while (v.clock%2130<273) v.step();
    v.write(banks,0); // The simultaneous read sees the old mapping.
    for (int i=0; i<5; ++i) v.step(false);
    v.write(banks,0x83);
    while (v.clock) v.step();
    for (x=0; x<256; ++x) {
        for (int i=0; i<6; ++i) v.step();
        check(v.dut.pixel_valid && v.dut.pixel_x==x,"texture hold pixel order");
        unsigned want = !x ? red : x<12 ? 0x7fff : x<24 ? green : blue;
        check(v.dut.top_rgb==want,"texture setup or VRAM mapping changed in flight");
    }
}

static void adjacent_materials(Video& v,bool w_buffer) {
    texture_setup(v);
    if (w_buffer) {
        v.write(io+0x540,2);
        while (v.clock%2130) v.step();
        v.clock=191*2130;
        while (v.clock<192*2130) v.step();
    }
    v.write(pal,0);
    v.write(io+0x384,green|blue); // toon entry 2
    // Bank B switches between compressed descriptors and direct texels.
    // Each 4x4 block selects its own four entries from the first palette.
    v.write(banks,0x8080);
    v.write(banks+4,0x80);
    for (unsigned i=0; i<4; ++i) v.write(lcdc+4*i,0xe4e4e4e4);
    v.write(lcdc+0x20000,0x80028000);
    v.write(lcdc+0x20004,0x80068004);
    auto palette = [](unsigned i) { return 0x400u|i; };
    auto direct = [](unsigned s,unsigned t) { return blue|((t+1)<<5)|(s+1); };
    for (unsigned i=0; i<32; i+=2)
        v.write(lcdc+0x80000+2*i,palette(i)|(palette(i+1)<<16));
    for (unsigned t=0; t<8; ++t) {
        for (unsigned s=0; s<8; s+=2)
            v.write(lcdc+0x20080+16*t+2*s,0x80008000|direct(s,t)|(direct(s+1,t)<<16));
        for (unsigned s=0; s<8; s+=4) {
            unsigned indices=0;
            for (unsigned i=0; i<4; ++i) indices |= ((s+i+2*t)&7)<<(8*i);
            v.write(lcdc+0x100+8*t+s,indices);
        }
    }
    v.write(banks,0x8b83);
    v.write(banks+4,0x83);
    v.write(io+0x440,0);
    for (unsigned i=0; i<16; ++i) v.write(io+0x458,i%5==0 || i==11 ? 4096 : 0);

    // Thirty-two dots issue two enables apart. Follow with one- to
    // three-column spans at varying W. All start on row 2 so frame()
    // pauses the pipeline. Seven materials rotate across the 16 slots.
    unsigned expected[256]={}, x=0;
    for (unsigned i=0; i<64; ++i) {
        unsigned s=(3*i+i/8)&7, t=(5*i+i/8)&7, index=(s+2*t)&7;
        unsigned image=0, mode=0, base=0, color=0x7fff, want;
        switch (i%7) {
            case 0:
                image=5u<<26;
                want=palette(8*(t/4)+s);
                break;
            case 1:
                image=(7u<<26)|0x4010; mode=1; color=red;
                want=direct(s,t);
                break;
            case 2:
            case 4:
                base=i%7==2 ? 2 : 3;
                image=(4u<<26)|0x20|(base==2 ? 1u<<29 : 0);
                want=base==2 && !index ? 0 : palette(8*base+index);
                break;
            case 3:
                mode=2; color=2;
                want=green|blue;
                break;
            case 5:
                image=(7u<<26)|0x4010; mode=2; color=2;
                want=direct(s,t)&(green|blue);
                break;
            default:
                color=want=red|green;
                break;
        }
        bool dot=i<32;
        unsigned width=dot ? 1 : 1+i%3;
        v.write(io+0x580,0xbd000000|((x+width-1)<<16)|x);
        v.write(io+0x4a4,0x1f20c0|(mode<<4));
        v.write(io+0x4a8,image);
        v.write(io+0x4ac,base);
        v.write(io+0x488,(t<<20)|(s<<4));
        v.write(io+0x480,color);
        v.write(io+0x500,0);
        for (auto xy : {0x1000f000u,0x20002000u,0xf0000000u}) {
            v.write(io+0x48c,dot ? 0x10000000 : xy);
            v.write(io+0x48c,!dot && xy==0x20002000 ? 4096 : 0);
        }
        v.write(io+0x504,0);
        for (unsigned col=0; col<width; ++col) expected[x++]=want;
    }
    texture_swap(v,0x00c00040);
    v.frame(w_buffer ? "adjacent W materials" : "adjacent Z materials",
            [&](unsigned col,unsigned y) { return y==2 ? expected[col] : 0u; },3);
    v.expect(io+0x60,1);
}

static void texture_deadline(Video& v,unsigned extra,bool misses) {
    texture_setup(v);
    v.write(pal,0x7fff);
    v.write(banks,0x8080);
    v.write(banks+4,0x80);
    v.write(lcdc,0); // compressed index zero
    v.write(lcdc+8,0x8000|red);
    v.write(lcdc+0x20000,1); // descriptor selects palette byte four
    v.write(lcdc+0x20008,0x8000|blue);
    v.write(lcdc+0x80004,green);
    v.write(banks,0x8b83);
    v.write(banks+4,0x83);
    v.write(io+0x500,0);
    auto triangle = [&](unsigned viewport,unsigned image,unsigned z) {
        v.write(io+0x580,viewport);
        v.write(io+0x4a8,image);
        for (auto xy : {0x1000f000u,0x10001000u,0xf0000000u}) {
            v.write(io+0x48c,xy);
            v.write(io+0x48c,z);
        }
    };
    // Seven red spans, one compressed green span, then switch bank B
    // from descriptors to a direct texel. The blue sample at 2104
    // must finish after issue stops. One extra green column blocks it.
    // 7*(256+1) + (46+1) + 1 + 1 = 1848 enables after clear.
    // On row 2 frame() also pauses CE. Sort 51 misses after the first
    // red span (maximum Y=190) and 46 after green (maximum Y=191).
    // The last green DRAW must skip entry 104 to reach blue on time.
    unsigned row = misses ? 2 : 0;
    for (unsigned i=0; i<9; ++i) {
        unsigned width = i<7 ? 256 : i==7 ? 46+extra : 1;
        unsigned bottom = !misses || i==8 ? 0 : i==0 ? 2 : 1;
        triangle(((191-row)<<24)|((width-1)<<16)|(bottom<<8),
                 i==7 ? 5u<<26 : (7u<<26)|(i==8 ? 0x4001 : 1),(8-i)*256);
        if (misses && (i==0 || i==7)) {
            v.write(io+0x4a8,0);
            for (unsigned j=0; j<(i ? 46u : 51u); ++j) right_edge_miss(v,row,bottom);
        }
    }
    texture_swap(v,misses ? 0x013e006a : 0x001b0009);
    v.frame(misses ? "texture skip deadline" : "texture switch deadline",[=](unsigned x,unsigned y) {
        if (y<row) return 0x7fffu;
        return !extra && !x ? blue : x<46+extra ? green : red;
    },row+1);
    v.expect(io+0x60,extra ? 0x1001 : 1);
}

// Horizontal segments share row-zero dots' sort key. A repeated vertex
// gives exactly width DRAWs without shifting any dot to a different row.
static void deadline_line(Video& v,int width,int w,int z) {
    for (int x : {0,width,width}) {
        v.write(io+0x48c,(uint32_t(w)<<16)|uint16_t((x-128)*w/128));
        v.write(io+0x48c,z);
    }
}

static void expired_row(Video& v) {
    texture_setup(v);
    v.write(io+0x60,0);
    v.write(io+0x580,0xbfff0000);
    v.write(io+0x500,0);
    // Both endpoints at Y=0, so even inclusive bounds leave row 1 empty.
    // Seven red spans cost 7*257 enables. Only 48 DRAWs of the nearer
    // eighth span fit after its SETUP. The remaining 1528 should expire.
    v.write(io+0x480,red);
    for (unsigned i=0; i<7; ++i) deadline_line(v,256,4096,0x800);
    v.write(io+0x480,green);
    for (unsigned i=7; i<1536; ++i) deadline_line(v,256,4096,0);
    // The first triangle after the expired row aliases cache slot zero.
    v.write(io+0x580,0xbd17bd10); // 8x1 viewport at (16,2)
    v.write(io+0x480,0x7fff);
    for (auto xy : {0x1000f000u,0xf000f000u,0x10001000u}) {
        v.write(io+0x48c,xy);
        v.write(io+0x48c,0);
    }
    unsigned before=v.gx_reads;
    texture_swap(v,0x12030601); // 1537 triangles, 4611 vertices
    v.expect(io+0x60,0);
    v.frame("expired GX row",[](unsigned x,unsigned y) {
        if (!y) return x<48 ? green : red;
        return y==2 && x>=16 && x<20 ? 0x7fffu : blue;
    },3);
    v.expect(io+0x60,0x1000);
    // Two beats per triangle. Allow the prefetch, 32 queued entries
    // and an in-flight load, with margin for the restart and sentinel.
    unsigned reads=v.gx_reads-before;
    check(reads>=2*9 && reads<=2*64,"expired GX row read budget");
}

enum class WScene { Spans, Dots, Wedges, Layers, Plain, Decal };
static void w_deadline(Video& v,WScene scene,unsigned extra) {
    bool dots=scene==WScene::Dots, wedges=scene==WScene::Wedges, layers=scene==WScene::Layers;
    bool plain=scene==WScene::Plain || scene==WScene::Decal;
    texture_setup(v);
    v.write(io+0x60,0);
    v.write(io+0x540,2); // W buffering applies to the following list.
    while (v.clock%2130) v.step();
    v.clock=191*2130;
    while (v.clock<192*2130) v.step();
    // W=1+z, projected Z=-z/W. Only W buffering puts green in front.
    v.write(io+0x440,0);
    for (int i=0; i<16; ++i)
        v.write(io+0x458,i==10 ? -4096 : i%5==0 || i==11 ? 4096 : 0);
    // Exercise direct format with texturing disabled. Only the two
    // plain scenes use format zero.
    v.write(io+0x4a8,plain ? 0 : 7u<<26);
    unsigned attr = dots || plain ? 0x1f20c0 : 0x1f00c0;
    v.write(io+0x4a4,scene==WScene::Decal ? attr|0x10 : attr);
    v.write(io+0x500,0);
    v.write(io+0x480,red);
    auto vertex = [&](int x,int y,int w) {
        v.write(io+0x48c,(uint32_t(y)<<16)|uint16_t(x));
        v.write(io+0x48c,w-4096);
    };
    auto span = [&](unsigned viewport,int left,int right) {
        v.write(io+0x580,viewport);
        vertex(-left,left,left);
        vertex(right,right,right);
        vertex(0,-left,left);
    };
    if (plain) {
        v.write(io+0x354,24); // rear W=3
        // A dot issues every other enable. Cyan is closer than red,
        // but must see the intervening green write. White ties green
        // exactly. All four W values share the same high 15 bits.
        auto dot = [&](unsigned rgb,int w) {
            v.write(io+0x480,rgb);
            for (int i=0; i<3; ++i) vertex(0,w,w);
        };
        for (int i=0; i<24; ++i) {
            unsigned corner = 0xbf80+i;
            v.write(io+0x580,(corner<<16)|corner);
            dot(red,4354+i);
            dot(green,4352+i);
            dot(green|blue,4353+i);
            dot(0x7fff,4352+i);
        }
        // Red W=1..2 passes and cyan W=4..6 fails. At X=17 using
        // the next SETUP's exponent makes red miss or cyan win. Hide
        // 18 geometric misses behind the first 18 DRAWs, including
        // the last one immediately before the first cyan SETUP.
        v.write(io+0x480,red);
        span(0xbf110100,4096,8192);
        for (int i=0; i<18; ++i) right_edge_miss(v,0,1);
        for (int i=1; i<86; ++i) {
            v.write(io+0x480,i%2 ? green|blue : red);
            if (i%2) span(0xbf110000,16384,24576);
            else span(0xbf110000,4096,8192);
        }
        // 96*2 + 86*(1+18) + 1 + 21 = 1848. Green X=38 is the
        // last possible DRAW at 2104. X=39 must set late and stay blue.
        v.write(io+0x480,green);
        span(0xbf000012|((38+extra)<<16),4096,4096);
    } else if (dots) {
        // Only one X=256 miss can hide behind the first DRAW. Thirteen
        // same-depth lines tie red before the last dot draws green.
        // 123*2 + 13*(1+122) + 1 + 2 = 1848.
        v.write(io+0x580,0xbfff0000);
        auto dot = [&](int x,int w) {
            for (unsigned i=0; i<3; ++i) vertex((x-128)*w/128,w,w);
        };
        dot(0,8192);
        for (unsigned i=0; i<2+extra; ++i) dot(256,8192);
        for (int x=1; x<123; ++x) dot(x,8192);
        for (int i=0; i<13; ++i) deadline_line(v,122,8192,4096);
        v.write(io+0x480,green);
        dot(0,4096);
    } else if (wedges) {
        // (256,0), (256,192), (0,192) covers only X=255 on row 0.
        // Seven 32-column skips, three 8-column skips and eight
        // single steps take 18 DRAWs. 87*(18+1) + 1 + 194 = 1848.
        // All Y bounds tie, so green sorts last and X=193 issues at 2104.
        v.write(io+0x580,0xbfff0000);
        for (unsigned i=0; i<87; ++i) {
            vertex(8192,8192,8192);
            vertex(8192,-8192,8192);
            vertex(-8192,-8192,8192);
        }
        v.write(io+0x480,green);
        v.write(io+0x580,0xbf000000|((193+extra)<<16));
        vertex(-4096,4096,4096);
        vertex(4096,4096,4096);
        vertex(0,-4096,4096);
    } else if (layers) {
        // All 92 spans cover X=0..17. Red W=1..2 passes the rear at 3.
        // Cyan W=4..6 must always fail. At X=17 borrowing the following
        // exponent would quadruple red depth or quarter the last cyan.
        v.write(io+0x354,24);
        span(0xbf110000,4096,8192);
        v.write(io+0x480,green|blue);
        for (unsigned i=1; i<92; ++i) span(0xbf110000,16384,24576);
        // 92*(18+1) + 1 + 99 = 1848. X=116 is the final allowed DRAW.
        v.write(io+0x480,green);
        span(0xbf000012|((116+extra)<<16),4096,4096);
    } else {
        // First span and 74 geometric misses have maximum Y=191.
        // The remaining spans sort after them at Y=192. All misses
        // hide behind DRAW. 15*(120+1) + 1 + 32 = 1848 enables.
        span(0xbf770100,8192,12288);
        for (unsigned i=0; i<74; ++i) right_edge_miss(v,0,1);
        for (unsigned i=1; i<15; ++i) span(0xbf770000,8192,12288);
        v.write(io+0x480,green);
        span(0xbf000000|((31+extra)<<16),4096,4096);
    }
    unsigned count=plain ? 201 : dots ? 139+extra : wedges ? 88 : layers ? 93 : 90;
    texture_swap(v,(3*count<<16)|count);
    v.blank();
    // Pause on the first handoff and across the final sample.
    // On the first wedge 258, 265, 268 and 275 pause at X=0,224,248,255.
    // At 276 the first cyan SETUP follows red's last DRAW at 275.
    // Pause on both sides, then at that sample's retirement (292).
    // Plain W pauses through the first dot handoff, red to cyan at
    // 467/468, cyan to red at 486/487 and cyan to flat at 2082/2083.
    for (unsigned cycle : {258u,259u,260u,265u,268u,272u,275u,276u,277u,278u,292u,
                           377u,378u,379u,467u,468u,469u,486u,487u,2082u,2083u,
                           2101u,2103u,2104u,2106u,2121u}) {
        while (v.clock%2130<cycle) v.step();
        for (unsigned pause=0; pause<4; ++pause) v.step(false);
    }
    while (v.clock) v.step();
    for (unsigned x=0; x<256; ++x) {
        for (unsigned i=0; i<6; ++i) v.step();
        check(v.dut.pixel_valid && v.dut.pixel_x==x && v.dut.pixel_y==0,"W deadline pixel order");
        unsigned want = plain ? (x<18 ? red : (x<39 || (x>=128 && x<152)) ? green : blue)
                             : dots ? (!extra && !x ? green : x<123 ? red : blue)
                             : wedges ? (x<194 ? green : x==255 ? red : blue)
                             : layers ? (x<18 ? red : x<117 ? green : blue)
                             : (x<32 ? green : x<120 ? red : blue);
        check(v.dut.top_rgb==want,plain ? "plain W deadline" : dots ? "W dot deadline" :
              wedges ? "W wedge deadline" : layers ? "W layer deadline" : "W span deadline");
    }
    v.expect(io+0x60,extra ? 0x1000 : 0);
}

static void texture_last_dot(Video& v,unsigned extra) {
    texture_setup(v);
    v.write(banks,0x80);
    v.write(lcdc,0x8000|red);
    v.write(lcdc+8,0x8000|green);
    v.write(banks,0x83);
    auto dots = [&](unsigned count,unsigned x,unsigned y,unsigned image,unsigned attr=0x1f0000) {
        unsigned corner = ((191-y)<<8)|x;
        v.write(io+0x580,(corner<<16)|corner);
        v.write(io+0x4a4,attr|0x20c0);
        v.write(io+0x4a8,image);
        v.write(io+0x500,0);
        for (unsigned i=0; i<3*count; ++i) {
            v.write(io+0x48c,0x10000000); // Y=+W at the top of the one-pixel viewport
            v.write(io+0x48c,0);
        }
        v.write(io+0x504,0);
    };
    v.write(io+0x354,0x5000);
    // Fill the low three quarters with groups the scanner excludes
    // on row zero. Their white marker must still appear on row one.
    for (unsigned y=1; y<=3; ++y) dots(512,2,y,0);
    // The lines sort alongside the dots but fail the rear depth test.
    // 257 + 502*2 + 7*(119+1) = SETUP 2101 for entry 2045. One more
    // line column pushes the final green dot beyond DRAW 2104.
    dots(441,0,0,0);
    v.write(io+0x580,0xbfff0000);
    v.write(io+0x500,0);
    for (int i=0; i<7; ++i) deadline_line(v,119+(i==0 ? extra : 0),4096,0x800);
    v.write(io+0x504,0);
    dots(4,0,0,0,0x1f0020);
    dots(57,0,0,7u<<26);
    dots(1,1,0,7u<<26); // 2045 draws red and skips 2046 on the same edge
    v.write(io+0x500,0);
    right_edge_miss(v,0,191);
    v.write(io+0x504,0);
    dots(1,3,0,(7u<<26)|1,0x1e0000); // 2047 sorts last by translucency
    for (unsigned i=0; i<6000; ++i) v.step();
    v.expect(io+0x604,0x18000800);
    v.write(io+0x540,0);
    while (v.clock%2130) v.step();
    v.clock=191*2130;
    while (v.clock<261*2130+2102) v.step();
    for (unsigned i=0; i<3; ++i) {
        for (unsigned pause=0; pause<4; ++pause) v.step(false);
        v.step(); // 2045's DRAW, 2047's SETUP and DRAW in the on-time case
    }
    while (v.clock) v.step();
    unsigned count=0;
    for (unsigned i=0; i<2*2130; ++i) {
        v.step();
        if (!v.dut.pixel_valid) continue;
        unsigned x=count%256, y=count/256;
        check(v.dut.pixel_x==x && v.dut.pixel_y==y,"textured final-list pixel order");
        unsigned want = y ? (x==2 ? 0x7fffu : blue) :
                        x==0 ? 0x7fffu : x==1 ? red : x==3 && !extra ? green : blue;
        check(v.dut.top_rgb==want,"textured final-list dots");
        ++count;
    }
    check(count==512,"textured final-list scan length");
    v.expect(io+0x60,extra ? 0x1001 : 1);
}

static void narrow_spans(Video& v,unsigned width) {
    // The two-column case is centered. Wider wedges have the apex
    // on the left and a steep right edge. All 512 hit every row.
    v.reset();
    v.write(power,0x820f);
    v.write(io,0x10108);
    v.write(pal,blue);
    v.write(io+0x354,0x7fff);
    v.write(io+0x580,0xbf000000|((width-1)<<16));
    unsigned apex = width==2 ? 0x10000000 : 0x1000f000;
    v.write(io+0x4a4,0x1f00c0);
    v.write(io+0x500,0);
    v.write(io+0x480,red);
    for (unsigned i=0; i<512; ++i) {
        if (i==511) v.write(io+0x480,green);
        for (auto xy : {apex,0xf000f000u,0xf0001000u}) {
            v.write(io+0x48c,xy);
            v.write(io+0x48c,i==511 ? 0 : 0x200);
        }
    }
    v.write(io+0x504,0);
    for (int i=0; i<6000; ++i) v.step();
    v.expect(io+0x604,0x06000200);
    v.write(io+0x540,0);
    while (v.clock%2130) v.step();
    v.clock=191*2130;
    while (v.clock<261*2130) v.step();
    v.frame("512 narrow spans",[=](unsigned x,unsigned y) {
        if (width==2) return x<2 && y>=96 ? green : blue;
        // The right edge crosses y+1/2 at width*(y+1/2)/192.
        // If center 2.5 is inside, three or more samples per face
        // put the nearer green face beyond the 1848-enable budget.
        unsigned edge = width*(2*y+1);
        if (192*(2*x+1)>=edge) return blue;
        return 192*5<edge ? red : green;
    });
    v.expect(io+0x60,width==2 ? 0 : 0x1000);
}

static void steep_deadline(Video& v,unsigned extra) {
    v.reset();
    v.write(power,0x820f);
    v.write(io,0x10108);
    v.write(pal,blue);
    v.write(io+0x354,0x7fff);
    v.write(io+0x4a4,0x1f00c0);
    v.write(io+0x500,0);
    // First row only. The 45-degree right edges exclude the ties
    // at 2.5 and 3.5. The first triangle includes its left tie at 1.5.
    // 451*(1+2) + 60*(1+3) + (1+254) = 1848, last DRAW at 2104.
    for (unsigned i=0; i<512; ++i) {
        if (!i) v.write(io+0x580,0xbf03bf00);
        if (i==511) v.write(io+0x580,0xbf000000|((253+extra)<<16));
        v.write(io+0x480,i<451 ? red : i<511 ? blue : green);
        unsigned right = i<451 ? 0x10000000 : i<511 ? 0x10000800 : 0x10001000;
        unsigned bottom = i<451 ? 0xf0000800 : i<511 ? 0xf0001000 : 0xf0000000;
        for (auto xy : {0x1000f000u,right,bottom}) {
            v.write(io+0x48c,xy);
            v.write(io+0x48c,i==511 ? 0x200 : 0);
        }
    }
    v.write(io+0x504,0);
    for (int i=0; i<6000; ++i) v.step();
    v.expect(io+0x604,0x06000200);
    v.write(io+0x540,0);
    while (v.clock%2130) v.step();
    v.clock=191*2130;
    while (v.clock<261*2130) v.step();
    v.frame("steep edge deadline",[](unsigned x,unsigned) {
        return x==1 ? red : x==2 || x>=254 ? blue : green;
    },1);
    v.expect(io+0x60,extra ? 0x1000 : 0);
}

static void edge_overlap(Video& v,unsigned width,bool mirror) {
    // At one covered column, the green face reads the red pixel
    // immediately after it commits. The nearer blue face has the same
    // translucent ID and must leave the mix intact, including with AA.
    v.reset();
    v.write(power,0x820f);
    v.write(io,0x10108);
    v.write(pal,blue);
    v.write(io+0x60,0x18);
    v.write(io+0x354,0x7fff);
    v.write(io+0x580,0xbf00b800|((width-1)<<16));
    for (auto color : {red,green,blue}) {
        v.write(io+0x4a4,color==red ? 0x011f00c0 : 0x020f00c0);
        v.write(io+0x500,0);
        v.write(io+0x480,color);
        for (auto xy : {mirror ? 0x10001000u : 0x1000f000u,0xf000f000u,0xf0001000u}) {
            v.write(io+0x48c,xy);
            v.write(io+0x48c,color==red ? 0x200 : color==green ? 0 : 0xfe00);
        }
        v.write(io+0x504,0);
    }
    v.write(io+0x540,1);
    while (v.clock<2130) v.step();
    v.clock=191*2130;
    while (v.clock<192*2130) v.step();
    v.frame("right and left edge ties",[=](unsigned x,unsigned y) {
        if (x>=width || y>=8) return blue;
        unsigned center = (2*x+1)*8;
        bool inside = mirror ? center >= width*(15-2*y) : center < width*(2*y+1);
        return inside ? 15u|(15u<<5) : blue;
    },9);
    v.expect(io+0x60,0x18);
}

static void overlapping_dots(Video& v,bool closer,bool skip_dot=false) {
    v.reset();
    v.write(power,0x820f);
    v.write(io,0x10108);
    v.write(pal,blue);
    v.write(io+0x354,0x7fff);
    v.write(io+0x580,0xbf1fa800); // (0,0) projects to (16,12)
    v.write(io+0x60,9); // texturing and alpha blending
    v.write(banks,0x80);
    v.write(lcdc,0x8000); // opaque black
    v.write(banks,0x83);
    auto dots = [&](unsigned count,unsigned attr,unsigned color,int z,unsigned x=0) {
        v.write(io+0x4a4,attr|0x20c0);
        v.write(io+0x500,0);
        v.write(io+0x480,color);
        for (unsigned i=0; i<3*count; ++i) {
            v.write(io+0x48c,x);
            v.write(io+0x48c,uint16_t(z));
        }
        v.write(io+0x504,0);
    };
    // Plain dots revisit the same X two enables apart. ID 7 writes
    // depth and blends only once. The final direct-texture dot changes
    // sampler state while those fragments are in flight. Its black
    // texel must darken that result only when it passes depth.
    dots(skip_dot ? 508 : closer ? 1 : 509,0x031f0000,red,0x200);
    dots(1,0x070f0810,green,0);
    dots(1,0x070f0000,blue,-0x200);
    if (skip_dot) {
        // Entry 509 has just one DRAW. Its prefetched successor at
        // X=256 misses, so the very next SETUP needs textured entry 511.
        v.write(io+0x580,0xbfffa8f0);
        dots(1,0x060f0000,green,-0x300,0x1000);
        v.write(io+0x580,0xbf1fa800);
    }
    v.write(io+0x4a8,7u<<26);
    dots(1,0x080f0000,blue,closer ? -0x300 : 0x100);
    for (int i=0; i<6000; ++i) v.step();
    v.expect(io+0x604,closer && !skip_dot ? 0x000c0004 : 0x06000200);
    v.expect(io+0x60,9);
    v.write(io+0x540,0);
    while (v.clock%2130) v.step();
    v.clock=191*2130;
    while (v.clock<261*2130) v.step();
    v.frame("overlapping dots",[=](unsigned x,unsigned y) {
        unsigned intensity = closer ? 7u : 15u;
        return x==16 && y==12 ? intensity | (intensity<<5) : blue;
    },14);
    v.expect(io+0x60,9);
}

static void depth_order(Video& v) {
    // Two matching slopes one VTX_16 depth unit apart. Rotate the first
    // vertex of each submission without changing geometry or winding.
    constexpr uint32_t xy[] = {0x1000f000,0x10001000,0xf000f000};
    auto draw = [&](unsigned first, unsigned width, unsigned height) {
        v.reset();
        v.write(power,0x820f);
        v.write(io,0x10108);
        v.write(pal,blue);
        v.write(io+0x354,0x7fff);
        v.write(io+0x580,0xbf000000 | ((width-1)<<16) | ((192-height)<<8));
        v.write(io+0x4a4,0x1f00c0);
        v.write(io+0x500,0);
        for (unsigned layer=0; layer<2; ++layer) {
            v.write(io+0x480,layer ? green : red);
            for (unsigned i=0; i<3; ++i) {
                unsigned vertex = (i+first+1-layer)%3;
                v.write(io+0x48c,xy[vertex]);
                v.write(io+0x48c,uint16_t((vertex==2 ? 2048 : -2048)-int(layer)));
            }
        }
        v.write(io+0x504,0);
        for (unsigned i=0; i<1024; ++i) v.step();
        v.expect(io+0x604,0x00060002);
        v.write(io+0x540,0);
        while (v.clock%2130) v.step();
        v.clock=191*2130;
        while (v.clock<192*2130) v.step();
        v.frame("near slope",[=](unsigned x, unsigned y) {
            return (2*x+1)*height + (2*y+1)*width < 2*width*height ? green : blue;
        },height);
        v.expect(io+0x60,0);
    };
    for (unsigned first=0; first<3; ++first) draw(first,256,192);
    // Both sides of the reciprocal scale change, including the case
    // where the scaled quotient needs its top bit.
    draw(0,17,15);
    draw(0,16,16);
    draw(0,17,16);
}

static void segments(Video& v) {
    v.reset();
    v.write(power,0x820f);
    v.write(io,0x10108);
    v.write(pal,blue);
    v.write(io+0x354,0x7fff);
    v.write(io+0x580,0xbfffa000); // upper 256 by 32
    v.write(io+0x610,0,3); // reject dots
    auto vertex = [&](int x,int y,unsigned color,int z=0) {
        v.write(io+0x480,color);
        v.write(io+0x48c,(uint32_t((16-y)*256)<<16) | uint16_t((x-128)*32));
        v.write(io+0x48c,uint16_t(z));
    };
    auto segment = [&](int x1,int y1,int x2,int y2,unsigned lone,unsigned flags,
                       bool gradient=false) {
        v.write(io+0x4a4,flags);
        v.write(io+0x500,0);
        for (unsigned i=0; i<3; ++i) {
            if (i==lone) vertex(x1,y1,red);
            else vertex(x2,y2,gradient ? green : red);
        }
        v.write(io+0x504,0);
    };
    // Exercise all three coincident pairs and all four face masks.
    segment(256,0,0,0,0,0x1f0000);
    segment(3,10,3,2,1,0x40); // wireframe
    segment(8,3,9,3,2,0x1f0080);
    segment(10,3,10,4,0,0x1f00c0);
    segment(20,2,36,10,0,0x1f0000);
    segment(56,2,40,10,1,0x1f0000);
    segment(60,2,68,18,2,0x1f0000);
    segment(72,10,80,2,0,0x1f0000);
    for (unsigned i=0; i<3; ++i)
        segment(96,2+i,104,2+i,i,0x1f0000,true);
    segment(109,10,109,2,1,0x1f0000,true);
    // Full-width gradient. Both color and depth advance over jumps.
    v.write(io+0x500,0);
    vertex(0,28,green,2048);
    vertex(0,28,green,2048);
    vertex(256,20,red,-2048);
    v.write(io+0x504,0);
    // Rounding two distinct input positions to the same pixel must
    // not let a face with both sides disabled escape culling.
    v.write(io+0x500,0);
    vertex(116,2,red);
    vertex(124,2,red);
    v.write(io+0x48c,(uint32_t(14*256+1)<<16) | uint16_t(-4*32));
    v.write(io+0x48c,0);
    v.write(io+0x504,0);
    for (unsigned i=0; i<2500; ++i) v.step();
    v.expect(io+0x600,0x06000000);
    v.expect(io+0x604,0x0027000d);
    v.write(io+0x540,0);
    while (v.clock%2130) v.step();
    v.clock=191*2130;
    while (v.clock<192*2130) v.step();
    auto slope = [](unsigned x,unsigned y) {
        unsigned g = (31*(2*(255-x)+1)+256)/512;
        return y==20+(255-x)/32 ? (g<<5) | (31-g) : blue;
    };
    v.frame("line segments",[=](unsigned x,unsigned y) {
        if (y==0 || (x==3 && y>=2 && y<10) || ((x==8 || x==10) && y==3)) return red;
        if ((x>=20 && x<36 && y==2+(x-20)/2) ||
            (x>=40 && x<56 && y==2+(55-x)/2) ||
            (y>=2 && y<18 && x==60+(y-2)/2) ||
            (x>=72 && x<80 && y==2+79-x)) return red;
        if ((x>=96 && x<104 && y>=2 && y<5) || (x==109 && y>=2 && y<10)) {
            unsigned g = (31*(2*(x==109 ? 9-y : x-96)+1)+8)/16;
            return (g<<5) | (31-g);
        }
        return slope(x,y);
    },28);
    v.write(io+0x354,0x4000);
    v.frame("line depth",[=](unsigned x,unsigned y) {
        return x>=128 ? slope(x,y) : blue;
    },28);
    v.expect(io+0x60,0);
}

static void clipped_segments(Video& v) {
    v.reset();
    v.write(power,0x820f);
    v.write(io,0x10108);
    v.write(pal,blue);
    v.write(io+0x354,0x7fff);
    v.write(io+0x580,0xbfffa000); // upper 256 by 32
    auto vertex = [&](int x,int y,int z,unsigned color) {
        v.write(io+0x480,color);
        v.write(io+0x48c,(uint32_t((16-y)*256)<<16) | uint16_t((x-128)*32));
        v.write(io+0x48c,uint16_t(z));
    };
    auto segment = [&](int x1,int x2,int y,unsigned lone, int z1=0, unsigned flags=0x1f0000) {
        v.write(io+0x4a4,flags); // no front or back faces enabled
        v.write(io+0x500,0);
        for (unsigned i=0; i<3; ++i) {
            if (i==lone) vertex(x1,y,z1,red);
            else vertex(x2,y,0,red);
        }
        v.write(io+0x504,0);
    };
    for (unsigned i=0; i<3; ++i) {
        segment(-8,8,1+i,i);      // two surviving copies, four vertices after clipping
        segment(248,264,1+i,i);   // one surviving endpoint, three vertices
        segment(-128,384,4+i,i); // both endpoints outside opposite planes
    }
    segment(32,64,7,0,-8192);
    segment(32,64,8,0,8192);
    segment(32,64,9,0,8192,0x1f1000); // enable far-plane intersections
    segment(-32,-8,10,0);
    // Opposite Y planes.
    v.write(io+0x500,0);
    vertex(128,-16,0,green);
    vertex(128,48,0,green);
    vertex(128,48,0,green);
    v.write(io+0x504,0);
    // The two cuts coincide but none of the input positions did.
    // These are collinear vertices of an ordinary culled triangle.
    v.write(io+0x500,0);
    vertex(-64,11,0,green);
    vertex(-8,11,0,green);
    vertex(32,11,0,green);
    v.write(io+0x504,0);
    for (unsigned i=0;i<5200;++i) v.step();
    v.expect(io+0x600,0x06000000);
    v.expect(io+0x604,0x002d000c); // 45 clipped vertices, 12 line polygons

    v.write(io+0x540,0);
    while (v.clock%2130) v.step();
    v.clock=191*2130;
    while (v.clock<192*2130) v.step();
    v.frame("clipped lines",[](unsigned x,unsigned y) {
        if ((y>=1 && y<=3 && (x<8 || x>=248)) || (y>=4 && y<=6) ||
            ((y==7 || y==9) && x>=48 && x<64)) return red;
        return x==128 ? green : blue;
    },32);
    v.expect(io+0x60,0);
}


static void single_dots(Video& v) {
    v.reset();
    v.write(power,0x820f);
    v.write(io,0x10108);
    v.write(pal,blue);
    v.write(io+0x580,0xbf3fb000); // upper-left 64x16
    v.write(io+0x440,0);
    for (int i=0; i<16; ++i)
        v.write(io+0x458,i%5==0 || i==11 ? 4096 : 0); // W = 1+Z
    v.write(banks,0x80);
    v.write(lcdc,0x80008000 | (red<<16) | green);
    v.write(banks,0x83);
    v.write(io+0x60,1);
    auto vertex = [&](int x,int y,int w,unsigned rgb,unsigned s,int dx,int dy) {
        v.write(io+0x480,rgb);
        v.write(io+0x488,s<<4);
        int vx = (x-32)*(w/32)+dx, vy = (8-y)*(w/8)+dy;
        v.write(io+0x48c,(uint32_t(vy)<<16)|uint16_t(vx));
        v.write(io+0x48c,w-4096);
    };
    auto dot = [&](int x,int w,int last,bool quad,bool force,bool textured) {
        v.write(io+0x4a4,0x1f00c0 | (force ? 0x2000 : 0));
        v.write(io+0x4a8,textured ? 7u<<26 : 0);
        v.write(io+0x500,quad);
        vertex(x,8,w,textured ? 0x7fff : red,1,0,0);
        vertex(x,8,w,green,0,32,0);
        if (quad) vertex(x,8,w,green,0,32,64);
        vertex(x,8,last,green,0,0,64);
        v.write(io+0x504,0);
    };
    for (int pass=0; pass<2; ++pass) {
        v.write(io+0x354,0x7fff);
        v.write(io+0x610,0,3);
        dot(4,4096,4096,false,false,false);
        // This direct register must affect even queued geometry.
        v.write(io+0x610,8,3);
        dot(8,8192,8192,false,false,false);  // all vertices too far
        dot(12,8192,8192,false,true,false);  // POLYGON_ATTR bit 13
        dot(16,8192,4096,true,false,false);  // only fourth W qualifies
        dot(20,8192,4096,false,false,true);  // first UV selects red
        // Every vertex below maps to the same pixel as its partners.
        // Positive winding in the input XY plane is the front face.
        v.write(io+0x4a8,0);
        auto tiny = [&](int x,unsigned faces,bool clockwise,bool quad,int w=4096) {
            v.write(io+0x4a4,0x1f0000 | faces);
            v.write(io+0x500,quad);
            vertex(x,8,4096,red,0,0,0);
            int dx = w==4096 ? 1 : 120, dy = w==4096 ? 1 : 400;
            auto right = [&] { vertex(x,8,w,green,0,dx,0); };
            auto up = [&] { vertex(x,8,4096,green,0,0,dy); };
            if (clockwise) up(); else right();
            if (quad) vertex(x,8,4096,green,0,dx,dy);
            if (clockwise) right(); else up();
            v.write(io+0x504,0);
        };
        tiny(32,0x80,false,false);
        tiny(33,0x40,false,false);
        tiny(34,0x40,true,true);
        tiny(35,0x80,true,true);
        tiny(36,0,false,false);
        tiny(37,0x80,false,false,6208); // unequal W, inexact projection
        tiny(38,0x40,false,false,6208);
        // Back only. True orientation is positive, but the two vectors
        // truncate to (8,2) and (5,1), incorrectly suggesting a back.
        v.write(io+0x500,0);
        vertex(42,8,4096,red,0,0,0);
        vertex(42,8,4096,red,0,2,2);
        vertex(42,8,6208,red,0,2,3);
        v.write(io+0x504,0);
        v.write(io+0x4a4,0x1f0080);
        v.write(io+0x500,2); // both triangles face forward in strip order
        for (int i=0; i<4; ++i)
            vertex(40,8,4096,red,0,(i&1)*64,(i>>1)*256);
        v.write(io+0x504,0);
        v.write(io+0x500,0); // no defined winding
        for (int i=0; i<3; ++i)
            vertex(41,8,4096,red,0,i*16,i*32);
        v.write(io+0x504,0);
        v.write(io+0x4a4,0x1f00c0);
        // A collapsed first or last triangle of a longer, collinear
        // quad cannot allocate a stray point for the whole polygon.
        for (int wide : {1,3}) {
            v.write(io+0x500,1);
            for (int i=0; i<4; ++i)
                vertex(i==wide ? 36 : 28,8,4096,red,0,0,0);
            v.write(io+0x504,0);
        }
        // An ordinary triangle covering a single center still bypasses
        // the W cutoff, even when every vertex is farther away.
        v.write(io+0x500,0);
        vertex(25,9,8192,green,0,0,0);
        vertex(24,9,8192,green,0,0,0);
        vertex(25,8,8192,green,0,0,0);
        v.write(io+0x504,0);
        for (int i=0; i<3000; ++i) v.step();
        v.expect(io+0x600,0x06000000);
        v.expect(io+0x604,0x001e000a);
        v.write(io+0x540,2); // Z first, W in the next list
        while (v.clock%2130) v.step();
        v.clock=191*2130;
        while (v.clock<192*2130) v.step();
        auto near_dot = [](unsigned x) { return x==4 || x==32 || x==34 || x==37 || x==40; };
        v.frame("single dots",[=](unsigned x,unsigned y) {
            if (y!=8) return blue;
            return x==24 ? green : near_dot(x) || x==12 || x==16 || x==20 ? red : blue;
        },16);
        // Eligibility uses all vertices. Depth uses only the first.
        v.write(io+0x354,pass ? 12 : 0x5000);
        v.frame("single dot depth",[=](unsigned x,unsigned y) {
            return near_dot(x) && y==8 ? red : blue;
        },16);
    }
    v.expect(io+0x60,1);
}

static void w_buffer(Video& v) {
    // The projected XY corners coincide. W = 1 + z and projected Z
    // is -z/W, so Z buffering puts the most distant W in front.
    auto projection = [&](int scale) {
        v.write(io+0x440,0);
        for (int i=0; i<16; ++i)
            v.write(io+0x458,i==10 ? -scale : i%5==0 || i==11 ? scale : 0);
    };
    auto quad = [&](unsigned rgb,int l,int r) {
        v.write(io+0x500,1);
        v.write(io+0x480,rgb);
        auto vertex = [&](int x,int y,int w) {
            v.write(io+0x488,x>0 ? 16*16 : 0);
            v.write(io+0x48c,(uint32_t(y*w)<<16)|uint16_t(x*w));
            v.write(io+0x48c,uint16_t(w-4096));
        };
        vertex(-1,1,l); vertex(-1,-1,l);
        vertex(1,-1,r); vertex(1,1,r);
        v.write(io+0x504,0);
    };
    auto swap = [&](unsigned count,unsigned next) {
        for (int i=0; i<1800; ++i) v.step();
        v.expect(io+0x600,0x06000000);
        v.expect(io+0x604,(count*4<<16)|count);
        v.write(io+0x540,next);
        while (v.clock%2130) v.step();
        v.clock=191*2130;
        while (v.clock<192*2130) v.step();
    };
    v.reset();
    v.write(power,0x820f);
    v.write(io,0x10108);
    v.write(pal,blue);
    v.write(io+0x580,0xbf3fb000); // upper-left 64x16
    v.write(io+0x4a4,0x1f00c0);
    projection(4096);
    for (unsigned pass=0; pass<3; ++pass) {
        v.write(io+0x354,0x7fff);
        quad(red,8192,8192);
        quad(green,4096,16384);
        swap(2,pass==1 ? 0 : 2);
        // 1/W = 1 - 3*(x+1/2)/256 crosses 1/2 after column 42.
        // Bit 1 of SWAP_BUFFERS belongs to the following list.
        v.frame("Z/W crossover",[=](unsigned x,unsigned) {
            return x>=64 ? blue : (x<43)==(pass==1) ? green : red;
        },16);
        if (pass==1) {
            // Keep the front list and change only the rear depth. 12
            // in 12.3 units is 1.5, crossed between columns 27 and 28.
            v.write(io+0x354,12);
            v.frame("W and rear plane",[](unsigned x,unsigned) {
                return x<28 ? green : blue;
            },16);
        }
    }
    // Reset starts in Z mode. The third swap above selects W for this
    // list. Keep W selected through the texture test below.
    auto depth_pair = [&](const char* label,int plane,int l,int r) {
        for (bool green_first : {false,true}) {
            if (green_first) quad(green,l,r);
            quad(red,plane,plane);
            if (!green_first) quad(green,l,r);
            swap(2,2);
            v.frame(label,[=](unsigned x,unsigned) {
                if (x>=64) return blue;
                // Interpolate 1/W at the pixel center, then compare by
                // cross multiplication. A true tie keeps the first face.
                int64_t u = 2*x+1;
                int64_t ramp = 128LL*l*r;
                int64_t flat = plane*((128-u)*r+u*l);
                return ramp<flat || (ramp==flat && green_first) ? green : red;
            },16);
            v.expect(io+0x60,0); // no missed row or list overflow
        }
    };
    // Homogeneous scaling keeps XY and depth order unchanged. At 2x
    // the old 15-bit depths differ (17 and 16), at 1x both become 8.
    projection(8192);
    depth_pair("scaled W control",4352,4096,4096);
    projection(4096);
    depth_pair("near W planes",4352,4096,4096);
    depth_pair("one W unit",4353,4352,4352);
    depth_pair("equal W planes",4353,4353,4353);
    // All three values share the same high 15 bits. The harmonic mean
    // is exactly 4320, placing the crossover between columns 31 and 32
    // with more than three W units of margin at either nearest center.
    depth_pair("near W crossover",4320,4104,4560);

    // Perspective-correct U and W use the same denominator. Check
    // both decisions together on a gradient cut off at W = 2.
    v.write(banks,0x80);
    for (unsigned n=0; n<8; n+=2)
        v.write(lcdc+2*n,(0x8000|green|n)|((0x8000|green|(n+1))<<16));
    v.write(banks,0x83);
    v.write(io+0x60,1);
    v.write(io+0x4a8,7u<<26);
    quad(0x7fff,4096,16384);
    swap(1,2);
    v.write(io+0x354,16);
    v.frame("W and texture",[](unsigned x,unsigned) {
        return x<43 ? green | (16*(2*x+1)/(512-3*(2*x+1))) : blue;
    },16);
    v.write(io+0x60,0);
    v.write(io+0x4a8,0);
    // A uniform W at the top of the usable range, then beyond it.
    for (unsigned scale : {2048u,4096u}) {
        projection(scale*4096);
        quad(red,4096,4096);
        swap(1,2);
        v.write(io+0x354,0x4001);
        v.frame("W range",[=](unsigned x,unsigned) {
            return x<64 && scale==2048 ? red : blue;
        },16);
        v.write(io+0x354,0x4000);
        v.frame("W strict comparison",[](unsigned,unsigned) { return blue; },16);
    }
    // A flat plane at W = 3584 has depth 0x7000 everywhere. Rounding
    // reciprocal weights separately used to punch holes even with the
    // rear plane two depth units behind it.
    projection(3584*4096);
    quad(red,4096,4096);
    swap(1,2);
    v.write(io+0x354,0x7002);
    v.frame("flat W in front",[](unsigned x,unsigned) {
        return x<64 ? red : blue;
    },16);
    v.write(io+0x354,0x7000);
    v.frame("flat W at rear",[](unsigned,unsigned) { return blue; },16);
    v.expect(io+0x60,0);

    // Two disjoint quads with the same Y bounds retire in submission
    // order. The second SETUP must not change the first quad's last
    // depth bits, even when the alpha test rejects the second quad.
    // Flat W = 3584 is one unit in front of the rear in 12.3 format.
    // For the ramp, W = 2048 / (1 - (x + 1/2)/128) crosses it at 55.
    projection(2048*4096);
    v.write(io+0x60,4);
    v.write(io+0x340,1);
    v.write(io+0x354,0x7001);
    for (bool reject : {false,true}) for (bool ramp_first : {true,false}) {
        for (unsigned side=0; side<2; ++side) {
            v.write(io+0x580,side ? 0xbf7fb040 : 0xbf3fb000);
            v.write(io+0x4a4,side && reject ? 0x0100c0 : 0x1f00c0);
            if ((side==0)==ramp_first) quad(green,4096,8192);
            else quad(red,7168,7168);
        }
        swap(2,2);
        v.frame(reject ? "W transition to rejected quad" : "W transition",[=](unsigned x,unsigned) {
            if (x>=128 || (reject && x>=64)) return blue;
            if ((x<64)==ramp_first) return x%64<55 ? green : blue;
            return red;
        },16);
        v.expect(io+0x60,4);
    }
    v.write(io+0x60,0);
    v.write(io+0x340,0);

    // Both halves of this narrow rectangle include samples whose
    // nearest exterior edge belongs to the other triangle. W varies
    // from 1 to 4, crossing 2 after the third column.
    projection(4096);
    v.write(io+0x580,0xb907ae04); // X 4..7, Y 6..17
    v.write(io+0x4a4,0xc0); // wireframe
    quad(red,4096,16384);
    swap(1,2);
    for (unsigned limit : {0x7fffu,16u}) {
        v.write(io+0x354,limit);
        v.frame("narrow W wireframe",[=](unsigned x,unsigned y) {
            if (x<4 || x>7 || y<6 || y>17 || (limit==16 && x==7)) return blue;
            return x==4 || x==7 || y==6 || y==17 ? red : blue;
        },19);
    }
}

static void stack_status(Video& v) {
    constexpr uint32_t fifo = io+0x400, gxstat = io+0x600;
    constexpr uint32_t idle = 0x06000000, active = 0x0e000000, queued = 0x0a010000;
    constexpr uint32_t busy = 1u<<14, level = 1u<<8, projection = 1u<<13;
    auto polls = [&](unsigned n, uint32_t expected) {
        while (n--) v.expect(gxstat,expected);
    };
    v.reset();
    v.write(power,0x820f);
    v.write(io+0x440,2); // modelview
    v.write(io+0x454,0); // IDENTITY occupies the matrix unit
    v.write(io+0x444,0); // PUSH must report busy even with the old depth
    polls(18,queued|busy); // LOAD, 16 CLIP enables, then dispatch
    polls(16,active|busy|level);
    v.expect(gxstat,idle|level);

    // STORE and RESTORE use the same datapath without moving the stack.
    for (bool restore : {false,true}) {
        v.write(io+(restore ? 0x450 : 0x44c),3);
        v.expect(gxstat,queued|level);
        polls(restore ? 32 : 16,active|level);
        v.expect(gxstat,idle|level);
    }

    // Replace the last FIFO word with PUSH on the edge accepting POP.
    // Check the handoff between operations, including paused clocks.
    v.write(io+0x448,1);
    v.write(io+0x444,0);
    polls(31,queued|busy);
    for (int i=0; i<5; ++i) v.step(false);
    v.expect(gxstat,queued|busy);
    for (int i=0; i<5; ++i) v.step(false);
    v.expect(gxstat,queued|busy);
    polls(16,active|busy|level);
    v.write(fifo,0x12);
    v.write(fifo,1);
    v.expect(gxstat,queued|busy|level);
    polls(32,active|busy);
    v.expect(gxstat,idle);

    // A complete packed PUSH has no parameter. Poll before expansion,
    // and again after dispatch to the single projection stack slot.
    v.write(io+0x440,0);
    v.write(fifo,0x11);
    v.expect(gxstat,active|busy);
    v.expect(gxstat,queued|busy);
    v.expect(gxstat,idle|projection);
    v.write(io+0x448,1);
    v.expect(gxstat,queued|busy|projection);
    polls(17,active|busy);
    v.expect(gxstat,idle);
    v.write(fifo,0x00110015); // IDENTITY, NOP, PUSH
    v.expect(gxstat,active|busy);
    v.expect(gxstat,queued|busy);
    v.expect(gxstat,active|busy);
    polls(17,queued|busy);
    v.expect(gxstat,idle|projection);

    // A packed PUSH cannot execute until TRANSLATE has all three
    // arguments. Hold the queue behind SWAP_BUFFERS to isolate issue.
    v.reset();
    v.write(power,0x820f);
    v.write(io+0x540,0);
    v.write(fifo,0x111c);
    v.expect(gxstat,active);
    v.write(fifo,0);
    v.expect(gxstat,queued);
    v.write(fifo,0);
    v.expect(gxstat,0x0a020000);
    v.write(fifo,0);
    v.expect(gxstat,0x0a030000|busy); // before PUSH expansion
    v.expect(gxstat,0x0a040000|busy);

    // Fill every slot with alternating PUSH and POP behind SWAP_BUFFERS.
    // Full must neither wrap the pending count nor accept a 257th word.
    v.reset();
    v.write(power,0x820f);
    v.write(io+0x440,2);
    v.write(io+0x540,0);
    for (int i=0; i<128; ++i) {
        v.write(io+0x444,0);
        v.write(io+0x448,1);
    }
    v.clock = 192*2130-1;
    v.expect(gxstat,0x09000000|busy);
    v.write(io+0x480,red); // stalls on full until the first PUSH drains
    v.expect(gxstat,0x09000000|busy|level);
    for (int i=0; i<128*(17+33)-3; ++i) v.step();
    v.expect(gxstat,queued); // COLOR alone must not hold the busy flag
    v.expect(gxstat,idle);

    v.write(io+0x444,0);
    v.write(io+0x448,1);
    v.expect(gxstat,queued|busy|level);
    v.reset(); // cancel both an active and a queued transfer
    v.write(power,0x820f);
    v.expect(gxstat,idle);
}

static void geometry(Video& v) {
    constexpr uint32_t fifo = io+0x400, gxstat = io+0x600;
    v.reset();
    v.write(power,0x820f);
    v.write(io,0x10108);
    v.write(pal,blue);
    v.write(io+0x354,0x7fff);
    v.write(io+0x350,0); // Transparent rear plane over the blue backdrop.
    v.write(gxstat,0x80000000);
    check(v.dut.gx_irq && v.dut.gx_request, "empty FIFO IRQ and DMA threshold");
    v.write(gxstat,0);
    check(!v.dut.gx_irq, "disable GX IRQ");
    auto wait = [&](int n) { while (n-- > 0) v.step(); };

    // Packed mode, push, identity, translation. Check the actual matrix,
    // a transformed position and the restored stack through their registers.
    v.write(fifo,0x1c151110);
    v.write(fifo,2);
    v.write(fifo,1024);
    v.write(fifo,-256u);
    v.write(fifo,0);
    v.write(io+0x5c4,0x01000010);
    v.write(io+0x5c4,0x0200);
    wait(256);
    v.expect(gxstat,0x06000100);
    v.expect(io+0x670,1024);
    v.expect(io+0x674,-256u);
    v.expect(io+0x620,1040);
    v.expect(io+0x624,0);
    v.expect(io+0x628,512);
    v.expect(io+0x62c,4096);
    v.write(io+0x448,1);
    wait(128);
    v.expect(gxstat,0x06000000);
    v.expect(io+0x670,0);
    v.expect(io+0x674,0);
    v.expect(io+0x680,4096);
    v.expect(io+0x690,4096);
    v.expect(io+0x6a0,4096);
    v.write(io+0x580,0xbfff0000);
    v.write(io+0x4a4,0x1f00c0); // opaque, both faces
    auto vert = [&](int x, int y, int z){
        v.write(io+0x48c,(uint32_t(y)<<16)|uint16_t(x));
        v.write(io+0x48c,uint16_t(z));
    };
    v.write(io+0x500,1); // quad
    v.write(io+0x480,red);
    vert(-2048,2048,0);
    vert(-2048,-2048,0);
    vert(2048,-2048,0);
    vert(2048,2048,0);
    v.write(io+0x504,0);

    // One closer right triangle followed by the same, farther away.
    v.write(io+0x500,0);
    for (unsigned n = 0; n < 2; ++n) {
        v.write(io+0x480,n ? 0x7fff : green);
        vert(-2048,2048,n ? 2048 : -2048);
        vert(-2048,-2048,n ? 2048 : -2048);
        vert(2048,2048,n ? 2048 : -2048);
    }
    v.write(io+0x504,0);
    wait(1024);
    v.expect(io+0x604,0x000a0003);
    v.write(io+0x540,0);
    wait(4);
    v.expect(gxstat,0x0e000000);
    // Geometry is blocked until VBlank. Fill every slot and check the
    // exact threshold and the unaccepted 257th write.
    for (unsigned i = 0; i < 256; ++i) {
        v.write(io+0x480,red);
        check(bool(v.dut.gx_request) == (i+1 < 128), "GX DMA threshold");
    }
    v.expect(gxstat,0x09000000);
    v.dut.valid = 1;
    v.dut.addr = io+0x480;
    v.dut.wstrb = 15;
    v.step(false);
    check(!v.dut.ready, "full geometry queue must stall");
    v.dut.valid = 0;
    while (v.clock < 192*2130) v.step();
    wait(260);
    v.expect(gxstat,0x06000000);
    v.expect(io+0x604,0);
    v.frame("depth",[](unsigned x, unsigned y) {
        if (x<64 || x>=192 || y<48 || y>=144) return blue;
        return (2*(x-64)+1)*3 + (2*(y-48)+1)*4 < 768 ? green : red;
    });
    v.expect(io+0x60,0);

    // GXFIFO color / VTX_10 pairs. Draw a Gouraud-shaded triangle over
    // an opaque rear plane. Compare against geometric barycentric weights.
    v.write(io+0x350,0x1f0000);
    v.write(io+0x500,0);
    auto packed_vertex = [](int x, int y) { return (x & 1023) | ((y & 1023)<<10); };
    v.write(fifo,0x24202420);
    v.write(fifo,red);
    v.write(fifo,packed_vertex(-32,32));
    v.write(fifo,green);
    v.write(fifo,packed_vertex(-32,-32));
    v.write(fifo,0x2420);
    v.write(fifo,blue);
    v.write(fifo,packed_vertex(32,32));
    v.write(io+0x540,0);
    wait(256);
    v.expect(io+0x604,0x00030001);
    while (v.clock != 192*2130) v.step();
    while (v.clock) v.step();
    unsigned checked = 0;
    for (unsigned i=0; i<192*2130; i++) {
        v.step();
        if (!v.dut.pixel_valid) continue;
        ++checked;
        int x = v.dut.pixel_x, y = v.dut.pixel_y;
        int u = (2*(x-64)+1)*3, w = (2*(y-48)+1)*4;
        if (u < 0 || w < 0 || u+w >= 768) {
            check(!v.dut.top_rgb, "opaque black rear plane");
            continue;
        }
        int weights[] = {768-u-w, w, u};
        for (int n=0; n<3; ++n) {
            int want = (weights[n]*31+384)/768;
            int got = (v.dut.top_rgb>>(5*n)) & 31;
            check(got >= want-1 && got <= want+1, "interpolated triangle color");
        }
    }
    check(checked == 256*192, "short geometry frame");
}

static void lighting(Video& v) {
    v.reset();
    v.write(power,0x820f);
    v.write(io,0x10108);
    v.write(pal,blue);
    v.write(io+0x354,0x7fff);
    v.write(io+0x350,0);
    auto rgb = [](unsigned r, unsigned g, unsigned b) { return r | (g<<5) | (b<<10); };
    auto vec = [](int x, int y, int z) {
        return (x&1023) | ((y&1023)<<10) | ((z&1023)<<20);
    };
    auto light = [&](unsigned id, unsigned direction, unsigned color) {
        v.write(io+0x4c8,(id<<30)|direction);
        v.write(io+0x4cc,(id<<30)|color);
    };
    // One 16x16 viewport per case. Check the actual RGB pixels after swap.
    unsigned colors[16] = {}, count = 0;
    auto begin = [&](unsigned mask) {
        unsigned x = count*16;
        v.write(io+0x580,0xbf00b000u|((x+15)<<16)|x);
        v.write(io+0x4a4,0x1f00c0|mask);
        v.write(io+0x500,1);
    };
    auto vertex = [&](int x, int y) {
        v.write(io+0x48c,(uint32_t(y)<<16)|uint16_t(x));
        v.write(io+0x48c,0);
    };
    auto finish = [&](unsigned color) {
        vertex(-4096,4096); vertex(-4096,-4096);
        vertex(4096,-4096); vertex(4096,4096);
        v.write(io+0x504,0);
        colors[count++] = color;
    };

    // With no enabled lights NORMAL selects emission. A material change
    // leaves that result alone unless DIF_AMB requests an immediate color.
    v.write(io+0x4c4,0x12340000);
    begin(0);
    v.write(io+0x480,red);
    v.write(io+0x484,vec(0,0,511));
    v.write(io+0x4c4,0);
    finish(0x1234);
    begin(0);
    v.write(io+0x4c0,0x8000|green);
    finish(green);

    // Separate diffuse, ambient and specular into R,G,B. Front facing
    // gives diffuse 1/4, specular (3/8)^2. The reverse gets ambient only.
    light(0,vec(0,0,-256),rgb(16,16,16));
    v.write(io+0x4c0,16|(16<<21));
    v.write(io+0x4c4,(16<<10)|(1<<16));
    begin(1);
    v.write(io+0x484,vec(0,0,256));
    finish(rgb(3,8,1));
    begin(1);
    v.write(io+0x484,vec(0,0,-256));
    finish(rgb(1,8,0));
    // Packed SHININESS followed by SPE_EMI. Entry 18 replaces (3/8)^2
    // with 192/256. All other bytes in the lookup table are zero.
    v.write(io+0x400,0x3134);
    for (unsigned i=0; i<32; ++i) v.write(io+0x400,i==4 ? 0x00c00000 : 0);
    v.write(io+0x400,(16<<10)|(1<<16)|0x8000);
    begin(1);
    v.write(io+0x484,vec(0,0,256));
    finish(rgb(3,8,6));

    light(0,vec(-256,0,0),rgb(8,0,0));
    light(1,vec(0,-256,0),rgb(0,16,0));
    light(2,vec(0,0,-256),rgb(0,0,24));
    light(3,vec(0,0,-256),rgb(16,16,16));
    v.write(io+0x4c0,rgb(16,16,16));
    v.write(io+0x4c4,0);
    begin(15);
    v.write(io+0x4a4,0x1f00ca); // held until the next BEGIN
    v.write(io+0x484,vec(256,256,256));
    finish(rgb(3,4,5));
    begin(10);
    v.write(io+0x484,vec(256,256,-256)); // only light 1 faces the normal
    finish(rgb(0,2,0));
    v.write(io+0x4c0,rgb(16,16,16)<<16);
    v.write(io+0x4c4,rgb(21,3,5)<<16);
    begin(15);
    v.write(io+0x484,vec(0,0,256));
    finish(rgb(31,19,25)); // red saturates independently

    // Map X to Y, with translation that must affect neither vector.
    auto rotate = [&] {
        v.write(io+0x440,2);
        for (int n : {0,4096,0,-4096,0,0,0,0,4096,1024,-512,512})
            v.write(io+0x45c,n);
    };
    rotate();
    light(0,vec(-256,0,0),16);
    v.write(io+0x454,0); // light stays in eye space after MTX_IDENTITY
    v.write(io+0x4c0,16);
    v.write(io+0x4c4,0);
    begin(1);
    v.write(io+0x484,vec(0,256,0));
    finish(2);
    rotate();
    for (int i=0; i<3; ++i) v.write(io+0x46c,2048); // scale is position-only
    v.write(io+0x440,1);
    v.write(io+0x454,0);
    begin(1);
    v.write(io+0x484,vec(256,0,0));
    finish(2);
    begin(1);
    v.write(io+0x484,vec(-256,0,0));
    vertex(-4096,4096); vertex(-4096,-4096);
    v.write(io+0x484,vec(256,0,0));
    vertex(4096,-4096); vertex(4096,4096);
    v.write(io+0x504,0);
    ++count;
    for (int i=0; i<8000; ++i) {
        if (i%13 == 0) v.step(false);
        v.step();
    }
    v.expect(io+0x600,0x06000000);
    v.expect(io+0x604,(count*4<<16)|count);
    v.write(io+0x540,0);
    while (v.clock%2130) v.step();
    v.clock = 191*2130;
    while (v.clock < 192*2130) v.step();
    v.frame("lighting",[&](unsigned x,unsigned y) {
        if (x>=count*16 || y>=16) return blue;
        if (x/16==count-1) return (2*(2*(x%16)+1)+16)/32;
        return colors[x/16];
    },18);
    v.expect(io+0x60,0);
}

static void antialias(Video& v) {
    auto scene = [&] {
        v.reset();
        v.write(power,0x820f);
        v.write(io,0x10108);
        v.write(pal,blue);
        v.write(io+0x350,0x1f0000|green);
        v.write(io+0x354,0x7fff);
        v.write(io+0x580,0xbf1fa000); // top-left 32x32 viewport
    };
    auto face = [&](int height,unsigned attr,unsigned color,int z,bool quad=false,bool steep=false) {
        v.write(io+0x4a4,attr|0xc0);
        v.write(io+0x500,quad);
        v.write(io+0x480,color);
        auto vertex = [&](int x,int y) {
            if (steep) std::swap(x,y);
            else if (height==32) x=32-x; // Include exact diagonal ties.
            v.write(io+0x48c,(uint32_t((16-y)*256)<<16)|uint16_t((x-16)*256));
            v.write(io+0x48c,uint16_t(z));
        };
        vertex(0,0); vertex(0,height); vertex(32,height);
        if (quad) vertex(32,0);
        v.write(io+0x504,0);
    };
    auto draw = [&] {
        for (int i=0; i<1000; i++) v.step();
        v.write(io+0x540,0);
        while (v.clock%2130) v.step();
        v.clock = 191*2130;
        while (v.clock<192*2130) v.step();
    };
    // These edges rise by h/32 per pixel. At each column the height
    // below the crossing, in 32nds, is the foreground blend weight.
    // The rear and foreground share ID zero. Check all four row slots,
    // a tie, the saturation point, and switching AA on and back off.
    for (unsigned h : {2u,8u,16u,32u}) for (bool steep : {false,true}) {
        scene();
        face(h,0x1f0000,red,0,false,steep);
        draw();
        for (bool aa : {true,false}) {
            v.write(io+0x60,aa ? 16 : 0);
            v.frame("AA ramp",[=](unsigned x,unsigned y) {
                if (steep) std::swap(x,y);
                if (y>=h || x>=32) return green;
                if (h==32 && !steep) x=31-x;
                int width = int(32*(y+1))-int(h*(2*x+1)/2);
                if (width<16) return green;
                if (width>=32 || !aa) return red;
                return unsigned(width-1)|unsigned(31-width)<<5;
            },steep ? 33 : h+1);
        }
    }
    // A three-quarter red edge over empty 3D space carries unchanged
    // red and alpha 23 into BG0. A green rear with alpha 15 produces
    // RGB (23,7,0) and alpha 27 before blending with the blue backdrop.
    scene();
    face(16,0x091f0000,red,0);
    draw();
    v.write(io+0x60,16);
    v.write(io+0x50,0x2041);
    v.write(banks,0x80);
    for (bool partial : {false,true}) {
        if (partial) v.write(io+0x64,0x81000000); // Capture raw GX into bank A.
        v.write(io+0x350,green|(partial ? 0x0f0000 : 0));
        v.frame("AA over 2D",[=](unsigned x,unsigned y) {
            if (y>=16 || x>2*y) return partial ? (15u<<5)|(15u<<10) : blue;
            if (x<2*y) return red;
            return partial ? 20u|(6u<<5)|(3u<<10) : 23u|(7u<<10);
        },18);
    }
    for (unsigned y=0; y<16; y++)
        v.expect(lcdc+256*y+4*y,((0x8000|green)<<16)|0x8000|(7<<5)|23);
    // A previous blue polygon, not the clear color, must contribute
    // to the edge. Marked edges use half coverage including flat sides.
    scene();
    face(16,0x011f0000,blue,0,true);
    face(16,0x091f0000,red,-2048);
    draw();
    v.write(io+0x330,green<<16,12);
    for (bool marked : {false,true}) {
        v.write(io+0x60,marked ? 0x30 : 0x10);
        v.frame("AA over 3D",[=](unsigned x,unsigned y) {
            if (y>=16 || x>=32) return green;
            if (x>2*y) {
                if (marked && (y==0 || y==15 || x==31)) return 15u<<5;
                return blue;
            }
            if (marked && (!x || y==15 || x+1>=2*y)) return (15u<<5)|(15u<<10);
            return x==2*y ? 23u|(7u<<10) : red;
        },18);
    }
    // The projected depth changes by 0x200 per column. A deeper
    // sample on the same sloped surface must not expose the green
    // rear along the shared diagonal, regardless of vertex winding.
    for (int slope : {1,-1,0}) for (bool reverse : {false,true})
        for (unsigned primitive : {0u,1u,2u}) {
            scene();
            v.write(io+0x4a4,0x1f00c0); // Same polygon ID as the rear.
            v.write(io+0x500,primitive);
            v.write(io+0x480,red);
            auto vertex = [&](int x,int y) {
                if (reverse) std::swap(x,y);
                v.write(io+0x48c,(uint32_t((16-y)*256)<<16)|uint16_t((x-16)*256));
                v.write(io+0x48c,uint16_t(slope*(x-16)*128));
            };
            if (primitive==2) {
                vertex(32,0); vertex(32,32); vertex(0,0); vertex(0,32);
            } else {
                vertex(0,0); vertex(32,0); vertex(32,32);
                if (!primitive) { vertex(0,0); vertex(32,32); }
                vertex(0,32);
            }
            v.write(io+0x504,0);
            draw();
            for (bool aa : {false,true}) {
                v.write(io+0x60,aa ? 16 : 0);
                const auto label = "AA joined faces " + std::to_string(primitive) +
                    (reverse ? " reversed" : "") + " slope " + std::to_string(slope) +
                    (aa ? " enabled" : " disabled");
                v.frame(label.c_str(),[=](unsigned x,unsigned y) {
                    if (x>=32 || y>=32) return green;
                    // Only the two endpoints also touch the rear.
                    if (aa && primitive!=1 && x==y && (x==0 || x==31))
                        return 15u|(15u<<5);
                    return red;
                },33);
            }
        }
    // Fan diagonals and translucent surfaces must never fade.
    scene();
    face(16,0x011f0000,blue,0,true);
    draw();
    v.write(io+0x60,16);
    v.frame("AA quad",[](unsigned x,unsigned y) {
        return y<16 && x<32 ? blue : green;
    },18);
    scene();
    face(16,0x011f0000,blue,0,true);
    face(16,0x3f0f0000,red,-2048);
    draw();
    v.write(io+0x60,0x18);
    v.frame("AA exclusion",[](unsigned x,unsigned y) {
        if (y>=16 || x>=32) return green;
        return x<=2*y ? 15u|(15u<<10) : blue;
    },18);
    // An A3I5 texel with alpha 31 still belongs to a translucent
    // polygon in modulation mode. Decal ignores the texel's alpha.
    for (bool decal : {false,true}) {
        scene();
        v.write(banks,0x80);
        v.write(banks+4,0x80);
        v.write(lcdc,0xe0e0e0e0);
        v.write(lcdc+0x80000,red);
        v.write(banks,0x83);
        v.write(banks+4,0x83);
        v.write(io+0x60,0x11);
        v.write(io+0x4a8,1u<<26);
        face(16,decal ? 0x1f0010 : 0x1f0000,0x7fff,0);
        draw();
        v.frame("AA A3I5",[=](unsigned x,unsigned y) {
            if (y>=16 || x>2*y) return green;
            return decal && x==2*y ? 23u|(7u<<5) : red;
        },18);
    }
}

static void effects(Video& v) {
    auto scene = [&] {
        v.reset();
        v.write(power,0x820f);
        v.write(io,0x10108);
        v.write(pal,blue);
        v.write(io+0x350,0);
        v.write(io+0x354,0x7fff);
        v.write(io+0x580,0xbf1fa800); // top-left 32x24 viewport
    };
    auto vertex = [&](int x,int y,int z) {
        v.write(io+0x48c,(uint32_t((12-y)*4096/12)<<16)|uint16_t((x-16)*256));
        v.write(io+0x48c,uint16_t((z-0x4000)/4));
    };
    auto rect = [&](unsigned attr,unsigned rgb,int left,int right,int top,int bottom,int z,
                    unsigned faces=0xc0) {
        v.write(io+0x4a4,attr|faces);
        v.write(io+0x500,1);
        v.write(io+0x480,rgb);
        vertex(left,top,z); vertex(left,bottom,z);
        vertex(right,bottom,z); vertex(right,top,z);
        v.write(io+0x504,0);
    };
    auto draw = [&](unsigned quads,unsigned next_order = 0) {
        for (unsigned i=0; i<2000; i++) {
            if (i%37 == 0) v.step(false);
            v.step();
        }
        v.expect(io+0x600,0x06000000);
        v.expect(io+0x604,(quads*4<<16)|quads);
        v.write(io+0x540,next_order);
        while (v.clock%2130) v.step();
        v.clock = 191*2130;
        while (v.clock<192*2130) v.step();
    };

    // Slot 2 supplies rear RGB/alpha, slot 3 supplies depth/fog. The
    // image ignores the viewport. An odd X scroll swaps the halfwords
    // and both axes wrap through 255. Slot 0 still textures the front.
    scene();
    v.write(banks,0x00808080);
    auto bitmap = [](unsigned x,unsigned y) {
        return ((x^y)&1 ? 0x8000u : 0u) | ((x+1)&255) | ((y&127)<<8);
    };
    auto depth = [](unsigned x,unsigned y) {
        return ((x^y)&2 ? 0x5000u : 0x3000u) | ((x^y)&4 ? 0x8000u : 0u);
    };
    for (unsigned y=0;y<256;y++) for (unsigned x=0;x<256;x+=2) {
        unsigned p = lcdc+2*(y*256+x);
        v.write(p,bitmap(x,y)|(bitmap(x+1,y)<<16));
        v.write(p+0x20000,depth(x,y)|(depth(x+1,y)<<16));
    }
    v.write(lcdc+0x40000,0x8000|green);
    v.write(banks,0x00839b93);
    v.write(io+0x350,0x091f0000|red);
    v.write(io+0x354,0xfe000000,8);
    v.write(io+0x354,0x00fd0000,4);
    v.write(io+0x354,0x1000,3);
    v.write(io+0x60,0x4000);
    auto image = [&](unsigned x,unsigned y,bool polygons) {
        auto u=(x+253)&255,t=(y+254)&255;
        unsigned d=depth(u,t),rgb=bitmap(u,t);
        if (polygons && x<32 && y<24 && (d&32767)>0x4000) return green;
        if (polygons && (d&0x8000)) return green|red;
        return rgb&0x8000 ? rgb&32767 : blue;
    };
    v.frame("rear bitmap scroll",[&](unsigned x,unsigned y) { return image(x,y,false); });
    v.write(io+0x358,(31u<<16)|green|red);
    for (int i=0;i<8;i++) v.write(io+0x360+4*i,0x7f7f7f7f);
    v.write(io+0x330,blue<<16);
    v.write(io+0x60,0x40a1); // edge marking, fog and texturing
    v.write(io+0x4a8,7u<<26);
    rect(0x091f0000,0x7fff,0,32,0,24,0x4000);
    draw(1);
    // Edge marking must see the same polygon ID in both modes.
    v.frame("rear bitmap depth and fog",[&](unsigned x,unsigned y) { return image(x,y,true); },26);
    v.write(io+0x60,1);
    v.frame("rear register depth",[](unsigned,unsigned) { return red; },26);

    for (unsigned aa : {0u, 16u}) {
        // Leave opaque geometry and an opaque rear in the first two slots.
        scene();
        v.write(io+0x350,0x1f0000|green);
        rect(0x091f0000,red,8,24,0,6,0x4000);
        draw(1);
        v.frame("before GX reset",[](unsigned x,unsigned) {
            return x>=8 && x<24 ? red : green;
        },2);

        // Restart at line zero without the two prefill lines in frame().
        // Ignore the columns being configured. The new rear starts on row 2.
        scene();
        v.write(io+0x350,0x1f0000|red|green);
        v.write(io+0x330,red<<16,12);
        v.write(io+0x60,0x20|aa);
        unsigned count=0;
        while (v.clock<4*2130) {
            if (v.clock%43==5) { v.step(false); v.step(false); }
            v.step();
            if (!v.dut.pixel_valid || v.dut.pixel_x<8) continue;
            unsigned want = v.dut.pixel_y<2 ? blue : red|green;
            if (v.dut.top_rgb!=want)
                throw std::runtime_error("GX reset ("+std::to_string(v.dut.pixel_x)+","+
                    std::to_string(v.dut.pixel_y)+") got "+std::to_string(v.dut.top_rgb)+
                    " expected "+std::to_string(want));
            ++count;
        }
        check(count==4*(256-8),"GX reset pixel count");
    }

    // Vertex red interpolates from 0 to 31, one toon index per column.
    // Re-render this list with the texture enabled, then add highlights.
    scene();
    auto entry = [](unsigned i) { return i | ((31-i)<<5) | (((9*i+17)%32)<<10); };
    for (unsigned i=0; i<32; i+=2) {
        v.write(io+0x380+i*2,entry(i)|0x8000,3);
        v.write(io+0x380+i*2,(entry(i+1)|0x8000)<<16,12);
    }
    v.expect(io+0x380,0);
    constexpr unsigned texture = 3 | (18<<5) | (20<<10);
    v.write(banks,0x80);
    v.write(lcdc,texture|0x8000);
    v.write(banks,0x83);
    v.write(io+0x4a8,7u<<26);
    v.write(io+0x4a4,0x1f00e0);
    v.write(io+0x500,1);
    v.write(io+0x480,green);
    vertex(0,0,0x4000); vertex(0,24,0x4000);
    v.write(io+0x480,red|blue);
    vertex(32,24,0x4000); vertex(32,0,0x4000);
    v.write(io+0x504,0);
    draw(1);
    for (unsigned mode : {0u,1u,3u,2u}) {
        v.write(io+0x60,mode);
        v.frame("toon and highlight",[&](unsigned x,unsigned y) {
            if (x>=32 || y>=24) return blue;
            auto expand = [](unsigned c) { return c ? 2*c+1 : 0; };
            unsigned result = 0;
            for (int c=0; c<15; c+=5) {
                unsigned table = expand((entry(x)>>c)&31);
                unsigned light = mode&2 ? expand(x) : table;
                unsigned tex = mode&1 ? expand((texture>>c)&31) : 63;
                unsigned val = ((tex+1)*(light+1)-1)/64;
                if (mode&2) val += table;
                result |= (val>63 ? 31 : val/2)<<c;
            }
            return result;
        },26);
    }

    // A single translucent toon triangle covers all 32 pixels of row 0.
    // DRAW starts at 258. Change entry zero on the edge that resolves
    // column 15, then pause before the next pixel. The pending blend must
    // retain the old toon color and the blue destination exactly once.
    scene();
    v.write(io+0x60,8);
    v.write(io+0x350,0x1f0000|blue);
    v.write(io+0x380,red);
    v.write(io+0x4a4,0x010f00e0);
    v.write(io+0x500,0);
    v.write(io+0x480,0);
    vertex(0,0,0x4000); vertex(32,0,0x4000); vertex(16,24,0x4000);
    v.write(io+0x504,0);
    for (int i=0; i<500; ++i) v.step();
    v.expect(io+0x604,0x00030001);
    v.write(io+0x540,0);
    while (v.clock%2130) v.step();
    v.clock=191*2130;
    while (v.clock<192*2130) v.step();
    v.blank();
    while (v.clock%2130 < 258+15+17) v.step();
    v.write(io+0x380,green);
    for (int i=0; i<11; ++i) v.step(false);
    while (v.clock) v.step();
    unsigned dots=0;
    for (int i=0; i<2130; ++i) {
        v.step();
        if (!v.dut.pixel_valid) continue;
        unsigned expected = dots>=32 ? blue : (15u<<10) | (dots<16 ? 15u : 15u<<5);
        check(v.dut.pixel_x==dots && v.dut.top_rgb==expected, "toon update during blend");
        ++dots;
    }
    check(dots==256,"toon blend pixel count");

    // Eight depth bands. Test both sides of the density curve, the
    // clamped ends, the rear plane flag and an opaque fog-disabled face.
    scene();
    v.write(io+0x60,0x280); // interval = 0x100
    v.write(io+0x350,0x1fffff);
    v.write(io+0x358,green);
    v.write(io+0x358,31u<<16,4);
    v.write(io+0x35c,0x1000,3);
    v.write(io+0x360,0x40200000);
    v.write(io+0x360,0x6000,2);
    v.write(io+0x37c,0xff000000,8);
    v.expect(io+0x358,0);
    v.expect(io+0x360,0);
    const int z[] = {0xf00,0x1100,0x1180,0x1200,0x1240,0x1400,0x3000,0x3000};
    for (int i=0; i<8; i++) rect(i==7 ? 0x1f0000 : 0x1f8000,red,4*i,4*i+4,0,24,z[i]);
    draw(8);
    v.frame("fog depth bands",[](unsigned x,unsigned y) {
        if (x>=32 || y>=24) return green;
        constexpr unsigned density[] = {0,0,48,96,80,64,128,0};
        unsigned d = density[x/4];
        return (63*(128-d)/256) | ((63*d/256)<<5);
    },26);

    // Change the low density for x=15 on its center read, pause through
    // the right-neighbor fetch, then restore it on the consuming edge.
    // The neighbor x=16 has a different depth and must use the restore.
    v.blank();
    while (v.clock) v.step();
    while (v.clock<6*14) v.step();
    v.write(io+0x360,0,2);
    for (int i=0; i<11; ++i) v.step(false);
    v.write(io+0x360,0x6000,2);
    for (unsigned d : {96u,0u,80u}) {
        do v.step(); while (!v.dut.pixel_valid);
        unsigned want = (63*(128-d)/256) | ((63*d/256)<<5);
        check(v.dut.top_rgb==want,"fog center read, density write and pause");
    }

    v.write(io+0x60,0x2c0);
    v.write(io+0x358,0,4); // full fog makes the underlying BG visible
    v.frame("fog alpha only",[](unsigned x,unsigned y) {
        return x>=32 || y>=24 || x/4==6 ? blue : red;
    },26);
    v.write(io+0x60,0);
    v.frame("fog disabled",[](unsigned x,unsigned y) {
        return x>=32 || y>=24 ? 0x7fffu : red;
    },26);

    // Repeated translucent ID 7 is suppressed in the overlap. ID 8
    // participates in blending and clears fog where it touches ID 7.
    scene();
    v.write(io+0x60,0x88);
    v.write(io+0x350,0x1f8000);
    v.write(io+0x358,(31u<<16)|blue);
    v.write(io+0x37c,0x7f7f7f7f);
    rect(0x070f8000,red,0,24,0,24,0x4000);
    rect(0x070f0000,green,8,32,0,24,0x3000);
    rect(0x080f0000,green,12,20,0,24,0x2000);
    draw(3);
    for (unsigned rear_fog : {1u,0u}) {
        v.write(io+0x350,0x1f0000|(rear_fog<<15));
        v.frame("translucent ID and fog",[&](unsigned x,unsigned y) {
            if (x>=32 || y>=24) return rear_fog ? blue : 0u;
            if (x>=24) return 15u<<5;
            if (x>=12 && x<20) return (15u<<5)|7u;
            return rear_fog ? blue : 15u;
        },26);
    }

    // Two back faces share ID 9 at different depths. The two closer
    // faces touch at equal depth. Neither join may produce an outline.
    scene();
    v.write(io+0x60,0x20);
    v.write(io+0x350,63u<<24);
    v.write(io+0x330,red<<16,12);
    v.write(io+0x334,blue,3);
    v.write(io+0x338,green,3);
    v.expect(io+0x330,0);
    rect(0x091f0000,0x7fff,0,16,0,24,0x3000);
    rect(0x091f0000,0x7fff,16,32,0,24,0x3800);
    rect(0x201f0000,red|green,8,24,6,18,0x2000);
    rect(0x111f0000,red|green,4,8,6,18,0x2000);
    draw(4);
    v.frame("edge depth and ID",[](unsigned x,unsigned y) {
        if (x>=32 || y>=24) return blue;
        if (x==0 || x==31 || y==0 || y==23) return red;
        if (x<4 || x>=24 || y<6 || y>=18) return 0x7fffu;
        if (x==4 || x==23 || y==6 || y==17) return x<8 ? blue : green;
        return red|green;
    },26);

    // Check the opposite screen boundaries, and that fog blends the
    // edge color instead of being overwritten by it at the last stage.
    scene();
    v.write(io+0x580,0x17ff00e0); // bottom-right 32x24 viewport
    v.write(io+0x60,0xa0);
    v.write(io+0x330,red<<16,12);
    v.write(io+0x358,(31u<<16)|green);
    v.write(io+0x36c,64u<<24,8); // depth 0x4000 selects entry 15
    rect(0x091f8000,0x7fff,0,32,0,24,0x4000);
    draw(1);
    v.frame("fog after edge marking",[](unsigned x,unsigned y) {
        if (x<224 || y<168) return blue;
        if (x==224 || x==255 || y==168 || y==191) return 15u | (15u<<5);
        return 15u | green | (15u<<10);
    });

    // Select manual order for the next list. Submit all the receivers
    // last. Opaque polygons must still be processed before the masks.
    scene();
    draw(0,1);
    while (v.clock) v.step();
    v.write(io+0x60,8);
    rect(0x070f0000,0x7fff,16,20,0,24,0x3000);
    rect(0x000f0030,green,0,12,0,24,0x5000);
    rect(0x000f0030,green,12,24,0,24,0x5000);
    rect(0x070f0030,0,0,32,0,24,0x2000);
    rect(0x070f0030,0,0,32,0,24,0x2000);
    // This second volume must not reuse stencil bits from the first.
    rect(0x000f0030,green,24,28,0,24,0x5000);
    rect(0x080f0030,red,0,32,0,24,0x2000);
    rect(0x091f0000,0x7fff,0,32,0,24,0x6000);
    rect(0x071f0000,0x7fff,0,4,0,24,0x4000);
    rect(0x091f0000,0x7fff,4,8,0,24,0x1000);
    rect(0x091f0000,0x7fff,12,32,0,24,0x4000);
    draw(11);
    v.frame("shadow volume and receiver ID",[](unsigned x,unsigned y) {
        if (x>=32 || y>=24) return blue;
        // Outside the volume, ahead of the front face, behind the back
        // face, or matching either the opaque or translucent shadow ID.
        if (x<12 || (x>=16 && x<20) || x>=28) return 0x7fffu;
        return (x<24 ? 15u : red) | (15u<<5) | (15u<<10);
    },26);

    // The mask stops halfway down the receiver. The taller shadow
    // must not inherit coverage from a previously rendered scanline.
    scene();
    v.write(io+0x60,8);
    rect(0x091f0000,0x7fff,0,32,0,24,0x4000);
    rect(0x000f0030,green,8,24,0,12,0x5000);
    rect(0x070f0030,0,0,32,0,24,0x2000);
    draw(3);
    v.frame("shadow mask height",[](unsigned x,unsigned y) {
        if (x>=32 || y>=24) return blue;
        if (x<8 || x>=24 || y>=12) return 0x7fffu;
        return 15u | (15u<<5) | (15u<<10);
    },26);

    // The first mask covers the left half. The second volume is in
    // front of the left receiver, enclosing only the right receiver.
    // Reject the first render by alpha, then skip the first render or
    // the second mask on the bottom rows. Each must still split groups.
    enum Skip { filtered, short_render, short_mask, after_plain };
    for (Skip skip : {filtered,short_render,short_mask,after_plain}) {
        scene();
        draw(0,1); // manual order for the following translucent list
        while (v.clock) v.step();
        v.write(io+0x60,0x0c);
        v.write(io+0x340,skip==filtered ? 10 : 0);
        rect(0x091f0000,0x7fff,0,16,0,24,0x4000);
        rect(0x091f0000,0x7fff,16,32,0,24,0x2800);
        int height = skip==short_render || skip==after_plain ? 12 : 24;
        rect(0x00080030,0,16,0,0,24,0x5000,0x40);
        if (skip==after_plain) {
            // Both plain quads fail Z. On rows 12..23 the first can
            // skip the second while drawing, but skipping the following
            // off-row shadow renders would leak the first stencil.
            rect(0x010f0000,red,0,32,0,24,0x6000);
            rect(0x010f0000,red,0,32,0,12,0x6000);
        }
        rect(0x07080030,0,16,0,0,height,0x5000);
        rect(0x07080030,0,0,16,0,height,0x2000);
        rect(0x000f0030,0,32,0,0,skip==short_mask ? 12 : 24,0x3000,0x40);
        rect(0x080f0030,0,32,0,0,24,0x3000);
        rect(0x080f0030,0,0,32,0,24,0x1000);
        draw(skip==after_plain ? 10 : 8);
        v.frame("shadow group boundary",[=](unsigned x,unsigned y) {
            if (x>=32 || y>=24) return blue;
            if (x<16) return skip==filtered || y>=unsigned(height) ? 0x7fffu : 22u*0x421;
            return skip==short_mask && y>=12 ? 0x7fffu : 15u*0x421;
        },26);
        v.expect(io+0x60,0x0c);
    }

    // Nonzero shadow IDs need stencil coverage even with a passing Z.
    // The mask has no visible color, and a nearer receiver is required.
    scene();
    v.write(io+0x60,8);
    rect(0x000f0030,red,0,32,0,24,0x4000);
    rect(0x030f0030,green,0,32,0,24,0x3000);
    draw(2);
    v.frame("shadow over empty space",[](unsigned,unsigned){return blue;},26);

    // Send the volume twice. The mask pass culls the front face. On
    // the left only the translucent receiver is inside the volume.
    // The shadow excludes its pixels from otherwise fully red fog.
    scene();
    v.write(io+0x60,0x88);
    v.write(io+0x358,(31u<<16)|red);
    v.write(io+0x36c,0x7f7f7f7f);
    v.write(io+0x370,0x7f7f7f7f);
    v.write(io+0x378,0x7f7f7f7f);
    rect(0x061f8000,0x7fff,0,16,0,24,0x6000);
    rect(0x061f8000,0x7fff,16,32,0,24,0x4000);
    rect(0x04108800,green,0,16,0,24,0x4000);
    for (unsigned id : {0u,5u}) {
        unsigned attr = (id<<24)|0x0f0030, faces = id ? 0xc0 : 0x40;
        rect(attr,0,24,8,0,24,0x5000,faces);
        rect(attr,0,8,24,0,24,0x3000,faces);
    }
    draw(6);
    for (unsigned threshold : {0u,15u}) {
        v.write(io+0x340,threshold);
        v.write(io+0x60,0x8c);
        v.frame("shadow over translucent target",[&](unsigned x,unsigned y) {
            if (x>=32 || y>=24) return blue;
            if (threshold || x<8 || x>=24) return red;
            unsigned rb = x<16 ? 7u : 15u;
            return (rb<<10) | (15u<<5) | rb;
        },26);
    }

    // The nearer translucent face writes depth only on the left.
    scene();
    v.write(io+0x350,0x1f0000);
    v.write(io+0x60,8);
    rect(0x010f0800,red,0,16,0,24,0x3000);
    rect(0x010f0000,red,16,32,0,24,0x3000);
    rect(0x020f0000,green,0,32,0,24,0x5000);
    draw(3);
    v.frame("translucent depth write",[](unsigned x,unsigned y) {
        if (x>=32 || y>=24) return 0u;
        return x<16 ? 15u : (7u | (15u<<5));
    },26);

    // Manual sorting uses submission order. Automatic sorting uses
    // maximum Y, minimum Y, then submission order, for each whole quad.
    for (unsigned manual : {0u,1u}) {
        scene();
        if (manual) {
            draw(0,1);
            while (v.clock) v.step();
        }
        v.write(io+0x350,0x1f0000);
        v.write(io+0x60,8);
        rect(0x010f0000,red,0,32,0,24,0x4000);
        rect(0x020f0000,green,0,32,6,18,0x3000);
        rect(0x030f0000,blue,8,24,0,18,0x2000);
        draw(3,!manual);
        v.frame(manual ? "manual order" : "automatic order",[&](unsigned x,unsigned y) {
            if (x>=32 || y>=24) return 0u;
            bool g = y>=6 && y<18, b = x>=8 && x<24 && y<18;
            unsigned r = 15u >> (unsigned(g)+unsigned(b));
            if (manual) return r | (g ? (b ? 7u : 15u)<<5 : 0u) | (b ? 15u<<10 : 0u);
            return 15u | (g ? 7u<<5 : 0u) | (b ? (g ? 3u : 7u)<<10 : 0u);
        },26);
    }

    // Alpha zero is wireframe. Fan triangulation must not reveal a
    // diagonal, even though each half takes a separate raster pass.
    scene();
    rect(0,red,0,32,0,24,0x4000);
    draw(1);
    v.frame("wireframe quad",[](unsigned x,unsigned y) {
        bool frame = x<32 && y<24 && (x==0 || x==31 || y==0 || y==23);
        return frame ? red : blue;
    },26);

    // A cutout exposes the deeper rear inside one opaque quad. Only
    // the four external edges can receive ink, whichever diagonal the
    // fan uses. Map an 8-texel row to 32 columns, with texels 3/4 clear.
    for (bool mirror : {false,true}) {
        scene();
        v.write(banks,0x80);
        for (unsigned i=0; i<8; i+=2) {
            unsigned left = i==4 ? 0 : 0x8000|red;
            unsigned right = i==2 ? 0 : 0x8000|red;
            v.write(lcdc+2*i,left|(right<<16));
        }
        v.write(banks,0x83);
        v.write(io+0x350,0x1f0000|green);
        v.write(io+0x330,blue<<16,12);
        v.write(io+0x4a8,7u<<26);
        v.write(io+0x4a4,0x091f00c0);
        v.write(io+0x500,1);
        v.write(io+0x480,0x7fff);
        auto corner = [&](int x,int y) {
            if (mirror) x=32-x;
            v.write(io+0x488,x*4);
            vertex(x,y,0x4000);
        };
        corner(0,0); corner(0,24); corner(32,24); corner(32,0);
        v.write(io+0x504,0);
        draw(1);
        for (unsigned mode : {1u,0x21u,0x31u}) {
            v.write(io+0x60,mode);
            v.frame("quad cutout edge",[=](unsigned x,unsigned y) {
                if (y>=24 || x>=32 || (x>=12 && x<20)) return green;
                if (!(mode&32) || (x && x!=31 && y && y!=23)) return red;
                return mode&16 ? (15u<<5)|(15u<<10) : blue;
            },26);
        }
    }

    // A continuous sloping surface, one long side opposite two shorter
    // ones. The middle of the exact 5.25..12.75 edge projects to 9.0.
    // Quantizing the three Y positions gives 6, 9 and 13. At a center
    // sample the two outlines can expose a dotted line of rear color.
    scene();
    v.write(io+0x350,0x3f000000|blue);
    v.write(io+0x330,red,3);
    v.write(io+0x4a4,0x011f00c0);
    v.write(io+0x500,1);
    v.write(io+0x480,red);
    auto ground = [&](int x) {
        // Y = 5.25 + 7.5*x/32, in quarter pixels at each vertex.
        int y4 = 21 + 15*x/16;
        v.write(io+0x48c,(uint32_t((48-y4)*4096/48)<<16)|uint16_t((x-16)*256));
        v.write(io+0x48c,0);
    };
    for (int x : {0,16}) {
        vertex(x,0,0x4000); ground(x); ground(x+16); vertex(x+16,0,0x4000);
    }
    ground(0); vertex(0,24,0x4000); vertex(32,24,0x4000); ground(32);
    v.write(io+0x504,0);
    draw(3);
    v.frame("unmarked ground centers",[](unsigned x,unsigned y) {
        if (x>=32 || y>=24) return blue;
        unsigned center=2*x+1;
        unsigned line=32*(2*y+1);
        unsigned upper=x<16 ? 384+6*center : 320+8*center;
        return line<upper || line>=384+7*center ? red : blue;
    },26);
    for (unsigned mode : {0x20u,0x30u}) {
        // The transparent rear keeps straight RGB on a marked silhouette.
        // Leave the interior a single ID so neither ink nor AA can hide
        // any hole in the ground.
        v.write(io+0x60,mode);
        v.frame("marked ground join",[=](unsigned x,unsigned y) {
            if (x>=32 || y>=24) return blue;
            return red;
        },26);
    }

    // Fill all 2048 entries in four descending sweeps. Every row uses
    // four distinct indices per cache slot. Verify all 11 bits by color.
    scene();
    v.write(io+0x4a4,0x1f00c0);
    for (unsigned i=0; i<2048; i++) {
        unsigned x=(i/512)*32+(i%4)*8, y=64+(i%512)/4;
        v.write(io+0x580,(y<<24)|((x+7)<<16)|(y<<8)|x);
        v.write(io+0x500,0);
        v.write(io+0x480,0x800|i);
        vertex(0,0,0x4000); vertex(0,24,0x4000); vertex(32,0,0x4000);
        v.write(io+0x504,0);
    }
    for (unsigned i=0; i<6000; i++) v.step();
    v.expect(io+0x600,0x06000000);
    v.expect(io+0x604,0x18000800);
    // Rejection of the 2049th visible triangle must not overwrite
    // the front of the list or set the scanline deadline flag.
    v.expect(io+0x60,0);
    v.write(io+0x500,0);
    v.write(io+0x480,red);
    vertex(0,0,0x2000); vertex(0,24,0x2000); vertex(32,0,0x2000);
    v.write(io+0x504,0);
    for (unsigned i=0; i<500; ++i) v.step();
    v.expect(io+0x604,0x18000800);
    v.expect(io+0x60,0x2000);
    v.write(io+0x60,0x2000,2);
    v.expect(io+0x60,0);
    v.write(io+0x540,0);
    while (v.clock%2130) v.step();
    v.clock=191*2130;
    while (v.clock<261*2130) v.step();
    v.frame("full triangle list",[](unsigned x,unsigned y) {
        if (x>=128 || y>=128 || x%8>=4) return blue;
        return 0x800u | (512*(x/32)+4*(127-y)+(x%32)/8);
    },130);
    v.expect(io+0x60,0);
}

static void geometry_timing(Video& v) {
    constexpr uint32_t gxstat = io+0x600, idle = 0x06000000, active = 0x0e000000;
    auto start = [&](bool cut) {
        v.reset();
        v.write(power,0x820f);
        v.expect(gxstat,idle);
        v.expect(io+0x604,0);
        v.write(io,0x10108);
        v.write(pal,blue);
        v.write(io+0x354,0x7fff);
        v.write(io+0x580,0xbf1fa800); // 32x24 viewport
        v.write(io+0x4a4,0x1f00c0);
        v.write(io+0x500,0);
        auto vertex = [&](int x,int y,int z) {
            v.write(io+0x48c,(uint32_t(y)<<16)|uint16_t(x));
            v.write(io+0x48c,uint16_t(z));
            v.expect(gxstat,0x0a010000); // dispatch the remaining VTX_16 word
            for (int i=0; i<5; ++i) v.expect(gxstat,active); // transform XYZW, result
        };
        v.write(io+0x480,30);
        vertex(-4096,4096,cut ? -8192 : 0);
        v.expect(gxstat,idle);
        v.write(io+0x480,0);
        vertex(-4096,-4096,0);
        v.expect(gxstat,idle);
        vertex(4096,4096,0);
    };

    // Three loads, one SELECT for an inside face. A near cut walks all
    // six planes plus the final SELECT, with EDGE/COPY on three edges
    // and RATIO, nine interpolations and EMIT at each of two crossings.
    constexpr unsigned inside = 3+1, clipped = 3+7+3*2+2*(12+9+1);
    constexpr unsigned project = 1+8+1, triangle = 1+13; // AREA then reciprocal/store
    // Reset after a spare divide step, first in RATIO, then with the
    // fourth projection and the first area reciprocal both in flight.
    for (unsigned stop : {10u,clipped+3*project+5}) {
        start(true);
        for (unsigned i=0; i<stop; ++i) v.expect(gxstat,active);
        v.step(false);
    }

    for (bool cut : {false,true}) for (bool stall : {false,true}) {
        start(cut);
        // The fourth PROJECT and DIVIDE overlap the first triangle.
        // Its RESULT waits for the store and takes one more tick.
        // Including dispatch + transform, idle follows the last Z word
        // by exactly 54 enables for one triangle or 125 for the fan.
        unsigned ticks = (cut ? clipped : inside)+3*project+triangle+(cut ? 1+triangle : 0);
        for (unsigned i=0; i<ticks; ++i) {
            if (stall) for (unsigned j=0; j<2+i%5; ++j) v.step(false);
            v.expect(gxstat,active);
        }
        v.expect(gxstat,idle);
        v.expect(io+0x604,cut ? 0x00040001 : 0x00030001);
        v.write(io+0x540,0);
        while (v.clock%2130) v.step();
        v.clock = 191*2130;
        while (v.clock < 192*2130) v.step();
        v.frame("geometry timing",[&](unsigned x,unsigned y) {
            unsigned d = 3*(2*x+1)+4*(2*y+1);
            return d>=192 || (cut && d<96) ? blue : (30*(192-d)+96)/192;
        },25);
    }
}

static void clipping(Video& v) {
    auto scene = [&] {
        v.reset();
        v.write(power,0x820f);
        v.write(io,0x10108);
        v.write(pal,blue);
        v.write(io+0x350,0);
        v.write(io+0x354,0x7fff);
        v.write(io+0x580,0xbf1fa800); // top-left 32x24 viewport
        v.write(io+0x4a4,0x1f00c0);
    };
    auto vertex = [&](int x, int y, int z) {
        v.write(io+0x48c,(uint32_t(y)<<16)|uint16_t(x));
        v.write(io+0x48c,uint16_t(z));
    };
    auto draw = [&](unsigned count) {
        v.write(io+0x504,0);
        for (int i=0; i<1800; ++i) {
            if (i%13 == 0) v.step(false);
            v.step();
        }
        v.expect(io+0x600,0x06000000);
        v.expect(io+0x604,count);
        v.write(io+0x540,0);
        while (v.clock%2130) v.step();
        v.clock = 191*2130;
        while (v.clock < 192*2130) v.step();
    };

    // The entire viewport lies inside a textured quad whose four original
    // vertices all lie outside. Clipping must preserve the central 8x8 UVs.
    scene();
    v.write(banks,0x80);
    for (unsigned i=0; i<64; i+=2)
        v.write(lcdc+2*i,0x80008000 | i | ((i+1)<<16));
    v.write(banks,0x83);
    v.write(io+0x60,1);
    v.write(io+0x4a8,7u<<26);
    v.write(io+0x500,1);
    auto corner = [&](int x,int y) {
        v.write(io+0x488,(uint32_t((4-4*y)*16)<<16) | uint16_t((4+4*x)*16));
        vertex(x*4096,y*4096,0);
    };
    corner(-2,2);
    corner(-2,-2);
    corner(2,-2);
    corner(2,2);
    draw(0x00040001);
    v.frame("clipped textured quad",[](unsigned x,unsigned y) {
        return x<32 && y<24 ? x/4 + 8*(y/3) : blue;
    },26);

    // Each side cuts one corner off the diamond. Six fan triangles
    // must meet without seams, including when the queue wraps.
    scene();
    v.write(io+0x500,1);
    v.write(io+0x480,red);
    vertex(-6144,0,0);
    vertex(0,-6144,0);
    vertex(6144,0,0);
    vertex(0,6144,0);
    draw(0x00080001);
    v.frame("clipped octagon",[](unsigned x,unsigned y) {
        unsigned dx = x<16 ? 31-2*x : 2*x-31;
        unsigned dy = y<12 ? 23-2*y : 2*y-23;
        return x<32 && y<24 && 3*dx+4*dy<144 ? red : blue;
    },26);

    // Check alternating winding with one-sided triangle strips. The
    // clipped first quad of a strip must leave its original endpoints
    // available to the following quad, which now occupies separate RAM.
    scene();
    v.write(io+0x4a4,0x1f0080);
    v.write(io+0x500,2);
    v.write(io+0x480,green);
    for (int x : {-4096,4096}) {
        vertex(x,4096,0);
        vertex(x,0,0);
    }
    v.write(io+0x500,3);
    v.write(io+0x480,red);
    for (int x : {-8192,0,4096}) {
        vertex(x,0,0);
        vertex(x,-4096,0);
    }
    draw(0x000c0004);
    v.frame("clipped strip",[](unsigned x,unsigned y) {
        return x>=32 || y>=24 ? blue : y<12 ? green : red;
    },26);

    // Near and far each turn a triangle into a quad. The yellow copy
    // crossing the far plane must be dropped until POLYGON_ATTR.12 is set.
    scene();
    v.write(io+0x500,0);
    v.write(io+0x480,30);
    vertex(-4096,4096,-8192);
    v.write(io+0x480,0);
    vertex(-4096,-4096,0);
    vertex(4096,4096,0);
    for (unsigned far=0; far<2; ++far) {
        v.write(io+0x4a4,0x1f00c0 | (far<<12));
        v.write(io+0x500,0);
        v.write(io+0x480,far ? green : green+red);
        vertex(4096,-4096,8192);
        vertex(4096,4096,0);
        vertex(-4096,-4096,0);
    }
    draw(0x00080002);
    v.frame("near and far planes",[](unsigned x,unsigned y) {
        unsigned d = 3*(2*x+1)+4*(2*y+1);
        if (x>=32 || y>=24 || d<96 || d>=288) return blue;
        return d<192 ? (30*(192-d)+96)/192 : green;
    },26);

    // W=1+Z. The vertex at the eye (W=0) cannot be projected directly.
    // Its two edges intersect the near plane at W=1/2, Y/W=-1/4.
    scene();
    v.write(io+0x440,0);
    for (unsigned i=0; i<16; i++) v.write(io+0x458,(i%5==0 || i==11) ? 4096 : 0);
    v.write(io+0x500,0);
    v.write(io+0x480,red);
    vertex(0,2048,-4096);
    vertex(-8192,-8192,4096);
    vertex(8192,-8192,4096);
    // A separate triangle is entirely beyond the left plane.
    vertex(-8192,0,0);
    vertex(-8192,4096,0);
    vertex(-6144,0,0);
    draw(0x00040001);
    v.frame("homogeneous near cut",[](unsigned x,unsigned y) {
        return x<32 && y>=15 && y<24 ? red : blue;
    },26);
}

static void textures(Video& v) {
    // All uploads go through LCDC. A is texture slot 3, B is slot 2,
    // C supplies block descriptors in slot 1, D is slot 0. E/F/G supply
    // palette slots 0..3, 4 and 5. Repeat 4x4 to test both descriptor halves.
    for (unsigned trial = 1; trial <= 8; ++trial) {
        const unsigned fmt = trial == 8 ? 5 : trial;
        const unsigned slot = trial == 8 ? 0 : fmt == 7 ? 3 : 2;
        v.reset();
        v.write(power,0x820f);
        v.write(io,0x10108);
        v.write(pal,blue);
        v.write(io+0x354,0x7fff);
        v.write(io+0x350,0);
        v.write(io+8,0x40); // 3D BG0 ignores mosaic
        v.write(io+0x4c,0xffff);
        v.write(io+0x60,5); // texture mapping and alpha test
        v.write(io+0x340,8);
        v.write(banks,0x80808080);
        v.write(banks+4,0x808080);
        constexpr unsigned table[] = {red,green,0x7fff,red+green};
        const unsigned pal_slot = fmt == 3 ? 4 : fmt == 4 ? 5 : 0;
        const unsigned pltt = (pal_slot*0x4000 + 48) / (fmt == 2 ? 8 : 16);
        const unsigned offset = 0x120;
        const unsigned base = lcdc + (3-slot)*0x20000 + offset;
        // Put each table at the top four indices of its palette.
        const unsigned start_index[] = {0,28,0,12,252,0,4,0};
        const unsigned colors = lcdc + 0x80000 + pal_slot*0x4000 + 48 +
                                (fmt == 5 ? 12 : 2*start_index[fmt]);
        v.write(colors,table[0] | (table[1]<<16));
        v.write(colors+4,table[2] | (table[3]<<16));
        if (fmt == 5) {
            // One descriptor per 4x4 block, palette at offset 3*4.
            for (unsigned b=0; b<4; b++) v.write(base+4*b,0xe4e4e4e4);
            const unsigned descriptors = lcdc+0x40000+slot*0x8000+offset/2;
            v.write(descriptors,0x40030003);
            v.write(descriptors+4,0xc0038003);
        } else {
            const unsigned bpp = fmt == 2 ? 2 : fmt == 3 ? 4 : fmt == 7 ? 16 : 8;
            uint32_t data = 0;
            for (unsigned i=0; i<64; i++) {
                unsigned x = i%8, y = i/8;
                unsigned value = start_index[fmt] + (x+y)%4;
                if (fmt == 1 || fmt == 6) value |= x<<5;
                if (fmt == 7) value = x == 3 ? 0 : (0x8000 | x | (y<<5));
                data |= value << ((i*bpp)%32);
                if (((i+1)*bpp)%32 == 0) {
                    v.write(base+4*(i*bpp/32),data);
                    data = 0;
                }
            }
        }
        v.write(banks,0x838b939b);
        v.write(banks+4,0x009b9383);
        v.expect(base,0);
        v.write(io+0x580,0xbf1fa800); // upper-left 32x24 viewport
        v.write(io+0x4a4,0x1f00c0);
        v.write(io+0x480,0x7fff);
        if (fmt == 3) v.write(io+0x4c4,0x7fff0000); // NORMAL uses emission with lights off
        v.write(io+0x4ac,pltt);
        // Mode 1 transforms explicit coordinates, modes 2 and 3 derive
        // them from normals and vertices with a TEXCOORD center offset.
        const unsigned flags = fmt == 7 ? 0x40050000 : fmt == 2 ? 0xe0000000 :
                               fmt == 3 ? 0x80000000 : 0;
        v.write(io+0x4a8,flags | (fmt<<26) | (slot*0x20000+offset)/8);
        if (flags) {
            v.write(io+0x440,3);
            int scale = fmt == 7 ? 2 : fmt == 2 ? 4 : 8;
            v.write(io+0x46c,4096*scale);
            v.write(io+0x46c,fmt == 7 ? 4096 : -4096*scale);
            v.write(io+0x46c,4096);
            v.write(io+0x488,(64<<16)|64);
        }
        if (fmt == 4) {
            // Perspective case. W=1+Z. Right vertex has twice the W of
            // the others but projects to the same viewport corner.
            v.write(io+0x440,0);
            for (unsigned i=0; i<16; i++)
                v.write(io+0x458,(i%5==0 || i==11) ? 4096 : 0);
        }
        v.write(io+0x500,0);
        auto vertex = [&](int x, int y, int z, int s, int t) {
            if (fmt == 3) v.write(io+0x484,((x/16)&1023) | (((y/16)&1023)<<10));
            else if (fmt != 2) v.write(io+0x488,(uint32_t(t*16)<<16) | uint16_t(s*16));
            v.write(io+0x48c,(uint32_t(y)<<16) | uint16_t(x));
            v.write(io+0x48c,uint16_t(z));
        };
        int start_s = fmt == 7 ? -2 : 0;
        int start_t = fmt == 7 ? -4 : 0;
        vertex(-4096,4096,0,start_s,start_t);
        vertex(-4096,-4096,0,start_s,8-start_t);
        int right = fmt == 4 ? 8192 : 4096;
        vertex(right,right,fmt == 4 ? 4096 : 0,start_s+8,start_t);
        bool paired = fmt == 1 || fmt == 5;
        if (paired) {
            // Cover the last compressed block. For A3I5, compare decal
            // against modulation using the same texture on both triangles.
            if (fmt == 1) {
                v.write(io+0x4a4,0x1f00d0);
                v.write(io+0x480,red);
                v.write(io+0x500,0);
            }
            vertex(4096,4096,0,8,0);
            vertex(-4096,-4096,0,0,8);
            vertex(4096,-4096,0,8,8);
        }
        v.write(io+0x540,0);
        while (v.clock < 2130) v.step();
        v.expect(io+0x604,paired ? 0x00060002 : 0x00030001);
        while (v.clock % 2130) v.step();
        v.clock = 191*2130;
        while (v.clock < 192*2130) v.step();
        const auto label = std::string("texture format ") + std::to_string(fmt) +
                           " slot " + std::to_string(slot);
        v.frame(label.c_str(),[&](unsigned x,unsigned y) {
            bool second = 3*(2*x+1)+4*(2*y+1) >= 192;
            if (x >= 32 || (second && !paired)) return blue;
            unsigned u = x/4, t = y/3;
            if (fmt == 4) {
                unsigned d = 128-(2*x+1);
                u = 8*(2*x+1)/d;
                t = 8*(2*y+1)*128/(48*d);
            }
            if (fmt == 7) {
                unsigned mirrored = (x/2 - 4) & 15;
                u = mirrored > 7 ? 15-mirrored : mirrored;
                t = y < 6 ? 0 : y >= 18 ? 7 : (2*y+1)/3 - 4;
                return u == 3 ? blue : u | (t<<5);
            }
            if (fmt == 5) {
                unsigned mode = u/4 + 2*(t/4);
                unsigned n = u%4;
                if (n == 3 && mode < 2) return blue;
                if (n == 2 && mode == 1) return 15u | (15u<<5);
                if (n >= 2 && mode == 3)
                    return n == 2 ? (19u | (11u<<5)) : (11u | (19u<<5));
                return table[n];
            }
            unsigned n = (u+t)%4;
            if (fmt == 1 && second) {
                if (u == 0) return red;
                if (u == 7) return table[n];
                unsigned a = 2*(4*u+u/2)+1;
                unsigned out = 0;
                for (int c=0; c<15; c+=5) {
                    unsigned src = (table[n]>>c)&31 ? 63 : 0;
                    unsigned dst = c == 0 ? 63 : 0;
                    out |= ((src*a+dst*(63-a))/128)<<c;
                }
                return out;
            }
            if (fmt == 2 && n == 0) return blue;
            if ((fmt == 1 && u < 2) || (fmt == 6 && u < 3)) return blue;
            return table[n];
        },24);
    }
}

int main() try {
    Video v;
    forced_blank(v);
    window_vertical(v);
    window_horizontal(v);
    window_vcount(v);
    segments(v);
    clipped_segments(v);
    single_dots(v);
    w_buffer(v);
    depth_order(v);
    strip_count(v);
    ram_count_timing(v);
    for (bool strips : {true,false}) polygon_limits(v,strips);
    memory(v);
    framebuffer(v);
    affine_lines(v,false);
    affine_lines(v,true);
    capture(v);
    for (bool armed : {false,true})
        for (bool high_byte : {false,true}) capture_boundary(v,armed,high_byte);
    master_brightness(v);
    obj_window_enable(v);
    window_blend(v);
    cross_bank_text(v);
    layers(v);
    mosaic(v);
    affine_obj_mosaic(v);
    obj_budget(v);
    box_test(v);
    for (bool closer : {false,true}) overlapping_dots(v,closer);
    overlapping_dots(v,true,true);
    for (unsigned width : {2u,3u,4u}) narrow_spans(v,width);
    for (unsigned extra : {0u,1u}) steep_deadline(v,extra);
    for (unsigned width : {4u,8u,16u})
        for (bool mirror : {false,true}) edge_overlap(v,width,mirror);
    raster_budget(v);
    expired_row(v);
    textured_tiles(v);
    texture_hold(v);
    for (bool w : {false,true}) adjacent_materials(v,w);
    for (bool misses : {false,true})
        for (unsigned extra : {0u,1u}) texture_deadline(v,extra,misses);
    for (unsigned extra : {0u,1u}) texture_last_dot(v,extra);
    for (auto scene : {WScene::Spans,WScene::Dots,WScene::Wedges,WScene::Layers,
                       WScene::Plain,WScene::Decal})
        for (unsigned extra : {0u,1u}) w_deadline(v,scene,extra);
    stack_status(v);
    geometry(v);
    lighting(v);
    antialias(v);
    effects(v);
    geometry_timing(v);
    clipping(v);
    textures(v);
    packed_vram(v);
    std::cout << "PASS packed VRAM A-I, CPU read stalls, LCDC, capture, display FIFO, affine bitmap, text priorities, windows, effects, BG/OBJ mosaic, GX FIFO, box tests, matrices, lighting, toon, fog, edges, antialiasing, shadows, sorting, wireframes, clipping, line segments, single dots, Z/W depth, raster and all 7 texture formats\n";
} catch (const std::exception& e) {
    std::cerr << "FAIL " << e.what() << '\n';
    return 1;
}
