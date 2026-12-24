// L1D-hit timing and architectural checks for VLEN=128. No stack or runtime.
// Warm the complete source and destination before timing. Time a second call
// including its return and closing fence. Print cycle counts in hexadecimal.
.option norvc
.option norelax
.section .text
.globl _start
_start:
#if __riscv_xlen == 64
    la t0, 1f
    slli t0, t0, 32
    srli t0, t0, 32
    jr t0
1:
#endif
    li t0, 0x600
    csrs mstatus, t0
    la s6, source
    la s7, destination
    vsetvli t0, zero, e32, m8, tu, mu
    mv a1, s6
    mv a2, s7
    li t1, 4
1:  vle32.v v8, (a1)
    vle32.v v16, (a2)
    addi a1, a1, 128
    addi a2, a2, 128
    addi t1, t1, -1
    bnez t1, 1b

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
    vsetvli t0, zero, e32, m1, tu, mu
    measure loads, load1
    measure stores, store1
    vsetvli t0, zero, e32, m4, tu, mu
    measure loads, load4
    measure stores, store4
    vsetvli t0, zero, e32, m8, tu, mu
    measure loads, load8
    measure stores, store8
    vsetvli t0, zero, e8, m1, tu, mu
    measure segloads, segload4
    measure segstores, segstore4
    vsetvli t0, zero, e8, m8, tu, mu
    measure copy, copy512
    mv a1, s6
    mv a2, s7
    li a3, 512
    call compare
    vsetvli t0, zero, e8, m1, tu, mu
    measure pixels, rgba512
    mv a1, s6
    mv a2, s7
    li t2, 128
1:  lw t0, (a1)
    lw t1, (a2)
    li t3, 0xff
    xor t0, t0, t3
    bne t0, t1, fail
    addi a1, a1, 4
    addi a2, a2, 4
    addi t2, t2, -1
    bnez t2, 1b

    // Also sample the compute paths with the same warm 32-op window.
    // Exact inputs avoid differences between legal unordered sum trees.
    li t0, 0x6000
    csrs mstatus, t0
    csrw fcsr, zero
    vsetvli t0, zero, e32, m4, tu, mu
    li t1, 0x3f800000
    vmv.v.x v16, t1
    vmv.v.i v24, 0
    measure sums, sum32
    vmv.x.s t0, v8
    li t1, 0x41800000
    bne t0, t1, fail
    csrr t0, fflags
    bnez t0, fail
    .macro reverse width, label
    vsetvli t0, zero, e\width, m4, tu, mu
    addi s5, t0, -1
    vid.v v16
    vrsub.vx v24, v16, s5
    measure gathers, \label
    vmv.x.s t0, v8
    bne t0, s5, fail
    vmsne.vv v0, v8, v24
    vcpop.m t0, v0
    bnez t0, fail
    .endm
    reverse 8, gather8
    reverse 32, gather32
    vsetvli t0, zero, e8, m1, tu, mu

    // No fence between scalar writes, the vector load, vector store and
    // scalar reads. Check byte and halfword updates in opposite 64-bit banks.
    li t0, 0x3412
    li t1, 0x65
    sh t0, 2(s6)
    sb t1, 13(s6)
    vle8.v v8, (s6)
    vse8.v v8, (s7)
    lhu t2, 2(s7)
    bne t2, t0, fail
    lbu t2, 13(s7)
    bne t2, t1, fail

    .macro roundtrip ldop, stop, bytes, off
    addi a1, s6, \off
    addi a2, s7, \off
    \ldop v8, (a1)
    \stop v8, (a2)
    li a3, \bytes
    call compare
    .endm
    roundtrip vlseg2e8.v, vsseg2e8.v, 32, 0
    roundtrip vlseg3e8.v, vsseg3e8.v, 48, 0
    roundtrip vlseg4e8.v, vsseg4e8.v, 64, 0
    roundtrip vlseg4e8.v, vsseg4e8.v, 64, 3
    // Indexed and strided transfers have aligned base addresses, but
    // address every other byte. The intervening sentinels must survive.
    vid.v v2
    vsll.vi v2, v2, 1
    li t0, 2
    li t1, 0x5a
    li t2, 32
    mv a1, s7
