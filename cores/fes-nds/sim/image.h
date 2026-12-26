// SPDX-License-Identifier: GPL-3.0-or-later
#pragma once
#include "bootstrap.h"
#include <algorithm>
#include <cstdint>
#include <fstream>
#include <stdexcept>
#include <string>
#include <vector>

using Bytes = std::vector<uint8_t>;

inline void check(bool ok, const std::string& reason) {
    if (!ok) throw std::runtime_error(reason);
}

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

inline uint32_t word(const Bytes& data, size_t at) {
    return data.at(at) | data.at(at+1) << 8 | data.at(at+2) << 16 | uint32_t(data.at(at+3)) << 24;
}

inline void store(Bytes& data, size_t at, uint32_t value, unsigned lanes = 15) {
    for (unsigned i = 0; i < 4; ++i)
        if ((lanes >> i) & 1) data.at(at+i) = uint8_t(value >> (8*i));
}

struct Image {
    Bytes rom, ram = Bytes(0x435000);
    static constexpr uint64_t start = (uint64_t(0x027ffa00) << 32) | 0x027ff900;

    explicit Image(Bytes bytes) : rom(std::move(bytes)) {
        validate_header(rom, rom.size());
        for (auto field : {0x20, 0x30}) {
            uint32_t at = word(rom, field), dest = word(rom, field+8), n = word(rom, field+12);
            if ((dest >> 24) == 2) {
                std::copy_n(rom.begin()+at, n, ram.begin()+(dest & 0x3fffff));
            } else {
                for (uint32_t i = 0; i < n; ++i) {
                    uint32_t a = dest+i;
                    ram.at(a < 0x03800000 ? 0x410000+(a&0x7fff) : 0x400000+(a&65535)) = rom[at+i];
                }
            }
        }
        std::copy_n(rom.begin(), 0x170, ram.begin()+0x3ffe00);
        static_assert(sizeof(boot9) <= 256 && sizeof(boot7) <= 256);
        std::copy_n(boot9, sizeof(boot9), ram.begin()+0x3ff900);
        std::copy_n(boot7, sizeof(boot7), ram.begin()+0x3ffa00);
        store(ram, 0x3ffc40, 1, 3);
        // Gamecard IDs match the plain card model. The two CRC fields
        // are copied from the supplied header, without modifying ROM.
        for (size_t base : {0x3ff800, 0x3ffc00}) {
            store(ram, base, 0x1fc2);
            store(ram, base+4, 0x1fc2);
            store(ram, base+8, (word(rom, 0x6c) << 16) | (word(rom, 0x15c) >> 16));
        }
        store(ram, 0x3ff860, word(rom, 0x38));
        store(ram, 0x3ff868, 0x3fe00);
        store(ram, 0x3ff880, 7);
        store(ram, 0x3ff884, 6);
        // Same user settings as the built-in system SPI profile.
        store(ram, 0x3ffc80, 0x01000005);
        store(ram, 0x3ffc84, 0x00460001);
        store(ram, 0x3ffc88, 0x00530045);
        ram[0x3ffc9a] = 3;
        store(ram, 0x3ffcd8, 0x01000100);
        store(ram, 0x3ffcdc, 0x0ef20000);
        store(ram, 0x3ffce0, 0xbfff0e6e);
        ram[0x3ffce4] = 1;
    }

    void bios(bool arm7, const std::string& path) {
        size_t size = arm7 ? 16384 : 4096;
        auto bios = read_file(path, size);
        check(bios.size() == size, "wrong BIOS size");
        std::copy(bios.begin(), bios.end(), ram.begin() + (arm7 ? 0x430000 : 0x434000));
    }

    void profile(const Bytes& firmware) {
        check(firmware.size() == 0x40000, "expected 256 KiB DS firmware");
        size_t base = (word(firmware, 0x20) & 65535) * 8;
        check(base+0x174 <= firmware.size(), "invalid user profile location");
        store(ram, 0x3ff868, base);
        store(ram, 0x3ff874, word(firmware, 0x26), 3);
        if (((firmware[base+0x70]+1) & 127) == firmware[base+0x170]) base += 256;
        std::copy_n(firmware.begin()+base, 0x70, ram.begin()+0x3ffc80);
    }

    unsigned adc(unsigned axis, int pixel) const {
        const size_t base = 0x3ffcd8;
        int a = word(ram, base+axis*2) & 4095, b = word(ram, base+6+axis*2) & 4095;
        int x = ram[base+4+axis], y = ram[base+10+axis];
        if (x == y) return 256 + pixel*(axis ? 18 : 14);
        return std::clamp(a + (pixel-x)*(b-a)/(y-x), 0, 4095);
    }

    static constexpr size_t max_size = 512u << 20;
    // The local library check and full loader apply identical bounds.
    static void validate_header(const Bytes& header, size_t size) {
        check(header.size() >= 512 && size >= 512, "short NTR header");
        check(size <= max_size, "image larger than 512 MiB");
        const auto arm9 = program_range(header, size, 0x20, false);
        const auto arm7 = program_range(header, size, 0x30, true);
        check(arm9.second <= arm7.first || arm7.second <= arm9.first, "overlapping programs");
    }

private:
    // The upper 2 KiB of the main RAM mirror carry the bootstrap and header.
    // ARM7 images may span the shared/private WRAM boundary at 0x03800000.
    static std::pair<size_t,size_t> program_range(const Bytes& rom, size_t size,
                                                   unsigned field, bool sub) {
        uint32_t at = word(rom, field), pc = word(rom, field+4);
        uint32_t dest = word(rom, field+8), n = word(rom, field+12);
        check(at >= 512 && at <= size && n && n <= size-at, "bad program extent");
        unsigned width = (pc & 1) ? 2 : 4;
        check(!(dest & 3) && ((pc & 2) == 0 || width == 2) && (pc & ~1u) >= dest &&
              uint64_t(pc & ~1u)+width <= uint64_t(dest)+n, "invalid executable entry");
        if ((dest >> 24) == 2) {
            unsigned off = dest & 0x3fffff;
            check(off < 0x3ff800 && n <= 0x3ff800-off, "main RAM segment exceeds usable RAM");
            return {off, off+n};
        }
        check(sub && dest >= 0x037f8000 && dest < 0x03810000 && n <= 0x03810000-dest,
              "unsupported load address");
        return {0x400000, 0x418000};
    }
};
