/* Common RV32/RV64 boot ROM. All communication buffers are cacheable RAM. */
.section .text
.globl _start
_start:
    li s0, 1
    slli s0, s0, 31
    li s1, 0x18000000              /* test peripheral */
    li s2, 0x10001000              /* remote device */
    li s3, 0x10002000              /* local virtio-net */
    csrr a0, mhartid
    bnez a0, secondary

    /* Acquire the lines in an inclusive L1D before dirtying them. */
    mv t0, s0
    addi t2, s0, 320
warm_lines:
    lw t3, 0(t0)
    addi t0, t0, 64
    bne t0, t2, warm_lines

    mv t0, s0
    li t1, 0x11223300
    addi t2, s0, 320
init_lines:
    sw t1, 0(t0)
    addi t0, t0, 4
    addi t1, t1, 1
    bne t0, t2, init_lines

    li t0, 1
    sw t0, 0(s1)
wait_peer:
    lw t0, 4(s1)
    beqz t0, wait_peer

    addi t0, s0, 256
    lr.w a1, (t0)
    lw a2, 0(s2)                  /* host does DMA before returning this load */
    sc.w a3, a1, (t0)
    beqz a3, fail
    li t0, 0x76543210
    bne a2, t0, fail

    addi t0, s0, 128
    addi t1, t0, 64
    li t2, 0x5a5a5a5a
full_line:
    lw t3, 0(t0)
    bne t3, t2, fail
    addi t0, t0, 4
    bne t0, t1, full_line
    lw t0, 192(s0)
    li t1, 0x11beef30
    bne t0, t1, fail
    lw t0, 196(s0)
    li t1, 0x11223331
    bne t0, t1, fail
    sw t1, 4(s2)                  /* also exercise a host DMA during a posted doorbell */
    li t0, 1
    /* The older posted doorbell needs nested DMA before this AMO can lock. */
    addi t2, s0, 384
    amoadd.w zero, zero, (t2)
    sw t0, 8(s1)

    /* Each queue has descriptor, available, used and packet buffers on
       separate lines. The CPU polls used.idx through the real L1D. */
    li a0, 0
    addi a1, s0, 1024
    jal ra, setup_queue
    li a0, 1
    addi a1, s0, 1536
    jal ra, setup_queue
    li t0, 1
    sw t0, 0x24(s3)                /* DRIVER_FEATURES_SEL = 1 (bits 63:32) */
    sw t0, 0x20(s3)                /* negotiate VIRTIO_F_VERSION_1 (bit 32) */
    li t0, 15
    sw t0, 0x70(s3)
    li t0, 1
    sw t0, 0x50(s3)
wait_tx:
    lhu t0, 1666(s0)
    beqz t0, wait_tx
wait_rx:
    lhu t0, 1154(s0)
    beqz t0, wait_rx
    lw t0, 1160(s0)               /* used.ring[0].len */
    li t1, 32
    bne t0, t1, fail
    addi t0, s0, 1228
    li t1, 0x40
    li t2, 0x54
check_rx:
    lbu t3, 0(t0)
    bne t3, t1, fail
    addi t0, t0, 1
    addi t1, t1, 1
    bne t1, t2, check_rx
    /* Kick a second TX frame, collide dirty lines with MMIO writes during DMA,
       then stop the active TX queue and reset VirtIO-Net mid-DMA. */
    addi a1, s0, 1536
    li t0, 2
    sh t0, 66(a1)
    li t0, 1
    sw t0, 0x50(s3)
    li t1, 0x55aa1234
    sw t1, 512(s0)
    sw t0, 0x50(s3)
    lw t2, 1024(s0)
    sw t0, 0x64(s3)
    sw t0, 0x30(s3)
    sw zero, 0x44(s3)
    sw zero, 0x70(s3)
    lw t0, 0x70(s3)
    bnez t0, fail
wait_peer_done:
    lw t0, 12(s1)
    beqz t0, wait_peer_done
    li t0, 1
    sw t0, 16(s1)
park:
    j park

setup_queue:
    addi t0, a1, 192
    sw t0, 0(a1)
    sw zero, 4(a1)
    li t1, 32
    sw t1, 8(a1)
    xori t1, a0, 1
    slli t1, t1, 1               /* RX is writable */
    sw t1, 12(a1)
    li t1, 0x10000
    sw t1, 64(a1)
    sw zero, 68(a1)
    sw zero, 128(a1)
    sw zero, 136(a1)
    addi t0, t0, 12
    li t1, 0xa0
    li t2, 0xb4
init_packet:
    sb t1, 0(t0)
    addi t0, t0, 1
    addi t1, t1, 1
    bne t1, t2, init_packet
    sw a0, 0x30(s3)
    li t0, 8
    sw t0, 0x38(s3)
    sw a1, 0x80(s3)
    addi t0, a1, 64
    sw t0, 0x90(s3)
    addi t0, a1, 128
    sw t0, 0xa0(s3)
    li t0, 1
    sw t0, 0x44(s3)
    ret

secondary:
    lw t0, 0(s1)
    beqz t0, secondary
    lw t0, 192(s0)
    li t1, 0x11223330
    bne t0, t1, fail
    li t0, 1
    sw t0, 4(s1)
wait_dma:
    addi t2, s0, 448
    amoadd.w zero, zero, (t2)
    lw t0, 8(s1)
    beqz t0, wait_dma
    lw t0, 192(s0)
    li t1, 0x11beef30
    bne t0, t1, fail
    li t0, 1
    sw t0, 12(s1)
    j park

fail:
    sw zero, 16(s1)
    j park
