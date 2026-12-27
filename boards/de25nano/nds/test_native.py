# SPDX-License-Identifier: GPL-3.0-or-later
"""Run the FES host drivers against the DS board simulation, without devices."""
from pathlib import Path
import subprocess
import sys
import tempfile
import component as c


def proof(fes, core, output):
    board = c.HERE
    runtime = fes / "sources/libmister-runtime"
    stage, obj = output / "rtl", output / "obj"
    marker = "owner: fes-nds / DE25 driver test\npurpose: synthetic DS simulation\nwhen: after simulation\n"
    for folder in (output, stage, obj):
        folder.mkdir()
        (folder / "OWNER").write_text(marker)

    def run(*args, cwd=output, timeout=30):
        subprocess.run(args, cwd=cwd, check=True, timeout=timeout)

    run("make", "-s", f"FES_ROOT={fes}", "check-bootstrap", cwd=core)
    c.stage_component(fes, core, stage)
    for cpu in (9, 7):
        run("arm-none-eabi-as", "--defsym", f"ARM{cpu}=1", "-o", f"keys{cpu}.o", board / "sim/keys.S")
        run("arm-none-eabi-objcopy", "-O", "binary", "-j", ".text", f"keys{cpu}.o", f"keys{cpu}.bin")
    run(sys.executable, "-B", core / "diagnostic/image.py", "keys9.bin", "keys7.bin", "keys.nds")
    includes = " ".join("-I" + str(p) for p in (runtime / "src", runtime / "include",
                      runtime / "tests/support", core / "sim"))
    sources = [runtime / "src/native" / (f + ".cpp") for f in ("fes_gp", "artifacts", "diagnostic", "menu_display")]
    rtl = sorted(p.name for p in stage.iterdir() if p.suffix in (".sv", ".v"))
    run("verilator", "--cc", "--exe", "--build", "-j", "2", "--Mdir", obj,
        "--top-module", c.COMPONENT, "-DFES_HPS_DDR_GUARD_RESET=1",
        "-GBUILD_ID=128'h00112233445566778899aabbccddeeff",
        "-CFLAGS", f"-std=c++17 -pthread {includes}", "-LDFLAGS", "-pthread",
        *rtl, board / "sim/native_driver.cpp", *sources, cwd=stage, timeout=480)
    run(obj / ("V" + c.COMPONENT), "keys.nds", timeout=1300)


if __name__ == "__main__":
    paths = [Path(arg).resolve() for arg in sys.argv[1:]]
    if len(paths) == 2:
        with tempfile.TemporaryDirectory() as tmp:
            proof(*paths, Path(tmp) / "native")
    else:
        proof(*paths)
