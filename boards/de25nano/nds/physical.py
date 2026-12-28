# SPDX-License-Identifier: GPL-3.0-or-later
"""Adapt the FES DE25 minimal GHRD after scanout.prepare(). No IP generation."""
import re

# Conduit roles at qsys_top. Only the clock role differs from the EMIF pin.
DDR = {"clk": 1, "memory_ready": 1, "axi_reset": 1,
       "axi_araddr": 30, "axi_awaddr": 30, "axi_arlen": 8, "axi_awlen": 8,
       "axi_arvalid": 1, "axi_awvalid": 1, "axi_wvalid": 1, "axi_wlast": 1,
       "axi_arready": 1, "axi_awready": 1, "axi_wready": 1,
       "axi_wdata": 256, "axi_wstrb": 32, "axi_bvalid": 1, "axi_rvalid": 1,
       "axi_rlast": 1, "axi_bresp": 2, "axi_rresp": 2, "axi_rdata": 256,
       "axi_bready": 1, "axi_rready": 1}
BANK = {"REFCLK_p": 1, "RZQ": 1, "CS_n": 1, "CA": 6, "CK": 1, "CKE": 1,
        "CK_n": 1, "DM": 4, "DQ": 32, "DQS": 4, "DQS_n": 4, "RESET_n": 1}
AUDIO = ("HDMI_MCLK", "HDMI_SCLK", "HDMI_LRCLK", "HDMI_I2S")


def _once(text, anchor, replacement):
    if text.count(anchor) != 1:
        raise ValueError(f"expected exactly one DE25 anchor {anchor!r}")
    return text.replace(anchor, replacement)


def board_top(top: str, machine) -> str:
    """Wire the DS conduits without resetting Bank B on HPS or guest reset."""
    for anchor in (".rst      (ninit_done)", ".clk_100_clk                               (system_clk_100_internal)",
                   ".ninit_done_ninit_done                     (ninit_done)",
                   ".system_clk(system_clk_100_internal), .top_reset_n(top_reset_n)",
                   ".fes_scanout_reset_reset_n (scanout_reset_n)"):
        if top.count(anchor) != 1:
            raise ValueError(f"unexpected system clock or reset wiring {anchor!r}")
    if re.search(r"\.fes_scanout_(?:fpga_ddr|audio)_|\.h2f_reset_reset\s*\(", top):
        raise ValueError("DS conduits or HPS reset already connected")
    for pin, width in BANK.items():
        bounds = re.findall(rf"(?m)^\s*(?:input|output|inout)\s+(?:\[\s*(\d+):\s*0\]\s+)?LPDDR4B_{pin},", top)
        if bounds != [str(width - 1) if width > 1 else ""]:
            raise ValueError(f"DE25 Bank B port changed: {pin}")
    top = machine.connect_window_reset(top)
    top = _once(top, "//`define ENABLE_LPDDR4B", "`define ENABLE_LPDDR4B")
    for pin in AUDIO:
        top = _once(top, f".{pin}({pin})", f".{pin}()")
    wires, soc, controller = [], [], []
    for role, width in DDR.items():
        name = "fpga_ddr_" + role
        bits = f"[{width - 1}:0] " if width > 1 else ""
        wires.append(f"wire {bits}{name};")
        soc.append(f".fes_scanout_fpga_ddr_{role}({name}),")
        port = "ddram_clk" if role == "clk" else role
        controller.append(f".{port}({name})")
    controller.extend(f".LPDDR4B_{pin}(LPDDR4B_{pin})" for pin in BANK)
    fabric = """
wire [15:0] nds_audio_left, nds_audio_right;
wire nds_audio_reset, nds_audio_clk, nds_audio_locked;
av_pll fes_audio_pll (
  .refclk(CLOCK1_50), .rst(!top_reset_n), .outclk_0(nds_audio_clk), .locked(nds_audio_locked)
);
fes_de25_machine_audio fes_audio_inst (
  .source_clk(system_clk_100_internal), .audio_clk(nds_audio_clk), .locked(nds_audio_locked),
  .hold(nds_audio_reset), .fault(scanout_clock_fault),
  .left_sample(nds_audio_left), .right_sample(nds_audio_right),
  .HDMI_MCLK(HDMI_MCLK), .HDMI_SCLK(HDMI_SCLK),
  .HDMI_LRCLK(HDMI_LRCLK), .HDMI_I2S(HDMI_I2S)
);

// Bank B stays live across fabric resets so AXI transactions can drain.
wire cal_reset_n;
fes_de25_top_reset nds_cal_reset (
  .clk(CLOCK0_50), .ninit_done(ninit_done), .pll_locked(1'b1), .reset_n(cal_reset_n)
);
nds_emif fpga_ddr (
  .clock50(CLOCK0_50), .cal_reset_n(cal_reset_n), .ninit_done(ninit_done),
  """ + ",\n  ".join(controller) + """
);
qsys_top soc_inst (
.fes_scanout_audio_left(nds_audio_left), .fes_scanout_audio_right(nds_audio_right),
.fes_scanout_audio_reset(nds_audio_reset),
"""
    return _once(top, "qsys_top soc_inst (\n", "\n".join(wires) + fabric + "\n".join(soc) + "\n")


