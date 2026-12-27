# SPDX-License-Identifier: GPL-3.0-or-later
"""Require the guest's first-burst, rearm and completion checks on both LCDs."""
from pathlib import Path
import subprocess
import sys
import tempfile


def main(simulator, rom):
    with tempfile.TemporaryDirectory(prefix="gx-dma-", dir=Path(rom).parent) as tmp:
        folder = Path(tmp)
        (folder / "OWNER").write_text(
            "owner: fes-nds / GX DMA test\npurpose: raw LCD check\nwhen: after simulation\n")
        capture = folder / "panels.ppm"
        result = subprocess.run([simulator, rom, "--frames", "2", "--stalls", "--trace",
                                 "--capture", capture], stdout=subprocess.PIPE,
                                text=True, timeout=150, check=True)
        if "unmapped " in result.stdout:
            raise RuntimeError("unmapped access in GX DMA test")
        if capture.read_bytes() != b"P6\n256 384\n255\n" + bytes((0, 255, 0)) * (256 * 384):
            raise RuntimeError("geometry DMA burst or completion failed\n" + result.stdout)
    print("PASS GXFIFO 112-word DMA burst, two-word tail and completion IRQ")


if __name__ == "__main__":
    main(*sys.argv[1:])
