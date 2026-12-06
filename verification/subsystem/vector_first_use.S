#include "../../app/lib/raptor_platform.h"

// Replay Linux's vector register discard on the first user RVV instruction.
// Consecutive LMUL=8 moves fill the VPU while younger moves wait in the ALQ.
.option norelax
.option nopic
.section .text
.globl _start
_start:
    la t0, fail
    csrw mtvec, t0
    la t0, first_use
    csrw stvec, t0
    li t0, -1
    csrw pmpaddr0, t0
    li t0, 31
    csrw pmpcfg0, t0
    li t0, 4
    csrw medeleg, t0
    li t0, 0x1e00             // MPP=U, VS=Off
    csrc mstatus, t0
    la t0, user
    csrw mepc, t0
    li s0, 0
    mret

.balign 4
first_use:
    bnez s0, fail
    csrr t0, scause
    li t1, 2
    bne t0, t1, fail
    csrr t0, sepc
    la t1, user
    bne t0, t1, fail
    li t0, 0x600
    csrs sstatus, t0
    vsetvli a5, zero, e8, m8, ta, ma
    li a5, -1
    slli a5, a5, (__riscv_xlen - 1)
    vmv.v.i v0, -1
    vmv.v.i v8, -1
    vmv.v.i v16, -1
    vmv.v.i v24, -1
    vsetvl a4, zero, a5       // leave vill set until userspace configures V
    bnez a4, fail
    li s0, 1
    sret

user:
    vsetivli t0, 1, e8, m1, tu, mu
    bne t0, s0, fail
    li t1, -1
    .irp group,0,8,16,24
    vmv.x.s t0, v\group
    bne t0, t1, fail
    .endr
    li a0, 0
    ebreak

.balign 4
fail:
    li t0, RAPTOR_FINISHER_BASE
    li t1, 0x13333
    sw t1, 0(t0)
1:  j 1b
