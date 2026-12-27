# Evaluate the descriptor as Tcl without installing or simulating Qsys.
package provide qsys 20.1
foreach op {set_module_property add_parameter set_parameter_property add_fileset set_fileset_property add_fileset_file add_interface set_interface_property add_interface_port} {
    proc $op args [format {puts [join [linsert $args 0 %s] "\t"]} $op]
}
source [lindex $argv 0]
