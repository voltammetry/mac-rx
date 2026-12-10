# =============================================================================
# synth.tcl -- Builds every version for an FPGA and measures it.
#
#   vivado -mode batch -source scripts/synth.tcl
#   vivado -mode batch -source scripts/synth.tcl -tclargs <part> <period_ns> [quick]
#
# No board is needed: each version is synthesized, placed and routed
# "out of context" (as a block on its own, no pins), and the timing report
# says how fast it could be clocked.
#
#   part       FPGA to target. Default xc7a100tcsg324-1 (Artix-7, the chip on
#              the Arty A7 board; free in Vivado ML Standard).
#   period_ns  Clock period to ask for. Set it a bit faster than the design
#              can go so Vivado tries hard; the max clock is then worked out
#              as 1000 / (period - WNS) MHz. Default 2.5 ns (400 MHz).
#   quick      Only the four main versions plus a short CRC sweep.
#
# Output: build/synth/results.csv, plus one folder per version with the full
# timing and utilization reports. Then run:
#   python3 model/report.py build/synth/results.csv
# to get the tables and plots.
# =============================================================================
set root  [file normalize [file join [file dirname [info script]] ..]]
set out   [file join $root build synth]
file mkdir $out

set part   [expr {[llength $argv] > 0 ? [lindex $argv 0] : "xc7a100tcsg324-1"}]
set period [expr {[llength $argv] > 1 ? [lindex $argv 1] : 2.5}]
set quick  [expr {[llength $argv] > 2 && [lindex $argv 2] eq "quick"}]

# {kind name top W DPIPE NPARTS}
set cfgs {
  {rx  V1          mac_rx 1  0 4}
  {rx  V2          mac_rx 8  0 4}
  {rx  V3          mac_rx 8  1 4}
  {rx  V4          mac_rx 16 2 4}
}
if {!$quick} {
  lappend cfgs {rx V3b        mac_rx 8  2 4}
  lappend cfgs {rx V4-unsplit mac_rx 16 0 4}
  lappend cfgs {rx V4-split   mac_rx 16 1 4}
}
set crc_widths [expr {$quick ? {8 64} : {1 2 4 8 16 32 64}}]
foreach W $crc_widths {
  foreach D {0 1 2} {
    set np [expr {$W >= 16 ? $W / 4 : 4}]
    lappend cfgs [list crc crc_w${W}_d$D crc_loop_bench $W $D $np]
  }
}

set csv [file join $out results.csv]
set fh [open $csv w]
puts $fh "kind,name,W,DPIPE,NPARTS,part,period_ns,wns_ns,fmax_mhz,luts,ffs,logic_levels,path_delay_ns,start,end"
close $fh

proc util_count {rpt pattern} {
  if {[regexp -line "^\\|\\s*$pattern\\s*\\|\\s*(\\d+)" $rpt -> n]} { return $n }
  return -1
}

foreach cfg $cfgs {
  lassign $cfg kind name top W D NP
  puts "\n================ $name  ($top W=$W DPIPE=$D) ================"
  set dir [file join $out $name]
  file mkdir $dir

  create_project -in_memory -part $part
  read_verilog -sv [list [file join $root rtl crc32_pkg.sv] [file join $root rtl $top.sv]]
  set xdc [file join $dir clock.xdc]
  set xf [open $xdc w]
  puts $xf "create_clock -name clk -period $period \[get_ports clk\]"
  close $xf
  read_xdc -mode out_of_context $xdc

  synth_design -top $top -part $part -mode out_of_context \
    -generic W=$W -generic DPIPE=$D -generic NPARTS=$NP
  opt_design
  place_design
  phys_opt_design
  route_design

  set path [lindex [get_timing_paths -setup -max_paths 1 -nworst 1] 0]
  set wns   [get_property SLACK $path]
  set lvls  [get_property LOGIC_LEVELS $path]
  set delay [get_property DATAPATH_DELAY $path]
  set sp    [get_property STARTPOINT_PIN $path]
  set ep    [get_property ENDPOINT_PIN $path]
  set fmax  [format %.1f [expr {1000.0 / ($period - $wns)}]]

  set urpt [report_utilization -return_string]
  set luts [util_count $urpt {(?:Slice|CLB) LUTs\*?}]
  set ffs  [util_count $urpt {(?:Slice|CLB) Registers}]

  report_timing_summary -file [file join $dir timing_summary.rpt]
  report_timing -max_paths 10 -nworst 1 -file [file join $dir worst_paths.rpt]
  report_utilization -file [file join $dir utilization.rpt]

  set fh [open $csv a]
  puts $fh [join [list $kind $name $W $D $NP $part $period $wns $fmax $luts $ffs $lvls $delay \
                       "\"$sp\"" "\"$ep\""] ,]
  close $fh
  puts ">>> $name: Fmax = $fmax MHz  (WNS $wns ns, $lvls logic levels, $luts LUTs, $ffs FFs)"
  puts ">>>   slowest path: $sp -> $ep"

  close_project
}
puts "\nDone. Results in $csv"
puts "Next: python3 [file join $root model report.py] $csv"
