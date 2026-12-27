// SPDX-License-Identifier: GPL-3.0-or-later
#include "Vnds_card.h"
#include <array>
#include <cstdint>
#include <cstdio>
#include <initializer_list>
#include <stdexcept>

#ifndef TEST_RTC_HZ
#define TEST_RTC_HZ 33513982
#endif

static constexpr uint32_t AUX=0x040001a0, CTRL=0x040001a4, CMD=0x040001a8,
                          EXMEM=0x04000204, DATA=0x04100010, RTC=0x04000138, RCNT=0x04000134;

static void check(bool result, const char* what) {
    if (!result) throw std::runtime_error(what);
}

struct Bench {
    Vnds_card d;
    uint64_t events;
    std::array<uint8_t,1048576> save;
    unsigned reads, save_reads, writes, rtc_edges;
    int cpu;
    bool stall_save;

    uint32_t step(uint32_t address=0, uint32_t data=0, uint32_t lanes=0,
                  bool ce=true, bool miss=false) {
        d.clk = 0;
        d.ce = ce;
        d.valid = address ? 1u << cpu : 0;
        d.addr = uint64_t(address) << (32*cpu);
        d.wdata = uint64_t(data) << (32*cpu);
        d.wstrb = lanes << (4*cpu);
        d.rom_rdata = 0x729f0213 ^ d.rom_addr;
        d.save_rdata = save[d.save_addr];
        d.eval();
        check(d.hit == (miss ? 0 : d.valid),"MMIO decode");
        uint32_t value = d.rdata >> (32*cpu);
        events |= d.events;
        if (d.events & (1ULL << 39)) ++rtc_edges;
        if (ce && d.rom_ready && d.rom_valid) ++reads;
        if (ce && d.save_ready && d.save_valid) {
            if (d.save_write) {
                save[d.save_addr] = d.save_wdata;
                ++writes;
            } else ++save_reads;
        }
        d.clk = 1;
        d.eval();
        return value;
    }
    void reset() {
        cpu = reads = save_reads = writes = rtc_edges = 0;
        events = 0;
        d.rom_size_code = 0x1f;
        d.save_kind = 0;
        d.sleep_tick = 0;
        stall_save = false;
        save.fill(0xff);
        d.rom_ready = d.save_ready = 1;
        d.rtc_bcd = 0x24022806235959ULL;
        d.reset = 1;
        step(0,0,0,false);
        d.reset = 0;
    }
    uint8_t spi(uint8_t tx, bool hold, bool pause=false) {
        d.save_ready = !pause && !stall_save;
        step(AUX,hold ? 0xa040 : 0xa000,3);
        step(AUX,uint32_t(tx)<<16,4);
        for (int i=0; i<63; ++i) check(step(AUX)&128,"early SPI completion");
        if (pause) {
            auto a = d.save_addr;
            for (int i=0; i<5; ++i) {
                check(d.save_valid && !d.save_write && d.save_addr == a,"backup read hold");
                check(step(AUX)&128,"missing SPI wait");
            }
            d.save_ready = 1;
            step(0,0,0,false);
            check(d.save_valid,"EEPROM accepted without CE");
        }
        check(step(AUX)&128,"last SPI tick");
        // NOR programming latches a masked byte after the storage read.
        if (d.save_kind >= 3 && (step(AUX,0,0,false)&128)) step(AUX);
        uint32_t result = step(AUX);
        check(!(result&128),"SPI did not complete");
        return result >> 16;
    }
    uint8_t status() {
        spi(5,true);
        return spi(0,false);
    }
    void finish(uint8_t expected=0) {
        check(status() == (expected | 1),"write must set WIP and clear WEL");
        spi(6,false); // non-status commands are ignored during the write cycle
        spi(5,true);
        check(spi(0,true) == (expected | 1),"WREN during write cycle");
        for (int n=0; n<256; ++n) {
            uint8_t flags = spi(0,true);
            if (flags == expected) {
                check(spi(0,false) == expected,"status after write completion");
                return;
            }
            check(flags == (expected | 1),"unstable write status");
        }
        throw std::runtime_error("write cycle timed out");
    }
    void advance(unsigned count) {
        while (count--) step();
    }
    void rtc_pin(unsigned value) {
        step(RTC,value,3);
        advance(TEST_RTC_HZ/200000); // at least 5 us per driven half-clock
    }
    void rtc_start() {
        rtc_pin(0x72);
        rtc_pin(0x76);
    }
    void rtc_send(uint8_t value) {
        for (int i=0; i<8; ++i) {
            rtc_pin(0x74 | (value&1));
            rtc_pin(0x76 | (value&1));
            value >>= 1;
        }
    }
    uint8_t rtc_recv() {
        uint8_t value = 0;
        for (int i=0; i<8; ++i) {
            rtc_pin(0x64);
            rtc_pin(0x66);
            value |= (step(RTC)&1) << i;
        }
        return value;
    }
    void rtc_stop() { rtc_pin(0x72); }
    void rtc_write(uint8_t command, std::initializer_list<uint8_t> bytes) {
        rtc_start();
        rtc_send(command);
        for (auto v : bytes) rtc_send(v);
        rtc_stop();
    }
    void rtc_expect(uint8_t command, std::initializer_list<uint8_t> bytes) {
        rtc_start();
        rtc_send(command);
        for (auto expected : bytes) {
            uint8_t actual = rtc_recv();
            if (actual != expected) {
                std::fprintf(stderr, "RTC command %02x expected %02x got %02x\n",
                             command, expected, actual);
                throw std::runtime_error("RTC register mismatch");
            }
        }
        rtc_stop();
    }
    void rcnt(unsigned value) {
        // nds_io owns RCNT. The card block observes the write for IRQ routing.
        step(RCNT,value,3,true,true);
    }
};

