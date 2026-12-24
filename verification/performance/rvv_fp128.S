#include "../../app/lib/raptor_platform.h"

// AXPY visits 16 FP32 elements per iteration. Both the input and destination
// are read from RAM. The coefficient is held in v24 across iterations.
#ifndef ITERS
#define ITERS 32
#endif
.option norvc
.section .text
.globl _start
_start:
    li t0, 0x6600
    csrs mstatus, t0
    csrw fcsr, zero
    la s0, x
    la s1, y
    vsetivli t0, 16, e32, m4, tu, mu
    li t1, 0x40000000
    vmv.v.x v24, t1
    li s2, ITERS
    .balign 32
loop:
    vle32.v v8, (s1)
    vle32.v v16, (s0)
    vfmacc.vv v8, v24, v16
    vse32.v v8, (s1)
    addi s0, s0, 64
    addi s1, s1, 64
    addi s2, s2, -1
    bnez s2, loop
    csrr t0, fflags
    bnez t0, fail
    lw t0, -4(s1)
    li t1, 0x40a00000
    bne t0, t1, fail
    li a0, 0
    ebreak
fail:
    li t0, RAPTOR_FINISHER_BASE
    li t1, 0x13333
    sw t1, 0(t0)
1:  j 1b

.section .data
.balign 64
x:  .fill 512, 4, 0x3f800000
y:  .fill 512, 4, 0x40400000
