# Search the fixed, mapped design for zero setup slack. Recompute both
# interface budgets on every trial, including the synchronous reset input.
foreach lib $::env(STA_LIB_FILES) {
    read_liberty $lib
}
read_verilog $::env(STA_NETLIST)
link_design $::env(STA_TOP)
set_cmd_units -time ns -capacitance fF -resistance kOhm -voltage V -current mA -power mW
set clock [get_ports $::env(STA_CLK)]
set inputs {}
foreach port [get_ports -quiet *] {
    if {[get_property $port direction] eq "input" &&
        [get_property $port name] ne $::env(STA_CLK)} {
        lappend inputs $port
    }
}
set outputs [get_ports -quiet -filter "direction == output"]
set_load $::env(STA_OUTPUT_LOAD_FF) $outputs
set period $::env(STA_PERIOD)
for {set k 0} {$k < 20} {incr k} {
    if {$period <= 0} {break}
    create_clock -name core_clk -period $period $clock
    set io [expr {$period * $::env(STA_IO_DELAY_FRAC)}]
    set_input_delay $io -clock core_clk $inputs
    set_output_delay $io -clock core_clk $outputs
    set slack [worst_slack -max]
    puts "TRIAL $period $slack"
    if {abs($slack) < 0.00001} {
        puts "FMAX [expr {1000.0 / $period}]"
        exit 0
    }
    # Seed the secant method with a unit slope, then use the measured
    # sensitivity. The critical path can change between trials.
    if {$k == 0} {
        set next [expr {$period - $slack}]
    } elseif {$slack != $prev} {
        set next [expr {$period - $slack * ($period - $prior) / ($slack - $prev)}]
    } else {
        break
    }
    set prev $slack
    set prior $period
    set period $next
}
puts stderr "Setup slack did not converge"
exit 1
