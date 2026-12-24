# Invoked by fpga_build.py with an immutable source snapshot and generated config.
if {$argc != 2} {error "usage: fpga_build.tcl config.tcl ip-check|peripheral-synth|synth|build"}
source [lindex $argv 0]
set action [lindex $argv 1]
set sources [file join $out sources]
set_param general.maxThreads $jobs
# A MIG calibration ELF or Boot ROM hex file that failed to initialize cannot produce a valid image.
set_msg_config -id {Memdata 28-122} -new_severity ERROR
set_msg_config -id {Synth 8-4445} -new_severity ERROR
create_project -force fpga_board [file join $out vivado] -part $part
set_property target_language Verilog [current_project]
set_property simulator_language Mixed [current_project]
set_property include_dirs [list $sources] [current_fileset]
if {$action eq "peripheral-synth"} {
    read_verilog -sv [file join $sources soc_sources.sv]
    read_verilog -sv [file join $sources peripheral_top.sv]
    set xdc [file join $out peripheral.xdc]
    set fd [open $xdc w]
    set period [expr {1000.0 / $clock_mhz}]
    set io_delay [expr {$period * 0.2}]
    puts $fd "create_clock -name sys -period $period \[get_ports clk\]"
    set data_inputs {[get_ports -filter {DIRECTION == IN && NAME != clk}]}
    puts $fd "set_input_delay $io_delay -clock sys $data_inputs"
    puts $fd "set_output_delay $io_delay -clock sys \[get_ports -filter {DIRECTION == OUT}\]"
    close $fd
    read_xdc $xdc
    synth_design -mode out_of_context -top rapt_soc_bus_syn_top -part $part
    report_utilization -hierarchical -file [file join $out peripheral_utilization.rpt]
    report_timing_summary -file [file join $out peripheral_timing.rpt]
    write_checkpoint -force [file join $out peripheral.dcp]
    # Check the actual synthesized writable memories, not just an RTL attribute.
    if {[llength [get_cells -quiet -hier -filter {REF_NAME =~ RAMB* && NAME =~ *sram*}]] == 0} {
        error "Scratch SRAM did not infer block RAM"
    }
    if {!$with_ddr && [llength [get_cells -quiet -hier -filter {REF_NAME =~ RAMB* && NAME =~ *g_ram*}]] == 0} {
        error "Main RAM did not infer block RAM"
    }
    close_project
    exit 0
}
read_verilog -sv [file join $sources board_sources.sv]
set_property top $top [current_fileset]
read_xdc [file join $sources board.xdc]
if {[info exists with_jtag_debug] && $with_jtag_debug} {
    read_xdc [file join $sources debug_tck.xdc]
}
if {[info exists with_jtag_pins] && $with_jtag_pins} {
    read_xdc [file join $sources jtag.xdc]
}
if {$with_ethernet} {read_xdc [file join $sources ethernet.xdc]}
if {$with_cm005_bridge} {read_xdc [file join $sources cm005_pins.xdc]}
if {$with_ddr} {
    source [file join $sources create_ip.tcl]
    read_xdc [file join $sources ddr4.xdc]
}
if {$with_sampling} {
    create_ip -name jtag_axi -vendor xilinx.com -library ip -module_name rapt_replay_jtag
    set_property -dict [list CONFIG.PROTOCOL {0} CONFIG.M_AXI_DATA_WIDTH {64} \
        CONFIG.M_AXI_ADDR_WIDTH {32} CONFIG.M_AXI_ID_WIDTH {4}] [get_ips rapt_replay_jtag]
    generate_target all [get_ips rapt_replay_jtag]
}
update_compile_order -fileset sources_1
if {$action eq "ip-check"} {
    if {$with_ddr} {
        set_property generate_synth_checkpoint false [get_files -all *.xci]
        update_compile_order -fileset sources_1
    }
    # Elaborating the real generated IP catches port/width/configuration errors.
    synth_design -rtl -name rtl_check -top $top -part $part
    report_drc -file [file join $out elaboration_drc.rpt]
    close_project
    exit 0
}
set is_high_density [expr {[info exists high_density] && $high_density}]
if {$is_high_density && [string match "xcku5p-*" $part]} {
    set_property STEPS.SYNTH_DESIGN.ARGS.DIRECTIVE AreaOptimized_high [get_runs synth_1]
}
set synth_more_opts [list -fanout_limit [expr {$is_high_density ? 128 : 24}]]
if {[info exists no_timing_driven] && $no_timing_driven} {
    lappend synth_more_opts -no_timing_driven
}
set_property STEPS.SYNTH_DESIGN.ARGS.FLATTEN_HIERARCHY rebuilt [get_runs synth_1]
set_property STEPS.SYNTH_DESIGN.ARGS.RESOURCE_SHARING \
    [expr {$is_high_density ? "auto" : "off"}] [get_runs synth_1]
set_property STEPS.SYNTH_DESIGN.ARGS.NO_LC [expr {!$is_high_density}] [get_runs synth_1]
set_property -name {STEPS.SYNTH_DESIGN.ARGS.MORE OPTIONS} \
    -value [join $synth_more_opts " "] -objects [get_runs synth_1]
