// SPDX-License-Identifier: GPL-3.0-or-later
// The DS component with the actual FES GP driver and no device access.
#include "Vfes_de25_nds.h"
#include "native/artifacts.hpp"
#include "native/de25_core_contract.hpp"
#include "native/fes_gp.hpp"
#include "native/hardware.hpp"
#include "native/menu_display.hpp"
#include "native/linux/de25_computer_mmio.hpp"
#include "de25_standard_descriptor.hpp"
#include "image.h"
#include "native/de25_nds_stream.hpp"
#include <chrono>
#include <cstdio>
#include <optional>
using namespace mister;
using namespace mister::native;
using namespace mister::native::generated;

void pass(const Error& e,const char* op) {
    if (!e.ok()) throw std::runtime_error(std::string(op)+" "+e.message);
}

struct Card {
    Bytes data;
    uint64_t file_size() const { return data.size(); }
    Error ReadExact(uint64_t offset, uint8_t* out, size_t count) const {
        check(offset <= data.size() && count <= data.size()-offset && count <= 16384, "card read bounds");
        std::copy_n(data.data()+offset, count, out);
        return {};
    }
};

constexpr auto loader_base = FesDe25NdsLoaderPeripheralOffset;
constexpr auto idle = FesDe25NdsLoaderSessionDrained | FesDe25NdsLoaderSessionWindowIdle;
constexpr auto granted = idle | FesDe25NdsLoaderSessionGrantValid;
constexpr auto held = FesDe25NdsLoaderStatusMemoryReady | FesDe25NdsLoaderStatusDrained;
constexpr auto staged = held | FesDe25NdsLoaderStatusStaging | FesDe25NdsLoaderStatusLoaded;
constexpr auto stop_mask = held | FesDe25NdsLoaderStatusRunning | FesDe25NdsLoaderStatusMemoryFault;

