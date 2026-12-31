#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Build a DE25 DS computer with a separate game-card loader and capture window."""

from functools import partial
from pathlib import Path
import sys

QUARTUS_NEEDS_VENDOR = "de25"

if __package__ in (None, ""):
    sys.path.insert(0, str(Path(__file__).resolve().parents[3]))

from boards.de25nano.producers.build_machine_package import ABI, Machine, SourceNotice
from boards.de25nano.producers.build_menu_package import execution_environment, execution_inputs  # noqa: F401

RECIPE = "boards/de25nano/producers/build_nds_package.py"
SEED = 3
MACHINE = Machine(
    recipe=RECIPE, directory="nds", core_id="fes.nds", rom_id=None,
    name="Nintendo DS", version="0.1.0", gpu_router="OFF",
    descriptions={"nds": "Dual-screen DS with a direct-start game card supplied at launch."},
    interfaces=(("fes.memory.hps-ddr", 1, 0), ("fes.fabric.de25-nds-loader", 1, 0),
                ("fes.capture.de25-native", 1, 0, False)),
    source_notice=SourceNotice(
        license="GPL-3.0-or-later",
        summary=("FES Nintendo DS. The user supplies the game card and any local system files.",
                 "The source includes original ARM7 and ARM9 entry stubs."),
        provenance=(("DS hardware", "cores/fes-nds/rtl/nds_machine.sv"),
                    ("ARM processor", "cores/fes-common/rtl/arm/fes_arm.sv"))))


def _require_clean_source(root, *, identity_version=2, pinned_inputs=(RECIPE, ABI)):
    return MACHINE.require_clean_source(root)


def _authenticate_tools(root, *, cache_root=None):
    return MACHINE.authenticate(root, cache_root=cache_root)


create_build_record = partial(MACHINE.create_build_record, seed=SEED)
manifest = MACHINE.manifest
build = partial(MACHINE.build, seed=SEED)


def main(argv=None):
    argv = list(sys.argv[1:] if argv is None else argv)
    if not any(arg == "--seed" or arg.startswith("--seed=") for arg in argv):
        argv.extend(["--seed", str(SEED)])
    MACHINE.main(__doc__, argv)


if __name__ == "__main__":
    main()
