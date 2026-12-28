// SPDX-License-Identifier: GPL-3.0-or-later
// Original sample vectors for register, DMA handshake and mixer tests.
#include "Vnds_audio.h"
#include <array>
#include <cstdint>
#include <cstdio>
#include <stdexcept>
#include <vector>

constexpr uint32_t channel(int n) { return 0x04000400 + 16 * n; }
constexpr uint32_t master = 0x04000500, bias = 0x04000504, ram = 0x02000000;
constexpr uint32_t capture = 0x04000508, destination = 0x04000510;
constexpr uint32_t pcm8 = 0, pcm16 = 1u << 29, adpcm = 2u << 29, psg = 3u << 29;
constexpr uint32_t start = 1u << 31, loop = 1u << 27, oneshot = 2u << 27;
constexpr uint32_t hold = 1u << 15, pan_right = 127u << 16;

static void check(bool ok, const char* message) {
    if (!ok) throw std::runtime_error(message);
}

struct Bench {
    Vnds_audio d;
    unsigned cycle;
    std::array<uint32_t, 64> words{};
    std::vector<uint32_t> reads, writes;
    std::vector<unsigned> write_cycles;
    bool wait = false, immediate = false;

    uint32_t step(uint32_t addr = 0, uint32_t value = 0, uint8_t strobe = 0, bool ce = true) {
        d.clk = 0;
        d.ce = ce;
        d.addr = addr;
        d.wdata = value;
        d.wstrb = strobe;
        d.valid = addr != 0;
        d.mem_ready = !wait && (immediate || cycle % 7 == 0);
        d.eval();
        check(d.hit == d.valid, "sound register decode");
        uint32_t old = d.rdata;
        bool pending = d.mem_valid;
        uint32_t target = d.mem_addr;
        uint32_t output = d.mem_wdata;
        unsigned lanes = d.mem_wstrb;
        check(!lanes || (pending && lanes == 15), "invalid capture byte lanes");
        if (pending) {
            check((target & 3) == 0, "unaligned DMA");
            auto& word = words.at((target - ram) / 4);
            d.mem_rdata = word;
            if (ce && d.mem_ready) {
                if (lanes) {
                    word = output;
                    writes.push_back(target);
                    write_cycles.push_back(cycle);
                } else reads.push_back(target);
            }
            d.eval();
        }
        d.clk = 1;
        d.eval();
        if (pending && (!ce || !d.mem_ready))
            check(d.mem_valid && d.mem_addr == target && d.mem_wstrb == lanes &&
                  d.mem_wdata == output, "dropped or changed stalled DMA");
        if (ce) ++cycle;
        check(d.sample_valid == (ce && (cycle % 1024 == 0)), "output cadence");
        return old;
    }

    void reset() {
        d.clk = 0;
        d.ce = d.mem_ready = d.valid = 0;
        d.reset = 1;
        d.eval();
        d.clk = 1;
        d.eval();
        d.reset = 0;
        cycle = 0;
        reads.clear();
        writes.clear();
        write_cycles.clear();
        wait = immediate = false;
        check(step(bias) == 0x200, "reset bias");
        step(master, 0x807f, 3);
    }

    void recorder(unsigned id, unsigned word, unsigned length, unsigned timer = 0xfe00) {
        step(destination + id * 8, ram + word * 4, 15);
        step(destination + id * 8 + 4, length, 3);
        step(channel(1 + 2 * id) + 8, timer, 3);
    }

    void idle(unsigned count) {
        while (count--) step();
    }

    void voice(int id, uint32_t control, uint32_t source = ram,
               unsigned length = 4, unsigned point = 0) {
        auto a = channel(id);
        step(a + 4, source, 15);
        step(a + 8, (point << 16) | 0xfe00, 15); // one source step per output
        step(a + 12, length, 15);
        step(a, start | control, 15);
    }

    void sample(int left = 0, int right = 0) {
        do step(); while (!d.sample_valid);
        if (int16_t(d.left) != left || int16_t(d.right) != right) {
            std::fprintf(stderr, "sample %u expected (%d,%d) got (%d,%d)\n",
                         cycle / 1024, left, right, int16_t(d.left), int16_t(d.right));
            throw std::runtime_error("stereo output");
        }
    }

