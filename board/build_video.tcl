# Non-project build of the stage 4a bitstream:
#   vivado -mode batch -source board/build_video.tcl
# Output: out/board/video_top.bit, timing and utilization reports.
set here [file dirname [file normalize [info script]]]
set root [file dirname $here]
set out  $root/out/board
file mkdir $out

set rtl {csi2_pkg.sv csi2_rx.sv csi2_tx.sv pix_fifo.sv isp_demosaic.sv isp_color.sv isp_top.sv
         csi2_isp_top.sv pattern_gen.sv async_fifo.sv udp_video_tx.sv eth_ctrl_rx.sv uart.sv frame_loader.sv video_core.sv}
read_verilog -sv [lmap f $rtl {string cat $root/rtl/ $f}]
read_verilog [list $here/clk_25m_gen.v $here/reset_gen.v]
read_verilog -sv $here/video_top.sv
read_xdc $here/video_top.xdc

synth_design -top video_top -part xc7a35ticsg324-1L -include_dirs $root/rtl
opt_design
place_design
phys_opt_design
route_design
report_timing_summary -file $out/timing.rpt
report_utilization    -file $out/utilization.rpt
report_utilization    -hierarchical -file $out/utilization_hier.rpt
set wns [get_property SLACK [get_timing_paths -max_paths 1 -nworst 1 -setup]]
set whs [get_property SLACK [get_timing_paths -max_paths 1 -nworst 1 -hold]]
puts "VIDEO_RESULT WNS=$wns WHS=$whs"
write_bitstream -force $out/video_top.bit
