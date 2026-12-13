"""Core vector integration C/assembly payloads (program through device)."""

CORE_SOURCES = {
    "program": r"""#include <riscv_vector.h>

void _start(void) {
    __asm__ volatile ("li t3, 0x2200; csrs mstatus, t3" : : : "t3", "memory");
    size_t count = __riscv_vsetvl_e32m1(4);
    vint32m1_t a = __riscv_vmv_v_x_i32m1(3, count);
    vint32m1_t b = __riscv_vadd_vx_i32m1(a, 4, count);
    vint32m1_t c = __riscv_vadd_vv_i32m1(a, b, count);
    volatile int32_t *input = (volatile int32_t *)0x80001000UL;
    volatile int32_t *output = (volatile int32_t *)0x80001020UL;
    for (int i = 0; i < 4; ++i) input[i] = i + 10;
    vint32m1_t loaded = __riscv_vle32_v_i32m1((const int32_t *)input, count);
    vint32m1_t sum = __riscv_vadd_vv_i32m1(loaded, c, count);
    __riscv_vse32_v_i32m1((int32_t *)output, sum, count);
    volatile int32_t *segments = (volatile int32_t *)0x80001040UL;
    __asm__ volatile ("vsetivli zero, 2, e32, m1, ta, ma\n"
                      "vlseg2e32.v v8, (%0)\n"
                      "vsseg2e32.v v8, (%1)\n"
                      "vsetivli zero, 4, e32, m1, ta, ma"
                      : : "r"(output), "r"(segments) : "v8", "v9", "memory");
    volatile uint32_t *fp_input = (volatile uint32_t *)0x80001080UL;
    volatile uint32_t *fp_output = (volatile uint32_t *)0x800010a0UL;
    fp_input[0] = 0x3f800000U;
    fp_input[1] = 0x40000000U;
    fp_input[2] = 0xbf800000U;
    fp_input[3] = 0x3f000000U;
    __asm__ volatile ("" : : : "memory");
    vfloat32m1_t f = __riscv_vle32_v_f32m1((const float *)fp_input, 4);
    vfloat32m1_t doubled = __riscv_vfadd_vv_f32m1(f, f, 4);
    __riscv_vse32_v_f32m1((float *)fp_output, doubled, 4);
    volatile uint32_t *fp_scalar_out = (volatile uint32_t *)0x800010c0UL;
    float scalar = *(volatile float *)fp_input;
    vfloat32m1_t shifted = __riscv_vfadd_vf_f32m1(f, scalar, 4);
    __riscv_vse32_v_f32m1((float *)fp_scalar_out, shifted, 4);
    uint32_t extracted;
    __asm__ volatile ("vle32.v v8, (%1)\n"
                      "vfmv.f.s ft0, v8\n"
                      "fmv.x.w %0, ft0"
                      : "=r"(extracted) : "r"(fp_scalar_out)
                      : "v8", "ft0", "memory");
    __asm__ volatile ("csrw fflags, zero" : : : "memory");
    vfloat32m1_t zero = __riscv_vfsub_vv_f32m1(f, f, 4);
    vfloat32m1_t invalid = __riscv_vfdiv_vv_f32m1(zero, zero, 4);
    volatile uint32_t *fp_invalid_out = (volatile uint32_t *)0x800010e0UL;
    __riscv_vse32_v_f32m1((float *)fp_invalid_out, invalid, 4);
    unsigned long accrued_flags;
    __asm__ volatile ("csrr %0, fflags" : "=r"(accrued_flags) : : "memory");
    volatile int64_t *wide_input = (volatile int64_t *)0x80001100UL;
    volatile int64_t *wide_output = (volatile int64_t *)0x80001120UL;
    volatile uint32_t *wide_input_words = (volatile uint32_t *)wide_input;
    volatile uint32_t *wide_output_words = (volatile uint32_t *)wide_output;
    wide_input_words[0] = 0x55667788U;
    wide_input_words[1] = 0x11223344U;
    wide_input_words[2] = 0xfffffffdU;
    wide_input_words[3] = 0xffffffffU;
    vint64m1_t wide = __riscv_vle64_v_i64m1((const int64_t *)wide_input, 2);
    wide = __riscv_vadd_vx_i64m1(wide, 4, 2);
    __riscv_vse64_v_i64m1((int64_t *)wide_output, wide, 2);
    int wide_ok = wide_output_words[0] == 0x5566778cU
        && wide_output_words[1] == 0x11223344U
        && wide_output_words[2] == 1 && wide_output_words[3] == 0;
    volatile uint32_t *fp64_input = (volatile uint32_t *)0x80001160UL;
    volatile uint32_t *fp64_output = (volatile uint32_t *)0x80001180UL;
    fp64_input[0] = 0;
    fp64_input[1] = 0x3ff80000U;
    fp64_input[2] = 0;
    fp64_input[3] = 0xc0040000U;
    vfloat64m1_t doubles = __riscv_vle64_v_f64m1((const double *)fp64_input, 2);
    doubles = __riscv_vfadd_vv_f64m1(doubles, doubles, 2);
    __riscv_vse64_v_f64m1((double *)fp64_output, doubles, 2);
    int wide_fp_ok = fp64_output[0] == 0 && fp64_output[1] == 0x40080000U
        && fp64_output[2] == 0 && fp64_output[3] == 0xc0140000U;
    int uart_ready = (*(volatile uint8_t *)0x10000005UL & 0x20) != 0;
    int memory_ok = uart_ready && wide_ok && wide_fp_ok && output[0] == 20 && output[1] == 21
        && output[2] == 22 && output[3] == 23
        && segments[0] == 20 && segments[1] == 21
        && segments[2] == 22 && segments[3] == 23
        && fp_output[0] == 0x40000000U && fp_output[1] == 0x40800000U
        && fp_output[2] == 0xc0000000U && fp_output[3] == 0x3f800000U
        && fp_scalar_out[0] == 0x40000000U && fp_scalar_out[1] == 0x40400000U
        && fp_scalar_out[2] == 0 && fp_scalar_out[3] == 0x3fc00000U
        && extracted == 0x40000000U && (accrued_flags & 0x10) != 0
        && fp_invalid_out[0] == 0x7fc00000U;
    int element = __riscv_vmv_x_s_i32m1_i32(c);
    __asm__ volatile ("vsetivli zero, 4, e32, m1, ta, ma" : : "r"(element) : "memory");
    unsigned long vl, vlenb, vxrm, status, misa;
    __asm__ volatile ("csrr %0, misa" : "=r"(misa));
    __asm__ volatile ("csrr %0, vl" : "=r"(vl));
    __asm__ volatile ("csrr %0, vlenb" : "=r"(vlenb));
    __asm__ volatile ("csrwi vxrm, 2");
    __asm__ volatile ("csrr %0, vxrm" : "=r"(vxrm));
    __asm__ volatile ("csrr %0, mstatus" : "=r"(status));
    register int result __asm__("a0") = element == 10 && memory_ok && vl == 4
        && vlenb == 16 && vxrm == 2 && ((misa >> 21) & 1) == 1
        && ((status >> 9) & 3) == 3
        && ((status >> 13) & 3) == 3 ? 10 : -1;
    __asm__ volatile ("ebreak" : : "r"(result) : "memory");
    for (;;) {}
}
""",
    "trap": r""".option norvc
.section .text
.global _start
_start:
    la t0, trap_handler
    csrw mtvec, t0
    li s4, 0
    vsetivli zero, 4, e32, m1, tu, mu
    csrr t1, vl
    li t2, 0x200
    csrs mstatus, t2
    csrw vl, zero
    vsetivli t0, 4, e32, m1, tu, mu
    csrr t1, mstatus
    andi t1, t1, 0x600
    li t2, 0x600
    bne t1, t2, fail
    li t0, 3
    bne s4, t0, fail
    li a0, 10
    ebreak
fail:
    li a0, -1
    ebreak
.align 2
trap_handler:
    csrr t0, mcause
    li t1, 2
    bne t0, t1, fail
    csrr t0, mepc
    addi t0, t0, 4
    csrw mepc, t0
    addi s4, s4, 1
    mret
""",
    "restart": r""".option norvc
.section .text
.global _start
_start:
    la t0, trap_handler
    csrw mtvec, t0
    li s4, 0
    li t0, 0x200
    csrs mstatus, t0
    lui ra, 0x0f001
    li t0, 99
    sw t0, 12(ra)
    # The third e32 is a native tail even when the first two share a beat.
    vsetivli zero, 3, e32, m1, tu, mu
    vmv.v.i v8, 5
retry_store:
    vse32.v v8, (ra)
    csrr t0, vstart
    bnez t0, fail
    lw t0, 0(ra)
    li t1, 5
    bne t0, t1, fail
    lw t0, 4(ra)
    bne t0, t1, fail
    lw t0, 8(ra)
    bne t0, t1, fail
    lw t0, 12(ra)
    li t1, 99
    bne t0, t1, fail
    li t0, 1
    bne s4, t0, fail
    li a0, 10
    ebreak
fail:
    li a0, -1
    ebreak
.align 2
trap_handler:
    csrr t0, mcause
    li t1, 7
    bne t0, t1, fail
    csrr t0, mtval
    addi t1, ra, 8
    bne t0, t1, fail
    csrr t0, vstart
    li t1, 2
    bne t0, t1, fail
    csrr t0, mepc
    la t1, retry_store
    bne t0, t1, fail
    addi s4, s4, 1
    mret
""",
    "read-restart": r""".option norvc
.section .text
.global _start
_start:
    la t0, trap_handler
    csrw mtvec, t0
    li s4, 0
    li t0, 0x200
    csrs mstatus, t0
    lui ra, 0x80001
    li t2, 64
    vsetivli zero, 4, e32, m1, tu, mu
    vmv.v.i v8, -1
retry_load:
    vlse32.v v8, (ra), t2
    csrr t0, vstart
    bnez t0, fail
    li t0, 1
    bne s4, t0, fail
    addi t3, ra, 512
    vse32.v v8, (t3)
    lw t0, 0(t3)
    li t1, 11
    bne t0, t1, fail
    lw t0, 4(t3)
    li t1, 22
    bne t0, t1, fail
    lw t0, 8(t3)
    li t1, 33
    bne t0, t1, fail
    lw t0, 12(t3)
    li t1, 44
    bne t0, t1, fail
    li a0, 10
    ebreak
fail:
    li a0, -1
    ebreak
.align 2
trap_handler:
    csrr t0, mcause
    li t1, 5
    bne t0, t1, fail
    csrr t0, mtval
    addi t1, ra, 128
    bne t0, t1, fail
    csrr t0, vstart
    li t1, 2
    bne t0, t1, fail
    csrr t0, mepc
    la t1, retry_load
    bne t0, t1, fail
    addi s4, s4, 1
    mret
.org 0x1000
    .word 11
.org 0x1040
    .word 22
.org 0x1080
    .word 33
.org 0x10c0
    .word 44
""",
    "read-fof": r""".option norvc
.section .text
.global _start
_start:
    la t0, trap_handler
    csrw mtvec, t0
    li s4, 0
    li t0, 0x200
    csrs mstatus, t0
    lui ra, 0x80001
    addi ra, ra, 56
    vsetivli zero, 4, e32, m1, tu, mu
    vmv.v.i v8, -1
retry_load:
    vle32ff.v v8, (ra)
    csrr t0, vl
#ifdef FIRST_FAULT
    li t1, 4
    bne t0, t1, fail
    li t0, 1
    bne s4, t0, fail
#else
    li t1, 2
    bne t0, t1, fail
    bnez s4, fail
#endif
    vsetivli zero, 4, e32, m1, tu, mu
    addi t3, ra, 456
    vse32.v v8, (t3)
    lw t0, 0(t3)
    li t1, 11
    bne t0, t1, fail
    lw t0, 4(t3)
    li t1, 22
    bne t0, t1, fail
#ifdef FIRST_FAULT
    li t1, 33
#else
    li t1, -1
#endif
    lw t0, 8(t3)
    bne t0, t1, fail
#ifdef FIRST_FAULT
    li t1, 44
#endif
    lw t0, 12(t3)
    bne t0, t1, fail
    li a0, 10
    ebreak
fail:
    li a0, -1
    ebreak
.align 2
trap_handler:
#ifdef FIRST_FAULT
    csrr t0, mcause
    li t1, 5
    bne t0, t1, fail
    csrr t0, mtval
    bne t0, ra, fail
    csrr t0, vstart
    bnez t0, fail
    csrr t0, mepc
    la t1, retry_load
    bne t0, t1, fail
    # The failing address stays inaccessible during wide and native retries.
    # Resume with the same four values in an accessible buffer.
    la ra, repaired
    addi s4, s4, 1
    mret
#else
    j fail
#endif
.org 0x1038
    .word 11, 22, 33, 44
#ifdef FIRST_FAULT
.balign 64
repaired:
    .word 11, 22, 33, 44
#endif
""",
    "wide-restart": r""".option norvc
.section .text
.global _start
_start:
    la t0, trap_handler
    csrw mtvec, t0
    li s4, 0
    li t0, 0x200
    csrs mstatus, t0
    lui ra, 0x0f001
    li t0, 99
    sw t0, 16(ra)
    vsetivli zero, 2, e64, m1, tu, mu
    vmv.v.i v8, -1
retry_store:
    vse64.v v8, (ra)
    csrr t0, vstart
    bnez t0, fail
    lw t0, 0(ra)
    li t1, -1
    bne t0, t1, fail
    lw t0, 4(ra)
    bne t0, t1, fail
    lw t0, 8(ra)
    bne t0, t1, fail
    lw t0, 12(ra)
    bne t0, t1, fail
    lw t0, 16(ra)
    li t1, 99
    bne t0, t1, fail
    li t0, 1
    bne s4, t0, fail
    li a0, 10
    ebreak
fail:
    li a0, -1
    ebreak
.align 2
trap_handler:
    csrr t0, mcause
    li t1, 7
    bne t0, t1, fail
    csrr t0, mtval
    addi t1, ra, 12
    bne t0, t1, fail
    csrr t0, vstart
    li t1, 1
    bne t0, t1, fail
    csrr t0, mepc
    la t1, retry_store
    bne t0, t1, fail
    addi s4, s4, 1
    mret
""",
    "probe": r""".option norvc
.section .text
.global _start
_start:
    la t0, trap_handler
    csrw mtvec, t0
    li t0, 0x200
    csrs mstatus, t0
    li s4, 0
    vsetivli zero, 2, e32, m1, tu, mu
    lui a1, 0x10000
    vlseg2e32.v v8, (a1)
#if __riscv_xlen == 32
    vsetivli zero, 2, e64, m1, tu, mu
    vle64.v v8, (a1)
    vse64.v v8, (a1)
    li t0, 3
#else
    li t0, 1
#endif
    bne s4, t0, fail
    li a0, 10
    ebreak
fail:
    li a0, -1
    ebreak
.align 2
trap_handler:
    csrr t0, mcause
    li t1, 5
    li t2, 2
    bne s4, t2, check_cause
    li t1, 7
check_cause:
    bne t0, t1, fail
    csrr t0, mtval
    bne t0, a1, fail
    csrr t0, vstart
    bnez t0, fail
    csrr t0, mepc
    addi t0, t0, 4
    csrw mepc, t0
    addi s4, s4, 1
    mret
""",
    "device": r""".option norvc
.section .text
.global _start
_start:
    la t0, trap_handler
    csrw mtvec, t0
    li t0, 0x200
    csrs mstatus, t0
    li s4, 0
    li a1, 0x10000040
#ifdef NATIVE_DEVICE_BOARD
    li t0, 0x10000080
#if DEVICE_CASE == 0
    li t1, (0x300 | FAULT_INDEX)
#elif DEVICE_CASE == 1
    li t1, (0x100 | FAULT_INDEX)
#elif DEVICE_CASE == 2
    li t1, 0x301
#elif DEVICE_CASE == 4
    li t1, 0x320
#else
    li t1, 0
#endif
    sw t1, 0(t0)
#endif
    vsetivli zero, 4, e32, m1, tu, mu
    vmv.v.i v8, -1
#if DEVICE_CASE == 0
retry_load:
    vle32.v v8, (a1)
retry_store:
    vse32.v v8, (a1)
    li t0, 2
    bne s4, t0, fail
    li s3, 4
#elif DEVICE_CASE == 1
retry_load:
    vle32ff.v v8, (a1)
#if FAULT_INDEX == 0
    li t0, 1
    bne s4, t0, fail
    li s3, 4
#else
    bnez s4, fail
    li s3, FAULT_INDEX
#endif
    csrr t0, vl
    bne t0, s3, fail
#elif DEVICE_CASE == 2
    vsetivli zero, 4, e8, m1, tu, mu
    li t0, 5
    vmv.s.x v0, t0
    vsetivli zero, 4, e32, m1, tu, mu
    li t0, 1
    csrw vstart, t0
    vle32.v v8, (a1), v0.t
    li t0, 1
    csrw vstart, t0
    vse32.v v8, (a1), v0.t
    bnez s4, fail
    li s3, 4
#elif DEVICE_CASE == 4
    vmv.v.i v16, 0
retry_load:
    vloxei32.v v8, (a1), v16
retry_store:
    vsoxei32.v v8, (a1), v16
    li t0, 2
    bne s4, t0, fail
    li s3, 4
#else
retry_load:
    vlseg2e32.v v8, (a1)
retry_store:
    vsseg2e32.v v8, (a1)
    li t0, 2
    bne s4, t0, fail
    vmv.v.i v0, 0
    vlseg2e32.v v8, (a1), v0.t
    vsseg2e32.v v8, (a1), v0.t
#endif
    csrr t0, vstart
    bnez t0, fail
#if DEVICE_CASE != 3
    li t3, 0x80002000
    vse32.v v8, (t3)
    li t2, 0
check_values:
    lw t0, 0(t3)
#if DEVICE_CASE == 2
    li t1, -1
    li t4, 2
    bne t2, t4, compare_value
#endif
    li t1, 0x41410000
#if DEVICE_CASE == 4
    slli t4, t2, 8
    add t1, t1, t4
#else
    add t1, t1, t2
#endif
compare_value:
    bne t0, t1, fail
    addi t3, t3, 4
    addi t2, t2, 1
    bltu t2, s3, check_values
#endif
#ifdef NATIVE_DEVICE_BOARD
    li t0, 0x10000084
    lw t1, 0(t0)
#if DEVICE_CASE == 0
    li t2, 0x000f000f
#elif DEVICE_CASE == 1
    li t2, 0x00000003
#elif DEVICE_CASE == 2
    li t2, 0x00040004
#elif DEVICE_CASE == 4
    li t2, 0x00010001
#else
    li t2, 0
#endif
    bne t1, t2, fail
    lw t1, 4(t0)
#if DEVICE_CASE == 0
    li t2, 0x02010201
#elif DEVICE_CASE == 1
    li t2, 0x00000100
#elif DEVICE_CASE == 4
    li t2, 0x05040504
#else
    li t2, 0
#endif
    bne t1, t2, fail
    lw t1, 8(t0)
#if DEVICE_CASE == 0
    li t2, 0x41410002
#elif DEVICE_CASE == 4
    li t2, 0x41410300
#else
    li t2, 0
#endif
    bne t1, t2, fail
    lw t1, 12(t0)
#if DEVICE_CASE == 0 || DEVICE_CASE == 4
    li t2, 0x00040004
#elif DEVICE_CASE == 1
    li t2, 0x00000002
#elif DEVICE_CASE == 2
    li t2, 0x00010001
#else
    li t2, 0
#endif
    bne t1, t2, fail
    lw t1, 16(t0)
#if DEVICE_CASE == 0 || DEVICE_CASE == 4
    li t2, 0x00050005
#elif DEVICE_CASE == 1
    li t2, 0x00000003
#elif DEVICE_CASE == 2
    li t2, 0x00010001
#else
    li t2, 0
#endif
    bne t1, t2, fail
#ifdef NATIVE_DEVICE_NEGATIVE
    j fail
#endif
    la t3, board_pass
    j board_print
#else
    li a0, 10
    ebreak
#endif
fail:
#ifdef NATIVE_DEVICE_BOARD
    la t3, board_fail
    j board_print
#else
    li a0, -1
    ebreak
#endif
.align 2
trap_handler:
#if DEVICE_CASE == 2
    j fail
#else
    csrr t0, mcause
    li t1, 5
#if DEVICE_CASE == 0 || DEVICE_CASE == 3 || DEVICE_CASE == 4
    beqz s4, check_cause
    li t1, 7
check_cause:
#endif
    bne t0, t1, fail
    csrr t0, mtval
#if DEVICE_CASE == 3 || DEVICE_CASE == 4
    mv t1, a1
#else
    li t1, FAULT_INDEX
    slli t1, t1, 2
    add t1, a1, t1
#endif
    bne t0, t1, fail
    csrr t0, vstart
#if DEVICE_CASE == 3
    bnez t0, fail
#else
    li t1, FAULT_INDEX
    bne t0, t1, fail
#endif
    csrr t0, mepc
    la t1, retry_load
#if DEVICE_CASE == 0 || DEVICE_CASE == 3 || DEVICE_CASE == 4
    beqz s4, check_pc
    la t1, retry_store
check_pc:
#endif
    bne t0, t1, fail
#if DEVICE_CASE == 3
    addi t0, t0, 4
    csrw mepc, t0
#endif
    addi s4, s4, 1
    mret
#endif
#ifdef NATIVE_DEVICE_BOARD
board_print:
    li t0, 0x10000000
board_print_next:
    lbu t1, 0(t3)
    beqz t1, board_halt
board_print_wait:
    lbu t2, 5(t0)
    andi t2, t2, 0x20
    beqz t2, board_print_wait
    sb t1, 0(t0)
    addi t3, t3, 1
    j board_print_next
board_halt:
    j board_halt
board_pass:
    .asciz "NATIVE PAYLOAD PASS\r\n"
board_fail:
    .asciz "NATIVE PAYLOAD FAIL\r\n"
#endif
""",
}
