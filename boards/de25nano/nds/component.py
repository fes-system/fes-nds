# SPDX-License-Identifier: GPL-3.0-or-later
"""Stage the DS peripheral for the FES DE25 minimal scanout project."""
from pathlib import Path
import re
import runpy
import shutil
import subprocess

HERE = Path(__file__).resolve().parent
COMPUTER_BASE = 0x10300
COMPONENT = "fes_de25_nds"
SHELL = "sources/misteross/boards/de25nano/"
LOADER_HEADER = SHELL + "shared-rtl/generated/fes_de25_nds_loader.vh"


def control_headers(fes):
    window = SHELL + "shared-rtl/generated/fes_de25_hps_window.vh"
    return {name: (fes / name).read_bytes() for name in (window, LOADER_HEADER)}


def loader_offset(sources):
    """Use the same generated address for the platform and the native host."""
    text = sources[LOADER_HEADER].decode()

    def value(name):
        matches = re.findall(rf"^`define FES_DE25_NDS_LOADER_{name} 32'h([0-9a-f]{{8}})$", text, re.M)
        if len(matches) != 1:
            raise ValueError(f"missing DS loader constant {name}")
        return int(matches[0], 16)

    offset = value("PERIPHERAL_OFFSET")
    if value("SPAN") != 64 or offset % 64:
        raise ValueError("DS loader requires an aligned 64-byte register page")
    return offset



def fileset(fes, core):
    """Use exactly the session RTL, including the reset-aware window guard."""
    board = fes / SHELL
    # Enumerate without building or trusting the simulator's generated guard.
    # The package closure can only name tracked sources.
    guard = "build/fes_hps_ddr_guard.v"
    names = subprocess.check_output(
        ["make", "--no-print-directory", "-s", "-o", guard, "session-sources", f"FES_ROOT={fes}"],
        cwd=core, text=True).splitlines()
    if names.count(guard) != 1:
        raise ValueError("unexpected DS session guard")
    common = fes / "sources/misteross/cores/fes-common"
    sources = [common / "rtl/fes_hps_ddr_guard.v" if name == guard else core / name for name in names]
    sources += [common / "rtl/fes_display_cdc.v",
                board / "shared-rtl/fes_computer_mailbox.v",
                board / "shared-rtl/fes_menu_control.v",
                board / "zx81-hps/generated/fes_de25_computer.vh",
                board / "scanout/fes_de25_min_session_display.v",
                board / "scanout/fes_de25_min_scanout.v",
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
        # Match the FES board build. These .v files use SystemVerilog
        # sized casts and typed parameters, even in a Verilog fileset.
        kind = kinds[path.suffix]
        if name in ("fes_computer_mailbox.v", "fes_menu_control.v", "fes_de25_min_session_display.v"):
            kind = "SYSTEM_VERILOG"
        selected[name] = (kind, path)
    # The shared mailbox and display include these generated files by basename.
    for name in ("fes_computer.vh", "fes_application.vh", "fes_display_plane.vh"):
        selected[name] = ("VERILOG_INCLUDE", common / "generated" / name)
    # Keep the complete source in the identity. The staged RTL contains
    # only the standard machine transport selected from that file.
    selected["fes_de25_computer_transport.v"] = ("VERILOG", board / "zx81-hps/fes_de25_computer.v")
    return selected


def pcm_storage(content):
    # The 64 x 128 PCM2 buffer costs four M20Ks on this board. Keep the
    # shared writer and both banks intact, changing only the DS RAM hint.
    bank = b'(* ramstyle = "M20K, no_rw_check" *) reg [127:0] data [0:63];'
    return replace_once(content, bank, bank.replace(b"M20K", b"MLAB"))


def stage_component(fes, core, local):
    files = fileset(fes, core)
    board = fes / SHELL
    transport = runpy.run_path(str(board / "machine/transport.py"))["transport"]
    script = []
    for name, (kind, path) in sorted(files.items()):
        dest = local / name
        dest.parent.mkdir(parents=True, exist_ok=True)
        content = path.read_bytes()
        if name == "fes_de25_computer_transport.v":
            content = transport(content)[0]
        if name == "fes_de25_pcm_capture.v":
            content = pcm_storage(content)
        if name == "fes_hps_ddr_guard.v":
            derive = runpy.run_path(str(board / "pc386/derive.py"))
            content = derive["retarget_window_guard"](content)[0]
        if dest.exists():
            if dest.read_bytes() != content:
                raise ValueError(f"mismatched shared source {name}")
        else:
            dest.write_bytes(content)
        script.append(f"add_fileset_file {name} {kind} PATH {name}\n")
    rtl = COMPONENT + ".sv"
    shutil.copyfile(HERE / rtl, local / rtl)
    # Platform Designer evaluates a component in its own Tcl context.
    # Keep the whole fileset in the descriptor so catalog discovery never
    # depends on the working directory or a second Tcl interpreter.
    descriptor = COMPONENT + "_hw.tcl"
    text = replace_once((HERE / descriptor).read_text(), "# @NDS_FILESET@\n", "".join(script))
    (local / descriptor).write_text(text)


def replace_once(text, before, after):
    if text.count(before) != 1:
        raise ValueError(f"expected exactly one {before!r}")
    return text.replace(before, after)


def integrate(script, machine, sources):
    """Transform the existing scanout integration after its platform checks."""
    offset = machine.window_offset(sources)
    base = loader_offset(sources)
    if min(abs(offset - base), abs(offset - COMPUTER_BASE), abs(base - COMPUTER_BASE)) < 64:
        raise ValueError("DS host resources overlap")
    old = "add_instance fes_scanout fes_de25_min_scanout 1.0"
    script = replace_once(script, old, f"add_instance fes_scanout {COMPONENT} 1.0")
    # Keep the qualified FIFO geometry and response path. The DS and
    # F2SDRAM share periph_clk so neither end needs a new machine PLL.
    bridge = machine.window_script(offset)
    bridge = replace_once(bridge, "fes_machine_clk.out_clk fes_win_cdc.s0_clk",
                          "periph_clk.out_clk fes_win_cdc.s0_clk")
    loader = ("add_connection periph_rst_in.out_reset fes_scanout.system_reset\n"
              "add_connection pb_cpu_0.m0 fes_scanout.computer\n"
              f"set_connection_parameter_value pb_cpu_0.m0/fes_scanout.computer baseAddress {COMPUTER_BASE:#x}\n"
              "add_connection pb_cpu_0.m0 fes_scanout.loader\n"
              f"set_connection_parameter_value pb_cpu_0.m0/fes_scanout.loader baseAddress {base:#x}\n")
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
