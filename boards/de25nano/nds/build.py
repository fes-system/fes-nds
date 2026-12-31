# SPDX-License-Identifier: GPL-3.0-or-later
"""Adapter for the FES DE25 standard computer package producer."""
from pathlib import Path

from boards.de25nano.machine import board as machine
from boards.de25nano.mister_shell import fpga_ddr as ddr
from boards.de25nano.nds import assembly, generate as project, prepare as design
from boards.de25nano.scanout.build import load

HERE = Path(__file__).resolve().parent
MODELS = ("nds",)
SOURCES = set()


def record_parameters(root):
    # The HPS window holds capture buffers. Guest reads and writes go to Bank B.
    return {"window_purpose": "raw-video-and-pcm",
            "window_bridge_clock_hz": 100000000, "loader_interface": "fes.fabric.de25-nds-loader 1.0"}


class Board:
    @staticmethod
    def has_window(spec, model):
        return True

    @staticmethod
    def has_coherent_arena(spec):
        return False

    @staticmethod
    def per_model_clocks(spec):
        return False

    @staticmethod
    def clocks(spec, model):
        return 100000000, 12288000

    @staticmethod
    def capture(spec, revision, *, model):
        fes = HERE.parents[4]
        if model not in MODELS or design.revision(fes) != revision:
            raise ValueError("DS assembly revision or model differs")
        captured = assembly.capture(fes)
        for path in spec.SOURCES:
            captured[path] = (fes / path).read_bytes()
        return captured

    @staticmethod
    def prepare(spec, archive, output, revision, model, *, package_build_id, seed):
        if model not in MODELS:
            raise ValueError("unknown DS model")
        return design.prepare(HERE.parents[4], archive, output, assembled_revision=revision,
                              package_build_id=package_build_id, seed=seed)[:5]

    @staticmethod
    def generate(spec, root, scanout, combined, hps, display, tool, version):
        build_id = project.producer_id(root)
        project.generate_ip(root, scanout, combined, hps, display, machine, ddr, tool,
                            version, package_build_id=build_id)

    @staticmethod
    def compile_board(spec, root, scanout, hps, display, tool):
        return project.compile_checked(root, tool, scanout, hps, display, machine, ddr,
                                       package_build_id=project.producer_id(root))


board = Board()
