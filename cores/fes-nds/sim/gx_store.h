// SPDX-License-Identifier: GPL-3.0-or-later
#pragma once
#include <array>
#include <cstdint>

// Front and back GX lists each have 8192 slots of two 32-byte beats.
// Call once before every rising edge, including clocks with CE low.
struct GXStore {
    std::array<std::uint32_t,32768*8> words{};

    template<class DUT>
    void drive(DUT& dut, bool ready=true) {
        dut.gx_ready = dut.gx_valid && ready && !dut.reset;
        if (!dut.gx_ready) return;
        auto* beat = words.data() + 8*dut.gx_addr;
        if (dut.gx_write) {
            for (unsigned i=0; i<8; ++i) beat[i] = dut.gx_wdata[i];
        } else {
            for (unsigned i=0; i<8; ++i) dut.gx_rdata[i] = beat[i];
        }
    }
};
