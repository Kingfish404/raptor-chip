#include "../../app/lib/raptor_platform.h"

// One cache line per RGBA source, destination and output. Measure the same
// 16 pixels repeatedly. Bias followed by the high-byte correction implements
// rounded division by 255. Include over-range colors to exercise saturation.
.section .text
.option norvc
.equ pixman_iterations, 16
.globl _start
_start:
    li t0, 0x6600
    csrs mstatus, t0
    csrw vcsr, zero
    la s0, source
    la s1, destination
    la s2, output
    li s3, 255
    li s4, 128
    li s5, pixman_iterations

.macro blend wide, channel
    vzext.vf2 \wide, \channel
    vmul.vv \wide, \wide, v12
    vadd.vx \wide, \wide, s4
    vsrl.vi v14, \wide, 8
    vadd.vv \wide, \wide, v14
.endm

.macro finish result, wide, channel
    vnsrl.wi v28, \wide, 8
    vsaddu.vv \result, v28, \channel
.endm

.balign 64
pixman_begin:
    vsetivli zero, 16, e8, m1, tu, mu
    vlseg4e8.v v4, (s0)
    vlseg4e8.v v8, (s1)
    vsetivli zero, 16, e16, m2, tu, mu
    vzext.vf2 v12, v7
    vrsub.vx v12, v12, s3
    blend v16, v8
    blend v18, v9
    blend v20, v10
    blend v22, v11
    vsetivli zero, 16, e8, m1, tu, mu
    finish v24, v16, v4
    finish v25, v18, v5
    finish v26, v20, v6
    finish v27, v22, v7
    vsseg4e8.v v24, (s2)
    addi s5, s5, -1
    bnez s5, pixman_begin
pixman_end:
    csrr t0, vxsat
    beqz t0, fail
    la s0, expected
    li s1, 64
1:
    lbu t0, 0(s0)
    lbu t1, 0(s2)
    bne t0, t1, fail
    addi s0, s0, 1
    addi s2, s2, 1
    addi s1, s1, -1
    bnez s1, 1b
    li a0, 0
    ebreak
fail:
    li t0, RAPTOR_FINISHER_BASE
    li t1, 0x13333
    sw t1, 0(t0)
1:  j 1b

.section .data
.balign 64
source:
.set pixel, 0
.rept 16
    .byte (pixel * 13 + 20), (pixel * 17 + 40) & 255, (pixel * 7 + 60), (pixel * 15 + 32) & 255
    .set pixel, pixel + 1
.endr
destination:
.set pixel, 0
.rept 16
    .byte 255 - pixel * 9, 200 - pixel * 5, 180 - pixel * 3, 240 - pixel * 4
    .set pixel, pixel + 1
.endr
output:
    .fill 64, 1, 0xa5
expected:
.macro golden src, dst
    .set sum, ((\src) & 255) + (((\dst) * inv + 127) / 255)
    .if sum > 255
        .byte 255
    .else
        .byte sum
    .endif
.endm
.set pixel, 0
.rept 16
    .set inv, 255 - ((pixel * 15 + 32) & 255)
    golden (pixel*13+20), (255-pixel*9)
    golden (pixel*17+40), (200-pixel*5)
    golden (pixel*7+60), (180-pixel*3)
    golden (pixel*15+32), (240-pixel*4)
    .set pixel, pixel + 1
.endr