static void gamecard(Bench &b) {
    b.reset();
    b.step(RTC,0,0,true,true);
    b.step(EXMEM,0x04,1);
    check(b.step(0x08012340) == 0x91a191a0 && b.step(0x0a001234) == 0xffffffff,
          "empty GBA slot");
    b.step(EXMEM,0x8c,1);
    check(!b.step(0x08012340) && !b.step(0x0a001234), "deselected GBA slot");
    b.cpu = 1;
    b.step(EXMEM,12,1);
    check(b.step(0x08012340) == 0xffffffff, "ARM7 slow GBA slot");
    b.cpu = 0;
    b.step(EXMEM,0x37,1);
    b.cpu = 1;
    b.step(EXMEM,0xff48,3);
    check(b.step(EXMEM) == 0x6048,"ARM7 local EXMEM bits");
    check(b.step(0x04000304) == 1, "initial sound power");
    b.step(0x04000304,3,1);
    check(b.step(EXMEM) == 0x306048, "initial Wi-Fi wait control");
    b.step(EXMEM,0x15150000,12);
    check(b.step(EXMEM) == 0x156048, "local Wi-Fi wait control");
    b.step(0x04000304,1,1);
    b.step(AUX,0xc000,3);
    b.cpu = 0;
    check(b.step(AUX) == 0,"owner-only slot");
    b.step(EXMEM,0x0800,2);
    check(b.step(EXMEM) == 0x6837,"slot handoff");
    b.cpu = 1;
    b.step(AUX,0xc000,3);
    b.step(CMD,0x34500ab7,15); // byte address 0x0a503480
    b.step(CMD+4,0x80,1);
    b.d.rom_ready = 0;
    b.step(CTRL,0xa1000000,15); // 512 bytes
    check((b.step(CTRL)&0x80800000) == 0x80000000,"busy before DRQ");
    for (unsigned i=0; !b.d.rom_valid && i<100; ++i) b.step();
    for (unsigned i=0; i<9; ++i) {
        check(b.d.rom_valid && b.d.rom_addr == 0x0a503480,"ROM address held");
        b.step();
    }
    b.d.rom_ready = 1;
    b.step(0,0,0,false);
    check(b.d.rom_valid && !b.d.dma_req,"ROM accepted without CE");
    for (unsigned i=0; i<128; ++i) {
        for (unsigned n=0; !b.d.dma_req && n<100; ++n) b.step();
        check(b.d.dma_req == 2,"ARM7 DRQ");
        check((b.step(CTRL)&0x80800000) == 0x80800000,"word ready");
        b.cpu = 0;
        check(b.step(DATA) == 0,"ARM9 stole data");
        b.cpu = 1;
        b.step(DATA,0,0,false);
        check(b.d.dma_req == 2 && b.reads == i+1,"word overrun");
        check(b.events == 0,"early completion IRQ");
        check(b.step(DATA) == ((0x0a503480+4*i)^0x729f0213),"word order");
        check(!b.d.dma_req,"stale DRQ");
    }
    check(b.events == (1ULL<<51),"ROM IRQ owner");
    check(!(b.step(CTRL)&0x80800000),"busy after last word");
    b.events = 0;
    for (unsigned code : {0x07,0x0f,0x1f,0x3f,0x7f,0xff,0xfe}) {
        b.d.rom_size_code = code;
        for (auto op : {0x90,0xb8}) {
            b.step(CMD,op,op==0xb8 ? 1 : 15);
            b.step(CTRL,0xa7000000,15);
            for (unsigned n=0; !b.d.dma_req && n<100; ++n) b.step();
            check(b.d.dma_req == 2 && b.step(DATA) == ((code<<8)|0xc2) &&
                  b.reads == 128,"plain chip ID");
        }
    }
    b.step(CTRL,0xa0000000,15);
    b.events = 0;
    for (unsigned n=0; n<100; ++n) b.step();
    check(!b.d.dma_req && b.events == (1ULL<<51),"zero-size transfer");
}

