# SPDX-License-Identifier: GPL-3.0-or-later
"""Bind a DS board preparation to the native assembly and the producer's v2 record."""
import hashlib
import json
from pathlib import Path
import re

if __package__:
    from . import component
else:
    import component

MODULE = "sources/misteross"
CONTRACT = "cores/fes-nds/fes/core.toml"
PRODUCER = "boards/de25nano/producers/build_nds_package.py"
CANONICAL = "canonical-standard-computer-v2"
DIAGNOSTIC = "standard-board-integration-source-profile"


def capture(fes):
    """Machine's captured_source_closure consumes FES-root-relative paths to original bytes."""
    from boards.de25nano.scanout import build as scanout
    from boards.de25nano.mister_shell import fpga_ddr as ddr

    module = fes / MODULE
    board = fes / component.SHELL
    core = module / "cores/fes-nds"
    if component.HERE != board / "nds" or scanout.ROOT != fes:
        raise ValueError("DS package requires the board and FES in one native assembly")
    sources = scanout.capture(minimal_scanout=True)
    paths = {path.resolve() for _, path in component.fileset(fes, core).values()}
    paths |= {core / "Makefile", module / CONTRACT,
              module / "cores/fes-common/rtl/fes_audio_output.v",
              module / "cores/fes-common/rtl/fes_audio_i2s.v"}
    paths.update(board / name for name in (
        "machine/board.py", "machine/transport.py", "zx81-hps/build.py",
        "shared-rtl/fes_de25_machine_audio.v", "dreamcast/audio.py",
        "pc386/derive.py", "pc386/pc386-clocks.sdc", "ramtest/build.py", "ramtest/emif-b.tcl",
        "mister_shell/fpga_ddr.py", "mister_shell/" + ddr.BOARD_RTL, "mister_shell/" + ddr.CALIBRATION_RTL))
    paths.update(component.HERE / name for name in (
        "assembly.py", "build.py", "signoff_bases.py", "prepare.py", "generate.py", "graph.py", "component.py", "physical.py",
        "emif.py", "nds_emif.sv", "fes_de25_nds.sv", "fes_de25_nds_hw.tcl"))
    for path in sorted(paths):
        path.relative_to(module)
        sources[path.relative_to(fes).as_posix()] = path.read_bytes()
    return sources


def select(fes, output, revision, build_id, seed):
    """The producer owns the record and its authentication. Never synthesize a replacement ID."""
    from boards.de25nano.package.export_core_package import build_identity
    from scripts import core_family
    from scripts.compiler_read_audit import POLICY
    from scripts.source_repository import canonical_repository

    if (not isinstance(build_id, str) or not re.fullmatch("[0-9a-f]{32}", build_id)
            or build_id == "0" * 32 or type(seed) is not int or not 1 <= seed <= 2**31 - 1):
        raise ValueError("invalid DS package identity or seed")
    assembly = fes / "native-core-assembly.json"
    record = output.parent / "build-inputs.json"
    if assembly.is_symlink() or record.is_symlink():
        raise ValueError("linked DS assembly or build record")
    origin = json.loads(assembly.read_bytes())
    raw = record.read_bytes()
    fields = json.loads(raw)
    if fields["format"] != 2 or "identities" not in fields or build_identity(raw) != build_id:
        raise ValueError("DS package build identity differs")
    params = fields["parameters"]
    if (fields["revision"] != revision or fields["source_path"] != MODULE
            or fields["repository"] != canonical_repository(origin["repository"])
            or fields["recipe"] != PRODUCER or fields.get("toolchain") != "quartus"
            or params.get("source_closure_policy") != POLICY or not params.get("execution_sha256")
            or params["core_id"] != "fes.nds" or params["model"] != "nds"
            or params.get("standard_core") is not True or params.get("selection_only")
            or type(params["seed"]) is not int or params["seed"] != seed):
        raise ValueError("DS build record does not select this assembly and board")
    contract = core_family.load(fes / MODULE / CONTRACT)
    target = contract["de25"]
    if (origin["family"] != "nds" or not contract["fes_ref"] or contract["fes_ref"] != origin["fes_ref"]
            or not re.fullmatch("[0-9a-f]{40}", origin["commit"])
            or "fes.nds" not in contract["cores"] or not target or target["producer"] != PRODUCER
            or target["input_profile"] != "computer"):
        raise ValueError("DS assembly differs from its pinned family contract")
    sources = capture(fes)
    selected = {Path(path).relative_to(MODULE).as_posix(): hashlib.sha256(data).hexdigest()
                for path, data in sources.items()}
    owned = {path for path in selected if path.startswith(("cores/fes-nds/", "boards/de25nano/nds/"))}
    if not (owned | {PRODUCER}).issubset(origin["files"]):
        raise ValueError("DS assembly omits a family source")
    for path, digest in selected.items():
        if fields["source_inputs"].get(path) != digest:
            raise ValueError("DS source differs from producer record: " + path)
    return {"fes_revision": revision, "family_revision": origin["commit"], "fes_ref": origin["fes_ref"],
            "build_record_sha256": hashlib.sha256(raw).hexdigest(), "seed": seed, "source_sha256": selected}
