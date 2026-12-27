# SPDX-License-Identifier: GPL-3.0-or-later
"""Generate and validate the HPS-first DS board. No runtime or kit admission."""
import argparse
import json
import os
from pathlib import Path

import graph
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


def generate(fes, vendor_archive, output):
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
    return path


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ("fes", "vendor-archive", "output"):
        parser.add_argument("--" + name, type=Path, required=True)
    args = parser.parse_args()
    generate(args.fes.resolve(), args.vendor_archive.resolve(), args.output.resolve())
