# SPDX-License-Identifier: GPL-3.0-or-later
"""Run the DS identity checks against the assembled FES package codec."""
from pathlib import Path
import subprocess
import tempfile
import unittest

from boards.de25nano.nds import test_identity


class NdsIdentityTest(unittest.TestCase):
    def test_assembly(self):
        with tempfile.TemporaryDirectory() as work:
            root = Path(work)
            (root / "OWNER").write_text("owner: fes-nds / CI\npurpose: assembly identity\nwhen: after test\n")
            test_identity.run(root)

    def test_assembled_sources(self):
        module = Path(__file__).resolve().parents[1]
        core = module / "cores/fes-nds"
        sources = subprocess.check_output(
            ["make", "--no-print-directory", "-s", "-o", "build/fes_hps_ddr_guard.v", "session-sources"],
            cwd=core, text=True)
        self.assertIn(module / "cores/fes-common/rtl/arm/fes_arm.sv",
                      [(core / name).resolve() for name in sources.splitlines()])