launch_runs synth_1 -jobs $jobs
wait_on_run synth_1
if {[get_property PROGRESS [get_runs synth_1]] ne "100%"} {error "Board synthesis failed"}
open_run synth_1
if {$with_cm005_bridge} {source [file join $sources cm005_timing.tcl]}
if {$with_ddr} {
    set ddr_ref [get_clocks -quiet -of_objects [get_ports $ddr_clock_port]]
    if {[llength $ddr_ref] != 1} {error "Expected exactly one MIG reference clock"}
    # MIG inserts a debug hub even with optional debug signals disabled. Supply
    # the free-running board reference explicitly (AMD UG908).
    set hub [get_debug_cores -quiet dbg_hub]
    if {[llength $hub]} {
        disconnect_debug_port dbg_hub/clk
        if {$with_ethernet || $with_cm005_bridge} {
            # The native core clock is free-running after power-on. Reuse it
            # so the hub does not consume the MMCM next to the RGMII RX pins.
            connect_debug_port dbg_hub/clk [get_nets clk]
            set hub_hz [expr {int($clock_mhz * 1000000)}]
        } else {
            connect_debug_port dbg_hub/clk [get_nets clk_ref]
            set hub_hz $reference_hz
        }
        set_property C_CLK_INPUT_FREQ_HZ $hub_hz $hub
        set_property C_ENABLE_CLK_DIVIDER [expr {$hub_hz > 100000000}] $hub
    }
}
write_checkpoint -force [file join $out synthesized.dcp]
report_utilization -hierarchical -file [file join $out synth_utilization.rpt]
report_utilization -file [file join $out synth_utilization_summary.rpt]
report_timing_summary -max_paths 10 -file [file join $out synth_timing.rpt]
if {$action eq "synth"} {close_project; exit 0}
if {$action ne "build"} {error "Unknown action: $action"}
file delete -force [file join $out timing.pass]
set sys_clk [get_clocks -quiet -of_objects [get_nets -quiet clk]]
set use_sys_margin [expr {
    [info exists sys_setup_margin_ns] && $sys_setup_margin_ns > 0 && [llength $sys_clk] == 1
}]
if {$use_sys_margin} {
    set_clock_uncertainty -setup -from $sys_clk -to $sys_clk $sys_setup_margin_ns
}
if {$is_high_density} {
    opt_design -directive ExploreArea
} else {
    opt_design
}
if {$with_ethernet} {source [file join $sources ethernet_cdc.tcl]}
set board_placement [file join $sources board_placement.tcl]
if {[file isfile $board_placement]} {source $board_placement}
place_design -directive Explore
# Measure the worst setup path across all clocks with the placement margin
# still applied. Limit dense designs to one Explore pass, including the MIG.
set placed_paths [get_timing_paths -quiet -delay_type max -max_paths 1]
if {![llength $placed_paths]} {error "No post-place setup paths found"}
set placed_wns [get_property SLACK [lindex $placed_paths 0]]
if {![string is double -strict $placed_wns] || !(abs($placed_wns) < Inf)} {
    error "Invalid post-place setup slack: $placed_wns"
}
set placed_opt skip
if {$placed_wns < -0.15 && !$is_high_density} {
    set placed_opt AggressiveExplore
} elseif {$placed_wns < 0.20} {
    set placed_opt Explore
}
puts "INFO: post-place WNS $placed_wns ns, physical optimization: $placed_opt"
if {$placed_opt ne "skip"} {
    phys_opt_design -directive $placed_opt
}
if {$use_sys_margin} {
    set route_margin [expr {$sys_setup_margin_ns < 0.2 ? $sys_setup_margin_ns : 0.2}]
    set_clock_uncertainty -setup -from $sys_clk -to $sys_clk $route_margin
}
route_design -directive Explore
if {$use_sys_margin} {
    # Restore original zero user setup uncertainty before post-route cleanup
    # and final signoff (AMD UG949 Overconstraining the Design).
    set_clock_uncertainty -setup -from $sys_clk -to $sys_clk 0.0
}
if {$with_ddr} {
    source [file join $sources vivado_retry_timing.tcl]
    # A smaller route-goal margin preserves setup headroom at high DDR rates.
    raptor_fix_phy_min_skew {ddr_subsystem/mig/*} 25
}
set post_route_fail [get_timing_paths -quiet -delay_type max -max_paths 1 -slack_lesser_than 0]
if {[llength $post_route_fail]} {
    set post_route_wns [get_property SLACK [lindex $post_route_fail 0]]
    # Deeply negative post-route WNS (< -0.25 ns) after clean placement is
    # typically caused by routing detours rather than logic depth; skip the
    # multi-ten-minute post-route phys_opt and let retry_iter 0 rip up and
    # reroute failing nets first.
    if {$post_route_wns >= -0.25} {
        phys_opt_design -directive Explore
        route_design -tns_cleanup
        if {$with_ddr} {
            raptor_fix_phy_min_skew {ddr_subsystem/mig/*} 25
        }
    }
}
set prev_wns -1e9
for {set retry_iter 0} {$retry_iter < 2} {incr retry_iter} {
    set retry_fail [get_timing_paths -quiet -delay_type max -max_paths 500 -slack_lesser_than 0]
    if {[llength $retry_fail] == 0} {break}
    set cur_wns [get_property SLACK [lindex $retry_fail 0]]
    if {$retry_iter > 0 && $cur_wns <= $prev_wns + 0.005} {
        puts "INFO: retry_iter $retry_iter stalled ($prev_wns -> $cur_wns); stopping retries."
        break
    }
    set prev_wns $cur_wns
    set retry_nets [get_nets -quiet -of_objects $retry_fail \
        -filter {TYPE == SIGNAL && ROUTE_STATUS != INTRASITE}]
    if {[llength $retry_nets] > 0} {
        route_design -unroute -nets $retry_nets
        # Avoid AggressiveExplore here: repeated full-chip aggressive passes
        # leak ~26 GiB/iter in Vivado 2026.1 and add 2-4h wall time on KU15P.
        route_design -directive Explore
    }
    if {[llength [get_timing_paths -quiet -delay_type max -max_paths 1 -slack_lesser_than 0]]} {
        phys_opt_design -directive Explore
        route_design -tns_cleanup
    }
    if {$with_ddr} {
        raptor_fix_phy_min_skew {ddr_subsystem/mig/*} 8
    }
    if {[llength [get_timing_paths -quiet -delay_type min -max_paths 1 -slack_lesser_than 0]]} {
        phys_opt_design -hold_fix
        route_design -tns_cleanup
    }
}
write_checkpoint -force [file join $out routed.dcp]
report_timing_summary -datasheet -max_paths 10 -file [file join $out timing.rpt]
report_utilization -hierarchical -file [file join $out utilization.rpt]
report_utilization -file [file join $out utilization_summary.rpt]
report_timing_summary -check_timing_verbose -report_unconstrained -file [file join $out timing_summary.rpt]
report_cdc -details -file [file join $out cdc.rpt]
report_drc -file [file join $out drc.rpt]
report_route_status -file [file join $out route_status.rpt]
if {$with_ethernet || $with_cm005_bridge} {
    set skew_report [report_bus_skew -return_string]
    set fh [open [file join $out bus_skew.rpt] w]
    puts $fh $skew_report
    close $fh
    if {[string first "VIOLATED" $skew_report] >= 0} {error "CDC bus skew failed"}
}

# Pulse-width summaries also include PHY min/max skew checks.
set fh [open [file join $out timing_summary.rpt] r]
set routed_timing [read $fh]
close $fh
if {[string first "All user specified timing constraints are met." $routed_timing] < 0} {
    error "Routed timing summary failed setup/hold/pulse-width or skew checks"
}
# Fail closed: both setup and hold need constrained paths and nonnegative slack.
foreach kind {max min} {
    set paths [get_timing_paths -quiet -delay_type $kind -max_paths 1]
    if {[llength $paths] == 0} {error "No $kind timing paths found"}
    set slack [get_property SLACK [lindex $paths 0]]
    if {![string is double -strict $slack] || $slack < 0} {error "Routed $kind slack failed: $slack"}
}
set timing_check [check_timing -verbose -return_string]
set fh [open [file join $out check_timing.rpt] w]
puts $fh $timing_check
close $fh
set timing_categories {
    no_clock constant_clock multiple_clock unconstrained_internal_endpoints
    generated_clocks loops partial_input_delay partial_output_delay latch_loops
}
foreach category $timing_categories {
    if {![regexp [format {checking %s \(([0-9]+)\)} $category] $timing_check -> count]} {
        error "Unable to establish check_timing category $category"
    }
    if {$count != 0} {
        if {$with_cm005_bridge && $category eq "partial_input_delay"} {
            cm005_native_check_partial_inputs $timing_check $count
        } else {
            error "check_timing $category reports $count endpoints"
        }
    }
}
# check_timing's summary also counts explicitly false-pathed asynchronous pins.
# Require zero genuinely missing I/O delays; UART/LED/reset exceptions are XDC.
foreach direction {input output} {
    set pattern [format {There (?:are|is) ([0-9]+) (?:input ports?|ports?) with no %s delay specified\.} $direction]
    if {![regexp $pattern $timing_check -> count] || $count != 0} {
        error "Missing or unverifiable $direction delay constraints"
    }
}
set violations [get_drc_violations -quiet -filter {SEVERITY == Error || SEVERITY == {Critical Warning}}]
if {[llength $violations]} {error "Routed DRC has errors/critical warnings: $violations"}
if {$with_cm005_bridge} {
    source [file join $sources cm005_aperture.tcl]
    cm005_check_sampling_aperture [file join $out cm005_aperture.rpt]
    set methodology [report_methodology -return_string]
    set fh [open [file join $out cm005_methodology.rpt] w]
    puts $fh $methodology
    close $fh
    if {[string first "Critical Warning" $methodology] >= 0} {
        error "CM005 clock/methodology checks failed"
    }
}
write_bitstream -force [file join $out $bitstream]
set fh [open [file join $out timing.pass] w]
puts $fh PASS
close $fh
close_project
