// Whole-core AXI harness, RAPT_PMP_GRANULARITY_LOG2=2. A locked NA4 entry
// denies bytes 4..7 of an aligned doubleword even in machine mode.
.section .text
.option norvc
.globl _start
_start:
    li t0, 0x600
    csrs mstatus, t0
    la t0, trap_handler
    csrw mtvec, t0
    la s0, data
    addi t0, s0, 4
    srli t0, t0, 2
    csrw pmpaddr0, t0
    li t0, 0x90
    csrw pmpcfg0, t0
    vsetivli zero, 8, e8, m1, tu, mu
    vmv.v.i v8, -1
    la s1, load_fault
    li s2, 5
load_fault:
    vle8.v v8, (s0)
    bnez s1, fail
    // Observe the undisturbed bytes beyond the retired prefix.
    csrwi vstart, 0
    la t0, scratch
    vse8.v v8, (t0)
    lw t1, (t0)
    li t2, 0x43211234
    bne t1, t2, fail
    lw t1, 4(t0)
    li t2, -1
    bne t1, t2, fail

    vmv.v.i v8, 7
    la s1, store_fault
    li s2, 7
store_fault:
    vse8.v v8, (s0)
    bnez s1, fail
    lw t1, (s0)
    li t2, 0x07070707
    bne t1, t2, fail

    csrwi vstart, 0
    vle8ff.v v8, (s0)
    csrr t0, vl
    li t1, 4
    bne t0, t1, fail
    csrr t0, vstart
    bnez t0, fail
    li a0, 10
    ebreak

.balign 4
trap_handler:
    csrr t0, mepc
    bne t0, s1, fail
    csrr t1, mcause
    bne t1, s2, fail
    csrr t1, mtval
    addi t2, s0, 4
    bne t1, t2, fail
    csrr t1, vstart
    li t2, 4
    bne t1, t2, fail
    csrr t1, vl
    li t2, 8
    bne t1, t2, fail
    addi t0, t0, 4
    csrw mepc, t0
    li s1, 0
    mret
fail:
    li a0, 1
    ebreak
    j fail

.balign 64
data:
    .word 0x43211234, 0x87654321
scratch:
    .zero 8
