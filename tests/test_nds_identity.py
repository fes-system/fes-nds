# SPDX-License-Identifier: GPL-3.0-or-later
"""Run the DS identity checks against the assembled FES package codec."""
import hashlib
from pathlib import Path
import subprocess
import tempfile
import unittest

from boards.de25nano.nds import assembly, test_identity
from boards.de25nano.scanout import machine_findings, nds_bank


class NdsIdentityTest(unittest.TestCase):
    def test_signoff_sources_match_the_assembled_board(self):
        # Check both reviews before a fit. The family basis table binds
        # source paths while the Bank B review binds the staged wrapper.
        fes = Path(__file__).resolve().parents[3]
        captured = assembly.capture(fes)
        table = machine_findings.bases("fes.nds")
        inputs = {path: hashlib.sha256(captured[assembly.MODULE + "/" + path]).hexdigest()
                  for path in (*table.SOURCES, table.TABLE)}
        bound = machine_findings.sources({"source_inputs": inputs}, table)
        self.assertEqual(bound["boards/de25nano/nds/nds_emif.sv"],
                         nds_bank.PINNED["fes_fpga_ddr/nds_emif.sv"])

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
