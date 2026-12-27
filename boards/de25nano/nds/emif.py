# SPDX-License-Identifier: GPL-3.0-or-later
"""Expose the DS session's AXI responses on the shared DE25 Bank B wrapper."""
import argparse
import hashlib
from pathlib import Path


def derive(source: bytes) -> str:
    """Keep the pinned shell's EMIF pinout, configuration and clock wiring."""
    text = source.decode("utf-8")

    def replace(before: str, after: str) -> None:
        nonlocal text
        if text.count(before) != 1:
            raise ValueError(f"expected exactly one DE25 Bank B anchor {before!r}")
        text = text.replace(before, after)

    digest = hashlib.sha256(source).hexdigest()
    replace("module fes_mister_lpddr_board (",
            f"// Derived by emif.py from fes_mister_lpddr_board.v (SHA-256 {digest}).\n"
            "module nds_emif_board (\n"
            "    output wire         port_reset_n,\n"
            "    output wire [1:0]   bresp, rresp,\n"
            "    output wire         rlast,")
    replace("    wire port_reset_n;\n", "")
    replace("    wire [1:0] unused_bresp, unused_rresp;\n    wire unused_rlast;\n", "")
    for name in ("bresp", "rresp", "rlast"):
        port = f".emif_lpddr4b_s0_axi4_{name}"
        replace(f"{port}(unused_{name})", f"{port}({name})")

    # The shared poller retries a zero status. Only an OKAY read may finish it.
    replace("    wire [31:0] cal_rdata;",
            "    wire [31:0] cal_rdata;\n"
            "    wire [1:0] cal_rresp;\n"
            "    wire cal_ok = (cal_rresp == 2'b00) && cal_rdata[0];\n"
            "    wire unused = &{1'b0,cal_rdata[31:1]};")
    replace(".emif_lpddr4b_s0_axi4lite_rresp()", ".emif_lpddr4b_s0_axi4lite_rresp(cal_rresp)")
    replace(".rdata_calibrated(cal_rdata[0])", ".rdata_calibrated(cal_ok)")
    return text


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("source", type=Path, help="FES mister_shell/fes_mister_lpddr_board.v")
    parser.add_argument("output", type=Path, help="generated nds_emif_board.v")
    args = parser.parse_args()
    if args.source.resolve() == args.output.resolve():
        parser.error("use a separate generated output")
    args.output.write_text(derive(args.source.read_bytes()), encoding="utf-8")
