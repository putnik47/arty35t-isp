# Out-of-context synthesis + implementation for the Arty A7-35T part:
#   vivado -mode batch -source synth_isp.tcl [-tclargs <top> [clock_ns]]
#   top: isp_top (default) or csi2_isp_top (CSI-2 TX + RX + FIFO + ISP)
# Reports go to out/synth/<top>/. Default clock 10 ns (100 MHz, the SoC clock).
set top    [expr {[llength $argv] > 0 ? [lindex $argv 0] : "isp_top"}]
set period [expr {[llength $argv] > 1 ? [lindex $argv 1] : 10.0}]
set here [file dirname [file normalize [info script]]]
set out  $here/out/synth/$top
file mkdir $out

set srcs {isp_demosaic.sv isp_color.sv isp_top.sv}
if {$top eq "csi2_isp_top"} {
    set srcs [concat {csi2_pkg.sv csi2_rx.sv csi2_tx.sv pix_fifo.sv} $srcs {csi2_isp_top.sv}]
}
read_verilog -sv [lmap f $srcs {string cat $here/rtl/ $f}]
synth_design -top $top -part xc7a35ticsg324-1L -mode out_of_context
create_clock -name clk -period $period [get_ports clk]
opt_design
place_design
route_design
report_utilization    -file $out/utilization.rpt
report_utilization    -hierarchical -file $out/utilization_hier.rpt
report_timing_summary -file $out/timing.rpt
set wns [get_property SLACK [get_timing_paths -max_paths 1 -nworst 1 -setup]]
puts "ISP_RESULT top=$top period=${period}ns WNS=$wns"
