# SPDX-License-Identifier: GPL-3.0-or-later
"""Validate the elaborated DS graph, independently of the integration Tcl."""
from pathlib import Path
import xml.etree.ElementTree as ET

ENDPOINT = "subsys_periph.fes_scanout"
GUARD = ENDPOINT + "_guard"
DEVICE = "subsys_periph_fes_scanout."
BRIDGE = "subsys_periph_fes_win_cdc."
# HPS lightweight byte offsets and spans. Only the guard exposes scanout.
REGIONS = {GUARD + ".avs": (0x10200, 256), ENDPOINT + ".computer": (0x10300, 32),
           ENDPOINT + ".window": (0x10400, 64), ENDPOINT + ".loader": (0x10800, 64)}


def _ports(inputs, outputs):
    return {**{name: ("Input", width) for name, width in inputs.items()},
            **{name: ("Output", width) for name, width in outputs.items()}}


def _csr(bits, master=False):
    request = dict(address=bits, read=1, write=1, byteenable=4, writedata=32)
    response = dict(waitrequest=1, readdata=32, readdatavalid=1, writeresponsevalid=1, response=2)
    return _ports(response, request) if master else _ports(request, response)


def _check_ports(hps, endpoint, guard):
    expected = {
        "computer": _csr(5), "loader": _csr(6), "window": _csr(6), "avs": _csr(7),
        "avm": _ports(dict(waitrequest=1, readdata=128, readdatavalid=1, response=2),
                      dict(address=32, burstcount=7, read=1, byteenable=16)),
        "ready": _ports(dict(export=1, stream_ready=1), {}),
        "clock_fault": _ports(dict(export=1), {}),
        "video": _ports({}, dict(rgb=24, de=1, hs=1, vs=1)),
        "audio": _ports({}, dict(left=16, right=16, reset=1)),
        "fpga_ddr": _ports(dict(memory_ready=1, axi_reset=1, axi_arready=1, axi_awready=1,
                                axi_wready=1, axi_bvalid=1, axi_rvalid=1, axi_rlast=1,
                                axi_bresp=2, axi_rresp=2, axi_rdata=256),
                           dict(clk=1, axi_araddr=30, axi_awaddr=30, axi_arlen=8, axi_awlen=8,
                                axi_arvalid=1, axi_awvalid=1, axi_wvalid=1, axi_wlast=1,
                                axi_wdata=256, axi_wstrb=32, axi_bready=1, axi_rready=1)),
    }
    for clock in ("clk_sys", "pixel_clk"):
        expected[clock] = _ports(dict(clk=1), {})
    resets = ("reset", "system_reset", "machine_reset", "pixel_reset")
    for reset in resets:
        expected[reset] = _ports(dict(reset_n=1), {})

    definition = ET.fromstring(endpoint.findtext("parameter[@name='componentDefinition']/value") or "<missing/>")
    interfaces = definition.findall("boundary/interfaces/interface")
    # machine.verify_window checks the full win master separately.
    if sorted(p.findtext("name") or "" for p in interfaces) != sorted([*expected, "win"]):
        raise ValueError("DS endpoint interface inventory differs")
    domains = {"computer": "system_reset", "loader": "system_reset", "window": "machine_reset",
               "win": "machine_reset", "avs": "reset", "avm": "reset"}
    for point in interfaces:
        name = point.findtext("name")
        ports = hps.component_ports(endpoint, name)
        if len(ports) != len(point.findall("ports/port")) or (name in expected and ports != expected[name]):
            raise ValueError("DS endpoint ports differ: " + name)
        properties = {}
        if name in domains or name in resets or name in ("fpga_ddr", "audio"):
            properties["associatedClock"] = "pixel_clk" if name == "pixel_reset" else "clk_sys"
        if name in resets:
            properties["synchronousEdges"] = "DEASSERT"
        if name in domains:
            properties.update(associatedReset=domains[name], addressUnits="SYMBOLS")
        for key, value in properties.items():
            items = point.findall(f"parameters/parameterValueMap/entry[key='{key}']/value")
            if [x.text for x in items] != [value]:
                raise ValueError(f"DS endpoint {name}.{key} differs")
    if hps.component_ports(guard, "avs") != _csr(8) or hps.component_ports(guard, "avm") != _csr(7, True):
        raise ValueError("DS scanout guard ports differ")


