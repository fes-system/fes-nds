// SPDX-License-Identifier: GPL-3.0-or-later
#pragma once

// A full-frequency RTC check in one frame. ARM7 drives the serial GPIO
// lines and observes IF. ARM9 checks both date snapshots after IPC.
static void clock_test(Machine& m) {
    m.frame();
    m.report();
    const auto& ram = m.image.ram;
    std::cout << "RTC readback" << std::hex;
    for (unsigned i = 0; i < 6; ++i) std::cout << " " << word(ram, 0x10000 + 4*i);
    std::cout << std::dec << "\n";
    check(!m.first_fault && m.misses.empty(), "unexpected RTC guest bus or CPU state");
    check(word(ram, 0x10014) == 0x434c4b37, "ARM7 RCNT interrupt gate");
    check(word(ram, 0x10010) == 0x434c4b39, "ARM9 RTC date rollback");
    std::cout << "PASS ARM7 serial RTC, leap date, rollback, PM bit, SI interrupt and ARM9 IPC\n";
}
