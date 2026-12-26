// SPDX-License-Identifier: GPL-3.0-or-later
// Exercise the Avalon slave against a stalling, registered loader interface.
#include "Vnds_host_port.h"
#include <cstdint>
#include <cstdio>
#include <initializer_list>
#include <stdexcept>

enum Op { Idle, Read, Write, Both };
struct Request {
    unsigned offset;
    Op op;
    uint32_t data=0;
    unsigned lanes=15;
    bool burst=true;
};

static void check(bool ok, const char* message) {
    if (!ok) throw std::runtime_error(message);
}

struct Test {
    Vnds_host_port d;

    void drive(Request r) {
        d.avs_address=r.offset;
        d.avs_read=r.op & Read;
        d.avs_write=bool(r.op & Write);
        d.avs_writedata=r.data;
        d.avs_byteenable=r.lanes;
        d.avs_burstcount=r.burst;
        d.clk=0;
        d.eval();
    }

    void tick() {
        d.clk=1;
        d.eval();
        d.clk=0;
        d.eval();
    }

    void quiet() {
        check(!d.host_read && !d.host_write && !d.host_stop,"unexpected loader request");
        check(!d.avs_writeresponsevalid && !d.avs_readdatavalid,"unexpected Avalon response");
    }

    void reset() {
        d.reset=1;
        d.host_waitrequest=0;
        drive({0x20,Write,0x3fff});
        check(d.avs_waitrequest && !d.host_read && !d.host_write && !d.host_stop,"request during reset");
        tick();
        quiet();
        d.reset=0;
        drive({0,Idle});
        // A leftover loader reply must not escape after reset.
        d.host_readdatavalid=d.host_error=1;
        tick();
        quiet();
        d.host_readdatavalid=d.host_error=0;
        check(!d.keys && !d.lid_closed && !d.pause && !d.pen_down &&
              !d.touch_x && !d.touch_y && !d.mic_sample && !d.rtc_bcd,"controls after reset");
        check(local({0x18,Read})==0x40000000 && !local({0x30,Read}),"cursor or shadow after reset");
    }

    void submit(Request r) {
        drive(r);
        quiet();
        check(!d.avs_waitrequest,"idle port stalled");
        tick();
    }

    uint32_t response(Op op, bool error) {
        check(!d.host_read && !d.host_write && !d.host_stop,"loader access during reply");
        check(d.avs_readdatavalid==(op!=Write) && d.avs_writeresponsevalid==(op==Write),
              "wrong Avalon response type");
        check(d.avs_response==(error ? 2 : 0),"wrong Avalon response code");
        return d.avs_readdata;
    }

    uint32_t local(Request r, bool error=false) {
        submit(r);
        drive({0,Idle});
        uint32_t value=response(r.op,error);
        tick();
        quiet();
        return value;
    }

    void forward(Request r, uint32_t address, uint32_t next, unsigned stalls,
                 bool error=false, bool wrong_valid=false) {
        d.host_waitrequest=1;
        submit(r);
        // The next command arrives immediately and stays asserted until accepted.
        drive({0x18,Read});
        for (unsigned i=0; i<=stalls; ++i) {
            d.host_waitrequest=i<stalls;
            d.eval();
            check(d.avs_waitrequest && !d.avs_writeresponsevalid && !d.avs_readdatavalid,
                  "premature response or second command accepted");
            bool stop=r.op==Write && address==8 && r.lanes==15 && r.data==0x53544f50;
            check(d.host_read==(r.op==Read) && d.host_write==(r.op==Write && !stop) &&
                  d.host_stop==stop &&
                  d.host_address==address && d.host_byteenable==r.lanes &&
                  d.host_writedata==r.data,"incorrect or unstable loader command");
            tick();
        }
        d.host_waitrequest=1;
        d.host_readdatavalid=(r.op==Read)!=wrong_valid;
        d.host_readdata=0xfedcba98;
        d.host_error=error;
        d.eval();
        quiet();
        check(d.avs_waitrequest,"accepted command before registered loader response");
        tick();
        d.host_readdatavalid=d.host_error=d.host_readdata=0;
        d.eval();
        auto value=response(r.op,error || wrong_valid);
        if (r.op==Read)
            check(value==(error || wrong_valid ? 0xffffffffu : 0xfedcba98u),"loader reply data");
        check(!d.avs_waitrequest,"queued cursor read not accepted with reply");
        tick();
        drive({0,Idle});
        check(response(Read,false)==next,"incorrect cursor advancement");
        tick();
        quiet();
    }

