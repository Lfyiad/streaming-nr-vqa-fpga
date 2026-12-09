# build_hdmi_loop.tcl — HDMI IN -> HDMI OUT loop-through (non-project flow)
set here [file normalize [file dirname [info script]]]
set root [file normalize "$here/.."]
set rep  "$root/vivado/reports"
# USE_MSCN_SCORE = 1 is the configuration of the published build (5,161 LUT).
# It routes q8/q9 into head slots 8/9, whose deployed weights are zero, so the
# score is unchanged either way; = 0 ties those inputs off and synthesises to
# 5,125 LUT / 5,023 FF.  Keep 1 to reproduce the numbers in the paper.
set use_mscn_score 1
if {$argc > 0} { set rep [file normalize [lindex $argv 0]] }
if {$argc > 1} { set use_mscn_score [lindex $argv 1] }
file mkdir $rep

read_verilog $root/rtl/ip/mmcm.v
read_verilog $root/rtl/ip/mmcm_clk_wiz.v
read_verilog $root/rtl/ip/edid_rom.v

foreach f [glob "$root/rtl/hdmi_in/*.v"] {
    read_verilog $f
}
foreach f [glob "$root/rtl/hdmi_out/*.v"] {
    read_verilog $f
}

if {[info exists ::env(VQA_EXPLICIT_XPM)]} {
    read_verilog -sv $::env(XILINX_VIVADO)/data/ip/xpm/xpm_memory/hdl/xpm_memory.sv
}
read_verilog $root/rtl/uart_tx.v
read_verilog $root/rtl/vqa_stats.v
read_verilog $root/rtl/vqa_flow.v
read_verilog $root/rtl/vqa_nss.v
read_verilog $root/rtl/vqa_clip.v
set head_source $root/rtl/vqa_head.v
if {$argc > 2} {
    # Keep the calibrated coefficients with their bitstream and preserve historical builds.
    set source_fd [open $head_source r]
    set head_text [read $source_fd]
    close $source_fd
    set params_fd [open [lindex $argv 2] r]
    set params [read $params_fd]
    close $params_fd
    set include_line {`include "vqa_head_params.vh"}
    if {[string first $include_line $head_text] < 0} { error "head parameter include missing" }
    set head_source $rep/vqa_head_calibrated.v
    set head_fd [open $head_source w]
    puts $head_fd [string map [list $include_line $params] $head_text]
    close $head_fd
}
read_verilog $head_source
read_verilog $root/rtl/vqa_feat3.v
read_verilog $root/rtl/vqa_motion.v
read_verilog $root/rtl/vqa_hdmi_loop_top.v
set mode_flags {}
set xdc $root/constr/vqa_hdmi_loop.xdc
if {$argc > 3} {
    if {[lindex $argv 3] ne "720p60"} {error "unsupported video mode"}
    set mode_flags {-verilog_define VQA_720P}
    set fd [open $xdc r]
    set constraints [read $fd]
    close $fd
    set xdc $rep/hdmi_720p.xdc
    set fd [open $xdc w]
    puts $fd [string map {{-period 6.734} {-period 13.468} {0.000 3.367} {0.000 6.734}} $constraints]
    close $fd
}
if {[info exists ::env(VQA_DIAG)]} {
    lappend mode_flags -verilog_define VQA_DIAG
    puts "=== DIAGNOSTIC BUILD: VQA_DIAG ==="
}
read_xdc $xdc

# rtl/vqa_clip.v loads its reciprocal table with a relative path:
#   initial $readmemh("recip.mem", recip_mem);
# Vivado resolves that path against the process working directory, so
# synthesis is launched from rtl/ and the table is found without a copy.
cd $root/rtl

synth_design {*}$mode_flags -top vqa_hdmi_loop_top -part xc7a35tfgg484-2 -generic USE_MSCN_SCORE=$use_mscn_score -include_dirs $root/rtl
report_utilization    -file $rep/hdmi_loop_util_synth.rpt
report_timing_summary -file $rep/hdmi_loop_timing_synth.rpt -delay_type max
opt_design -directive Explore
place_design
phys_opt_design -directive AggressiveExplore
route_design
report_utilization    -file $rep/hdmi_loop_util_impl.rpt
report_timing_summary -file $rep/hdmi_loop_timing_impl.rpt -delay_type min_max
write_checkpoint -force $rep/hdmi_loop_post_route.dcp
set_property BITSTREAM.CONFIG.SPI_BUSWIDTH 4 [current_design]
set_property CONFIG_MODE SPIx4 [current_design]
set_property BITSTREAM.CONFIG.CONFIGRATE 50 [current_design]
set_property BITSTREAM.CONFIG.SPI_FALL_EDGE Yes [current_design]
set_property BITSTREAM.CONFIG.UNUSEDPIN PULLUP [current_design]
set_property CFGBVS VCCO [current_design]
set_property CONFIG_VOLTAGE 3.3 [current_design]
set_property BITSTREAM.GENERAL.COMPRESS true [current_design]
write_bitstream -force $rep/hdmi_loop.bit
puts "=== HDMI LOOP BUILD DONE ==="


