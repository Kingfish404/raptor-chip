// Exercise dependencies across serialized vector retirement and an interrupt
// inside an uninterrupted run of non-idempotent vector register updates.
.option norvc
.option norelax
.section .text
.globl _start
_start:
    la t0, handler
    csrw mtvec, t0
    li s0, 0
    // VS=Off. Check the exception PC and resume at the next instruction.
    li t0, 0x600
    csrc mstatus, t0
disabled:
    vmv.v.i v8, 0
    li t0, 1
    bne s0, t0, fail
    li t0, 0x6600
    csrs mstatus, t0
    li t0, 4
    vsetvli t1, t0, e32, m1, tu, mu
    addi t2, t1, -4
    bnez t2, fail
    csrr t2, vl
    bne t1, t2, fail
    li t0, 0x3f800000
    vmv.v.x v8, t0
    vfmv.f.s ft0, v8
    fadd.s ft1, ft0, ft0
    fmv.x.w t1, ft1
    li t0, 0x40000000
    bne t1, t0, fail

    // With MPRV=S, TOR permits the first six bytes at page_end-6.
    la a1, page_end
#if __riscv_xlen == 64
    slli a1, a1, 32
    srli a1, a1, 32
#endif
    srli t0, a1, 2
    csrw pmpaddr0, t0
    li t0, 0x0f
    csrw pmpcfg0, t0
    li t0, 0x1800
    csrc mstatus, t0
    li t0, 0x20800
    csrs mstatus, t0
    addi a1, a1, -6
    vsetivli zero, 16, e8, m1, tu, mu
    vle8ff.v v8, (a1)
    csrr t0, vl
    li t1, 6
    bne t0, t1, fail
    csrr t0, vstart
    bnez t0, fail
    vmseq.vi v0, v8, 5
    vfirst.m t0, v0
    li t1, 4
    bne t0, t1, fail
    li t0, 0x20000
    csrc mstatus, t0

    vsetvli t0, zero, e8, m8, tu, mu
    vmv.v.i v8, 0
    li s1, 0x02004000
    li t0, 128
    csrw mie, t0
    csrsi mstatus, 8
    li t2, 0x0200bff8
    lw t0, (t2)
    addi t0, t0, 4
    sw t0, (s1)
    sw zero, 4(s1)
    fence iorw, iorw
updates:
    .rept 32
    vadd.vi v8, v8, 1
    .endr
updates_end:
    vmv.x.s t0, v8
    li t1, 32
    bne t0, t1, fail
    li t0, 2
    bne s0, t0, fail
    // Difftest observes the full VRF at retirement. Use alternating mask bits,
    // distinct operands and high-bit-set data for signed ordering and shifts.
    la a1, operands
    la a2, result
    li a3, 16
    vsetivli zero, 16, e8, m1, tu, mu
    vlm.v v0, (a1)
    vid.v v4
    vsll.vi v4, v4, 3
    .macro exercise width
    vsetvli t0, zero, e\width, m1, tu, mu
    vle\width\().v v8, (a1)
    vmv.v.i v16, -7
    vmv.v.v v24, v8
    vmv.v.x v24, a3
    vmerge.vim v24, v8, -11, v0
    vmerge.vxm v24, v8, a3, v0
    vmerge.vvm v24, v8, v16, v0
    vmin.vv v24, v8, v16
    vmin.vx v24, v8, a3, v0.t
    vmax.vv v24, v8, v16
    vmax.vx v24, v8, a3, v0.t
    vminu.vv v24, v8, v16
    vminu.vx v24, v8, a3, v0.t
    vmaxu.vv v24, v8, v16
    vmaxu.vx v24, v8, a3, v0.t
    vsll.vv v24, v8, v16
    vsll.vx v24, v8, a3, v0.t
    vsll.vi v24, v8, 31
    vsrl.vv v24, v8, v16
    vsrl.vx v24, v8, a3, v0.t
    vsrl.vi v24, v8, 31
    vsra.vv v24, v8, v16
    vsra.vx v24, v8, a3, v0.t
    vsra.vi v24, v8, 31
    vse\width\().v v24, (a2)
    vle\width\().v v16, (a2), v0.t
    vlse\width\().v v8, (a1), a3
    vsse\width\().v v8, (a2), a3
    vlse\width\().v v24, (a2), a3
    vluxei8.v v8, (a1), v4
    vsuxei8.v v8, (a2), v4
    vloxei8.v v16, (a2), v4
    vsoxei8.v v16, (a2), v4
    vlseg2e\width\().v v8, (a1)
    vsseg2e\width\().v v8, (a2)
    vlseg2e\width\().v v16, (a2)
    .endm
    exercise 8
    exercise 16
    exercise 32
    exercise 64
    li a0, 0
    ebreak

.balign 4
handler:
    csrr t3, mcause
    csrr t4, mepc
    bnez s0, timer
    li t5, 2
    bne t3, t5, fail
    la t5, disabled
    bne t4, t5, fail
    addi t4, t4, 4
    csrw mepc, t4
    addi s0, s0, 1
    mret
timer:
    li t5, 1
    bne s0, t5, fail
    li t5, (1 << (__riscv_xlen - 1)) | 7
    bne t3, t5, fail
    la t5, updates
    bleu t4, t5, fail
    la t5, updates_end
    bgtu t4, t5, fail
    li t5, -1
    sw t5, 4(s1)
    fence iorw, iorw
    addi s0, s0, 1
    mret

fail:
    li a0, 1
    ebreak

.balign 4096
    .zero 4090
    .byte 1, 2, 3, 4, 5, 6
page_end:
.balign 16
operands:
    .rept 16
    .dword 0x817f03f9f72a55aa, 0x08f5e4d38025c67b
    .endr
result:
    .zero 256
