// SPDX-License-Identifier: GPL-3.0-or-later
#include "Vnds_machine.h"
#include "Vnds_machine___024root.h"
#include "image.h"
#include "storage.h"
#include "input.h"
#include "panels.h"
#include "gx_store.h"
#include <algorithm>
#include <array>
#include <bitset>
#include <charconv>
#include <ctime>
#include <iostream>
#include <map>
#include <memory>
#include <optional>
#include <set>
#include "controls.h"

static constexpr int dots = 256*192;
static constexpr unsigned line_cycles = 2130, raster_cycles = line_cycles*263;
using Panels = std::array<uint16_t, dots*2>;

static void capture(const Panels& pixels, const std::string& path) {
    std::ofstream out(path, std::ios::binary);
    out << "P6\n256 384\n255\n";
    for (unsigned rgb : pixels)
        for (unsigned shift : {0, 5, 10}) out.put(char(((rgb >> shift) & 31)*255/31));
    out.close();
    check(bool(out), "could not save raw panel capture");
}

static uint64_t wall_clock() {
    auto t = std::time(nullptr);
    auto now = std::localtime(&t);
    check(now != nullptr, "cannot read local clock");
    uint64_t bcd = 0;
    for (int v : {now->tm_year % 100, now->tm_mon + 1, now->tm_mday, now->tm_wday,
                  now->tm_hour, now->tm_min, now->tm_sec})
        bcd = bcd*256 + 16*(v/10) + v%10;
    return bcd;
}

struct Machine {
    Vnds_machine dut;
    GXStore gx;
    Image image;
    const Bytes original_save;
    Bytes flash, save;
    Panels pixels{}, scan{};
    std::vector<int16_t> sound;
    uint64_t ticks = 0, waits = 0;
    unsigned rom_words = 0, save_reads = 0, save_writes = 0;
    unsigned gx_front_max = 0, gx_rejected = 0, gx_late = 0;
    unsigned main_writes = 0;
    std::bitset<1024> written_pages;
    unsigned frames = 0, count = 0, raster = 0;
    bool dirty = false, stalls = false;
    bool blowing = false;
    uint16_t noise = 0xace1;
    unsigned local_dma_writes = 0, stream_ticks = 0;
    std::map<uint32_t, unsigned> misses;
    bool trace = false;
    std::map<uint32_t, unsigned> accesses[2];
    uint64_t first_fault = 0;
    unsigned thumb_seen = 0;

    Machine(const std::string& path, const std::string& system, const std::string& backup,
            unsigned capacity)
        : image(read_file(path, Image::max_size)), original_save(read_backup(backup)),
          save(original_save) {
        if (!system.empty()) {
            image.bios(false, system+"/bios9.bin");
            image.bios(true, system+"/bios7.bin");
            flash = read_file(system+"/firmware.bin", 0x40000);
            image.profile(flash);
        }
        if (!save.empty()) {
            check(!capacity || save.size() == capacity, "backup size mismatch");
            capacity = save.size();
        }
        if (!capacity) capacity = 65536;
        const auto unit = image.rom.at(0x12);
        dut.dsi_memory = unit == 2 || unit == 3;
        if (dut.dsi_memory) {
            image.ram.resize(1u << 25);
            for (const auto& region : image.extended) {
                check(region.offset <= image.ram.size() && region.bytes.size() <= image.ram.size()-region.offset,
                      "DSi boot region outside backing RAM");
                std::copy(region.bytes.begin(), region.bytes.end(), image.ram.begin()+region.offset);
            }
        }
        dut.rom_size_code = image.ram.at(0x3ff801);
        dut.save_kind = nds::save_kind(capacity);
        if (!image.initial_public_save.empty()) {
            check(image.initial_public_save.size() == capacity, "DSi public save size mismatch");
            if (save.empty()) save = image.initial_public_save;
        }
        if (save.empty()) save.resize(capacity, 0xff);
        dut.entry = Image::start;
        dut.mic_sample = 0;
        dut.keys = dut.pen_down = dut.lid_closed = 0;
        dut.touch_x = dut.touch_y = 256;
        dut.firmware_present = !flash.empty();
        dut.firmware_data = 0;
        dut.cpu_ram_data = dut.mem_rdata = dut.rom_rdata = dut.save_rdata = 0;
        dut.mem_ready = dut.rom_ready = dut.save_ready = 1;
        dut.rtc_bcd = wall_clock();
        dut.ce = 1;
        dut.reset = 1;
        dut.clk = 0;
        dut.eval();
        gx.drive(dut);
        dut.clk = 1;
        dut.eval();
        dut.reset = 0;
    }

