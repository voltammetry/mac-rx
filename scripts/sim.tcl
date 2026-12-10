# =============================================================================
# sim.tcl -- Runs every testbench in the Vivado simulator (xsim).
#
#   vivado -mode batch -source scripts/sim.tcl
#
# (run it from the project's top folder, or from anywhere -- paths are found
# relative to this script). Needs Python 3 on your PATH as python3 or python.
#
# For each receiver version it: writes test vectors with the Python model,
# compiles + runs tb_mac_rx, and checks the output against the reference.
# Then it runs the self-checking CRC testbench at every width up to 64 bytes.
# Results: build/sim/summary.txt
# =============================================================================
set root  [file normalize [file join [file dirname [info script]] ..]]
set build [file join $root build sim]
file mkdir $build
cd $build

proc find_python {} {
  foreach p {python3 python py} {
    if {[auto_execok $p] ne ""} { return $p }
  }
  error "Python 3 not found on PATH"
}
set py [find_python]

# run a command, print its output, return 1 on success
proc run {args} {
  set rc [catch {exec {*}$args 2>@1} out]
  puts $out
  return [expr {$rc == 0}]
}

# find a Vivado command-line tool (xvlog, xelab, xsim)
proc tool {name} {
  set t [auto_execok $name]
  if {$t ne ""} { return $t }
  if {[info exists ::env(XILINX_VIVADO)]} {
    foreach ext {"" .bat} {
      set p [file join $::env(XILINX_VIVADO) bin $name$ext]
      if {[file exists $p]} { return [list $p] }
    }
  }
  error "cannot find $name -- run this from the Vivado Tcl shell"
}

set summary {}
proc note {s} { global summary; lappend summary $s; puts ">>> $s" }

# ---------------------------------------------------------------- compile once
set srcs [list \
  [file join $root rtl crc32_pkg.sv] \
  [file join $root rtl mac_rx.sv] \
  [file join $root rtl crc_loop_bench.sv] \
  [file join $root tb tb_mac_rx.sv] \
  [file join $root tb tb_crc_loop.sv]]
if {![run {*}[tool xvlog] -sv {*}$srcs]} {
  error "xvlog failed -- see messages above"
}

# ------------------------------------------------------------ receiver tests
# {W DPIPE label}
set rx_cfgs {
  {1  0 V1}
  {8  0 V2}
  {8  1 V3}
  {8  2 V3b}
  {16 0 V4-unsplit}
  {16 1 V4-split}
  {16 2 V4}
}
set made_vectors {}
foreach cfg $rx_cfgs {
  lassign $cfg W D label
  if {[lsearch $made_vectors $W] < 0} {
    run $py [file join $root model gen_vectors.py] $W $build
    lappend made_vectors $W
  }
  set snap rx_w${W}_d${D}
  set stim [file join $build stim_W$W.txt]
  set exp  [file join $build expected_W$W.json]
  set out  [file join $build out_w${W}_d${D}.txt]
  set ok [run {*}[tool xelab] tb_mac_rx -generic_top "W=$W" -generic_top "DPIPE=$D" \
            -s $snap -timescale 1ns/1ps]
  if {$ok} { set ok [run {*}[tool xsim] $snap -R -testplusarg STIM=$stim -testplusarg OUT=$out] }
  if {$ok} { set ok [run $py [file join $root model check_sim.py] $W $out $exp] }
  note [format "%-4s %-11s W=%-2d DPIPE=%d  %s" RX $label $W $D [expr {$ok ? "PASS" : "FAIL"}]]
}

# ---------------------------------------------------------- CRC-only tests
foreach W {1 2 4 8 16 32 64} {
  foreach D {0 1 2} {
    set snap crc_w${W}_d${D}
    set np [expr {$W >= 16 ? $W / 4 : 4}]
    set ok [run {*}[tool xelab] tb_crc_loop -generic_top "W=$W" -generic_top "DPIPE=$D" \
              -generic_top "NPARTS=$np" -s $snap -timescale 1ns/1ps]
    set pass 0
    if {$ok} {
      catch {exec {*}[tool xsim] $snap -R 2>@1} out
      puts $out
      set pass [regexp {TB_CRC PASS} $out]
    }
    note [format "%-4s W=%-2d DPIPE=%d  %s" CRC $W $D [expr {$pass ? "PASS" : "FAIL"}]]
  }
}

set fh [open [file join $build summary.txt] w]
puts $fh [join $summary \n]
close $fh
puts "\n================ SIMULATION SUMMARY ================"
puts [join $summary \n]
puts "(saved to [file join $build summary.txt])"
