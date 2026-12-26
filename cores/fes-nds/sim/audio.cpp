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
        wait = false;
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
}

int main() {
    try {
        Bench b;
        pcm(b);
        compressed(b);
        generators(b);
        mixing(b);
        stalled(b);
        capture_mix(b);
        capture_pairs(b);
        capture_stalls(b);
        std::puts("PASS: DS PCM8/16, IMA ADPCM, PSG/noise, stereo mix, two captures, DMA waits and restart");
    } catch (const std::exception& e) {
        std::fprintf(stderr, "FAIL: %s\n", e.what());
        return 1;
    }
}