    void frame(Controls* controls = nullptr) {
        // Match nds_session. A press takes effect on the next audio sample,
        // but releasing M restores silence before the next SPI conversion.
        if (!blowing) dut.mic_sample = 0;
        sound.clear();
        rom_words = save_reads = save_writes = 0;
        gx_front_max = gx_rejected = gx_late = 0;
        main_writes = 0;
        written_pages.reset();
        for (auto& cpu : accesses) cpu.clear();
        // A host frame always advances the same time, so --at and SDL can
        // open the lid even when the LCD stops halfway through a scanline.
        unsigned held = 0;
        for (unsigned i = 0; i < 2*raster_cycles;) {
            // GX can keep moving while the whole guest waits for a row.
            // Only guest enables advance the script, bus phase and audio.
            dut.ce = !dut.gx_hold;
            if (dut.ce && controls && !(i & 4095)) controls->poll();
            dut.clk = 0;
            dut.mem_ready = !stalls || ((ticks*37u % 19) > 4);
            dut.eval();
            // Advance the wait pattern even if ticks is frozen by gx_hold.
            gx.drive(dut, !dut.gx_valid || !stalls || (ticks+held)%11 >= 3);
            if (!dut.ce) {
                if (++held > 16*raster_cycles) throw std::runtime_error("GX hold did not clear");
                dut.clk = 1;
                dut.eval();
                if (dut.pixel_valid || dut.sample_valid)
                    throw std::runtime_error("unexpected output during GX hold");
                continue;
            }
            const bool asleep = dut.sleeping;
            if ((dut.thumb & 1) && uint32_t(dut.pc) >= 0x7ffc && uint32_t(dut.pc) < 0x8004)
                ++stream_ticks;
            const bool enabled = dut.bus_ce;
            if (enabled != (!asleep && (i & 1))) throw std::runtime_error("unexpected bus clock");
            if (enabled) {
                // Sample before the enabled edge. A frame spans the VBlank
                // list swap, and idle master clocks can repeat an event.
                const unsigned gx_trace = dut.rootp->
                    nds_machine__DOT__bus__DOT__peripherals__DOT__video__DOT__geometry__DOT__gx_trace;
                gx_front_max = std::max(gx_front_max, gx_trace & 8191u);
                gx_rejected += (gx_trace >> 13) & 1;
                gx_late += gx_trace >> 14;
                if (dut.mem_valid) {
                    check(!(dut.mem_addr & 3), "unaligned RAM request");
                    dut.mem_rdata = word(image.ram, dut.mem_addr);
                    auto line = dut.mem_addr & ~31u;
                    auto lo = word(image.ram, line | ((dut.cpu_word & 7) << 2));
                    auto hi = word(image.ram, line | ((dut.cpu_word >> 3) << 2));
                    dut.cpu_ram_data = uint64_t(hi) << 32 | lo;
                    if (!dut.mem_ready) ++waits;
                    else if (dut.mem_wstrb) {
                        store(image.ram, dut.mem_addr, dut.mem_wdata, dut.mem_wstrb);
                        if (trace && dut.mem_addr < 0x400000) {
                            ++main_writes;
                            written_pages.set(dut.mem_addr >> 12);
                        }
                        if (dut.mem_addr >= 0x12000 && dut.mem_addr < 0x12200 &&
                            uint32_t(dut.pc) >= 0x104 && uint32_t(dut.pc) < 0x114)
                            ++local_dma_writes;
                    }
                }
                if (dut.rom_valid) {
                    ++rom_words;
                    size_t a = dut.rom_addr;
                    uint32_t data = 0;
                    for (unsigned i = 0; i < 4; ++i) {
                        uint32_t byte = a+i < image.rom.size() ? image.rom[a+i] : 0xff;
                        data |= byte << (8*i);
                    }
                    dut.rom_rdata = data;
                }
                if (dut.save_valid) {
                    if (dut.save_write) ++save_writes;
                    else ++save_reads;
                    dut.save_rdata = save.at(dut.save_addr);
                    if (dut.save_write) {
                        save[dut.save_addr] = dut.save_wdata;
                        dirty = true;
                    }
                }
                if (dut.firmware_present) dut.firmware_data = flash.at(dut.firmware_addr);
                for (int port = 0; port < 2; ++port) {
                    if (!((dut.transaction_valid >> port) & 1)) continue;
                    auto addr = uint32_t(dut.transaction_addr >> (port*32));
                    if (trace && (addr >> 24) == 4) {
                        auto key = addr | ((dut.transaction_write >> port) & 1);
                        if (accesses[port].size() < 1024 || accesses[port].count(key))
                            ++accesses[port][key];
                    }
                    if ((dut.unmapped >> port) & 1) {
                        if (misses.size() < 32 || misses.count(addr)) ++misses[addr];
                    }
                }
            }
            dut.clk = 1;
            dut.eval();
            ++i;
            ++ticks;
            thumb_seen |= dut.thumb;
            if (dut.fault && !first_fault) {
                first_fault = ticks;
                std::cerr << "undefined instruction on ARM" << (dut.fault & 1 ? 9 : 7)
                          << " at tick " << ticks << "\n";
            }
            // The edge entering sleep can still deliver a pixel or sample.
            if (asleep && (dut.pixel_valid || dut.sample_valid))
                throw std::runtime_error("unexpected output while sleeping");
            if (dut.pixel_valid) {
                check(count < dots && count == unsigned(dut.pixel_y*256 + dut.pixel_x), "raster order");
                scan[count] = dut.top_rgb;
                scan[count+dots] = dut.bottom_rgb;
                if (++count == dots) pixels = scan;
            }
            // VCOUNT can advance or repeat blank lines. Host time stays
            // fixed, but check complete screens at the actual LCD wrap.
            if (enabled && ++raster % line_cycles == 0) {
                const unsigned line = dut.rootp->nds_machine__DOT__bus__DOT__peripherals__DOT__line;
                const unsigned old = raster / line_cycles - 1;
                if (old >= 202 && old <= 212 && line >= 202 && line <= 212)
                    raster = line * line_cycles;
                else if (raster == raster_cycles) {
                    check(!line && count == dots, "short frame");
                    count = raster = 0;
                } else check(line == old+1, "unexpected VCOUNT transition");
            }
            if (dut.sample_valid) {
                // Optional synthetic blowing into the microphone. The runner
                // never opens a host recording device.
                noise = (noise >> 1) ^ ((noise & 1) ? 0xb400 : 0);
                dut.mic_sample = blowing ? (noise & 0xfff) : 0;
                sound.push_back(int16_t(dut.left));
                sound.push_back(int16_t(dut.right));
            }
        }
        ++frames;
        // Interactive play and some diagnostics only call report() on exit.
        if (trace)
            std::cout << "GX frame " << frames << " front max=" << gx_front_max
                      << " rejected=" << gx_rejected << " late=" << gx_late << "\n";
    }

