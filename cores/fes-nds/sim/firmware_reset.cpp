// SPDX-License-Identifier: GPL-3.0-or-later
#include "Vnds_machine.h"
#include "image.h"
#include <iostream>
#include <set>

int main(int argc, char** argv) try {
    bool auth = argc == 5 && std::string(argv[2]) == "--auth-pair";
    bool probe = auth || (argc == 5 && std::string(argv[2]) == "--reset-pair");
    check(argc == 2 || probe, "provide DSi media directory [--reset-pair|--auth-pair ARM9.rom ARM7.rom]");
    const std::string dir = argv[1];
    Bytes ram(1u << 25);
    for (auto item : {std::pair{"dsi_bios9.bin", 0x520000}, {"dsi_bios7.bin", 0x530000},
                      {"bios9.bin", 0x434000}, {"bios7.bin", 0x430000}}) {
        if (probe) continue;
        size_t size = item.second >= 0x520000 ? 65536 : item.second == 0x434000 ? 4096 : 16384;
        auto bios = read_file(dir + "/" + item.first, size);
        check(bios.size() == size, "incorrect BIOS size");
        std::copy(bios.begin(), bios.end(), ram.begin()+item.second);
    }
    const auto flash = read_file(dir+"/dsi_firmware.bin", 131072);
    check(flash.size() == 131072, "incorrect DSi firmware size");
    std::ifstream nand(dir+"/dsi_nand.bin", std::ios::binary | std::ios::ate);
    check(bool(nand), "cannot open NAND read-only");
    const std::streamoff size = nand.tellg();
    check(size >= 1024 && (size % 512 == 0 || size % 512 == 64), "invalid NAND extent");
    const uint64_t payload = uint64_t(size) & ~uint64_t(511);
    if (size % 512 == 64) {
        char footer[16];
        nand.seekg(payload);
        check(bool(nand.read(footer,16)) && std::string(footer,16) == "DSi eMMC CID/CPU", "unknown NAND footer");
    }
    Bytes sector(512);
    uint32_t cached = ~0u;
    if (probe) {
        for (int cpu=0; cpu<2; ++cpu) {
            auto program = read_file(argv[3+cpu],65536);
            check(program.size() == 65536, "reset ROM must be 64 KiB");
            std::copy(program.begin(),program.end(),ram.begin()+0x520000+cpu*65536);
        }
    }
    unsigned reads = 0;
    Vnds_machine dut;
    dut.ce = dut.mem_ready = dut.gx_ready = dut.rom_ready = dut.save_ready = 1;
    dut.rom_rdata = ~0u;
    dut.save_rdata = 255;
    dut.dsi_memory = dut.firmware_present = 1;
    dut.reset = 1;
    dut.clk = 0;
    dut.eval();
    dut.clk = 1;
    dut.eval();
    check(dut.pc == 0xffff0000ULL, "unexpected CPU reset vectors");
    dut.reset = 0;
    std::set<unsigned> missing[2];
    bool first[2] = {};
    std::array<uint32_t,32> history{};
    unsigned retired = 0;
    for (unsigned t=0; t<(probe ? 24000000u : 4000000u); ++t) {
        auto pc7 = uint32_t(dut.pc >> 32);
        if (probe) {
            check((uint32_t(dut.pc) >> 16) == 0xffff && pc7 < 65536,
                  "reset probe transferred control outside its ROM");
        }
        if (!retired || history[(retired-1)%history.size()] != pc7)
            history[retired++ % history.size()] = pc7;
        dut.clk = 0;
        dut.rom_ready = (t % 11) > 3;
        dut.eval();
        if (dut.rom_valid) {
            uint32_t base = dut.rom_addr & ~511u;
            if (probe && (!auth || word(ram,532) != 1))
                check(base == 512, "read outside descriptor before authorization");
            check(uint64_t(base)+512 <= payload, "eMMC read outside NAND");
            if (cached != base) {
                nand.seekg(base);
                check(bool(nand.read(reinterpret_cast<char*>(sector.data()),512)), "short NAND sector");
                cached = base;
            }
            dut.rom_rdata = word(sector,dut.rom_addr & 511);
            reads += dut.bus_ce && dut.rom_ready;
        }
        dut.firmware_data = flash.at(dut.firmware_addr % flash.size());
        if (dut.mem_valid && dut.bus_ce) {
            dut.mem_rdata = word(ram, dut.mem_addr);
            if (dut.mem_wstrb) store(ram,dut.mem_addr,dut.mem_wdata,dut.mem_wstrb);
            for (int cpu=0;cpu<2;++cpu) {
                if (dut.mem_addr == 0x520000u + 65536u*cpu && !first[cpu]) {
                    first[cpu] = true;
                    std::cout << "ARM" << (cpu ? 7 : 9) << " fetched reset vector at tick " << t << '\n';
                }
            }
        }
        dut.eval();
        for (int cpu=0; cpu<2; ++cpu) {
            auto a = uint32_t(dut.transaction_addr >> (cpu*32));
            if (dut.bus_ce && ((dut.transaction_valid & dut.unmapped) >> cpu & 1) &&
                missing[cpu].size() < 32 && missing[cpu].insert(a).second)
                std::cout << "ARM" << (cpu ? 7 : 9) << " unmapped 0x" << std::hex << a << std::dec << " tick " << t << '\n';
        }
        dut.clk = 1;
        dut.eval();
        if (dut.fault || (probe && (word(ram,524) == (auth ? 0x53544744 : 0x39444f4e) || word(ram,532) == 2))) break;
    }
    std::cout << "end PC9=0x" << std::hex << uint32_t(dut.pc) << " PC7=0x" << uint32_t(dut.pc>>32)
              << " fault=" << unsigned(dut.fault) << '\n';
    if (dut.fault) {
        std::cout << "ARM7 PC sequence:";
        for (unsigned i=retired > history.size() ? retired-history.size() : 0; i<retired; ++i)
            std::cout << " " << std::hex << history[i%history.size()];
        std::cout << '\n';
    }
    check(first[0] && first[1], "both reset fetches required");
    std::cout << std::dec << "accepted eMMC reads=" << reads << '\n';
    if (probe) {
        nand.seekg(512);
        check(bool(nand.read(reinterpret_cast<char*>(sector.data()),512)), "short boot descriptor");
        unsigned expected_reads = 256;
        check(!dut.fault && std::equal(sector.begin(),sector.end(),ram.begin()) &&
              std::equal(flash.begin(),flash.begin()+40,ram.begin()+0x300),
              "descriptor or firmware prefix read mismatch");
        if (auth && word(ram,532) == 2) {
            check(reads == 256 && !word(ram,512) && !word(ram,524), "data staged after rejection");
            std::cout << "REJECT descriptor before bootcode reads or execution\n";
            return 4;
        }
        if (auth) {
            for (auto part : {std::pair{0x20,0x80000}, {0x30,0x100000}}) {
                uint32_t at = word(sector,part.first), bytes = word(sector,part.first+12);
                check(bytes && bytes <= 0x80000 && uint64_t(at)+bytes <= payload, "invalid staged extent");
                Bytes encrypted(bytes);
                nand.seekg(at);
                check(bool(nand.read(reinterpret_cast<char*>(encrypted.data()),bytes)) &&
                      std::equal(encrypted.begin(),encrypted.end(),ram.begin()+part.second),
                      "staged bootcode differs from NAND");
                expected_reads += bytes/2;
            }
        }
        uint32_t sum = 0;
        for (size_t i=0; i<512; i+=2) sum += sector[i] | uint32_t(sector[i+1])<<8;
        if (auth) check(word(ram,532) == 1 && word(ram,512) == 1 && word(ram,524) == 0x53544744, "authenticated descriptor did not reach staging");
        else check(word(ram,516) == 0x39524459 && word(ram,520) == sum &&
              word(ram,524) == 0x39444f4e, "ARM9 did not verify ARM7 sector");
        check(!dut.fault && reads == expected_reads &&
              std::equal(sector.begin(),sector.end(),ram.begin()), "ARM7 sector probe failed");
        std::cout << (auth ? "PASS descriptor authenticated, both staged extents matched NAND; handoff held\n" : "PASS diagnostic descriptor read and checksum\n");
    }
    return probe ? 0 : (dut.fault ? 2 : 3);
} catch (const std::exception& e) {
    std::cerr << e.what() << '\n';
    return 1;
}
