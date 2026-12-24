// RV32/RV64 NEMU Difftest checks the entire VRF, including fractional tails.
// Each shape runs both vm values and all four vma/vta policies. Only the
// designated illegal gathers may trap. No stack or data memory is needed.
// The number of reserved fractional LMULs equals log2(SEW/8).
// e8,m8 is also reserved for ei16 because index EMUL would be 16.
#if !defined(SEW_CODE) || !defined(EI16)
#error "build with the vector-gather-diff target"
#endif
#if EI16
#define OP vrgatherei16.vv
#define INDEX_SEW 1
#else
#define OP vrgather.vv
#define INDEX_SEW SEW_CODE
#endif
#if EI16 && SEW_CODE == 0
#define RESERVED 1
#else
#define RESERVED SEW_CODE
#endif

.option norvc
.option norelax
.section .text
.globl _start
_start:
    la t0, handler
    csrw mtvec, t0
    li t0, 0x600
    csrs mstatus, t0
    li s0, 0                     // Legal gather count
    li s1, 0                     // Expected illegal instruction count
    li a5, 0                     // Expected fault PC, or zero
    vsetvli t0, zero, e8, m8, tu, mu
    li t1, 128
    bne t0, t1, fail
    vid.v v16
    vand.vi v8, v16, 1
    vmseq.vi v0, v8, 0
    vadd.vi v16, v16, 1          // Distinct nonzero source bytes across v16..v23

    li s5, ((INDEX_SEW << 3) | 3) // m8 holds any legal index group
    .irp lm, -3, -2, -1, 0, 1, 2, 3
    li s2, ((SEW_CODE << 3) | (\lm & 7))
    li s3, ((16 << (\lm + 3)) >> (SEW_CODE + 3))
    call shape
    .endr
    li t0, ((7 - RESERVED) * 48) // Four policies * two masks * six scenarios
    bne s0, t0, fail
    li t0, (RESERVED * 8)
    bne s1, t0, fail
    li a0, 0
    ebreak

// Set a distinct destination before every gather. vsetvl with a nonzero
// rs1 register also lets the VL=0 case request exactly zero elements.
.macro gather masked
    vsetvli t0, zero, e8, m8, tu, mu
    vmv.v.i v8, -7
    vsetvl t0, a1, s2
    bne t0, a1, fail
    csrr t0, vtype
    bne t0, s2, fail
    csrw vstart, a2
    .if \masked
    OP v8, v16, v24, v0.t
    .else
    OP v8, v16, v24
    .endif
    csrr t0, vstart
    bnez t0, fail
    addi s0, s0, 1
.endm

shape:
    li t0, 2
    bltu s3, t0, illegal_type   // SEW > LMUL * ELEN
#if EI16
    li t0, 64
    bltu t0, s3, illegal_emul
#endif
policy:
    // Source indices count down from VLMAX-1. In the short case the
    // first active index therefore still reads the last source row.
    vsetvl t0, s3, s5
    vid.v v24
    addi t1, s3, -1
    vrsub.vx v24, v24, t1
    li a2, 0
    mv a1, s3
    jal t5, both
    addi a1, s3, -1
    jal t5, both
    li a1, 0
    jal t5, both
    mv a1, s3
    li a2, 1
    jal t5, both
    addi a1, s3, -1
    srli a2, s3, 1
    jal t5, both

    vsetvl t0, s3, s5
    vadd.vi v24, v24, -1        // Last index wraps to all ones
    vmv.s.x v24, s3             // First index equals VLMAX
    mv a1, s3
    li a2, 0
    jal t5, both
    addi s2, s2, 64
    li t0, 256
    bltu s2, t0, policy
    ret

both:
    gather 0
    gather 1
    jr t5

.macro illegal masked
    la a5, 1f
1:
    .if \masked
    OP v8, v16, v24, v0.t
    .else
    OP v8, v16, v24
    .endif
    bnez a5, fail
.endm

illegal_type:
    vsetvl t0, zero, s2
    bnez t0, fail
    csrr t0, vtype
    bgez t0, fail
    j illegal_pair
#if EI16
illegal_emul:
    vsetvl t0, zero, s2
    bne t0, s3, fail
#endif
illegal_pair:
    illegal 0
    illegal 1
    addi s2, s2, 64
    li t0, 256
    bltu s2, t0, shape
    ret

handler:
    csrr t0, mcause
    li t1, 2
    bne t0, t1, fail
    csrr t0, mepc
    bne t0, a5, fail
    li a5, 0
    addi s1, s1, 1
    addi t0, t0, 4
    csrw mepc, t0
    mret
fail:
    li a0, 1
    ebreak
