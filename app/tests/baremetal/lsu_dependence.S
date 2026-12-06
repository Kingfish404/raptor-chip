// Build with LSU_DEPENDENCE_CASE=0 (disjoint addresses), 1 (true alias), or 2 (late data).
// Each iteration checks the load before its destination can be overwritten.
.option norvc
.option norelax
.section .text
.globl _start
_start:
    la s0, words
    li s1, 256
    li s2, 17
    li s3, 0x7654321
    li s4, 0x12345
    sw s2, 0(s0)
    sw s2, 4(s0)
loop:
    divu t0, s3, s4
#if LSU_DEPENDENCE_CASE == 2
    sw t0, 0(s0)
    lw t1, 4(s0)
    lw t2, 8(s0)
    lw t3, 12(s0)
    add t2, t2, t3
    bne t1, s2, fail
    bnez t2, fail
    lw t1, 0(s0)
    bne t1, t0, fail
#else
    // Both address-generation paths produce zero. The divide is also
    // consumed as data to keep a live long-latency producer every iteration.
    andi t2, t0, 1
    srli t2, t2, 1
    add t2, t2, s0
    sw s1, 0(t2)
#if LSU_DEPENDENCE_CASE == 1
    lw t1, 0(s0)
    bne t1, s1, fail
#else
    lw t1, 4(s0)
    bne t1, s2, fail
#endif
#endif
    add s3, s3, t0
    addi s1, s1, -1
    bnez s1, loop
    fence rw, rw
    li a0, 0
    ebreak
fail:
    li a0, 1
    ebreak
.balign 64
words:
    .word 0, 0, 0, 0
