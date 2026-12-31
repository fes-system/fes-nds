# SPDX-License-Identifier: GPL-3.0-or-later
"""Exercise the native assembly handoff with the real v2 codec, without vendor tools."""
import hashlib
import json
from pathlib import Path
import sys
import tempfile
from unittest.mock import patch

if __package__:
    from . import assembly, prepare
else:
    import assembly
    import prepare

REV = "1" * 40
REF = "2" * 40
FAMILY = "3" * 40
ABI = "cores/fes-common/generated/fes_computer.vh"
RTL = "cores/fes-nds/rtl/nds_machine.sv"
SHARED = "boards/de25nano/machine/window_guard.py"


def reject(fn, *args, **kwargs):
    try:
        fn(*args, **kwargs)
    except ValueError:
        return
    raise AssertionError(f"{fn.__name__} accepted a mismatched assembly")


def run(fes):
    from boards.de25nano.package.export_core_package import encode_build_record, build_identity
    from scripts.compiler_read_audit import POLICY
    from scripts.input_identity import with_identities

    output = fes / "signoff"
    contract = fes / assembly.MODULE / assembly.CONTRACT
    contract.parent.mkdir(parents=True)
    contract.write_text(f'''version = 1
family = "nds"
cores = ["fes.nds"]
fes_ref = "{REF}"
[de25]
producer = "{assembly.PRODUCER}"
input_profile = "computer"
[[recipes]]
core_id = "fes.nds"
[simulations.nds]
full = ["sim-fes-nds"]
''')
    origin = dict(family="nds", commit=FAMILY, fes_ref=REF,
                  repository="https://github.com/fes-system/fes-nds",
                  files=sorted([RTL, assembly.CONTRACT, assembly.PRODUCER]))
    meta = fes / "native-core-assembly.json"
    prepare.write_json(meta, origin)
    captured = {assembly.MODULE + "/" + key: value for key, value in {
        RTL: b"machine", SHARED: b"helper", ABI: b"abi", assembly.PRODUCER: b"producer",
        assembly.CONTRACT: contract.read_bytes()}.items()}
    digests = {key.removeprefix(assembly.MODULE + "/"): hashlib.sha256(value).hexdigest()
               for key, value in captured.items()}
    fields = dict(format=2, toolchain="quartus", repository=origin["repository"], revision=REV,
                  source_path=assembly.MODULE, source_inputs=digests, source_roots=sorted(digests),
                  recipe=assembly.PRODUCER, recipe_sha256=digests[assembly.PRODUCER],
                  abi_definition=ABI, abi_definition_sha256=digests[ABI], dependencies={},
                  tools={"quartus": "fixture"}, parameters=dict(
                      core_id="fes.nds", model="nds", seed=3, standard_core=True,
                      source_closure_policy=POLICY, execution_sha256="a" * 64))
    path = fes / "build-inputs.json"
    raw = encode_build_record(with_identities(fields))
    path.write_bytes(raw)
    build_id = build_identity(raw)
    args = (fes, output, REV, build_id, 3)
    with patch.object(assembly, "capture", return_value=captured), patch.object(prepare, "revision", return_value=REV):
        identity = assembly.select(*args)
        assert identity["family_revision"] == FAMILY and identity["fes_ref"] == REF
        assert identity["fes_revision"] == REV and identity["source_sha256"] == digests
        selected = dict(identity=identity, build_id=build_id, core="fes.nds", model="nds")
        scanout = dict(build_id=build_id, build_identity_scheme=assembly.CANONICAL)
        inputs = dict(fes_revision=REV, scanout=scanout, source_classification="committed")
        verify = (fes, output, inputs, selected)
        prepare.verify_identity(*verify, build_id)
        reject(prepare.verify_identity, *verify, None)
        for target, key in ((inputs, "source_classification"), (inputs, "fes_revision"), (selected, "core"),
                            (selected, "model"), (scanout, "build_id"), (selected, "build_id")):
            with patch.dict(target, {key: "bad"}):
                reject(prepare.verify_identity, *verify, build_id)
        scanout["build_identity_scheme"] = assembly.DIAGNOSTIC
        reject(prepare.verify_identity, *verify, build_id)
        for key in ("commit", "family", "fes_ref", "repository", "files"):
            prepare.write_json(meta, {**origin, key: [] if key == "files" else "wrong"})
            reject(assembly.select, *args)
        prepare.write_json(meta, origin)
        for bad in ("0" * 32, "BAD", "9" * 32):
            reject(assembly.select, fes, output, REV, bad, 3)
        reject(assembly.select, fes, output, FAMILY, build_id, 3)
        reject(assembly.select, fes, output, REV, build_id, 1)
        for name in (RTL, SHARED):
            with patch.dict(captured, {assembly.MODULE + "/" + name: b"changed"}):
                reject(assembly.select, *args)
        for key, value in {"standard_core": False, "selection_only": True, "core_id": "fes.other"}.items():
            changed = encode_build_record(with_identities(
                {**fields, "parameters": {**fields["parameters"], key: value}}))
            path.write_bytes(changed)
            reject(assembly.select, fes, output, REV, build_identity(changed), 3)
        path.write_bytes(raw + b"\n")
        reject(assembly.select, *args)
        diag = dict(fes_revision=REF, family_revision=FAMILY)
        own = prepare.diagnostic_id(diag)
        prepare.verify_identity(fes, output, dict(fes_revision=REF,
            scanout=dict(build_id=own, build_identity_scheme=assembly.DIAGNOSTIC)),
            dict(identity=diag, build_id=own, core="fes.nds", model="nds"), None)
    print("PASS DS producer and diagnostic identities, assembly provenance, v2 source and seed checks")


if __name__ == "__main__":
    sys.path.insert(0, str(Path(sys.argv[1]).resolve() / assembly.MODULE))
    with tempfile.TemporaryDirectory(dir=sys.argv[2]) as d:
        root = Path(d)
        (root / "OWNER").write_text("owner: fes-nds / identity test\npurpose: synthetic assembly\nwhen: after test\n")
        run(root)
