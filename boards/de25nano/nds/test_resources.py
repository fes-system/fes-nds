# SPDX-License-Identifier: GPL-3.0-or-later
"""Host checks for the internal user-logic trial. No licensed tools needed."""
import gzip
import hashlib
import io
import json
from pathlib import Path
import shutil
import subprocess
import tempfile
from contextlib import redirect_stderr
import unittest
from unittest.mock import patch

import observations
from pool_fit import board, fit
from resources import check_slacks, stage_source, virtual_pins


class Characterization(unittest.TestCase):
    def test_fitted_queries_are_isolated(self):
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            (root / "OWNER").write_text(
                "owner: fes-nds / test_resources.py\npurpose: timing queries\nwhen: after test\n")
            project = root / "project"
            project.mkdir()
            (project / "database").write_text("fitted")
            calls = []

            def run(args, *, cwd, **options):
                self.assertEqual(cwd, root / "observations/project")
                self.assertEqual(args[0], root / "quartus_sta")
                self.assertEqual(args[3], cwd)
                calls.append(args[2].stem)
                (cwd / "database").write_text("used")
                self.assertEqual(args[4], root / "observations" / calls[-1])
                self.assertEqual(args[5:], [observations.AUDIO_MASTER] if calls[-1] == "audio_clocks" else [])
                return subprocess.CompletedProcess(args, int(calls[-1] == "bridge_reset"))

            with patch("observations.subprocess.run", side_effect=run):
                with self.assertRaisesRegex(ValueError, "bridge_reset"):
                    observations.collect(root, root / "quartus_sh", root / "scanout")
            self.assertEqual(calls, ["setup_paths", "bridge_reset", "audio_clocks"])
            self.assertEqual((project / "database").read_text(), "fitted")

    def test_board_report_scope(self):
        with tempfile.TemporaryDirectory() as folder:
            path = Path(folder)
            (path / "OWNER").write_text(
                "owner: fes-nds / test_resources.py\npurpose: board reports\nwhen: after test\n")
            output = path / "build"
            parent = output / "board/combined/hps"
            reports = parent / "project/output_files"
            reports.mkdir(parents=True)
            (reports / "golden_top.sta.summary").write_text("fixture slack")
            (reports / "golden_top.tq.drc.signoff.rpt").write_text("fixture findings")
            (reports / "golden_top.sof").write_text("never export")
            (parent / "timing.json").write_text('{"package_timing_admission": false}')
            (parent / "compile.log").write_text("failed")
            (parent / "private.zip").write_text("never export")
            for query in ("bridge_reset", "audio_clocks"):
                folder = parent / "observations" / query
                folder.mkdir(parents=True)
                (folder / "paths.tsv").write_text(query)
                (folder / "private.sof").write_text("artifact")
            driver = path / "driver.py"
            driver.write_text("import sys\nsys.exit(7 if '--compile' in sys.argv else 0)\n")
            with patch.dict("os.environ", {"FES_DE25_VENDOR_ARCHIVE": str(path / "locked.zip")}):
                self.assertEqual(board(driver, path, output, path), 0)
                self.assertEqual(board(driver, path, output, path, compile_board=True), 7)
            self.assertFalse(list(path.glob("*private*")))
            for query in ("bridge_reset", "audio_clocks"):
                with gzip.open(path / (query + "-paths.tsv.gz"), "rt") as log:
                    self.assertEqual(log.read(), query)
            self.assertEqual((path / "exit-code").read_text(), "7\n")
            self.assertEqual((path / "golden_top.sta.summary").read_text(), "fixture slack")
            with gzip.open(path / "golden_top.tq.drc.signoff.rpt.gz", "rt") as log:
                self.assertEqual(log.read(), "fixture findings")
            with gzip.open(path / "timing.json.gz", "rt") as log:
                self.assertFalse(json.load(log)["package_timing_admission"])
            self.assertEqual({p.name for p in path.glob("*.gz")},
                             {"compile.log.gz", "golden_top.tq.drc.signoff.rpt.gz", "timing.json.gz",
                              "bridge_reset-paths.tsv.gz", "audio_clocks-paths.tsv.gz"})
            self.assertFalse((path / "private.zip").exists())
            self.assertFalse((path / "golden_top.sof").exists())

    def test_pool_manifest(self):
        with tempfile.TemporaryDirectory() as folder:
            path = Path(folder)
            (path / "OWNER").write_text(
                "owner: fes-nds / test_resources.py\npurpose: verify staged files\nwhen: after test\n")
            output = path / "fit"
            output.mkdir()
            driver = path / "driver.py"
            driver.write_text("pass\n")
            data = b"clock"
            (output / "user.sdc").write_bytes(data)
            (output / "sources.sha256").write_text(hashlib.sha256(data).hexdigest()+" user.sdc\n")
            self.assertEqual(fit(driver, path, output, path), 0)
            (output / "user.sdc").write_text("different")
            with redirect_stderr(io.StringIO()) as errors:
                self.assertNotEqual(fit(driver, path, output, path), 0)
            self.assertIn("manifest verification", errors.getvalue())
            self.assertNotEqual((path / "exit-code").read_text(), "0\n")

    def test_failed_fit_reports(self):
        with tempfile.TemporaryDirectory() as folder:
            path = Path(folder)
            (path / "OWNER").write_text(
                "owner: fes-nds / test_resources.py\npurpose: report staging\nwhen: after test\n")
            output = path / "fit"
            reports = output / "output_files"
            reports.mkdir(parents=True)
            (reports / "trial.sta.summary").write_text("failure")
            (reports / "trial.fit.rpt").write_bytes(b"report")
            (output / "sources.sha256").write_text("sources")
            with patch("pool_fit.subprocess.run") as run:
                run.return_value.returncode = 9
                self.assertEqual(fit("resources.py", path, output, path), 9)
            self.assertEqual((path / "exit-code").read_text(), "9\n")
            self.assertEqual((path / "sources.sha256").read_text(), "sources")
            self.assertEqual((path / "trial.sta.summary").read_text(), "failure")
            self.assertEqual(gzip.decompress((path / "trial.fit.rpt.gz").read_bytes()), b"report")

    def test_register_headers(self):
        with tempfile.TemporaryDirectory() as folder:
            path = Path(folder)
            (path / "OWNER").write_text(
                "owner: fes-nds / test_resources.py\npurpose: header staging\nwhen: after test\n")
            folder = path / "shared-rtl/generated"
            folder.mkdir(parents=True)
            for name in ("fes_de25_hps_window.vh", "fes_de25_nds_loader.vh"):
                source = folder / name
                source.write_text(f"// {name} constants\n")
                qsf, manifest = io.StringIO(), io.StringIO()
                stage_source(source, path, qsf, manifest)
                relative = "generated/" + name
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
