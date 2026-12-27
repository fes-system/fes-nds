# SPDX-License-Identifier: GPL-3.0-or-later
"""DS DE25 placement advisories for the family signoff basis table.

The system clock's numerical setup/hold and the independent crossing,
reset and I/O checks remain mandatory. No rule describing failing paths
belongs here, even if it names one of the same registers.
"""
import re

from boards.de25nano.scanout.machine_findings import E, advisory

TABLE = 'boards/de25nano/nds/signoff_bases.py'
TOGGLE_ASSIGNMENT = ()
SOURCES = {
    'boards/de25nano/nds/nds_host_port.sv': '12d71a1868a25b89a87e5bcad2ebc4cdd4938cbada15c01acb47a998f8a93dae',
    'cores/fes-nds/rtl/nds_loader.sv': '89dc4f863f304a85a99381125a0590a642ab0e32691299d1b0bd2fd1d1a8bf98',
    'cores/fes-nds/rtl/nds_machine.sv': 'fac3b2b99b9189e96bbfc72c3a50e0216805c16e35d742c3afd3b26c567e7742',
    'boards/de25nano/nds/nds_session.sv': '088b89a678c44a555baaf7fc8742384998f2dd9e31e2d4bf07ed510a8b0d3579',
    'boards/de25nano/nds/nds_emif.sv': '0d2c8f8247717b0905730f8e57a86cfc7579883797e9ebf7c8d3b6ea60a1de95',
    'boards/de25nano/nds/fes_de25_nds.sv': '1d1d94d0a0dd9dd84573cd159daeaee5b6c4c45b54b68a7caa1e925f9c3a6d8d',
    'boards/de25nano/nds/physical.py': '7cc59cb3167ef21e505a5f0678f3925b6b062ac09ef287d30dc238c4a37a6a1c',
    'boards/de25nano/nds/emif.py': '8b9096b9d6b00999790a0eeaebc821381cf9a265c05ce6fa6674a119839bbaef',
}


def _storage(name, ram, bits, percent, blocks):
    """Match the generated IP RAM and its observed M20K packing."""
    return {
        'rule': 'FLP-10000', 'name': name, 'count': blocks, 'sdc': (),
        'qualifier': ('Platform Designer window command/response and EMIF read FIFOs use '
                      'shallow rows in dedicated M20Ks. The finding measures unused capacity.'),
        'match': {0: r'M20K_X\d+_Y\d+_N\d+', 1: str(bits), 2: re.escape(percent), 3: re.escape(ram)},
    }


def _window(kind):
    return (f'soc_inst|subsys_periph|fes_win_cdc|fes_win_cdc|{kind}_fifo|'
            f'my_altera_avalon_dc_fifo_{kind}_fifo|altera_syncram_component|'
            'auto_generated|altera_syncram_impl1|ALTERA_SYNCRAM')


_READ_FIFO = ('fpga_ddr|bank|memory|emif_lpddr4b|emif_qsys_emif_ddr4a_0|emif_arch_top|'
              'arch_emif_0.arch0_1ch_per_io.arch_0|fbr_axi_adapter_wide|gen_skid_buffers.inst_rdfifo|'
              'auto_generated|dpfifo|FIFOram|altera_syncram_impl1|ALTERA_SYNCRAM')


def _tension(name, register):
    # The number of high-tension registers depends on placement. Restrict
    # every row to one reviewed hierarchy or named board register.
    return advisory('TMC-20602', name, 0, register,
                    'Endpoint tension measures routed endpoint distribution. '
                    'Numerical timing is checked separately for the fitted design.')


_SESSION = E + re.escape('session|')
_LOADER = _SESSION + re.escape('loader|')
_GUEST = _LOADER + re.escape('guest|')
_REGISTER = r'[A-Za-z0-9_.~\[\]]+(?:\|[A-Za-z0-9_.~\[\]]+)*'
_COPY = r'(?:~DUPLICATE)?'
_SITE = r'X\d+_Y\d+_N\d+_I\d+_dff'
_BLOCK_INPUT = 'BLOCK_INPUT_MUX_PASSTHROUGH_' + _SITE

