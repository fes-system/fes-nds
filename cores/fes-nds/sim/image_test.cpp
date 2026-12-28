// SPDX-License-Identifier: GPL-3.0-or-later
#include "storage.h"
#include "input.h"
#include <iostream>

static void rejected(Bytes rom) {
    try {
        Image invalid(std::move(rom));
    } catch (const std::runtime_error&) {
        return;
    }
    throw std::runtime_error("invalid header was accepted");
}

int main() try {
    Input tap("21,1a,255,191"), up("22,0");
    check(tap.pen && tap.frame == 21 && tap.mask == 26 && tap.x == 255 && tap.y == 191 &&
          up.frame == 22 && !up.pen && !up.mask, "scripted input");
    for (auto line : {"0,1", "3,4000", "2,0,1", "2,0,256,1", "3,0,1,192", "2,1,", "1z,2"}) {
        bool rejected_input = false;
        try { Input invalid(line); }
        catch (const std::runtime_error&) { rejected_input = true; }
        check(rejected_input, "bad input accepted");
    }
    Bytes rom(0x210);
    rom[0x14] = 8; // trimmed 32 MiB card
    store(rom, 0x20, 0x200);
    store(rom, 0x24, 0x02000000);
    store(rom, 0x28, 0x02000000);
    store(rom, 0x2c, 8);
    store(rom, 0x30, 0x208);
    store(rom, 0x34, 0x037ffffd);
    store(rom, 0x38, 0x037ffffc);
    store(rom, 0x3c, 8);
    store(rom, 0x200, 0x12345678);
    store(rom, 0x208, 0x87654321);
    store(rom, 0x20c, 0x11112222);
    Bytes header(rom.begin(), rom.begin()+512);
    Image::validate_header(header, rom.size());
    for (size_t size : {rom.size()-1, Image::max_size+1}) {
        bool bad = false;
        try { Image::validate_header(header, size); }
        catch (const std::runtime_error&) { bad = true; }
        check(bad, "wrong library image size accepted");
    }
    Image valid(rom);
    check(word(valid.ram, 0) == 0x12345678, "ARM9 segment");
    check(word(valid.ram, 0x417ffc) == 0x87654321, "ARM7 shared WRAM");
    check(word(valid.ram, 0x400000) == 0x11112222, "ARM7 private WRAM");
    check(word(valid.ram, 0x3ffe34) == 0x037ffffd, "Thumb entry");
    check(word(valid.ram, 0x3ff800) == 0x1fc2 && word(valid.ram, 0x3ffc04) == 0x1fc2,
          "boot record must not overlap the entry stubs");
    check(valid.adc(0, 64) == 1152 && valid.adc(1, 128) == 2560, "touch calibration");
    rejected(Bytes(511));
    for (unsigned field : {0x20, 0x30}) {
        for (auto offset : {0, 4, 8, 12}) {
            Bytes bad(rom);
            store(bad, field+offset, 0xfffffffcu);
            rejected(bad);
        }
        Bytes bad(rom);
        store(bad, field+12, 0);
        rejected(bad);
        store(bad, field+12, 8);
        store(bad, field+4, word(rom, field+8)+8);
        rejected(bad);
        store(bad, field+4, word(rom, field+8)+2);
        rejected(bad);
    }
    for (unsigned overlap : {0x02400004, 0x027ff800, 0x0380fffc}) {
        Bytes bad(rom);
        store(bad, 0x34, overlap);
        store(bad, 0x38, overlap);
        rejected(bad);
    }
    Bytes profile(0x40000);
    store(profile, 0x20, 0x7fc0);
    // Valid CRC16 over each 112-byte record, with counters 127 and 0.
    store(profile, 0x3fe70, 0xf0eb007f);
    profile[0x3ff06] = 42;
    store(profile, 0x3ff70, 0xf64a0000);
    valid.profile(profile);
    check(valid.ram[0x3ffc86] == 42, "profile generation wrap");
    bool refused = false;
    try {
        check_paths("boot.nds", "", "./boot.nds", "");
    } catch (const std::runtime_error&) {
        refused = true;
    }
    check(refused, "capture must not overwrite ROM");
    Bytes save(65536, 0xff);
    save[0x1234] = 0x55;
    const std::string path = "build/test.sav";
    commit_save(path, save);
    check(read_backup(path) == save, "EEPROM save round trip");

    // Two runs read the same image and edit different bytes. A late exit
    // must not roll back a successful earlier commit or recreate a deletion.
    Bytes newer(save), late(save);
    newer[9] = 0x11;
    late[7] = 0x22;
    auto conflict = [&](const Bytes& original) {
        try {
            commit_backup(path, original, late);
        } catch (const std::runtime_error& e) {
            if (std::string(e.what()).find("backup changed") == std::string::npos) throw;
            return;
        }
        throw std::runtime_error("stale backup replaced another run's progress");
    };
    commit_backup(path, save, newer);
    conflict(save);
    conflict({}); // absent when the other run started
    check(read_backup(path) == newer, "newer backup changed");
    std::filesystem::remove(path);
    conflict(save);
    check(!std::filesystem::exists(path), "deleted backup recreated");
    commit_backup(path, {}, save);
    check(read_backup(path) == save, "new backup not committed");
    std::cout << "PASS direct loader, RAM boundaries, Thumb, malformed headers, profile\n";
} catch (const std::exception& e) {
    std::cerr << "FAIL " << e.what() << "\n";
    return 1;
}
