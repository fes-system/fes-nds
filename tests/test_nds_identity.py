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
        board = assembly.MODULE + "/boards/de25nano/"
        self.assertNotIn(board + "zx81-hps/build.py", captured)
        for name in ("machine/board.py", "shared-rtl/fes_de25_computer_transport.v",
                     "shared-rtl/generated/fes_de25_computer.vh"):
            source = board + name
            self.assertEqual(captured[source], (fes / source).read_bytes())
        table = machine_findings.bases("fes.nds")
        inputs = {path: hashlib.sha256(captured[assembly.MODULE + "/" + path]).hexdigest()
                  for path in (*table.SOURCES, table.TABLE)}
        bound = machine_findings.sources({"source_inputs": inputs}, table)
        self.assertEqual(bound["boards/de25nano/nds/nds_emif.sv"],
                         nds_bank.PINNED["fes_fpga_ddr/nds_emif.sv"])
        # The guest enable checks the tick, firmware and GX waits in nds_system.
        changed = inputs | {"cores/fes-nds/rtl/nds_system.sv": "0" * 64}
        with self.assertRaisesRegex(machine_findings.BuildError, "nds_system"):
            machine_findings.sources({"source_inputs": changed}, table)
        # Bind the grant history and both AXI write handshakes.
        for path in ("boards/de25nano/nds/nds_session.sv", "cores/fes-nds/rtl/nds_loader.sv"):
            changed = inputs | {path: "0" * 64}
            with self.subTest(path=path), self.assertRaisesRegex(machine_findings.BuildError, path):
                machine_findings.sources({"source_inputs": changed}, table)
        # Both backing reset terms depend on the receiving controller.
        changed = inputs | {"cores/fes-nds/rtl/nds_backing.sv": "0" * 64}
        with self.assertRaisesRegex(machine_findings.BuildError, "nds_backing"):
            machine_findings.sources({"source_inputs": changed}, table)

    def test_endpoint_tension_variants(self):
        bases = machine_findings.bases("fes.nds").BASES
        prefix = "soc_inst|subsys_periph|fes_scanout|fes_scanout|session|"

        def review(node, root=prefix):
            report = ("; TMC-20602 - Endpoint tension ; Low ; 1 ;\n"
                      "Status: Failed\n; TMC-20602 - Endpoint tension ;\n"
                      f"; Register Name ; Waived ;\n; {root}{node} ; ;\n")
            return machine_findings.review(report, "", bases)

        site = "BLOCK_INPUT_MUX_PASSTHROUGH_X113_Y22_N0_I3_dff"
        bank = "fpga_ddr|bank|port_reset|"
        result, = review("sync_regs[1]~" + site, bank)
        self.assertEqual(result["violations"], 1)
        for node in ("sync_regs[0]~" + site, "sync_regs[1]~DUPLICATE_" + site, "sync_regs[1]~" + site + "_q"):
            with self.subTest(node=node), self.assertRaisesRegex(machine_findings.BuildError, "matches 0 bases"):
                review(node, bank)

        phase = "loader|guest|machine|phase"
        for node in ("port|stopping~BLOCK_INPUT_MUX_PASSTHROUGH_X95_Y14_N0_I61_dff",
                     "port|host_writedata[0]~BLOCK_INPUT_MUX_PASSTHROUGH_X70_Y14_N0_I73_dff",
                     "port|stopping~C4_X99_Y11_N0_I21_dff",
                     "port|stopping~C8_X94_Y23_N0_I0_dff",
                     "fraction[17]~DUPLICATE_BLOCK_INPUT_MUX_PASSTHROUGH_X98_Y36_N0_I28_dff",
                     "fraction[18]~BLOCK_INPUT_MUX_PASSTHROUGH_X98_Y36_N0_I29_dff",
                     "fraction[19]~BLOCK_INPUT_MUX_PASSTHROUGH_X98_Y36_N0_I27_dff",
                     "fraction[21]~DUPLICATE_BLOCK_INPUT_MUX_PASSTHROUGH_X98_Y36_N0_I36_dff",
                     "fraction[24]~DUPLICATE_BLOCK_INPUT_MUX_PASSTHROUGH_X98_Y36_N0_I35_dff",
                     "fraction[25]~DUPLICATE_C4_X100_Y36_N0_I35_dff",
                     "port|stopping~R6_X84_Y20_N0_I0_dff",
                     "fraction[16]~DUPLICATE_BLOCK_INPUT_MUX_PASSTHROUGH_X117_Y35_N0_I29_dff",
                     "fraction[17]~DUPLICATE_BLOCK_INPUT_MUX_PASSTHROUGH_X117_Y35_N0_I24_dff",
                     "fraction[18]~BLOCK_INPUT_MUX_PASSTHROUGH_X117_Y35_N0_I27_dff",
                     "fraction[19]~BLOCK_INPUT_MUX_PASSTHROUGH_X117_Y35_N0_I26_dff",
                     "port|stopping~DUPLICATE_C4_X90_Y31_N0_I1_dff",
                     "loader|backing_reset~0_" + site,
                     "loader|backing_reset~0xsyn_BLOCK_INPUT_MUX_PASSTHROUGH_X90_Y17_N0_I5_dff",
                     "loader|backing_reset~0xsyn_BLOCK_INPUT_MUX_PASSTHROUGH_X90_Y17_N0_I16_dff",
                     "loader|stop~1_BLOCK_INPUT_MUX_PASSTHROUGH_X88_Y15_N0_I14_dff",
                     "LessThan_0~1_" + site, "fraction[15]~DUPLICATE_" + site,
                     "fraction[2]~BLOCK_INPUT_MUX_PASSTHROUGH_X100_Y32_N0_I27_dff",
                     "fraction[3]~DUPLICATE_BLOCK_INPUT_MUX_PASSTHROUGH_X100_Y32_N0_I26_dff",
                     "fraction[4]~" + site, "fraction[6]~" + site,
                     "fraction[7]~" + site, "fraction[9]~" + site,
                     "fraction[3]~" + site, "fraction[8]~" + site,
                     "fraction[5]~BLOCK_INPUT_MUX_PASSTHROUGH_X88_Y40_N0_I52_dff",
                     "fraction[5]~DUPLICATE_" + site,
                     "fraction[9]~DUPLICATE_BLOCK_INPUT_MUX_PASSTHROUGH_X88_Y40_N0_I49_dff",
                     "fraction[12]~DUPLICATE_" + site, "fraction[13]~" + site, "fraction[14]~" + site,
                     "fraction[15]~" + site, "fraction[24]~" + site,
                     "LessThan_0~1_BLOCK_INPUT_MUX_PASSTHROUGH_X118_Y29_N0_I57_dff",
                     "LessThan_0~2_BLOCK_INPUT_MUX_PASSTHROUGH_X112_Y16_N0_I37_dff",
                     "LessThan_0~3_C8_X95_Y28_N0_I1_dff",
                     "LessThan_0~3xsyn_R12_X94_Y9_N0_I5_dff",
                     "fraction[25]~BLOCK_INPUT_MUX_PASSTHROUGH_X98_Y36_N0_I64_dff",
                     "fraction[25]~DUPLICATE_BLOCK_INPUT_MUX_PASSTHROUGH_X94_Y40_N0_I78_dff",
                     "fraction[25]~DUPLICATE_BLOCK_INPUT_MUX_PASSTHROUGH_X93_Y40_N0_I12_dff",
                     "LessThan_0~3_" + site, "LessThan_0~4_" + site,
                     "LessThan_0~6_BLOCK_INPUT_MUX_PASSTHROUGH_X113_Y22_N0_I61_dff",
                     "LessThan_0~5_BLOCK_INPUT_MUX_PASSTHROUGH_X108_Y17_N0_I57_dff",
                     "fraction[26]~BLOCK_INPUT_MUX_PASSTHROUGH_X108_Y17_N0_I61_dff",
                     "LessThan_0~1xsyn_BLOCK_INPUT_MUX_PASSTHROUGH_X79_Y40_N0_I49_dff",
                     "loader|stop~1_BLOCK_INPUT_MUX_PASSTHROUGH_X96_Y15_N0_I75_dff",
                     "loader|i1561~4_C4_X80_Y21_N0_I34_dff",
                     "loader|i1562~0_BLOCK_INPUT_MUX_PASSTHROUGH_X84_Y25_N0_I79_dff",
                     "loader|i1562~1_BLOCK_INPUT_MUX_PASSTHROUGH_X84_Y25_N0_I76_dff",
                     "loader|i1561~4_R12_X83_Y10_N0_I0_dff",
                     "loader|i1562~0_BLOCK_INPUT_MUX_PASSTHROUGH_X94_Y26_N0_I56_dff",
                     "loader|i1562~1_BLOCK_INPUT_MUX_PASSTHROUGH_X94_Y26_N0_I60_dff",
                     "LessThan_0~3xsyn_BLOCK_INPUT_MUX_PASSTHROUGH_X102_Y7_N0_I66_dff",
                     "fraction[21]~BLOCK_INPUT_MUX_PASSTHROUGH_X105_Y10_N0_I60_dff",
                     "fraction[20]~BLOCK_INPUT_MUX_PASSTHROUGH_X83_Y41_N0_I41_dff",
                     "fraction[23]~BLOCK_INPUT_MUX_PASSTHROUGH_X83_Y41_N0_I44_dff",
                     "loader|guest|guest_ce~0xsyn_BLOCK_INPUT_MUX_PASSTHROUGH_X72_Y21_N0_I42_dff",
                     "loader|guest|machine|phase~BLOCK_INPUT_MUX_PASSTHROUGH_X72_Y21_N0_I40_dff",
                     "loader|guest|machine|i22~BLOCK_INPUT_MUX_PASSTHROUGH_X62_Y26_N0_I11_dff",
                     "loader|guest|machine|i22~BLOCK_INPUT_MUX_PASSTHROUGH_X62_Y26_N0_I79_dff",
                     "fraction[21]~C4_X94_Y11_N0_I0_dff", "fraction[14]~C4_X94_Y11_N0_I8_dff",
                     "fraction[22]~BLOCK_INPUT_MUX_PASSTHROUGH_X108_Y7_N0_I4_dff",
                     "fraction[13]~R6_X103_Y7_N0_I12_dff", "fraction[14]~R6_X103_Y7_N0_I14_dff",
                     "fraction[15]~R4_X103_Y7_N0_I18_dff",
                     phase, phase + "~DUPLICATE"):
            with self.subTest(node=node):
                result, = review(node)
                self.assertEqual(result["violations"], 1)
        for node in ("port|pause~" + site, "port|stopping~" + site + "~DUPLICATE",
                     "port|host_writedata[1]~BLOCK_INPUT_MUX_PASSTHROUGH_X70_Y14_N0_I73_dff",
                     "port|host_writedata[0]~BLOCK_INPUT_MUX_PASSTHROUGH_X70_Y14_N0_I72_dff",
                     "port|host_writedata[0]",
                     "loader|guest|machine|i19~" + site, "loader|guest|machine|i19",
                     "loader|guest|machine|i19~" + site + "~DUPLICATE",
                     "loader|guest|i19~" + site, "fraction[25]~DUPLICATE_" + site + "_q",
                     "fraction[24]~DUPLICATE_" + site, "fraction[26]~DUPLICATE_" + site, "fraction[27]~" + site,
                     "port|stopping~C5_X99_Y11_N0_I21_dff", "port|pause~C4_X99_Y11_N0_I21_dff",
                     "port|stopping~C4_X99_Y11_N0_I21_dff~DUPLICATE", "stopping~C4_X99_Y11_N0_I21_dff",
                     "port|stopping~C8_X94_Y23_N0_I1_dff",
                     "port|pause~C4_X87_Y32_N0_I31_dff",
                     "fraction[7]~DUPLICATE_BLOCK_INPUT_MUX_PASSTHROUGH_X83_Y39_N0_I59_dff",
                     "fraction[8]~DUPLICATE_BLOCK_INPUT_MUX_PASSTHROUGH_X83_Y39_N0_I49_dff",
                     "fraction[11]~DUPLICATE_BLOCK_INPUT_MUX_PASSTHROUGH_X83_Y39_N0_I52_dff",
                     "fraction[17]~BLOCK_INPUT_MUX_PASSTHROUGH_X98_Y36_N0_I28_dff",
                     "fraction[18]~DUPLICATE_BLOCK_INPUT_MUX_PASSTHROUGH_X98_Y36_N0_I29_dff",
                     "fraction[19]~BLOCK_INPUT_MUX_PASSTHROUGH_X98_Y36_N0_I29_dff",
                     "fraction[21]~DUPLICATE_BLOCK_INPUT_MUX_PASSTHROUGH_X98_Y36_N0_I35_dff",
                     "fraction[24]~DUPLICATE_BLOCK_INPUT_MUX_PASSTHROUGH_X99_Y36_N0_I35_dff",
                     "fraction[25]~DUPLICATE_C4_X100_Y35_N0_I35_dff",
                     "fraction[25]~C4_X100_Y36_N0_I35_dff",
                     "fraction[25]~DUPLICATE_R4_X100_Y36_N0_I35_dff",
                     "fraction[25]~DUPLICATE_C4_X100_Y36_N0_I35_dff~DUPLICATE",
                     "port|stopping~DUPLICATE_C4_X90_Y30_N0_I1_dff",
                     "port|stopping~DUPLICATE_R4_X90_Y31_N0_I1_dff",
                     "port|stopping~DUPLICATE_C4_X90_Y31_N0_I2_dff",
                     "port|pause~DUPLICATE_C4_X90_Y31_N0_I1_dff",
                     "port|stopping~DUPLICATE_C4_X90_Y31_N0_I1_dff~DUPLICATE",
                     "port|stopping~R4_X84_Y20_N0_I0_dff",
                     "port|stopping~R6_X84_Y21_N0_I0_dff",
                     "port|pause~R6_X84_Y20_N0_I0_dff",
                     "fraction[16]~BLOCK_INPUT_MUX_PASSTHROUGH_X117_Y35_N0_I29_dff",
                     "fraction[17]~DUPLICATE_BLOCK_INPUT_MUX_PASSTHROUGH_X117_Y35_N0_I29_dff",
                     "fraction[18]~BLOCK_INPUT_MUX_PASSTHROUGH_X117_Y35_N0_I26_dff",
                     "fraction[19]~DUPLICATE_BLOCK_INPUT_MUX_PASSTHROUGH_X117_Y35_N0_I26_dff",
                     "port|stopping~C8_X94_Y22_N0_I0_dff",
                     "port|pause~C8_X94_Y23_N0_I0_dff",
                     "port|stopping~C9_X94_Y23_N0_I0_dff",
                     "port|stopping~C8_X94_Y23_N0_I0_dff~DUPLICATE",
                     "loader|guest|machine|bus_ce", "loader|guest|machine|bus_ce~" + site,
                     "loader|backing_reset~1xsyn_" + site, "loader|backing_reset~0xsyn_" + site + "_q",
                     "loader|guest|backing_reset~0xsyn_" + site, "loader|backing_reset~0xsyn",
                     "loader|backing_reset~1_" + site, "loader|guest|backing_reset~0_" + site,
                     "LessThan_0~1xsyn_" + site + "_q", "fraction[14]~DUPLICATE_" + site,
                     "fraction[1]~" + site, "fraction[4]~DUPLICATE_" + site,
                     "fraction[8]~DUPLICATE_" + site, "fraction[2]~DUPLICATE_" + site,
                     "fraction[5]~DUPLICATE_" + site + "_q", "fraction[9]~DUPLICATE_" + site + "_q",
                     "fraction[3]~DUPLICATE_" + site + "_q", "fraction[7]~C4_X94_Y11_N0_I0_dff",
                     "fraction[13]~DUPLICATE_" + site, "fraction[16]~" + site,
                     "LessThan_0~0_" + site, "LessThan_0~2xsyn_" + site,
                     "LessThan_0~2_" + site + "_q", "LessThan_0~2_C8_X112_Y16_N0_I37_dff",
                     "LessThan_0~4_C8_X95_Y28_N0_I1_dff", "LessThan_0~3_C4_X95_Y28_N0_I1_dff",
                     "LessThan_0~3_C8_X95_Y28_N0_I1_dff~DUPLICATE",
                     "loader|i1561~3_C4_X80_Y21_N0_I34_dff",
                     "loader|i1561~4_C4_X80_Y22_N0_I34_dff",
                     "loader|i1561~4_R4_X80_Y21_N0_I34_dff",
                     "loader|i1562~0_BLOCK_INPUT_MUX_PASSTHROUGH_X84_Y25_N0_I76_dff",
                     "loader|i1562~1_BLOCK_INPUT_MUX_PASSTHROUGH_X84_Y25_N0_I79_dff",
                     "loader|i1563~0_BLOCK_INPUT_MUX_PASSTHROUGH_X84_Y25_N0_I79_dff",
                     "loader|i1562~1_BLOCK_INPUT_MUX_PASSTHROUGH_X84_Y25_N0_I76_dff~DUPLICATE",
                     "loader|i1561~3_R12_X83_Y10_N0_I0_dff",
                     "loader|i1561~4_R12_X83_Y11_N0_I0_dff",
                     "loader|i1561~4_R4_X83_Y10_N0_I0_dff",
                     "loader|i1562~0_BLOCK_INPUT_MUX_PASSTHROUGH_X94_Y26_N0_I60_dff",
                     "loader|i1562~1_BLOCK_INPUT_MUX_PASSTHROUGH_X94_Y26_N0_I56_dff",
                     "loader|i1563~0_BLOCK_INPUT_MUX_PASSTHROUGH_X94_Y26_N0_I56_dff",
                     "loader|i1562~1_BLOCK_INPUT_MUX_PASSTHROUGH_X94_Y26_N0_I60_dff~DUPLICATE",
                     "LessThan_0~2xsyn_R12_X94_Y9_N0_I5_dff",
                     "LessThan_0~3xsyn_R4_X94_Y9_N0_I5_dff",
                     "LessThan_0~3xsyn_R12_X94_Y9_N0_I6_dff",
                     "LessThan_0~3xsyn_R12_X94_Y9_N0_I5_dff~DUPLICATE",
                     "loader|stop~0_" + site, "loader|stop~2_" + site,
                     "loader|stop~1_" + site + "_q", "port|stop~1_" + site,
                     "LessThan_0~7_" + site, "LessThan_1~4_" + site,
                     "LessThan_0~6_" + site.replace("_N0", ""),
                     "LessThan_0~4xsyn_" + site, "fraction[23]~" + site + "_q",
                     "loader|guest|guest_ce~0_BLOCK_INPUT_MUX_PASSTHROUGH_X72_Y21_N0_I42_dff",
                     "loader|guest|guest_ce~0xsyn_BLOCK_INPUT_MUX_PASSTHROUGH_X72_Y21_N0_I40_dff",
                     "loader|guest|guest_ce~0xsyn_BLOCK_INPUT_MUX_PASSTHROUGH_X71_Y21_N0_I42_dff",
                     "loader|guest|ce~0xsyn_BLOCK_INPUT_MUX_PASSTHROUGH_X72_Y21_N0_I42_dff",
                     "loader|guest|machine|phase~BLOCK_INPUT_MUX_PASSTHROUGH_X72_Y21_N0_I42_dff",
                     "loader|guest|machine|phase~BLOCK_INPUT_MUX_PASSTHROUGH_X72_Y20_N0_I40_dff",
                     "loader|guest|phase~BLOCK_INPUT_MUX_PASSTHROUGH_X72_Y21_N0_I40_dff",
                     "loader|guest|machine|phase~BLOCK_INPUT_MUX_PASSTHROUGH_X72_Y21_N0_I40_dff~DUPLICATE",
                     "loader|guest|machine|i22~BLOCK_INPUT_MUX_PASSTHROUGH_X62_Y26_N0_I10_dff",
                     "loader|guest|machine|i23~BLOCK_INPUT_MUX_PASSTHROUGH_X62_Y26_N0_I11_dff",
                     "loader|guest|machine|i22~BLOCK_INPUT_MUX_PASSTHROUGH_X62_Y25_N0_I11_dff",
                     "fraction[20]~DUPLICATE_" + site, "fraction[21]~DUPLICATE_" + site,
                     "fraction[21]~" + site + "_q", "fraction[20]~C4_X94_Y11_N0_I0_dff",
                     "fraction[15]~C4_X94_Y11_N0_I8_dff", "fraction[14]~C5_X94_Y11_N0_I8_dff",
                     "fraction[21]~C4_X94_Y11_N0_I0_dff~DUPLICATE",
                     "fraction[15]~R6_X103_Y7_N0_I18_dff", "fraction[12]~R6_X103_Y7_N0_I12_dff",
                     "fraction[13]~R6_X103_Y7_N0_I12_dff~DUPLICATE", "fraction[14]~R6_X103_Y7_I14_dff",
                     phase + "~DUPLICATE1", "machine|phase~DUPLICATE"):
            with self.subTest(node=node), self.assertRaisesRegex(machine_findings.BuildError, "matches 0 bases"):
                review(node)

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
