// SPDX-License-Identifier: GPL-3.0-or-later
// Drive the physical VRAM through the ARM ports. Never inspect a DUT memory.
#include "Vnds_video.h"
#include <cstdint>
#include <iostream>
#include <stdexcept>
#include <string>

constexpr uint32_t io = 0x04000000, banks = io + 0x240, power = io + 0x304,
    pal = 0x05000000, bg = 0x06000000, ob = 0x06400000, lcdc = 0x06800000,
    oam = 0x07000000;
constexpr uint32_t red = 31, green = 31 << 5, blue = 31 << 10;
static void check(bool ok, const char* message) {
    if (!ok) throw std::runtime_error(message);
}
struct Video {
    Vnds_video dut;
    unsigned clock = 0;
    void step(bool enable = true) {
        dut.ce = enable;
        dut.line_cycle = clock % 2130;
        dut.line = clock / 2130;
        dut.clk = 0;
        dut.eval();
        dut.clk = 1;
        dut.eval();
        if (enable) clock = (clock+1) % (2130*263);
    }
    void reset() {
        dut.reset = 1;
        dut.valid = dut.arm7 = 0;
        dut.addr = dut.wdata = dut.wstrb = 0;
        step(false);
        clock = 0;
        dut.reset = 0;
    }
    void write(uint32_t addr, uint32_t value, uint8_t mask = 15, bool arm7 = false) {
        dut.addr = addr;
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
        dut.addr = addr;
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
        if (dut.rdata != expected)
            throw std::runtime_error("read " + std::to_string(addr) + " got " +
                std::to_string(dut.rdata) + " expected " + std::to_string(expected));
        step();
        dut.valid = 0;
    }
    template<class Expected>
    void frame(const char* label, Expected expected, unsigned lines = 192) {
        // The last hidden line fetches the first line's sprites and tile maps.
        while (clock % 2130) step();
        clock = 262 * 2130;
        do step(); while (clock);
        unsigned count = 0;
        for (unsigned i = 0; i < 2130*lines; i++) {
            if (i % 43 == 5) {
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
    constexpr unsigned offsets[] = {0,0x20000,0x40000,0x60000,0x80000,
                                   0x90000,0x94000,0x98000,0xa0000,0xa4000};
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
    memory(v);
    framebuffer(v);
    capture(v);
    layers(v);
    geometry(v);
    textures(v);
    std::cout << "PASS VRAM A-I, CPU read stalls, LCDC, capture, display FIFO, affine bitmap, text priorities, windows, effects, OBJ, GX FIFO, matrices, Z, raster and all 7 texture formats\n";
} catch (const std::exception& e) {
    std::cerr << "FAIL " << e.what() << '\n';
    return 1;
}