    void run() {
        d.pc=0x0380010402001234ull;
        d.drained=d.window_idle=d.grant_valid=d.running=d.memory_fault=0;
        d.host_readdata=d.host_readdatavalid=d.host_error=0;
        reset();
        constexpr uint32_t base=0x40000000;
        for (unsigned i=0; i<=0x14; i+=4)
            forward({i,Read},i,base,i,i==8);
        forward({8,Write,0x53544f50},8,base,40);
        for (unsigned lanes=1; lanes<15; ++lanes)
            forward({8,Write,0x53544f50,lanes},8,base,1,true);
        for (unsigned bit=0; bit<32; ++bit)
            forward({8,Write,0x53544f50u^(1u<<bit)},8,base,1,true);
        forward({8,Read,0x53544f50},8,base,1,true);
        forward({0x1c,Write,0x53544f50},base,base+4,2);
        local({0x18,Write,base});
        local({8,Both,0x53544f50},true);
        local({8,Write,0x53544f50,15,false},true);
        local({8,Write,0x53544f50,0},true);
        forward({0xc,Write,0x10000,7},0xc,base,2,true);
        forward({0x1c,Write,0x13572468,5},base,base+4,17);
        forward({0x1c,Read,0,10},base+4,base+8,0);
        for (Op op : {Read,Write}) {
            forward({0x1c,op},base+8,base+8,3,true);
            forward({0x1c,op},base+8,base+8,2,false,true);
        }
        local({0x18,Write,0x60008000});
        for (unsigned lanes=1; lanes<16; ++lanes) {
            uint32_t addr=0x60008000+4*(lanes-1);
            forward({0x1c,Write,0x12345678,lanes},addr,addr+4,lanes%4);
        }
        local({0x18,Write,0x7ffffffc});
        forward({0x1c,Read},0x7ffffffc,0x80000000,4);
        local({0x1c,Read},true);
        local({0x1c,Write},true);
        local({0x18,Write,0},true);
        local({0x18,Write,0x80000000},true);
        local({0x18,Write,base+2},true);
        check(local({0x18,Read})==0x80000000,"invalid cursor changed aperture");
        local({0x18,Write,base});
        local({0x1e,Read},true);
        local({0x08,Both},true);
        local({0x1c,Write,1,0},true);
        local({0x00,Read,0,15,false},true);
        for (unsigned offset : {0x18,0x20,0x24,0x28,0x30,0x34})
            local({offset,Write,offset==0x18 ? base+4 : 1,3},true);
        for (unsigned offset : {0x2c,0x38,0x3c}) local({offset,Write},true);
        check(local({0x18,Read})==base && !local({0x30,Read}),"partial write took effect");

        local({0x20,Write,0x1a56});
        check(!d.pause && d.lid_closed && d.keys==0xa56,"lid and keys");
        local({0x20,Write,0x2456});
        local({0x24,Write,0x84560abc});
        local({0x28,Write,0xabc});
        local({0x20,Write,0x4000},true);
        local({0x24,Write,0x1000},true);
        local({0x24,Write,0x10000000},true);
        local({0x28,Write,0x1000},true);
        check(d.pause && !d.lid_closed && d.keys==0x456 && d.pen_down &&
              d.touch_x==0xabc && d.touch_y==0x456 && d.mic_sample==0xabc,"control outputs");
        check(local({0x20,Read})==0x2456 && local({0x24,Read})==0x84560abc &&
              local({0x28,Read})==0xabc,"control readback");
        for (unsigned bit=1; bit<=16; bit*=2) {
            d.drained=bit==1; d.window_idle=bit==2; d.grant_valid=bit==4;
            d.running=bit==8; d.memory_fault=bit==16;
            check(local({0x2c,Read})==bit,"live status");
        }
        check(local({0x38,Read})==0x02001234 && local({0x3c,Read})==0x03800104,"PC ordering");
        local({0x30,Write,0x02030405});
        check(!d.rtc_bcd,"premature RTC update");
        local({0x34,Write,0x250101});
        local({0x30,Write,0x03040506});
        local({0x34,Write,0x01000000},true);
        check(d.rtc_bcd==0x25010102030405ull && local({0x30,Read})==0x03040506 &&
              local({0x34,Read})==0x250101,"RTC shadow or commit");
        local({0x34,Write,0x250102});
        check(d.rtc_bcd==0x25010203040506ull,"second RTC commit");

        for (bool stalled : {true,false}) {
            d.host_waitrequest=stalled;
            submit({8,Write,0x53544f50});
            check(d.host_stop,"missing pre-reset stop");
            tick();
            reset();
            d.host_waitrequest=stalled;
            submit({0x1c,Read});
            check(d.host_read,"missing pre-reset loader request");
            tick(); // Reset in ISSUE or after loader acceptance in REPLY.
            reset();
        }
    }
};

int main() try {
    Test t;
    t.run();
    std::puts("PASS nds_host_port: stalled loader, cursor, controls, errors and reset");
} catch (const std::exception& e) {
    std::fprintf(stderr,"FAIL nds_host_port: %s\n",e.what());
    return 1;
}
