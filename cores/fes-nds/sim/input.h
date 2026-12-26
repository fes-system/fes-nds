// SPDX-License-Identifier: GPL-3.0-or-later
#pragma once
#include "image.h"
#include <charconv>
#include <string_view>

// An input change takes effect before the specified one-based frame.
// The complete state persists until the next change, including the pen.
struct Input {
    unsigned frame, mask, x = 0, y = 0;
    bool pen = false;

    explicit Input(std::string_view text) {
        auto cursor = text.data(), end = cursor+text.size();
        auto field = [&](unsigned& value, int base) {
            auto result = std::from_chars(cursor, end, value, base);
            check(result.ec == std::errc{}, "invalid --at field");
            cursor = result.ptr;
        };
        auto comma = [&]() {
            check(cursor != end && *cursor == ',', "expected --at FRAME,HEXKEYS[,X,Y]");
            ++cursor;
        };
        field(frame, 10);
        comma();
        field(mask, 16);
        if (cursor != end) {
            pen = true;
            comma();
            field(x, 10);
            comma();
            field(y, 10);
        }
        check(cursor == end && frame && mask < 0x4000 && x < 256 && y < 192,
              "invalid --at frame, buttons or pen coordinates");
    }
};
