# SPDX-License-Identifier: GPL-3.0-or-later
package require -exact qsys 20.1
set_module_property NAME fes_de25_nds
set_module_property VERSION 1.0
set_module_property DISPLAY_NAME "FES DE25 Nintendo DS"
set_module_property GROUP FES
set_module_property AUTHOR FES
set_module_property INSTANTIATE_IN_SYSTEM_MODULE true
set_module_property EDITABLE false
add_parameter BUILD_ID STD_LOGIC_VECTOR 0x0
set_parameter_property BUILD_ID WIDTH 128
set_parameter_property BUILD_ID HDL_PARAMETER true
set_parameter_property BUILD_ID AFFECTS_GENERATION false
add_fileset QUARTUS_SYNTH QUARTUS_SYNTH
set_fileset_property QUARTUS_SYNTH TOP_LEVEL fes_de25_nds
add_fileset_file fes_de25_nds.sv SYSTEM_VERILOG PATH fes_de25_nds.sv TOP_LEVEL_FILE
# The board producer stages just the session sources and minimal scanout
# here. No simulation models or memory-controller IP belong in the system.
# @NDS_FILESET@

foreach {clock port reset reset_port} {clk_sys clk_sys system_reset reset_n pixel_clk pixel_clk pixel_reset pixel_reset_n} {
    add_interface $clock clock sink
    add_interface_port $clock $port clk Input 1
    add_interface $reset reset sink
    set_interface_property $reset associatedClock $clock
    set_interface_property $reset synchronousEdges DEASSERT
    add_interface_port $reset $reset_port reset_n Input 1
}
add_interface machine_reset reset sink
set_interface_property machine_reset associatedClock clk_sys
set_interface_property machine_reset synchronousEdges DEASSERT
add_interface_port machine_reset window_reset_n reset_n Input 1
add_interface reset reset sink
set_interface_property reset associatedClock clk_sys
set_interface_property reset synchronousEdges DEASSERT
add_interface_port reset scanout_reset_n reset_n Input 1
foreach {name prefix clock reset bits span} {
    computer computer_ clk_sys system_reset 5 32
    loader loader_ clk_sys system_reset 6 64
    window window_ clk_sys machine_reset 6 64
    avs scanout_ clk_sys reset 7 128
} {
    add_interface $name avalon end
    set_interface_property $name associatedClock $clock
    set_interface_property $name associatedReset $reset
    set_interface_property $name explicitAddressSpan $span
    foreach {key value} {addressUnits SYMBOLS bitsPerSymbol 8
        maximumPendingReadTransactions 1 maximumPendingWriteTransactions 1 minimumResponseLatency 1
        readLatency 0 readWaitTime 0 writeWaitTime 0 waitrequestAllowance 0 setupTime 0 holdTime 0
        timingUnits Cycles isMemoryDevice false} {
        set_interface_property $name $key $value
    }
    add_interface_port $name ${prefix}address address Input $bits
    foreach {signal direction width} {read Input 1 write Input 1
        byteenable Input 4 writedata Input 32 readdata Output 32 readdatavalid Output 1
        waitrequest Output 1 writeresponsevalid Output 1 response Output 2} {
        add_interface_port $name ${prefix}${signal} $signal $direction $width
    }
}
add_interface avm avalon start
set_interface_property avm associatedClock clk_sys
set_interface_property avm associatedReset reset
foreach {key value} {addressUnits SYMBOLS bitsPerSymbol 8 burstcountUnits WORDS maximumPendingReadTransactions 16
    waitrequestAllowance 0 linewrapBursts false burstOnBurstBoundariesOnly false doStreamReads false doStreamWrites false} {
    set_interface_property avm $key $value
}
foreach {signal direction width} {address Output 32 burstcount Output 7 read Output 1 byteenable Output 16
    waitrequest Input 1 readdata Input 128 readdatavalid Input 1 response Input 2} {
    add_interface_port avm avm_$signal $signal $direction $width
}
# Write-only 128-bit HPS DDR capture window master in clk_sys.
foreach {name width} {win 128} {
    add_interface $name avalon start
    set_interface_property $name associatedClock clk_sys
    set_interface_property $name associatedReset machine_reset
    foreach {key value} {addressUnits SYMBOLS bitsPerSymbol 8 burstcountUnits WORDS
        maximumPendingReadTransactions 32 maximumPendingWriteTransactions 16 waitrequestAllowance 0 linewrapBursts false
        burstOnBurstBoundariesOnly false doStreamReads false doStreamWrites false} {
        set_interface_property $name $key $value
    }
    foreach {signal direction bits} [list address Output 32 burstcount Output 8 read Output 1 write Output 1 \
            writedata Output $width byteenable Output [expr {$width / 8}] waitrequest Input 1 \
            readdata Input $width readdatavalid Input 1 writeresponsevalid Input 1 response Input 2] {
        add_interface_port $name ${name}_$signal $signal $direction $bits
    }
}
add_interface video conduit end
foreach {port role width} {video_rgb rgb 24 video_de de 1 video_hs hs 1 video_vs vs 1} {
    add_interface_port video $port $role Output $width
}
add_interface ready conduit end
add_interface_port ready video_ready export Input 1
add_interface_port ready stream_ready stream_ready Input 1
add_interface clock_fault conduit end
add_interface_port clock_fault clock_fault export Input 1
add_interface audio conduit end
set_interface_property audio associatedClock clk_sys
add_interface_port audio audio_left left Output 16
add_interface_port audio audio_right right Output 16
add_interface_port audio exec_reset reset Output 1

# Pass the DS AXI pins through to the physical controller unchanged.
add_interface fpga_ddr conduit end
set_interface_property fpga_ddr associatedClock clk_sys
add_interface_port fpga_ddr ddram_clk clk Output 1
add_interface_port fpga_ddr memory_ready memory_ready Input 1
foreach {name direction width} {
    reset Input 1
    araddr Output 30 awaddr Output 30 arlen Output 8 awlen Output 8
    arvalid Output 1 awvalid Output 1 wvalid Output 1 wlast Output 1
    arready Input 1 awready Input 1 wready Input 1
    wdata Output 256 wstrb Output 32
    bvalid Input 1 rvalid Input 1 rlast Input 1 bresp Input 2 rresp Input 2
    rdata Input 256 bready Output 1 rready Output 1
} {
    add_interface_port fpga_ddr axi_$name axi_$name $direction $width
}