    void silent(int count) {
        for (int i = 0; i < count; ++i) sample();
    }
};

static void pcm(Bench& b) {
    b.reset();
    b.words.fill(0x7f01ff80);
    b.voice(0, pcm8 | oneshot | 127);
    b.silent(3);
    for (int i = 0; i < 4; ++i) {
        b.sample(-32768);
        b.sample(-256);
        b.sample(256);
        b.sample(32512);
    }
    check(!(b.step(channel(0)) & start), "one-shot did not release");
    b.silent(2);
    check(b.reads.size() == 4, "one-shot read past end");

    b.reset();
    b.words.fill(0x80007fff);
    b.voice(15, pcm16 | oneshot | pan_right | hold | 127);
    b.silent(3);
    for (int i = 0; i < 4; ++i) {
        b.sample(0, 32704);
        b.sample(0, -32768);
    }
    b.sample(0, -32768);
    b.step(channel(15), 0, 2);
    b.sample();

    b.reset();
    b.words.fill(0x40004000);
    b.voice(4, pcm16 | loop | (64 << 16) | (1 << 8) | 64, ram, 2, 2);
    b.silent(3);
    for (int i = 0; i < 12; ++i) b.sample(2048, 2048);
    check(b.reads.size() >= 6 && b.reads[4] == ram + 8 && b.reads[5] == ram + 12,
          "word loop point");

    b.reset();
    b.words.fill(0x4000e000);
    b.voice(9, pcm16 | oneshot | hold | 127);
    b.silent(3);
    for (int i = 0; i < 4; ++i) {
        b.sample(-8192);
        b.sample(16384);
    }
    b.sample(16384);
    b.step(channel(9), start | pcm16 | oneshot | hold | 127, 15);
    b.sample(16384); // first period of a HOLD restart retains the old level
    b.silent(2);
    b.sample(-8192);
}

static void compressed(Bench& b) {
    b.reset();
    constexpr uint32_t stream[] = {(35 << 16) | 8192, 0x877f43a1, 0x76543210, 0x9abcdef7};
    for (int j = 0; j < 4; ++j) b.words[j] = stream[j];
    b.voice(2, adpcm | loop | 127, ram, 2, 2);
    b.recorder(1, 16, 20);
    b.silent(10);
    b.idle(600);
    b.step(capture, 0x8600, 2); // capture all 16 bits before panning and DAC quantization
    b.sample();
    const int decoded[] = {8270, 8152, 8302, 8478, 8123, 8888, 10530, 10296,
                           10509, 11091, 11972, 13093, 14404, 16343, 19700, 26562,
                           32767, 1234, -32767, -32767, -32767, -32767, -32767, -32767};
    for (int i = 0; i < 40; i += 2) {
        int pos = i < 24 ? i : i - 16;
        b.sample(decoded[pos] & ~63);
        b.sample(decoded[pos + 1] & ~63);
        const auto word = b.words[16 + i / 2];
        check(int16_t(word) == decoded[pos] && int16_t(word >> 16) == decoded[pos + 1],
              "ADPCM loop predictor or step index");
    }
    check(b.writes.size() == 20, "ADPCM direct recording length");

    // Independent loop starts, sharing the decoder across all 16 voices.
    // Stall the bus across the first loop boundary after the refill.
    b.reset();
    for (int id = 0; id < 16; ++id) {
        for (int j = 0; j < 4; ++j) b.words[4 * id + j] = stream[j];
        unsigned point = 1 + id % 3;
        b.voice(id, adpcm | loop | 127 | (3 << 8) | (id & 1 ? pan_right : 0),
                ram + 16 * id, 4 - point, point);
    }
    b.silent(11);
    for (int i = 0; i < 96; ++i) {
        b.wait = i >= 22 && i < 27;
        int side[2]{};
        for (int id = 0; id < 16; ++id) {
            int begin = 8 * (id % 3);
            int pos = i < 24 ? i : begin + (i - 24) % (24 - begin);
            side[id & 1] += decoded[pos];
        }
        b.sample((side[0] >> 4) & ~63, (side[1] >> 4) & ~63);
    }
    for (int id = 0; id < 16; ++id) {
        unsigned begin = 1 + id % 3, n = 0;
        for (auto addr : b.reads) if ((addr - ram) / 16 == unsigned(id)) {
            unsigned index = n < 4 ? n : begin + (n - 4) % (4 - begin);
            check(addr == ram + 16 * id + 4 * index, "ADPCM loop DMA order");
            ++n;
        }
        check(n >= 13, "starved ADPCM voice");
    }

    b.reset();
    b.words = {(127 << 16) | 4096, 0x07, 0, 0};
    b.voice(6, adpcm | oneshot | 127);
    b.silent(11);
    b.sample(4096); // out-of-range index has a zero step
    b.sample(8128); // index clamped after the first nibble
}

