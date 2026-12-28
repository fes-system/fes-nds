# SPDX-License-Identifier: GPL-3.0-or-later
"""Check an unmodified scanout.prepare() project with the DS component staged."""
import hashlib
import importlib.util
from pathlib import Path
import subprocess
import sys

import physical


def load(path):
    spec = importlib.util.spec_from_file_location(path.stem, path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def reject(func, *args):
    try:
        func(*args)
    except ValueError:
        return
    raise AssertionError(f"{func.__name__} accepted changed input")


def check_top(source, machine, stage, here):
    top = physical.board_top(source, machine)
    for needle in (".refclk(CLOCK1_50)", ".source_clk(system_clk_100_internal)",
                   ".clk(CLOCK0_50), .ninit_done(ninit_done), .pll_locked(1'b1)",
                   ".clock50(CLOCK0_50), .cal_reset_n(cal_reset_n), .ninit_done(ninit_done)",
                   ".rst      (ninit_done)", ".ninit_done (fabric_reset_requested)",
                   "wire fabric_reset_requested = ninit_done | hps_reset;",
                   ".h2f_reset_reset                           (hps_reset),"):
        assert top.count(needle) == 1, needle
    for pin in physical.AUDIO:
        assert top.count(f".{pin}()") == top.count(f".{pin}({pin})") == 1
    for pin in physical.BANK:
        assert top.count(f".LPDDR4B_{pin}(LPDDR4B_{pin})") == 1
    trace = subprocess.check_output(["tclsh", here / "contract.tcl", "fes_de25_nds_hw.tcl"],
                                    cwd=stage, text=True, timeout=10)
    roles = {}
    for row in trace.splitlines():
        op, *args = row.split("\t")
        if op != "add_interface_port" or args[0] not in ("fpga_ddr", "audio"):
            continue
        interface, port, role, direction, width = args
        if interface == "fpga_ddr":
            assert role not in roles
            roles[role] = int(width)
            net = "fpga_ddr_" + role
            assert top.count(f".{port}({net})") == 1
            bits = f"[{int(width)-1}:0] " if width != "1" else ""
            assert top.count(f"wire {bits}{net};") == 1
        else:
            assert direction == "Output"
            net = "nds_audio_" + role
        assert top.count(f".fes_scanout_{interface}_{role}({net})") == 1
    assert roles == physical.DDR
    for invalid in (top, source + "\nqsys_top soc_inst (\n",
                    source.replace("LPDDR4B_DQ,", "absent,"),
                    source.replace(".rst      (ninit_done)", ".rst      (hps_reset)"),
                    source.replace(".HDMI_SCLK(HDMI_SCLK)", "")):
        reject(physical.board_top, invalid, machine)
    return top


def check_qsf(source, audio):
    qsf = physical.board_qsf(source, audio)
    assert qsf.index("IP_FILE fes_mailbox/av_pll.ip") < qsf.index("SDC_FILE fes_mailbox/nds-clocks.sdc")
    assert "SDC_FILE fes_mailbox/clocks.sdc" not in qsf
    for name in ("nds_emif.sv", "nds_emif_board.v", "fes_mister_lpddr_calibration.v"):
        assert qsf.count("fes_fpga_ddr/" + name + "\n") == 1
    bridge = "soc_inst|subsys_periph|pb_cpu_0|altera_avalon_mm_bridge_inst"
    guard = "set_instance_assignment -name ALLOW_REGISTER_RETIMING OFF -to "
    commands = [line for line in qsf.splitlines() if bridge in line]
    assert commands == [guard + f"{{{bridge}|cmd_address[{i}]}}" for i in (13, 14, 15, 16)]
    for invalid in (qsf, source + commands[0] + "\n", source.replace("LPDDR4B_DQ[31]", "missing"),
                    source.replace("PIN_V16", "PIN_X"), source.replace("PIN_CF1", "PIN_X"),
                    source + "set_location_assignment PIN_EXTRA -to LPDDR4B_DQ[3]\n"):
        reject(physical.board_qsf, invalid, audio)
    return qsf


def check_constraints(source):
    sdc = physical.constraints(source)
    assert sdc.count("source [file join [file dirname [info script]] clocks.sdc]") == 1
    assert "fes_machine_pll" not in sdc
    assert "readiness {video_ready_source} 1" in sdc
    assert "{transport|video_ready_sync[0]} {transport|video_ready_sync[1]}" in sdc
    for toggle in ("hdmi_line16", "hdmi_vsync"):
        assert sdc.count("{display|memory|" + toggle + "_toggle}") == 1
        assert "{" + toggle + "_sync[0]} {" + toggle + "_sync[1]}" in sdc
    assert "scanout_fault" not in sdc and "set_clock_groups" not in sdc
    assert "set_data_delay 10.000 -from $nds_cal_src -to $nds_cal_in" in sdc
    assert "set_max_skew 10.000 -from $audio_sample -to $audio_pcm" in sdc
    assert "set_output_delay -clock de25_i2s_bit_clock_output -max 2.000" in sdc
    for anchor in ("display|memory|hdmi_line16_toggle", "tennm_ph2_iopll~pll_ctrl_reg", "# Coherent PCM:"):
        reject(physical.constraints, source.replace(anchor, "unexpected"))
    return sdc


if __name__ == "__main__":
    fes, project = (Path(arg).resolve() for arg in sys.argv[1:])
    board = fes / "sources/misteross/boards/de25nano"
    for name, result in (
        ("golden_top.v", check_top((project / "golden_top.v").read_text(),
                                  load(board / "machine/board.py"), project / "fes_mailbox",
                                  Path(__file__).resolve().parent)),
        ("golden_top.qsf", check_qsf((project / "golden_top.qsf").read_text(), load(board / "dreamcast/audio.py"))),
        ("nds-clocks.sdc", check_constraints((board / "pc386/pc386-clocks.sdc").read_text())),
    ):
        print("PASS", name, hashlib.sha256(result.encode()).hexdigest())
