"""Vector context/interrupt/disabled payloads and RV64 system profile source."""

SYSTEM_SOURCES = {
    "context": r""".option norvc
.section .text
.global _start
_start:
    li t0, 0x2200
    csrs mstatus, t0
    vsetivli zero, 16, e8, m1, ta, ma
    vmv.v.i v0, 0
    vmv.v.i v1, 1
    vmv.v.i v2, 2
    vmv.v.i v3, 3
    vmv.v.i v4, 4
    vmv.v.i v5, 5
    vmv.v.i v6, 6
    vmv.v.i v7, 7
    vmv.v.i v8, 8
    vmv.v.i v9, 9
    vmv.v.i v10, 10
    vmv.v.i v11, 11
    vmv.v.i v12, 12
    vmv.v.i v13, 13
    vmv.v.i v14, 14
    vmv.v.i v15, 15
    vmv.v.i v16, -16
    vmv.v.i v17, -15
    vmv.v.i v18, -14
    vmv.v.i v19, -13
    vmv.v.i v20, -12
    vmv.v.i v21, -11
    vmv.v.i v22, -10
    vmv.v.i v23, -9
    vmv.v.i v24, -8
    vmv.v.i v25, -7
    vmv.v.i v26, -6
    vmv.v.i v27, -5
    vmv.v.i v28, -4
    vmv.v.i v29, -3
    vmv.v.i v30, -2
    vmv.v.i v31, -1
    csrwi vxrm, 2
    csrwi vxsat, 1
    csrwi vstart, 3
    csrr s0, vl
    csrr s1, vtype
    csrr s2, vxrm
    csrr s3, vxsat
    csrr s4, vstart
    csrr s5, vlenb
    csrwi vstart, 0
    li t0, 0x80001200
    vs8r.v v0, (t0)
    addi t0, t0, 128
    vs8r.v v8, (t0)
    addi t0, t0, 128
    vs8r.v v16, (t0)
    addi t0, t0, 128
    vs8r.v v24, (t0)
    addi t0, t0, 128
    li t0, 0x80001200
    li t1, 0
    li t2, 512
check_initial:
    lbu t3, 0(t0)
    srli t4, t1, 4
    li t5, 16
    bltu t4, t5, 1f
    addi t4, t4, 224
1:  bne t3, t4, context_fail
    addi t0, t0, 1
    addi t1, t1, 1
    bltu t1, t2, check_initial
    li t0, 128
    vsetvli zero, t0, e8, m8, ta, ma
    vmv.v.i v0, 0
    vmv.v.i v8, 0
    vmv.v.i v16, 0
    vmv.v.i v24, 0
    vsetivli zero, 4, e32, m1, tu, mu
    csrwi vxrm, 0
    csrwi vxsat, 0
    li t0, 0x600
    csrc mstatus, t0
    li t0, 0x200
    csrs mstatus, t0
    li t0, 0x80001200
    vl8re8.v v0, (t0)
    addi t0, t0, 128
    vl8re8.v v8, (t0)
    addi t0, t0, 128
    vl8re8.v v16, (t0)
    addi t0, t0, 128
    vl8re8.v v24, (t0)
    addi t0, t0, 128
    vsetvl zero, s0, s1
    csrw vxrm, s2
    csrw vxsat, s3
    csrw vstart, s4
    csrr t0, vstart
    bne t0, s4, context_fail
    csrwi vstart, 0
    csrr t0, vl
    bne t0, s0, context_fail
    csrr t0, vtype
    bne t0, s1, context_fail
    csrr t0, vxrm
    bne t0, s2, context_fail
    csrr t0, vxsat
    bne t0, s3, context_fail
    li t0, 16
    bne s5, t0, context_fail
    csrr t0, mstatus
    andi t0, t0, 0x600
    li t1, 0x600
    bne t0, t1, context_fail
    li t0, 0x80001400
    vs8r.v v0, (t0)
    addi t0, t0, 128
    vs8r.v v8, (t0)
    addi t0, t0, 128
    vs8r.v v16, (t0)
    addi t0, t0, 128
    vs8r.v v24, (t0)
    addi t0, t0, 128
    li t0, 0x80001200
    li t1, 0x80001400
    li t2, 512
check_restored:
    lbu t3, 0(t0)
    lbu t4, 0(t1)
    bne t3, t4, context_fail
    addi t0, t0, 1
    addi t1, t1, 1
    addi t2, t2, -1
    bnez t2, check_restored
    li a0, 10
    ebreak
context_fail:
    li a0, -1
    ebreak
""",
    "interrupt": r""".option norvc
.section .text
.global _start
_start:
    la t0, interrupt_handler
    csrw mtvec, t0
    li s4, 0
    li t0, 0x2200
    csrs mstatus, t0
    vsetivli zero, 2, e64, m1, ta, ma
    vmv.v.i v1, 13
    li t0, 0x0c000004
    li t1, 1
    sw t1, 0(t0)
    li t0, 0x0c002000
    li t1, 2
    sw t1, 0(t0)
    li t0, 0x0c200000
    sw zero, 0(t0)
    fence rw, rw
    li t0, 0x800
    csrs mie, t0
    li t0, 8
    csrs mstatus, t0
    li t1, 3
    vdivu.vx v2, v1, t1
    li t0, 0x80001200
    vse64.v v2, (t0)
    li t0, 10000
wait_interrupt:
    bnez s4, check_interrupt
    addi t0, t0, -1
    bnez t0, wait_interrupt
    j interrupt_fail
check_interrupt:
    li t0, 1
    bne s4, t0, interrupt_fail
    li t0, 0x80001200
    lw t1, 0(t0)
    li t2, 4
    bne t1, t2, interrupt_fail
    lw t1, 4(t0)
    bnez t1, interrupt_fail
    lw t1, 8(t0)
    bne t1, t2, interrupt_fail
    lw t1, 12(t0)
    bnez t1, interrupt_fail
    li a0, 10
    ebreak
interrupt_fail:
    li a0, -1
    ebreak
.align 2
interrupt_handler:
    csrr t3, mcause
    bgez t3, interrupt_fail
    slli t3, t3, 1
    srli t3, t3, 1
    li t4, 11
    bne t3, t4, interrupt_fail
    li t3, 0x0c200004
    lw t4, 0(t3)
    li t5, 1
    bne t4, t5, interrupt_fail
    sw t4, 0(t3)
    addi s4, s4, 1
    mret
""",
    "disabled": r""".option norvc
.section .text
.global _start
_start:
    la t0, handler
    csrw mtvec, t0
    li s4, 0
    csrr t0, misa
    li t1, 0x200000
    and t0, t0, t1
    bnez t0, fail
    li t0, 0x600
    csrs mstatus, t0
    csrr t1, mstatus
    and t1, t1, t0
    bnez t1, fail
    vsetivli zero, 4, e32, m1, tu, mu
    csrr t0, vlenb
    vadd.vv v8, v8, v8
    li t0, 0x80001000
    vle32.v v8, (t0)
    li t0, 4
    bne s4, t0, fail
    li a0, 10
    ebreak
fail:
    li a0, -1
    ebreak
.align 2
handler:
    csrr t0, mcause
    li t1, 2
    bne t0, t1, fail
    csrr t0, mepc
    csrr t1, mtval
#if __riscv_xlen == 64
    lwu t2, 0(t0)
#else
    lw t2, 0(t0)
#endif
    bne t1, t2, fail
    addi t0, t0, 4
    csrw mepc, t0
    addi s4, s4, 1
    mret
""",
}


