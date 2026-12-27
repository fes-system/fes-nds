# SPDX-License-Identifier: GPL-3.0-or-later
"""Check per-frame geometry events with a full list followed by an empty one."""
import re
import subprocess
import sys


def main(simulator, rom):
    # Frame, largest front list, rejected visible triangles, late rows.
    # VBlank builds rows zero and one ahead of display. The wedge
    # fits on row zero with two DRAWs per triangle. Row one needs
    # three, so it and all remaining rows run late. Overflow stays
    # latched into frame two, but there are no new rejections.
    expected = [(1, 512, 4, 1), (2, 512, 0, 190), (3, 0, 0, 0)]
    result = subprocess.run([simulator, rom, "--frames", "3", "--trace", "--stalls"],
                            stdout=subprocess.PIPE, text=True, timeout=150, check=True)
    pattern = r"^GX frame (\d+) front max=(\d+) rejected=(\d+) late=(\d+)$"
    actual = [tuple(map(int, row)) for row in re.findall(pattern, result.stdout, re.M)]
    if actual != expected:
        raise RuntimeError(f"GX overload counters {actual}, expected {expected}")
    print("PASS GX overload, four rejected triangles, 191 late rows, flag clears and empty swap")


if __name__ == "__main__":
    main(*sys.argv[1:])
