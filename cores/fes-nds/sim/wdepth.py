# SPDX-License-Identifier: GPL-3.0-or-later
"""Check an ARM9 display-capture mosaic and its guest readback result."""
import re
import subprocess
import sys
import tempfile


def pixels(image):
    header = b"P6\n256 384\n255\n"
    if not image.startswith(header) or len(image) != len(header) + 256*384*3:
        raise RuntimeError("expected two complete native DS panels")
    red, green = b"\xff\0\0", b"\0\xff\0"
    # The crossing lies at 2/3 of a 128-pixel viewport, between the
    # centers of columns 84 and 85. Both draw orders must agree.
    z = (red*85 + green*43)*2
    w = (green*85 + red*43)*2
    for y in range(384):
        at = len(header) + y*256*3
        row = image[at:at+256*3]
        if y >= 192:
            if row != green*256:
                raise RuntimeError("ARM9 capture readback failed")
        else:
            expected = w if 64 <= y < 128 else z
            if row != expected:
                x = next(i//3 for i, (a, b) in enumerate(zip(row, expected)) if a != b)
                raise RuntimeError(f"Z/W/Z mismatch at ({x},{y})")


def main(simulator, rom):
    with tempfile.NamedTemporaryFile(suffix=".ppm") as capture:
        run = subprocess.run([simulator, rom, "--frames", "6", "--trace", "--stalls",
                              "--capture", capture.name],
                             stdout=subprocess.PIPE, text=True, timeout=180, check=True)
        if "unmapped " in run.stdout:
            raise RuntimeError("unmapped access during depth test")
        pattern = r"^GX frame (\d+) front max=(\d+) rejected=(\d+) late=(\d+)$"
        actual = [tuple(map(int, row)) for row in re.findall(pattern, run.stdout, re.M)]
        expected = [(f, 8 if f <= 4 else 0, 0, 0) for f in range(1, 7)]
        if actual != expected:
            raise RuntimeError(f"GX depth counters {actual}, expected {expected}")
        pixels(capture.read())
    print("PASS ARM9 Z/W/Z crossover, reversed draws, four LCDC readbacks and empty swap")


if __name__ == "__main__":
    main(*sys.argv[1:])
