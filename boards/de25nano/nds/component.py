# SPDX-License-Identifier: GPL-3.0-or-later
"""Stage the DS peripheral for the FES DE25 minimal scanout project."""
from pathlib import Path
import re
import shutil
import subprocess

HERE = Path(__file__).resolve().parent
LOADER_BASE = 0x10800
COMPONENT = "fes_de25_nds"
SHELL = "sources/misteross/boards/de25nano/"


def fileset(fes, core):
    """Use exactly the session RTL, including the reset-aware window guard."""
    board = fes / SHELL
    names = subprocess.check_output(
        ["make", "--no-print-directory", "-s", "session-sources", f"FES_ROOT={fes}"],
        cwd=core, text=True).splitlines()
    sources = [core / name for name in names]
    sources += [board / "scanout/fes_de25_min_scanout.v",
                board / "scanout/generated/fes_de25_scanout.vh"]
    kinds = {".sv": "SYSTEM_VERILOG", ".v": "VERILOG", ".vh": "VERILOG_INCLUDE"}
    selected = {}
    for path in sources:
        name = path.name
        if not re.fullmatch(r"[a-zA-Z0-9_]+\.(?:sv|v|vh)", name):
            raise ValueError(f"invalid DS input {path}")
        if path.suffix == ".vh":
            if path.parent.name != "generated":
                raise ValueError(f"unexpected DS include {path}")
            name = "generated/" + name
        if name in selected or not path.is_file():
            raise ValueError(f"duplicate or missing DS input {path}")
        selected[name] = (kinds[path.suffix], path)
    return selected


def stage_component(fes, core, local):
    files = fileset(fes, core)
    script = []
    for name, (kind, path) in sorted(files.items()):
        dest = local / name
        dest.parent.mkdir(parents=True, exist_ok=True)
        if dest.exists():
            if dest.read_bytes() != path.read_bytes():
                raise ValueError(f"mismatched shared source {name}")
        else:
            shutil.copyfile(path, dest)
        script.append(f"add_fileset_file {name} {kind} PATH {name}\n")
    for suffix in (".sv", "_hw.tcl"):
        shutil.copyfile(HERE / (COMPONENT + suffix), local / (COMPONENT + suffix))
    (local / "nds_files.tcl").write_text("".join(script))


def replace_once(text, before, after):
    if text.count(before) != 1:
        raise ValueError(f"expected exactly one {before!r}")
    return text.replace(before, after)


def integrate(script, machine, sources):
    """Transform the existing scanout integration after its platform checks."""
    offset = machine.window_offset(sources)
    if abs(offset - LOADER_BASE) < 64:
        raise ValueError("DS loader and capture window overlap")
    old = "add_instance fes_scanout fes_de25_min_scanout 1.0"
    script = replace_once(script, old, f"add_instance fes_scanout {COMPONENT} 1.0")
    # Keep the qualified FIFO geometry and response path. The DS and
    # F2SDRAM share periph_clk so neither end needs a new machine PLL.
    bridge = machine.window_script(offset)
    bridge = replace_once(bridge, "fes_machine_clk.out_clk fes_win_cdc.s0_clk",
                          "periph_clk.out_clk fes_win_cdc.s0_clk")
    loader = ("add_connection periph_rst_in.out_reset fes_scanout.system_reset\n"
              "add_connection pb_cpu_0.m0 fes_scanout.loader\n"
              f"set_connection_parameter_value pb_cpu_0.m0/fes_scanout.loader baseAddress {LOADER_BASE:#x}\n")
    child = top = ""
    for name in ("audio", "fpga_ddr"):
        port = "fes_scanout_" + name
        common = f"add_interface {port} conduit end\nset_interface_property {port} EXPORT_OF "
        child += f"{common}fes_scanout.{name}\n"
        top += f"{common}subsys_periph.{port}\n"
    child_anchor = "add_interface fes_scanout_mem avalon start\n"
    top_anchor = ("add_interface fes_scanout_video conduit end\n"
                  "set_interface_property fes_scanout_video EXPORT_OF subsys_periph.fes_scanout_video\n")
    script = replace_once(script, child_anchor, loader + child + bridge + child_anchor)
    return replace_once(script, top_anchor, top_anchor + top + machine.WINDOW_TOP)
