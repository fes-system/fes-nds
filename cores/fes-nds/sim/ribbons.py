# SPDX-License-Identifier: GPL-3.0-or-later
"""Check both raw LCDs against closed-form scanline positions."""
from pathlib import Path
import subprocess
import sys
import tempfile


def texel(u, v):
    stripe, t = divmod(u % 128, 32)
    shade = (v // 8) % 8
    if t < 2:
        rgb = 30, 25 + stripe, 19
    elif t < 16:
        rgb = 31 - t, 7 + shade, 11 + t
    else:
        rgb = 31 - t, t - shade, 46 - t
    return bytes(c * 255 // 31 for c in rgb)


def expected(panel, x, y):
    if panel == 0:
        # Sum of the first n odd-spaced PB values. Every 64 steps sum to zero.
        n = y % 64
        u = (16 * x + n * (64 - n)) // 32
        return texel(u, y)
    # A new X origin replaces all preceding B steps, including the last one.
    u = (16384 + 5 * (y - 96)**2 - 128 * x) // 256
    return texel(u, -3 * y // 4)


def check(data):
    header = b"P6\n256 384\n255\n"
    if not data.startswith(header) or len(data) != len(header) + 2 * 256 * 192 * 3:
        raise RuntimeError("expected two complete native DS panels")
    for panel in range(2):
        for y in range(192):
            offset = len(header) + (panel * 192 + y) * 768
            for x in range(256):
                got = data[offset + 3*x:offset + 3*x + 3]
                want = expected(panel, x, y)
                if got != want:
                    raise RuntimeError(f"LCD {panel} ({x},{y}) got {got.hex()}, expected {want.hex()}")


def main(simulator, rom):
    with tempfile.NamedTemporaryFile(suffix=".ppm", dir=Path(rom).parent) as capture:
        run = subprocess.run([simulator, rom, "--frames", "4", "--stalls", "--trace",
                              "--capture", capture.name], timeout=180, text=True,
                             stdout=subprocess.PIPE, check=True)
        if "unmapped " in run.stdout:
            raise RuntimeError("unmapped access during affine test")
        # One initial register write plus 192 DMA writes per frame.
        lines = [line.split() for line in run.stdout.splitlines() if line.startswith("ARM9 ")]
        if len(lines) != 4 or any("4000020W193" not in row or "4001028W193" not in row
                                  for row in lines[1:]):
            raise RuntimeError("expected both HBlank channels to repeat for 192 lines")
        check(capture.read())
    print("PASS ARM9 HBlank DMA, signed affine steps and replacements on 98,304 pixels")


if __name__ == "__main__":
    main(*sys.argv[1:])
