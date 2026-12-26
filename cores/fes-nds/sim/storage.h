// SPDX-License-Identifier: GPL-3.0-or-later
#pragma once
#include "image.h"
#include <filesystem>
#include <unistd.h>

// Preserve the previous file on short writes and interrupted runs. Keep
// temporary files beside the target so replacement stays on one volume.
inline void commit_save(const std::string& path, const Bytes& data) {
    std::string temp = path + ".tmp.XXXXXX";
    int fd = mkstemp(temp.data());
    check(fd >= 0, "could not create temporary file next to " + path);
    size_t i = 0;
    while (i < data.size()) {
        auto n = write(fd, data.data()+i, data.size()-i);
        if (n <= 0) break;
        i += n;
    }
    bool ok = i == data.size() && fsync(fd) == 0;
    if (close(fd) != 0 || !ok || std::rename(temp.c_str(), path.c_str()) != 0) {
        std::remove(temp.c_str());
        throw std::runtime_error("could not commit file");
    }
}

inline void check_paths(const std::string& path, const std::string& backup,
                        const std::string& rom, const std::string& system,
                        const std::string& checkpoint = "", const std::string& resume = "") {
    namespace fs = std::filesystem;
    auto same = [](const std::string& a, const std::string& b) {
        if (a.empty() || b.empty()) return false;
        return fs::weakly_canonical(fs::absolute(a)) == fs::weakly_canonical(fs::absolute(b)) ||
               (fs::exists(a) && fs::exists(b) && fs::equivalent(a, b));
    };
    check(!same(path, backup), "capture and save paths must be different");
    for (const auto& dest : {path, backup}) {
        check(!same(dest, checkpoint) && !same(dest, resume), "output aliases checkpoint");
    }
    for (const auto& dest : {path, backup, checkpoint}) {
        if (dest.empty()) continue;
        check(!same(dest, rom), "output would overwrite ROM");
        if (!system.empty()) for (std::string name : {"bios7.bin", "bios9.bin", "firmware.bin"})
            check(!same(dest, system + "/" + name), "output would overwrite system file");
        check(!fs::is_symlink(dest) && (!fs::exists(dest) || fs::is_regular_file(dest)),
              "output must be a regular file");
    }
}
