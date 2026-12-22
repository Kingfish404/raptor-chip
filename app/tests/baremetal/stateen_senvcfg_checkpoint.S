/* Save in S-mode with mstateen0 and senvcfg enabled; the resumed stream must
 * read/write senvcfg and read sstateen0 in S-mode and execute cbo.flush in
 * U-mode without illegal-instruction traps. */
.option norvc
.option norelax
.section .text
.globl _start, checkpoint_stateen
_start:
  csrw mstatus, zero
  csrw mie, zero
  csrw medeleg, zero
  csrw mideleg, zero
  la t0, m_trap
  csrw mtvec, t0
  la t0, s_trap
  csrw stvec, t0

  /* Open full physical address space to S/U modes via PMP0 NAPOT RWX. */
  li t0, -1
  csrw pmpaddr0, t0
  li t0, 0x1f
  csrw pmpcfg0, t0

  /* Enable Zicbom cbo.clean/cbo.flush (CBCFE=bit 6, 0x40) in menvcfg and
   * senvcfg, and grant S/U access via mstateen0 (SE0=bit 63/31, ENVCFG=62/30). */
  li t0, 0x40
  csrw menvcfg, t0
#if __riscv_xlen == 64
  li t0, 0xc000000000000000
  csrw 0x30c, t0
#else
  li t0, 0xc0000000
  csrw 0x31c, t0
#endif
  li t0, 0x40
  csrw 0x10a, t0

  /* Drop to S-mode at checkpoint_stateen via mret (MPP = 1). */
  li t0, (1 << 11)
  csrw mstatus, t0
  la t0, checkpoint_stateen
  csrw mepc, t0
  mret

checkpoint_stateen:
  nop
  /* Leave sufficient instructions for the save trigger to quiesce the core. */
  .rept 128
  nop
  .endr

  /* 1. Verify S-mode read and write of senvcfg (0x10a) succeed and preserve
   *    CBCFE=1 (0x40). Mirrors Linux __schedule()/switch_to csrw senvcfg. */
  csrr t0, 0x10a
  li t1, 0x40
  bne t0, t1, s_fail
  csrw 0x10a, t1
  csrr t0, 0x10a
  bne t0, t1, s_fail

  /* 2. Verify S-mode read of sstateen0 (0x10c) succeeds (mstateen0.SE0=1). */
  csrr t0, 0x10c
  bnez t0, s_fail

  /* 3. Drop to U-mode (SPP = 0) and execute cbo.flush on RAM line. */
  li t0, (1 << 8)
  csrc sstatus, t0
  la t0, u_entry
  csrw sepc, t0
  sret

u_entry:
  la a0, cbo_line
  /* cbo.flush 0(a0): opcode=0x0f, funct3=2, rs1=a0(10), imm=2. */
  .word 0x0025200f
  fence rw, rw
  /* Signal PASS to M-mode via U-mode ECALL (mcause == 8). */
  li a0, 0
  ecall

s_trap:
s_fail:
  li a0, 1
  ecall

m_trap:
  csrr t0, mcause
  li t1, 8
  bne t0, t1, fail
  bnez a0, fail
  li a0, 0
  ebreak

fail:
  li a0, 1
  ebreak

.section .data
.balign 64
cbo_line:
  .space 64