1:  sb t1, (a1)
    addi a1, a1, 1
    addi t2, t2, -1
    bnez t2, 1b
    vluxei8.v v8, (s6), v2
    vsse8.v v8, (s7), t0
    vlse8.v v9, (s7), t0
    vsuxei8.v v9, (s7), v2
    mv a1, s6
    mv a2, s7
    li t2, 16
1:  lbu t3, (a1)
    lbu t4, (a2)
    bne t3, t4, fail
    lbu t4, 1(a2)
    bne t4, t1, fail
    addi a1, a1, 2
    addi a2, a2, 2
    addi t2, t2, -1
    bnez t2, 1b
    roundtrip vl8re8.v, vs8r.v, 128, 0
#if __riscv_xlen == 64
    vsetvli t0, zero, e64, m1, tu, mu
    roundtrip vlseg2e64.v, vsseg2e64.v, 32, 0
    roundtrip vlseg4e64.v, vsseg4e64.v, 64, 0
#endif
    vsetvli t0, zero, e32, m4, tu, mu
    roundtrip vle32.v, vse32.v, 64, 4
    vsetvli t0, zero, e16, m2, tu, mu
    roundtrip vle16.v, vse16.v, 32, 2
    vsetvli t0, zero, e64, m4, tu, mu
    roundtrip vle64.v, vse64.v, 64, 0
    vsetvli t0, zero, e8, m8, tu, mu
    roundtrip vle8.v, vse8.v, 128, 3
    la s6, source_cross
    la s7, dest_cross
    roundtrip vle8.v, vse8.v, 128, 0
    roundtrip vle8ff.v, vse8.v, 128, 5
    csrr t0, vl
    li t1, 128
    bne t0, t1, fail
    fence iorw, iorw
    li a0, 0
    ebreak
fail:
    li a0, 1
    ebreak

compare:
1:  lbu t0, (a1)
    lbu t1, (a2)
    bne t0, t1, fail
    addi a1, a1, 1
    addi a2, a2, 1
    addi a3, a3, -1
    bnez a3, 1b
    ret

loads:
    .rept 32
    vle32.v v8, (s6)
    .endr
    ret
stores:
    .rept 32
    vse32.v v8, (s7)
    .endr
    ret
segloads:
    .rept 32
    vlseg4e8.v v8, (s6)
    .endr
    ret
segstores:
    .rept 32
    vsseg4e8.v v8, (s7)
    .endr
    ret
copy:
    mv a1, s6
    mv a2, s7
    li a3, 4
1:  vle8.v v8, (a1)
    vse8.v v8, (a2)
    addi a1, a1, 128
    addi a2, a2, 128
    addi a3, a3, -1
    bnez a3, 1b
    ret
pixels:
    mv a1, s6
    mv a2, s7
    li a3, 8
1:  vlseg4e8.v v8, (a1)
    vxor.vi v8, v8, -1
    vsseg4e8.v v8, (a2)
    addi a1, a1, 64
    addi a2, a2, 64
    addi a3, a3, -1
    bnez a3, 1b
    ret
sums:
    .rept 32
    vfredusum.vs v8, v16, v24
    .endr
    ret
gathers:
    .rept 32
    vrgather.vv v8, v16, v24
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

digits:    .ascii "0123456789abcdef"
load1:     .asciz "vle32m1 "
store1:    .asciz "vse32m1 "
load4:     .asciz "vle32m4 "
store4:    .asciz "vse32m4 "
load8:     .asciz "vle32m8 "
store8:    .asciz "vse32m8 "
segload4:  .asciz "vlseg4e8 "
segstore4: .asciz "vsseg4e8 "
copy512:   .asciz "copy512 "
rgba512:   .asciz "rgba512 "
sum32:     .asciz "sum32m4 "
gather8:   .asciz "gather8m4 "
gather32:  .asciz "gather32m4 "

.balign 4096
source:
    .set word, 0x34561208
    .rept 128
    .word word
    .set word, word + 0x01010101
    .endr
destination:
    .zero 512
    .zero 3008
source_cross:
    .rept 12
    .dword 0x0123456789abcdef, 0xfedcba9876543210
    .endr
    .zero 3904
dest_cross:
    .zero 192
