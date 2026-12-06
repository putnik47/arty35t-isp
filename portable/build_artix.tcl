# The same cores in the same harness as build_lattice.py, for the Arty A7-35T part:
#   vivado -mode batch -source portable/build_artix.tcl -tclargs <isp_top|csi2_rx_isp>
set top [lindex $argv 0]
set root [file normalize [file dirname [info script]]/..]
set out $root/out/artix_harness
file mkdir $out
read_verilog -sv [lmap f {rtl/csi2_pkg.sv rtl/csi2_rx.sv rtl/pix_fifo.sv rtl/isp_demosaic.sv rtl/isp_color.sv
    rtl/isp_top.sv rtl/csi2_rx_isp.sv portable/harness.sv} {string cat $root/ $f}]
synth_design -top pnr_$top -part xc7a35ticsg324-1L
create_clock -name clk -period 10 [get_ports clk]
opt_design
place_design
route_design
report_utilization -hierarchical -file $out/$top.util.rpt
report_timing_summary -file $out/$top.timing.rpt
set wns [get_property SLACK [get_timing_paths -max_paths 1 -setup]]
puts "ARTIX_RESULT top=$top WNS=$wns Fmax=[format %.1f [expr {1000.0 / (10.0 - $wns)}]]"
