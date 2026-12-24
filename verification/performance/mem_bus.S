/* RV64 streaming test. Three independent 64 KiB regions, one pass each.
 * Print rdcycle deltas in hex for cold read, memcpy and memset, in that order.
 * Time the loop through FENCE. Check all data outside the timed regions. */
.option norvc
.option norelax
.section .text
.globl _start
_start:
  la t0, fail
  csrw mtvec, t0
  la s0, cold
  li s1, 1024
  fence rw, rw
  rdcycle s4
1:
  .irp n,0,1,2,3,4,5,6,7
    ld a\n, (8*\n)(s0)
  .endr
  addi s0, s0, 64
  addi s1, s1, -1
  bnez s1, 1b
  fence rw, rw
  rdcycle t0
  sub s4, t0, s4
  li t0, 8191
  bne a7, t0, fail

  la s0, source
  li s2, 0x80200000
  li s1, 1024
  fence rw, rw
  rdcycle s5
2:
  .irp n,0,1,2,3,4,5,6,7
    ld a\n, (8*\n)(s0)
  .endr
  .irp n,0,1,2,3,4,5,6,7
    sd a\n, (8*\n)(s2)
  .endr
  addi s0, s0, 64
  addi s2, s2, 64
  addi s1, s1, -1
  bnez s1, 2b
  fence rw, rw
  rdcycle t0
  sub s5, t0, s5

  li s3, 0x80300000
  li s1, 1024
  li a1, 0xa5a5a5a5a5a5a5a5
  fence rw, rw
  rdcycle s6
3:
  .irp n,0,1,2,3,4,5,6,7
    sd a1, (8*\n)(s3)
  .endr
  addi s3, s3, 64
  addi s1, s1, -1
  bnez s1, 3b
  fence rw, rw
  rdcycle t0
  sub s6, t0, s6
  fence.i

  li s2, 0x80200000
  li s3, 0x80300000
  li s1, 8192
  li t2, 0x1234567800000000
4:
  ld a2, 0(s2)
  ld a3, 0(s3)
  bne a2, t2, fail
  bne a3, a1, fail
  addi t2, t2, 1
  addi s2, s2, 8
  addi s3, s3, 8
  addi s1, s1, -1
  bnez s1, 4b

  li t0, 0x10000000
  .irp reg,s4,s5,s6
    li t1, 28
5:
    srl t2, \reg, t1
    andi t2, t2, 15
    sltiu t3, t2, 10
    bnez t3, 6f
    addi t2, t2, 7
6:
    addi t2, t2, 48
    sb t2, 0(t0)
    addi t1, t1, -4
    bgez t1, 5b
    li t2, 10
    sb t2, 0(t0)
  .endr
  fence iorw, iorw
  li a0, 0
  ebreak
fail:
  li a0, 1
  ebreak

.org 0x10000
cold:
  .set i, 0
  .rept 8192
    .quad i
    .set i, i+1
  .endr
source:
  .set i, 0
  .rept 8192
    .quad 0x1234567800000000 + i
    .set i, i+1
  .endr