// Check address and little-endian lanes independently of the RTL
// shifter. Pause the bus on each backend beat, including the first
// two reads needed for an unaligned word.
static void plain_blocks(Bench &b) {
    constexpr uint32_t page = 0x01234000;
    auto byte = [](unsigned a) {
        return uint8_t(((a & ~3u) ^ 0x729f0213) >> (8*(a & 3)));
    };
    for (unsigned offset : {0u,1u,2u,3u}) {
        for (unsigned count : {1u,128u,4096u}) {
            b.reset();
            b.step(EXMEM,offset & 1 ? 0x0800 : 0,2);
            b.cpu = offset & 1;
            b.step(AUX,0xc000,3);
            b.step(CMD,0x4f2301b7,15);
            b.step(CMD+4,0xfc+offset,1);
            b.step(CTRL,0xa0000000 | ((count == 1 ? 7 : count == 128 ? 1 : 6) << 24),15);
            for (unsigned i=0; i<count; ++i) {
                for (int n=0; !b.d.dma_req && n<100; ++n) {
                    if (b.d.rom_valid) {
                        auto expected = page + ((0xffc + 4*b.reads) & 0xfff);
                        check(b.d.rom_addr == expected,"B7 backing beat crossed a page");
                        b.d.rom_ready = 0;
                        b.step();
                        b.d.rom_ready = 1;
                        b.step(0,0,0,false);
                        check(b.d.rom_valid && !b.d.dma_req && b.d.rom_addr == expected,
                              "lost or accepted a stalled B7 read");
                    }
                    b.step();
                }
                check(b.d.dma_req == (1 << b.cpu) && !b.events,"early IRQ or missing B7 DRQ");
                uint32_t value = 0;
                for (unsigned j=0; j<4; ++j) {
                    auto a = page + ((0xffc + offset + i*4 + j) & 0xfff);
                    value |= uint32_t(byte(a)) << (8*j);
                }
                check(b.step(DATA,0,0,false) == value && b.d.dma_req,
                      "B7 data misaligned or consumed without CE");
                check(b.step(DATA) == value && !b.d.dma_req,"B7 stream or wrap mismatch");
            }
            check(b.events == (1ULL << (19+32*b.cpu)) && !(b.step(CTRL)&0x80800000),
                  "wrong B7 completion");
            check(b.reads == count + (offset != 0),"B7 did not reuse the trailing bytes");
        }
    }
}

static void eeprom(Bench &b) {
    b.reset();
    auto start = [&](uint8_t op, uint16_t a) {
        b.spi(op,true);
        b.spi(a>>8,true);
        b.spi(a,true);
    };
    start(2,0xab7f);
    b.spi(0x56,false);
    check(b.writes == 0,"write without WREN");
    b.spi(6,false);
    b.spi(5,true);
    check(b.spi(0,false) == 2,"WEL");
    start(2,0xab7f);
    b.spi(0x56,true);
    check(!b.writes && !b.d.save_incomplete,"EEPROM changed with CS held");
    b.spi(0x78,false);
    check(!b.writes && b.d.save_incomplete,"pending EEPROM write");
    b.finish();
    check(b.writes == 2 && b.save[0xab7f] == 0x56 && b.save[0xab00] == 0x78,
          "128-byte page wrap");
    check(b.status() == 0,"WEL after write");
    start(3,0xab7f);
    check(b.spi(0,true,true) == 0x56 && b.spi(0,false) == 0xff,"sequential read");
    b.spi(6,false);
    b.spi(1,true);
    b.spi(8,false); // protect upper half
    b.finish(8);
    b.spi(6,false);
    check(b.status() == 10,"WEL with protection");
    start(2,0xab7f);
    b.spi(0x91,false);
    check(b.writes == 2 && !b.d.save_incomplete && b.events == 0,"protection or SPI IRQ");
    check(b.status() == 8,"protected write left WIP or WEL set");
}

