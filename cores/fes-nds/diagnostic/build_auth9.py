# SPDX-License-Identifier: GPL-3.0-or-later
"""Build a fail-closed ARM9 descriptor verifier with an independently supplied modulus."""
import argparse
from pathlib import Path
import subprocess
import tempfile

def build(bearssl, modulus, output, cross):
    key = modulus.read_bytes()
    if len(key) != 128 or not key[0] & 128 or not key[-1] & 1:
        raise ValueError("expected a 1024-bit RSA modulus in big-endian order (exponent 65537)")
    src = Path(__file__).resolve().parent
    with tempfile.TemporaryDirectory(dir=output.parent) as tmp:
        tmp = Path(tmp)
        (tmp/"OWNER").write_text("owner: fes-nds boot ROM builder\npurpose: ARM objects\nwhen: after link\n")
        (tmp/"anchor.S").write_text('.section .rodata.anchor,"a"\n.global stage2_modulus\nstage2_modulus:\n.byte ' +
                                    ','.join(map(str,key))+'\n')
        lib = bearssl/"src"
        files = [src/"auth9.S", src/"verify_descriptor.c", tmp/"anchor.S",
                 lib/"rsa/rsa_i15_pub.c", lib/"hash/sha1.c", lib/"codec/ccopy.c",
                 lib/"codec/dec32be.c", lib/"codec/enc32be.c", *sorted((lib/"int").glob('i15_*.c'))]
        objects = []
        flags = ['-mcpu=arm946e-s','-marm','-Os','-ffunction-sections','-fdata-sections','-ffreestanding']
        for f in files:
            obj = tmp/(f.stem+'.o')
            subprocess.run([cross+'gcc',*flags,'-I',bearssl/'inc','-I',lib,'-c',f,'-o',obj],check=True)
            objects.append(obj)
        elf = tmp/'auth9.elf'
        subprocess.run([cross+'gcc',*flags,'-nostartfiles','-nostdlib','-Wl,--gc-sections',
                        '-T',src/'auth9.ld',*objects,'-lc','-lgcc','-o',elf],check=True)
        rom = tmp/'auth9.rom'
        subprocess.run([cross+'objcopy','-O','binary',elf,rom],check=True)
        data = rom.read_bytes()
        if not 32 <= len(data) <= 65536:
            raise ValueError('ARM9 verifier exceeds ROM')
        rom.write_bytes(data.ljust(65536, bytes(1)))
        rom.replace(output)

if __name__ == '__main__':
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument('--bearssl', required=True, type=Path, help='BearSSL 0.6 source directory')
    p.add_argument('--modulus', required=True, type=Path, help='trusted raw 128-byte public modulus')
    p.add_argument('--output', required=True, type=Path)
    p.add_argument('--cross', default='arm-none-eabi-')
    a = p.parse_args()
    build(a.bearssl, a.modulus, a.output, a.cross)
