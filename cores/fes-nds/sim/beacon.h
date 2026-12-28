// SPDX-License-Identifier: GPL-3.0-or-later
// See diagnostic/touch.md. Score and input packet live in guest RAM.
static void beacon_sound(const std::vector<int16_t>& samples) {
    size_t i = 0;
    for (unsigned frame : {3u, 6u, 10u}) {
        // ARM7 sees the hit at the next VBlank. TMR=fc00 takes two DAC
        // ticks to produce its first bit. Allow one tick for poll and mix
        // phase at either boundary, but none within the noise sequence.
        const unsigned poll = (frame - 1) * raster_cycles + 192 * line_cycles;
        const unsigned onset = poll / 1024 + 2;
        const unsigned stop = (poll + raster_cycles) / 1024;
        while (i < samples.size() && !samples[i]) ++i;
        check(i == onset || i == onset + 1, "Beacon noise onset in frame " + std::to_string(frame));
        // Predict output bits directly. The first 15 signs are 14
        // negatives and a positive, then b[n+15] = b[n] XOR b[n+1].
        unsigned signs = 0x3fff;
        for (const auto first = i; i < samples.size() && samples[i]; ++i) {
            check(samples[i] == ((signs & 1) ? -1024 : 960),
                  "Beacon noise at sample " + std::to_string(i));
            if ((i - first) % 2 == 1) {
                const unsigned next = (signs ^ (signs >> 1)) & 1;
                signs = (signs >> 1) | (next << 14);
            }
        }
        check(i == stop || i == stop + 1, "Beacon noise stop in frame " + std::to_string(frame + 1));
    }
    check(std::all_of(samples.begin() + i, samples.end(), [](auto s) { return s == 0; }),
          "extra Beacon noise after A");
}

static void beacon(Machine& m, const std::string& path) {
    constexpr std::array<unsigned, 11> scores = {0,1,1,1,2,2,0,0,1,1,1};
    std::vector<int16_t> samples;
    for (unsigned f = 1; f <= scores.size(); ++f) {
        m.dut.pen_down = f == 2 || f == 3 || f == 5;
        m.dut.touch_x = f == 5 ? 2944 : 1152;
        m.dut.touch_y = f == 5 ? 2560 : 1408;
        m.dut.keys = f == 7 ? 2 : f == 9 ? 1 : 0;
        m.frame();
        check(!m.first_fault && m.misses.empty(), "Beacon CPU or bus fault");
        check(word(m.image.ram, 0x10000) == scores[f-1] && word(m.image.ram, 0x10010) == f,
              "Beacon score or commit counter at frame " + std::to_string(f));
        check(m.sound.size() % 2 == 0 && samples.size() + m.sound.size()/2 == f*raster_cycles/1024,
              "Beacon audio cadence in frame " + std::to_string(f));
        for (size_t i = 0; i < m.sound.size(); i += 2) {
            check(m.sound[i] == m.sound[i+1], "off-center Beacon noise");
            samples.push_back(m.sound[i]);
        }
        if (f == 2 || f == 3) {
            check(word(m.image.ram, 0x1000c) == 0x58048004, "incorrect touch packet");
            check(m.pixels[116*256+40] == (f == 2 ? 0x3985 : 0x5bad) &&
                  m.pixels[dots+64*256+64] == (f == 2 ? 0x7fff : 0x4e29) &&
                  m.pixels[dots+128*256+192] == (f == 2 ? 0x4e29 : 0x7fff), "pad or counter");
        }
        if (f == 3 && !path.empty()) capture(m.pixels, path);
    }
    beacon_sound(samples);
    std::cout << "PASS Beacon, 11 frames, held pen, target change, keypad reset and three stereo noise bursts\n";
}
