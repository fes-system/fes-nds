# SPDX-License-Identifier: GPL-3.0-or-later
"""Host checks for the internal user-logic trial. No licensed tools needed."""
import hashlib
import io
import json
from pathlib import Path
import shutil
import tempfile
import unittest

from resources import check_slacks, stage_source, virtual_pins


class Characterization(unittest.TestCase):
    def test_window_header(self):
        with tempfile.TemporaryDirectory() as folder:
            path = Path(folder)
            (path / "OWNER").write_text(
                "owner: fes-nds / test_resources.py\npurpose: header staging\nwhen: after test\n")
            source = path / "shared-rtl/generated/fes_de25_hps_window.vh"
            source.parent.mkdir(parents=True)
            source.write_bytes(b"// window constants\n")
            qsf, manifest = io.StringIO(), io.StringIO()
            stage_source(source, path, qsf, manifest)
            relative = "generated/fes_de25_hps_window.vh"
            self.assertEqual((path / relative).read_bytes(), source.read_bytes())
            self.assertEqual(qsf.getvalue(), "")
            digest = hashlib.sha256(source.read_bytes()).hexdigest()
            self.assertEqual(manifest.getvalue(), f"{digest} {relative}\n")
            with self.assertRaises(ValueError):
                stage_source(source, path, qsf, manifest)
            with self.assertRaises(ValueError):
                stage_source(source.with_name("unexpected.vh"), path, qsf, manifest)

    def test_ports(self):
        source = Path(__file__).with_name("nds_session.sv")
        with tempfile.TemporaryDirectory() as folder:
            path = Path(folder)
            (path / "OWNER").write_text(
                "owner: fes-nds / test_resources.py\npurpose: port extraction\nwhen: after test\n")
            shutil.copyfile(source, path / source.name)
            assignments = virtual_pins(path)
            ports = json.loads((path / "ports.json").read_text())["modules"]["nds_session"]["ports"]
            self.assertEqual(len(assignments), len(ports)-1)
            self.assertEqual(len(set(assignments)), len(assignments))
            names = {line.split("{")[1].split("}")[0] for line in assignments}
            self.assertNotIn("clk", names)
            self.assertTrue({"reset", "win_writedata[*]", "axi_rdata[*]", "pc[*]",
                             "window_address[*]", "window_response[*]"} <= names)
            self.assertEqual(ports["grant_valid"]["direction"], "output")
            self.assertEqual(len(ports["pc"]["bits"]), 64)
            self.assertEqual({name.removesuffix("[*]") for name in names}, ports.keys()-{"clk"})

    def test_slacks(self):
        def row(kind, slack="0", total="0", clock="user"):
            return (f"Type : {kind} '{clock}'\nSlack : {slack}\nTNS : {total}\n"
                    "Corner: Slow\n")

        valid = row("Setup", "0.001") + row("Hold") + row("Minimum Pulse Width")
        check_slacks(valid)
        for invalid in ("", row("Setup"), valid.replace("'user'", "'different'"),
                        valid + row("Recovery", "-0.001"),
                        valid + row("Hold", total="-0.1"), valid + row("Setup", "NaN"),
                        valid + "Type : Hold 'user'\nSlack : 0\n"):
            with self.assertRaises(ValueError):
                check_slacks(invalid)


if __name__ == "__main__":
    unittest.main()
