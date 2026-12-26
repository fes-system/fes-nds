// SPDX-License-Identifier: GPL-3.0-or-later
static unsigned expected(unsigned side, unsigned x, unsigned y, unsigned input) {
    // Reference in tile coordinates, independent of the program's map writes.
    const unsigned accent = side ? 0x7e67 : 0x33f6;
    if (y == 3 && x >= 4 && x < 28) return accent;
    if (y == 18 && x >= 5 && x < 27 && (x-5)%8 < 6)
        return input & (1u << ((x-5)/8)) ? accent : 0x3545;
    if (y >= 7 && y < 14 && x >= 4 && x < 27) {
        const unsigned glyphs[][7] = {
            {14,17,17,31,17,17,17}, {30,17,17,30,20,18,17},
            {17,27,21,21,17,17,17}, {14,17,17,15,1,1,14}, {31,1,2,4,8,8,8}
        };
        unsigned glyph = (x-4)/6, column = (x-4)%6;
        if (glyph == 3) glyph += side;
        if (column < 5 && (glyphs[glyph][y-7] & (16u >> column)))
            return glyph < 3 ? 0x7fff : accent;
    }
    return 0x1882;
}