static void eeprom_pages(Bench& b) {
    b.reset();
    b.spi(1,true);
    b.spi(12,false);
    check(b.status() == 0,"WRSR without WREN");
    b.spi(6,true);
    b.step(AUX,0,3);
    check(b.status() == 2,"held WREN deselect");
    b.spi(4,false);
    check(b.status() == 0,"WRDI");
    b.spi(6,false);
    b.spi(1,true);
    b.spi(0x84,true);
    for (int i=0; i<9000; ++i) b.step();
    b.step(AUX,0,3);
    b.finish(0x84);

    for (unsigned page=0; page<3; ++page) {
        unsigned base = 0x7f80 + 128*page;
        b.spi(6,false);
        check(b.status() == 0x86,"WREN before page");
        b.spi(2,true);
        b.spi(base>>8,true);
        b.spi(base,true);
        bool held = page == 1;
        for (unsigned n=0; n<128; ++n)
            b.spi(n+page,held || n!=127);
        if (held) {
            for (int i=0; i<9000; ++i) b.step();
            check(!b.d.save_incomplete && b.writes==page*128,"held page drained early");
            b.step(AUX,0,3);
        }
        for (int i=0; i<9000; ++i) b.step(0,0,0,false);
        b.finish(0x84);
        check(b.writes == (page+1)*128,"page write count");
        b.spi(3,true);
        b.spi(base>>8,true);
        b.spi(base,true);
        for (unsigned n=0; n<128; ++n)
            check(b.spi(0,n!=127) == n+page,"page readback");
    }
}

static void page_latch(Bench& b) {
    constexpr unsigned size[] = {128,16,32,256,256,256};
    for (unsigned kind=0; kind<6; ++kind) for (unsigned op : {2,10}) {
        if (op==10 && kind<3) continue;
        b.reset();
        b.d.save_kind=kind;
        unsigned n=size[kind];
        auto start=[&](unsigned command) {
            b.spi(command,true);
            if (kind>=3) b.spi(0,true);
            if (kind!=1) b.spi(0,true);
            b.spi(n-1,true);
        };
        b.spi(6,false);
        start(op);
        b.spi(0,true);
        b.step(AUX,0,3,false); // unaccepted disable on the STOP edge
        check(!b.writes && !b.d.save_incomplete,"open page changed backing store");
        b.d.reset=1;
        b.step(0,0,0,false); // preserve the external save across guest reset
        b.d.reset=0;
        start(3);
        check(b.spi(0,false)==255,"abandoned page survived reset");

        // One byte more than fits. Discard the first zero even for NOR
        // program, which masks only the final value against stored data.
        for (unsigned i=0; i<n; ++i) b.save[i]=0xf7;
        b.spi(6,false);
        start(op);
        b.spi(0,true);
        for (unsigned i=1; i<n; ++i) b.spi(37*i,true);
        b.spi(0xf0,false);
        b.finish(kind==1 ? 0xf0 : 0);
        check(!b.d.save_incomplete && b.save[n-1]==0xf0 && b.save[n]==255 && b.writes==n,
              "last page latch did not replace the first byte");
        unsigned mask=kind>=3 && op==2 ? 0xf7 : 0xff;
        for (unsigned i=1; i<n; ++i)
            check(b.save[i-1]==((37*i)&mask),"wrapped page data");
    }
}

static void stalled_finish(Bench& b) {
    for (unsigned kind : {0,3}) {
        b.reset();
        b.d.save_kind = kind;
        b.save[0x1234] = 0x55;
        b.spi(6,false);
        b.spi(2,true);
        if (kind) b.spi(0,true);
        b.spi(0x12,true);
        b.spi(0x34,true);
        b.step(AUX,0xa50000,4);
        b.advance(63);
        b.d.save_ready = 0;
        b.step(AUX,0,3); // disconnect on the last serial tick
        if (kind) {
            check(b.d.save_valid && !b.d.save_write && (b.step(AUX)&128),"stalled NOR read");
            b.d.save_ready = 1;
            b.step();
            b.step();
        }
        check(b.d.save_incomplete && !b.writes,"missed pending page on STOP");
        b.stall_save = true;
        check(b.status()==1,"stalled page status");
        uint8_t expected = kind ? 0x05 : 0xa5;
        for (int i=0; i<9000; ++i) {
            check(b.d.save_valid && b.d.save_write && b.d.save_addr == 0x1234 &&
                  b.d.save_wdata == expected,"stalled final write changed");
            check(!(b.step(AUX)&128),"page flush blocked SPI");
        }
        check(b.status()==1 && b.d.save_incomplete,"WIP lost while stalled past timer");
        b.stall_save = false;
        b.d.save_ready = 1;
        b.step(0,0,0,false);
        check(b.writes == 0 && b.d.save_valid,"stalled write accepted without CE");
        b.step();
        check(!b.d.save_incomplete && b.status()==0 && b.writes==1 && b.save[0x1234]==expected,
              "final byte completion after disconnect");
    }
}

