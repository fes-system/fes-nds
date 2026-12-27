# SPDX-License-Identifier: GPL-3.0-or-later
"""Build a synthetic SOPC graph from both Tcl descriptors without Quartus."""
from pathlib import Path
import json
import shutil
import subprocess
import sys
import tempfile
import xml.etree.ElementTree as ET

from graph import verify_graph

HERE = Path(__file__).resolve().parent
BUILD_ID = "0123456789abcdef" * 2
P = "subsys_periph_"
D = P + "fes_scanout."
B = P + "fes_win_cdc."
H = "subsys_hps_agilex_hps."
A = "subsys_hps_f2sdram_adapter."


def param(node, key, value):
    ET.SubElement(ET.SubElement(node, "parameter", name=key), "value").text = str(value)


def fixture(project, board, machine, component_xml):
    root = ET.Element("EnsembleReport", name="qsys_top")

    def module(path, kind, version="1.0", ip=None):
        m = ET.SubElement(root, "module", path=path, kind=kind, version=version)
        if ip:
            param(m, "logicalView", path + ".ip")
            (project / (path + ".ip")).write_bytes(component_xml(ip.items()))
        return m

    def definition(m, commands):
        doc = ET.fromstring("<componentDefinition><boundary><interfaces/></boundary></componentDefinition>")
        points = {}
        for op, name, *args in commands:
            if op == "add_interface":
                point = ET.SubElement(doc.find("boundary/interfaces"), "interface")
                ET.SubElement(point, "name").text = name
                points[name] = (ET.SubElement(point, "ports"),
                                ET.SubElement(ET.SubElement(point, "parameters"), "parameterValueMap"))
            if op == "add_interface_port":
                port = ET.SubElement(points[name][0], "port")
                for key, value in zip(("role", "direction", "width"), args[1:]):
                    ET.SubElement(port, key).text = value
            if op == "set_interface_property":
                entry = ET.SubElement(points[name][1], "entry")
                ET.SubElement(entry, "key").text = args[0]
                ET.SubElement(entry, "value").text = args[1]
        param(m, "componentDefinition", ET.tostring(doc, encoding="unicode"))

    for path, kind, directory in (("subsys_periph.fes_scanout", "fes_de25_nds", HERE),
                                  ("subsys_periph.fes_scanout_guard", "fes_de25_scanout_guard", board / "scanout")):
        script = kind + "_hw.tcl"
        shutil.copyfile(directory / script, project / script)
        trace = subprocess.check_output(["tclsh", HERE / "contract.tcl", script], cwd=project, text=True)
        m = module(path, kind)
        if directory == HERE:
            param(m, "BUILD_ID", "0x" + BUILD_ID)
        definition(m, (line.split("\t") for line in trace.splitlines()))

    for path in ("subsys_periph.pb_cpu_0", "subsys_periph.periph_clk", "subsys_periph.periph_rst_in", "rst_in", "clk_100"):
        module(path, "synthetic_bridge")
    module("subsys_periph.fes_win_cdc", "mm_ccb", "19.4.1", dict(machine.WINDOW_BRIDGE, ADDRESS_UNITS="SYMBOLS"))
    for name in ("subsys_periph.fes_pixel_clk", "fes_scanout_pixel_clock"):
        module(name, "altera_clock_bridge", "19.2.0")
    for name in ("fes_scanout_top_reset", "subsys_periph.fes_scanout_pixel_reset", "subsys_periph.fes_scanout_system_reset"):
        edges = "none" if name == "fes_scanout_top_reset" else "deassert"
        m = module(name, "altera_reset_bridge", "19.2.0", dict(ACTIVE_LOW_RESET=1,
                   SYNCHRONOUS_EDGES=edges, NUM_RESET_OUTPUTS=1, USE_RESET_REQUEST=0))
        definition(m, (item for port, direction in (("in_reset", "Input"), ("out_reset", "Output"))
                       for item in (("add_interface", port), ("add_interface_port", port, "", "reset_n", direction, "1"),
                                    ("set_interface_property", port, "synchronousEdges", edges.upper()))))
    for name in ("subsys_hps", "subsys_hps.agilex_hps"):
        iface = ET.SubElement(module(name, "hps"), "interface", name="h2f_reset", kind="reset_source")
        iface.append(ET.fromstring("<port><role>reset</role><direction>Output</direction><width>1</width></port>"))
    m = module("subsys_hps.f2sdram_adapter", "f2sdram_adapter")
    definition(m, [("add_interface", "axi4_sub")] + [
        ("add_interface_port", "axi4_sub", "", role, direction, str(width))
        for role, direction, width in (("wdata", "Input", 128), ("wstrb", "Input", 16),
                                       ("rdata", "Output", 128), ("rresp", "Output", 2), ("araddr", "Input", 32))])

    def route(kind, start, end, **fields):
        edge = ET.SubElement(root, "connection", kind=kind, start=start, end=end)
        for key, value in fields.items():
            param(edge, key, value)

    lw = ET.Element("address-map")
    for name, offset, span in (("fes_scanout_guard.avs", 0x10200, 256), ("fes_scanout.computer", 0x10300, 32),
                               ("fes_scanout.window", 0x10400, 64), ("fes_scanout.loader", 0x10800, 64)):
        route("avalon", P + "pb_cpu_0.m0", P + name, baseAddress=hex(offset))
        ET.SubElement(lw, "slave", name="subsys_periph." + name, start=hex(offset), end=hex(offset + span))
    route("avalon", H + "lwhps2fpga", P + "pb_cpu_0.s0", baseAddress=0, addressMapSysInfo=ET.tostring(lw, encoding="unicode"))
    for start, end in ((P + "fes_scanout_guard.avm", D + "avs"), (D + "win", B + "s0"),
                       (D + "avm", A + "axi4_sub"), (B + "m0", A + "axi4_sub"), (A + "axi4_man", H + "f2sdram")):
        route("avalon", start, end, baseAddress=0)
    for start, hz, ends in (
        ("clk_100.out_clk", 100000000, (A + "clock", H + "f2sdram_axi_clock")),
        ("fes_scanout_pixel_clock.out_clk", 74250000, (P + "fes_pixel_clk.in_clk",)),
        (P + "fes_pixel_clk.out_clk", 74250000, (D + "pixel_clk", P + "fes_scanout_pixel_reset.clk")),
        (P + "periph_clk.out_clk", 100000000, (D + "clk_sys", P + "fes_scanout_guard.clk",
                                              P + "fes_scanout_system_reset.clk", B + "s0_clk", B + "m0_clk"))):
        for end in ends:
            route("clock", start, end, clockRateSysInfo=hz)
    for start, ends in (
        ("rst_in.out_reset", (P + "periph_rst_in.in_reset", A + "reset", H + "f2sdram_axi_reset")),
        ("fes_scanout_top_reset.out_reset", (P + "fes_scanout_system_reset.in_reset", P + "fes_scanout_pixel_reset.in_reset")),
        (P + "periph_rst_in.out_reset", (D + "system_reset", P + "fes_scanout_guard.reset")),
        (P + "fes_scanout_system_reset.out_reset", (D + "reset", D + "machine_reset", B + "s0_reset", B + "m0_reset")),
        (P + "fes_scanout_pixel_reset.out_reset", (D + "pixel_reset",))):
        for end in ends:
            route("reset", start, end)

    # Minimal artifacts read by FES verify_window_reset / verify_window_latency.
    (project / "golden_top.v").write_text(machine.WINDOW_RESET_SOURCE + """
.h2f_reset_reset                           (hps_reset),
.ninit_done (fabric_reset_requested)
.reset_reset_n                             (top_reset_n),
.fes_scanout_reset_reset_n (scanout_reset_n)
.system_clk(system_clk_100_internal), .top_reset_n(top_reset_n)
.pixel_clk(scanout_pixel_clk), .scanout_reset_n(scanout_reset_n)
""")
    (project / "fes_mailbox").mkdir()
    (project / "fes_mailbox/fes_de25_scanout_board.v").write_text(
        "always @(posedge system_clk or negedge top_reset_n)\nassign scanout_reset_n = first_lock_seen;")
    (project / "qsys_top.qsys").write_text('altera:parameter_name="qsys_mm.maxAdditionalLatency" altera:parameter_value="0"')
    (project / "qsys_top/synth").mkdir(parents=True)
    (project / "qsys_top/synth/qsys_top.v").write_text(".h2f_reset_reset(h2f_reset_reset)")
    stub = project / "qsys_top/altera_mm_interconnect_1/synth/mem.v"
    stub.parent.mkdir(parents=True)
    stub.write_text("subsys_periph_fes_win_mem")
    return ET.tostring(root, encoding="unicode")


