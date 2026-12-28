# SPDX-License-Identifier: GPL-3.0-or-later
"""Boot the save diagnostic twice, sharing only the CLI's EEPROM file."""
from pathlib import Path
import subprocess
import sys
import tempfile


def boot(simulator, rom, save, name, rgb, *args):
    capture = save.with_name(name + ".ppm")
    command = [simulator, rom, "--frames", "2", "--stalls", "--trace", "--save", save,
               "--capture", capture, *args]
    print(f"Save diagnostic {name}", flush=True)
    run = subprocess.run(command, stdout=subprocess.PIPE, text=True, timeout=90)
    print(run.stdout, end="")
    run.check_returncode()
    capacity = save.stat().st_size
    chip = "flash" if capacity >= 262144 else "EEPROM"
    if f"backup chip={chip} bytes={capacity} storage=file" not in run.stdout.splitlines():
        raise RuntimeError(f"{name} reported the wrong backup device")
    if "unmapped " in run.stdout:
        raise RuntimeError(f"{name} accessed an unmapped address")
    # Both raw panels are stable by the second frame. Red signals a guest error.
    pixels = capture.read_bytes()
    if pixels != b"P6\n256 384\n255\n" + rgb * (256 * 384):
        raise RuntimeError(f"{name} returned unexpected panel pixels, final RGB {pixels[-3:].hex()}")


def main(simulator, rom):
    with tempfile.TemporaryDirectory(prefix="save-test-", dir=Path(rom).parent) as tmp:
        folder = Path(tmp)
        (folder / "OWNER").write_text(
            "owner: fes-nds / sim/save.py\npurpose: isolated save regression\n"
            "when: after the two simulator processes exit\n")
        save = folder / "roundtrip.sav"
        boot(simulator, rom, save, "write", bytes((0, 255, 0)), "--save-size", "65536")
        expected = bytearray([255]) * 65536
        expected[0x7f80:0x8080] = bytes((0x53 + 37*i) & 255 for i in range(256))
        if save.read_bytes() != expected:
            raise RuntimeError("incorrect EEPROM contents after page writes")
        original = save.stat()
        boot(simulator, rom, save, "restore", bytes((0, 0, 255)))
        current = save.stat()
        if (save.read_bytes() != expected or current.st_ino != original.st_ino
                or current.st_mtime_ns != original.st_mtime_ns):
            raise RuntimeError("read-only boot changed the persisted EEPROM")
        # A failed optional export must still preserve a successful guest save.
        another = folder / "progress.sav"
        result = subprocess.run([simulator, rom, "--frames", "2", "--save", another,
                                 "--checkpoint", folder / "absent" / "state.ndsstate"],
                                stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                                text=True, timeout=90)
        if (result.returncode != 1 or "could not create temporary file" not in result.stdout
                or another.read_bytes() != expected):
            raise RuntimeError(f"checkpoint error lost guest progress: {result.stdout}")
    print("PASS dual-CPU EEPROM programming, WIP polling, readback and second-boot restore")


if __name__ == "__main__":
    main(*sys.argv[1:])
