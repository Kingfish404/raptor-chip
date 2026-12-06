/* Read one word per line over 128 KiB. Four passes check the sum under
 * one Sv39 2 MiB or Sv32 4 MiB leaf. MPRV selects supervisor translation. */
.option norvc
.option norelax
.section .text
.globl _start
_start:
  la t0, fail
  csrw mtvec, t0
  li t0, -1
  csrw pmpaddr0, t0
  li t0, 31
  csrw pmpcfg0, t0
#if __riscv_xlen == 64
  la t0, level1
  srli t0, t0, 2
  ori t0, t0, 1
  la t1, root
  sd t0, 16(t1)
  fence rw, rw
#endif
  la t0, root
  srli t0, t0, 12
#if __riscv_xlen == 64
  li t1, 0x8000000000000000
#else
  li t1, 0x80000000
#endif
  or t0, t0, t1
  csrw satp, t0
  sfence.vma
  /* MPRV=1, MPP=S */
  li t0, 0x20800
  csrs mstatus, t0
  li s4, 4
again:
  la s0, data
  li s1, 2048
  li s2, 0
scan:
  lw t0, 0(s0)
  add s2, s2, t0
  addi s0, s0, 64
  addi s1, s1, -1
  bnez s1, scan
  li t0, 2048
  bne s2, t0, fail
  addi s4, s4, -1
  bnez s4, again
  li a0, 0
  ebreak
fail:
  li a0, 1
  ebreak
.balign 4096
data:
  .rept 2048
  .word 1
  .zero 60
  .endr
.balign 4096
root:
#if __riscv_xlen == 64
  .zero 16
  .quad 0
  .zero 4072
.balign 4096
level1:
  .quad 0x200000cf
#else
  .zero 2048
  .word 0x200000cf
#endif
