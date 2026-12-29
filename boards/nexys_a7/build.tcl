# Builds the nexys_a7_demo bitstream in the current directory.
# Run it with `make vivado`, which passes: <part> <constraints.xdc> <sources.v>...
# Any error makes Vivado exit non-zero in batch mode.

set top     nexys_a7_demo
set part    [lindex $argv 0]
set xdc     [lindex $argv 1]
set sources [lrange $argv 2 end]

read_verilog $sources
read_xdc $xdc

synth_design -top $top -part $part
opt_design
place_design
route_design

report_utilization    -file utilization.rpt
report_timing_summary -file timing.rpt
report_drc            -file drc.rpt

# Do not hand over a bitstream that misses timing.
foreach check {setup hold} {
    set slack [get_property SLACK [get_timing_paths -$check]]
    if {$slack eq "" || $slack < 0} {
        error "$check timing not met (worst slack: '$slack' ns), see [file normalize timing.rpt]"
    }
    puts "Worst $check slack: $slack ns"
}

write_checkpoint -force $top.dcp
write_bitstream  -force $top.bit
