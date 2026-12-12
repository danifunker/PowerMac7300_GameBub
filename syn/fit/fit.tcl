# Out-of-context fit and timing check of the 7300 machine on the Game Bub's
# FPGA (XC7A100T-1CSG324). Run from the repository root with the Windows
# Vivado (syn/fit/run_fit.ps1 does this):
#
#   vivado -mode batch -source syn/fit/fit.tcl -tclargs <tag> <cpu_ns> <mem_ns> <impl 0|1> [NAME=VALUE ...]
#
# NAME=VALUE are fit_top's parameters: L2_KB, IC_IDXW, DC_IDXW, BTB_BITS,
# ITT_BITS (fit_top's defaults: no L2, the MiSTer CPU's sizes).
#
# Writes build/fit/<tag>/: utilisation (flat, hierarchical, RAMs), timing
# after synthesis and, with impl=1, after place and route.

set generics [lassign $argv tag cpu_ns mem_ns impl]
if {$tag eq ""} { set tag base }
if {$cpu_ns eq ""} { set cpu_ns 15.0 }
if {$mem_ns eq ""} { set mem_ns 10.0 }
if {$impl eq ""} { set impl 1 }

set root [file normalize [file join [file dirname [info script]] .. ..]]
set out  [file join $root build fit $tag]
file mkdir $out
set_param general.maxThreads 8

# The machine's files in the MiSTer .qip order (packages first), as the
# import recorded it.
set order {}
set in_order 0
foreach line [split [read [open [file join $root scripts import_ppc7300.txt]]] "\n"] {
	if {[string match "order:*" $line]} { set in_order 1; continue }
	if {$in_order && [string trim $line] ne ""} { lappend order [string trim $line] }
}
foreach f $order { read_verilog -sv [file join $root rtl ppc7300 $f] }
read_verilog -sv [file join $root syn fit fit_top.sv]

set cpu_hz [expr {int(1e9 / $cpu_ns)}]
set gargs [list -generic CPU_HZ=$cpu_hz]
# vivado.bat goes through cmd.exe, which splits NAME=VALUE at the "=":
# take either form.
for {set i 0} {$i < [llength $generics]} {incr i} {
	set g [lindex $generics $i]
	if {[string first = $g] < 0} { incr i; set g "$g=[lindex $generics $i]" }
	lappend gargs -generic $g
}
set generics [lrange $gargs 2 end]
puts "FIT $tag: cpu $cpu_ns ns, mem $mem_ns ns, $generics"
synth_design -mode out_of_context -part xc7a100tcsg324-1 -top fit_top {*}$gargs \
	-flatten_hierarchy rebuilt -directive Default

create_clock -name clk_cpu -period $cpu_ns [get_ports clk]
create_clock -name clk_mem -period $mem_ns [get_ports clk_b]
# The two domains meet only through DSPPC604_memcdc and two-flip-flop
# synchronisers (MacPPC7300.sdc says the same of the MiSTer build).
set_clock_groups -asynchronous -group clk_cpu -group clk_mem

write_checkpoint -force [file join $out synth.dcp]
report_utilization -file [file join $out synth_util.rpt]
report_utilization -hierarchical -hierarchical_depth 4 -file [file join $out synth_util_hier.rpt]
report_ram_utilization -detail -file [file join $out synth_ram.rpt]
report_timing_summary -max_paths 20 -file [file join $out synth_timing.rpt]

if {$impl} {
	opt_design
	place_design -directive Explore
	phys_opt_design -directive AggressiveExplore
	route_design -directive Explore
	write_checkpoint -force [file join $out routed.dcp]
	report_utilization -file [file join $out impl_util.rpt]
	report_utilization -hierarchical -hierarchical_depth 4 -file [file join $out impl_util_hier.rpt]
	report_timing_summary -max_paths 30 -file [file join $out impl_timing.rpt]
	report_timing -nworst 1 -max_paths 30 -sort_by group -path_type summary -file [file join $out impl_paths.rpt]
}
puts "FIT_DONE $tag"
