# SPDX-License-Identifier: GPL-3.0-or-later
"""Match every LCD pixel to the four facets and the magnifier's source."""
import re
import subprocess
import sys
import tempfile
from functools import lru_cache

NIGHT = (2, 3, 7)
PAPER = (
    ((31, 25, 16), (31, 14, 6), (29, 6, 9), (18, 3, 10)),
    ((19, 31, 30), (5, 27, 24), (3, 17, 24), (6, 10, 19)),
    ((31, 28, 19), (31, 22, 6), (31, 13, 3), (25, 8, 3)),
    ((30, 25, 31), (24, 15, 31), (17, 9, 29), (12, 6, 22)),
)
TIP, RIGHT, TAIL, LEFT, HUB = (32, 9), (60, 28), (32, 54), (4, 28), (32, 22)
FACES = ((LEFT, TIP, HUB), (HUB, TIP, RIGHT), (TAIL, LEFT, HUB), (RIGHT, TAIL, HUB))


@lru_cache(None)
def hit(x, y):
    # Clip each facet at the pixel center. For an interior point,
    # measure the nearest edge along its minor axis in 32nds of a pixel.
    for face, vertices in enumerate(FACES):
        width = 32
        for (u, v), (s, t) in zip(vertices, vertices[1:] + vertices[:1]):
            dx, dy = s-u, t-v
            twice = dx*(2*y+1-2*v) - dy*(2*x+1-2*u)
            if twice < 0 or (twice == 0 and (dy > 0 or (dy == 0 and dx < 0))):
                break
            width = min(width, 16 + 16*twice//max(abs(dx), abs(dy)))
        else:
            return face, width
    return None


def pixel(x, y):
    kite, u = divmod(x, 64)
    band, v = divmod(y, 64)
    center = hit(u, v)
    if not center:
        return NIGHT
    face, width = center
    color = PAPER[kite][face]
    neighbors = ((u-1, v), (u+1, v), (u, v-1), (u, v+1))
    if not band or all(hit(*p) for p in neighbors):
        return color
    if band == 2:
        color, width = (31, 31, 31), 16
    return tuple(((2*a+1)*width + (2*b+1)*(32-width))//64 for a, b in zip(color, NIGHT))


def pixels(raw):
    header = b"P6\n256 384\n255\n"
    if not raw.startswith(header) or len(raw) != len(header) + 256*384*3:
        raise RuntimeError("expected both native panels")
    for y in range(384):
        for x in range(256):
            # Sub BG2 magnifies the second kite in the smoothed strip.
            rgb = pixel(x, y) if y < 192 else pixel(64+x//4, 72+(y-192)//4)
            i = len(header) + 3*(y*256+x)
            if raw[i:i+3] != bytes(c*255//31 for c in rgb):
                raise RuntimeError(f"Kites mismatch at ({x},{y}), expected {rgb}")


def main(simulator, rom):
    with tempfile.NamedTemporaryFile(suffix=".ppm") as capture:
        run = subprocess.run([simulator, rom, "--frames", "7", "--trace", "--stalls",
                              "--capture", capture.name],
                             stdout=subprocess.PIPE, text=True, timeout=210, check=True)
        if "unmapped " in run.stdout:
            raise RuntimeError("unmapped access during Kites")
        pattern = r"^GX frame (\d+) front max=(\d+) rejected=(\d+) late=(\d+)$"
        actual = [tuple(map(int, row)) for row in re.findall(pattern, run.stdout, re.M)]
        if actual != [(f, 16, 0, 0) for f in range(1, 8)]:
            raise RuntimeError(f"unexpected geometry counts {actual}")
        pixels(capture.read())
    print("PASS Kites, four GX captures, AA and marked silhouettes, sub BG2 magnifier")


if __name__ == "__main__":
    main(*sys.argv[1:])