PROFILE_SYSTEM = r"""
    .option norvc
    .option norelax
    .section .text
    .globl _start
    .macro expect cause, pc
        li s3, \cause
        la s1, \pc
    .endm
_start:
    la t0, trap
    csrw mtvec, t0
    csrw mie, zero
    csrw mip, zero
    li t0, -1
    csrw pmpaddr0, t0
    li t0, 0xf
    csrw pmpcfg0, t0
    li t0, 7
    csrw mcounteren, t0
    csrw scounteren, t0
    li s3, 0
    li s4, 0
    li s5, 0x81000000
    sd zero, 0(s5)

    # Both waits complete without a live reservation.
    li s0, 16
    rdcycle t2
    .word 0x00d00073
    .word 0x01d00073
    rdcycle t3
    sub t3, t3, t2
    li t4, 512
    bgeu t3, t4, fail

    # The harness sends a write outside the reservation, then inside it.
    li s0, 17
    rdcycle t2
    lr.d t1, (s5)
    .word 0x00d00073
    rdcycle t3
    sub t3, t3, t2
    li t4, 256
    bltu t3, t4, fail
    li t4, 1024
    bgeu t3, t4, fail
    sc.d t1, zero, (s5)
    beqz t1, fail

    # A short timeout keeps the reservation available for the following SC.
    li s0, 18
    lr.d t0, (s5)
    rdcycle t2
    .word 0x01d00073
    rdcycle t3
    sub t3, t3, t2
    li t4, 1024
    bltu t3, t4, fail
    li t4, 2304
    bgeu t3, t4, fail
    sc.d t0, zero, (s5)
    bnez t0, fail

    # A timer arriving during WRS.NTO wakes the hart with interrupts disabled.
    li s0, 19
    li s6, 0x02004000
    li t0, 128
    csrw mie, t0
    rdtime t0
    addi t0, t0, 16
    sd t0, 0(s6)
    fence iorw, iorw
    lr.d t0, (s5)
    rdcycle t2
    .word 0x00d00073
    rdcycle t3
    sub t3, t3, t2
    li t4, 512
    bltu t3, t4, fail
    csrr t0, mip
    andi t0, t0, 128
    beqz t0, fail
    csrw mie, zero
    li t0, -1
    sd t0, 0(s6)
    fence iorw, iorw
    sc.d t0, zero, (s5)
    bnez t0, fail

    # Real U-mode with TW set. NTO traps on timeout with a reservation;
    # STO completes in the same privilege state.
    li s0, 20
    la t0, user_wait
    csrw mepc, t0
    li t0, 0x206600
    csrw mstatus, t0
    mret
user_wait:
    .word 0x00d00073
    lr.d t0, (s5)
    .word 0x01d00073
    expect 2, user_wrs_nto
    li s2, 0x00d00073
    rdcycle t6
user_wrs_nto:
    .word 0x00d00073
    bnez s3, fail
    rdcycle t0
    sub t0, t0, t6
    li t1, 1024
    bltu t0, t1, fail
    li s0, 21
    expect 8, user_wait_done
    la s4, supervisor_setup
    li s2, 0
user_wait_done:
    ecall

supervisor_setup:
    li s0, 22
    li t0, 1
    slli t0, t0, 62
    csrw 0x30c, t0
    li t0, 0xf0
    csrw menvcfg, t0
    li s7, 0x1020304050607080
    sd s7, 0(s5)
    sd s7, 64(s5)
    sd s7, 120(s5)
    la t0, supervisor_entry
    csrw mepc, t0
    li t0, 0x6e00
    csrw mstatus, t0
    mret
supervisor_entry:
    li s6, 0x2000000f0
    csrw senvcfg, s6
    li t0, 0x1000000f0
    csrw senvcfg, t0
    csrr t0, senvcfg
    bne t0, s6, fail
    la t0, user_bare
    csrw sepc, t0
    sret
user_bare:
    li a5, 0xaa00000000000000
    or a5, a5, s5
    .option push
    .option rvc
    c.ld a4, 0(a5)
    c.sd a4, 8(a5)
    .option pop
    bne a4, s7, fail
    ld t0, 8(s5)
    bne t0, s7, fail
    lwu t0, 1(a5)
    li t1, 0x40506070
    bne t0, t1, fail
    fld f0, 0(a5)
    fsd f0, 16(a5)
    ld t0, 16(s5)
    bne t0, s7, fail
    vsetivli zero, 1, e64, m1, ta, ma
    vle64.v v8, (a5)
    addi t0, a5, 24
    vse64.v v8, (t0)
    ld t0, 24(s5)
    bne t0, s7, fail
    lr.d t0, (a5)
    li t1, 0x5400000000000000
    or t1, t1, s5
    sc.d t0, s7, (t1)
    bnez t0, fail
    addi t0, a5, 72
    .insn i 0x0f, 2, x0, t0, 4
    ld t0, 64(s5)
    bnez t0, fail
    ld t0, 120(s5)
    bnez t0, fail

    # Unaligned vector memory accesses use the same tags as scalar accesses.
    addi t0, a5, 1
    vle64.v v8, (t0)
    vmv.x.s t1, v8
    ld t2, 1(s5)
    bne t1, t2, fail
    addi t0, a5, 191
    vse64.v v8, (t0)
    ld t0, 191(s5)
    bne t0, t2, fail
    lbu t0, 190(s5)
    bnez t0, fail
    lbu t0, 199(s5)
    bnez t0, fail
    addi t0, a5, 1
    vl1re64.v v16, (t0)
    vmv.x.s t1, v16
    bne t1, t2, fail
    vsetivli zero, 1, e32, m1, ta, ma
    vle32.v v16, (t0)
    vmv.x.s t1, v16
    li t2, 0x40506070
    bne t1, t2, fail
    vsetivli zero, 1, e16, m1, ta, ma
    vle16.v v16, (t0)
    vmv.x.s t1, v16
    li t2, 0x6070
    bne t1, t2, fail

    li s0, 23
    expect 5, bare_fault
    li s2, 0x0004000081000000
    li t0, 0xaa04000081000000
bare_fault:
    ld t1, 0(t0)
    bnez s3, fail
    expect 8, bare_done
    la s4, sv39_setup
    li s2, 0
bare_done:
    ecall

sv39_setup:
    # An identity mapping and its negative canonical alias share a 1 GiB leaf.
    li s0, 24
    la t0, page_table
    li t1, 0x200000df
    sd t1, 16(t0)
    li t2, 4080
    add t2, t0, t2
    sd t1, 0(t2)
    la t3, page_middle
    slli t1, t3, 32
    srli t1, t1, 34
    ori t1, t1, 1
    sd t1, 8(t0)
    la t4, page_leaves
    slli t1, t4, 32
    srli t1, t1, 34
    ori t1, t1, 1
    sd t1, 0(t3)
    li t1, 0x204008d7  # U/R/W/A/D mappings to noncontiguous physical pages.
    sd t1, 0(t4)
    li t1, 0x204010d7
    sd t1, 8(t4)
    li t1, 0x204018d7
    sd t1, 16(t4)
    # The reset trampoline enters DRAM through its sign-extended Bare alias.
    slli t0, t0, 32
    srli t0, t0, 44
    li t1, 0x8000000000000000
    or t0, t0, t1
    csrw satp, t0
    sfence.vma
    li t0, 0x20000
    csrw mstatus, t0
    ld t0, 0(a5)
    bne t0, s7, fail

    # MXR disables masking, including accesses made with MPRV.
    li s0, 25
    li t0, 0xa0000
    csrw mstatus, t0
    expect 13, mxr_fault
    mv s2, a5
mxr_fault:
    ld t0, 0(a5)
    bnez s3, fail

    li s0, 26
    li t0, 0x3000000f0
    csrw senvcfg, t0
    csrr t1, senvcfg
    bne t0, t1, fail
    la t0, user_sv39
    csrw mepc, t0
    li t0, 0x6600
    csrw mstatus, t0
    mret
user_sv39:
    li s8, 0x1234ffff81000000
    ld t0, 0(s8)
    bne t0, s7, fail
    vsetivli zero, 1, e64, m1, ta, ma
    vle64.v v8, (s8)
    vmv.x.s t0, v8
    bne t0, s7, fail
    expect 13, sv39_fault
    li s2, 0x0000008081000000
    li t0, 0x1234008081000000
sv39_fault:
    ld t1, 0(t0)
    bnez s3, fail
    li s0, 28
    li t0, 0x1234000040000ffd
    vle64.v v8, (s8)
    vse64.v v8, (t0)
    li t1, 0x40000ffd
    ld t2, 0(t1)
    bne t2, s7, fail
    vle64.v v16, (t0)
    vmv.x.s t2, v16
    bne t2, s7, fail

    # A store crossing into an unmapped page leaves its first page intact.
    li s0, 29
    expect 15, split_store_fault
    li s2, 0x40003000
    li t0, 0x1234000040002ffd
split_store_fault:
    vse64.v v8, (t0)
    bnez s3, fail
    li t0, 0x40002ff8
    ld t1, 0(t0)
    bnez t1, fail
    vsetivli zero, 2, e64, m1, ta, ma
    li t0, 0x1234000040002ff5
    vle64ff.v v8, (t0)
    csrr t0, vl
    li t1, 1
    bne t0, t1, fail
    csrr t0, vstart
    bnez t0, fail

    expect 8, sv39_done
    la s4, finish
    li s2, 0
sv39_done:
    ecall

finish:
    li s0, 27
    csrw senvcfg, zero
    sfence.vma
    li t0, 0x20000
    csrw mstatus, t0
    expect 13, disabled_fault
    mv s2, s8
disabled_fault:
    ld t0, 0(s8)
    bnez s3, fail
    csrw mstatus, zero
    csrw satp, zero
    li s0, 30
    li t0, 0x6600
    csrs mstatus, t0
    vsetivli zero, 1, e32, m1, ta, ma
    li s2, 0x10000001
    expect 5, split_device_load
split_device_load:
    vle32.v v8, (s2)
    bnez s3, fail
    expect 7, split_device_store
split_device_store:
    vse32.v v8, (s2)
    bnez s3, fail
    li a0, VECTOR_SUCCESS_CODE
    ebreak
    j fail

trap:
    beqz s3, fail
    csrr t2, mcause
    bne t2, s3, fail
    csrr t2, mepc
    bne t2, s1, fail
    csrr t3, mtval
    bne t3, s2, fail
    addi t2, t2, 4
    beqz s4, trap_resume
    mv t2, s4
    li s4, 0
    li t3, 0x1800
    csrs mstatus, t3
trap_resume:
    csrw mepc, t2
    li s3, 0
    mret
fail:
    mv a0, s0
    ebreak
    j fail
    .balign 4096
page_table:
    .space 4096
page_middle:
    .space 4096
page_leaves:
    .space 4096
"""
