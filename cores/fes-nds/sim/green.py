# SPDX-License-Identifier: GPL-3.0-or-later
"""Run the self-checking guests that turn both panels green on success."""
from pathlib import Path
import re
import subprocess
import sys
import tempfile


def run(simulator, rom, *, frames=2, stalls=True, system=None):
    with tempfile.TemporaryDirectory(prefix="guest-", dir=Path(rom).parent) as tmp:
        folder = Path(tmp)
        (folder / "OWNER").write_text(
            "owner: fes-nds / guest test\npurpose: raw LCD check\nwhen: after simulation\n")
        capture = folder / "panels.ppm"
        command = [simulator, rom, "--frames", str(frames), "--trace", "--capture", capture]
        if stalls:
            command.append("--stalls")
        if system is not None:
            command.extend(["--system", system])
        result = subprocess.run(command, stdout=subprocess.PIPE, text=True, timeout=150, check=True)
        if "unmapped " in result.stdout:
            raise RuntimeError(f"unmapped access in {rom}")
        if capture.read_bytes() != b"P6\n256 384\n255\n" + bytes((0, 255, 0)) * (256 * 384):
            raise RuntimeError(f"{rom} failed\n" + result.stdout)
        return result.stdout


def main(simulator, dma, loopback, sync):
    run(simulator, dma)
    print("PASS GXFIFO 112-word DMA burst, two-word tail and completion IRQ")
    trace = run(simulator, loopback)
    # Eight pattern words, 68 poisoned buffer and guard words, then
    # exactly 32 words from each recorder. No further writes after stop.
    if re.findall(r" RAM writes=(\d+)", trace) != ["140", "0"]:
        raise RuntimeError("incorrect capture write count\n" + trace)
    if re.findall(r" nonzero audio=(\d+)", trace) != ["0", "0"]:
        raise RuntimeError("master volume did not mute speaker output\n" + trace)
    print("PASS simultaneous PCM16 and PCM8 mixer captures with muted speakers")
    run(simulator, sync, frames=3)
    print("PASS VCOUNT writes from both CPUs, skipped and repeated compare interrupts")


if __name__ == "__main__":
    main(*sys.argv[1:])
