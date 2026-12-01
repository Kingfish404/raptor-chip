/* Check precise denied fast reads and the serialized FP status reads on both XLENs. */
.option norvc
.option norelax
.section .text
.globl _start
_start:
    la t0, machine_trap
    csrw mtvec, t0
    csrw medeleg, zero
    li t0, -1
    csrw pmpaddr0, t0
    li t0, 0xf
    csrw pmpcfg0, t0
    csrw scounteren, zero
    csrw mcounteren, zero
    li t0, 0x102800          /* TVM, FS=Initial, MPP=S */
    csrw mstatus, t0
    li s0, 0
    li a7, 0
    la t0, supervisor
    csrw mepc, t0
    mret

supervisor:
    la s1, denied_satp
denied_satp:
    csrr t0, satp
    la s1, denied_s_time
denied_s_time:
    rdtime t0
    li a7, 1
    ecall

user_start:
    la s1, denied_scratch
denied_scratch:
    csrr t0, sscratch
    la s1, denied_u_time
denied_u_time:
    rdtime t0
    li a7, 2
    ecall

.balign 4
machine_trap:
    csrr t0, mcause
    csrr t1, mepc
    bnez a7, change_mode
    li t2, 2
    bne t0, t2, fail
    bne t1, s1, fail
    csrr t2, mtval
#if __riscv_xlen == 64
    lwu t3, 0(t1)
#else
    lw t3, 0(t1)
#endif
    bne t2, t3, fail
    addi s0, s0, 1
    addi t1, t1, 4
    csrw mepc, t1
    mret

change_mode:
    li t2, 2
    beq a7, t2, fp_check
    li t2, 9
    bne t0, t2, fail
    li t0, 2
    csrw mcounteren, t0      /* U-mode time is now denied only by scounteren. */
    li t0, 0x1800
    csrc mstatus, t0
    la t0, user_start
    csrw mepc, t0
    li a7, 0
    mret

fp_check:
    li t2, 8
    bne t0, t2, fail
    li t2, 4
    bne s0, t2, fail
    li t0, 0x3f800000
    fmv.w.x f1, t0
    fmv.w.x f2, zero
    csrw fflags, zero
    li t0, 0x6000
    csrc mstatus, t0
    li t0, 0x2000
    csrs mstatus, t0
    fdiv.s f3, f1, f2
    frflags t1
    csrr t2, sstatus
    li t0, 8
    bne t1, t0, fail
    li t0, 0x6000
    and t2, t2, t0
    bne t2, t0, fail
    li a0, 0
    ebreak
fail:
    li a0, 1
    ebreak
