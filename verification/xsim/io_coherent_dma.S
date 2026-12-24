/* Common RV32/RV64 boot ROM. All communication buffers are cacheable RAM. */
#include "raptor_platform.h"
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
    lw t0, 20(s1)
    beqz t0, success

    /* Four masters. Keep the sector and first half of the fill dirty.
       The other four destination lines must be cold for the RFO check. */
    li s4, RAPTOR_BLITTER_BASE
    li s5, RAPTOR_VIRTIO_BLK_LOCAL_BASE
    lw t0, 0(s4)
    li t1, 0x52424c54
    bne t0, t1, fail
    lw t0, 8(s5)
    li t1, 2
    bne t0, t1, fail
    lw t0, 0x100(s5)
    bne t0, t1, fail
    li s6, 4096
    add s6, s6, s0
    mv t0, s6
    addi t1, s6, 1344
clear_local:
    sw zero, 0(t0)
    addi t0, t0, 4
    bne t0, t1, clear_local
    li t0, 0x1e00                 /* sector 1 of the two-sector backing store */
    add t0, t0, s0
    li t1, 128
seed_sector:
    sw t1, 0(t0)
    addi t0, t0, 4
    addi t1, t1, -1
    bnez t1, seed_sector

    /* One 128 x 1 fill with a completion interrupt. */
    li t0, 0x00800011
    sw t0, 0(s6)
    li t0, 1
    sw t0, 4(s6)
    addi t1, s6, 1088
    sw t1, 8(s6)
    li s7, 0x23456789
    sw s7, 40(s6)
    sw s6, 0x18(s4)
    sw t0, 0x20(s4)
    li t1, 3
    sw t1, 0x0c(s4)

    /* Block descriptor 0 holds the IN header. Descriptor 1 includes the status. */
    addi t1, s6, 256
    sw t1, 64(s6)
    li t1, 16
    sw t1, 72(s6)
    li t1, 0x10001
    sw t1, 76(s6)
    addi t1, s6, 512
    sw t1, 80(s6)
    li t1, 513
    sw t1, 88(s6)
    li t1, 2
    sw t1, 92(s6)
    sw t0, 264(s6)                /* sector */
    sb t0, 1024(s6)               /* status must be overwritten with OK */
    sh t0, 130(s6)                /* avail.idx */
    sw t0, 0x24(s5)
    sw t0, 0x20(s5)               /* VERSION_1 */
    sw t1, 0x38(s5)
    addi t1, s6, 64
    sw t1, 0x80(s5)
    addi t1, s6, 128
    sw t1, 0x90(s5)
    addi t1, s6, 192
    sw t1, 0xa0(s5)
    sw t0, 0x44(s5)
    li t1, 15
    sw t1, 0x70(s5)
    fence iorw, iorw
    sw zero, 0x50(s5)
    sw t0, 0x28(s4)
wait_local:
    lw t1, 0x60(s5)
    beqz t1, wait_local
    bne t1, t0, fail
    lw t1, 0x14(s4)
    beqz t1, wait_local
    li t2, 3
    bne t1, t2, fail
    sw t0, 0x64(s5)
    sw t1, 0x14(s4)
    lbu t1, 1024(s6)
    bnez t1, fail
    lhu t1, 194(s6)               /* used.idx */
    bne t1, t0, fail
    lw t1, 200(s6)                /* used.len */
    li t2, 513
    bne t1, t2, fail
    li t1, 128
check_local:
    lw t2, 512(s6)
    bne t2, t1, fail
    lw t2, 1088(s6)
    bne t2, s7, fail
    addi s6, s6, 4
    addi t1, t1, -1
    bnez t1, check_local
success:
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
