// SPDX-License-Identifier: GPL-3.0-or-later
#include "Vnds_card.h"
#include <array>
#include <cstdint>
#include <cstdio>
#include <stdexcept>

#ifndef TEST_RTC_HZ
#define TEST_RTC_HZ 33513982
#endif

static constexpr uint32_t AUX=0x040001a0, CTRL=0x040001a4, CMD=0x040001a8,
                          EXMEM=0x04000204, DATA=0x04100010, RTC=0x04000138;

static void check(bool result, const char* what) {
    if (!result) throw std::runtime_error(what);
}

struct Bench {
    Vnds_card d;
    uint64_t events;
    std::array<uint8_t,1048576> save;
    unsigned reads, writes;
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
        if (ce && d.rom_ready && d.rom_valid) ++reads;
        if (ce && d.save_ready && d.save_valid && d.save_write) {
            save[d.save_addr] = d.save_wdata;
            ++writes;
        }
        d.clk = 1;
        d.eval();
        return value;
    }
    void reset() {
        cpu = reads = writes = 0;
        events = 0;
        d.save_kind = 0;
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
                check(d.save_valid && d.save_addr == a && d.save_wdata == tx,"EEPROM hold");
                check(step(AUX)&128,"missing SPI wait");
            }
            d.save_ready = 1;
            step(0,0,0,false);
            check(d.save_valid,"EEPROM accepted without CE");
        }
        check(step(AUX)&128,"last SPI tick");
        // NOR programming may need a second storage beat.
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
    void rtc_start() {
        step(RTC,0x72,1);
        step(RTC,0x76,1);
    }
    void rtc_send(uint8_t value) {
        for (int i=0; i<8; ++i) {
            step(RTC,0x74 | (value&1),1);
            step(RTC,0x76 | (value&1),1);
            value >>= 1;
        }
    }
    uint8_t rtc_recv() {
        uint8_t value = 0;
        for (int i=0; i<8; ++i) {
            step(RTC,0x64,1);
            step(RTC,0x66,1);
            value |= (step(RTC)&1) << i;
        }
        return value;
    }
    void rtc_stop() { step(RTC,0x72,1); }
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
    b.step(CMD,0xb8,1);
    b.step(CTRL,0xa7000000,15);
    for (unsigned n=0; !b.d.dma_req && n<100; ++n) b.step();
    check(b.step(DATA) == 0x1fc2 && b.reads == 128,"chip ID");
    b.step(CTRL,0xa0000000,15);
    b.events = 0;
    for (unsigned n=0; n<100; ++n) b.step();
    check(!b.d.dma_req && b.events == (1ULL<<51),"zero-size transfer");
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
    b.spi(0x56,true,true);
    b.spi(0x78,false);
    check(b.writes == 2 && b.save[0xab7f] == 0x56 && b.save[0xab00] == 0x78,
          "128-byte page wrap");
    b.finish();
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
    check(b.writes == 2 && b.events == 0,"protection or SPI IRQ");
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
            b.spi(n+page,held || n!=127,n==127);
        if (held) {
            for (int i=0; i<9000; ++i) b.step();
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
        for (int i=0; i<63; ++i) b.step();
        if (kind) {
            check(b.d.save_valid && !b.d.save_write,"NOR read before program");
            b.step();
        }
        b.d.save_ready = 0;
        b.step(AUX,0,3); // disconnect while the last storage beat is stalled
        uint8_t expected = kind ? 0x05 : 0xa5;
        for (int i=0; i<9000; ++i) {
            check(b.d.save_valid && b.d.save_write && b.d.save_addr == 0x1234 &&
                  b.d.save_wdata == expected,"stalled final write changed");
            check(b.step(AUX)&128,"SPI released before final write");
        }
        b.d.save_ready = 1;
        b.step(0,0,0,false);
        check(b.writes == 0 && b.d.save_valid,"stalled write accepted without CE");
        b.step();
        check(!(b.step(AUX)&128) && b.writes == 1 && b.save[0x1234] == expected,
              "final byte completion after disconnect");
        b.finish();
        check(b.writes == 1,"duplicate final write");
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
    check(b.save[0x10f] == 0x99 && b.save[0x100] == 0x55, "small EEPROM page wrap");
    b.finish(0xf0);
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
    check(b.save[8191] == 0x42 && b.save[8160] == 0x56, "8 KiB page wrap");
    b.finish();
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
        check(b.save[top] == 0xf0 && b.save[top-255] == 0x50, "flash write and page wrap");
        b.finish();
        b.spi(6,false);
        at(2,true);
        b.spi(0x5a,false);
        check(b.save[top] == 0x50, "NOR program only clears bits");
        b.finish();
        at(11,true);
        b.spi(0,true);
        check(b.spi(0,false) == 0x50, "fast read");
        b.spi(6,false);
        at(0xdb,true);
        for (int i=0; i<300; ++i) b.step();
        check(b.writes == 3 && !b.d.save_valid,"page erase before deselection");
        b.step(AUX,0,3);
        b.stall_save = true;
        check(b.status() == 1 && b.status() == 1,"WIP lost during stalled erase");
        check(b.d.save_valid && b.d.save_addr == top-255 && b.writes == 3,
              "stalled erase advanced");
        b.stall_save = false;
        b.spi(5,true);
        check(b.spi(0,false) == 1, "WIP during page erase");
        for (int i=0; i<256; ++i) b.step();
        check(b.save[top] == 255 && b.save[top-255] == 255, "flash erase");
        check(b.status() == 0 && b.writes == 259,"erase completion");
        b.spi(6,false);
        b.spi(1,true);
        b.spi(4,false);
        b.finish(4);
        b.spi(6,false);
        at(0xdb,false);
        check(b.status() == 4 && b.writes == 259,"protected flash erase");
    }
}

static void rtc(Bench &b) {
    b.reset();
    b.cpu = 1;
    b.rtc_start();
    b.rtc_send(0x46); // status 2
    b.rtc_send(2); // per-minute
    b.rtc_stop();
    for (int i=0; i<TEST_RTC_HZ; ++i) b.step();
    check(b.events == (1ULL<<39),"RTC minute interrupt");
    b.rtc_start();
    b.rtc_send(0xa6); // date/time
    for (int c : {0x24,0x02,0x29,0,0,0,0}) check(b.rtc_recv() == c,"leap day");
    b.rtc_stop();
    for (int status : {0x12,2}) {
        b.rtc_start();
        b.rtc_send(0x86);
        check(b.rtc_recv() == status,"status read-to-clear");
        b.rtc_stop();
    }
    b.rtc_start();
    b.rtc_send(0x66); // time
    b.rtc_send(0x15);
    b.rtc_send(0x45);
    b.rtc_send(0x34);
    b.rtc_stop();
    b.rtc_start();
    b.rtc_send(0x67); // reversed time read command
    for (int c : {0x55,0x45,0x34}) check(b.rtc_recv() == c,"time readback");
    b.rtc_stop();
}

int main() {
    Bench bench;
    gamecard(bench);
    eeprom(bench);
    eeprom_pages(bench);
    stalled_finish(bench);
    backup_types(bench);
    rtc(bench);
    std::puts("nds_card PASS: EXMEM, ROM stalls, DRQ, IRQ, EEPROM, flash, WIP and CS, RTC");
}
