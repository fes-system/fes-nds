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
# PC monitor review against 6e2db61: the two PC words report a
# free-running diagnostic stream only after capture. On the machine
# side only the counter taps and passive bus observer were added; on
# the system side the PC readback is the only mux change. No source or
# destination in phase, reset, grant, DMA, loader, or STOP has changed.
# The port and session are byte-identical to the reviewed production
# sources. Require all placement, FIFO and path checks on this database.
SOURCES = {
    'boards/de25nano/nds/nds_host_port.sv': '7e10172ca35c0328d0dc83f50f5c0b8c86c9cc990d319ea645feeb9c5fd74dac',
    'cores/fes-nds/rtl/nds_backing.sv': '238cdb389f82c88842a0a28a40f9f685e3dff944ca82dd772130602c41c42f3a',
    'cores/fes-nds/rtl/nds_loader.sv': '2c1a1818c2dc9d4d08fda244197de8871637946cf039835486e261c7ccf0b2ee',
    'cores/fes-nds/rtl/nds_machine.sv': '18b06bc5cae8743a619e8001ab605a9bcd59d04ea86f902e24d66fc10618160f',
    'cores/fes-nds/rtl/nds_system.sv': 'f236fe8ee46a5766df985543ed30844efac9e120718cfb1326ee121cd5e038dc',
    'boards/de25nano/nds/nds_session.sv': '996dc947fbf6be56ad0c3359dcc9d79e46b855a1b75451db6a7f9e624a9e47c4',
    'boards/de25nano/nds/nds_emif.sv': '0d2c8f8247717b0905730f8e57a86cfc7579883797e9ebf7c8d3b6ea60a1de95',
    'boards/de25nano/nds/fes_de25_nds.sv': '2825c6947108d5ff479ad144aa28225d7542bd72169f436b9d41bf7a367d7a1f',
    'boards/de25nano/nds/physical.py': 'aaae156435a7fc5dbdd44bca1ec7cfc61fc9394157363691243a72ba4935fd89',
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
    # Two registered block inputs feed only machine|i6~0 at X72 Y21.
    # Its DATAE takes guest_ce~0xsyn and DATAC takes phase~.comb, both
    # on the system PLL. Bind each to its measured site and input.
    _tension('nds-guest-enable-input', _GUEST +
             re.escape('guest_ce~0xsyn_BLOCK_INPUT_MUX_PASSTHROUGH_X72_Y21_N0_I42_dff')),
    _tension('nds-bus-phase-input', _GUEST +
             re.escape('machine|phase~BLOCK_INPUT_MUX_PASSTHROUGH_X72_Y21_N0_I40_dff')),
    # The fitted i22 LUT combines phase with the session tick, pause
    # and backing controls. Its two registered block inputs feed bus
    # logic on the same PLL. Bind the sites because i22 is generated.
    _tension('nds-phase-input', _GUEST + re.escape('machine|i22~') +
             r'BLOCK_INPUT_MUX_PASSTHROUGH_X62_Y26_N0_I(?:11|79)_dff'),
    # Block inputs for the synchronous backing reset and final Bank B
    # reset synchronizer. The port loads require separate timing checks.
    _tension('nds-backing-reset', _LOADER + re.escape('backing_reset~0_') + _BLOCK_INPUT),
    # A separate LUT combines the first reset term with fault, STOP and
    # IDLE. Both fitted block inputs drive only the backing controller.
    _tension('nds-backing-reset-xsyn', _LOADER + re.escape('backing_reset~0xsyn_') + _BLOCK_INPUT),
    _tension('nds-port-reset', re.escape('fpga_ddr|bank|port_reset|sync_regs[1]~') + _BLOCK_INPUT),
    _tension('nds-loader', _LOADER +
             r'(?:running|memory_fault|state\.IDLE|firmware_present|rom_bytes\[(?:[2-9]|[12]\d)\]|save_kind\[[0-2]\]|'
             r'i155[12]|Mux_5)(?:~[A-Za-z0-9_.]+)?'),
    # On a88dc83 the fitted session startup release stage has this
    # specific Quartus replica name. Both copies are stage 5 of the
    # running/grant guard on the machine PLL. Reported release setup
    # slack >= 7.59 ns, hold >= 0.846 ns in all four independent models.
    # This low-severity placement observation is only for that named
    # copy. Keep the topology, source, release and timing gates intact.
    _tension('nds-session-final-replica', _SESSION +
             re.escape('started[5]~_Duplicate')),
    _tension('nds-session', _SESSION +
             r'(?:started\[5\]|armed|fraction\[(?:[2-9]|1\d|2[0-6])\]|port\|(?:stopping|pause)|'
             r'window_control\|grant_seen|window\|p0_(?:local_reset|hold_sync\[1\]))' + _COPY),
    # Block inputs for the host STOP latch and the session's fractional
    # tick accumulator and comparison. Coordinates vary between placements.
    # Fitted C4 copies of the Avalon STOP latch share its system clock.
    # Bank B checks setup and hold on each synchronous reset load.
    # The fitted loader STOP term drives i1551~3 or i1552~1xsyn via
    # a system-clock block input distinct from the host STOP latch.
    _tension('nds-loader-stop', _LOADER + re.escape('stop~1_') + _BLOCK_INPUT),
    # These three retimed inputs meet at i1562~1xsyn with running
    # and STOP. Its only outputs drive the two memory_fault copies.
    # Pin each generated name to its fitted site. The Bank B review
    # checks setup and hold for all three port reset loads.
    _tension('nds-loader-fault-r12', _LOADER + re.escape('i1561~4_R12_X83_Y10_N0_I0_dff')),
    _tension('nds-loader-fault-0', _LOADER +
             re.escape('i1562~0_BLOCK_INPUT_MUX_PASSTHROUGH_X94_Y26_N0_I56_dff')),
    _tension('nds-loader-fault-1', _LOADER +
             re.escape('i1562~1_BLOCK_INPUT_MUX_PASSTHROUGH_X94_Y26_N0_I60_dff')),
    # The second placement reaches the same memory_fault pair via
    # a C4 route and two block inputs at X84 Y25.
    _tension('nds-loader-fault-c4', _LOADER + re.escape('i1561~4_C4_X80_Y21_N0_I34_dff')),
    _tension('nds-loader-fault-0-84', _LOADER +
             re.escape('i1562~0_BLOCK_INPUT_MUX_PASSTHROUGH_X84_Y25_N0_I79_dff')),
    _tension('nds-loader-fault-1-84', _LOADER +
             re.escape('i1562~1_BLOCK_INPUT_MUX_PASSTHROUGH_X84_Y25_N0_I76_dff')),
    _tension('nds-stop-c4', _SESSION + re.escape('port|stopping~C4_') + _SITE),
    # The C8 copy is clocked by the system PLL. Its four loads
    # feed the host write control, STOP and backing reset logic.
    _tension('nds-stop-c8', _SESSION + re.escape('port|stopping~C8_X94_Y23_N0_I0_dff')),
    # The R6 STOP copy drives only backing_reset~0xsyn. Four adjacent
    # bits of the tick accumulator feed LessThan_0~2 via block inputs.
    # The lower two are duplicated. Bind each to its measured site.
    _tension('nds-stop-r6', _SESSION + re.escape('port|stopping~R6_X84_Y20_N0_I0_dff')),
    _tension('nds-enable-16', _SESSION +
             re.escape('fraction[16]~DUPLICATE_BLOCK_INPUT_MUX_PASSTHROUGH_X117_Y35_N0_I29_dff')),
    _tension('nds-enable-17', _SESSION +
             re.escape('fraction[17]~DUPLICATE_BLOCK_INPUT_MUX_PASSTHROUGH_X117_Y35_N0_I24_dff')),
    _tension('nds-enable-18', _SESSION +
             re.escape('fraction[18]~BLOCK_INPUT_MUX_PASSTHROUGH_X117_Y35_N0_I27_dff')),
    _tension('nds-enable-19', _SESSION +
             re.escape('fraction[19]~BLOCK_INPUT_MUX_PASSTHROUGH_X117_Y35_N0_I26_dff')),
    # The duplicate C4 STOP latch drives host writes, STOP and reset.
    _tension('nds-stop-duplicate-c4', _SESSION +
             re.escape('port|stopping~DUPLICATE_C4_X90_Y31_N0_I1_dff')),
    # Tick comparator inputs routed to LessThan_0~2, LessThan_0~3
    # and its synthesized copy. Keep duplicates tied to their own sites.
    _tension('nds-enable-17-x98', _SESSION +
             re.escape('fraction[17]~DUPLICATE_BLOCK_INPUT_MUX_PASSTHROUGH_X98_Y36_N0_I28_dff')),
    _tension('nds-enable-18-x98', _SESSION +
             re.escape('fraction[18]~BLOCK_INPUT_MUX_PASSTHROUGH_X98_Y36_N0_I29_dff')),
    _tension('nds-enable-19-x98', _SESSION +
             re.escape('fraction[19]~BLOCK_INPUT_MUX_PASSTHROUGH_X98_Y36_N0_I27_dff')),
    _tension('nds-enable-21-x98', _SESSION +
             re.escape('fraction[21]~DUPLICATE_BLOCK_INPUT_MUX_PASSTHROUGH_X98_Y36_N0_I36_dff')),
    _tension('nds-enable-24-x98', _SESSION +
             re.escape('fraction[24]~DUPLICATE_BLOCK_INPUT_MUX_PASSTHROUGH_X98_Y36_N0_I35_dff')),
    _tension('nds-enable-25-x100', _SESSION +
             re.escape('fraction[25]~DUPLICATE_C4_X100_Y36_N0_I35_dff')),
    _tension('nds-stop', _SESSION + re.escape('port|stopping~') + _BLOCK_INPUT),
    # This block input carries host bit 0 to DATAC of i1532~3. DATAE
    # takes the final Bank B reset stage. The only load is save_kind[0]
    # on the same system PLL. Bank B separately times reset release.
    _tension('nds-save-kind-input', _SESSION +
             re.escape('port|host_writedata[0]~BLOCK_INPUT_MUX_PASSTHROUGH_X70_Y14_N0_I73_dff')),
    _tension('nds-enable', _SESSION + r'(?:fraction\[(?:1[0-5]|2[0-6])\]~|LessThan_0~(?:[1-6]|[13]xsyn)_)' +
             _BLOCK_INPUT),
    # Fitted low counter bits feed the adders or comparison partials.
    # Only bits 3, 5 and 9 also use duplicated block inputs.
    _tension('nds-enable-low', _SESSION + r'fraction\[(?:[2-9]\]~|[359]\]~DUPLICATE_)' +
             _BLOCK_INPUT),
    # Both block inputs on the duplicate of bit 25 take the same
    # accumulator output and feed the comparator or the adder.
    _tension('nds-enable-copy', _SESSION + r'fraction\[(?:1[25]|25)\]~DUPLICATE_' + _BLOCK_INPUT),
    # C4 copies of these two bits feed both adders and the tick comparator.
    # The independent Bank B review times their reset release in every model.
    _tension('nds-fraction-c4', _SESSION + r'fraction\[(?:14|21)\]~C4_' + _SITE),
    # The comparator partial result and the block inputs for stage 2
    # and bit 25 all feed LessThan_0~3xsyn on the same PLL.
    _tension('nds-enable-c8', _SESSION + re.escape('LessThan_0~3_C8_') + _SITE),
    # The R12 copy of this comparator stage drives guest_ce and
    # machine phase logic. It uses the same system PLL as both loads.
    _tension('nds-enable-r12', _SESSION + re.escape('LessThan_0~3xsyn_R12_X94_Y9_N0_I5_dff')),
    # Retiming moves bits 13 and 14 to R6 and bit 15 to R4. Only
    # these three copies of the 27-bit accumulator were observed.
    _tension('nds-fraction', _SESSION + r'fraction\[(?:1[34]\]~R6|15\]~R4)_' + _SITE),
    _tension('nds-transport', E + r'transport\|(?:first_seen|healthy|fault_flags\[[1-4]\])' + _COPY),
    _tension('nds-mailbox', E + re.escape('mailbox_core|exec_reset') + _COPY),
    _tension('nds-bank-ready', r'fpga_ddr\|(?:ready_q|bank\|port_reset\|sync_regs\[1\])'),
    _tension('nds-hps-controller', re.escape('soc_inst|subsys_periph|rst_controller|alt_rst_sync_uq1|'
                                             'altera_reset_synchronizer_int_chain_out')),
)
