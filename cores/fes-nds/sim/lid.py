# SPDX-License-Identifier: GPL-3.0-or-later
"""Exercise a stopped display partway through a scan, including a restart."""
from pathlib import Path
import re
import subprocess
import sys
import tempfile


def main(simulator, rom):
    with tempfile.TemporaryDirectory(prefix="lid-test-", dir=Path(rom).parent) as tmp:
        folder = Path(tmp)
        (folder / "OWNER").write_text(
            "owner: fes-nds / lid test\npurpose: isolated guest checkpoint\nwhen: after boot checks\n")
        state = folder / "sleep.ndsstate"
        capture = folder / "panels.ppm"

        def run(rgb, *args):
            result = subprocess.run([simulator, rom, "--stalls", "--trace", "--capture",
                                     capture, *args], stdout=subprocess.PIPE,
                                    text=True, timeout=180, check=True)
            print(result.stdout, end="")
            if "unmapped " in result.stdout:
                raise RuntimeError("unmapped access in lid test")
            if capture.read_bytes() != b"P6\n256 384\n255\n" + bytes(rgb) * (256 * 384):
                raise RuntimeError(f"expected both panels to be {rgb}")
            return result.stdout

        # Allow one full blue scan after startup. Enter sleep on line 24 of
        # the next scan. The complete display must survive the missing rows.
        before = run((0, 0, 255), "--frames", "3", "--at", "3,1000", "--checkpoint", state)
        after = run((0, 255, 0), "--resume", state, "--frames", "3", "--at", "2,0")
        pattern = (r"^frame (\d+) (pc9=0x[0-9a-f]+ pc7=0x[0-9a-f]+) colors=\d+ "
                   r"audio=(\d+) waits=(\d+)( sleeping=1)?$")
        frames = re.findall(pattern, before + after, re.M)
        if [f[0] for f in frames] != list("123456"):
            raise RuntimeError("unexpected host frame sequence")
        if [f[0] for f in frames if f[4]] != ["3", "4"]:
            raise RuntimeError("sleep did not follow the guest command and lid opening")
        entry, held = frames[2:4]
        if (entry[1], entry[3]) != (held[1], held[3]) or held[2] != "0":
            raise RuntimeError("CPU, stalled memory or audio advanced during sleep")
        writes = re.findall(r" RAM writes=(\d+)", before + after)
        if (len(writes) != 6 or not int(writes[1]) or writes[3] != "0" or not int(writes[4])
                or not 0 < int(entry[2]) < int(frames[1][2]) or int(frames[5][2]) < 546):
            raise RuntimeError("missing heartbeat, partial scan or resumed audio")
    print("PASS dual-CPU lid sleep, held display, checkpoint, IF22 wake and resumed timers")


if __name__ == "__main__":
    main(*sys.argv[1:])