    void report() const {
        std::cout << "frame " << frames << " pc9=0x" << std::hex << uint32_t(dut.pc)
                  << " pc7=0x" << uint32_t(dut.pc >> 32) << std::dec
                  << " colors=" << std::set<uint16_t>(pixels.begin(), pixels.end()).size()
                  << " audio=" << sound.size()/2 << " waits=" << waits
                  << (dut.sleeping ? " sleeping=1" : "") << "\n";
        if (trace) {
            std::cout << "ROM words=" << rom_words << " save reads=" << save_reads
                      << " writes=" << save_writes << " nonzero audio="
                      << std::count_if(sound.begin(), sound.end(), [](auto v) { return v != 0; })
                      << " top colors=" << std::set<uint16_t>(pixels.begin(), pixels.begin()+dots).size()
                      << " bottom colors=" << std::set<uint16_t>(pixels.begin()+dots, pixels.end()).size()
                      << " RAM writes=" << main_writes << " pages=" << written_pages.count()
                      << "\n";
        }
        if (trace) for (int port = 0; port < 2; ++port) {
            std::cout << (port ? "ARM7" : "ARM9");
            for (const auto& [key, count] : accesses[port])
                std::cout << " " << std::hex << (key & ~1u) << (key & 1 ? "W" : "R")
                          << std::dec << count;
            std::cout << "\n";
        }
        for (const auto& [addr, n] : misses)
            std::cout << "unmapped 0x" << std::hex << addr << std::dec << " x" << n << "\n";
    }
};

