# SPDX-License-Identifier: GPL-3.0-or-later
"""Check Regatta from the boat silhouettes and the two expected flag counts."""
from pathlib import Path
import subprocess
import sys
import tempfile


# A finished boat fits between centers 32 pixels apart. No tile or OAM
# decoding in this reference. The pennants are checked separately.
BOAT = """
..............9999..............
...............11...............
...............11...............
...............11...............
...............11...............
...............11...............
...............11...............
...............11...............
.............5.11...............
............45.11.4.............
...........BBB.11.54............
..........BBBB.11.554...........
.........BBBBB.11.5554..........
........444445.11.55554.........
.......4444445.11.555554........
......44444445.11.BBBBBB4.......
.....444444445.11.BBBBBBB4......
....4444444445.11.555555554.....
...BBBBBBBBBBB.11.5555555554....
..BBBBBBBBBBBB.11.44444444444...
...............11...............
..1111111111111111111111111111..
...33333333333333333333333333...
....222222222222222222222222....
.....2224222422242224222422.....
......22222222222222222222......
.......111111111111111111.......
...6666666666666666666666666....
.777777777.............7777777..
................................
........66666666666.............
................................
""".split()
PAINT = (None, (2,4,9), (13,6,9), (29,13,8), (31,29,21), (21,23,26),
         (2,9,15), (18,29,30), (31,8,4), (31,22,3), (31,31,26))
STRIPE = ((30,8,8), (5,22,19), (31,19,3), (17,11,26))
SKY = ((10,8,21), (15,10,23), (22,12,23), (28,15,21), (31,19,17), (31,24,16))


def sunset(x, y):
    if y >= 24 + abs((x+19) % 64 - 32) // 4:
        return 6, 7, 14
    if y >= 18 + abs((x+28) % 128 - 64) // 6:
        return 9, 10, 18
    if (x-188)**2 + (y-16)**2 <= 81:
        return 31, 30, 23
    if y in (7, 9, 17) and (x+7*y) % 128 < 30:
        return 30, 21, 24
    return SKY[y//5]


def color(panel, x, y):
    if y < 32:
        return sunset(x, y)
    lane, v = divmod(y-32, 40)
    col, u = divmod(x-16, 32)
    if 0 <= col < 7 and v < 32:
        paint = BOAT[v][u]
        if paint == 'B':
            return STRIPE[(lane+col) % 4]
        if paint != '.':
            return PAINT[int(paint)]
        # 21 full fields per lane before the flags. Previous lanes each
        # cost 56 cycles in skipped entries. B has 186,130,74,18 left.
        if col < (7 if panel == 0 else 3-lane):
            k = 14-u  # A is held. Pennants point left.
            h = v-1-((lane+col+k//4) % 2)
            if 0 <= h < 6 and 0 <= k < (12,11,10,10,11,12)[h]:
                return PAINT[10 if k in (2,3) else 9 if h < 3 else 8]
    ripple = (x+5*v) % 32
    if v % 8 == 2 and ripple < 10:
        return 18, 26-2*lane, 27-lane
    if v % 4 == 3 and ripple < 19:
        return 6, 20-2*lane, 24-2*lane
    if v % 8 in (0, 1, 5):
        return 2, 15-2*lane, 21-2*lane
    return 2, 17-2*lane, 22-2*lane


def check(data):
    header = b"P6\n256 384\n255\n"
    if not data.startswith(header) or len(data) != len(header) + 2*256*192*3:
        raise RuntimeError("expected two complete native DS panels")
    for pos in range(2*256*192):
        row, x = divmod(pos, 256)
        panel, y = divmod(row, 192)
        offset = len(header) + 3*pos
        got = data[offset:offset+3]
        want = bytes(c*255//31 for c in color(panel, x, y))
        if got != want:
            raise RuntimeError(f"LCD {panel} ({x},{y}) got {got.hex()}, expected {want.hex()}")


def main(simulator, rom):
    with tempfile.NamedTemporaryFile(suffix=".ppm", dir=Path(rom).parent) as capture:
        run = subprocess.run([simulator, rom, "--frames", "3", "--at", "2,1",
                              "--stalls", "--trace", "--capture", capture.name],
                             timeout=180, text=True, stdout=subprocess.PIPE, check=True)
        if "unmapped " in run.stdout:
            raise RuntimeError("unmapped access during Regatta")
        check(capture.read())
    print("PASS Regatta, 28 upper and 6 lower pennants on 98,304 native pixels")


if __name__ == "__main__":
    main(*sys.argv[1:])