static void fast_pcm16(Bench& b) {
    // At TMR=fffc, two samples consume a word every 16 bus clocks.
    // BUSY drops at the start of the final sample, even with HOLD.
    constexpr unsigned count = 32;
    auto start_fast = [&](unsigned id) {
        const auto a = channel(id);
        b.step(a + 4, ram, 15);
        b.step(a + 8, 0xfffc, 3);
        b.step(a + 12, count, 15);
        b.step(a, start | pcm16 | oneshot | hold | 127, 15);
        return b.cycle + (2 + 2 * count) * 8;
    };
    for (unsigned id = 0; id < 16; ++id) {
        b.reset();
        b.immediate = true;
        b.words.fill(0);
        b.words[count - 1] = 0x30000000;
        const auto a = channel(id);
        const unsigned deadline = start_fast(id);
        while (b.cycle + 1 < deadline) {
            if (b.cycle % 11 == 0) b.step(0, 0, 0, false);
            b.step();
        }
        check(b.step(a) & start, "fast PCM16 finished early");
        check(!(b.step(a) & start), "fast PCM16 missed sample deadline");
        b.sample(12288);
        check(b.reads.size() == count, "fast PCM16 word count");
        for (unsigned i = 0; i < count; ++i)
            check(b.reads[i] == ram + 4 * i, "fast PCM16 read order");
    }
    // Same bandwidth on four even or four odd channels. An idle even
    // slot before every odd request makes a 17-clock round instead of 13.
    // Repeat with the last voice at the mixer snapshot on tick 991.
    // A one-sample slip then affects the DAC output at tick 1024.
    for (unsigned lead : {0u, 445u}) for (unsigned first : {0u, 1u}) {
        b.reset();
        b.immediate = true;
        b.words.fill(0);
        b.words[count - 1] = 0x10000000;
        b.idle(lead);
        unsigned deadline[4]{};
        for (unsigned i = 0; i < 4; ++i) deadline[i] = start_fast(first + 2 * i);
        for (unsigned i = 0; i < 4; ++i) {
            const auto a = channel(first + 2 * i);
            while (b.cycle + 1 < deadline[i]) b.step();
            check(b.step(a) & start, "four PCM16 voices finished early");
            check(!(b.step(a) & start), "four PCM16 voices missed sample deadline");
        }
        b.sample(4 * 4096);
        check(b.reads.size() == 4 * count, "four PCM16 voice word count");
    }
}

