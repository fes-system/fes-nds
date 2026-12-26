# SPDX-License-Identifier: GPL-3.0-or-later
"""Characterize the DS user logic. No board shell, programming file or signoff."""
import argparse
from decimal import Decimal
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys


def virtual_pins(output):
    """Keep the primary clock on a pin. Select every other port from the RTL."""
    subprocess.run(["yosys", "-q", "-p",
                    "read_verilog -sv -lib nds_session.sv; write_json ports.json"],
                   cwd=output, check=True, timeout=60)
    ports = json.loads((output / "ports.json").read_text())["modules"]["nds_session"]["ports"]
    clk = ports.pop("clk")
    if clk["direction"] != "input" or len(clk["bits"]) != 1 or not ports:
        raise ValueError("expected the session clock and data ports")
    assignments = []
    for name, port in ports.items():
        if not re.fullmatch(r"[a-zA-Z_]\w*", name) or port["direction"] not in ("input", "output"):
            raise ValueError(f"unsupported virtual port {name}")
        suffix = "[*]" if len(port["bits"]) > 1 else ""
        assignments.append(f"set_instance_assignment -name VIRTUAL_PIN ON -to {{{name}{suffix}}}\n")
    return assignments


def check_slacks(summary):
    """Reject missing or failing constrained timing rows in the internal trial."""
    rows = re.findall(r"Type\s*:\s*(.+)\nSlack\s*:\s*([^\n]+)\nTNS\s*:\s*([^\n]+)\nCorner:\s*([^\n]+)",
                      summary)
    if not rows or len(rows) != len(re.findall(r"^\s*Type\s*:", summary, re.M)):
        raise ValueError("missing or malformed constrained timing rows")
    required = {"Setup", "Hold", "Minimum Pulse Width"}
    for kind, slack, tns, corner in rows:
        margin, total = Decimal(slack.strip()), Decimal(tns.strip())
        if not margin.is_finite() or not total.is_finite() or margin < 0 or total != 0:
            raise ValueError(f"internal timing failure for {kind} at {corner}, slack {margin}, TNS {total}")
        category, _, clock = kind.partition(" '")
        if clock == "user'":
            required.discard(category)
    if required:
        raise ValueError(f"missing user clock checks {sorted(required)}")


def stage_source(source, output, qsf, manifest):
    """Keep the generated window constants at the RTL's relative include path."""
    header = source.name == "fes_de25_hps_window.vh" and source.parent.name == "generated"
    relative = Path("generated") / source.name if header else Path(source.name)
    target = output / relative
    if target.exists() or not (header or source.suffix in (".sv", ".v")):
        raise ValueError(f"invalid or duplicate source {source}")
    if header:
        target.parent.mkdir(exist_ok=True)
    shutil.copyfile(source, target)
    if not header:
        kind = "SYSTEMVERILOG_FILE" if source.suffix == ".sv" else "VERILOG_FILE"
        print(f"set_global_assignment -name {kind} {target.name}", file=qsf)
    print(hashlib.sha256(target.read_bytes()).hexdigest(), relative.as_posix(), file=manifest)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--fes", type=Path, required=True)
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("--internal-fit", action="store_true",
                        help="also fit virtual data pins and run internal 100 MHz timing analysis")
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
        "when: after extracting source identity and characterization reports\n")
    (output / "nds_session.qpf").write_text(
        'QUARTUS_VERSION = "26.3"\nPROJECT_REVISION = "nds_session"\n')
    sdc = "create_clock -name user -period 10.000 [get_ports clk]\n"
    if args.internal_fit:
        sdc += """derive_clock_uncertainty
set data_inputs [remove_from_collection [all_inputs] [get_ports clk]]
set_input_delay -clock user -max 0.000 $data_inputs
set_input_delay -clock user -min 0.000 $data_inputs
set_output_delay -clock user -max 0.000 [all_outputs]
set_output_delay -clock user -min 0.000 [all_outputs]
"""
    (output / "user.sdc").write_text(sdc)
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
            stage_source((core / path).resolve(), output, qsf, manifest)
        if args.internal_fit:
            qsf.writelines(virtual_pins(output))
            # Keep multiply writeback on the input side of the register
            # file. Retiming through it joined the full operand select,
            # barrel shifter and PC adder onto the same critical path.
            for cpu in range(2):
                target = f"loader|guest|machine|cpu[{cpu}].processor|regs[*][*]"
                qsf.write(f"set_instance_assignment -name ALLOW_REGISTER_RETIMING OFF -to {{{target}}}\n")
        # Quartus Pro appends these device defaults even in a read-only
        # synthesis run. Include them in the project identity up front.
        qsf.write('set_global_assignment -name PWRMGT_VOLTAGE_OUTPUT_FORMAT "LINEAR FORMAT"\n'
                  'set_global_assignment -name PWRMGT_LINEAR_FORMAT_N "-12"\n')
        qsf.flush()
        for name in ("nds_session.qpf", "nds_session.qsf", "user.sdc"):
            print(hashlib.sha256((output / name).read_bytes()).hexdigest(), name, file=manifest)
    subprocess.run([shell.with_name("quartus_syn"), "--read_settings_files=on",
                    "--write_settings_files=off", "nds_session", "-c", "nds_session"],
                   cwd=output, check=True, timeout=1800)
    if args.internal_fit:
        print("Internal 100 MHz trial with virtual I/O. No board shell or programming file.", flush=True)
        # A dense placement and route alone took 59 minutes in the
        # initial trial. Budget separately for fitter finalization and
        # STA, within the outer Quartus job deadline.
        for tool, minutes in (("quartus_fit", 90), ("quartus_sta", 30)):
            subprocess.run([shell.with_name(tool), "nds_session"],
                           cwd=output, check=True, timeout=minutes * 60)
        try:
            check_slacks((output / "output_files/nds_session.sta.summary").read_text())
        except ValueError:
            # Collect more destinations than the standard ten paths. Keep
            # the original failure even if the diagnostic report succeeds.
            subprocess.run([shell.with_name("quartus_sta"), "-t",
                            Path(__file__).resolve().with_name("setup_paths.tcl")],
                           cwd=output, timeout=600, check=True)
            raise


if __name__ == "__main__":
    main()