static void flash_identity(Bench& b) {
    for (unsigned kind=0; kind<6; ++kind) {
        b.reset();
        b.d.save_kind = kind;
        const bool flash = kind >= 3;
        const uint8_t idle = kind == 1 ? 0xf0 : 0;
        auto id = [&](bool visible) {
            b.spi(0x9f,true);
            check(b.spi(0,true) == (visible ? 0x20 : 255), "backup manufacturer");
            check(b.spi(0,true) == (visible ? 0x40 : 255), "backup memory type");
            check(b.spi(0,false) == (visible ? kind+15 : 255), "backup density");
        };
        id(flash);
        b.spi(0x9f,true);
        check(b.spi(0,false) == (flash ? 0x20 : 255), "short identification");
        id(flash);
        b.spi(0xb9,true);
        b.spi(0,false);
        b.advance(120);
        check(b.status() == idle,"overlong sleep ignored");
        b.spi(0xb9,false);
        b.advance(120);
        id(false);
        check(b.status() == (flash ? 255 : idle),"sleep status");
        if (!flash) continue;
        b.spi(6,false); // WREN must not enable anything while asleep
        b.spi(0xab,true);
        b.spi(0,false);
        b.advance(1200);
        check(b.status() == 255,"overlong wake ignored");
        b.spi(0xab,false);
        for (int i=0; i<1200; ++i) b.step(0,0,0,false);
        id(false);
        check(b.status() == 255,"wake delay ignored");
        b.advance(1200);
        check(b.status() == 0 && b.writes == 0,"write enabled while asleep");
        // spi() spends one enabled tick writing AUX before starting the byte.
        b.spi(0xb9,false);
        b.spi(0xab,false);
        b.advance(1004);
        check(b.status() == 255,"wake completed mid-command");
        check(b.status() == 0,"still asleep after rejected status");
        b.spi(0xb9,false);
        b.spi(0xab,false);
        b.advance(1005);
        check(b.status() == 0,"first command after wake rejected");
        // A new command can issue on the same tick as CS release.
        b.step(AUX,0xb9a000,7);
        b.advance(64);
        b.step(AUX,0x05a040,7);
        b.advance(64);
        check(b.spi(0,false) == 255,"status accepted on sleep edge");
        b.spi(0xab,false);
        b.advance(1006);
        id(true);
        b.spi(6,false);
        b.spi(1,true);
        b.spi(0,false);
        id(false); // program busy
        b.spi(0xb9,false);
        b.advance(8192);
        id(true);
        b.spi(0xb9,false);
        b.reset();
        b.d.save_kind = kind;
        id(true);
    }
}

// A 24-bit READ packet on a 16-bit EEPROM returns the first byte
// during the low address transfer. Count that extra backend read even
// on an erased chip, where all returned data bytes look identical.
static void flash_reads(Bench& b) {
    for (unsigned kind : {0,3,4,5}) {
        b.reset();
        b.d.save_kind = kind;
        b.step(EXMEM,0x0800,2);
        b.cpu = 1;
        const unsigned size = kind ? 1u << (15+kind) : 65536;
        auto read_block = [&](unsigned base) {
            unsigned before = b.save_reads, old_writes = b.writes;
            b.spi(3,true);
            b.spi(base>>16,true);
            b.spi(base>>8,true);
            auto low = b.spi(base,true);
            if (!kind) check(low == b.save[base >> 8],"EEPROM first data byte");
            unsigned start = kind ? base : (base >> 8)+1;
            for (unsigned i=0; i<256; ++i)
                check(b.spi(0,i<255,i==127) == b.save[(start+i) % size],
                      "ARM7 READ address, chip wrap or byte order");
            check(b.status() == 0,"READ did not release chip select");
            check(b.save_reads-before == (kind ? 256 : 257) && b.writes == old_writes,
                  "READ address width or repeated storage request");
        };
        // Erased media hide a wrong chip selection. Two pages appear
        // blank on both parts, but only flash accepts a 24-bit PAGE WRITE.
        constexpr unsigned page = 0x30100;
        read_block(0);
        read_block(page);
        check(b.save_reads == (kind ? 512u : 514u),"erased page read count");
        b.spi(6,false);
        b.spi(0x0a,true);
        b.spi(page>>16,true);
        b.spi(uint8_t(page>>8),true);
        b.spi(uint8_t(page),true);
        for (unsigned i=0; i<256; ++i)
            b.spi(uint8_t(i ^ 0x5a),i<255);
        if (kind) {
            b.finish();
            check(b.writes == 256,"flash page write count");
            for (unsigned i=0; i<256; ++i)
                check(b.save[page+i] == (i ^ 0x5a),"flash page write contents");
        } else {
            check(!b.writes,"16-bit EEPROM accepted flash PAGE WRITE");
            b.spi(4,false); // clear the write-enable latch
        }
        read_block(page);
        for (unsigned a=0; a<size; ++a)
            b.save[a] = (a ^ (a >> 8) ^ (a >> 16)) & 255;
        for (unsigned base : {0xff80u,0x10700u,size-128,0u}) read_block(base);
    }
}