static void fast_adpcm(Bench& b) {
    // At TMR=fffc a nibble expires every eight bus clocks. Align four
    // voices to the same timer phase to exercise competing decoder requests.
    constexpr int ids[] = {15, 0, 7, 3};
    for (unsigned count : {1u, 4u}) {
        b.reset();
        b.immediate = true;
        unsigned deadline[4]{};
        int sum = 0;
        for (unsigned n = 0; n < count; ++n) {
            unsigned a = channel(ids[n]);
            int level = 1024 * (n + 1);
            sum += level;
            // Index zero, codes 1, 2 and 9 add +1, +3 and -1 respectively.
            b.words[4 * n] = level - 24;
            b.words[4 * n + 1] = 0x11111111;
            b.words[4 * n + 2] = 0x22222222;
            b.words[4 * n + 3] = 0x99999999;
            b.idle(4);
            b.step(a + 4, ram + 16 * n, 15);
            b.step(a + 8, 0xfffc, 15);
            b.step(a + 12, 4, 15);
            b.step(a, start | adpcm | oneshot | hold | 127, 15);
            deadline[n] = b.cycle + (10 + 24) * 8; // ten startup periods, then 24 nibbles
        }
        for (unsigned n = 0; n < count; ++n) {
            while (b.cycle + 1 < deadline[n]) {
                if (b.cycle % 11 == 0) b.step(0, 0, 0, false);
                b.step();
            }
            check(b.step(channel(ids[n])) & start, "fast ADPCM finished early");
            check(!(b.step(channel(ids[n])) & start), "fast ADPCM missed sample deadline");
        }
        check(b.reads.size() == count * 4, "fast ADPCM read past end");
        b.sample(sum);
    }

    // Stop with the first nibble selected and immediately restart. A late
    // decoder result must never replace the new stream's first sample.
    b.reset();
    b.immediate = true;
    b.words = {8192, 0, 0, 0};
    b.voice(0, adpcm | oneshot | 127);
    while (b.reads.size() < 2 && b.cycle < 64) b.step();
    check(b.reads.size() == 2, "ADPCM restart setup");
    b.step();
    b.step(channel(0), 0, 8);
    b.words[0] = 4096;
    b.step(channel(0), start | adpcm | oneshot | 127, 15);
    b.silent(11);
    b.sample(4096);
}

static void generators(Bench& b) {
    for (int duty = 0; duty < 8; ++duty) {
        b.reset();
        b.voice(8 + duty % 6, psg | oneshot | (duty << 24) | 127);
        b.voice(14 + duty % 2, psg | pan_right | 127);
        b.sample();
        unsigned shift = 0x7fff;
        for (int i = 0; i < 64; ++i) {
            bool high = duty != 7 && (i % 8) >= 7 - duty;
            b.sample(high ? 32704 : -32768, (shift & 1) ? -32768 : 32704);
            shift = (shift >> 1) ^ ((shift & 1) ? 0x6000 : 0);
        }
        check(b.reads.empty(), "PSG touched RAM");
    }
}

static void mixing(Bench& b) {
    b.reset();
    b.words.fill(0x60006000);
    for (int i = 0; i < 16; ++i) b.voice(i, pcm16 | loop | 127, ram + i * 16);
    b.silent(3);
    b.sample(32704); // clip
    b.step(master, 0xb17f, 3); // bypass mixer to ch1
    b.sample(24576);
    b.step(master, 0xb340, 3); // ch1 + ch3, half master
    b.sample(24576);
    b.step(master, 0, 2); // disable audio, keep DAC bias
    b.step(bias, 0x1ff, 3);
    b.sample(-64, -64);
    check(b.reads.size() >= 16, "channel starvation");
}

static void atomic_mix(Bench& b) {
    // Change SOUNDCNT in the middle of the final 32-clock mixer sweep.
    // The two constant voices have identical levels on either route.
    b.reset();
    b.words.fill(0x10001000);
    b.voice(1, pcm16 | loop | 127);
    b.voice(3, pcm16 | loop | pan_right | 127);
    b.silent(3);
    b.sample(4096, 4096);
    for (unsigned phase : {3u, 5u, 18u}) {
        b.step(master, 0xb97f, 3); // bypass mixer on both sides, exclude 1 and 3
        b.idle(991 + phase);
        b.step(master, 0x807f, 3, false);
        b.step(master, 0x807f, 3); // include both, take the mixer output
        b.sample(4096, 4096);
    }
    // Master disabled at full gain and enabled at zero gain are both silent.
    b.step(master, 0x007f, 3);
    b.idle(1010);
    b.step(master, 0x8000, 3);
    b.sample();

    // Enabling both pre-pan adders swaps the odd voices' stereo positions
    // through silent, oppositely panned even partners. Each side must still
    // receive exactly one voice, including the first recorded sample.
    b.reset();
    b.words.fill(0x10001000);
    b.voice(0, pcm16 | loop | pan_right);
    b.voice(1, pcm16 | loop | 127);
    b.voice(2, pcm16 | loop);
    b.voice(3, pcm16 | loop | pan_right | 127);
    b.silent(3);
    b.sample(4096, 4096);
    b.words[16] = b.words[17] = 0;
    b.recorder(0, 16, 1, 0xfff0);
    b.recorder(1, 17, 1, 0xfff0);
    b.idle(989); // between the two pair additions at phase 3
    b.step(capture, 0x8585, 3);
    b.sample(4096, 4096);
    b.idle(120);
    check(b.writes.size() == 2 && b.words[16] == 0x10001000 &&
          b.words[17] == 0x10001000, "partial stereo update in mixer capture");
}

