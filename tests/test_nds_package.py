# SPDX-License-Identifier: GPL-3.0-or-later
"""Validate the boundary between the DS fit and Linux packaging."""
from contextlib import contextmanager
import json
from pathlib import Path
from tempfile import TemporaryDirectory
from types import SimpleNamespace
import unittest
from unittest.mock import patch

from boards.de25nano.nds import generate


class NdsCompileTests(unittest.TestCase):
    def setUp(self):
        temporary = TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)
        self.directory = self.root / "combined/hps"
        self.directory.mkdir(parents=True)
        self.receipt = self.directory / "linux-programming.json"
        self.image = self.directory / "golden_top.sof"
        self.graph = {"graph": "checked"}
        generate.write_json(self.directory / "inputs.json", {"machine": {"build_id": "a" * 32}})
        generate.write_json(self.directory / "generation.json", {"machine": self.graph})
        self.events = []
        self.leased = False

    @contextmanager
    def lease(self):
        self.leased = True
        try:
            yield
        finally:
            self.leased = False

    def compile(self, directory, tool):
        self.assertTrue(self.leased)
        self.assertEqual((directory, tool), (self.directory, "quartus"))
        self.events.append("compile")
        return self.image

    def convert(self, directory, tool, artifact, *, hps_initialization):
        self.assertTrue(self.leased)
        self.assertEqual((directory, tool, artifact), (self.directory, "quartus", self.image))
        self.assertEqual(hps_initialization, "HPS FIRST")
        self.events.append("convert")
        return {"configuration": "HPS FIRST"}

    def build(self, results, *, package=True):
        hps = SimpleNamespace(compile_project=self.compile, linux_configuration_artifacts=self.convert)
        machine = SimpleNamespace(RECORD="machine", quartus_lease=self.lease)
        with patch.object(generate, "verify", side_effect=results) as verify:
            result = generate.compile_checked(self.root, "quartus", None, hps, None, machine, None,
                package_build_id="a" * 32 if package else None)
            self.assertEqual(verify.call_count, len(results))
            self.assertEqual(result, self.image)
        self.assertFalse(self.leased)

    def test_diagnostic(self):
        self.build([self.graph] * 2, package=False)
        self.assertEqual(self.events, ["compile"])
        self.assertFalse(self.receipt.exists())

    def test_package(self):
        self.build([self.graph] * 3)
        self.assertEqual(self.events, ["compile", "convert"])
        record = json.loads(self.receipt.read_text())
        self.assertEqual(record["configuration"], "HPS FIRST")
        self.assertEqual(record["build_id"], "a" * 32)
        for name in ("generation", "inputs"):
            self.assertEqual(record[name + "_sha256"], generate.digest(self.directory / (name + ".json")))
        self.assertFalse(record["production_admission"])
        self.assertFalse(record["hardware_acceptance"])

    def test_project_changes(self):
        for i in range(3):
            with self.subTest(step=i):
                self.events.clear()
                with self.assertRaisesRegex(ValueError, "changed after generation"):
                    self.build([self.graph] * i + [{}])
                self.assertEqual(self.events, ["compile", "convert"][:i])
                self.assertFalse(self.leased)
                self.assertFalse(self.receipt.exists())