static void backup_types(Bench& b) {
    b.reset();
    b.d.save_kind = 1;
    b.spi(6,false);
    b.spi(10,true);
    b.spi(0x0f,true);
    b.spi(0x99,true);
    b.spi(0x55,false);
    b.finish(0xf0);
    check(b.save[0x10f] == 0x99 && b.save[0x100] == 0x55, "small EEPROM page wrap");
    b.spi(11,true);
    b.spi(0x0f,true);
    check(b.spi(0,false) == 0x99, "small EEPROM upper half");
    b.spi(5,true);
    check(b.spi(0,false) == 0xf0, "small EEPROM status");
    b.reset();
    b.d.save_kind = 2;
    b.spi(6,false);
    b.spi(2,true);
    b.spi(0xff,true);
    b.spi(0xff,true);
    b.spi(0x42,true);
    b.spi(0x56,false);
    b.finish();
    check(b.save[8191] == 0x42 && b.save[8160] == 0x56, "8 KiB page wrap");
    for (unsigned kind : {3,4,5}) {
        b.reset();
        b.d.save_kind = kind;
        unsigned top = (1u << (15+kind)) - 1;
        auto at = [&](unsigned op, bool data) {
            b.spi(op,true);
            b.spi(0xff,true);
            b.spi(0xff,true);
            b.spi(0xff,data);
        };
        b.spi(6,false);
        at(10,true);
        b.spi(0xf0,true);
        b.spi(0x50,false);
        b.finish();
        check(b.save[top] == 0xf0 && b.save[top-255] == 0x50, "flash write and page wrap");
        b.spi(6,false);
        at(2,true);
        b.spi(0x5a,false);
        b.finish();
        check(b.save[top] == 0x50, "NOR program only clears bits");
        at(11,true);
        b.spi(0,true);
        check(b.spi(0,false) == 0x50, "fast read");
        b.spi(6,false);
        at(0xdb,true);
        for (int i=0; i<300; ++i) b.step();
        check(b.writes == 3 && !b.d.save_valid && !b.d.save_incomplete,"page erase before deselection");
        b.step(AUX,0,3,false);
        check(!b.d.save_incomplete,"unaccepted SPI disable started an erase");
        b.step(AUX,0,3);
        b.stall_save = true;
        check(b.status() == 1 && b.status() == 1,"WIP lost during stalled erase");
        check(b.d.save_valid && b.d.save_incomplete && b.d.save_addr == top-255 && b.writes == 3,
              "stalled erase advanced");
        b.stall_save = false;
        b.spi(5,true);
        check(b.spi(0,false) == 1, "WIP during page erase");
        for (int i=0; i<256; ++i) b.step();
        check(b.save[top] == 255 && b.save[top-255] == 255, "flash erase");
        check(b.status() == 0 && b.writes == 259 && !b.d.save_incomplete,"erase completion");
        b.spi(6,false);
        b.spi(1,true);
        b.spi(4,false);
        b.finish(4);
        b.spi(6,false);
        at(0xdb,false);
        check(b.status() == 4 && b.writes == 259 && !b.d.save_incomplete,"protected flash erase");
    }
}

static void calendar(Bench& b) {
    b.reset();
    b.cpu = 1;
    // Start the read just before midnight. The whole response must
    // represent the time when the command byte was accepted.
    b.advance(TEST_RTC_HZ - 30*(1+TEST_RTC_HZ/200000));
    b.rtc_expect(0xa6,{0x24,0x02,0x28,6,0x63,0x59,0x59});
    b.rtc_expect(0x65,{0x24,0x02,0x29,0,0,0,0}); // reversed command
    b.rtc_write(0x26,{0x25,0x10,0x11}); // CS dropped partway through
    b.rtc_expect(0xa6,{0x24,0x02,0x29,0,0,0,0});

    // Roll back across a month and rewrite all seven fields. Reserved
    // bits in the counters must read as zero.
    b.rtc_write(0x64,{0x23,0xe2,0xe8,0xfa,0x23,0xd9,0xd9});
    b.rtc_expect(0xa6,{0x23,0x02,0x28,2,0x63,0x59,0x59});
    b.advance(TEST_RTC_HZ);
    b.rtc_expect(0xa6,{0x23,0x03,1,3,0,0,0});
    b.rtc_write(0x26,{0x99,0x12,0x31,6,0x23,0x59,0x59});
    b.advance(TEST_RTC_HZ);
    b.rtc_expect(0xa6,{0,1,1,0,0,0,0});
    b.rtc_write(0x26,{0x00,0x04,0x30,5,0x23,0x59,0x59});
    b.advance(TEST_RTC_HZ);
    b.rtc_expect(0xa6,{0,5,1,6,0,0,0});

    b.rtc_write(0x06,{0}); // 12-hour mode
    b.rtc_write(0x66,{0x11,0x59,0x59});
    b.advance(TEST_RTC_HZ);
    b.rtc_expect(0x67,{0x40,0,0}); // noon
    b.rtc_write(0x66,{0x49,0x35,0x42});
    b.rtc_write(0x06,{2});
    b.rtc_expect(0xe6,{0x61,0x35,0x42});
    b.rtc_write(0x06,{0});
    b.rtc_write(0x66,{0x51,0x59,0x59});
    b.advance(TEST_RTC_HZ);
    b.rtc_expect(0xa6,{0,5,2,0,0,0,0});

    b.rtc_write(0x76,{0xa5});
    b.rtc_write(0x36,{0x42});
    b.rtc_expect(0xf6,{0xa5});
    b.rtc_expect(0xb6,{0x42});
    b.rtc_write(0x06,{0x0b}); // reset with 24-hour mode and one user bit
    b.rtc_expect(0x86,{0x0a});
    b.rtc_expect(0xc6,{0});
    b.rtc_expect(0xa6,{0,1,1,0,0,0,0});
    b.rtc_expect(0xf6,{0});
    b.rtc_expect(0xb6,{0});
}

