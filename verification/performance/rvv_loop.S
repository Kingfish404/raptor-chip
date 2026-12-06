#include "../../app/lib/raptor_platform.h"

// Short strip-mined RVV loops. Build with -DKERNEL=1 (strlen), 2 (memcpy),
// or 3 (vfmacc), and -DAVL=8, 16 or 32. Build for the target XLEN.
#if AVL != 8 && AVL != 16 && AVL != 32
#error "select AVL 8, 16, or 32"
#endif
.section .text
.globl _start
_start:
    li t0, 0x6600
    csrs mstatus, t0
    li s0, AVL
#if KERNEL == 1
    la s1, source
    mv s2, s1
1:
    vsetvli t0, s0, e8, m2, tu, mu
    vle8.v v2, (s1)
    vmseq.vi v0, v2, 0
    vfirst.m t1, v0
    bgez t1, 2f
    add s1, s1, t0
    j 1b
2:
    add s1, s1, t1
    sub s1, s1, s2
    li t0, 511
    bne s1, t0, fail
#elif KERNEL == 2
    la s1, source
    la s2, destination
    li s3, 512
1:
    vsetvli t0, s0, e8, m2, tu, mu
    vle8.v v2, (s1)
    vse8.v v2, (s2)
    add s1, s1, t0
    add s2, s2, t0
    sub s3, s3, t0
    bnez s3, 1b
    lw t0, -4(s1)
    lw t1, -4(s2)
    bne t0, t1, fail
#elif KERNEL == 3
    vsetvli t0, s0, e32, m8, tu, mu
    li t1, 0x3f800000
    vmv.v.i v8, 0
    vmv.v.x v16, t1
    vmv.v.x v24, t1
    li s1, 32
1:
    vsetvli t0, s0, e32, m8, tu, mu
    vfmacc.vv v8, v16, v24
    addi s1, s1, -1
    bnez s1, 1b
    vmv.x.s t0, v8
    li t1, 0x42000000
    bne t0, t1, fail
#else
#error "select a kernel"
#endif
    li a0, 0
    ebreak
fail:
    // NPC accepts EBREAK as success. Use the platform failure device here.
    li t0, RAPTOR_FINISHER_BASE
    li t1, 0x13333
    sw t1, 0(t0)
1:  j 1b

.section .data
.balign 64
source:
    .fill 511, 1, 0x51
    .byte 0
destination:
    .fill 512, 1, 0xaa
