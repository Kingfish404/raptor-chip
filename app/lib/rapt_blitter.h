#ifndef RAPT_BLITTER_H
#define RAPT_BLITTER_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define RAPT_BLT_BASE UINT32_C(0x1000b000)
#define RAPT_BLT_ID_VALUE UINT32_C(0x52424c54)
#define RAPT_BLT_VERSION_VALUE UINT32_C(0x00010000)
#define RAPT_BLT_CAPS_VALUE(xlen) (((uint32_t)(xlen) << 24) | UINT32_C(0x03401e))

enum rapt_blt_register {
    RAPT_BLT_ID = 0x00,
    RAPT_BLT_VERSION = 0x04,
    RAPT_BLT_CAPS = 0x08,
    RAPT_BLT_CTRL = 0x0c,
    RAPT_BLT_STATUS = 0x10,
    RAPT_BLT_IRQ_STATUS = 0x14,
    RAPT_BLT_RING_BASE_LO = 0x18,
    RAPT_BLT_RING_BASE_HI = 0x1c,
    RAPT_BLT_RING_SIZE = 0x20,
    RAPT_BLT_RING_HEAD = 0x24,
    RAPT_BLT_RING_TAIL = 0x28,
    RAPT_BLT_COMPLETED_SEQ = 0x2c,
    RAPT_BLT_LAST_DIRTY_TILES = 0x30,
    RAPT_BLT_PERF_CYCLES_LO = 0x38,
    RAPT_BLT_PERF_CYCLES_HI = 0x3c,
    RAPT_BLT_PERF_BYTES_LO = 0x40,
    RAPT_BLT_PERF_BYTES_HI = 0x44
};

enum {
    RAPT_BLT_ENABLE = 1,
    RAPT_BLT_IRQ_EN = 2,
    RAPT_BLT_SOFT_RESET = 4,
    RAPT_BLT_BUSY = 1,
    RAPT_BLT_ERR = 2,
    RAPT_BLT_CMD_DONE = 1,
    RAPT_BLT_RING_EMPTY = 2,
    RAPT_BLT_IRQ_ERR = 4
};

enum rapt_blt_error {
    RAPT_BLT_BAD_RING = 1,
    RAPT_BLT_BAD_OP,
    RAPT_BLT_BAD_SIZE,
    RAPT_BLT_BAD_FORMAT,
    RAPT_BLT_BAD_ADDRESS,
    RAPT_BLT_READ_ERROR,
    RAPT_BLT_WRITE_ERROR
};

enum rapt_blt_opcode {
    RAPT_BLT_NOP,
    RAPT_BLT_FILL_RECT,
    RAPT_BLT_BLIT_COPY,
    RAPT_BLT_BLEND_OVER,
    RAPT_BLT_TILE_DIFF
};

enum rapt_blt_flags {
    RAPT_BLT_IRQ_ON_DONE = 0x10,
    RAPT_BLT_TILE_64 = 0x20,
    RAPT_BLT_DIFF_UPDATE_HASH = 0x40,
    RAPT_BLT_SRC_PREMUL = 0x80
};

enum rapt_blt_format {
    RAPT_BLT_ARGB8888,
    RAPT_BLT_ABGR8888,
    RAPT_BLT_BGRA8888,
    RAPT_BLT_RGBA8888,
    RAPT_BLT_YUYV422
};

/* Native scalar values in the API. Submission serializes the wire image little endian. */
struct rapt_blt_desc {
#ifdef __cplusplus
    alignas(64) uint64_t command;
#else
    _Alignas(64) uint64_t command;
#endif
    uint64_t dst_addr;
    uint64_t src_addr;
    uint64_t aux_addr;
    uint32_t dst_stride;
    uint32_t src_stride;
    uint32_t fill_color;
    uint32_t reserved0;
    uint32_t cookie;
    uint32_t reserved1;
    uint64_t reserved2;
};

struct rapt_blt_surface {
    uint64_t addr;
    uint32_t stride;
    uint8_t format;
};

struct rapt_blt_ring {
    volatile uint32_t *regs;
    struct rapt_blt_desc *slots;
    uint32_t size;
    uint32_t tail;
    uint64_t address_limit;
};

enum rapt_blt_result {
    RAPT_BLT_OK = 0,
    RAPT_BLT_INVALID = -1,
    RAPT_BLT_AGAIN = -2,
    RAPT_BLT_FAULT = -3,
    RAPT_BLT_NO_DEVICE = -4
};

/* Single producer, coherent or uncached ring. Init drains and resets the device.
 * Sync payload memory for DMA before submitting. Each successful submission
 * advances ring->tail, which can be saved as the completion ticket for poll. */
int rapt_blt_init(struct rapt_blt_ring *ring, volatile void *mmio, struct rapt_blt_desc *slots,
                  uint64_t phys, uint32_t size, bool irq);
int rapt_blt_submit(struct rapt_blt_ring *ring, const struct rapt_blt_desc *desc);
int rapt_blt_poll(const struct rapt_blt_ring *ring, uint32_t ticket);
int rapt_blt_fill_rect(struct rapt_blt_ring *ring, struct rapt_blt_surface dst,
                       uint16_t w, uint16_t h, uint32_t color, unsigned flags, uint32_t cookie);
int rapt_blt_copy(struct rapt_blt_ring *ring, struct rapt_blt_surface dst,
                  struct rapt_blt_surface src, uint16_t w, uint16_t h, unsigned flags,
                  uint32_t cookie);
int rapt_blt_blend_over(struct rapt_blt_ring *ring, struct rapt_blt_surface dst,
                        struct rapt_blt_surface src, uint16_t w, uint16_t h, uint8_t alpha,
                        unsigned flags, uint32_t cookie);
int rapt_blt_tile_diff(struct rapt_blt_ring *ring, struct rapt_blt_surface fb,
                       uint16_t w, uint16_t h, uint64_t crc_addr, uint64_t bitmap_addr,
                       unsigned flags, uint32_t cookie);

/* Bit-exact CPU reference. Pixel functions use canonical ARGB8888. The reference
 * accepts host mappings of the descriptor's three addresses. For TILE_DIFF src
 * points to the CRC table and may be written. Unused mappings can be NULL. */
uint32_t rapt_blt_yuyv422(uint32_t pair, bool second);
uint32_t rapt_blt_blend_pixel(uint32_t src, uint32_t dst, uint8_t alpha, bool premul);
uint32_t rapt_blt_crc32(const void *data, size_t length);
int rapt_blt_reference(const struct rapt_blt_desc *desc, void *dst, void *src, void *aux,
                       uint32_t *dirty_count);

#ifdef __cplusplus
}
#endif
#endif
