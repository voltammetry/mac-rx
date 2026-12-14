# sim.tcl
# runs every testbench in vivado's simulator (xsim)
#
#   vivado -mode batch -source scripts/sim.tcl
#
# run it from the project folder (or anywhere really, paths are relative to
# this script). needs python 3 on your PATH as py, python or python3
#
# for each receiver version it writes test vectors with the python model,
# compiles and runs tb_mac_rx, and checks the output against the reference.
# then it runs the self checking crc testbench at every width up to 64 bytes
# results go in build/sim/summary.txt
set root  [file normalize [file join [file dirname [info script]] ..]]
set build [file join $root build sim]
file mkdir $build
cd $build

# find a python 3 that actually runs. on windows "python3" is often a fake
# store shortcut, so try each one and check it prints "Python 3"
proc find_python {} {
  foreach p {py python python3} {
    set exe [auto_execok $p]
    if {$exe eq ""} continue
    if {[catch {exec {*}$exe -E --version 2>@1} v]} continue
    if {[string match "Python 3*" [string trim $v]]} { return $exe }
  }
  error "python 3 not found on PATH"
}
# -E makes python ignore PYTHONPATH and friends, which can be long and messy
set py [concat [find_python] -E]
puts "using python: $py"

# run a command, print the output, return 1 if it worked
proc run {args} {
  set rc [catch {exec {*}$args 2>@1} out]
  puts $out
  return [expr {$rc == 0}]
}

# find a vivado command line tool (xvlog, xelab, xsim)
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

# elaborate a testbench. on windows xelab is a .bat wrapper that splits
# arguments at "=", so the generics go in an options file instead
proc elab {top snap generics} {
  set f [file join [pwd] $snap.opts]
  set fh [open $f w]
  foreach g $generics { puts $fh "-generic_top $g" }
  close $fh
  return [run {*}[tool xelab] $top -f $f -s $snap -timescale 1ns/1ps]
}

set summary {}
proc note {s} { global summary; lappend summary $s; puts ">>> $s" }

# compile once
set srcs [list \
  [file join $root rtl crc32_pkg.sv] \
  [file join $root rtl mac_rx.sv] \
  [file join $root rtl crc_loop_bench.sv] \
  [file join $root tb tb_mac_rx.sv] \
  [file join $root tb tb_crc_loop.sv]]
if {![run {*}[tool xvlog] -sv {*}$srcs]} {
  error "xvlog failed -- see messages above"
}

# receiver tests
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
    run {*}$py [file join $root model gen_vectors.py] $W $build
    lappend made_vectors $W
  }
  set snap rx_w${W}_d${D}
  set stim [file join $build stim_W$W.txt]
  set exp  [file join $build expected_W$W.json]
  set out  [file join $build out_w${W}_d${D}.txt]
  # the testbench reads stim.txt and writes out.txt in the run folder
  # (no plusargs, those have "=" in them too)
  if {![file exists $stim]} {
    note [format "%-4s %-11s W=%-2d DPIPE=%d  FAIL (no test vectors, python problem?)" RX $label $W $D]
    continue
  }
  file copy -force $stim [file join $build stim.txt]
  file delete -force [file join $build out.txt]
  set ok [elab tb_mac_rx $snap [list W=$W DPIPE=$D]]
  if {$ok} { set ok [run {*}[tool xsim] $snap -R] }
  if {$ok && [file exists [file join $build out.txt]]} {
    file rename -force [file join $build out.txt] $out
  } else { set ok 0 }
  if {$ok} { set ok [run {*}$py [file join $root model check_sim.py] $W $out $exp] }
  note [format "%-4s %-11s W=%-2d DPIPE=%d  %s" RX $label $W $D [expr {$ok ? "PASS" : "FAIL"}]]
}

# crc only tests
foreach W {1 2 4 8 16 32 64} {
  foreach D {0 1 2} {
    set snap crc_w${W}_d${D}
    set np [expr {$W >= 16 ? $W / 4 : 4}]
    set ok [elab tb_crc_loop $snap [list W=$W DPIPE=$D NPARTS=$np]]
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
