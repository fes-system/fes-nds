# SPDX-License-Identifier: GPL-3.0-or-later
"""Optional BIOS call and VBlank callback checks on both processors."""
import os
import sys

from green import run


def main(simulator, rom):
    system = os.environ.get("NDS_SYSTEM_DIR")
    if not system:
        raise SystemExit("Set NDS_SYSTEM_DIR to the directory containing the three DS system files.")
    # Two waits, then one complete visible scan of the result.
    for stalls in (False, True):
        run(simulator, rom, frames=3, stalls=stalls, system=system)
    print("PASS ARM and Thumb BIOS calls, ARM9 and ARM7 VBlank callbacks with and without stalls")


if __name__ == "__main__":
    main(*sys.argv[1:])
