# SPDX-License-Identifier: GPL-3.0-or-later
"""Compare both raw panels against the expected physical card size."""
from pathlib import Path
import subprocess
import sys
import tempfile


# Header exponent, top and bottom RGB555. Each panel encodes all eight
# size bits. In particular a pair from a fixed 32 MiB ID fails at 64 MiB.
EXPECTED = {
    0x07: (6, 0x00e0, 0x1c00),
    0x0f: (7, 0x01e0, 0x3c00),
    0x1f: (8, 0x03e0, 0x7c00),
    0x3f: (9, 0x13e0, 0x7c04),
    0x7f: (10, 0x33e0, 0x7c0c),
    0xff: (11, 0x73e0, 0x7c1c),
    0xfe: (12, 0x73c0, 0x781c),
}


def panel(rgb):
    return bytes(((rgb >> s) & 31) * 255 // 31 for s in (0, 5, 10)) * (256 * 192)


def main(simulator, rom, code):
    exponent, top, bottom = EXPECTED[int(code, 0)]
    card = Path(rom)
    with card.open("rb") as source:
        header = source.read(512)
    if len(header) != 512 or header[0x14] != exponent or card.stat().st_size >= (128 * 1024 << exponent):
        raise RuntimeError("expected a trimmed card of the selected capacity")
    with tempfile.NamedTemporaryFile(suffix=".ppm", dir=card.parent) as capture:
        run = subprocess.run([simulator, rom, "--frames", "2", "--stalls", "--trace",
                              "--capture", capture.name], timeout=150, text=True,
                             stdout=subprocess.PIPE, check=True)
        transfers = {"40001a8W5", "40001a4W5", "4100010R5"}
        if "unmapped " in run.stdout or not transfers.issubset(run.stdout.split()):
            raise RuntimeError("expected five card commands and replies\n" + run.stdout)
        if capture.read() != b"P6\n256 384\n255\n" + panel(top) + panel(bottom):
            raise RuntimeError(f"card ID {code} failed on the native panels\n" + run.stdout)
    print(f"PASS {code} size byte in four boot IDs and both ID replies, aligned and unaligned trimmed reads")


if __name__ == "__main__":
    main(*sys.argv[1:])