BASES = (
    _storage('window-command', _window('cmd'), 160, '0.8', 4),
    _storage('window-command-tail', _window('cmd'), 84, '0.4', 1),
    _storage('window-response', _window('rsp'), 512, '2.5', 1),
    _storage('bank-read', _READ_FIFO, 1280, '6.2', 6),
    _storage('bank-read-tail', _READ_FIFO, 608, '3', 1),
    _tension('nds-guest', _GUEST + r'(?:backing|machine\|(?:bus|cpu\[[01]\]\.processor))\|' + _REGISTER),
    # nds_machine divides the guest enable into bus phases.
    _tension('nds-phase', _GUEST + re.escape('machine|phase') + _COPY),
    # Fitted machine-level bus response logic. The setup path through
    # i19 runs from bus|done to the ARM7 PC enable on the same clock.
    _tension('nds-response', _GUEST + re.escape('machine|i19~') + _BLOCK_INPUT),
    # Block inputs for the bus phase enable, the loader's synchronous
    # backing reset and the final Bank B reset synchronizer output.
    # The independent Bank B review still times every port reset load.
    _tension('nds-bus-enable', _GUEST + re.escape('machine|bus_ce~') + _BLOCK_INPUT),
    _tension('nds-backing-reset', _LOADER + re.escape('backing_reset~0_') + _BLOCK_INPUT),
    _tension('nds-port-reset', re.escape('fpga_ddr|bank|port_reset|sync_regs[1]~') + _BLOCK_INPUT),
    _tension('nds-loader', _LOADER +
             r'(?:running|memory_fault|state\.IDLE|firmware_present|rom_bytes\[(?:[2-9]|[12]\d)\]|save_kind\[[0-2]\]|'
             r'i155[12]|Mux_5)(?:~[A-Za-z0-9_.]+)?'),
    _tension('nds-session', _SESSION +
             r'(?:started\[5\]|armed|fraction\[(?:[2-9]|1\d|2[0-6])\]|port\|(?:stopping|pause)|'
             r'window_control\|grant_seen|window\|p0_(?:local_reset|hold_sync\[1\]))' + _COPY),
    # Block inputs for the host STOP latch and the session's fractional
    # tick accumulator and comparison. Coordinates vary between placements.
    # Fitted C4 copies of the Avalon STOP latch share its system clock.
    # Bank B checks setup and hold on each synchronous reset load.
    # The fitted loader STOP term drives the loader's i1551~3 via
    # a system-clock block input distinct from the host STOP latch.
    _tension('nds-loader-stop', _LOADER + re.escape('stop~1_') + _BLOCK_INPUT),
    _tension('nds-stop-c4', _SESSION + re.escape('port|stopping~C4_') + _SITE),
    _tension('nds-stop', _SESSION + re.escape('port|stopping~') + _BLOCK_INPUT),
    _tension('nds-enable', _SESSION + r'(?:fraction\[(?:1[0-5]|2[1246])\]~|LessThan_0~(?:[2-6]|[13]xsyn)_)' +
             _BLOCK_INPUT),
    _tension('nds-enable-copy', _SESSION + re.escape('fraction[12]~DUPLICATE_') + _BLOCK_INPUT),
    # Retiming moves bits 13 and 14 to R6 and bit 15 to R4. Only
    # these three copies of the 27-bit accumulator were observed.
    _tension('nds-fraction', _SESSION + r'fraction\[(?:1[34]\]~R6|15\]~R4)_' + _SITE),
    _tension('nds-transport', E + r'transport\|(?:first_seen|healthy|fault_flags\[[1-4]\])' + _COPY),
    _tension('nds-mailbox', E + re.escape('mailbox_core|exec_reset') + _COPY),
    _tension('nds-bank-ready', r'fpga_ddr\|(?:ready_q|bank\|port_reset\|sync_regs\[1\])'),
    _tension('nds-hps-controller', re.escape('soc_inst|subsys_periph|rst_controller|alt_rst_sync_uq1|'
                                             'altera_reset_synchronizer_int_chain_out')),
)
