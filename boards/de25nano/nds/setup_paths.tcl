# SPDX-License-Identifier: GPL-3.0-or-later
# Supplement the standard STA summary for the internal or board trial.
# A single RAM word can occupy all ten entries in the default path report.
load_package sta
if {![info exists quartus(args)] || [llength $quartus(args)] == 0} {
    set top nds_session
    set output output_files
} else {
    cd [lindex $quartus(args) 0]
    set top golden_top
    set output [lindex $quartus(args) 1]
}
project_open $top
create_timing_netlist
read_sdc
update_timing_netlist
set report [open [file join $output "$top.setup_paths.rpt"] w]
puts $report "corner\tslack_ns\tfrom\tto"
set points [open [file join $output "$top.setup_points.rpt"] w]
puts $points "path_row\ttype\tlocation\tnode"
set row 0
foreach_in_collection corner [get_available_operating_conditions -all] {
    if {[get_operating_conditions_info -is_hold_only $corner]} {continue}
    set_operating_conditions $corner
    update_timing_netlist
    set name [get_operating_conditions_info -display_name $corner]
    set paths [get_timing_paths -setup -npaths 4096 -nworst 1]
    foreach_in_collection path $paths {
        set slack [get_path_info -slack $path]
        if {$slack >= 0} {continue}
        set from [get_node_info -name [get_path_info -from $path]]
        set to [get_node_info -name [get_path_info -to $path]]
        puts $report [join [list $name $slack $from $to] "\t"]
        # A retimed endpoint may be named after its enable. Keep the actual
        # arrival chain, in order, keyed by the data row across all corners.
        incr row
        foreach_in_collection point [get_path_info -arrival_points $path] {
            set node [get_point_info -node $point]
            if {$node eq ""} {continue}
            puts $points [join [list $row [get_point_info -type $point] \
                [get_point_info -location $point] [get_node_info -name $node]] "\t"]
        }
    }
}
close $report
close $points
delete_timing_netlist
project_close
