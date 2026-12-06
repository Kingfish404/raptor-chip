proc prepare {top rtl args} {
    yosys read_slang --single-unit --top $top {*}$args \
        rtl/core/frontend/branch_predictor/$rtl verification/formal/formal_tage_storage.sv
    yosys prep -top $top -flatten
    yosys memory_map
    yosys opt
}

foreach {ports arbitrary} {3 0 7 0 3 1} {
    prepare formal_tage_banks rapt_tage_table.sv -GReadPorts=$ports -GArbitrary=$arbitrary
    yosys sat -verify -tempinduct -seq 2 -maxsteps 4 -set-at 1 reset 1 -prove correct 1
    yosys design -reset
}

prepare formal_tage_forward rapt_tage_forward.sv
# Twelve transitions cover three full turns of the four-slot write history.
yosys sat -verify -seq 13 -set-at 1 reset 1 -prove-skip 1 -prove correct 1
