/* Cold aligned 4 KiB destination, one full line per loop iteration.
 * Build with -DCOPY for memcpy, -DZERO for cbo.zero or -DVERIFY for
 * the maintenance/readback regression. Link .text at 0x80000000.
 * FENCE.I drains all L1D victims before EBREAK.
 */
#if __riscv_xlen == 64
#define LOAD ld
#define STORE sd
#define STEP 8
#else
#define LOAD lw
#define STORE sw
#define STEP 4
#endif

.option norelax
.option norvc
.section .text
.globl _start
_start:
  li s0, 0x80040000
  li s1, 0x80041000
  la s2, source
  li t0, 0x5a5a5a5a
#if __riscv_xlen == 64
  slli t1, t0, 32
  or t0, t0, t1
#endif
1:
#ifdef ZERO
  cbo.zero (s0)
#else
  .set offset, 0
  .rept 64 / STEP
#ifdef COPY
    LOAD t0, offset(s2)
#endif
    STORE t0, offset(s0)
    .set offset, offset + STEP
  .endr
#endif
  addi s0, s0, 64
  addi s2, s2, 64
  bne s0, s1, 1b
  fence.i
#ifdef VERIFY
  li s0, 0x80040000
  la s2, source
2:
  cbo.clean (s0)
  cbo.flush (s0)
  cbo.inval (s0)
  fence rw, rw
  .set offset, 0
  .rept 64 / STEP
#ifdef COPY
    LOAD t0, offset(s2)
#elif defined(ZERO)
    li t0, 0
#endif
    LOAD t1, offset(s0)
    bne t1, t0, failed
    .set offset, offset + STEP
  .endr
  addi s0, s0, 64
  addi s2, s2, 64
  bne s0, s1, 2b
#endif
  li a0, 0
  ebreak
failed:
  li a0, 1
  ebreak

.balign 4096
source:
  .set index, 0
  .rept 1024
    .word 0x87654321 + index * 0x12345
    .set index, index + 1
  .endr

#if defined(VERIFY) && defined(ZERO)
  /* A dropped zero write must fail readback even on zero-filled RAM. */
  .org 0x40000
  .fill 4096, 1, 0xa5
#endif
