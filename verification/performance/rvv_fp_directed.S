#include "../../app/lib/raptor_platform.h"

// Run with the default RV32 or RV64 core and NEMU Difftest. Each arithmetic
// result and the accrued flags are compared by the reference on retirement.
.macro exercise width, count
    vsetivli t0, \count, e\width, m4, tu, mu
    la t1, exact\width
    vle\width\().v v16, (t1)
    vle\width\().v v24, (t1)
    vle\width\().v v8, (t1)
    vfmacc.vv v8, v24, v16
    la t2, scratch
    vse\width\().v v8, (t2)
    vfredusum.vs v5, v16, v24
    vfredosum.vs v6, v16, v24
    vfredmin.vs v4, v16, v24
    vfredmax.vs v7, v16, v24
    vfredusum.vs v5, v16, v24, v0.t
    la t1, special\width
    vle\width\().v v16, (t1)
    csrw fflags, zero
    vfadd.vv v8, v16, v24
    csrr t3, fflags
    andi t3, t3, 16
    beqz t3, fail
    vfsub.vv v8, v24, v16
    vfmul.vv v8, v16, v24
    vfmacc.vv v8, v24, v16
    vfnmacc.vv v8, v24, v16
    vfmsac.vv v8, v24, v16
    vfnmsac.vv v8, v24, v16
    vfmadd.vv v8, v24, v16
    vfnmadd.vv v8, v24, v16
    vfmsub.vv v8, v24, v16
    vfnmsub.vv v8, v24, v16
    vfredosum.vs v4, v16, v24
    vfredmin.vs v5, v16, v24
    vfredmax.vs v6, v16, v24
    csrw fflags, zero
    vsetivli t0, (\count-1), e\width, m4, ta, ma
    csrwi vstart, 1
    vfmacc.vv v8, v24, v16, v0.t
    csrr t3, vstart
    bnez t3, fail
    vfadd.vv v8, v16, v24, v0.t
    vfmul.vv v8, v16, v24, v0.t
    csrr t3, fcsr
    srli t3, t3, 5
    bne t3, s0, fail
.endm

.section .text
.globl _start
_start:
    li t0, 0x6600
    csrs mstatus, t0
    csrw fcsr, zero
    vsetivli t0, 16, e8, m1, tu, mu
    li t1, 0x55
    vmv.v.x v0, t1
    li s0, 0
1:
    csrw frm, s0
    exercise 32, 16
    vsetivli t0, 16, e32, m4, tu, mu
    vfwmacc.vv v8, v24, v16
    la t1, exact32
    flw ft0, 0(t1)
    vfmacc.vf v8, ft0, v16
    la t1, exact64
    fld ft0, 0(t1)
    vfadd.vf v8, v16, ft0
    exercise 64, 8
    vfmacc.vf v8, ft0, v16
    csrw fcsr, zero
    csrr t3, fflags
    bnez t3, fail
    addi s0, s0, 1
    li t0, 5
    bltu s0, t0, 1b
    li a0, 0
    ebreak
fail:
    li t0, RAPTOR_FINISHER_BASE
    li t1, 0x13333
    sw t1, 0(t0)
2:  j 2b

.section .data
.balign 64
exact32:
    .rept 4
    .float 1.0, -2.0, 3.0, 4.0
    .endr
exact64:
    .rept 2
    .double 1.0, -2.0, 3.0, 4.0
    .endr
special32:
    .word 1, 0x807fffff, 0x7fffff, 0x80000000
    .word 0xff800000, 0x7f800000, 0x7fc01234, 0x7f800001
    .word 0x7f7fffff, 0xff7fffff, 0x00800000, 0x80000001
    .word 0x3f800001, 0xbf800001, 0x33800000, 0xb3800000
special64:
    .dword 1, 0x800fffffffffffff, 0x7ff0000000000000, 0x7ff0000000000001
    .dword 0x7fefffffffffffff, 0x8000000000000000, 0xfff0000000000000, 0x7ff8000000000023
scratch: .space 64
