# SPDX-License-Identifier: GPL-3.0-or-later
"""Resume Beacon and Cube across processes and check private state handling."""
from pathlib import Path
import re
import subprocess
import sys
import tempfile


def main(simulator, beacon):
    rom = Path(beacon)

    def run(*args, expected_error=None, image=rom):
        result = subprocess.run([simulator, image, *args], stdout=subprocess.PIPE,
                                stderr=subprocess.STDOUT, text=True, timeout=100)
        if expected_error is None:
            print(result.stdout, end="")
            result.check_returncode()
        elif result.returncode != 1 or expected_error not in result.stdout:
            raise RuntimeError(f"expected {expected_error}, got {result.stdout}")
        return result.stdout

    with tempfile.TemporaryDirectory(prefix="replay-", dir=rom.parent) as tmp:
        folder = Path(tmp)
        (folder / "OWNER").write_text(
            "owner: fes-nds / sim/replay.py\npurpose: isolated checkpoint regression\n"
            "when: after the simulator processes exit\n")
        state = folder / "frame2.ndsstate"
        capture = folder / "frame3.ppm"
        run("--frames", "2", "--at", "2,0,64,64", "--stalls", "--checkpoint", state)
        if state.stat().st_mode & 0o077:
            raise RuntimeError("guest state must be private")
        original = state.read_bytes()
        trace = run("--resume", state, "--frames", "1", "--capture", capture, "--trace")
        if (not re.search(r"^frame 3 .* waits=[1-9]", trace, re.M)
                or not re.search(r"nonzero audio=[1-9]", trace)):
            raise RuntimeError("frame count, injected waits or sound did not survive resume")
        if capture.read_bytes() != (rom.parent / "beacon.ppm").read_bytes():
            raise RuntimeError("checkpoint did not reproduce Beacon's third frame")
        if state.read_bytes() != original:
            raise RuntimeError("resume changed the checkpoint")
        run("--resume", state, "--save-size", "512", expected_error="original --save-size")
        run("--resume", state, image=rom.with_name("cube.nds"), expected_error="ROM or system files")
        run("--resume", state, "--capture", state, expected_error="aliases checkpoint")
        run("--checkpoint", rom, expected_error="overwrite ROM")
        save = folder / "newer.sav"
        current = bytes(65536)
        save.write_bytes(current)
        run("--resume", state, "--save", save, expected_error="roll back")
        if save.read_bytes() != current:
            raise RuntimeError("a failed resume changed a newer save")
        damaged = bytearray(original)
        damaged[len(damaged)//2] ^= 1
        state.write_bytes(damaged)
        run("--resume", state, expected_error="damaged checkpoint")
        state.write_bytes(original[:100])
        run("--resume", state, expected_error="short checkpoint")

        # Frame two ends with both banks in use and
        # only the first two rows of the second projection rasterized.
        cube = rom.with_name("cube.nds")
        state = folder / "cube.ndsstate"
        run("--frames", "2", "--stalls", "--checkpoint", state, image=cube)
        run("--resume", state, "--frames", "1", "--capture", capture, image=cube)
        if capture.read_bytes() != (rom.parent / "cube.ppm").read_bytes():
            raise RuntimeError("checkpoint did not reproduce Cube's third frame")
    print("PASS Beacon and Cube replay, state identity, integrity and save protection")


if __name__ == "__main__":
    main(*sys.argv[1:])
