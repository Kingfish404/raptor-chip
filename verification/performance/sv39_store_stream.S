/* Build with verification/scripts/fuzz_link.ld and app/tests/baremetal on the
 * include path. The UART prints two hexadecimal rdcycle deltas, one for
 * 4096 stores and one for 4096 store/load pairs, including loop and drain cycles.
 */
#include "page_fault_macros.h"
.option norvc
.option norelax
.section .text
.globl _start
_start:
  la t0, machine_trap
  csrw mtvec, t0
  csrw mie, zero
  csrw medeleg, zero
  li t0, 1
  csrw mcounteren, t0
  li t0, -1
  csrw pmpaddr0, t0
  li t0, 0x1f
  csrw pmpcfg0, t0
  map_two_pages_and_enter_s

supervisor:
  li s0, 0x40000000
  li s1, 0x40001000
  li s2, 0x13579bdf
  sd s2, (s0)
  sd s2, (s1)
  fence rw, rw
  li t0, 64
  rdcycle s3
1:
  .set offset, 0
  .rept 64
    sd s2, offset(s0)
    .set offset, offset + 8
  .endr
  addi t0, t0, -1
  bnez t0, 1b
  fence rw, rw
  rdcycle s4
  sub s3, s4, s3

  li t0, 64
  rdcycle s4
2:
  .set offset, 0
  .rept 64
    sd s2, offset(s1)
    ld t1, offset(s0)
    .set offset, offset + 8
  .endr
  addi t0, t0, -1
  bnez t0, 2b
  fence rw, rw
  rdcycle s5
  sub s4, s5, s4
  bne t1, s2, fail
  /* Check both physical pages independently of the timed virtual accesses. */
  la t0, page_a
  la t3, page_b
  li t1, 64
3:
  ld t2, (t0)
  bne t2, s2, fail
  ld t2, (t3)
  bne t2, s2, fail
  addi t3, t3, 8
  addi t0, t0, 8
  addi t1, t1, -1
  bnez t1, 3b

  /* Retarget the warm VPN, invalidate it and verify the first new write. */
  la t0, page_b
  srli t0, t0, 2
  ori t0, t0, 0xc7
  la t1, level0
  sd t0, (t1)
  sfence.vma s0, zero
  sd zero, (s0)
  fence rw, rw
  la t0, page_b
  ld t0, (t0)
  bnez t0, fail
  la t0, page_a
  ld t0, (t0)
  bne t0, s2, fail
  ecall
  j fail

machine_trap:
  csrr t0, mcause
  li t1, 9
  bne t0, t1, fail
  li t3, 0x10000000
  mv a1, s3
  jal print_cycles
  mv a1, s4
  jal print_cycles
pass:
  fence iorw, iorw
  li a0, 0
  ebreak
fail:
  li a0, 1
  ebreak
  j fail

print_cycles:
  li t0, 8
1:
  srliw t1, a1, 28
  slliw a1, a1, 4
  li t2, 10
  bltu t1, t2, 2f
  addi t1, t1, 39
2:
  addi t1, t1, 48
  sb t1, (t3)
  addi t0, t0, -1
  bnez t0, 1b
  li t1, 10
  sb t1, (t3)
  ret

.section .data
.balign 4096
root: .zero 4096
level1: .zero 4096
level0: .zero 4096
page_a: .zero 4096
page_b: .zero 4096
