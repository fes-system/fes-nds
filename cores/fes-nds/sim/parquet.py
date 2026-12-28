# SPDX-License-Identifier: GPL-3.0-or-later
"""Verify Parquet on Vnds_machine or an unscaled RGB24 capture of FV56."""
import argparse
import hashlib
from pathlib import Path
import re


def pixel(panel, x, y):
    """RGB555 from the cell and the side of its diagonal at pixel center."""
    column, u = divmod(x, 8)
    row, v = divmod(y, 6)
    alternate = (column + row) % 2
    if panel:
        if alternate:
            u = 7 - u
        # A pixel center never lies exactly on the diagonal of an 8x6 tile.
        light = 3*(2*u + 1) + 4*(2*v + 1) < 48
    else:
        light = alternate  # Both quads in a strip share a color.
    blue = ((2, 14), (18, 30))[panel][light]
    return column//2 + 16*light, 31-row, blue + column%2


def rgb24(color, fv56):
    if not fv56:
        return bytes(c*255//31 for c in color)
    # nds_display expands only green to six bits. The raw capture
    # service then replicates the high bits of each RGB565 component.
    r, g, b = color
    g = (g << 1) | (g >> 4)
    return bytes(((r << 3) | (r >> 2), (g << 2) | (g >> 4), (b << 3) | (b >> 2)))


def check_pixels(data, fv56):
    width, height = (512, 192) if fv56 else (256, 384)
    header = f"P6\n{width} {height}\n255\n".encode()
    size = 3*width*height
    if len(data) == size + len(header) and data.startswith(header):
        data = data[len(header):]
    elif not fv56 or len(data) != size:
        raise RuntimeError(f"expected a complete {width}x{height} RGB24 frame")
    for panel in range(2):
        for y in range(192):
            for x in range(256):
                pos = y*512 + panel*256 + x if fv56 else (panel*192+y)*256 + x
                got = data[3*pos:3*pos+3]
                want = rgb24(pixel(panel, x, y), fv56)
                if got != want:
                    raise RuntimeError(f"LCD {panel} ({x},{y}) got {got.hex()}, expected {want.hex()}")
    if fv56:
        print("PASS Parquet, 98304 raw FV56 pixels, RGB24 SHA256", hashlib.sha256(data).hexdigest())


def check_native(data, trace):
    if "unmapped " in trace or "undefined instruction" in trace:
        raise RuntimeError("unexpected guest access or instruction during Parquet")
    pattern = r"^GX frame (\d+) front max=(\d+) rejected=(\d+) late=(\d+)$"
    counts = [tuple(map(int, row)) for row in re.findall(pattern, trace, re.M)]
    # Each frame includes VBlank. Swap at the first two VBlanks, check
    # the second scan during frame three, then both panels are stable.
    if counts != [(i, 2048 if i == 1 else 4096, 0, 0) for i in range(1, 5)]:
        raise RuntimeError(f"unexpected Parquet geometry counts {counts}")
    check_pixels(data, False)
    print("PASS Parquet, 2048 triangles then 2048 quads, 98304 native pixels, no rejected faces or late rows")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--native", type=Path, help="stacked Vnds_machine --frames 4 --capture PPM")
    parser.add_argument("--trace", type=Path, help="matching Vnds_machine --trace log")
    parser.add_argument("--fv56", type=Path, help="side-by-side 512x192 RGB24 bytes or PPM")
    args = parser.parse_args()
    if args.fv56 and not (args.native or args.trace):
        check_pixels(args.fv56.read_bytes(), True)
    elif args.native and args.trace and not args.fv56:
        check_native(args.native.read_bytes(), args.trace.read_text())
    else:
        parser.error("use --native PPM --trace LOG or --fv56 RGB24")


if __name__ == "__main__":
    main()
