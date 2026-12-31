# SPDX-License-Identifier: GPL-3.0-or-later
"""Build a diagnostic DS project from the managed DE25 GHRD and Bank B reference."""
import argparse
import hashlib
import json
from pathlib import Path
import re
import subprocess
import sys

if __package__:
    from . import assembly, component, emif, physical
else:
    import assembly
    import component
    import emif
    import physical

QUARTUS_NEEDS_VENDOR = "de25"
HERE = Path(__file__).resolve().parent
FAMILY = HERE.parents[2]
CORE = FAMILY / "cores/fes-nds"
COMMON = "sources/misteross/cores/fes-common/rtl/"
BANK_HZ = 100000000


def digest(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def write_json(path, value):
    path.write_text(json.dumps(value, indent=2, sort_keys=True) + "\n")


def revision(root):
    def git(*args):
        return subprocess.check_output(["git", *args], cwd=root, text=True).strip()
    if Path(git("rev-parse", "--show-toplevel")).resolve() != root or git("status", "--porcelain"):
        raise ValueError(f"expected a clean standalone repository at {root}")
    return git("rev-parse", "HEAD")


def stage_memory(board, project, ddr, lpddr4b):
    """Use the FES FPGA-side controller. Keep native AXI responses and byte strobes."""
    memory = project / ddr.DIRECTORY
    memory.mkdir()
    source = board / "mister_shell"
    (memory / lpddr4b.SCRIPT).write_bytes((board / "ip" / lpddr4b.SCRIPT).read_bytes())
    (memory / "nds_emif_board.v").write_text(emif.derive((source / ddr.BOARD_RTL).read_bytes()))
    (memory / ddr.CALIBRATION_RTL).write_bytes((source / ddr.CALIBRATION_RTL).read_bytes())
    (memory / "nds_emif.sv").write_bytes((HERE / "nds_emif.sv").read_bytes())
    # Generation makes the system and its IP files from the script.
    assignments = [("QSYS_FILE", ddr.SYSTEM + ".qsys"),
                   *(("IP_FILE", name) for name in lpddr4b.ip_files(ddr.SYSTEM))]
    qsf = "".join(f"set_global_assignment -name {kind} {ddr.DIRECTORY}/{name}\n"
                  for kind, name in assignments)
    record = {"clock_hz": BANK_HZ, "source_sha256": {
        p.relative_to(project).as_posix(): digest(p) for p in sorted(memory.iterdir())}}
    return qsf, record


def configure(fes, output, machine, audio, ddr, lpddr4b, build_id, identity):
    parent = output / "combined/hps"
    project = parent / "project"
    board = fes / component.SHELL
    local = project / "fes_mailbox"
    inputs = json.loads((parent / "inputs.json").read_text())
    if inputs["scanout"]["build_id"] != build_id or inputs["f2sdram_master_profile"] != "scanout+window":
        raise ValueError("expected the selected managed window profile")
    component.stage_component(fes, CORE, local)
    if not identity["family_revision"]:
        subprocess.run([sys.executable, "-B", HERE / "test_physical.py", fes, project], check=True)
    # The DS component includes the implementation of the scanner in its fileset.
    (local / "fes_de25_min_scanout_hw.tcl").unlink()
    sources = component.control_headers(fes)
    script = project / "integrate-mailbox.tcl"
    script.write_text(component.integrate(script.read_text(), machine, sources))
    top = project / "golden_top.v"
    top.write_text(physical.board_top(top.read_text(), machine))
    (local / "ip_files.tcl").write_bytes((board / "ip/ip_files.tcl").read_bytes())
    for path in (board / "shared-rtl/fes_de25_machine_audio.v", fes / COMMON / "fes_audio_output.v",
                 fes / COMMON / "fes_audio_i2s.v"):
        (local / path.name).write_bytes(path.read_bytes())
    sound = audio.configure_transmitter(project, inputs)
    sdc = local / "nds-clocks.sdc"
    sdc.write_text(physical.constraints((board / "pc386/pc386-clocks.sdc").read_text()))
    extra, memory = stage_memory(board, project, ddr, lpddr4b)
    qsf = project / "golden_top.qsf"
    text = machine.seeded_qsf(physical.board_qsf(qsf.read_text(), audio), identity.get("seed", 1))
    if re.search(r"(?m)^\s*set_global_assignment -name VERILOG_MACRO\s", text):
        raise ValueError("unexpected upstream macro")
    qsf.write_text(text + "\nset_global_assignment -name VERILOG_MACRO QUARTUS=1\n"
                   "set_global_assignment -name VERILOG_MACRO FES_HPS_DDR_GUARD_RESET=1\n" + extra)
    # The standard-core record name is shared by the existing reset verifier.
    record = {
        "core": "fes.nds", "build_id": build_id, "scope": "standard-core-board-integration",
        "model": "nds", "expansion_socket": False, "runtime_admission": "not-qualified",
        "computer_offset": component.COMPUTER_BASE, "loader_offset": component.loader_offset(sources),
        "machine_clock_hz": 100000000,
        "standard_sdc_sha256": digest(sdc), "identity": identity,
        "audio": sound, "audio_pll_sha256": audio.PLL_SHA256,
        "staged_source_sha256": machine.staged_sources(project),
        ddr.RECORD: memory, "window": {"contract": "fes.fabric.de25-hps-window 1.0",
            "control_offset": machine.window_offset(sources), "bridge": dict(machine.WINDOW_BRIDGE),
            "max_additional_latency": machine.WINDOW_MAX_ADDITIONAL_LATENCY}}
    inputs[machine.RECORD] = record
    scheme = assembly.CANONICAL if "build_record_sha256" in identity else assembly.DIAGNOSTIC
    inputs["scanout"].update(build_identity_scheme=scheme,
                             compiled_top_sha256=digest(top), rendered_integration_sha256=digest(script))
    if not identity.get("family_revision"):
        inputs["source_classification"] = "working-copy-diagnostic"
    write_json(parent / "inputs.json", inputs)
    snapshot = json.loads((output / "snapshot.json").read_text())
    snapshot[machine.RECORD] = record
    snapshot["source_classification"] = inputs["source_classification"]
    write_json(output / "snapshot.json", snapshot)
    return inputs


def diagnostic_id(identity):
    return hashlib.sha256(json.dumps(identity, sort_keys=True).encode()).hexdigest()[:32]


def verify_identity(fes, root, inputs, selected, package_build_id):
    """Match the generated receipt to its caller, including the producer's original record."""
    identity = selected["identity"]
    if package_build_id is None:
        scheme, expected = assembly.DIAGNOSTIC, diagnostic_id(identity)
        if "build_record_sha256" in identity:
            raise ValueError("package preparation requires its producer ID")
    else:
        scheme, expected = assembly.CANONICAL, package_build_id
        if (inputs["source_classification"] != "committed" or
                assembly.select(fes, root, revision(fes), expected, identity["seed"]) != identity):
            raise ValueError("DS assembly changed after preparation")
    if (selected["core"] != "fes.nds" or selected["model"] != "nds"
            or inputs["scanout"]["build_identity_scheme"] != scheme or inputs["scanout"]["build_id"] != expected
            or selected["build_id"] != expected or inputs["fes_revision"] != identity["fes_revision"]):
        raise ValueError("DS identity does not match the selected board profile")


def prepare(fes, archive, output, *, scratch=False, assembled_revision=None, package_build_id=None, seed=1):
    """The CLI prepares a diagnostic. Only a native assembly may supply a producer record."""
    sys.path.insert(0, str(fes / "sources/misteross"))
    from boards.de25nano.scanout import build as scanout
    from boards.de25nano.machine import board as machine
    from boards.de25nano.dreamcast import audio
    from boards.de25nano.mister_shell import fpga_ddr as ddr
    from boards.de25nano.ip import lpddr4b

    fes_rev = revision(fes)
    if package_build_id is not None or assembled_revision is not None:
        if scratch or assembled_revision != fes_rev or package_build_id is None:
            raise ValueError("DS producer must name the clean assembled checkout and its build ID")
        identity = assembly.select(fes, output, fes_rev, package_build_id, seed)
        build_id = package_build_id
        target = output  # shared reviewers read build-inputs.json in its parent
    else:
        if type(seed) is not int or seed != 1:
            raise ValueError("standalone DS board uses seed 1")
        family_rev = None if scratch else revision(FAMILY)
        selected = component.fileset(fes, CORE)
        sources = {name: digest(path) for name, (_, path) in selected.items()}
        sources["machine/window_guard.py"] = digest(fes / component.SHELL / "machine/window_guard.py")
        for name in ("assembly.py", "component.py", "emif.py", "physical.py", "prepare.py", "nds_emif.sv",
                     "fes_de25_nds.sv", "fes_de25_nds_hw.tcl"):
            sources[name] = digest(HERE / name)
        identity = {"fes_revision": fes_rev, "family_revision": family_rev, "source_sha256": sources}
        build_id = diagnostic_id(identity)
        output.mkdir()
        (output / "OWNER").write_text("owner: fes-nds / DE25\npurpose: diagnostic GHRD\nwhen: after report extraction\n")
        target = output / "board"
    root, combined, hps, display = scanout.prepare(
        archive, target, fes_rev, hps_first=True, linux_dma=True,
        package_build_id=build_id, window=True, minimal_scanout=True)
    inputs = configure(fes, root, machine, audio, ddr, lpddr4b, build_id, identity)
    verify_identity(fes, root, inputs, inputs[machine.RECORD], package_build_id)
    if not scanout.timed_reset_release(inputs):
        raise ValueError("expected managed same-clock reset checks")
    scanout.verify_hdmi_inputs(root / "combined/hps/project", inputs, hps)
    print(f"Prepared DS board {build_id} from {fes_rev}, DS {identity['family_revision'] or 'working copy'}")
    return root, scanout, combined, hps, display, machine, ddr


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ("fes", "vendor-archive", "output"):
        parser.add_argument("--" + name, type=Path, required=True)
    parser.add_argument("--scratch", action="store_true", help="allow uncommitted DS files for preparation only")
    args = parser.parse_args()
    prepare(args.fes.resolve(), args.vendor_archive.resolve(), args.output.resolve(), scratch=args.scratch)
