# SPDX-License-Identifier: GPL-3.0-or-later
"""Run inside a Verilator lease after building the firmware-reset simulator."""
import argparse
import hashlib
from pathlib import Path
import struct
import subprocess
import sys
import tempfile


def test(bearssl, simulator, arm7):
    with tempfile.TemporaryDirectory() as directory:
        root = Path(directory)
        (root / "OWNER").write_text("owner: fes-nds test\npurpose: signed fixture\nwhen: after test\n")
        key = root / "key.pem"
        subprocess.run(["openssl", "genrsa", "-out", key, "1024"], check=True)
        modulus = subprocess.check_output(["openssl", "rsa", "-in", key, "-modulus", "-noout"])
        anchor = root / "modulus"
        anchor.write_bytes(bytes.fromhex(modulus.decode().strip().split("=")[1]))
        arm9 = root / "arm9.rom"
        subprocess.run([sys.executable, Path(__file__).with_name("build_auth9.py"),
                        "--bearssl", bearssl, "--modulus", anchor, "--output", arm9], check=True)

        flash = bytearray(131072)
        nand = bytearray(3072)
        header = bytearray(512)
        for index in range(2):
            start = 2048 + 512 * index
            struct.pack_into("<4I", header, 32 + 16 * index, start, 512, 0, 512)
            nand[start:start + 512] = bytes([index + 1]) * 512
        message = bytearray(96)
        message[16:36] = hashlib.sha1(flash[:40] + header[:256] + header[384:]).digest()
        signed = subprocess.check_output(["openssl", "rsautl", "-sign", "-inkey", key],
                                         input=message + hashlib.sha1(message).digest())
        header[256:384] = signed
        nand[512:1024] = header

        def run(expected):
            (root / "dsi_nand.bin").write_bytes(nand)
            (root / "dsi_firmware.bin").write_bytes(flash)
            result = subprocess.run([simulator, root, "--auth-pair", arm9, arm7])
            if result.returncode != expected:
                raise RuntimeError(f"simulator returned {result.returncode}, expected {expected}")

        run(0)
        nand[768] ^= 1
        run(4)
        nand[768] ^= 1
        flash[0] ^= 1
        run(4)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    for argument in ("bearssl", "simulator", "arm7"):
        parser.add_argument(argument, type=Path)
    args = parser.parse_args()
    test(args.bearssl.resolve(), args.simulator.resolve(), args.arm7.resolve())
