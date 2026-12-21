#include "raptor_platform.h"

.option norvc
.option norelax
.section .text
.globl _start

// All aliases execute the same physical code page. The low identity mapping
// keeps the supervisor and its page tables accessible across both modes.
.equ ram, RAPTOR_MAIN_RAM_BASE
.equ root48, ram + 0x10000
.equ root39, ram + 0x11000
.equ kilo2, ram + 0x12000
.equ kilo1, ram + 0x13000
.equ kilo0, ram + 0x14000
.equ mega2, ram + 0x15000
.equ mega1, ram + 0x16000
.equ vs_root, ram + 0x17000
.equ g_root, ram + 0x18000
.equ g_l2, ram + 0x1c000
.equ split2, ram + 0x1d000
.equ split1, ram + 0x1e000
.equ split0, ram + 0x1f000
.equ first_page, ram + 0x22000
.equ second_page, ram + 0x24000
.equ decoy1, ram + 0x25000
.equ decoy_page, ram + 0x200000
.equ lower, 0x0000200000000000
.equ upper, 0xffffa00000000000
.equ tera,  0xffffc00000000000
.equ asid, 7
.equ rwxad, 0xcf

.macro map base, index, page, flags
  li t0, \base + 8 * (\index)
  li t1, RAPTOR_PTE(\page, \flags)
  sd t1, 0(t0)
.endm

// The first page is accessible. The failing piece must supply mtval, even
// when masking wraps it to zero. The common trap handler also checks mepc.
.macro expect_split_fault op, reg, cause, address
  li s8, \cause
  li s9, \address
  la s10, .Lresume\@
  la s7, .Laccess\@
.Laccess\@:
  \op \reg, (a0)
  j fail
.Lresume\@:
.endm

// Restore the effective data privilege after each M-mode trap. All three
// stores must complete their checks before writing any part of the low word.
.macro check_split_faults load_cause, store_cause, address
  li a1, -1
  sw zero, 0(s0)
  csrw mstatus, a3
  expect_split_fault ld, a2, \load_cause, \address
  csrw mstatus, a3
  expect_split_fault sd, a1, \store_cause, \address
  csrw mstatus, a3
  vsetivli zero, 1, e64, m1, ta, ma
  expect_split_fault vle64.v, v2, \load_cause, \address
  csrw mstatus, a3
  vmv.s.x v2, a1
  expect_split_fault vse64.v, v2, \store_cause, \address
  csrw mstatus, zero
  expect_split_fault hlv.d, a2, \load_cause, \address
  expect_split_fault hsv.d, a1, \store_cause, \address
  lw t0, 0(s0)
  bnez t0, fail
.endm

.macro switch mode, root
  li t0, (\mode << 60) | (asid << 44) | (\root >> 12)
  csrw satp, t0
  sfence.vma
  csrr t1, satp
  bne t0, t1, fail
.endm

// The high PC, loaded value and physical destination are checked separately.
.macro exercise alias, stage
  li s11, \stage
  li t0, \alias
  la t1, high_code
  add t1, t1, t0
  la t2, word
  add t3, t2, t0
  sd s11, 0(t2)
  jalr ra, t1, 0
  bne t4, t1, fail
  bne t5, s11, fail
  ld t5, 0(t2)
  bne t5, t6, fail
.endm

// s7/s8/s9 hold the expected EPC, cause and tval. An unexpected successful
// access falls through to fail. Only the checked trap handler can resume.
.macro expect_fault cause, address
  li s8, \cause
  li s9, \address
  la s10, .Lresume\@
  .if \cause == 1 || \cause == 12
    mv s7, s9
    jalr zero, s9, 0
  .else
    la s7, .Laccess\@
.Laccess\@:
    .if \cause == 7 || \cause == 15
      sd zero, 0(s9)
    .else
      ld t0, 0(s9)
    .endif
  .endif
  j fail
.Lresume\@:
.endm

