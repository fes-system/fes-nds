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
    std::vector<uint32_t> reads;
    bool wait = false;

    uint32_t step(uint32_t addr = 0, uint32_t value = 0, uint8_t strobe = 0, bool ce = true) {
        d.clk = 0;
        d.ce = ce;
        d.addr = addr;
        d.wdata = value;
        d.wstrb = strobe;
        d.valid = addr != 0;
        d.mem_ready = !wait && cycle % 7 == 0;
        d.eval();
        check(d.hit == d.valid, "sound register decode");
        uint32_t old = d.rdata;
        bool pending = d.mem_valid;
        uint32_t target = d.mem_addr;
        if (pending) {
            check((target & 3) == 0, "unaligned DMA");
            d.mem_rdata = words.at((target - ram) / 4);
            if (ce && d.mem_ready) reads.push_back(target);
            d.eval();
        }
        d.clk = 1;
        d.eval();
        if (pending && (!ce || !d.mem_ready))
            check(d.mem_valid && d.mem_addr == target, "dropped or changed stalled DMA");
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
        wait = false;
        check(step(bias) == 0x200, "reset bias");
        step(master, 0x807f, 3);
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
}

static void compressed(Bench& b) {
    b.reset();
    b.words = {(35 << 16) | 8192, 0x877f43a1, 0x76543210, 0x9abcdef7};
    b.voice(2, adpcm | loop | 127, ram, 2, 2);
    b.silent(11);
    // Handled as signed PCM, then stripped to ten DAC bits.
    const int decoded[] = {8270, 8152, 8302, 8478, 8123, 8888, 10530, 10296,
                           10509, 11091, 11972, 13093, 14404, 16343, 19700, 26562,
                           32767, 1234, -32767, -32767, -32767, -32767, -32767, -32767};
    for (auto v : decoded) b.sample(v & ~63);
    for (int i = 8; i < 24; ++i) b.sample(decoded[i] & ~63);
}

static void generators(Bench& b) {
    b.reset();
    b.voice(8, psg | (3 << 24) | 127);
    b.voice(14, psg | pan_right | 127);
    b.sample();
    unsigned shift = 0x7fff;
    for (unsigned i = 0; i < 60; ++i) {
        b.sample((i & 4) ? 32704 : -32768, (shift & 1) ? -32768 : 32704);
        shift = (shift >> 1) ^ ((shift & 1) ? 0x6000 : 0);
    }
    check(b.reads.empty(), "PSG touched RAM");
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
    check(b.reads.size() == 2 && b.reads[1] == ram + 16, "stale response on restart");
    b.reset();
    b.voice(7, pcm8 | oneshot | 127, ram, 3);
    b.silent(5);
    check((b.step(channel(7)) & start) && b.reads.empty(), "short stream must hang");
}

int main() {
    try {
        Bench b;
        pcm(b);
        compressed(b);
        generators(b);
        mixing(b);
        stalled(b);
        std::puts("PASS: DS stereo PCM8/16, IMA ADPCM, PSG/noise, 16 channels, DMA wait and restart");
    } catch (const std::exception& e) {
        std::fprintf(stderr, "FAIL: %s\n", e.what());
        return 1;
    }
}
