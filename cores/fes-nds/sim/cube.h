// SPDX-License-Identifier: GPL-3.0-or-later
// Geometry list handoff and two successive projections. See diagnostic/cube.md.
static void cube(Machine& m, const std::string& path) {
    constexpr unsigned colors[] = {0x1c82, 0x295e, 0x335f, 0x6345};
    constexpr unsigned counts[][4] = {{33791,3995,4226,7140}, {33521,4446,4259,6926}};
    Panels prior{};
    for (unsigned f = 1; f <= 3; ++f) {
        m.frame();
        check(!m.first_fault && m.misses.empty(), "Cube CPU or bus fault");
        check(m.gx_front_max == 12 && !m.gx_rejected && !m.gx_late,
              "Cube triangle count, rejection or late scanline");
        auto sample = [&](unsigned offset) { return word(m.image.ram, 0x10000+offset); };
        unsigned depth = (sample(4) >> 16) & 511;
        check((sample(4) & 0xfe00ffff) == 0x0a000000 && depth && depth < 128, "GX FIFO");
        check(sample(0) == f && sample(8) == 0x06000000 && sample(12) == 0x00180006 &&
              sample(16) == 0x0e000000 && sample(20) == 0x06000000 && sample(24) == 0 &&
              sample(28) == 0 && sample(32) == f+9 && sample(36) == 0, "GX swap or list sizes");
        if (f == 1) continue;
        for (int i = 0; i < 4; ++i)
            check(std::count(m.pixels.begin(), m.pixels.begin()+dots, colors[i]) == counts[f-2][i],
                  "Cube face coverage");
        if (f == 3) {
            unsigned changed = 0;
            for (int i = 0; i < dots; ++i) changed += m.pixels[i] != prior[i];
            check(changed == 835, "Cube rotation");
        }
        prior = m.pixels;
    }
    if (!path.empty()) capture(m.pixels, path);
    std::cout << "PASS Cube, six quads, two projections, 835 changed pixels\n";
}