def run(fes, project):
    sys.path.insert(0, str(fes / "sources/misteross"))
    from boards.de25nano.hps import build as hps
    from boards.de25nano.hps.test_build import component_xml
    from boards.de25nano.machine import board as machine
    from boards.de25nano.scanout import build as scanout

    source = fixture(project, fes / machine.BOARD, machine, component_xml)
    sopc = project / "qsys_top/qsys_top.sopcinfo"

    def verify(text):
        sopc.write_text(text)
        return verify_graph(project, hps, scanout, machine, BUILD_ID)

    receipt = verify(source)
    assert json.loads(json.dumps(receipt)) == receipt
    assert receipt["computer_offset"] == machine.OFFSET == 0x10300
    assert receipt["loader_offset"] == 0x10800 and receipt["memory"]["master_count"] == 2

    def reject(text):
        try:
            verify(text)
        except ValueError:
            return
        raise AssertionError("accepted a damaged SOPC graph")

    # Drop each route, corrupt its driver, and duplicate the clock or reset driver.
    count = 0
    for i, _ in enumerate(ET.fromstring(source).findall("connection")):
        tree = ET.fromstring(source)
        edge = tree.findall("connection")[i]
        tree.remove(edge)
        reject(ET.tostring(tree, encoding="unicode"))
        edge.set("start", "wrong.out")
        tree.append(edge)
        reject(ET.tostring(tree, encoding="unicode"))
        count += 2
        if edge.get("kind") in ("clock", "reset"):
            tree.append(ET.fromstring(source).findall("connection")[i])
            reject(ET.tostring(tree, encoding="unicode"))
            count += 1
    # Damage just the mailbox while leaving the adjacent loader and window intact.
    for field, wrong in (("ports/port[role='address']/width", "6"),
                         ("parameters/parameterValueMap/entry[key='associatedReset']/value", "machine_reset"),
                         ("parameters/parameterValueMap/entry[key='associatedClock']/value", "pixel_clk")):
        tree = ET.fromstring(source)
        xml = tree.find("module[@kind='fes_de25_nds']/parameter[@name='componentDefinition']/value")
        doc = ET.fromstring(xml.text)
        doc.find("boundary/interfaces/interface[name='computer']/" + field).text = wrong
        xml.text = ET.tostring(doc, encoding="unicode")
        reject(ET.tostring(tree, encoding="unicode"))
        count += 1
    for old, new in (("fes_de25_nds", "fes_de25_min_scanout"), (BUILD_ID, "deadbeef"),
                     ("subsys_periph.fes_scanout.computer", "subsys_periph.unrelated.avs"),
                     (">0x10300<", ">0x10320<"), ("0x10320", "0x10340"),
                     ("0x10840", "0x10820"), ("0x10440", "0x10801"),
                     ("0x10200", "0x10204"), ("74250000", "75000000"),
                     ("100000000", "50000000"), ("axi_rresp", "axi_missing"),
                     ("writeresponsevalid", "writeresponse"), ("machine_reset", "wrong_reset"),
                     ("&lt;value&gt;system_reset", "&lt;value&gt;reset")):
        assert old in source
        reject(source.replace(old, new))
        count += 1
    tree = ET.fromstring(source)
    ET.SubElement(tree, "connection", kind="avalon", start=D + "win", end="unrelated.s0")
    reject(ET.tostring(tree, encoding="unicode"))
    tree = ET.fromstring(source)
    tree.append(tree.find(f"connection[@end='{D}machine_reset']"))
    reject(ET.tostring(tree, encoding="unicode"))
    tree = ET.fromstring(source)
    ET.SubElement(tree, "connection", kind="avalon", start="extra.m0", end=A + "axi4_sub")
    reject(ET.tostring(tree, encoding="unicode"))
    (project / "qsys_top/altera_mm_interconnect_1/synth/mem.v").write_text(
        "subsys_periph_fes_win_mem altera_avalon_st_pipeline_stage_1")
    reject(source)
    print(f"PASS generated graph fixture, JSON receipt and {count + 4} malformed handoffs")


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(dir=sys.argv[2]) as t:
        p = Path(t)
        (p / "OWNER").write_text("owner: fes-nds / graph test\npurpose: synthetic SOPC graph\nwhen: after test\n")
        run(Path(sys.argv[1]).resolve(), p)
