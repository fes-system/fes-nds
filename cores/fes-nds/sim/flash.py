# SPDX-License-Identifier: GPL-3.0-or-later
"""Boot the original flash guest on erased, programmed and damaged media."""
from pathlib import Path
import sys
import tempfile

from save import boot


def main(simulator, rom):
    with tempfile.TemporaryDirectory(prefix="flash-test-", dir=Path(rom).parent) as tmp:
        folder = Path(tmp)
        (folder / "OWNER").write_text(
            "owner: fes-nds / flash test\npurpose: isolated guest backup\nwhen: after boot checks\n")
        save = folder / "test.sav"
        expected = bytearray([255]) * (512 * 1024)
        expected[-256:] = bytes((0x53 + 37*i) & 255 for i in range(256))
        boot(simulator, rom, save, "flash-write", bytes((0, 255, 0)), "--save-size", str(len(expected)))
        if save.read_bytes() != expected:
            raise RuntimeError("expected only the final flash page to have changed")
        for label, colour in (("flash-reload", (0, 0, 255)), ("flash-damaged", (255, 0, 0))):
            if label == "flash-damaged":
                expected[-1] ^= 1
                save.write_bytes(expected)
            before = save.stat()
            boot(simulator, rom, save, label, bytes(colour))
            now = save.stat()
            if (save.read_bytes() != expected or before.st_ino != now.st_ino
                    or before.st_mtime_ns != now.st_mtime_ns):
                raise RuntimeError(f"{label} changed the nonblank flash")
    print("PASS dual-CPU flash identification, wake, final page, restore and damaged data")


if __name__ == "__main__":
    main(*sys.argv[1:])
