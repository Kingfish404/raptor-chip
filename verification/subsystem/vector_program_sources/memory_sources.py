"""Vector memory, page-fault, MMU and indexed-access assembly payloads."""

MEMORY_SOURCES = {
    "wide-fault": r""".option norvc
.section .text
.global _start
_start:
    la t0, wide_handler
    csrw mtvec, t0
    li t0, 0x200
    csrs mstatus, t0
    li s4, 0
    li a1, FAULT_BASE
#if !FAULT_WRITE
    /* A merged pair of halfword stores can allocate a full L1D word and
       hide the injected read fault. Keep each initialization write partial. */
    li t0, 0x1111
    sh t0, 0(a1)
    fence rw, rw
    sh t0, 2(a1)
    fence rw, rw
    li t0, 0x2222
    sh t0, 4(a1)
    fence rw, rw
    sh t0, 6(a1)
    fence rw, rw
    li t0, 0x3333
    sh t0, 64(a1)
    fence rw, rw
    sh t0, 66(a1)
    fence rw, rw
    li t0, 0x4444
    sh t0, 68(a1)
    fence rw, rw
    sh t0, 70(a1)
    fence rw, rw
#endif
    li t2, 64
    vsetivli zero, 2, e64, m1, tu, mu
    vmv.v.i v8, -1
wide_access:
#if FAULT_WRITE
    vsse64.v v8, (a1), t2
#else
    vlse64.v v8, (a1), t2
#endif
    csrr t0, vstart
    bnez t0, wide_fail
    li t0, 1
    bne s4, t0, wide_fail
#if FAULT_WRITE
    lw t0, 0(a1)
    li t1, -1
    bne t0, t1, wide_fail
    lw t0, 4(a1)
    bne t0, t1, wide_fail
    lw t0, 64(a1)
    bne t0, t1, wide_fail
    lw t0, 68(a1)
    bne t0, t1, wide_fail
#else
    addi t3, a1, 512
    vse64.v v8, (t3)
    lw t0, 0(t3)
    li t1, 0x11111111
    bne t0, t1, wide_fail
    lw t0, 4(t3)
    li t1, 0x22222222
    bne t0, t1, wide_fail
    lw t0, 8(t3)
    li t1, 0x33333333
    bne t0, t1, wide_fail
    lw t0, 12(t3)
    li t1, 0x44444444
    bne t0, t1, wide_fail
#endif
    li a0, 10
    ebreak
.align 2
wide_handler:
    csrr t0, mcause
#if FAULT_WRITE
    li t1, 7
#else
    li t1, 5
#endif
    bne t0, t1, wide_bad_metadata
    csrr t0, mtval
    li t1, (FAULT_INDEX * 64 + FAULT_HALF * 4)
    add t1, a1, t1
    bne t0, t1, wide_bad_metadata
    csrr t0, vstart
    li t1, FAULT_INDEX
    bne t0, t1, wide_bad_metadata
    csrr t0, mepc
    la t1, wide_access
    bne t0, t1, wide_bad_metadata
    addi s4, s4, 1
    mret
wide_bad_metadata:
    mv a0, t0
    ebreak
wide_fail:
    mv a0, s4
    ebreak
""",
    "page": r""".option norvc
.section .text
.global _start
_start:
    la t0, page_handler
    csrw mtvec, t0
    li s4, 0
    li t0, -1
    csrw pmpaddr0, t0
    li t0, 0x1f
    csrw pmpcfg0, t0

    li t3, 0x80004ff8
    li t0, 0x111
    sw t0, 0(t3)
    li t0, 0x222
    sw t0, 4(t3)
    li t3, 0x80006000
    li t0, 0x333
    sw t0, 0(t3)
    li t0, 0x444
    sw t0, 4(t3)

    li s0, 0x80002000
    li t0, 0x200000cf
#if __riscv_xlen == 64
    sd t0, 16(s0)
    li t3, 4080
    add t3, s0, t3
    sd t0, 0(t3)
    li t0, 0x20000c01
    sd t0, 8(s0)
    li t3, 0x80003000
    li t0, 0x20001401
    sd t0, 0(t3)
    li s1, 0x80005000
    li t0, 0x200010cf
    sd t0, 0(s1)
    li t0, 0x8000000000080002
#else
    li t3, 2048
    add t3, s0, t3
    sw t0, 0(t3)
    li t0, 0x20000c01
    sw t0, 1024(s0)
    li s1, 0x80003000
    li t0, 0x200010cf
    sw t0, 0(s1)
    li t0, 0x80080002
#endif
    csrw satp, t0
#ifdef MAP_SECOND_EARLY
    li t0, 0x200018cf
#if __riscv_xlen == 64
    sd t0, 8(s1)
#else
    sw t0, 4(s1)
#endif
#endif
    sfence.vma zero, zero
    li t0, 0xa00
    csrs mstatus, t0
    la t0, supervisor_page
    csrw mepc, t0
    mret
supervisor_page:
    li a1, 0x40000ff8
#if PAGE_CASE == 3
    addi a1, a1, 4
    vsetivli zero, 1, e32, m1, tu, mu
#else
    vsetivli zero, 4, e32, m1, tu, mu
#endif
    vmv.v.i v8, -1
#if PAGE_CASE == 1
    vid.v v8
    vadd.vi v8, v8, 10
#endif
vector_page_access:
#if PAGE_CASE == 0
    vle32.v v8, (a1)
#elif PAGE_CASE == 1
    vse32.v v8, (a1)
#elif PAGE_CASE == 2
    vle32ff.v v8, (a1)
#else
    vlseg2e32.v v8, (a1)
#endif
    csrr t0, vstart
    bnez t0, page_fail
#if PAGE_CASE == 2
    bnez s4, page_fail
    csrr t0, vl
    li t1, 2
    bne t0, t1, page_fail
#else
    li t0, 1
    bne s4, t0, page_fail
#endif
#if PAGE_CASE == 1
    li t3, 0x80004ff8
    lw t0, 0(t3)
    li t1, 10
    bne t0, t1, page_fail
    lw t0, 4(t3)
    li t1, 11
    bne t0, t1, page_fail
    li t3, 0x80006000
    lw t0, 0(t3)
    li t1, 12
    bne t0, t1, page_fail
    lw t0, 4(t3)
    li t1, 13
    bne t0, t1, page_fail
#else
    li t3, 0x80007000
    vse32.v v8, (t3)
#if PAGE_CASE == 3
    addi t3, t3, 4
    vse32.v v9, (t3)
    addi t3, t3, -4
    lw t0, 0(t3)
    li t1, 0x222
    bne t0, t1, page_fail
    lw t0, 4(t3)
    li t1, 0x333
    bne t0, t1, page_fail
#else
    lw t0, 0(t3)
    li t1, 0x111
    bne t0, t1, page_fail
    lw t0, 4(t3)
    li t1, 0x222
    bne t0, t1, page_fail
#if PAGE_CASE == 0
    lw t0, 8(t3)
    li t1, 0x333
    bne t0, t1, page_fail
    lw t0, 12(t3)
    li t1, 0x444
    bne t0, t1, page_fail
#endif
#endif
#endif
    li a0, 10
    ebreak
.align 2
page_handler:
    csrr t0, mcause
#if PAGE_CASE == 1
    li t1, 15
#else
    li t1, 13
#endif
    bne t0, t1, page_fail
    csrr t0, mtval
    li t1, 0x40001000
    bne t0, t1, page_fail
    csrr t0, vstart
#if PAGE_CASE == 3
    bnez t0, page_fail
#else
    li t1, 2
    bne t0, t1, page_fail
#endif
    csrr t0, mepc
    la t1, vector_page_access
    bne t0, t1, page_fail
    li t0, 0x200018cf
#if __riscv_xlen == 64
    sd t0, 8(s1)
#else
    sw t0, 4(s1)
#endif
    sfence.vma zero, zero
    addi s4, s4, 1
    mret
page_fail:
    li a0, -1
    ebreak
""",
    "mmu": r""".option norvc
.section .text
.global _start
_start:
    la t0, page_fault_handler
    csrw mtvec, t0
    li s5, 0
    li t0, -1
    csrw pmpaddr0, t0
    li t0, 0x1f
    csrw pmpcfg0, t0
    lui s0, 0x80001
    li t0, 10
    sw t0, 0(s0)
    li t0, 11
    sw t0, 4(s0)
    lui s1, 0x80002
    li t0, 0x200000cf
#if __riscv_xlen == 64
    li t1, 4080
    add t1, s1, t1
    sd t0, 0(t1)
    sd t0, 8(s1)
    li t0, 0x8000000000080002
#else
    li t1, 2048
    add t1, s1, t1
    sw t0, 0(t1)
    sw t0, 1024(s1)
    li t0, 0x80080002
#endif
    csrw satp, t0
    sfence.vma zero, zero
    li t0, 0xa00
    csrs mstatus, t0
    la t0, supervisor
    csrw mepc, t0
    mret
supervisor:
    lui a1, 0x40001
    vsetivli zero, 2, e32, m1, tu, mu
    vle32.v v8, (a1)
    vadd.vi v8, v8, 5
    addi a2, a1, 32
    vse32.v v8, (a2)
    lw t0, 0(a2)
    li t1, 15
    bne t0, t1, fail
    lw t0, 4(a2)
    li t1, 16
    bne t0, t1, fail
#if __riscv_xlen == 64
    li t0, 0x40000000
#else
    li t0, 0x400000
#endif
    vlse32.v v10, (a1), t0
    csrr t1, vstart
    bnez t1, fail
    addi a2, a2, 32
    vse32.v v10, (a2)
    lw t1, 0(a2)
    li t2, 10
    bne t1, t2, fail
    lw t1, 4(a2)
    bne t1, t2, fail
#if __riscv_xlen == 32
    vsetivli zero, 1, e64, m1, tu, mu
    vle64.v v12, (a1)
    vadd.vi v12, v12, 5
    addi a2, a1, 96
    vse64.v v12, (a2)
    lw t1, 0(a2)
    li t2, 15
    bne t1, t2, fail
    lw t1, 4(a2)
    li t2, 11
    bne t1, t2, fail
    vsetivli zero, 2, e64, m1, tu, mu
    li t0, 0x800000
    vlse64.v v14, (a1), t0
    csrr t1, vstart
    bnez t1, fail
    addi a2, a1, 128
    vse64.v v14, (a2)
    lw t1, 0(a2)
    li t2, 10
    bne t1, t2, fail
    lw t1, 4(a2)
    li t2, 11
    bne t1, t2, fail
    lw t1, 8(a2)
    li t2, 10
    bne t1, t2, fail
    lw t1, 12(a2)
    li t2, 11
    bne t1, t2, fail
    li t2, 2
    bne s5, t2, fail
#endif
    li a0, 10
    ebreak
page_fault_handler:
    csrr s2, mcause
    li s3, 13
    bne s2, s3, fail
    csrr s2, mtval
    add s3, a1, t0
    bne s2, s3, fail
    csrr s2, vstart
    li s3, 1
    bne s2, s3, fail
    li s3, 0x200000cf
#if __riscv_xlen == 64
    sd s3, 16(s1)
#else
    beqz s5, first_fault
    sw s3, 1032(s1)
    j page_mapped
first_fault:
    sw s3, 1028(s1)
page_mapped:
    addi s5, s5, 1
#endif
    sfence.vma zero, zero
    mret
fail:
    li a0, -1
    ebreak
""",
    "indexed": r""".option norvc
.section .text
.global _start
_start:
    la t0, fail
    csrw mtvec, t0
    li t0, 0x200
    csrs mstatus, t0
    lui s0, 0x80001
    li t0, 100
    sw t0, 0(s0)
    li t0, 200
    sw t0, 4(s0)
    li t0, 300
    sw t0, 8(s0)
    li t0, 400
    sw t0, 12(s0)
    addi s1, s0, 64
    li t0, 12
    sw t0, 0(s1)
    sw zero, 4(s1)
    li t0, 8
    sw t0, 8(s1)
    li t0, 4
    sw t0, 12(s1)
    vsetivli zero, 4, e32, m1, tu, mu
    vle32.v v2, (s1)
    vluxei32.v v4, (s0), v2
    vadd.vi v4, v4, 1
    addi s2, s0, 128
    vsuxei32.v v4, (s2), v2
    lw t0, 0(s2)
    li t1, 101
    bne t0, t1, fail
    lw t0, 4(s2)
    li t1, 201
    bne t0, t1, fail
    lw t0, 8(s2)
    li t1, 301
    bne t0, t1, fail
    lw t0, 12(s2)
    li t1, 401
    bne t0, t1, fail
    vmsltu.vi v0, v2, 8
    vle32.v v4, (s0), v0.t
    vsetivli zero, 2, e32, m1, tu, mu
    vadd.vi v4, v4, 1
    li t0, 8
    vlse32.v v6, (s0), t0
    addi s3, s2, 64
    vse32.v v6, (s3)
    lw t0, 0(s3)
    li t1, 100
    bne t0, t1, fail
    lw t0, 4(s3)
    li t1, 300
    bne t0, t1, fail
    vsetivli zero, 4, e32, m1, tu, mu
    addi s3, s2, 32
    vse32.v v4, (s3)
    lw t0, 0(s3)
    li t1, 402
    bne t0, t1, fail
    lw t0, 4(s3)
    li t1, 201
    bne t0, t1, fail
    lw t0, 8(s3)
    li t1, 301
    bne t0, t1, fail
    lw t0, 12(s3)
    li t1, 400
    bne t0, t1, fail
    vsetivli zero, 4, e8, m1, tu, mu
    # Keep index EEW=16 separate from the EEW=8 data source.
    vmv2r.v v6, v2
    vrgatherei16.vv v4, v2, v6
    addi s4, s2, 224
    vse8.v v4, (s4)
    lbu t0, 0(s4)
    li t1, 4
    bne t0, t1, fail
    lbu t0, 1(s4)
    li t1, 12
    bne t0, t1, fail
    lbu t0, 2(s4)
    bne t0, t1, fail
    lbu t0, 3(s4)
    bne t0, t1, fail
    addi s4, s2, 192
    vsuxei16.v v2, (s4), v6
    lbu t0, 12(s4)
    li t1, 12
    bne t0, t1, fail
    lbu t0, 0(s4)
    bnez t0, fail
    li t0, 11
    sb t0, 0(s4)
    li t0, 3
    sb t0, 1(s4)
    li t0, 5
    sb t0, 2(s4)
    li t0, 9
    sb t0, 3(s4)
    vle8.v v2, (s4)
    # Mask EEW=1 and the widening seed EEW=16 need a distinct source.
    vmv1r.v v4, v2
    vcompress.vm v6, v2, v4
    addi s4, s4, 16
    vse8.v v6, (s4)
    lbu t0, 0(s4)
    li t1, 11
    bne t0, t1, fail
    lbu t0, 1(s4)
    li t1, 3
    bne t0, t1, fail
    lbu t0, 2(s4)
    li t1, 9
    bne t0, t1, fail
    vwredsumu.vs v8, v2, v4
    vsetivli zero, 1, e16, m1, tu, mu
    vse16.v v8, (s4)
    lhu t0, 0(s4)
    li t1, 807
    bne t0, t1, fail
#if __riscv_xlen == 32
    # Exercise 64-bit data with legal 32-bit indices on an RV32 hart.
    addi s0, s0, 512
    li t0, 0x55667788
    sw t0, 0(s0)
    li t0, 0x11223344
    sw t0, 4(s0)
    li t0, 0x76543210
    sw t0, 8(s0)
    li t0, 0x12345678
    sw t0, 12(s0)
    addi s1, s0, 64
    li t0, 8
    sw t0, 0(s1)
    sw zero, 4(s1)
    vsetivli zero, 2, e64, m1, tu, mu
    vle32.v v2, (s1)
    vloxei32.v v4, (s0), v2
    addi s2, s0, 128
    vsoxei32.v v4, (s2), v2
    lw t0, 0(s2)
    li t1, 0x55667788
    bne t0, t1, fail
    lw t0, 4(s2)
    li t1, 0x11223344
    bne t0, t1, fail
    lw t0, 8(s2)
    li t1, 0x76543210
    bne t0, t1, fail
    lw t0, 12(s2)
    li t1, 0x12345678
    bne t0, t1, fail
    vsetivli zero, 1, e64, m1, tu, mu
    vlseg2e64.v v8, (s0)
    addi s3, s0, 192
    vsseg2e64.v v8, (s3)
    lw t0, 0(s3)
    li t1, 0x55667788
    bne t0, t1, fail
    lw t0, 4(s3)
    li t1, 0x11223344
    bne t0, t1, fail
    lw t0, 8(s3)
    li t1, 0x76543210
    bne t0, t1, fail
    lw t0, 12(s3)
    li t1, 0x12345678
    bne t0, t1, fail
    # Guard against stale vm_pf_buf hits across scalar stores and fences.
    addi s3, s0, 256
    sd zero, 0(s3)
    sd zero, 8(s3)
    sd zero, 16(s3)
    sd zero, 24(s3)
    fence rw, rw
    vsetivli zero, 2, e64, m1, tu, mu
    li t0, 1
    vmv.v.x v0, t0
    vle64.v v10, (s0)
    vle64.v v14, (s3), v0.t
    li t1, 0x1122334455667788
    sd t1, 8(s3)
    fence rw, rw
    vsetivli zero, 1, e64, m1, tu, mu
    addi t2, s3, 8
    vle64.v v16, (t2)
    vmv.x.s t0, v16
    bne t0, t1, fail
    # Unaligned splice load + scalar store + reload on prefetched word.
    vsetvli t0, zero, e64, m1, tu, mu
    li t1, 0x5a6b7c8d
    addi t2, s3, 21
    vle8.v v14, (t2)
    addi t2, s3, 30
    sw t1, 0(t2)
    vle8.v v16, (t2)
    vmv.x.s t0, v16
    li t3, 0xffff
    and t0, t0, t3
    li t3, 0x7c8d
    bne t0, t3, fail
#endif
    li a0, 10
    ebreak
fail:
    li a0, -1
    ebreak
""",
}
