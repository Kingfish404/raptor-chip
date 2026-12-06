# No symbols are needed. Check both data and DPC at each pre-execution stop.
proc check_reg {name want} {
    set value [reg $name -force]
    if {![regexp {0x([[:xdigit:]]+)} $value dummy hex] || [expr 0x$hex] != $want} {
        error "unexpected $name, expected $want, got $value"
    }
}
proc check_trigger {pc value} {
    wait_halt 10000
    check_reg pc $pc
    check_reg a0 $value
    set dcsr [reg dcsr -force]
    if {![regexp {0x([[:xdigit:]]+)} $dcsr dummy hex] || (([expr 0x$hex] >> 6) & 7) != 2} {
        error "unexpected halt cause, dcsr=$dcsr"
    }
}
reset halt
mww 0x80000000 0x00150513
mww 0x80000004 0x00150513
mww 0x80000008 0x0000006f
reset halt
reg a0 3
bp 0x80000004 4 hw
bp 0x80000008 4 hw
resume 0x80000000
check_trigger 0x80000004 4
rbp 0x80000004
resume
check_trigger 0x80000008 5
rbp 0x80000008
echo "PASS: two hardware execute triggers"
riscv set_mem_access abstract
mww 0x80000008 0x00750513
mww 0x8000000c 0x00100073
if {[lindex [read_memory 0x80000008 32 1] 0] != 0x00750513} {error "abstract instruction readback"}
set dcsr [reg dcsr -force]
if {![regexp {0x([[:xdigit:]]+)} $dcsr dummy hex]} {error "read dcsr"}
set raw [expr 0x$hex]
reg dcsr [expr {$raw | 0x8000}]
resume 0x80000008
wait_halt 10000
check_reg pc 0x8000000c
check_reg a0 12
echo "PASS: abstract patch of a previously fetched instruction"
shutdown
