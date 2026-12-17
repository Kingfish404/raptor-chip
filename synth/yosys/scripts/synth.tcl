set top $::env(YS_TOP)
set out $::env(YS_OUT)
set FOUNDRY_PATH $::env(YS_FOUNDRY_PATH)
set platform_config_dir $::env(YS_PLATFORM_DIR)
set period_ns $::env(YS_PERIOD_NS)

yosys -import

file mkdir $out
source "$platform_config_dir/yosys_config.tcl"

set liberty_args {}
set stat_liberty_args {}
foreach lib $LIB_FILES {
    read_liberty -lib -ignore_miss_func $lib
    lappend liberty_args -liberty $lib
    lappend stat_liberty_args -liberty $lib
}
foreach lib $::env(YS_SRAM_LIB_FILES) {
    read_liberty -lib -ignore_miss_func $lib
    lappend stat_liberty_args -liberty $lib
}

set slang_cmd [concat read_slang $::env(YS_SLANG_FLAGS) --top $top $::env(YS_SV_FILES)]
read_slang {*}[lrange $slang_cmd 1 end]
hierarchy -check -top $top
# Parameter contracts are checked at elaboration in RTL. Unexpected assertion
# cells are an error here, rather than silently removed from the netlist.
select -assert-none {t:$check} {t:$assert} {t:$assume} {t:$cover}
# Check live connectivity before synthesis/undriven normalization can hide a
# missing functional driver. Ordinary opt removes transient frontend mux loops.
opt
check -assert
set synth_args [list -top $top -nofsm]
# -nofsm works around Yosys 0.72 fsm_extract ConstEval crash (#6676) on coupled
# FSMs and preserves explicit RTL state encodings for Liberty ABC mapping.
if {[info exists ::env(YS_SYNTH_SHARE)] && $::env(YS_SYNTH_SHARE) eq "0"} {
    lappend synth_args -noshare
}
if {[info exists ::env(YS_SYNTH_GENERIC_ABC)] && $::env(YS_SYNTH_GENERIC_ABC) eq "0"} {
    # The later liberty ABC pass still maps cells and checks the same timing target.
    # Skip synth's extra generic ABC pass for large composition blocks.
    lappend synth_args -noabc
}
synth {*}$synth_args
opt -purge

set dont_use_args {}
if {[info exists DONT_USE_CELLS]} {
    foreach cell $DONT_USE_CELLS {
        lappend dont_use_args -dont_use $cell
    }
}

if {[info exists ADDER_MAP_FILE] && $ADDER_MAP_FILE ne ""} {
    extract_fa
    techmap -map $ADDER_MAP_FILE
    techmap
    opt -fast -purge
}
if {[info exists LATCH_MAP_FILE] && $LATCH_MAP_FILE ne ""} {
    techmap -map $LATCH_MAP_FILE
}

dfflibmap {*}$liberty_args {*}$dont_use_args
opt -undriven
set abc_args {}
if {[info exists ::env(YS_SYNTH_ABC_SCRIPT)] && $::env(YS_SYNTH_ABC_SCRIPT) eq "fast"} {
    lappend abc_args -script scripts/abc_fast.script
}
if {[info exists ABC_DRIVER_CELL] && [info exists ABC_LOAD_IN_FF]} {
    set abc_constr "$out/abc.constr"
    set constr_file [open $abc_constr w]
    puts $constr_file "set_driving_cell $ABC_DRIVER_CELL"
    puts $constr_file "set_load $ABC_LOAD_IN_FF"
    close $constr_file
    lappend abc_args -constr $abc_constr
}
abc -D [expr {$period_ns * 1000.0}] {*}$abc_args {*}$liberty_args {*}$dont_use_args
setundef -zero
splitnets
hilomap -singleton -hicell {*}$TIEHI_CELL_AND_PORT -locell {*}$TIELO_CELL_AND_PORT
insbuf -buf {*}$MIN_BUF_CELL_AND_PORTS
opt_clean -purge

check -assert
tee -o $out/$top.stat.rpt stat {*}$stat_liberty_args
write_json $out/$top.json
write_verilog -noattr -noexpr -nohex -nodec $out/$top.netlist.v
