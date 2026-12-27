// SPDX-License-Identifier: GPL-3.0-or-later
#pragma once
#include "image.h"

namespace nds {

// The admitted, read-only card must stay open and immutable through readback.
// File supplies file_size() and ReadExact(offset, buffer, length) as in FES.
// Keep only the CPU bootstrap and local system data in memory.
template<class File>
class LaunchImage {
    enum : unsigned { block_size = 16384 };
    File& card;
    const uint64_t size;
    const size_t capacity;
    const uint32_t media;
    BootImage boot;
    Bytes flash;

    static void fetch(File& file, size_t offset, uint8_t* out, size_t bytes) {
        while (bytes) {
            const size_t n = std::min<size_t>(bytes, block_size);
            if (!file.ReadExact(offset, out, n).ok()) throw std::runtime_error("short card read");
            offset += n;
            out += n;
            bytes -= n;
        }
    }

public:
    LaunchImage(File& file, size_t save_bytes, Bytes firmware = {},
                const Bytes& bios7 = {}, const Bytes& bios9 = {})
        : card(file), size(file.file_size()), capacity(save_bytes),
          media(save_kind(capacity) | (firmware.empty() ? 0u : 8u)),
          boot(size, [&file](size_t offset, uint8_t* out, size_t n) {
              fetch(file, offset, out, n);
          }), flash(std::move(firmware)) {
        if (!bios7.empty() || !bios9.empty()) {
            boot.bios(true, bios7);
            boot.bios(false, bios9);
        }
        if (flash.empty()) flash.resize(0x40000, 0xff);
        else boot.profile(flash);
    }

    const BootImage& image() const { return boot; }

    // Use resource-relative Mmio, or pass the slave offset within the
    // peripheral bridge. Stage only while held. The runtime owns the HPS
    // window, local clock, controls, RUN, STOP, and save file replacement.
    template<class Mmio, class Clock>
    void stage(Mmio& io, const Clock& clock, uint64_t deadline_ms,
               const Bytes* saved, uint32_t base = 0) const {
        check((base & 3) == 0 && base <= 0xffffffc0u, "invalid DS loader base");
        check(card.file_size() == size, "card length changed");
        check(!saved || saved->size() == capacity, "backup size mismatch");
        Bytes erased, block(block_size);
        if (!saved) erased.assign(capacity, 0xff);
        const Bytes& save = saved ? *saved : erased;
        auto budget = [&] {
            if (clock.NowMs() >= deadline_ms) throw std::runtime_error("DS staging timeout");
        };
        auto read = [&](uint32_t reg) {
            uint32_t value;
            if (!io.Read32(base + reg, &value).ok()) throw std::runtime_error("DS loader read failed");
            return value;
        };
        auto write = [&](uint32_t reg, uint32_t value) {
            if (!io.Write32(base + reg, value).ok()) throw std::runtime_error("DS loader write failed");
        };
        budget();
        check(read(0) == 0x4e445331, "wrong DS loader");
        check((read(4) & 0x13) == 0x11 && (read(0x2c) & 0xb) == 3, "DS is not held and drained");
        write(0x0c, uint32_t(size));
        write(0x10, media);
        write(8, 0x4c4f4144);
        check(read(4) == 0x31 && read(0x0c) == size && read(0x10) == media &&
              read(0x14) == 0, "DS staging rejected");

        for (bool verify : {false,true}) {
            auto transfer = [&](uint32_t start, const Bytes& data, size_t offset, size_t n) {
                budget();
                write(0x18, start);
                for (size_t i = 0; i < n; i += 4) {
                    if ((i & 4095) == 0) budget();
                    const auto value = word(data, offset+i);
                    if (!verify) write(0x1c, value);
                    else if (read(0x1c) != value) throw std::runtime_error("DS readback mismatch");
                }
                check(read(0x18) == start+n, "DS loader cursor mismatch");
            };
            transfer(0x40000000, boot.ram, 0, 0x418000);
            transfer(0x40430000, boot.ram, 0x430000, 0x5000);
            transfer(0x40800000, save, 0, capacity);
            transfer(0x40900000, flash, 0, flash.size());
            for (size_t offset = 0; offset < size; offset += block_size) {
                const auto n = std::min<size_t>(size-offset, block_size);
                fetch(card, offset, block.data(), n);
                // The full-word host needs the loader's FF tail support.
                const size_t aligned = (n+3) & ~size_t(3);
                std::fill(block.begin()+n, block.begin()+aligned, 0xff);
                transfer(0x60000000+offset, block, 0, aligned);
            }
            budget();
            check(read(0x14) == size && read(4) == 0x39, "incomplete DS load");
        }
    }
};
} // namespace nds