_start:
  li s11, 1
  li s8, -1
  la t0, trap
  csrw mtvec, t0
  csrw medeleg, zero
  li t0, -1
  csrw pmpaddr0, t0
  li t0, 15
  csrw pmpcfg0, t0

  map root48, 0, root39, 1
  map root39, 2, ram, rwxad
  map root48, 0x040, kilo2, 1
  map root48, 0x140, kilo2, 1
  map kilo2, 2, kilo1, 1
  map kilo1, 0, kilo0, 1
  map kilo0, 0, ram, rwxad
  map root48, 0x041, mega2, 1
  map mega2, 2, mega1, 1
  map mega1, 0, ram, rwxad
  map root48, 0x181, root39, 1
  map root48, 0x180, 0, rwxad

  switch 9, root48
  // Share the lower directories between the two ends of the PMM range.
  // Their 4 KiB leaves map to noncontiguous physical pages.
  map root48, 0xff, split2, 1
  map root48, 0x100, split2, 1
  map split2, 511, split1, 1
  map split2, 0, split1, 1
  map split1, 511, split0, 1
  map split1, 0, split0, 1
  map split0, 511, first_page, rwxad
  map split0, 0, 0, 0
  li s0, first_page + 4092
  li s1, second_page
  li t0, 3 << 32
  csrw 0x30a, t0                    // menvcfg.PMM = PMLEN 16
  csrw 0x60a, t0                    // henvcfg.PMM = PMLEN 16
  li t0, 0x100
  csrw 0x600, t0                    // hstatus.SPVP = S
  li t0, (9 << 60) | (root48 >> 12)
  csrw 0x280, t0
  sfence.vma
  hfence.vvma
  li s11, 16
  li a0, 0x00007ffffffffffc
  li a3, 0x20e00                    // MPRV, MPP=S, enable vector state
  check_split_faults 13, 15, 0xffff800000000000
  map split0, 0, second_page, rwxad
  sfence.vma
  hfence.vvma
  call split_access
  // HLVX.WU spans the same boundary without masking. Its second half
  // reaches a noncanonical Sv48 address even with both leaves present.
  addi a0, a0, 2
  expect_split_fault hlvx.wu, a2, 13, 0x0000800000000000

  // With VS Bare the second piece must wrap to GPA 0. Give the unmasked
  // GPA 2^48 a valid, distinct mapping to catch silent reads and writes.
  li s11, 17
  csrw 0x280, zero
  map g_root, 0x1ff, split2, 1
  map g_root, 0, split2, 1
  map g_root, 0x200, g_l2, 1
  map g_l2, 0, decoy1, 1
  map decoy1, 0, decoy_page, 0xdf
  map split0, 511, first_page, 0xdf
  map split0, 0, 0, 0
  li s2, decoy_page
  li s3, 0x1234abcd
  sw s3, 0(s2)
  li t0, (9 << 60) | (g_root >> 12)
  csrw 0x680, t0
  hfence.gvma
  hfence.vvma
  li a0, 0x0000fffffffffffc
  li s6, 0                          // expected mtval2 = GPA >> 2
  li a3, (1 << 39) | 0x20e00        // MPRV with MPV selects G-only for scalar and vector
  check_split_faults 21, 23, 0
  map split0, 0, second_page, 0xdf
  hfence.gvma
  call split_access
  lw t0, 0(s2)
  bne t0, s3, fail
  addi a0, a0, 2
  hlvx.wu a2, (a0)
  srli a2, a2, 16
  li t0, 0xabcd
  bne a2, t0, fail
  csrw 0x680, zero
  csrw 0x60a, zero
  csrw 0x30a, zero
  hfence.gvma
  li t0, 0x800
  csrw mstatus, t0
  la t0, supervisor
  csrw mepc, t0
  mret