static void panels(Machine& m, const std::string& path) {
    m.stalls = true;
    for (unsigned input = 0; input < 8; ++input) {
        // The new input takes effect in VBlank after the checked scanout.
        unsigned next = input == 7 ? 7 : input+1;
        if (input == 0) m.frame();
        m.dut.keys = (next & 1) | ((next & 2) << 9);
        m.dut.pen_down = next >> 2;
        m.frame();
        m.report();
        check(!m.first_fault && m.misses.empty() && (m.thumb_seen & 2) && m.waits,
              "unexpected bus or CPU state");
        for (unsigned i = 0; i < m.pixels.size(); ++i) {
            unsigned ref = expected(i/dots, i%256/8, (i%dots)/2048, input);
            check(m.pixels[i] == ref, "wrong panel pixel " + std::to_string(i) +
                  " expected " + std::to_string(ref) + " got " + std::to_string(m.pixels[i]));
        }
        if (input == 5 && !path.empty()) capture(m.pixels, path);
    }
    std::cout << "PASS dual RTL ARM and Thumb, 8 A/X/pen combinations, 786432 pixels\n";
}

#include "beacon.h"
#include "cube.h"
#include "checkpoint.h"
#include "clock.h"

static void play(Machine& m, unsigned limit);

int main(int argc, char** argv) try {
    check(argc >= 2, "usage: Vnds_machine image.nds [--frames n] [--at FRAME,HEXKEYS[,X,Y]] [--play] [--capture file.ppm]"
                     " [--system dir] [--save file] [--save-size bytes] [--stalls] [--trace]"
                     " [--resume file] [--checkpoint file] [--panels|--beacon|--probe|--cube|--clock]");
    std::string system, backup, path, resume, snapshot;
    unsigned frames = 0, capacity = 0;
    std::vector<Input> inputs;
    bool rtc = false, trace = false, geometry = false, test = false, probe = false, touch = false, window = false, stalls = false;
    for (int i = 2; i < argc; ++i) {
        std::string arg = argv[i];
        if (arg == "--panels") test = true;
        else if (arg == "--clock") rtc = true;
        else if (arg == "--trace") trace = true;
        else if (arg == "--cube") geometry = true;
        else if (arg == "--probe") probe = true;
        else if (arg == "--beacon") touch = true;
        else if (arg == "--play") window = true;
        else if (arg == "--stalls") stalls = true;
        else {
            check(++i < argc, "missing value for " + arg);
            std::string value = argv[i];
            if (arg == "--at") {
                Input next(value);
                check(inputs.empty() || inputs.back().frame < next.frame,
                      "list --at changes in strictly increasing frame order");
                inputs.push_back(next);
            } else if (arg == "--capture") path = value;
            else if (arg == "--resume") resume = value;
            else if (arg == "--checkpoint") snapshot = value;
            else if (arg == "--system") system = value;
            else if (arg == "--save") backup = value;
            else if (arg == "--frames" || arg == "--save-size") {
                auto& n = arg == "--frames" ? frames : capacity;
                auto end = value.data()+value.size();
                auto parsed = std::from_chars(value.data(), end, n);
                check(parsed.ec == std::errc{} && parsed.ptr == end && n, "invalid value for " + arg);
            } else throw std::runtime_error("unknown option " + arg);
        }
    }

    check(int(test) + rtc + geometry + probe + touch + window <= 1, "select one test or play mode");
    if (!inputs.empty()) {
        check(!test && !rtc && !geometry && !probe && !touch && !window, "--at requires a headless run");
        check(frames >= inputs.back().frame, "set --frames to include all --at changes");
    }
    check((resume.empty() && snapshot.empty()) || (!test && !rtc && !geometry && !touch && !probe),
          "guest diagnostics require a fresh boot without checkpoints");
    check_paths(path, backup, argv[1], system, snapshot, resume);
    auto machine = std::make_unique<Machine>(argv[1], system, backup, capacity);
    auto& m = *machine;
    m.trace = trace;
    if (trace) {
        std::cout << "backup chip=" << (m.dut.save_kind >= 3 ? "flash" : "EEPROM")
                  << " bytes=" << m.save.size()
                  << " storage=" << (backup.empty() ? "volatile" : "file") << "\n";
    }
    std::optional<checkpoint::Identity> identity;
    if (!resume.empty() || !snapshot.empty()) identity.emplace(m);
    if (!resume.empty()) {
        checkpoint::restore(resume, m, *identity, !m.original_save.empty());
        std::cout << "resumed after frame " << m.frames << "\n";
    }
    m.stalls |= stalls;
    if (rtc) {
        clock_test(m);
        return 0;
    }
    if (geometry) {
        cube(m, path);
        return 0;
    }
    if (probe) {
        check(system.empty(), "the IRQ fixture supplies its own ARM7 vector");
        store(m.image.ram, 0x430018, word(m.image.ram, 0x400004));
        m.frame();
        m.report();
        uint32_t a = word(m.image.ram, 0x10000), b = word(m.image.ram, 0x10004);
        std::cout << "probe ARM9=0x" << std::hex << a << " ARM7=0x" << b << std::dec << "\n";
        check(a == 0x39534150 && b == 0x37534150 && !m.first_fault && m.misses.empty(),
              "guest probe failure, see diagnostic/probe.md");
        check(m.local_dma_writes > 1, "ITCM execution stopped for main memory DMA");
        // Probe runs four Thumb additions twice across the ITCM mirror.
        // Each takes one local fetch and one execution tick.
        std::cout << "ITCM Thumb stream ticks=" << m.stream_ticks << "\n";
        check(m.stream_ticks == 16, "sequential ITCM fetch waited for a demand read");
        if (trace) check(m.main_writes >= m.local_dma_writes && m.written_pages.count() >= 2,
                         "missing main memory writes in trace");
        std::cout << "PASS ITCM, DTCM, HALT, WFI, DMA and both IRQ stacks, "
                  << m.local_dma_writes << " DMA writes during the ITCM loop\n";
        return 0;
    }
    if (touch) {
        beacon(m, path);
        return 0;
    }
    if (test) {
        panels(m, path);
        return 0;
    }
    auto input = inputs.begin();
    if (window) play(m, frames);
    else for (unsigned i = 0; i < (frames ? frames : 2); ++i) {
        if (input != inputs.end() && input->frame == i+1) {
            m.dut.keys = input->mask & 0xfff;
            m.dut.lid_closed = (input->mask >> 12) & 1;
            m.blowing = input->mask & 0x2000;
            m.dut.pen_down = input->pen;
            if (input->pen) {
                m.dut.touch_x = m.image.adc(0, input->x);
                m.dut.touch_y = m.image.adc(1, input->y);
            }
            ++input;
        }
        m.frame();
        m.report();
    }
    // An optional snapshot or screen capture may point to a full or
    // unavailable volume. Persist guest progress before either export.
    if (!backup.empty() && !m.first_fault) {
        check(!m.dut.save_incomplete, "incomplete backup write or erase, previous save left intact");
        if (m.dirty) commit_backup(backup, m.original_save, m.save);
    }
    if (!snapshot.empty() && !m.first_fault) checkpoint::write(snapshot, m, *identity);
    if (!path.empty()) capture(m.pixels, path);
    return m.first_fault ? 2 : 0;
} catch (const std::exception& e) {
    std::cerr << "FAIL " << e.what() << '\n';
    return 1;
}

