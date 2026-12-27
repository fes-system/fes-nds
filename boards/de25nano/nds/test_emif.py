# SPDX-License-Identifier: GPL-3.0-or-later
"""Exercise the derivation against the same FES source used for the build."""
import hashlib
from pathlib import Path
import sys
import unittest

from emif import derive


class BoardDerivation(unittest.TestCase):
    def test_provenance(self):
        output = derive(self.source)
        self.assertIn(hashlib.sha256(self.source).hexdigest(), output)
        self.assertEqual(output.count("module nds_emif_board ("), 1)
        self.assertIn(".fabric100_clk(ddram_clk), .control50_clk(clock50)", output)
        self.assertIn(".reset_reset_n(port_reset_n)", output)
        self.assertIn(".clk(ddram_clk), .ninit_done(ninit_done), .pll_locked(1'b1)", output)
        self.assertIn(".emif_lpddr4b_s0_axi4lite_reset_n_reset_n(cal_reset_n)", output)

    def test_interface_drift(self):
        for anchor in (b"module fes_mister_lpddr_board (", b"    wire port_reset_n;\n",
                       b"    wire [31:0] cal_rdata;",
                       b"    wire [1:0] unused_bresp, unused_rresp;\n    wire unused_rlast;\n",
                       b".emif_lpddr4b_s0_axi4_rresp(unused_rresp)",
                       b".emif_lpddr4b_s0_axi4_bresp(unused_bresp)",
                       b".emif_lpddr4b_s0_axi4_rlast(unused_rlast)",
                       b".emif_lpddr4b_s0_axi4lite_rresp()", b".rdata_calibrated(cal_rdata[0])"):
            with self.subTest(anchor=anchor):
                for replacement in (b"", anchor + anchor):
                    with self.assertRaises(ValueError):
                        derive(self.source.replace(anchor, replacement))


if __name__ == "__main__":
    BoardDerivation.source = Path(sys.argv.pop(1)).read_bytes()
    unittest.main()