static void invalid_calendar(Bench& b) {
    b.reset();
    b.cpu = 1;
    b.rcnt(0x8144);
    b.rtc_write(0x46,{0x44});
    b.rtc_write(0x16,{0x80,0x80,0x80}); // both alarms at midnight on weekday 0
    b.rtc_write(0x56,{0x80,0x80,0x80});
    b.rtc_write(0x26,{0x24,0x02,0x28,6,0x23,0x59,0x60});
    // The correction waits for the first tick. Snapshot just before it.
    b.advance(TEST_RTC_HZ - 30*(1+TEST_RTC_HZ/200000));
    check(!b.rtc_edges,"early alarm on invalid seconds");
    b.rtc_expect(0xe6,{0x63,0x59,0x60});
    b.rtc_expect(0xa6,{0x24,0x02,0x29,0,0,0,0});
    check(b.rtc_edges == 1,"corrected carry missed shared alarm edge");
    b.rtc_expect(0x86,{0x32});
    b.rtc_expect(0x86,{2});

    // Time-only writes also carry on an invalid BCD digit below 0x59.
    b.rtc_write(0x66,{0x10,0x28,0x1a});
    b.advance(TEST_RTC_HZ);
    b.rtc_expect(0xe6,{0x10,0x29,0});
    b.rtc_write(0x26,{0x2a,0x13,0x32,7,0x24,0x60,0x58});
    b.rtc_expect(0xa6,{0,1,1,0,0,0,0x58});
    b.advance(TEST_RTC_HZ);
    b.rtc_expect(0xe6,{0,0,0x59});
    b.rtc_write(0x26,{0xa1,0,0,4,0x1a,0x4b,0});
    b.rtc_expect(0xa6,{0,1,1,4,0,0,0});
    b.rtc_write(0x26,{0x23,2,0x29,3,0,0,0});
    b.rtc_expect(0xa6,{0x23,3,1,3,0,0,0});
    b.rtc_write(0x26,{0x24,2,0x29,3,0,0,0});
    b.rtc_expect(0xa6,{0x24,2,0x29,3,0,0,0});
    b.rtc_write(0x06,{0}); // 12-hour mode
    b.rtc_write(0x66,{0x12,0x09,0x09});
    b.rtc_expect(0xe6,{0,0x09,0x09});
}

static void alarms(Bench& b) {
    b.reset();
    b.cpu = 1;
    b.rcnt(0x8144);
    b.rtc_write(0x46,{0x44});
    b.rtc_write(0x16,{0xfe,0xd2,0x80}); // weekday 6, 12 PM, minute 0
    b.rtc_write(0x56,{1,0x11,0x80}); // weekday and hour ignored
    b.rtc_expect(0x96,{0x86,0xd2,0x80});
    b.rtc_expect(0xd6,{1,0x11,0x80});
    b.rtc_write(0x66,{0x11,0x59,0x59});
    b.advance(TEST_RTC_HZ + 3);
    check(b.events == (1ULL<<39) && b.rtc_edges == 1,"shared alarm edge");
    b.rtc_expect(0x86,{0x32});
    b.rtc_expect(0x61,{2}); // reversed status read, flags cleared
    b.rtc_write(0x66,{0x11,0x59,0x59});
    b.advance(TEST_RTC_HZ + 3);
    check(b.rtc_edges == 1,"status read incorrectly released INT");
    b.rtc_write(0x46,{0});
    b.rtc_write(0x46,{0x44});
    b.rtc_expect(0x86,{0x32});
    b.rtc_write(0x66,{0x23,0x59,0x59});
    b.advance(TEST_RTC_HZ + 3);
    check(b.rtc_edges == 2,"independent alarm 2 edge");
    b.rtc_expect(0x86,{0x22});
    b.rtc_write(0x46,{4});
    b.rtc_write(0x16,{0x81,0x81,0x80}); // only the weekday is wrong
    b.rtc_write(0x66,{0,0x59,0x59});
    b.advance(TEST_RTC_HZ + 3);
    check(b.rtc_edges == 2,"nonmatching alarm");
    b.rtc_expect(0x86,{2});
    b.rtc_write(0x16,{0x80,0,0x80});
    b.rtc_write(0x66,{1,0x59,0x59});
    b.advance(TEST_RTC_HZ + 3);
    check(b.rtc_edges == 3,"independent alarm 1 edge");
    b.rtc_expect(0x86,{0x12});
}

