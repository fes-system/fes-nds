# SPDX-License-Identifier: GPL-3.0-or-later
"""Generate and validate the HPS-first DS board. No runtime or kit admission."""
import argparse
import json
import os
from pathlib import Path

import graph
import observations
from prepare import digest, prepare, write_json

QUARTUS_NEEDS_VENDOR = "de25"


def verify(root, scanout, hps, display, machine, ddr):
    directory = root / "combined/hps"
    project = directory / "project"
    inputs = json.loads((directory / "inputs.json").read_text())
    selected = inputs[machine.RECORD]
    video = inputs["scanout"]
    if (inputs.get("source_classification") != "committed" or
            not selected["identity"]["family_revision"] or
            inputs["fes_revision"] != selected["identity"]["fes_revision"] or
            video["build_id"] != selected["build_id"] or
            digest(project / "golden_top.v") != video["compiled_top_sha256"] or
            digest(project / "integrate-mailbox.tcl") != video["rendered_integration_sha256"] or
            machine.ZX81.standard_staged_sources(project) != selected["staged_source_sha256"] or
            digest(project / "fes_mailbox/nds-clocks.sdc") != selected["standard_sdc_sha256"] or
            display.pll_parameters((project / "fes_mailbox/av_pll.ip").read_bytes()) != selected["audio_pll"]):
        raise ValueError("DS board integration inputs changed during generation")
    dma = scanout.load(project / "fes_mailbox/linux_dma.py", "nds_generated_linux_dma")
    return {"graph": graph.verify_graph(project, hps, scanout, machine, selected["build_id"]),
            "fpga_ddr": ddr.verify(root, hps, machine.sha, machine.RECORD),
            "reset_timing": scanout.verify_generated_reset_timing(
                directory, extra_reset_sdcs=ddr.reset_sdcs(project)),
            "hdmi_inputs": scanout.verify_hdmi_inputs(project, inputs, hps),
            "managed_fabric": scanout.verify_managed_fabric(directory, hps),
            "linux_dma": dma.verify(project, hps, video["linux_dma"]),
            "scope": "whole-GHRD-IP-generation", "fit_and_timing": "not-run",
            "production_admission": False, "hardware_acceptance": False}


def fit_board(root, tool, scanout, hps, display, machine, ddr):
    """Compile the selected project, preserving failed signoff evidence."""
    from boards.de25nano.producers import build_menu_package as common
    directory = root / "combined/hps"
    expected = json.loads((directory / "generation.json").read_text())[machine.RECORD]

    def check():
        if verify(root, scanout, hps, display, machine, ddr) != expected:
            raise ValueError("DS board changed after generation")

    check()
    with machine.quartus_lease():
        artifact = hps.compile_project(directory, tool)
    check()
    # Use the same raw assessment as the standard machine compile-only
    # producer. This run cannot supply reviewed physical-input findings.
    timing = common.timing_evidence(root)
    write_json(directory / "timing.json", {
        "scope": "DS board diagnostic", "production_admission": False,
        "hardware_acceptance": False, "artifact_sha256": digest(artifact),
        "generation_sha256": digest(directory / "generation.json"), "timing": timing,
    })
    with machine.quartus_lease():
        observations.collect(directory, tool, scanout.HERE)
    check()
    if not timing["package_timing_admission"]:
        raise ValueError("DS board blocked by timing or signoff findings")


def generate(fes, vendor_archive, output, *, compile_board=False):
    root, scanout, combined, hps, display, machine, ddr = prepare(fes, vendor_archive, output)
    directory = root / "combined/hps"
    project = directory / "project"
    inputs = json.loads((directory / "inputs.json").read_text())
    if inputs.get("source_classification") != "committed" or not inputs.get("fes_revision"):
        raise ValueError("generation requires committed FES and DS sources")
    with machine.quartus_lease():
        tool, version = hps.BOARD_BUILD.locate_quartus(os.environ.get("QUARTUS_ROOTDIR", ""))
        ddr.generate_system(project, hps, tool)
        combined.generate(root / "combined", hps, display, tool, version)
    scanout.repair_generated_reset_timing(directory, extra_reset_sdcs=ddr.reset_sdcs(project))
    path = directory / "generation.json"
    generation = json.loads(path.read_text())
    generation[machine.RECORD] = verify(root, scanout, hps, display, machine, ddr)
    write_json(path, generation)
    print("Validated the generated DS graph, physical memory, clock and reset routes.")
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
