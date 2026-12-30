// SPDX-License-Identifier: GPL-3.0-or-later
#pragma once
#include <verilated_save.h>
#include <cstring>

// Private, same-executable snapshots, taken between host frames.
// The checksum detects accidental mixups and damage. Never load a snapshot
// from an untrusted source. Verilator's representation is build-specific.
namespace checkpoint {
static uint64_t checksum(const uint8_t* bytes, size_t count) {
    uint64_t v = 14695981039346656037ull;
    for (size_t i = 0; i < count; ++i) v = (v ^ bytes[i])*1099511628211ull;
    return v;
}

static uint64_t checksum(const Bytes& data) {
    return checksum(data.data(), data.size());
}

// Back the Verilator streams with memory so we can validate the complete
// file before decoding the first register, and replace the old file atomically.
class Writer final : public VerilatedSerialize {
public:
    Bytes bytes;
    void flush() override {
        bytes.insert(bytes.end(), m_bufp, m_cp);
        m_cp = m_bufp;
    }
};

class Reader final : public VerilatedDeserialize {
    const Bytes& bytes;
    size_t offset = 0, padding = 0;
    void fill() override {
        check(m_cp <= m_endp-padding, "checkpoint ends inside a register");
        const size_t left = (m_endp-padding)-m_cp;
        std::memmove(m_bufp, m_cp, left);
        size_t n = std::min(bufferSize()-left, bytes.size()-offset);
        std::memcpy(m_bufp+left, bytes.data()+offset, n);
        offset += n;
        m_cp = m_bufp;
        m_endp = m_bufp+bufferSize();
        // The Verilator stream can read an entire block in one call.
        // Leave a zero-padded tail, as the file reader does at EOF.
        padding = bufferSize()-left-n;
        std::memset(m_endp-padding, 0, padding);
    }
public:
    explicit Reader(const Bytes& data) : bytes(data) { m_endp = m_bufp; }
    bool done() const { return offset == bytes.size() && m_cp == m_endp-padding; }
};

static constexpr size_t ram_size = 0x430000; // Exclude the two BIOS images.

struct Identity {
    uint64_t executable, rom, bios, firmware, capacity;
    explicit Identity(const Machine& m)
        : executable(checksum(read_file("/proc/self/exe", 512u << 20))),
          rom(checksum(m.image.rom)),
          bios(checksum(m.image.ram.data()+ram_size, Image::bios9+4096-ram_size)),
          firmware(checksum(m.flash)), capacity(m.save.size()) {}
};

static void write(const std::string& path, Machine& m, const Identity& id) {
    Writer out;
    out << std::string("FES-NDS-4") << id.executable << id.rom << id.bios
        << id.firmware << id.capacity;
    out << m.frames << m.ticks << m.waits << m.noise << m.blowing << m.stalls;
    // A stopped raster needs both the last complete screen and the prefix
    // of the next one. Input can wake it in a later invocation.
    out << m.raster << m.count;
    out.write(m.pixels.data(), sizeof(m.pixels));
    out.write(m.scan.data(), sizeof(m.scan));
    out.write(m.image.ram.data(), ram_size);
    // Both GX lists can be live, including an entry between AXI beats.
    out.write(m.gx.words.data(), sizeof(m.gx.words));
    out.write(m.save.data(), m.save.size());
    if (m.dut.dsi_memory) {
        out.write(m.image.ram.data()+0x440000, 0xc0000);
        out.write(m.image.ram.data()+0x1400000, 0xc00000);
    }
    out << m.dut;
    out.flush();
    out << checksum(out.bytes);
    out.flush();
    commit_save(path, out.bytes);
}

static void restore(const std::string& path, Machine& m, const Identity& id, bool has_save) {
    Bytes bytes = read_file(path, 32u << 20);
    check(bytes.size() > ram_size+sizeof(m.gx.words)+m.save.size()+sizeof(uint64_t), "short checkpoint");
    uint64_t sum;
    std::memcpy(&sum, bytes.data()+bytes.size()-sizeof(sum), sizeof(sum));
    bytes.resize(bytes.size()-sizeof(sum));
    check(checksum(bytes) == sum, "damaged checkpoint");
    Reader in(bytes);
    uint32_t length;
    char tag[9];
    in >> length;
    check(length == sizeof(tag), "invalid checkpoint");
    in.read(tag, sizeof(tag));
    check(std::memcmp(tag, "FES-NDS-4", sizeof(tag)) == 0, "invalid checkpoint");
    uint64_t executable, rom, bios, firmware, capacity;
    in >> executable >> rom >> bios >> firmware >> capacity;
    check(id.executable == executable, "checkpoint requires the original simulator executable");
    check(id.rom == rom && id.bios == bios && id.firmware == firmware,
          "checkpoint ROM or system files differ");
    check(id.capacity == capacity, "use the checkpoint's original --save-size");
    in >> m.frames >> m.ticks >> m.waits >> m.noise >> m.blowing >> m.stalls;
    in >> m.raster >> m.count;
    check(m.raster < raster_cycles && m.count <= dots, "invalid checkpoint raster");
    in.read(m.pixels.data(), sizeof(m.pixels));
    in.read(m.scan.data(), sizeof(m.scan));
    in.read(m.image.ram.data(), ram_size);
    in.read(m.gx.words.data(), sizeof(m.gx.words));
    Bytes save(m.save.size());
    in.read(save.data(), save.size());
    check(!has_save || save == m.save, "checkpoint would roll back the existing save");
    m.dirty = save != m.save;
    m.save = std::move(save);
    if (m.dut.dsi_memory) {
        in.read(m.image.ram.data()+0x440000, 0xc0000);
        in.read(m.image.ram.data()+0x1400000, 0xc00000);
    }
    in >> m.dut;
    check(in.done(), "checkpoint length mismatch");
}
}