static void play(Machine& m, unsigned limit) {
    check(SDL_Init(SDL_INIT_VIDEO) == 0, "could not initialize SDL video");
    std::atexit(SDL_Quit);
    auto window = std::unique_ptr<SDL_Window, decltype(&SDL_DestroyWindow)>(
        SDL_CreateWindow("FES DS", SDL_WINDOWPOS_CENTERED, SDL_WINDOWPOS_CENTERED, 512, 768, 0),
        SDL_DestroyWindow);
    check(bool(window), SDL_GetError());
    auto renderer = std::unique_ptr<SDL_Renderer, decltype(&SDL_DestroyRenderer)>(
        SDL_CreateRenderer(window.get(), -1, SDL_RENDERER_SOFTWARE), SDL_DestroyRenderer);
    check(bool(renderer), SDL_GetError());
    auto texture = std::unique_ptr<SDL_Texture, decltype(&SDL_DestroyTexture)>(
        SDL_CreateTexture(renderer.get(), SDL_PIXELFORMAT_BGR555, SDL_TEXTUREACCESS_STREAMING,
                          256, 384), SDL_DestroyTexture);
    check(bool(texture), SDL_GetError());
    SDL_AudioSpec format{};
    format.freq = 32728;
    format.channels = 2;
    format.format = AUDIO_S16SYS;
    format.samples = 512;
    SDL_AudioDeviceID audio = 0;
    if (SDL_InitSubSystem(SDL_INIT_AUDIO) == 0)
        audio = SDL_OpenAudioDevice(nullptr, 0, &format, nullptr, 0);
    if (audio) SDL_PauseAudioDevice(audio, 0);
    else std::cerr << "no audio output: " << SDL_GetError() << "\n";

    Controls controls;
    const unsigned start = m.frames;
    while (!limit || m.frames-start < limit) {
        controls.poll();
        if (controls.quit) break;
        if (controls.paused && !controls.step) {
            SDL_Delay(10);
            continue;
        }
        controls.sample(m);
        // Keep pumping SDL while the CPUs run. Quit, pause and input changes
        // take effect at a host frame boundary, including during sleep.
        m.frame(&controls);
        if (audio && !m.sound.empty()) SDL_QueueAudio(audio, m.sound.data(), m.sound.size()*sizeof(int16_t));
        check(SDL_UpdateTexture(texture.get(), nullptr, m.pixels.data(), 512) == 0, SDL_GetError());
        check(SDL_RenderCopy(renderer.get(), texture.get(), nullptr, nullptr) == 0, SDL_GetError());
        SDL_RenderPresent(renderer.get());
        if (m.first_fault) break;
    }
    if (audio) SDL_CloseAudioDevice(audio);
    m.report();
}