static void oneshot_tail(Bench& b) {
    // The eighth PCM16 sample starts ten timer periods after START.
    // BUSY has just cleared, but the final sample still spans a DAC tick.
    auto tail = [&](uint32_t settings) {
        b.reset();
        b.words = {0, 0, 0, 0x60000000};
        b.voice(2, pcm16 | oneshot | settings);
        b.silent(10);
        b.idle(64);
        check(!(b.step(channel(2)) & start), "one-shot tail still busy");
    };

    tail(pan_right | 127);
    b.step(channel(2), 0, 8, false); // paused stop
    b.step(channel(2) + 4, ram + 16, 15);
    b.step(channel(2), 64, 1); // gain only, no stop
    b.sample(0, 12288);
    b.sample();

    tail(hold | 127);
    b.step(channel(2), 0, 8); // HOLD remains set
    b.sample(24576);
    b.sample(24576);
    b.step(channel(2), 0, 2);
    b.sample();

    // Stopping a muted voice must not replay its last sample at a new
    // gain or pan, whether the control is written all at once or in parts.
    for (unsigned lanes : {15u, 8u}) {
        tail(pan_right);
        b.step(channel(2), pcm16 | 127, lanes);
        if (lanes == 8) b.step(channel(2), 127, 7);
        b.idle(64);
        b.words[16] = b.words[17] = 0xffffffff;
        b.recorder(0, 16, 1, 0xfff0);
        b.recorder(1, 17, 1, 0xfff0);
        b.step(capture, 0x8684, 3);
        b.sample();
        check(b.writes.size() == 2 && !b.words[16] && !b.words[17],
              "stopped tail leaked to mixer or direct capture");
    }
}

static void silent_retrigger(Bench& b) {
    // At the last mixer snapshot (991) channel 2 has a nonzero sample
    // at zero gain. Its slot is 995. Neither a full-word stop nor a
    // restart on silent data can make that sample audible at the new gain.
    for (unsigned phase : {991u, 992u, 993u}) for (bool restart : {false, true}) {
        b.reset();
        b.words = {0x60006000, 0x60006000, 0x60006000, 0x60006000};
        b.words[16] = b.words[17] = 0xffffffff;
        b.voice(2, pcm16 | loop | pan_right);
        b.recorder(0, 16, 1, 0xfff0);
        b.recorder(1, 17, 1, 0xfff0);
        b.silent(4);
        b.idle(phase);
        if (restart) {
            b.step(channel(2), 0, 8);
            b.step(channel(2) + 4, ram + 16, 15);
        }
        b.step(channel(2), pcm16 | 127 | (restart ? start | loop : 0), 15);
        b.step(capture, 0x8684, 3); // left mixer and pre-pan channel 2
        b.sample();
        b.idle(96);
        check(b.writes.size() == 2 && !b.words[16] && !b.words[17],
              "stale channel sample in mixer or direct capture");
        b.silent(4);
    }

    // A paused stop cannot discard a held tail. A real HOLD restart
    // keeps it for the first period, including the pending DAC tick.
    b.reset();
    b.words = {0x60006000, 0x60006000, 0x60006000, 0x60006000};
    constexpr auto held = pcm16 | oneshot | hold | pan_right | 127;
    b.voice(14, held);
    b.silent(3);
    for (int i = 0; i < 9; ++i) b.sample(0, 24576);
    b.idle(992);
    b.step(channel(14), 0, 15, false);
    b.sample(0, 24576);
    b.idle(992);
    b.step(channel(14), start | held, 15);
    b.sample(0, 24576);
    b.sample(0, 24576);
    b.silent(2);
    b.sample(0, 24576);

    // An ordinary right-only stream can stop before or after this
    // snapshot reaches the DAC. Its old sample must never move left.
    b.idle(992);
    b.step(channel(14), 0, 8);
    b.step(channel(14) + 4, ram + 16, 15);
    b.step(channel(14), start | pcm16 | loop | 127, 15);
    do b.step(); while (!b.d.sample_valid);
    check(!b.d.left && (!b.d.right || b.d.right == 24576), "old sample repanned on restart");
    b.silent(4);
}

