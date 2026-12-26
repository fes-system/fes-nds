# SPDX-License-Identifier: GPL-3.0-or-later
"""Quartus synthesis of the DS user logic only. No shell, fit or timing evidence."""
import argparse
import hashlib
import os
from pathlib import Path
import shutil
import subprocess
import sys


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--fes", type=Path, required=True)
    parser.add_argument("--output", type=Path, required=True)
    args = parser.parse_args()
    output = args.output.resolve()
    fes = args.fes.resolve()
    root = fes / "sources/misteross"
    core = Path(__file__).resolve().parents[3] / "cores/fes-nds"
    sys.path.insert(0, str(root))
    from boards.de25nano.build import locate_quartus

    shell, version = locate_quartus(os.environ.get("QUARTUS_ROOTDIR", ""))
    print(version, flush=True)
    sources = subprocess.check_output(
        ["make", "--no-print-directory", "-s", "session-sources", f"FES_ROOT={fes}"],
        cwd=core, text=True).splitlines()
    output.mkdir()
    (output / "OWNER").write_text(
        "owner: fes-nds / DE25 synthesis\npurpose: measure nds_session user logic\n"
        "when: after extracting source identity and synthesis reports\n")
    (output / "nds_session.qpf").write_text(
        'QUARTUS_VERSION = "26.3"\nPROJECT_REVISION = "nds_session"\n')
    (output / "user.sdc").write_text('create_clock -name user -period 10.000 [get_ports clk]\n')
    with (output / "nds_session.qsf").open("w") as qsf, (output / "sources.sha256").open("w") as manifest:
        qsf.write('''set_global_assignment -name FAMILY "Agilex 5"
set_global_assignment -name DEVICE A5EB013BB23BE4SCS
set_global_assignment -name TOP_LEVEL_ENTITY nds_session
set_global_assignment -name VERILOG_MACRO FES_HPS_DDR_GUARD_RESET=1
set_global_assignment -name PROJECT_OUTPUT_DIRECTORY output_files
set_global_assignment -name NUM_PARALLEL_PROCESSORS 4
set_global_assignment -name SDC_FILE user.sdc
''')
        for path in sources:
            source = (core / path).resolve()
            target = output / source.name
            if target.exists() or source.suffix not in (".sv", ".v"):
                raise ValueError(f"invalid or duplicate source {source}")
            shutil.copyfile(source, target)
            kind = "SYSTEMVERILOG_FILE" if source.suffix == ".sv" else "VERILOG_FILE"
            print(f"set_global_assignment -name {kind} {target.name}", file=qsf)
            print(hashlib.sha256(target.read_bytes()).hexdigest(), target.name, file=manifest)
    subprocess.run([shell.with_name("quartus_syn"), "--read_settings_files=on",
                    "--write_settings_files=off", "nds_session", "-c", "nds_session"],
                   cwd=output, check=True, timeout=1800)


if __name__ == "__main__":
    main()
