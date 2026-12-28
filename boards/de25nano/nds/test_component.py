# SPDX-License-Identifier: GPL-3.0-or-later
"""Check descriptor pins and wiring against RTL and the FES platform recipe."""
from pathlib import Path
import importlib.util
import json
import subprocess
import sys
import tempfile
import component as c


def check_ports(stage):
    descriptor = c.COMPONENT + "_hw.tcl"
    text = (stage / descriptor).read_text()
    assert "source " not in text and "@NDS_FILESET@" not in text
    trace = subprocess.check_output(["tclsh", c.HERE / "contract.tcl", descriptor],
                                    text=True, cwd=stage)
    ports, interfaces, selected, properties = {}, {}, set(), {}
    for line in trace.splitlines():
        op, *args = line.split("\t")
        if op == "add_fileset_file":
            name, kind, loc, path, *rest = args
            assert name == path and name not in selected and loc == "PATH" and (stage / path).is_file()
            if name in {"fes_menu_control.v", "fes_computer_mailbox.v", "fes_de25_min_session_display.v"}:
                assert kind == "SYSTEM_VERILOG", name
            if "TOP_LEVEL_FILE" in rest:
                assert name == c.COMPONENT + ".sv"
            selected.add(name)
        elif op == "add_interface":
            name, kind, role = args
            assert name not in interfaces
            interfaces[name] = (kind, role)
        elif op == "set_interface_property":
            name, key, value = args
            assert name in interfaces
            properties[name, key] = value
        elif op == "add_interface_port":
            interface, pin, role, direction, width = args
            assert interface in interfaces and pin not in ports
            ports[pin] = (direction.lower(), int(width))
    subprocess.run(["yosys", "-q", "-p",
                    f"read_verilog -sv -lib {c.COMPONENT}.sv; write_json ports.json"],
                   cwd=stage, check=True, timeout=30)
    raw = json.loads((stage / "ports.json").read_text())["modules"][c.COMPONENT]["ports"]
    rtl = {name: (p["direction"], len(p["bits"])) for name, p in raw.items()}
    if rtl != ports:
        raise ValueError(f"mismatched ports {rtl.items() ^ ports.items()}")
    for port, span, domain in (("computer", 32, "system_reset"), ("loader", 64, "system_reset"), ("window", 64, "machine_reset"), ("avs", 128, "reset")):
        assert properties[port, "explicitAddressSpan"] == str(span)
        assert properties[port, "addressUnits"] == "SYMBOLS"
        assert properties[port, "associatedReset"] == domain
    for port in ("window", "win", "computer", "loader", "avs", "avm", "audio", "fpga_ddr"):
        assert properties[port, "associatedClock"] == "clk_sys"
    assert properties["win", "associatedReset"] == "machine_reset"
    assert ports["win_writeresponsevalid"] == ("input", 1)
    assert ports["axi_rdata"] == ("input", 256) and ports["axi_wstrb"] == ("output", 32)
    assert ports["axi_bresp"] == ports["axi_rresp"] == ("input", 2)
    assert not any("emif" in n or "_tb" in n for n in selected)
    print(f"PASS {len(ports)} RTL pins, {len(interfaces)} interfaces, {len(selected)} component inputs")
    return selected


def check_pcm(fes, stage):
    name = "fes_de25_pcm_capture.v"
    original = (fes / c.SHELL / "shared-rtl" / name).read_bytes()
    staged = (stage / name).read_bytes()
    hint = b'(* ramstyle = "MLAB, no_rw_check" *) reg [127:0] data [0:63];'
    assert staged.count(hint) == 1
    assert staged.replace(hint, hint.replace(b"MLAB", b"M20K")) == original
    for changed in (original + original, original.replace(b"data [0:63]", b"data [0:31]")):
        try:
            c.pcm_storage(changed)
        except ValueError:
            continue
        raise AssertionError("accepted changed PCM2 storage")
    print("PASS DS-only PCM2 RAM hint and rejection of changed bank layouts")


def check_graph(fes, stage):
    board = fes / c.SHELL
    spec = importlib.util.spec_from_file_location("machine", board / "machine/board.py")
    m = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(m)
    src = c.control_headers(fes)
    assert src[c.LOADER_HEADER] == (stage / "generated/fes_de25_nds_loader.vh").read_bytes()
    # As in the scanout builder, the child is saved before the top connects.
    child = (board / "scanout/integrate_min.tcl").read_text()
    top = ("add_interface fes_scanout_video conduit end\n"
           "set_interface_property fes_scanout_video EXPORT_OF subsys_periph.fes_scanout_video\n")
    text = child + "\n" + top
    script = c.integrate(text, m, src)
    for connection in ("periph_rst_in.out_reset fes_scanout.system_reset",
                       "periph_clk.out_clk fes_win_cdc.s0_clk", "periph_clk.out_clk fes_win_cdc.m0_clk",
                       "fes_scanout_system_reset.out_reset fes_win_cdc.s0_reset",
                       "fes_scanout_system_reset.out_reset fes_win_cdc.m0_reset",
                       "fes_scanout_system_reset.out_reset fes_scanout.reset",
                       "fes_scanout_system_reset.out_reset fes_scanout.machine_reset",
                       "fes_scanout.win fes_win_cdc.s0",
                       "subsys_periph.fes_win_mem subsys_hps.f2sdram_adapter_axi4_sub"):
        assert script.count("add_connection " + connection + "\n") == 1
    assert "fes_machine_clk" not in script
    assert "fes_scanout.window baseAddress 0x10400" in script
    assert "fes_scanout.computer baseAddress 0x10300" in script
    assert "fes_scanout.loader baseAddress 0x10800" in script
    assert "ENABLE_RESPONSE 1" in script
    # Reject a changed slave span or a base overlapping either of the
    # other two control pages, even if the remaining graph is valid.
    for old, new in ((b"00000040", b"00000080"), (b"00010800", b"00010300"),
                     (b"00010800", b"00010400")):
        bad = {**src, c.LOADER_HEADER: src[c.LOADER_HEADER].replace(old, new)}
        try:
            c.integrate(text, m, bad)
        except ValueError:
            continue
        raise AssertionError("accepted invalid loader resource")
    for invalid in (text + child, child, text.replace("fes_de25_min_scanout", "missing")):
        try:
            c.integrate(invalid, m, src)
        except ValueError:
            continue
        raise AssertionError("accepted unexpected platform layout")
    (stage / "integration.tcl").write_text(script)
    print("PASS peripheral wiring, system reset, capture domain and rejection of changed anchors")


if __name__ == "__main__":
    fes, core, output = (Path(arg).resolve() for arg in sys.argv[1:])
    output.mkdir(exist_ok=True)
    with tempfile.TemporaryDirectory(dir=output) as temp:
        stage = Path(temp)
        (stage / "OWNER").write_text("owner: fes-nds / component test\npurpose: staged RTL\nwhen: after test\n")
        c.stage_component(fes, core, stage)
        files = check_ports(stage)
        check_pcm(fes, stage)
        check_graph(fes, stage)
        subprocess.run(["verilator", "--lint-only", "-DFES_HPS_DDR_GUARD_RESET=1",
                        "--top-module", c.COMPONENT, *sorted(n for n in files if not n.endswith(".vh"))],
                       cwd=stage, check=True, timeout=180)
