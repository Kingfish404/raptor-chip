    .globl _start                /* RV64 reset: hart 0 loads payloads; optional SMP release. */
_start: csrr a0, mhartid
#if EBBR_SMP
    bnez a0, smp_wait           /* Secondary harts wait for hart 0 to publish SMP0. */
#else
    bnez a0, park               /* Single-hart static trees park secondary harts. */
#endif
    li s0, 0x82200000           /* EBBR, three u32 sizes, u64 source, u64 smp_release */
    li s1, 0x10000000           /* Native 16550 resets to 115200 8N1. */
    li s2, 0x52424245
    lla s6, flash               /* Each unsuccessful candidate falls back to the next. */
    lw t0, 0(s0)
    beq t0, s2, descriptor
    li t0, 0x82000000           /* A previous stage may already supply the SBI registers. */
    bne a1, t0, flash
    bnez a2, boot
flash: lla s6, uart
#if EBBR_FLASH_HEADER
    li s0, EBBR_FLASH_HEADER
    lw t0, 0(s0)
    bne t0, s2, uart
    ld s3, 16(s0)
    bnez s3, slots              /* Packed flash payload starts at source. */
#endif
uart: li t0, 0x0a0d52424245     /* "EBBR\r\n", least significant byte first */
1:  lbu t2, 5(s1)
    andi t2, t2, 32             /* THR empty */
    beqz t2, 1b
    sb t0, 0(s1)
    srli t0, t0, 8
    bnez t0, 1b
    li s3, 0                    /* UART stream, even if header contains a source */
    li s0, 0x82200020           /* Scratch beyond the published DDR header */
    mv t0, s0
    addi t1, s0, 32
    call copy
    lw t0, 0(s0)
    bne t0, s2, uart
    j slots
descriptor: ld s3, 16(s0)
    sw zero, 0(s0)              /* Consume the DDR marker before the OS reuses DDR. */
    beqz s3, boot               /* Matching DDR header commits preloaded slots. */
slots: lla s4, addresses
    lla s5, addresses + 12
3:  lwu t0, 0(s4)
    lwu t1, 4(s0)               /* Length in bytes, including any odd tail */
    beqz t1, failed
    add t1, t1, t0
    lwu t2, 4(s4)               /* Next slot is the exclusive upper bound. */
    bgtu t1, t2, failed
    call copy
    addi s4, s4, 4
    addi s0, s0, 4
    bne s4, s5, 3b
boot: fence iorw, iorw
    li a1, 0x82000000
    lwu t1, 0(a1)
    li t2, 0xedfe0dd0           /* Flattened device tree magic on a little-endian hart */
    bne t1, t2, failed
    li t0, 0x80000000
    lhu t1, 0(t0)
    beqz t1, failed
#if EBBR_SMP
    li t2, 0x82200018           /* Publish SMP release marker for secondary harts. */
    li t1, 0x534d5030           /* "SMP0" */
    fence rw, w
    sw t1, 0(t2)
    fence w, rw
#endif
    lla a2, fw_dynamic_info
    fence.i
    jr t0
copy: beqz s3, 5f
    lbu t2, 0(s3)
    addi s3, s3, 1
    j 6f
5:  lbu t2, 5(s1)
    andi t2, t2, 1
    beqz t2, 5b
    lbu t2, 0(s1)
6:  sb t2, 0(t0)
    addi t0, t0, 1
    bne t0, t1, copy
    ret
failed: jr s6
#if EBBR_SMP
smp_wait: li t2, 0x82200018
    li t1, 0x534d5030
7:  fence r, r
    lwu t0, 0(t2)
    bne t0, t1, 7b
    li a1, 0x82000000
    lla a2, fw_dynamic_info
    li t0, 0x80000000
    fence.i
    jr t0
#else
park: wfi
    j park
#endif
    .balign 4
addresses: .word 0x80000000, 0x80200000, 0x82000000, 0x82200000
    .section .dynamic_info,"a"
fw_dynamic_info: .dword 0x4942534f, 2, 0x80200000, 1, 0, 0
