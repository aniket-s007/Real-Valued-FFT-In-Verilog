# build_bitstream.tcl -- batch Vivado flow: RFFT core + AXI-Lite wrapper +
# Zynq PS7 block design -> rfft16.bit + rfft16.hwh for the PYNQ-Z2.
#
#   cd pynq/build && vivado -mode batch -source ../scripts/build_bitstream.tcl
#   (or just `make bitstream` from pynq/)
#
# Optional: set the environment variable FCLK_MHZ (default 66.7) to build at a
# different fabric clock. The design meets timing at 66.7 MHz (WNS +0.76 ns),
# so its limit is about 70 MHz; 100 MHz does not meet timing. The critical path
# is in stage3: switch -> BF -> DSP multiply -> shift -> register.

set script_dir [file dirname [file normalize [info script]]]
set pynq_dir   [file normalize $script_dir/..]
set core_rtl   [file normalize $pynq_dir/../rtl]
set proj_name  rfft16
set bd_name    rfft_bd
set deploy_dir $pynq_dir/deploy

# The Vivado project is created outside the repository, in a short writable
# path: Vivado fails with ERROR 17-1293 if the project folder is read-only.
# Override with the environment variable RFFT_BUILD_DIR.
set build_root [file normalize "$::env(USERPROFILE)/rfft16_build"]
if {[info exists ::env(RFFT_BUILD_DIR)]} { set build_root [file normalize $::env(RFFT_BUILD_DIR)] }
set proj_dir $build_root/$proj_name
puts "BUILD: project directory = $proj_dir"

set fclk_mhz 66.7
if {[info exists ::env(FCLK_MHZ)]} { set fclk_mhz $::env(FCLK_MHZ) }
puts "BUILD: fabric clock = $fclk_mhz MHz"

# project
create_project -force $proj_name $proj_dir -part xc7z020clg400-1
set_property board_part tul.com.tw:pynq-z2:part0:1.0 [current_project]

set rtl_files [list]
foreach f {real_bf rotator switch1 stage1 stage2 stage3 stage4
           top_stage1_stage2 top_stage1_stage2_stage3 top_stage1_stage2_stage3_stage4} {
    lappend rtl_files $core_rtl/$f.v
}
lappend rtl_files [file normalize $pynq_dir/../axi/rfft16_axil.v]
add_files -norecurse $rtl_files
update_compile_order -fileset sources_1

# block design: PS7 + AXI interconnect + wrapper
create_bd_design $bd_name

set ps [create_bd_cell -type ip -vlnv xilinx.com:ip:processing_system7:5.5 processing_system7_0]
apply_bd_automation -rule xilinx.com:bd_rule:processing_system7 \
    -config {make_external "FIXED_IO, DDR" apply_board_preset "1" Master "Disable" Slave "Disable"} $ps
set_property -dict [list \
    CONFIG.PCW_USE_M_AXI_GP0 {1} \
    CONFIG.PCW_FPGA0_PERIPHERAL_FREQMHZ $fclk_mhz] $ps

create_bd_cell -type module -reference rfft16_axil rfft16_axil_0

apply_bd_automation -rule xilinx.com:bd_rule:axi4 \
    -config {Clk_master {Auto} Clk_slave {Auto} Clk_xbar {Auto} \
             Master {/processing_system7_0/M_AXI_GP0} Slave {/rfft16_axil_0/s_axi} \
             ddr_seg {Auto} intc_ip {New AXI Interconnect} master_apm {0}} \
    [get_bd_intf_pins rfft16_axil_0/s_axi]

assign_bd_address
validate_bd_design
save_bd_design

puts "BUILD: address map"
foreach seg [get_bd_addr_segs -of_objects [get_bd_addr_spaces processing_system7_0/Data]] {
    puts "ADDR [get_property name $seg] offset [get_property offset $seg] range [get_property range $seg]"
}

# HDL wrapper, top, implementation
set wrapper [make_wrapper -files [get_files $bd_name.bd] -top]
add_files -norecurse $wrapper
set_property top ${bd_name}_wrapper [current_fileset]
update_compile_order -fileset sources_1

launch_runs impl_1 -to_step write_bitstream -jobs 4
wait_on_run impl_1

if {[get_property PROGRESS [get_runs impl_1]] ne "100%"} {
    puts "BUILD FAILED: impl_1 did not finish (status: [get_property STATUS [get_runs impl_1]])"
    exit 1
}

# timing gate: a bitstream that fails timing still gets written and then
# gives silently wrong numbers on the board
open_run impl_1
set wns [get_property STATS.WNS [get_runs impl_1]]
set whs [get_property STATS.WHS [get_runs impl_1]]
file mkdir $deploy_dir
report_timing_summary -file $deploy_dir/rfft16_timing.rpt
report_utilization    -file $deploy_dir/rfft16_utilization.rpt
puts "BUILD: WNS = $wns ns, WHS = $whs ns at $fclk_mhz MHz"
if {$wns < 0 || $whs < 0} {
    puts "BUILD FAILED: timing not met (WNS $wns, WHS $whs) -- do not use this bitstream; try a lower FCLK_MHZ, e.g. 58.8"
    exit 1
}

# deploy: .bit and .hwh must share a base name
set bit [glob $proj_dir/$proj_name.runs/impl_1/*.bit]
set hwh [glob $proj_dir/$proj_name.gen/sources_1/bd/$bd_name/hw_handoff/$bd_name.hwh]
file copy -force $bit $deploy_dir/rfft16.bit
file copy -force $hwh $deploy_dir/rfft16.hwh
foreach f {rfft16_sw.py rfft16_pynq.ipynb} {
    if {[file exists $pynq_dir/host/$f]} { file copy -force $pynq_dir/host/$f $deploy_dir/$f }
}
puts "BUILD OK: $deploy_dir/rfft16.bit + rfft16.hwh (WNS $wns ns at $fclk_mhz MHz)"
exit 0
