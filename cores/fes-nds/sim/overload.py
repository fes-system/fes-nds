# SPDX-License-Identifier: GPL-3.0-or-later
"""Check per-frame geometry events with a full list followed by an empty one."""
import re
import subprocess
import sys


def main(simulator, rom):
    # Frame, largest front list, rejected visible triangles, late rows.
    # Even the narrowest row needs 2048 SETUPs in 1848 raster cycles.
    # VBlank builds rows zero and one ahead of display. Overflow stays
    # latched into frame two, but there are no new rejections.
    expected = [(1, 2048, 4, 2), (2, 2048, 0, 190), (3, 0, 0, 0)]
    result = subprocess.run([simulator, rom, "--frames", "3", "--trace", "--stalls"],
                            stdout=subprocess.PIPE, text=True, timeout=150, check=True)
    pattern = r"^GX frame (\d+) front max=(\d+) rejected=(\d+) late=(\d+)$"
    actual = [tuple(map(int, row)) for row in re.findall(pattern, result.stdout, re.M)]
    if actual != expected:
        raise RuntimeError(f"GX overload counters {actual}, expected {expected}")
    print("PASS GX overload, four rejected triangles, 192 late rows, flag clears and empty swap")


if __name__ == "__main__":
    main(*sys.argv[1:])
