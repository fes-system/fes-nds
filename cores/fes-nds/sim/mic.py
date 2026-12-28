# SPDX-License-Identifier: GPL-3.0-or-later
"""Trigger ARM7 microphone conversions with A while blowing and B on release."""
from pathlib import Path
import subprocess
import sys
import tempfile


def main(simulator, rom):
    with tempfile.NamedTemporaryFile(suffix=".ppm", dir=Path(rom).parent) as capture:
        run = subprocess.run([simulator, rom, "--stalls", "--trace", "--frames", "4",
                              "--at", "1,2000", "--at", "2,2001", "--at", "3,2",
                              "--capture", capture.name], timeout=180, check=True,
                             stdout=subprocess.PIPE, text=True)
        if "unmapped " in run.stdout or capture.read() != (
                b"P6\n256 384\n255\n" + bytes((0, 255, 0)) * (256 * 384)):
            raise RuntimeError("ARM7 microphone check failed\n" + run.stdout)
    print("PASS microphone ADC noise while held and immediate silence on release")


if __name__ == "__main__":
    main(*sys.argv[1:])