static void stalled(Bench& b) {
    b.reset();
    b.wait = true;
    b.words.fill(0x40004000);
    b.words[0] = 0;
    b.voice(0, pcm16 | oneshot | 127);
    b.silent(5);
    check(b.d.mem_valid && b.d.mem_addr == ram, "missing DMA");
    b.step(channel(0), 0, 8);
    b.voice(0, pcm16 | oneshot | 127, ram + 16);
    b.wait = false;
    for (int i = 0; i < 12; ++i) b.step(0, 0, 0, false);
    b.silent(3);
    b.sample(16384);
    check(b.reads == std::vector<uint32_t>{ram, ram + 16, ram + 20}, "stale response on restart");
    b.reset();
    b.voice(7, pcm8 | oneshot | 127, ram, 3);
    b.silent(5);
    check((b.step(channel(7)) & start) && b.reads.empty(), "short stream must hang");

    b.reset();
    b.words = {0x20001000, 0x40003000, 0x60005000, 0x00007000};
    b.idle(1); // align the second sample with the bench's ready pulse
    b.voice(0, pcm16 | oneshot | 127);
    unsigned handoff = b.cycle - 1 + 4 * 1024;
    while (b.reads.empty() && b.cycle < 100) b.step();
    b.wait = true;
    b.idle(handoff - b.cycle);
    b.wait = false;
    b.step();
    check(b.reads.size() == 2 && b.reads[1] == ram + 4, "same-cycle FIFO handoff");
    b.sample(8192);
    b.wait = true;
    b.sample(12288);
    b.sample(16384);
    b.sample(20480); // prefetched before the second stall
    b.sample(24576);
    b.wait = false;
    b.sample(28672);
    b.sample();
    check(b.reads.size() == 4, "prefetch past one-shot end");
}

static void capture_rounding(Bench& b) {
    for (unsigned mode : {0x8c86, 0x8e84}) {
        b.reset();
        b.words = {0xfff9fffb, 0x00070005, 0, 0, 0xff7fff80, 0xfe80ff01, 0, 0};
        b.voice(0, pcm16 | loop | 32);
        b.voice(2, pcm16 | loop | 127 | pan_right, ram + 16);
        b.recorder(0, 16, 2);
        b.recorder(1, 18, 1);
        b.silent(2);
        b.idle(600);
        b.step(capture, mode, 3);
        b.idle(4400);
        // -1.25, -1.75, +1.25, +1.75. The signed fractional MSB
        // corrects only the first value, toward zero.
        check(b.words[16] == 0xfffeffff && b.words[17] == 0x00010001, "PCM16 rounding");
        check(b.words[18] == 0xffffff00, "PCM8 rounding");
    }

    // A new sample spans the wrap of the 1024-clock DAC period. Both
    // 32-clock capture intervals must see it, including the first one.
    b.reset();
    b.words.fill(0x34563456);
    b.step(channel(0) + 4, ram, 15);
    b.step(channel(0) + 8, 0xfe04, 15);
    b.step(channel(0) + 12, 4, 15);
    b.step(channel(0), start | pcm16 | oneshot | 127, 15);
    b.recorder(0, 16, 1, 0xfff0);
    b.idle(3072 - b.cycle);
    b.step(capture, 0x86, 1);
    b.idle(128);
    check(b.words[16] == 0x34563456, "capture skipped first mixer sweep");
}

