# =============================================================================
# full_bd.tcl -- processing system for the full build: the block design of the
# existing demo (fpga/zynq_zc7020/scripts/create_ps7_project.tcl: PYNQ-Z2 board
# preset, FCLK0 = 50 MHz, M_AXI_GP0 through an interconnect to an AXI4-Lite port
# at 0x43C00000, 256 KB), generated once and read by full_build.tcl.
# Added for the receive chain's DMA (rtl/hsv_dma.v): S_AXI_HP0, 64 bits wide,
# clocked by FCLK0, as the port S_AXI_HP of the wrapper (AXI3, all 512 MB of
# DDR at 0x00000000). Builds before it used a design without this port.
#
#   vivado -mode batch -source full_bd.tcl -tclargs <dir>
# =============================================================================
set dir [lindex $argv 0]
create_project hs_bd $dir -part xc7z020clg400-1 -force
set_property board_part tul.com.tw:pynq-z2:part0:1.0 [current_project]
set_property target_language Verilog [current_project]

create_bd_design "system"
set ps7 [create_bd_cell -type ip -vlnv xilinx.com:ip:processing_system7:5.5 ps7]
apply_bd_automation -rule xilinx.com:bd_rule:processing_system7 -config {
    make_external "FIXED_IO, DDR" apply_board_preset "1" Master "Disable" Slave "Disable" } $ps7
set_property -dict [list CONFIG.PCW_FPGA0_PERIPHERAL_FREQMHZ {50} CONFIG.PCW_USE_M_AXI_GP0 {1}] $ps7
set ic [create_bd_cell -type ip -vlnv xilinx.com:ip:axi_interconnect:2.1 axi_interconnect_0]
set_property -dict [list CONFIG.NUM_MI {1} CONFIG.NUM_SI {1}] $ic
set rst [create_bd_cell -type ip -vlnv xilinx.com:ip:proc_sys_reset:5.0 rst_ps7_50M]

set fclk [get_bd_pins ps7/FCLK_CLK0]
foreach p {axi_interconnect_0/ACLK axi_interconnect_0/S00_ACLK axi_interconnect_0/M00_ACLK rst_ps7_50M/slowest_sync_clk ps7/M_AXI_GP0_ACLK} {
    connect_bd_net $fclk [get_bd_pins $p]
}
connect_bd_net [get_bd_pins ps7/FCLK_RESET0_N] [get_bd_pins rst_ps7_50M/ext_reset_in]
connect_bd_net [get_bd_pins rst_ps7_50M/interconnect_aresetn] [get_bd_pins axi_interconnect_0/ARESETN]
connect_bd_net [get_bd_pins rst_ps7_50M/peripheral_aresetn] [get_bd_pins axi_interconnect_0/S00_ARESETN] [get_bd_pins axi_interconnect_0/M00_ARESETN]
connect_bd_intf_net [get_bd_intf_pins ps7/M_AXI_GP0] [get_bd_intf_pins axi_interconnect_0/S00_AXI]

create_bd_port -dir O -type clk pl_clk
set_property CONFIG.FREQ_HZ 50000000 [get_bd_ports pl_clk]
connect_bd_net $fclk [get_bd_ports pl_clk]
create_bd_port -dir O -type rst pl_resetn
connect_bd_net [get_bd_pins rst_ps7_50M/peripheral_aresetn] [get_bd_ports pl_resetn]
create_bd_intf_port -mode Master -vlnv xilinx.com:interface:aximm_rtl:1.0 M_AXI
set_property -dict [list CONFIG.PROTOCOL {AXI4LITE} CONFIG.ADDR_WIDTH {32} CONFIG.DATA_WIDTH {32} CONFIG.FREQ_HZ {50000000}] [get_bd_intf_ports M_AXI]
connect_bd_intf_net [get_bd_intf_pins axi_interconnect_0/M00_AXI] [get_bd_intf_ports M_AXI]
create_bd_addr_seg -range 0x40000 -offset 0x43C00000 [get_bd_addr_spaces ps7/Data] [get_bd_addr_segs M_AXI/Reg] SEG_hs

set_property -dict [list CONFIG.PCW_USE_S_AXI_HP0 {1} CONFIG.PCW_S_AXI_HP0_DATA_WIDTH {64}] $ps7
connect_bd_net $fclk [get_bd_pins ps7/S_AXI_HP0_ACLK]
make_bd_intf_pins_external [get_bd_intf_pins ps7/S_AXI_HP0]
set_property name S_AXI_HP [get_bd_intf_ports S_AXI_HP0_0]
set_property CONFIG.FREQ_HZ 50000000 [get_bd_intf_ports S_AXI_HP]
set_property CONFIG.ASSOCIATED_BUSIF {M_AXI:S_AXI_HP} [get_bd_ports pl_clk]
assign_bd_address -target_address_space [get_bd_addr_spaces S_AXI_HP] [get_bd_addr_segs ps7/S_AXI_HP0/HP0_DDR_LOWOCM]
puts "HP address map: [get_bd_addr_segs -of_objects [get_bd_addr_spaces S_AXI_HP]] [get_property OFFSET [get_bd_addr_segs -of_objects [get_bd_addr_spaces S_AXI_HP]]] [get_property RANGE [get_bd_addr_segs -of_objects [get_bd_addr_spaces S_AXI_HP]]]"
validate_bd_design
save_bd_design

set bd [get_files system.bd]
set_property synth_checkpoint_mode None $bd
generate_target all $bd
make_wrapper -files $bd -top
puts "BD_DONE [get_property DIRECTORY [current_project]]"
