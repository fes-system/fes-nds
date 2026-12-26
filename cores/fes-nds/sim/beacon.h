// SPDX-License-Identifier: GPL-3.0-or-later
// See diagnostic/touch.md. Score and input packet live in guest RAM.
static void beacon(Machine& m, const std::string& path) {
    constexpr unsigned scores[] = {0,1,1,1,2,2,0,0,1,1};
    for (unsigned f = 1; f <= 10; ++f) {
        m.dut.pen_down = f == 2 || f == 3 || f == 5;
        m.dut.touch_x = f == 5 ? 2944 : 1152;
        m.dut.touch_y = f == 5 ? 2560 : 1408;
        m.dut.keys = f == 7 ? 2 : f == 9 ? 1 : 0;
        m.frame();
        check(!m.first_fault && m.misses.empty(), "Beacon CPU or bus fault");
        check(word(m.image.ram, 0x10000) == scores[f-1] && word(m.image.ram, 0x10010) == f,
              "Beacon score or commit counter at frame " + std::to_string(f));
        if (f == 2 || f == 3) {
            check(word(m.image.ram, 0x1000c) == 0x58048004, "incorrect touch packet");
            check(m.pixels[116*256+40] == (f == 2 ? 0x3985 : 0x5bad) &&
                  m.pixels[dots+64*256+64] == (f == 2 ? 0x7fff : 0x4e29) &&
                  m.pixels[dots+128*256+192] == (f == 2 ? 0x4e29 : 0x7fff), "pad or counter");
            bool audible = std::any_of(m.sound.begin(), m.sound.end(), [](auto v) { return v != 0; });
            check(audible == (f == 3), "incorrect timing of sound effect");
        }
        if (f == 3 && !path.empty()) capture(m.pixels, path);
    }
    std::cout << "PASS Beacon, 10 frames, held pen, target change, keypad reset and noise burst\n";
}