static void capture_mix(Bench& b) {
    b.reset();
    check(!b.step(capture) && !b.step(destination), "capture reset");
    b.step(capture, 0x7f7f, 3);
    b.step(capture, 0xffffffff, 12);
    check(b.step(capture) == 0xf0f, "capture control mask");
    b.step(destination, 0xffffffff, 15);
    b.step(destination, 0, 2);
    check(b.step(destination) == 0x07ff00fc && !b.step(destination + 8), "destination mask");
    b.words[0] = 0x56781234;
    b.words[1] = 0x9234abcd;
    b.words[4] = 0x7f01ff80;
    b.voice(0, pcm16 | loop | 127);
    b.voice(2, pcm8 | loop | 127 | pan_right, ram + 16);
    b.step(master, 0x8a00, 3); // speaker routing and master volume do not affect capture
    b.silent(2);
    b.idle(700);
    b.recorder(0, 16, 2);
    b.recorder(1, 18, 2, 0xff00); // twice the sample rate of the source
    check(!b.step(destination + 4) && !b.step(destination + 12), "capture length readback");
    const unsigned start_cycle = b.cycle;
    b.step(capture, 0x8c84, 3);
    check(b.step(capture) == 0x8c84, "simultaneous capture start");
    b.silent(5);
    check(b.step(capture) == 0x0c04 && b.writes.size() == 4, "capture one-shot lengths");
    check(b.words[16] == 0x56781234 && b.words[17] == 0x9234abcd, "PCM16 capture order");
    check(b.words[18] == 0xffff8080 && b.words[19] == 0x7f7f0101, "PCM8 capture order");
    for (unsigned i = 0; i < 4; ++i) {
        unsigned due = start_cycle + 2048 * (1 + i / 2);
        check(b.write_cycles[i] >= due && b.write_cycles[i] < due + 60, "capture timer");
    }
}

static void capture_pairs(Bench& b) {
    b.reset();
    for (unsigned i = 0; i < 4; ++i) {
        for (unsigned j = 0; j < 4; ++j)
            b.words[4 * i + j] = i < 2 ? 0x60006000 : 0xb000b000;
        b.voice(i, pcm16 | loop | 127 | (i ? pan_right : 0), ram + 16 * i);
    }
    b.recorder(0, 16, 0); // zero is a one-word buffer
    b.recorder(1, 17, 1);
    b.silent(3);
    b.step(capture, 0x8687, 3);
    b.sample(32704, -32768); // odd partner added before even panning
    b.step(master, 0x907f, 3);
    b.sample(24576, -32768); // exclude ch1 from mixer only
    b.idle(100);
    check(b.writes.size() == 2 && b.words[16] == 0xc000c000 && b.words[17] == 0x80008000,
          "direct capture overflow and both-negative quirks");
    b.step(master, 0x807f, 3);
    b.step(capture, 0x8485, 3);
    b.idle(2200);
    check(b.words[16] == 0x7fff7fff && b.words[17] == 0x80008000, "mixer capture clipping");
    b.step(channel(0), 0, 8);
    b.step(capture, 0x83, 1);
    b.sample(0, -32768);
    b.idle(2200);
    check(b.words[16] == 0x60006000, "direct addition with disabled even partner");
}

