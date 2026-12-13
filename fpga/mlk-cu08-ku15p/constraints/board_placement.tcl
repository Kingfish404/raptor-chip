# Run after opt_design for board-level post-opt placement guidance.
# Debug and the VPU share the scalar FPR read port. Keep the DMI decode timed on
# the core clock and replicate heavily loaded per-hart write enables at placement.
if {$is_high_density} {
    set enables [get_nets -quiet -hier \
        -filter {NAME =~ soc/core/*debug*fpr_we && FLAT_PIN_COUNT > 32}]
    if {[llength $enables]} {
        set outputs [get_pins -leaf -of_objects $enables -filter {DIRECTION == OUT}]
        set_property FORCE_MAX_FANOUT 32 [get_nets -of_objects $outputs]
    }
}
