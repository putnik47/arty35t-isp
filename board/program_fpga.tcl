# From github.com/putnik47/arty35t-eth. Program the FPGA over JTAG (volatile):
#   vivado -mode batch -source board/program_fpga.tcl -tclargs out/board/video_top.bit

if {[llength $argv] < 1} {
    error "Usage: vivado -mode batch -source program_fpga.tcl -tclargs <path_to.bit>"
}
set bitfile [lindex $argv 0]

open_hw_manager
connect_hw_server
open_hw_target

set dev [lindex [get_hw_devices] 0]
current_hw_device $dev
refresh_hw_device -update_hw_probes false $dev

set_property PROGRAM.FILE $bitfile $dev
program_hw_devices $dev

puts "PROGRAM_OK: $bitfile"

close_hw_target
close_hw_manager
