// SPDX-License-Identifier: GPL-3.0-or-later
// Read-only preflight. Read just the first sector of each local image.
// Avoid disclosing software names in the aggregate report.
#include "image.h"
#include <cctype>
#include <filesystem>
#include <iostream>
#include <map>

int main(int argc, char** argv) try {
    namespace fs = std::filesystem;
    check(argc == 2, "usage: inspect DIRECTORY");
    uint64_t count = 0, total = 0, valid = 0;
    std::map<std::string, unsigned> rejected;
    Bytes header(512);
    for (const auto& entry : fs::directory_iterator(argv[1])) {
        auto ext = entry.path().extension().string();
        for (auto& c : ext) c = char(std::tolower(static_cast<unsigned char>(c)));
        if (ext != ".nds" || !entry.is_regular_file()) continue;
        ++count;
        try {
            std::ifstream in(entry.path(), std::ios::binary | std::ios::ate);
            auto size = in.tellg();
            check(size >= 0, "could not open image");
            total += uint64_t(size);
            in.seekg(0);
            check(bool(in.read(reinterpret_cast<char*>(header.data()), 512)), "short NTR header");
            Image::validate_header(header, size_t(size));
            ++valid;
        } catch (const std::runtime_error& e) {
            ++rejected[e.what()];
        }
    }
    check(count != 0, "no .nds files found");
    std::cout << valid << "/" << count << " header layouts accepted, "
              << total << " bytes in files. No programs executed.\n";
    for (const auto& [reason,n] : rejected) std::cout << n << " rejected for " << reason << "\n";
    return valid == count ? 0 : 1;
} catch (const std::exception& e) {
    std::cerr << "FAIL " << e.what() << "\n";
    return 1;
}