static void system_sleep(Bench& b) {
    b.reset();
    b.cpu = 1;
    b.rcnt(0x8144);
    b.rtc_write(0x46,{2}); // minute edge, one second from midnight
    b.cpu = 0;
    b.step(AUX,0x05a040,7);
    b.d.sleep_tick = 1;
    for (unsigned i=0; i<TEST_RTC_HZ; ++i) b.step(0,0,0,false);
    b.d.sleep_tick = 0;
    check(b.rtc_edges == 1 && (b.step(AUX)&128),"RTC runs but SPI waits during sleep");
    b.advance(63);
    check(!(b.step(AUX)&128),"SPI failed to resume");
    b.cpu = 1;
    b.rtc_expect(0xa6,{0x24,0x02,0x29,0,0,0,0});
}

static void clock_output(Bench& b) {
    b.reset();
    b.cpu = 1;
    b.rtc_write(0x46,{2}); // per-minute edge while RCNT is disabled
    b.advance(TEST_RTC_HZ);
    b.rcnt(0x8100);
    b.advance(5);
    check(!b.events,"enabling RCNT generated a spurious interrupt");
    b.rtc_write(0x46,{0});
    b.rtc_write(0x46,{6});
    b.rtc_write(0x66,{0x15,0x45,0x59});
    b.advance(TEST_RTC_HZ + 3);
    check(b.rtc_edges == 1,"per-minute interrupt");
    b.rtc_expect(0x86,{2}); // status flags belong to alarms
    b.rtc_expect(0x67,{0x55,0x46,0});

    // The frequency mask and the alarm 1 minute byte share a register.
    b.rtc_write(0x46,{4});
    b.rtc_write(0x16,{1,2,0x85});
    b.rtc_write(0x46,{0});
    b.rtc_expect(0x96,{0x85});
    b.rtc_write(0x16,{0x10});
    b.rtc_write(0x46,{4});
    b.rtc_expect(0x96,{1,2,0x10});
    b.rtc_write(0x46,{1});
    b.advance(3);
    b.rtc_edges = 0;
    for (unsigned i=0; i<512; ++i) b.step(0,0,0,false);
    b.advance(TEST_RTC_HZ);
    check(b.rtc_edges == 16,"16 Hz output or CE gating");
    b.rcnt(0xc100);
    b.advance(TEST_RTC_HZ);
    check(b.rtc_edges == 16,"IRQ outside RCNT GPIO mode");
    if (TEST_RTC_HZ >= 65536) {
        b.rcnt(0x8144);
        b.rtc_write(0x46,{8});
        b.advance(3);
        b.rtc_edges = 0;
        b.advance(TEST_RTC_HZ);
        check(b.rtc_edges == 32768,"32.768 kHz output");
    }
    // At accelerated rates exercise two consecutive physical minute carries.
    // Edge mode stays asserted, the two periodic outputs recover themselves.
    if (TEST_RTC_HZ <= 65536) for (uint8_t mode : {2,3,7}) {
        b.reset();
        b.cpu = 1;
        b.rcnt(0x8144);
        b.rtc_write(0x46,{mode});
        b.advance(61u * TEST_RTC_HZ);
        check(b.rtc_edges == (mode == 2 ? 1u : 2u),"RTC minute pulse rearm");
    }
}

int main() {
    Bench bench;
    gamecard(bench);
    plain_blocks(bench);
    eeprom(bench);
    eeprom_pages(bench);
    page_latch(bench);
    stalled_finish(bench);
    flash_identity(bench);
    flash_reads(bench);
    backup_types(bench);
    calendar(bench);
    invalid_calendar(bench);
    alarms(bench);
    clock_output(bench);
    system_sleep(bench);
    std::puts("nds_card PASS: EXMEM, ROM stalls, DRQ, IRQ, page latches, EEPROM, flash reads and ID, sleep, WIP and CS, RTC calendar, alarms and IRQ");
}
