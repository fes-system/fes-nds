// SPDX-License-Identifier: GPL-3.0-or-later
#pragma once

#include <cstdint>
#include <deque>
#include <random>
#include <stdexcept>
#include <string>

// Each CPU owns a transmit queue. Both ports see the pre-edge occupancy.
static void random_fifo(Bench& b) {
    constexpr uint32_t cnt = 0x04000184, send = 0x04000188, recv = 0x04100000;
    struct Port {
        std::deque<uint32_t> tx;
        uint32_t last = 0;  // Last word removed by the peer.
        bool enabled = false, error = false;
    } cpu[2];
    std::mt19937 rng(0x4e4453);
    b.reset();
    for (int step = 0; step < 10000; ++step) {
        auto check = [step](int i, const char* reg, uint32_t got, uint32_t expected) {
            if (got != expected)
                throw std::runtime_error(std::string(i ? "ARM7 " : "ARM9 ") + reg +
                    " at FIFO step " + std::to_string(step) + ": got " +
                    std::to_string(got) + ", expected " + std::to_string(expected));
        };
        auto status = b.step(Access{cnt}, Access{cnt});
        Access op[2]{};
        for (int i = 0; i < 2; ++i) {
            const auto& p = cpu[i];
            const auto& rx = cpu[1 - i].tx;
            check(i, "IPCFIFOCNT", status[i],
                  (p.enabled << 15) | (p.error << 14) |
                  ((rx.size() == 16) << 9) | (rx.empty() << 8) |
                  ((p.tx.size() == 16) << 1) | p.tx.empty());

            unsigned choice = rng() % 20;
            if (choice == 0) {
                uint32_t data = rng() % 4 ? 0x8000 : 0;
                data |= rng() & 0x4000;
                if (rng() % 8 == 0) data |= 8;
                op[i] = Access{cnt, data, 3};
            } else if (choice <= 9) {
                op[i] = Access{send, uint32_t(rng()), 15};
            } else if (choice <= 18) {
                op[i] = Access{recv};
            }
        }

        auto result = b.step(op[0], op[1]);
        for (int i = 0; i < 2; ++i) {
            auto& src = cpu[i];
            auto& dst = cpu[1 - i];
            const bool push = op[i].addr == send && src.enabled;
            const bool pop = op[1 - i].addr == recv && dst.enabled;
            const bool empty = src.tx.empty(), full = src.tx.size() == 16;
            if (op[1 - i].addr == recv)
                check(1 - i, "IPCFIFORECV", result[1 - i], empty ? src.last : src.tx.front());
            if (push && full) src.error = true;
            if (pop && empty) dst.error = true;
            if (pop && !empty) {
                src.last = src.tx.front();
                src.tx.pop_front();
            }
            if (push && !full) src.tx.push_back(op[i].data);
            if (op[i].addr == cnt) {
                src.enabled = op[i].data & 0x8000;
                if (op[i].data & 0x4000) src.error = false;
                if (op[i].data & 8) {
                    src.tx.clear();
                    src.last = 0;
                }
            }
        }
    }
}