def board_qsf(qsf: str, audio) -> str:
    """Keep the original pinout and load the audio IP before its clocks."""
    audio.check_pins(qsf)
    for clock, pin in enumerate(("DJ35", "V16", "BF23")):
        actual = re.findall(rf"(?m)^set_location_assignment (\S+)\s+-to CLOCK{clock}_50\s*$", qsf)
        if actual != ["PIN_" + pin]:
            raise ValueError("DE25 board clock location changed")
    if not re.search(r'(?m)^set_instance_assignment -name IO_STANDARD "3.3-V LVCMOS" -to CLOCK1_50\s*$', qsf):
        raise ValueError("DE25 audio clock IO standard changed")
    pads = [f"LPDDR4B_{pin}" + (f"[{i}]" if width > 1 else "")
            for pin, width in BANK.items() for i in range(width)]
    pins = re.findall(r"(?m)^set_location_assignment (\S+)\s+-to (LPDDR4B_\S+)\s*$", qsf)
    if sorted(name for _, name in pins) != sorted(pads) or len({pin for pin, _ in pins}) != len(pads):
        raise ValueError("missing or duplicate Bank B pin assignments")
    additions = (
        ("IP_FILE", "fes_mailbox/av_pll.ip"),
        ("VERILOG_FILE", "fes_mailbox/fes_de25_machine_audio.v"),
        ("VERILOG_FILE", "fes_mailbox/fes_audio_output.v"),
        ("VERILOG_FILE", "fes_mailbox/fes_audio_i2s.v"),
        ("VERILOG_FILE", "fes_fpga_ddr/fes_mister_lpddr_calibration.v"),
        ("VERILOG_FILE", "fes_fpga_ddr/nds_emif_board.v"),
        ("SYSTEMVERILOG_FILE", "fes_fpga_ddr/nds_emif.sv"),
        ("SDC_FILE", "fes_mailbox/nds-clocks.sdc"),
    )
    if any(path in qsf for _, path in additions):
        raise ValueError("duplicate DS project assignment")
    # The loader's waitrequest makes the Avalon command address a
    # synchronous Bank B release load. Keep the four high decode inputs
    # at the bridge instead of retiming them into replicated router LUTs.
    address = "soc_inst|subsys_periph|pb_cpu_0|altera_avalon_mm_bridge_inst|cmd_address"
    if address in qsf:
        raise ValueError("unexpected Avalon command address assignment")
    controls = "".join("set_instance_assignment -name ALLOW_REGISTER_RETIMING OFF -to "
                       f"{{{address}[{bit}]}}\n" for bit in range(13, 17))
    return _once(qsf, "set_global_assignment -name SDC_FILE fes_mailbox/clocks.sdc\n",
                 "".join(f"set_global_assignment -name {kind} {path}\n" for kind, path in additions) + controls)


def _section(sdc, first, end):
    if sdc.count(first) != 1 or sdc.count(end) != 1 or sdc.index(first) >= sdc.index(end):
        raise ValueError(f"DE25 constraints changed near {first!r}")
    return sdc[sdc.index(first):sdc.index(end)]


def constraints(pc386_sdc: str) -> str:
    """Retain the shared scanner and I2S constraints on their actual hierarchy."""
    # The scanner now sits under the standard session display. Only
    # readiness and the two raster toggles cross from the pixel domain.
    header = _section(pc386_sdc, "set fes_de25_min_scanout_base {", "# Explicit launch registers")
    beacon = _section(pc386_sdc, "foreach {label source expected head second}", "# These bundles")
    first = _section(beacon, "    execution ", "    hdmi_vsync ")
    last = _section(beacon, "    cpu_hdmi_owns ", "} {\n    set launches")
    beacon = beacon.replace(first, "").replace(last, "")
    prefix = header + beacon
    if prefix.count("|display|memory") != 1 or prefix.count("display|memory|hdmi_") != 2:
        raise ValueError("unexpected minimal scanout hierarchy")
    # Keep launch, both synchronizer stages and all AXI paths timed.
    calibration = """# The calibration bit is stable after a successful status read.
set nds_cal_src [get_registers {fpga_ddr|bank|calibration|calibrated}]
set nds_cal_in [get_registers {fpga_ddr|calibrated_sync[0]}]
set nds_cal_out [get_registers {fpga_ddr|calibrated_sync[1]}]
if {[get_collection_size $nds_cal_src] != 1 || [get_collection_size $nds_cal_in] != 1 ||
    [get_collection_size $nds_cal_out] != 1} {
    error "DS Bank B calibration synchronizer changed"
}
set_data_delay 10.000 -from $nds_cal_src -to $nds_cal_in
set_max_skew 10.000 -from $nds_cal_src -to $nds_cal_in

"""
    # The fault source and the mute register both use the peripheral clock.
    # Preserve their setup and hold checks. Only mute crosses to audio_clk.
    audio = _section(pc386_sdc, "# Coherent PCM:", "# The Hyper-Retimer")
    same_clock = _section(audio, "# The scanout clock fault", "    pcm_mute ")
    audio = audio.replace(same_clock, "foreach {label source head} {\n")
    audio = _once(audio, "fes_machine_pll|machine_pll|tennm_ph2_iopll~pll_ctrl_reg",
                  "fes_audio_pll|iopll_0|tennm_ph2_iopll~pll_ctrl_reg")
    return (prefix + calibration + audio).replace("DE25 pc386", "DE25 DS")