supervisor:
  exercise lower, 2                  // 4 KiB
  exercise upper, 3                  // 4 KiB, differs only in the top VPN bit
  exercise 0x0000208000000000, 4     // 2 MiB
  exercise 0xffffc08000000000, 5     // 1 GiB
  exercise tera, 6                   // 512 GiB

  // A cached terapage must resolve a new subpage, including PA bits above
  // the implemented width. Aliasing the first 4 GiB would hit mapped RAM.
  li t0, tera + ram + 0x234000
  sd s11, 0(t0)
  li t1, ram + 0x234000
  ld t2, 0(t1)
  bne t2, s11, fail
  li s11, 7
  expect_fault 5, tera + ram + (1 << 38)
  expect_fault 7, tera + ram + (1 << 38)
  expect_fault 1, tera + ram + (1 << 38)

  // Bit 47 set with a zero upper extension aliases the warm upper 4 KiB
  // mapping if the canonicality check is missing.
  li s11, 8
  expect_fault 13, 0x0000a00080000000
  expect_fault 15, 0x0000a00080000000
  expect_fault 12, 0x0000a00080000000

  // Remap both aliases of one PTE. Use each full VA as rs1 with a nonzero
  // ASID, checking the new physical data after its own selective fence.
  li s11, 9
  li a3, lower + ram
  li a4, upper + ram
  li a5, asid
  ld t0, 0(a3)
  ld t1, 0(a4)
  bne t0, t1, fail
  li t0, ram + 0x20000
  sd s11, 0(t0)
  map kilo0, 0, (ram + 0x20000), rwxad
  sfence.vma a3, a5
  ld t0, 0(a3)
  bne t0, s11, fail
  sfence.vma a4, a5
  ld t0, 0(a4)
  bne t0, s11, fail
  map kilo0, 0, ram, rwxad
  sfence.vma a3, a5
  sfence.vma a4, a5

  li s11, 10
  switch 8, root39
  exercise 0, 11
  expect_fault 13, lower + ram
  expect_fault 15, upper + ram
  expect_fault 12, lower + ram
  switch 9, root48
  exercise lower, 12
  exercise upper, 13

  // VS Sv48 root leaf produces GPA[49:48]=11. G slot zero covers implicit
  // VS PTE reads. Slot 0x600 remaps the final 1 GiB region to host RAM.
  li s11, 14
  map vs_root, 0x040, (3 << 48), rwxad
  map g_root, 0, 0, 0xdf
  map g_root, 0x600, g_l2, 1
  map g_l2, 1, ram, 0xdf
  li t0, (9 << 60) | (g_root >> 12)
  csrw 0x680, t0                    // hgatp
  csrr t1, 0x680
  bne t0, t1, fail
  li t0, (9 << 60) | (vs_root >> 12)
  csrw 0x280, t0                    // vsatp
  csrr t1, 0x280
  bne t0, t1, fail
  .word 0x62000073                   // hfence.gvma
  .word 0x22000073                   // hfence.vvma
  li t0, 0x100
  csrw 0x600, t0                    // hstatus.SPVP = S
  li a0, lower + 0x40021000
  li a1, 0x12345678
  .word 0x6ab54073                   // hsv.w a1,(a0)
  .word 0x68054673                   // hlv.w a2,(a0)
  bne a1, a2, fail
  li t0, ram + 0x21000
  lw t1, 0(t0)
  bne t1, a1, fail

  // A valid VS PTE can produce GPA bit 50. The G-stage fault must retain
  // that bit in mtval2 while mtval still identifies the original guest VA.
  li s11, 15
  map vs_root, 0x040, (1 << 50), rwxad
  .word 0x22000073                   // hfence.vvma
  li s8, 21
  li s6, ((1 << 50) | 0x40021000) >> 2
  mv s9, a0
  la s7, guest_load
  la s10, guest_fault_checked
guest_load:
  .word 0x68054673                   // hlv.w a2,(a0)
  j fail
guest_fault_checked:
  li s11, 0
fail:
  ecall
  j fail

high_code:
  auipc t4, 0
  ld t5, 0(t3)
  addi t6, t5, 0x123
  sd t6, 0(t3)
  ret

// Use each path to consume a different value produced by the preceding
// path. Direct physical checks bracket the translated operations.
split_access:
  li a1, 0x1122334455667788
  sw a1, 0(s0)
  srli t0, a1, 32
  sw t0, 0(s1)
  csrw mstatus, a3
  ld a2, 0(a0)
  bne a2, a1, fail
  not a1, a1
  sd a1, 0(a0)
  vsetivli zero, 1, e64, m1, ta, ma
  vle64.v v2, (a0)
  vmv.x.s a2, v2
  bne a2, a1, fail
  li a1, 0x123456789abcdef0
  vmv.s.x v2, a1
  vse64.v v2, (a0)
  csrw mstatus, zero
  hlv.d a2, (a0)
  bne a2, a1, fail
  not a1, a1
  hsv.d a1, (a0)
  lwu t0, 0(s0)
  lwu t1, 0(s1)
  slli t1, t1, 32
  or t0, t0, t1
  bne t0, a1, fail
  ret

.balign 4
trap:
  csrr t0, mcause
  li t1, 9
  beq t0, t1, finish
  bne t0, s8, unexpected
  csrr t0, mtval
  bne t0, s9, unexpected
  csrr t0, mepc
  bne t0, s7, unexpected
  li t1, 21
  beq s8, t1, check_gpa
  li t1, 23
  bne s8, t1, resume
check_gpa:
  csrr t0, 0x34b                    // mtval2
  bne t0, s6, unexpected
resume:
  li s8, -1
  csrw mepc, s10
  mret
unexpected:
  ori s11, s11, 0x100
finish:
  li t0, 0x5555
  beqz s11, report
  slli t0, s11, 16
  li t1, 0x3333
  or t0, t0, t1
report:
  // The standalone reference stops at this signature before the MMIO store.
  csrw mscratch, t0
  li t1, RAPTOR_FINISHER_BASE
  sw t0, 0(t1)
1:
  j 1b

// Keep the executable probe and its word on the same 4 KiB physical page.
.org 0xf80
word:
  .dword 0
