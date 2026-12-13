// default-w4-l2, VLEN=128. Each row prints the mcycle delta in hex.
// Warm each kernel once. Exclude initialization, output, and checking from timing.
.option norvc
.option norelax
.section .text
.globl _start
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
#ifdef BENCH_SV39
    // Use supervisor translation for explicit accesses while timing in M-mode.
    li t0, -1
    csrw pmpaddr0, t0
    li t0, 0x0f
    csrw pmpcfg0, t0
    la t0, root
    srli t0, t0, 12
    li t1, 1 << 63
    or t0, t0, t1
    csrw satp, t0
    sfence.vma
    li t0, 0x1800
    csrc mstatus, t0
    li t0, 0x20800
    csrs mstatus, t0
#endif
    la s6, source
    la s7, destination

    // Timestamp reads can issue before older vector work has retired.
    // Serialize both samples, including the closing fence in the delta.
    .macro measure kernel, label
    call \kernel
    fence iorw, iorw
    rdcycle s3
    call \kernel
    fence iorw, iorw
    rdcycle s4
    sub s4, s4, s3
    la a0, \label
    call report
    .endm

    li s2, 512
    measure copy, copy512
    li s2, 4096
    measure copy, copy4096
    mv a1, s6
    mv a2, s7
    add a3, s6, s2
1:  lw t0, (a1)
    lw t1, (a2)
    bne t0, t1, fail
    addi a1, a1, 4
    addi a2, a2, 4
    bltu a1, a3, 1b
    addi s6, s6, 2
    addi s7, s7, 2
    li s2, 512
    measure copy, copy512off2
    li s2, 4096
    measure copy, copy4096off2
    mv a1, s6
    mv a2, s7
    add a3, s6, s2
1:  lbu t0, (a1)
    lbu t1, (a2)
    bne t0, t1, fail
    addi a1, a1, 1
    addi a2, a2, 1
    bltu a1, a3, 1b
    addi s6, s6, -2
    addi s7, s7, -2
    measure fill, memset4096
    mv a2, s7
    add a3, s7, s2
    li t1, 0x5a
1:  lbu t0, (a2)
    bne t0, t1, fail
    addi a2, a2, 1
    bltu a2, a3, 1b
    measure scan, strlen4096
    bne s5, s2, fail

    vsetvli t0, zero, e8, m8, tu, mu
    vmv.v.i v8, 3
    vmv.v.i v16, 4
    measure move, moves
    measure add, adds
    measure compare, compares
    li s2, 64
    measure copy, copy64
    sb zero, 16(s7)
    mv s6, s7
    measure scan, strlen16
    li t0, 16
    bne s5, t0, fail

    // Packed arithmetic, reductions and cross-register slides. Use m4 so
    // the double-width source of vnclip also fits in a legal register group.
    vsetvli t0, zero, e8, m4, tu, mu
    vmv.v.i v8, 3
    vmv.v.i v16, -1
    vmv.v.i v20, 4
    li s1, 19
    measure sat, sats
    measure avg, avgs
    measure shr, shrs
    measure frac, fracs
    measure clip, clips
    measure sum, sums
    measure max, maxs
    measure up, ups
    measure down, downs
    fence iorw, iorw
    li a0, 0
    ebreak
fail:
    li a0, 1
    ebreak
copy:
    mv a0, s2
    mv a1, s6
    mv a2, s7
1:  vsetvli t0, a0, e8, m8, tu, mu
    vle8.v v8, (a1)
    vse8.v v8, (a2)
    add a1, a1, t0
    add a2, a2, t0
    sub a0, a0, t0
    bnez a0, 1b
    ret
fill:
    mv a0, s2
    mv a1, s7
    li a2, 0x5a
1:  vsetvli t0, a0, e8, m8, tu, mu
    vmv.v.x v8, a2
    vse8.v v8, (a1)
    add a1, a1, t0
    sub a0, a0, t0
    bnez a0, 1b
    ret
scan:
    mv a1, s6
1:  vsetvli t0, zero, e8, m8, tu, mu
    vle8ff.v v8, (a1)
    vmseq.vi v1, v8, 0
    vfirst.m t1, v1
    bgez t1, 2f
    csrr t0, vl
    add a1, a1, t0
    j 1b
2:  sub s5, a1, s6
    add s5, s5, t1
    ret
move:
    .rept 32
    vmv8r.v v24, v8
    .endr
    ret
add:
    .rept 32
    vadd.vv v24, v8, v16
    .endr
    ret
compare:
    .rept 32
    vmseq.vi v1, v8, 3
    .endr
    ret
report:
    li t0, 0x10000000
1:  lbu t1, (a0)
    beqz t1, 2f
    sb t1, (t0)
    addi a0, a0, 1
    j 1b
2:  li t2, __riscv_xlen / 4
    la t3, digits
3:  srli t1, s4, __riscv_xlen - 4
    add t1, t1, t3
    lbu t1, (t1)
    sb t1, (t0)
    slli s4, s4, 4
    addi t2, t2, -1
    bnez t2, 3b
    li t1, 10
    sb t1, (t0)
    ret

    .macro repeat_op name, op:vararg
\name:
    .rept 32
    \op
    .endr
    ret
    .endm
    repeat_op sat, vsaddu.vv v24, v16, v8
    repeat_op avg, vaadd.vv v24, v16, v8
    repeat_op shr, vssra.vv v24, v16, v8
    repeat_op frac, vsmul.vv v24, v16, v8
    repeat_op clip, vnclip.wi v24, v16, 2
    repeat_op sum, vredsum.vs v24, v16, v8
    repeat_op max, vredmax.vs v24, v16, v8
    repeat_op up, vslideup.vx v24, v16, s1
    repeat_op down, vslide1down.vx v24, v16, s1

copy64:     .asciz "copy64 "
strlen16:   .asciz "strlen16 "
sats:       .asciz "vsaddu32 "
avgs:       .asciz "vaadd32 "
shrs:       .asciz "vssra32 "
fracs:      .asciz "vsmul32 "
clips:      .asciz "vnclip32 "
sums:       .asciz "vredsum32 "
maxs:       .asciz "vredmax32 "
ups:        .asciz "vslideup32 "
downs:      .asciz "vslide1down32 "
digits:     .ascii "0123456789abcdef"
copy512:    .asciz "copy512 "
copy4096:   .asciz "copy4096 "
copy512off2: .asciz "copy512off2 "
copy4096off2: .asciz "copy4096off2 "
memset4096: .asciz "memset4096 "
strlen4096: .asciz "strlen4096 "
moves:      .asciz "move32 "
adds:       .asciz "add32 "
compares:   .asciz "compare32 "
.balign 4096
source:
    .rept 512
    .dword 0xfedcba9876543211
    .endr
    .zero 128
.balign 4096
destination:
    .zero 4098
#ifdef BENCH_SV39
.balign 4096
root:
    .dword 0xc7, 0, 0x200000c7
    .zero 4072
#endif
