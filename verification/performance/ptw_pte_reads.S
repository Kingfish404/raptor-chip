/* Sv32/Sv39: remap a data page and a neighboring executable page, then
 * read and execute through the aliases after SFENCE.VMA. Both the PTEs
 * and the old values in backing memory are live during the experiment. */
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
  li t0, -1
  csrw pmpaddr0, t0
  li t0, 0x1f
  csrw pmpcfg0, t0
  map_two_pages_and_enter_s

supervisor:
  la s0, level0
  li s1, 0x40000000
  li s2, 0x40001000
  li s3, 64
walk:
  andi s4, s3, 1
  la t0, page_a
  la t1, code_a
  beqz s4, install
  la t0, page_b
  la t1, code_b
install:
  srli t0, t0, 2
  ori t0, t0, 0xc7
  REG_S t0, 0(s0)
  srli t1, t1, 2
  ori t1, t1, 0x4b
  REG_S t1, (__riscv_xlen/8)(s0)
  sfence.vma
  lw t0, 0(s1)
  bne t0, s4, machine_trap
  jalr ra, s2, 0
  bne a0, s4, machine_trap
  addi s3, s3, -1
  bnez s3, walk
  li a0, 0
  ebreak
machine_trap:
  li a0, 1
  ebreak

.balign 4096
code_a:
  li a0, 0
  ret
.balign 4096
code_b:
  li a0, 1
  ret
.section .data
.balign 4096
page_a: .word 0
.balign 4096
page_b: .word 1
.section .bss
.balign 4096
root: .zero 4096
level1: .zero 4096
level0: .zero 4096
