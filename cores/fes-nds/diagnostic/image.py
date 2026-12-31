# SPDX-License-Identifier: GPL-3.0-or-later
"""Build a direct-entry test image from two original, linked programs."""
from pathlib import Path
import struct
import sys


def image(arm9, arm7):
    at7 = (0x4000 + len(arm9) + 511) & -512
    data = bytearray(at7 + len(arm7))
    data[:16] = b'FES DEMO    FESD'
    struct.pack_into('<4I', data, 0x20, 0x4000, 0x02000000, 0x02000000, len(arm9))
    struct.pack_into('<4I', data, 0x30, at7, 0x03800000, 0x03800000, len(arm7))
    struct.pack_into('<2I', data, 0x80, len(data), 0x4000)
    data[0x4000:0x4000+len(arm9)] = arm9
    data[at7:] = arm7
    return data


if __name__ == '__main__':
    a9, a7, out = map(Path, sys.argv[1:4])
    data = image(a9.read_bytes(), a7.read_bytes())
    if sys.argv[4:] == ["--dsi-memory"]:
        data[0x12] = 3
    elif sys.argv[4:] == ["--dsi-handoff"]:
        data[0x12] = 2
        data[0x1c] = 1
        data[0x180] = 0x81
        struct.pack_into('<I', data, 0x1a0, 0x00900080)
        for field, dest, marker in ((0x1c0,0x02c20000,0x3954574c), (0x1d0,0x03080000,0x3754574c)):
            struct.pack_into('<4I', data, field, len(data), 0, dest, 4)
            data.extend(struct.pack('<I', marker))
    elif sys.argv[4:]:
        raise SystemExit("unknown image option")
    out.write_bytes(data)
