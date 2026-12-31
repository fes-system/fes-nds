# SPDX-License-Identifier: GPL-3.0-or-later
"""Generate and validate the HPS-first DS board. No runtime or kit admission."""
import argparse
import json
import os
from pathlib import Path

if __package__:
    from . import graph
    from .prepare import BANK_HZ, digest, prepare, verify_identity, write_json
else:
    import graph
    from prepare import BANK_HZ, digest, prepare, verify_identity, write_json

QUARTUS_NEEDS_VENDOR = "de25"


def verify(root, scanout, hps, display, machine, ddr, *, package_build_id=None):
    from boards.de25nano.dreamcast import audio
    from boards.de25nano.ip import lpddr4b

    directory = root / "combined/hps"
    project = directory / "project"
    inputs = json.loads((directory / "inputs.json").read_text())
    selected = inputs[machine.RECORD]
    video = inputs["scanout"]
    verify_identity(scanout.ROOT, root, inputs, selected, package_build_id)
    if (inputs.get("source_classification") != "committed" or
            not selected["identity"]["family_revision"] or
            digest(project / "golden_top.v") != video["compiled_top_sha256"] or
            digest(project / "integrate-mailbox.tcl") != video["rendered_integration_sha256"] or
            machine.staged_sources(project) != selected["staged_source_sha256"] or
            digest(project / "fes_mailbox/nds-clocks.sdc") != selected["standard_sdc_sha256"] or
            selected["audio_pll_sha256"] != audio.PLL_SHA256):
        raise ValueError("DS board integration inputs changed during generation")
    audio.check_pll(project / "fes_mailbox/av_pll.ip", display)
    dma = scanout.load(project / "fes_mailbox/linux_dma.py", "nds_generated_linux_dma")
    return {"graph": graph.verify_graph(project, hps, scanout, machine, selected["build_id"]),
            "fpga_ddr": ddr.verify(root, lpddr4b, machine.sha, machine.RECORD),
            "reset_timing": scanout.verify_generated_reset_timing(
                directory, extra_reset_sdcs=ddr.reset_sdcs(project)),
            "hdmi_inputs": scanout.verify_hdmi_inputs(project, inputs, hps),
            "managed_fabric": scanout.verify_managed_fabric(directory, hps),
            "linux_dma": dma.verify(project, hps, video["linux_dma"]),
            "scope": "whole-GHRD-IP-generation", "fit_and_timing": "not-run",
            "production_admission": False, "hardware_acceptance": False}


def producer_id(root):
    from boards.de25nano.package.export_core_package import build_identity
    return build_identity((root.parent / "build-inputs.json").read_bytes())


def compile_checked(root, tool, scanout, hps, display, machine, ddr, *, package_build_id=None):
    """Match the selected, generated and fitted inputs on both routes."""
    directory = root / "combined/hps"
    expected = json.loads((directory / "generation.json").read_text())[machine.RECORD]

    def check():
        if verify(root, scanout, hps, display, machine, ddr, package_build_id=package_build_id) != expected:
            raise ValueError("DS board changed after generation")

    check()
    with machine.quartus_lease():
        artifact = hps.compile_project(directory, tool)
        check()
        if package_build_id is not None:
            # The package producer consumes the HPS-first core phase.
            # A diagnostic fit only needs the reports and compiled SOF.
            phases = hps.linux_configuration_artifacts(
                directory, tool, artifact, hps_initialization="HPS FIRST")
            check()
            write_json(directory / "linux-programming.json", {
                "format": 1, "classification": "unadmitted-HPS-first-standard-computer",
                "inputs_sha256": digest(directory / "inputs.json"),
                "generation_sha256": digest(directory / "generation.json"),
                "build_id": package_build_id, **phases,
                "production_admission": False, "hardware_acceptance": False,
            })
    return artifact


def fit_board(root, tool, scanout, hps, display, machine, ddr):
    """Compile the selected project, preserving failed signoff evidence."""
    from boards.de25nano.producers import build_menu_package as common
    directory = root / "combined/hps"
    artifact = compile_checked(root, tool, scanout, hps, display, machine, ddr)
    # Use the same raw assessment as the standard machine compile-only
    # producer. This run cannot supply reviewed physical-input findings.
    timing = common.timing_evidence(root)
    write_json(directory / "timing.json", {
        "scope": "DS board diagnostic", "production_admission": False,
        "hardware_acceptance": False, "artifact_sha256": digest(artifact),
        "generation_sha256": digest(directory / "generation.json"), "timing": timing,
    })
    if __package__:
        from . import observations
    else:
        import observations
    with machine.quartus_lease():
        observations.collect(directory, tool, scanout.HERE)
    expected = json.loads((directory / 'generation.json').read_text())[machine.RECORD]
    if verify(root, scanout, hps, display, machine, ddr) != expected:
        raise ValueError("DS board changed during timing observations")
    if not timing["package_timing_admission"]:
        raise ValueError("DS board blocked by timing or signoff findings")


def generate_ip(root, scanout, combined, hps, display, machine, ddr, tool, version, *, package_build_id=None):
    from boards.de25nano.dreamcast import audio
    from boards.de25nano.ip import lpddr4b

    directory = root / "combined/hps"
    project = directory / "project"
    local = project / "fes_mailbox"
    inputs = json.loads((directory / "inputs.json").read_text())
    if inputs.get("source_classification") != "committed" or not inputs.get("fes_revision"):
        raise ValueError("generation requires committed FES and DS sources")
    with machine.quartus_lease():
        ddr.generate_system(project, hps, tool, lpddr4b, BANK_HZ)
        hps.run_logged(display.ip_file_command(tool.parents[2] / "qsys/bin/qsys-script", local, "av_pll"),
                       project, directory / "audio-pll.log", env=os.environ.copy())
        audio.check_pll(local / "av_pll.ip", display)
        combined.generate(root / "combined", hps, display, tool, version)
    scanout.repair_generated_reset_timing(directory, extra_reset_sdcs=ddr.reset_sdcs(project))
    path = directory / "generation.json"
    generation = json.loads(path.read_text())
    generation[machine.RECORD] = verify(root, scanout, hps, display, machine, ddr, package_build_id=package_build_id)
    write_json(path, generation)
    print("Validated the generated DS graph, physical memory, clock and reset routes.")
    return path


def generate(fes, vendor_archive, output, *, compile_board=False):
    root, scanout, combined, hps, display, machine, ddr = prepare(fes, vendor_archive, output)
    with machine.quartus_lease():
        tool, version = hps.BOARD_BUILD.locate_quartus(os.environ.get("QUARTUS_ROOTDIR", ""))
    path = generate_ip(root, scanout, combined, hps, display, machine, ddr, tool, version)
    if compile_board:
        fit_board(root, tool, scanout, hps, display, machine, ddr)
    return path


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ("fes", "vendor-archive", "output"):
        parser.add_argument("--" + name, type=Path, required=True)
    parser.add_argument("--compile", action="store_true", help="fit the verified diagnostic project")
    args = parser.parse_args()
    generate(args.fes.resolve(), args.vendor_archive.resolve(), args.output.resolve(), compile_board=args.compile)
