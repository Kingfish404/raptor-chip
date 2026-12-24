// Sv32, Sv39 or Sv48, MPRV=S. Exercise a nonidentity mapping, cache invalidation,
// execute-only/MXR permissions, and a FOF load crossing an invalid leaf.
.option norelax
.option norvc
.section .text
.globl _start

.macro map_table entry, target, flags
    la t0, \target
    srli t0, t0, 2
    ori t0, t0, \flags
    la t1, \entry
#if __riscv_xlen == 64
    sd t0, (t1)
#else
    sw t0, (t1)
#endif
.endm
.macro translated
    li t0, 0x1800
    csrc mstatus, t0
    li t0, 0x20800
    csrs mstatus, t0
.endm
.macro bare
    li t0, 0x20000
    csrc mstatus, t0
.endm
_start:
    // The harness may enter PMEM through the sign-extended reset alias.
#if __riscv_xlen == 64
    la t0, .Llow
    slli t0, t0, 32
    srli t0, t0, 32
    jr t0
.Llow:
#endif
    li t0, 0x600
    csrs mstatus, t0
    la t0, handler
    csrw mtvec, t0
    li t0, -1
    csrw pmpaddr0, t0
    li t0, 0x0f
    csrw pmpcfg0, t0
#if __riscv_xlen == 64
    map_table root_entry, middle, 1
    map_table middle, leaves, 1
#else
    map_table root_entry, leaves, 1
#endif
    map_table leaves, page_a, 0xc7
#ifdef BENCH_SV48
    map_table top, root, 1
    la t0, top
    li t1, 9 << 60
#else
    la t0, root
    li t1, 1 << (__riscv_xlen - 1)
#endif
    srli t0, t0, 12
    or t0, t0, t1
    csrw satp, t0
    sfence.vma
    li s0, 0x40000000
    mv s8, s0
    li s7, 0
    li s11, 0
    translated
    vsetivli zero, 16, e8, m1, tu, mu
    vmv.v.i v8, 9
    vse8.v v8, (s0)
    vle8.v v16, (s0)
    vmv.x.s t0, v16
    li t1, 9
    bne t0, t1, fail
    bare
    la t0, page_a
    lw t1, 8(t0)
    li t2, 0x09090909
    bne t1, t2, fail

    // Same VPN/ASID, new PPN and read-only permissions.
    map_table leaves, page_b, 0x43
    sfence.vma s0, zero
    translated
    vle8.v v16, (s0)
    vmv.x.s t0, v16
    li t1, 5
    bne t0, t1, fail
    li s9, 15
    la s10, ro_store
    la s11, after_store
ro_store:
    vse8.v v8, (s0)
    j fail
after_store:
    // MXR enables a read of an execute-only leaf with D clear.
    map_table leaves, page_b, 0x49
    sfence.vma
    li t0, 1 << 19
    csrs mstatus, t0
    translated
    vle8.v v16, (s0)
    vmv.x.s t0, v16
    li t1, 5
    bne t0, t1, fail
    li t0, 1 << 19
    csrc mstatus, t0
    li s9, 13
    la s10, execute_only
    la s11, after_exec
execute_only:
    vle8.v v16, (s0)
    j fail
after_exec:
    map_table leaves, page_b, 0xc7
    sfence.vma
    translated
    li t0, 4088
    add t0, s0, t0
    vle8ff.v v16, (t0)
    csrr t0, vl
    li t1, 8
    bne t0, t1, fail
    csrr t0, vstart
    bnez t0, fail

    // Only the first row is mapped. Both ordinary accesses must report
    // the first byte of the second row. FOF must retire exactly one row.
    vsetvli t0, zero, e8, m2, tu, mu
    li t0, 4096
    add s8, s0, t0
    addi s6, s8, -16
    li s7, 16
    li s9, 13
    la s10, cross_load
    la s11, after_cross_load
cross_load:
    vle8.v v16, (s6)
    j fail
after_cross_load:
    csrw vstart, zero
    translated
    li s9, 15
    la s10, cross_store
    la s11, after_cross_store
cross_store:
    vse8.v v8, (s6)
    j fail
after_cross_store:
    csrw vstart, zero
    translated
    vle8ff.v v16, (s6)
    csrr t0, vl
    bne t0, s7, fail
    csrr t0, vstart
    bnez t0, fail
    // Install a valid second leaf immediately above the PMP TOR limit.
    // The first row succeeds. The next row must fault with a virtual tval.
    bare
    map_table second_leaf, page_c, 0xc7
    la t0, page_c
    srli t0, t0, 2
    csrw pmpaddr0, t0
    sfence.vma
    translated
    vsetvli t0, zero, e8, m2, tu, mu
    li s9, 5
    la s10, pmp_load_cross
    la s11, after_pmp_load
pmp_load_cross:
    vle8.v v16, (s6)
    j fail
after_pmp_load:
    csrw vstart, zero
    translated
    li s9, 7
    la s10, pmp_store_cross
    la s11, after_pmp_store
pmp_store_cross:
    vse8.v v8, (s6)
    j fail
after_pmp_store:
    csrw vstart, zero
    translated
    li s7, 0
    li s9, 5
    la s10, pmp_first_fof
    la s11, after_first_fof
pmp_first_fof:
    vle8ff.v v16, (s8)
    j fail
after_first_fof:
    translated
    mv s8, s0

    // Remove write permission after warming a writable entry.
    vsetivli zero, 16, e8, m1, tu, mu
    vse8.v v8, (s0)
    li t0, 0x0d
    csrw pmpcfg0, t0
    li s9, 7
    la s10, pmp_store
    la s11, pass
pmp_store:
    vse8.v v8, (s0)
    j fail

.balign 4
handler:
    bare
    csrr t0, mepc
    bne t0, s10, fail
    csrr t0, mcause
    bne t0, s9, fail
    csrr t0, mtval
    bne t0, s8, fail
    csrr t0, vstart
    bne t0, s7, fail
    jr s11
pass:
    li a0, 0
    ebreak
fail:
    li a0, 1
    ebreak

.balign 4096
#ifdef BENCH_SV48
top:
    .zero 4096
#endif
root:
#if __riscv_xlen == 64
    .zero 8
root_entry:
    .zero 4088
middle:
    .zero 4096
#else
    .zero 1024
root_entry:
    .zero 3072
#endif
leaves:
    .zero __riscv_xlen / 8
second_leaf:
    .zero 4096 - __riscv_xlen / 8
page_a:
    .zero 4096
page_b:
    .fill 4096, 1, 5
page_c:
    .zero 4096
