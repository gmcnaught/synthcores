# worst setup paths of the standalone project named in quartus_sta -t sta_paths.tcl PROJECT
set proj [lindex $quartus(args) 0]
project_open $proj
create_timing_netlist
read_sdc
update_timing_netlist
report_timing -setup -npaths 300 -nworst 1 -detail summary -file output_files/paths.rpt
report_timing -setup -npaths 5 -detail full_path -file output_files/paths_full.rpt
project_close