struct Board final : Mmio, Clock {
    Vfes_de25_nds d;
    Bytes ram=Bytes(0x940000,0xac), rom=Bytes(0x10000,0x24);
    bool ar=false, aw=false, w=false;
    unsigned beats=0, bresp=0, commands=0, ticks=0, writes=0, capture=0;
    uint32_t addr=0, strobe=0, payload[8]={};
    Board() {
        d.reset_n=d.scanout_reset_n=d.window_reset_n=d.pixel_reset_n=0;
        d.axi_reset=1;
        d.memory_ready=d.video_ready=d.stream_ready=d.clock_fault=0;
        d.computer_read=d.computer_write=d.loader_read=d.loader_write=0;
        d.window_read=d.window_write=d.scanout_read=d.scanout_write=0;
        d.window_byteenable=d.loader_byteenable=d.computer_byteenable=15;
        d.avm_waitrequest=d.avm_readdatavalid=d.avm_response=0;
        d.win_readdatavalid=d.win_response=0;
        d.axi_rlast=1;
        d.axi_bresp=d.axi_rresp=0;
        step(10);
        d.reset_n=d.scanout_reset_n=d.window_reset_n=d.pixel_reset_n=1;
        d.axi_reset=0;
        d.memory_ready=d.video_ready=d.stream_ready=1;
        step(200);
    }
    uint64_t NowMs() const override {
        return std::chrono::duration_cast<std::chrono::milliseconds>(
            std::chrono::steady_clock::now().time_since_epoch()).count();
    }
    void step(unsigned n=1) {
        while(n--) {
            ++ticks;
            d.clk_sys=0;
            d.pixel_clk=ticks%4<2;
            d.axi_awready=ticks%3!=1; d.axi_wready=ticks%5!=1; d.axi_arready=ticks%7!=4;
            d.axi_rvalid=ar; d.axi_bvalid=aw && w;
            if(ar) for (unsigned i=0;i<8;i++) d.axi_rdata[i]=
                addr>=0x20000000 ? word(rom,addr-0x20000000+i*4) : word(ram,addr+i*4);
            d.win_waitrequest=ticks%3==2;
            d.win_writeresponsevalid=bresp && ticks%11==1;
            d.eval();
            if(d.avm_read||d.win_read) throw std::runtime_error("unexpected display read");
            if(d.win_writeresponsevalid) --bresp;
            if(d.win_write && !d.win_waitrequest) {
                if(!beats) beats=d.win_burstcount;
                check(beats && d.win_address>=0x30000000 && d.win_address<0x40000000,"grant overflow");
                if(!--beats) ++bresp;
                ++capture;
            }
            if(d.axi_awvalid && d.axi_awready) { addr=d.axi_awaddr; aw=true; }
            if(d.axi_arvalid && d.axi_arready) { addr=d.axi_araddr; ar=true; }
            if(d.axi_wvalid && d.axi_wready) {
                w=true; strobe=d.axi_wstrb;
                for(unsigned i=0;i<8;i++) payload[i]=d.axi_wdata[i];
            }
            if(d.axi_bvalid && d.axi_bready) {
                for(unsigned i=0;i<8;i++) {
                    const auto mask=(strobe>>(4*i))&15;
                    if(!mask) continue;
                    if(addr>=0x20000000) store(rom, addr-0x20000000+i*4, payload[i],mask);
                    else store(ram, addr+i*4, payload[i],mask);
                }
                ++writes;
                aw=w=false;
            }
            if(d.axi_rvalid && d.axi_rready) ar=false;
            d.clk_sys=1; d.eval();
        }
    }
    Error Read32(uint32_t off,uint32_t* value) override {
        if (off>=loader_base && off<loader_base+FesDe25NdsLoaderSpan) {
            *value=reg(off-loader_base);
            return {};
        }
        check(off>=De25ComputerCpuBase && off<De25ComputerCpuBase+32,"wrong register range");
        d.computer_address=off-De25ComputerCpuBase;
        d.computer_read=1;
        step();
        d.computer_read=0;
        check(d.computer_readdatavalid && !d.computer_response,"computer read failed");
        *value=d.computer_readdata; return {};
    }
    Error Write32(uint32_t off,uint32_t value) override {
        if (off>=loader_base && off<loader_base+FesDe25NdsLoaderSpan) {
            reg(off-loader_base,value);
            return {};
        }
        check(off==De25ComputerCpuBase+12,"wrong GPO");
        ++commands;
        d.computer_address=12;
        d.computer_writedata=value;
        d.computer_write=1;
        step();
        d.computer_write=0;
        check(d.computer_writeresponsevalid && !d.computer_response,"computer write failed");
        return {};
    }
    uint32_t reg(unsigned a,std::optional<uint32_t> v={},bool err=false) {
        check(!d.loader_waitrequest,"busy register bridge");
        d.loader_address=a; d.loader_read=!v; d.loader_write=bool(v);
        d.loader_writedata=v.value_or(0);
        step();
        d.loader_read=d.loader_write=0;
        for(int i=0;i<100 && !d.loader_readdatavalid && !d.loader_writeresponsevalid;i++) step();
        check(d.loader_readdatavalid==!v && d.loader_writeresponsevalid==bool(v) &&
              d.loader_response==(err?2:0),"bad loader response at "+std::to_string(a));
        return d.loader_readdata;
    }
    uint32_t window(unsigned a,std::optional<uint32_t> v={}) {
        d.window_address=a; d.window_read=!v; d.window_write=bool(v);
        d.window_writedata=v.value_or(0);
        step();
        d.window_read=d.window_write=0;
        check(d.window_readdatavalid==!v && d.window_writeresponsevalid==bool(v) &&
              !d.window_response,"bad window access");
        return d.window_readdata;
    }
    void grant(unsigned epoch) {
        check(window(8)==6,"window not idle");
        window(0x10,0x30000000); window(0x18,0x10000000); window(0x1c,epoch); window(12,1);
        step(15);
        check(window(8)==7 && reg(FesDe25NdsLoaderSessionStatusOffset)==granted,"grant not synchronized");
    }
    void drain() {
        for(int i=0;i<512 && reg(FesDe25NdsLoaderSessionStatusOffset)!=granted;i++) step();
        step(16);
        check(window(8)==7 && reg(FesDe25NdsLoaderSessionStatusOffset)==granted &&
              !ar && !aw && !w && !bresp && !beats,"failed drain");
        window(12,2); step(16);
        check(window(8)==6 && reg(FesDe25NdsLoaderSessionStatusOffset)==idle,"failed clear");
    }
    void stage(const nds::LaunchImage<Card>& image, const Bytes* save) {
        check(d.exec_reset,"guest must be held during staging");
        image.stage(*this,*this,NowMs()+600000,save,loader_base);
        check(d.exec_reset && reg(FesDe25NdsLoaderStatusOffset)==staged,"staging released guest");
        check(word(ram,0x800000)==(save ? word(*save,0) : 0xffffffffu),"backup staging");
        check(word(ram,0x93fffc)==0xffffffffu,"erased firmware");
        check(word(ram,0x418000)==0xacacacacu && word(ram,0x435000)==0xacacacacu,"reserved RAM changed");
        std::puts("PASS complete memory upload, FF tail, readback and guest held");
        std::fflush(stdout);
    }
    void keys(uint32_t expected) {
        for(int i=0;i<4000;i++) {
            if(word(ram,0x10000)==(0x80000000u|(expected&1023)) &&
                word(ram,0x10004)==(0x80000000u|expected)) return;
            step();
        }
        std::fprintf(stderr,"keys %x received %08x %08x PCs %08x %08x\n",
            expected,word(ram,0x10000),word(ram,0x10004),
            reg(FesDe25NdsLoaderArm9PcOffset),reg(FesDe25NdsLoaderArm7PcOffset));
        throw std::runtime_error("guest input mismatch");
    }
};
int main(int argc,char** argv) try {
    check(argc==2,"keys.nds required");
    Card card{read_file(argv[1],1<<20)};
    check(card.data.size()%4==0 && card.data.size()+32<0x10000,"unexpected fixture length");
    card.data.push_back(0xf1);
    nds::LaunchImage<Card> image(card,512);
    Board b;
    De25ComputerMmio regs(b);
    FesGp gp(regs,b,FesGpTransport::de25_computer);
    FesGpCoreDriver driver(gp);
    MenuDisplayDriver display(gp,b);
    auto desc=mister_test::De25StandardShellDescriptor("fes.nds");
    desc.build.id="00112233445566778899aabbccddeeff";
    desc.interfaces.push_back({"fes.memory.hps-ddr",1,0,true});
    desc.interfaces.push_back({"fes.fabric.de25-hps-window",1,0,true});
    desc.interfaces.push_back({"fes.capture.de25-native",1,0,false});
    pass(CheckDe25StandardComputerContract(desc),"shell contract");
    auto package=desc;
    package.interfaces.push_back({"fes.fabric.de25-nds-loader",1,0,true});
    check(!CheckDe25StandardComputerContract(package).ok(),"unregistered DS loader admitted");
    CoreDriverContext ctx;
    ctx.expected_core=desc.core.id;
    ctx.descriptor=&desc;
    uint64_t deadline=b.NowMs()+30000;
    driver.BeginSession();
    desc.build.id[0]='2';
    check(!driver.Identify(ctx,deadline).error.ok() && b.d.exec_reset,"wrong identity accepted");
    desc.build.id[0]='0';
    driver.BeginSession();
    pass(driver.Identify(ctx,deadline).error,"identity");
    pass(driver.WaitVideoReady(deadline),"video");
    check(driver.OwnsAudio(),"audio capability");
    pass(driver.Quiesce(ctx,deadline).error,"initial quiesce");
    pass(display.Configure(deadline),"display configure");
    MenuDisplayInfo info;
    pass(display.ReadInfo(deadline,&info),"display info");
    check(info.configured && info.quiesced && !info.enabled && info.picture.x==160 &&
          info.picture.y==0 && info.picture.w==960 && info.picture.h==720,"display layout");
    check(!display.SetPresenterSuppressed(true,deadline).ok(),"enabled presenter while quiesced");
    std::puts("PASS standard shell admission, reject unknown DS loader, reject wrong build, identify, quiesce and configure");
    // A loader from another version must fail the probe before the first write.
    struct WrongVersion {
        unsigned reads=0;
        bool wrote=false;
        Error Read32(uint32_t off,uint32_t* value) {
            ++reads;
            *value=off==loader_base+FesDe25NdsLoaderIdOffset ? FesDe25NdsLoaderId : 0x00020000;
            return {};
        }
        Error Write32(uint32_t,uint32_t) { wrote=true; return {}; }
    } wrong;
    bool rejected=false;
    try { image.stage(wrong,b,b.NowMs()+30000,nullptr,loader_base); }
    catch (const std::runtime_error&) { rejected=true; }
    check(rejected && wrong.reads==2 && !wrong.wrote,"wrong loader version reached staging");
    std::puts("PASS incompatible DS loader version rejected before writes");
    b.stage(image,nullptr);
    check(std::equal(card.data.begin(),card.data.end(),b.rom.begin()) &&
          b.rom[card.data.size()]==0x24,"bad card tail strobes");
    deadline=b.NowMs()+30000;
    pass(driver.Start(ctx,deadline).error,"release without grant");
    b.reg(FesDe25NdsLoaderCmdOffset,FesDe25NdsLoaderCmdRun,true);
    check(b.d.exec_reset && b.reg(FesDe25NdsLoaderStatusOffset)==staged,"started without grant");
    pass(driver.Quiesce(ctx,deadline).error,"hold loaded image");
    b.grant(1);
    b.reg(FesDe25NdsLoaderCmdOffset,FesDe25NdsLoaderCmdRun,true);
    pass(driver.Start(ctx,deadline).error,"release");
    check(b.d.exec_reset && b.reg(FesDe25NdsLoaderStatusOffset)==staged,"mailbox started guest");
    b.reg(FesDe25NdsLoaderKeysOffset,FesDe25NdsLoaderPause);
    b.reg(FesDe25NdsLoaderCmdOffset,FesDe25NdsLoaderCmdRun);
    b.step(1000);
    constexpr auto active = FesDe25NdsLoaderSessionRunning | FesDe25NdsLoaderSessionGrantValid;
    check(b.reg(FesDe25NdsLoaderSessionStatusOffset)==active &&
          word(b.ram,0x10000)==0 && word(b.ram,0x10004)==0,"pause failed");
    pass(display.Enable(deadline),"enable display");
    pass(display.ReadInfo(deadline,&info),"running display");
    check(info.enabled && !info.quiesced && !info.faulted,"wrong active display");
    pass(display.SetPresenterSuppressed(true,deadline),"CPU HDMI claim");
    pass(display.SetScanoutCrop(true,deadline),"960 crop");
    pass(display.SetScanoutCrop(false,deadline),"1280 with overlay");
    check(!display.Submit(0,1,deadline).ok(),"GP bypassed kernel scanout");
    pass(display.SetPresenterSuppressed(false,deadline),"CPU HDMI release");
    std::puts("PASS CPU HDMI presenter claim, crop, release, invalid state and kernel-only submission");
    b.reg(FesDe25NdsLoaderKeysOffset,0); b.keys(0);
    std::puts("PASS staged dual CPU program, RUN blocked until grant and release, pause, display enable");
    const unsigned hid[]={29,27,42,40,79,80,82,81,26,20,4,22,15};
    for(unsigned i=0;i<13;i++){
        KeyboardHidRows rows{};
        rows[hid[i]/16]=1u<<(hid[i]&15);
        pass(driver.SetKeyboardHid(rows,deadline),"key");
        b.keys(1u<<i);
    }
    b.reg(FesDe25NdsLoaderKeysOffset,0x1001); b.keys(0x1001);
    pass(driver.SetKeyboardHid({},deadline),"keyboard neutral");
    b.keys(0x1001); // The loader still holds the lid closed.
    b.reg(FesDe25NdsLoaderKeysOffset,0); b.keys(0);
    const unsigned remap[]={6,7,5,4,0,1,2,3};
    for(unsigned port=0;port<2;port++){
        for(unsigned i=0;i<8;i++){
            pass(driver.SetController(port,1u<<i,0,deadline),"pad");
            b.keys(1u<<remap[i]);
        }
        pass(driver.SetController(port,0,0,deadline),"pad neutral"); b.keys(0);
    }
    pass(driver.SetController(0,0x1,0,deadline),"pad up");
    pass(driver.SetController(1,0x10,0,deadline),"pad A");
    b.reg(FesDe25NdsLoaderKeysOffset,0x400); b.keys(0x441);
    pass(driver.SetController(0,0,0,deadline),"pad up released"); b.keys(0x401);
    b.reg(FesDe25NdsLoaderKeysOffset,0); b.keys(1);
    check(!driver.SetController(0,0x100,0,deadline).ok(),"unrepresentable input accepted");
    std::puts("PASS all 12 HID keys, lid, both eight-button ports, simultaneous sources, loader keys, release and invalid mask");
    b.reg(FesDe25NdsLoaderCmdOffset,FesDe25NdsLoaderCmdStop);
    check((b.reg(FesDe25NdsLoaderStatusOffset)&stop_mask)==held && b.d.exec_reset,"STOP failed");
    b.reg(FesDe25NdsLoaderCursorOffset,FesDe25NdsLoaderRamBase+0x10000);
    check(b.reg(FesDe25NdsLoaderDataOffset)==0x80000001 &&
          b.reg(FesDe25NdsLoaderDataOffset)==0x80000001,"guest output readback");
    pass(driver.Quiesce(ctx,deadline).error,"normal quiesce");
    b.drain();
    const Bytes restored(512,0x5e);
    b.stage(image,&restored);
    deadline=b.NowMs()+30000;
    b.grant(2);
    pass(driver.Start(ctx,deadline).error,"second release");
    b.reg(FesDe25NdsLoaderCmdOffset,FesDe25NdsLoaderCmdRun); b.keys(0);
    pass(driver.SetController(0,0x80,0,deadline),"Start key"); b.keys(8);
    pass(driver.Quiesce(ctx,deadline).error,"hold live machine");
    b.drain();
    check(b.d.exec_reset && b.reg(FesDe25NdsLoaderStatusOffset)==held &&
          b.capture>0,"Hold failed to reset guest");
    pass(driver.Start(ctx,deadline).error,"empty release");
    b.grant(3); b.reg(FesDe25NdsLoaderCmdOffset,FesDe25NdsLoaderCmdRun,true);
    check(b.d.exec_reset,"guest resumed");
    pass(driver.Quiesce(ctx,deadline).error,"third quiesce");
    b.drain();
    b.d.reset_n=0; b.step(3); b.d.reset_n=1; b.step(3);
    driver.BeginSession();
    check(!driver.Identify(ctx,deadline).error.ok() && b.d.exec_reset,"transport epoch loss ignored");
    std::printf("PASS STOP and readback, regrant, live Hold, no resume, reset fault commands=%u ticks=%u writes=%u capture=%u\n",
        b.commands,b.ticks,b.writes,b.capture);
} catch(const std::exception& e){ std::fprintf(stderr,"FAIL %s\n",e.what());return 1; }
