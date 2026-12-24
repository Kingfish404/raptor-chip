/* Read and checksum 64 KiB of RGBA32 pixels. FOUR_STREAMS interleaves
 * four cold 16 KiB spans with different cache set offsets. */
#if __riscv_xlen == 64
#define LOAD ld
#define STEP 8
#define EXPECTED 0x0400200004000000
#else
#define LOAD lw
#define STEP 4
#define EXPECTED 0x08002000
#endif

.section .text
.option norvc
.global _start
_start:
  la s0, pixels
#ifdef FOUR_STREAMS
  li t0, 16448
#else
  li t0, 64
#endif
  add s1, s0, t0
  add s2, s1, t0
  add s3, s2, t0
  li s4, 256
  li a0, 0
  li a1, 0
  li a2, 0
  li a3, 0

  fence rw, rw
  csrr s5, mcycle
  csrr s6, minstret
loop:
  .set offset, 0
  .rept 64 / STEP
    LOAD t0, offset(s0)
    LOAD t1, offset(s1)
    LOAD t2, offset(s2)
    LOAD t3, offset(s3)
    add a0, a0, t0
    add a1, a1, t1
    add a2, a2, t2
    add a3, a3, t3
    .set offset, offset + STEP
  .endr
#ifdef FOUR_STREAMS
  .set stride, 64
#else
  .set stride, 256
#endif
  addi s0, s0, stride
  addi s1, s1, stride
  addi s2, s2, stride
  addi s3, s3, stride
  addi s4, s4, -1
  bnez s4, loop
  csrr s7, mcycle
  csrr s8, minstret

  add a0, a0, a1
  add a2, a2, a3
  add a0, a0, a2
  li t0, EXPECTED
  bne a0, t0, fail
  sub a0, s7, s5
  jal print_hex
  sub a0, s8, s6
  jal print_hex
  li a0, 0
  ebreak
fail:
  li a0, 1
  ebreak

/* One 32-bit hexadecimal count per line, cycles first. */
print_hex:
  li t0, 0x10000000
  li t1, 28
1:
  srl t2, a0, t1
  andi t2, t2, 15
  sltiu t3, t2, 10
  bnez t3, 2f
  addi t2, t2, 39
2:
  addi t2, t2, 48
  sb t2, 0(t0)
  addi t1, t1, -4
  bgez t1, 1b
  li t2, 10
  sb t2, 0(t0)
  fence rw, rw
  ret

.section .rodata
.balign 4096
pixels:
  .set pixel, 1
  .rept 4
    .rept 4096
      .word pixel
      .set pixel, pixel + 1
    .endr
#ifdef FOUR_STREAMS
    .zero 64
#endif
  .endr
