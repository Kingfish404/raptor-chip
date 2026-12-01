/* U-mode ECALL through an S-mode trap frame, with optional identity-mapped
 * supervisor memory and a separate user executable alias (Sv32 or Sv39).
 * Build with verification/scripts/fuzz_link.ld. Define PAGED for translation,
 * or ZERO_ONLY to run the 64-line store loop in M-mode.
 */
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
#ifdef ZERO_ONLY
    j prepare_zero
#endif
    la t0, fail
    csrw mtvec, t0
    li t0, -1
    csrw pmpaddr0, t0
    li t0, 15
    csrw pmpcfg0, t0
    li t0, 0x80
    csrs menvcfg, t0
    li t0, 7
    csrw mcounteren, t0
    csrw scounteren, t0
    li t0, 0x100
    csrw medeleg, t0
    la t0, entry
    csrw stvec, t0
    la sp, frame
    li tp, 0x111
    li t0, 0x222
    csrw sscratch, t0
    la t2, user_call
#ifdef PAGED
    la t0, root
    li t1, 0x200000cf
#if __riscv_xlen == 64
    sd t1, 16(t0)
    ori t1, t1, 16
    sd t1, 8(t0)
    li t1, 8 << 60
#else
    li t3, 2048
    add t3, t0, t3
    sw t1, (t3)
    ori t1, t1, 16
    sw t1, 1024(t0)
    li t1, 1 << 31
#endif
    srli t0, t0, 12
    or t0, t0, t1
    csrw satp, t0
    sfence.vma
    li t0, 0x40000000
    sub t2, t2, t0
#endif
    csrw mepc, t2
    li t0, 0x1800
    csrc mstatus, t0
    mret
user_call:
    ecall
    /* The handler advances sepc and restores the user thread pointer. */
    li t0, 0x111
    bne tp, t0, user_fail
    li a0, 0
    ebreak
user_fail:
    li a0, 1
    ebreak

.balign 4
entry:
    csrrw tp, sscratch, tp
    csrr s0, sepc
    csrr s1, stval
    csrr s2, scause
    csrr s3, sscratch
    bne s0, t2, fail
    bnez s1, fail
    li t0, 8
    bne s2, t0, fail
    li t0, 0x111
    bne s3, t0, fail
    li t0, 0x222
    bne tp, t0, fail
    sw s3, 0(sp)
    csrw sscratch, tp
    csrr a1, sscratch
    csrr a2, sepc
    csrr a3, scause
    csrr a4, stval
    bne a1, tp, fail
    bne a2, s0, fail
    bne a3, s2, fail
    bne a4, s1, fail
    rdtime t0
    rdtime t1
    bltu t1, t0, fail
    rdcycle t0
    rdcycle t1
    bgeu t0, t1, fail
    lw tp, 0(sp)
    bne tp, s3, fail
    fence rw,rw
    fence r,rw
    .word 0x0100000f
prepare_zero:
    la t0, page
    li t1, 64
.globl zero_page
zero_page:
    cbo.zero (t0)
    addi t0, t0, 64
    addi t1, t1, -1
    bnez t1, zero_page
#ifdef ZERO_ONLY
    li a0, 0
    ebreak
#endif
    fence rw,rw
    la t0, page
    li t1, 1024
1:
    lw t3, 0(t0)
    bnez t3, fail
    addi t0, t0, 4
    addi t1, t1, -1
    bnez t1, 1b
    li s4, 8
2:
    la t0, 3f
    jalr zero, t0, 0
3:
    addi s4, s4, -1
    bnez s4, 2b
    addi s0, s0, 4
    csrw sepc, s0
    sret
fail:
    li a0, 1
    ebreak

.section .data
.balign 4096
page:
    .fill 1024, 4, 0xa5a5a5a5
frame:
    .word 0
#ifdef PAGED
.section .bss
.balign 4096
root:
    .space 4096
#endif
