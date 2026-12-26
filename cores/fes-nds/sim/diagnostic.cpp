// SPDX-License-Identifier: GPL-3.0-or-later
// Functional CPU stand-ins only. Each memory-mapped access steps the RTL
// once. Code and literals are private to each Unicorn instance.
#include "bench.h"
#include <unicorn/unicorn.h>
#include <fstream>
#include <iostream>
#include <memory>
#include <vector>

static void checked(uc_err e) {
    if (e != UC_ERR_OK) throw std::runtime_error(uc_strerror(e));
}

class Processor {
    static constexpr uint32_t io_base = 0x04000000;
    std::unique_ptr<uc_engine, decltype(&uc_close)> cpu{nullptr, uc_close};
    Bench& bench;
    bool arm7;
    uint32_t pc, end;
    std::string fault;

    uint32_t access(uint32_t offset, unsigned size, bool write, uint32_t value) {
        try {
            check((size == 1 || size == 2 || size == 4) && offset % size == 0,
                  "unaligned or invalid access");
            unsigned lane = offset & 3;
            Access op{io_base + offset - lane, value << (8*lane),
                      uint8_t(write ? ((1u << size)-1) << lane : 0)};
            auto data = arm7 ? bench.step({}, op)[1] : bench.step(op)[0];
            return (data >> (8*lane)) & (0xffffffffu >> (32-8*size));
        } catch (const std::exception& e) {
            // Do not unwind through Unicorn's C callbacks.
            fault = e.what();
            uc_emu_stop(cpu.get());
            return 0;
        }
    }

    static uint64_t read(uc_engine*, uint64_t off, unsigned size, void* context) {
        return static_cast<Processor*>(context)->access(off, size, false, 0);
    }
    static void write(uc_engine*, uint64_t off, unsigned size, uint64_t data, void* context) {
        static_cast<Processor*>(context)->access(off, size, true, data);
    }
    uint32_t reg(int id) const {
        uint32_t v;
        checked(uc_reg_read(cpu.get(), id, &v));
        return v;
    }

public:
    Processor(Bench& b, bool secondary, const char* path)
        : bench(b), arm7(secondary), pc(arm7 ? 0x03800000 : 0x02000000), end(pc + 0xffc) {
        std::ifstream file(path, std::ios::binary);
        std::vector<char> code(std::istreambuf_iterator<char>(file), {});
        check(!code.empty() && code.size() < 0xffc, "missing or oversized test program");
        uc_engine* handle = nullptr;
        checked(uc_open(UC_ARCH_ARM, UC_MODE_ARM, &handle));
        cpu.reset(handle);
        checked(uc_ctl_set_cpu_model(handle, arm7 ? UC_CPU_ARM_TI925T : UC_CPU_ARM_946));
        checked(uc_mem_map(handle, pc, 4096, UC_PROT_READ | UC_PROT_EXEC));
        checked(uc_mem_write(handle, pc, code.data(), code.size()));
        checked(uc_reg_write(handle, UC_ARM_REG_LR, &end));
        checked(uc_mmio_map(handle, io_base, 0x02220000, read, this, write, this));
    }

    bool done() const { return pc == end; }
    uint32_t result() const { return reg(UC_ARM_REG_R0); }

    void run() {
        if (done()) return;
        // Bit zero of the start address selects Thumb on resumption.
        checked(uc_emu_start(cpu.get(), pc | ((reg(UC_ARM_REG_CPSR) >> 5) & 1), end,
                             0, arm7 ? 16 : 32));
        if (!fault.empty()) throw std::runtime_error(fault);
        pc = reg(UC_ARM_REG_PC);
    }
};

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

static void diagnostic(Bench& b, const char* a9, const char* a7, unsigned input,
                       const char* capture) {
    b.reset();
    b.dut.keys = (input & 1) | ((input & 2) << 9);
    b.dut.pen_down = input >> 2;
    Processor main_cpu(b, false, a9), sub_cpu(b, true, a7);
    for (unsigned i = 0; i < 1024 && (!main_cpu.done() || !sub_cpu.done()); ++i) {
        main_cpu.run();
        sub_cpu.run();
    }
    check(main_cpu.done() && sub_cpu.done(), "ARM program timed out");
    check(sub_cpu.result() == (0x90070000u ^ input) && main_cpu.result() == input,
          "input response mismatch");
    auto status = b.step({0x04000184}, {0x04000184});
    check(status[0] == 0x8101 && status[1] == 0x8101, "FIFO not drained cleanly");

    b.next_frame();
    std::array<uint16_t, 256*192*2> pixels{};
    unsigned count = 0;
    for (unsigned i = 0; i < Bench::frame; ++i) {
        b.step();
        if (!b.dut.pixel_valid) continue;
        check(count < 256*192 && count == unsigned(b.dut.pixel_y*256 + b.dut.pixel_x),
              "raster order");
        for (unsigned s = 0; s < 2; ++s) {
            unsigned pixel = s ? b.dut.bottom_rgb : b.dut.top_rgb;
            if (pixel != expected(s, b.dut.pixel_x/8, b.dut.pixel_y/8, input))
                throw std::runtime_error("incorrect panel " + std::to_string(s) +
                                         " pixel " + std::to_string(count));
            pixels[s*256*192 + count] = pixel;
        }
        ++count;
    }
    check(count == 256*192, "short frame");
    if (capture) {
        std::ofstream out(capture, std::ios::binary);
        out << "P6\n256 384\n255\n";
        for (unsigned rgb : pixels)
            for (unsigned shift : {0, 5, 10}) out.put(char(((rgb >> shift) & 31)*255/31));
        out.close();
        check(bool(out), "could not save raw panel capture");
    }
}

int main(int argc, char** argv) try {
    check(argc == 3 || argc == 4, "usage: diagnostic arm9.bin arm7.bin [capture.ppm]");
    Bench bench;
    for (unsigned input = 0; input < 8; ++input)
        diagnostic(bench, argv[1], argv[2], input, input == 5 && argc == 4 ? argv[3] : nullptr);
    std::cout << "PASS ARM/Thumb input round trip, 8 A/X/pen combinations, 786432 pixels\n";
} catch (const std::exception& e) {
    std::cerr << "FAIL " << e.what() << '\n';
    return 1;
}
