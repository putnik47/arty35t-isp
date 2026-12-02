# Out-of-context synthesis + implementation of isp_top for the Arty A7-35T part:
#   vivado -mode batch -source synth_isp.tcl [-tclargs <clock_ns>]
# Reports go to out/synth/. Default clock 10 ns (100 MHz, the SoC clock).
set period [expr {[llength $argv] > 0 ? [lindex $argv 0] : 10.0}]
set here [file dirname [file normalize [info script]]]
set out  $here/out/synth
file mkdir $out

read_verilog -sv [list $here/rtl/isp_demosaic.sv $here/rtl/isp_color.sv $here/rtl/isp_top.sv]
synth_design -top isp_top -part xc7a35ticsg324-1L -mode out_of_context
create_clock -name clk -period $period [get_ports clk]
opt_design
place_design
route_design
report_utilization    -file $out/utilization.rpt
report_utilization    -hierarchical -file $out/utilization_hier.rpt
report_timing_summary -file $out/timing.rpt
set wns [get_property SLACK [get_timing_paths -max_paths 1 -nworst 1 -setup]]
puts "ISP_RESULT period=${period}ns WNS=$wns"
