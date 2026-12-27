// SPDX-License-Identifier: GPL-3.0-or-later
#pragma once
#include "native/de25_nds_image.hpp"
#include <fstream>

using nds::Bytes;
using nds::check;
using nds::word;
using nds::store;

inline Bytes read_file(const std::string& name, size_t limit) {
    std::ifstream in(name, std::ios::binary | std::ios::ate);
    check(bool(in), "cannot open " + name);
    auto n = in.tellg();
    check(n > 0 && uint64_t(n) <= limit, "invalid file size for " + name);
    Bytes data(static_cast<size_t>(n));
    in.seekg(0);
    check(bool(in.read(reinterpret_cast<char*>(data.data()), n)), "short read of " + name);
    return data;
}

struct Image : nds::BootImage {
    Bytes rom;

    explicit Image(Bytes bytes) : BootImage(bytes.size(),
        [&bytes](size_t offset, uint8_t* out, size_t count) {
            std::copy_n(bytes.data()+offset, count, out);
        }), rom(std::move(bytes)) {}

    void bios(bool arm7, const std::string& path) {
        BootImage::bios(arm7, read_file(path, arm7 ? 16384 : 4096));
    }
};