def verify_graph(project: Path, hps, scanout, machine, build_id: str) -> dict:
    """Check the generated SOPC handoff. Timing and managed fabric have separate checks."""
    sopc = project / "qsys_top/qsys_top.sopcinfo"
    tree = ET.parse(sopc)
    modules = {m.get("path"): m for m in tree.findall("module")}
    if len(modules) != len(tree.findall("module")) or None in modules:
        raise ValueError("missing or duplicate generated module path")
    if any(path in modules for path in ("subsys_periph.fes_ctrl_cdc", "subsys_periph.fes_mem_cdc",
                                         "subsys_periph.fes_machine_clk")):
        raise ValueError("DS requires direct peripheral-clock scanout and window bridge")
    if len([m for m in modules.values() if m.get("kind") == "fes_de25_nds"]) != 1:
        raise ValueError("expected exactly one DS instance")
    for name, kind, version in (
        (ENDPOINT, "fes_de25_nds", "1.0"), (GUARD, "fes_de25_scanout_guard", "1.0"),
        ("fes_scanout_pixel_clock", "altera_clock_bridge", "19.2.0"),
        ("subsys_periph.fes_pixel_clk", "altera_clock_bridge", "19.2.0"),
    ):
        m = modules.get(name)
        if m is None or m.get("kind") != kind or m.get("version") != version:
            raise ValueError("DS generated module differs: " + name)
    for name in ("subsys_hps", "subsys_hps.agilex_hps", "subsys_periph.pb_cpu_0",
                 "subsys_periph.periph_clk", "subsys_periph.periph_rst_in", "rst_in", "clk_100"):
        if name not in modules:
            raise ValueError("missing generated bridge or clock/reset source: " + name)
    endpoint = modules[ENDPOINT]
    identity = scanout.endpoint_build_identity(project, endpoint, hps, build_id)
    _check_ports(hps, endpoint, modules[GUARD])

    # Require a single driver for every selected sink. Only the shared
    # F2SDRAM adapter has two masters, checked by the HPS helper below.
    rows = tree.findall("connection")
    connections = {(c.get("kind"), c.get("start"), c.get("end")): c for c in rows}

    def route(kind, start, end, value=None):
        matching = [c for c in rows if c.get("end") == end]
        if len(matching) != 1 or matching[0] is not connections.get((kind, start, end)):
            raise ValueError("DS generated route differs: " + end)
        if value is not None:
            key = "clockRateSysInfo" if kind == "clock" else "baseAddress"
            fields = matching[0].findall(f"parameter[@name='{key}']/value")
            if len(fields) != 1 or int(fields[0].text or "-1", 0) != value:
                raise ValueError(f"DS generated {end} {key} differs")

    for source in (DEVICE + "avm", DEVICE + "win", BRIDGE + "m0", "subsys_periph_fes_scanout_guard.avm",
                   "subsys_hps_f2sdram_adapter.axi4_man", "subsys_hps_agilex_hps.lwhps2fpga"):
        if sum(c.get("start") == source for c in rows) != 1:
            raise ValueError("DS master has missing or extra targets: " + source)
    route("avalon", "subsys_hps_agilex_hps.lwhps2fpga", "subsys_periph_pb_cpu_0.s0", 0)
    for name, (base, _) in REGIONS.items():
        route("avalon", "subsys_periph_pb_cpu_0.m0", name.replace("subsys_periph.", "subsys_periph_"), base)
    route("avalon", "subsys_periph_fes_scanout_guard.avm", DEVICE + "avs", 0)
    route("avalon", DEVICE + "win", BRIDGE + "s0", 0)

    periph = "subsys_periph_periph_clk.out_clk"
    pixel = "subsys_periph_fes_pixel_clk.out_clk"
    for sink in (DEVICE + "clk_sys", "subsys_periph_fes_scanout_guard.clk",
                 "subsys_periph_fes_scanout_system_reset.clk", BRIDGE + "s0_clk", BRIDGE + "m0_clk"):
        route("clock", periph, sink, 100000000)
    route("clock", "fes_scanout_pixel_clock.out_clk", "subsys_periph_fes_pixel_clk.in_clk", 74250000)
    for sink in (DEVICE + "pixel_clk", "subsys_periph_fes_scanout_pixel_reset.clk"):
        route("clock", pixel, sink, 74250000)

    resets = {}
    for name, edges in (("fes_scanout_top_reset", "NONE"), ("subsys_periph.fes_scanout_pixel_reset", "DEASSERT"),
                        ("subsys_periph.fes_scanout_system_reset", "DEASSERT")):
        resets[name] = scanout.verify_reset_bridge(project, modules.get(name), hps, edges)
    for domain in ("pixel", "system"):
        route("reset", "fes_scanout_top_reset.out_reset", f"subsys_periph_fes_scanout_{domain}_reset.in_reset")
    route("reset", "subsys_periph_fes_scanout_pixel_reset.out_reset", DEVICE + "pixel_reset")
    for sink in (DEVICE + "system_reset", "subsys_periph_fes_scanout_guard.reset"):
        route("reset", "subsys_periph_periph_rst_in.out_reset", sink)
    for sink in (DEVICE + "reset", DEVICE + "machine_reset", BRIDGE + "s0_reset", BRIDGE + "m0_reset"):
        route("reset", "subsys_periph_fes_scanout_system_reset.out_reset", sink)

    # The HPS helper checks the master set, adapter geometry and clock
    # rates. Also exclude a second reset or clock driver on these links.
    for sink in ("subsys_hps_f2sdram_adapter.clock", "subsys_hps_agilex_hps.f2sdram_axi_clock"):
        route("clock", "clk_100.out_clk", sink, 100000000)
    for sink in ("subsys_periph_periph_rst_in.in_reset", "subsys_hps_f2sdram_adapter.reset",
                 "subsys_hps_agilex_hps.f2sdram_axi_reset"):
        route("reset", "rst_in.out_reset", sink)
    memory = hps.verify_scanout_memory_handoff(project, window_master=BRIDGE + "m0")
    for slave in memory["peripheral_slave_map"]:
        if slave["name"].startswith((ENDPOINT + ".", GUARD + ".")) and slave["name"] not in REGIONS:
            raise ValueError("unexpected DS lightweight alias: " + slave["name"])
    for name, region in REGIONS.items():
        actual = [(s["base"], s["span"]) for s in memory["peripheral_slave_map"] if s["name"] == name]
        if actual != [region]:
            raise ValueError("DS lightweight slave mapping differs: " + name)
    window = machine.verify_window(project, modules, endpoint, connections, hps, scanout)
    return {"instance": ENDPOINT, "build_identity": identity, "sopcinfo_sha256": hps.digest(sopc),
            "system_hz": 100000000, "pixel_hz": 74250000, "reset_bridges": resets,
            "memory": memory, "window": window, "computer_offset": REGIONS[ENDPOINT + ".computer"][0],
            "loader_offset": REGIONS[ENDPOINT + ".loader"][0]}