static void direct_start(Bench& b) {
    // All four voices are steady. Direct capture must add the partner
    // even when it is excluded from the speaker mix. At a 32-enable
    // period the first sample can precede the next mixer result.
    for (unsigned phase = 0; phase < 32; ++phase) {
        b.reset();
        b.immediate = true;
        b.step(master, 0xb07f, 3);
        for (unsigned i = 0; i < 4; ++i) {
            for (unsigned j = 0; j < 4; ++j)
                b.words[4*i+j] = i < 2 ? 0x10001000 : 0xb000b000;
            b.voice(i, pcm16 | loop | 127, ram + 16*i);
        }
        b.silent(3);
        b.sample(-16384);
        b.recorder(0, 16, 1, 0xfff0);
        b.recorder(1, 17, 1, 0xfff0);
        for (unsigned mode : {0x8787u, 0x8686u, 0x8f8fu, 0x8e8eu, 0x8e87u, 0x878eu}) {
            b.words[16] = b.words[17] = 0;
            b.writes.clear();
            b.idle((phase - b.cycle) & 31);
            b.step(capture, mode, 3);
            // Pause just before the first timer event.
            b.idle(31);
            b.step(0, 0, 0, false);
            b.idle(116);
            check(b.writes.size() == 2, "short direct capture length");
            uint32_t lo = mode & 1 ? 0x20002000 : 0x10001000;
            uint32_t hi = mode & 0x100 ? 0x60006000 : 0x80008000;
            if (mode & 8) lo |= lo >> 8;
            if (mode & 0x800) hi |= hi >> 8;
            if (b.words[16] != lo || b.words[17] != hi) {
                std::fprintf(stderr, "phase %u mode %04x captured %08x %08x expected %08x %08x\n",
                             phase, mode, b.words[16], b.words[17], lo, hi);
                throw std::runtime_error("first direct capture sample");
            }
        }
    }
}

static void capture_stalls(Bench& b) {
    b.reset();
    b.words.fill(0xabcdef01);
    b.wait = true;
    b.recorder(1, 32, 1, 0xffd0);
    b.step(capture, 0x8400, 2);
    b.idle(240);
    check(b.d.mem_valid && b.d.mem_wstrb == 15 && b.d.mem_addr == ram + 128,
          "missing stalled capture");
    b.step(capture, 0, 2, false);
    check(b.step(capture) == 0x8400 && b.words[32] == 0xabcdef01, "premature capture completion");
    b.step(capture, 0, 2);
    b.recorder(1, 33, 2, 0xffd0);
    b.step(capture, 0x8000, 2);
    b.idle(300);
    b.wait = false;
    b.idle(830);
    check(b.writes.size() >= 5 && b.writes[0] == ram + 128, "stalled capture not drained");
    for (unsigned i = 1; i < b.writes.size(); ++i)
        check(b.writes[i] == ram + 132 + 4 * ((i - 1) & 1), "loop or stale completion");
    check(b.step(capture) == 0x8000 && !b.words[32] && !b.words[33] && !b.words[34],
          "capture loop busy and content");
    b.step(capture, 0, 2);
    b.idle(30);
    auto done = b.writes.size();
    b.idle(500);
    check(!b.step(capture) && b.writes.size() == done, "capture stop");

    b.reset();
    b.voice(8, psg | (3 << 24) | 127);
    b.recorder(0, 16, 2);
    b.idle(2600);
    b.wait = true;
    b.step(capture, 0x84, 1);
    b.idle(6800); // both words filled, and the PSG is back to its low phase
    check(b.writes.empty() && b.step(capture) == 0x84, "capture finished while stalled");
    b.wait = false;
    b.idle(100);
    check(b.writes.size() == 2 && b.words[16] == 0x80018001 && b.words[17] == 0x7fff7fff,
          "stalled capture lost second word");
    check(b.step(capture) == 4, "capture queue did not drain");
}

int main() {
    try {
        Bench b;
        pcm(b);
        compressed(b);
        fast_pcm16(b);
        fast_adpcm(b);
        generators(b);
        mixing(b);
        atomic_mix(b);
        oneshot_tail(b);
        silent_retrigger(b);
        stalled(b);
        capture_mix(b);
        capture_rounding(b);
        capture_pairs(b);
        direct_start(b);
        capture_stalls(b);
        std::puts("PASS: DS PCM8/16, fast and looped IMA ADPCM, PSG/noise, stereo mix, two captures, DMA waits and restart");
    } catch (const std::exception& e) {
        std::fprintf(stderr, "FAIL: %s\n", e.what());
        return 1;
    }
}
