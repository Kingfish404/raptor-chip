#include "rapt_blitter.h"
#include <stdatomic.h>

_Static_assert(sizeof(struct rapt_blt_desc) == 64, "descriptor size");
_Static_assert(_Alignof(struct rapt_blt_desc) == 64, "descriptor alignment");
_Static_assert(offsetof(struct rapt_blt_desc, cookie) == 48, "cookie offset");

static uint32_t le32(uint32_t x)
{
#if defined(__BYTE_ORDER__) && __BYTE_ORDER__ == __ORDER_BIG_ENDIAN__
    return __builtin_bswap32(x);
#else
    return x;
#endif
}

static uint64_t le64(uint64_t x)
{
#if defined(__BYTE_ORDER__) && __BYTE_ORDER__ == __ORDER_BIG_ENDIAN__
    return __builtin_bswap64(x);
#else
    return x;
#endif
}

static void io_fence(void)
{
#ifdef __riscv
    __asm__ volatile("fence iorw, iorw" ::: "memory");
#else
    atomic_thread_fence(memory_order_seq_cst);
#endif
}

static uint32_t read_reg(const struct rapt_blt_ring *ring, unsigned offset)
{
    return le32(ring->regs[offset / 4]);
}

static void write_reg(struct rapt_blt_ring *ring, unsigned offset, uint32_t value)
{
    ring->regs[offset / 4] = le32(value);
}

static bool fits(uint64_t base, uint64_t length, uint64_t limit)
{
    return !(base & 3) && base <= limit && length - 1 <= limit - base;
}

static bool surface_ok(uint64_t base, uint32_t pitch, uint32_t bytes, uint32_t h, uint64_t limit)
{
    if (h > 1 && ((pitch & 3) || pitch < bytes))
        return false;
    return fits(base, (uint64_t)(h - 1) * pitch + bytes, limit);
}

static bool valid_desc(const struct rapt_blt_desc *d, uint64_t limit)
{
    unsigned op = d->command & 15;
    unsigned sf = (d->command >> 8) & 15;
    unsigned df = (d->command >> 12) & 15;
    uint32_t w = (uint16_t)(d->command >> 16);
    uint32_t h = (uint16_t)(d->command >> 32);
    if (op == RAPT_BLT_NOP)
        return true;
    if (!w || !h || op > RAPT_BLT_TILE_DIFF || df > RAPT_BLT_RGBA8888 ||
        !surface_ok(d->dst_addr, d->dst_stride, w * 4, h, limit))
        return false;
    if (op == RAPT_BLT_FILL_RECT)
        return true;
    if (op == RAPT_BLT_TILE_DIFF) {
        uint32_t side = d->command & RAPT_BLT_TILE_64 ? 64 : 32;
        uint32_t n = ((w + side - 1) / side) * ((h + side - 1) / side);
        return fits(d->src_addr, n * 4, limit) && fits(d->aux_addr, ((n + 31) / 32) * 4, limit);
    }
    uint32_t bytes = sf == RAPT_BLT_YUYV422 ? ((w + 1) / 2) * 4 : w * 4;
    return sf <= RAPT_BLT_YUYV422 && surface_ok(d->src_addr, d->src_stride, bytes, h, limit);
}

int rapt_blt_init(struct rapt_blt_ring *ring, volatile void *mmio, struct rapt_blt_desc *slots,
                  uint64_t phys, uint32_t size, bool irq)
{
    if (!ring || !mmio || !slots || ((uintptr_t)mmio & 3) || ((uintptr_t)slots & 63) ||
        (phys & 63) || !size || size > 256 || (size & (size - 1)))
        return RAPT_BLT_INVALID;
    struct rapt_blt_ring r = {.regs = mmio, .slots = slots, .size = size};
    uint32_t caps = read_reg(&r, RAPT_BLT_CAPS);
    if (read_reg(&r, RAPT_BLT_ID) != RAPT_BLT_ID_VALUE ||
        read_reg(&r, RAPT_BLT_VERSION) != RAPT_BLT_VERSION_VALUE ||
        (caps != RAPT_BLT_CAPS_VALUE(32) && caps != RAPT_BLT_CAPS_VALUE(64)))
        return RAPT_BLT_NO_DEVICE;
    r.address_limit = caps >> 24 == 32 ? UINT32_MAX : UINT64_MAX;
    if (!fits(phys, size * 64, r.address_limit))
        return RAPT_BLT_INVALID;

    write_reg(&r, RAPT_BLT_CTRL, RAPT_BLT_SOFT_RESET);
    io_fence();
    write_reg(&r, RAPT_BLT_RING_BASE_LO, (uint32_t)phys);
    write_reg(&r, RAPT_BLT_RING_BASE_HI, (uint32_t)(phys >> 32));
    write_reg(&r, RAPT_BLT_RING_SIZE, size);
    io_fence();
    write_reg(&r, RAPT_BLT_CTRL, RAPT_BLT_ENABLE | (irq ? RAPT_BLT_IRQ_EN : 0));
    *ring = r;
    return RAPT_BLT_OK;
}

int rapt_blt_submit(struct rapt_blt_ring *ring, const struct rapt_blt_desc *d)
{
    if (!ring || !ring->regs || !ring->slots || !d || !valid_desc(d, ring->address_limit))
        return RAPT_BLT_INVALID;
    if (read_reg(ring, RAPT_BLT_STATUS) & RAPT_BLT_ERR)
        return RAPT_BLT_FAULT;
    if (ring->tail - read_reg(ring, RAPT_BLT_RING_HEAD) >= ring->size)
        return RAPT_BLT_AGAIN;
    io_fence();
    struct rapt_blt_desc *slot = &ring->slots[ring->tail & (ring->size - 1)];
    *slot = (struct rapt_blt_desc){
        .command = le64(d->command), .dst_addr = le64(d->dst_addr),
        .src_addr = le64(d->src_addr), .aux_addr = le64(d->aux_addr),
        .dst_stride = le32(d->dst_stride), .src_stride = le32(d->src_stride),
        .fill_color = le32(d->fill_color), .cookie = le32(d->cookie)
    };
    io_fence();
    write_reg(ring, RAPT_BLT_RING_TAIL, ++ring->tail);
    return RAPT_BLT_OK;
}

int rapt_blt_poll(const struct rapt_blt_ring *ring, uint32_t ticket)
{
    if (!ring || !ring->regs)
        return RAPT_BLT_INVALID;
    if (read_reg(ring, RAPT_BLT_STATUS) & RAPT_BLT_ERR)
        return RAPT_BLT_FAULT;
    if (read_reg(ring, RAPT_BLT_RING_HEAD) - ticket > INT32_MAX)
        return RAPT_BLT_AGAIN;
    io_fence();
    return RAPT_BLT_OK;
}

static int enqueue(struct rapt_blt_ring *ring, unsigned op, struct rapt_blt_surface dst,
                   struct rapt_blt_surface src, uint64_t aux, uint16_t w, uint16_t h,
                   uint8_t alpha, uint32_t color, unsigned flags, uint32_t cookie)
{
    if ((flags & ~0xf0u) || src.format > RAPT_BLT_YUYV422 || dst.format > RAPT_BLT_RGBA8888)
        return RAPT_BLT_INVALID;
    struct rapt_blt_desc d = {
        .command = op | flags | ((uint64_t)src.format << 8) | ((uint64_t)dst.format << 12) |
                   ((uint64_t)w << 16) | ((uint64_t)h << 32) | ((uint64_t)alpha << 48),
        .dst_addr = dst.addr,
        .src_addr = src.addr,
        .aux_addr = aux,
        .dst_stride = dst.stride,
        .src_stride = src.stride,
        .fill_color = color,
        .cookie = cookie
    };
    return rapt_blt_submit(ring, &d);
}

int rapt_blt_fill_rect(struct rapt_blt_ring *ring, struct rapt_blt_surface dst,
                       uint16_t w, uint16_t h, uint32_t color, unsigned flags, uint32_t cookie)
{
    struct rapt_blt_surface unused = {0};
    return enqueue(ring, RAPT_BLT_FILL_RECT, dst, unused, 0, w, h, 255, color, flags, cookie);
}

int rapt_blt_copy(struct rapt_blt_ring *ring, struct rapt_blt_surface dst,
                  struct rapt_blt_surface src, uint16_t w, uint16_t h, unsigned flags,
                  uint32_t cookie)
{
    return enqueue(ring, RAPT_BLT_BLIT_COPY, dst, src, 0, w, h, 255, 0, flags, cookie);
}

int rapt_blt_blend_over(struct rapt_blt_ring *ring, struct rapt_blt_surface dst,
                        struct rapt_blt_surface src, uint16_t w, uint16_t h, uint8_t alpha,
                        unsigned flags, uint32_t cookie)
{
    return enqueue(ring, RAPT_BLT_BLEND_OVER, dst, src, 0, w, h, alpha, 0, flags, cookie);
}

int rapt_blt_tile_diff(struct rapt_blt_ring *ring, struct rapt_blt_surface fb,
                       uint16_t w, uint16_t h, uint64_t crc_addr, uint64_t bitmap_addr,
                       unsigned flags, uint32_t cookie)
{
    struct rapt_blt_surface hashes = {.addr = crc_addr};
    return enqueue(ring, RAPT_BLT_TILE_DIFF, fb, hashes, bitmap_addr, w, h, 255, 0, flags, cookie);
}

/* Explicit byte access also handles unaligned host mappings and avoids aliasing casts. */
static uint32_t load32(const uint8_t *p)
{
    return p[0] | ((uint32_t)p[1] << 8) | ((uint32_t)p[2] << 16) | ((uint32_t)p[3] << 24);
}

static void store32(uint8_t *p, uint32_t x)
{
    for (unsigned i = 0; i < 4; ++i)
        p[i] = (uint8_t)(x >> (8 * i));
}

static uint32_t clip(int x)
{
    return x < 0 ? 0u : x > 255 ? 255u : (uint32_t)x;
}

uint32_t rapt_blt_yuyv422(uint32_t pair, bool second)
{
    int y = (uint8_t)(pair >> (second ? 16 : 0));
    int u = (uint8_t)(pair >> 8) - 128;
    int v = (uint8_t)(pair >> 24) - 128;
    int c = 298 * (y - 16) + 128;
    uint32_t r = clip((c + 409 * v) / 256);
    uint32_t g = clip((c - 100 * u - 208 * v) / 256);
    uint32_t b = clip((c + 516 * u) / 256);
    return UINT32_C(0xff000000) | (r << 16) | (g << 8) | b;
}

static unsigned div255(unsigned v)
{
    return (v + 1 + (v >> 8)) >> 8;
}

uint32_t rapt_blt_blend_pixel(uint32_t src, uint32_t dst, uint8_t alpha, bool premul)
{
    unsigned a = div255((src >> 24) * alpha);
    unsigned m = premul ? alpha : a;
    uint32_t result = (a + div255((dst >> 24) * (255 - a))) << 24;
    for (unsigned shift = 0; shift < 24; shift += 8) {
        unsigned s = (uint8_t)(src >> shift);
        unsigned d = (uint8_t)(dst >> shift);
        result |= clip((int)div255(s * m + d * (255 - a))) << shift;
    }
    return result;
}

static uint32_t swap_rb(uint32_t p)
{
    return (p & UINT32_C(0xff00ff00)) | ((p & 255) << 16) | ((p >> 16) & 255);
}

static uint32_t unpack_pixel(uint32_t p, unsigned fmt)
{
    if (fmt == RAPT_BLT_RGBA8888 || fmt == RAPT_BLT_BGRA8888)
        p = (p >> 8) | (p << 24);
    return fmt == RAPT_BLT_ABGR8888 || fmt == RAPT_BLT_BGRA8888 ? swap_rb(p) : p;
}

static uint32_t pack_pixel(uint32_t p, unsigned fmt)
{
    if (fmt == RAPT_BLT_ABGR8888 || fmt == RAPT_BLT_BGRA8888)
        p = swap_rb(p);
    return fmt == RAPT_BLT_RGBA8888 || fmt == RAPT_BLT_BGRA8888 ? (p << 8) | (p >> 24) : p;
}

static uint32_t crc_step(uint32_t crc, const uint8_t *p, size_t length)
{
    while (length--) {
        crc ^= *p++;
        for (int b = 0; b < 8; ++b)
            crc = (crc >> 1) ^ ((crc & 1) ? UINT32_C(0xedb88320) : 0);
    }
    return crc;
}

uint32_t rapt_blt_crc32(const void *data, size_t length)
{
    return ~crc_step(UINT32_MAX, data, length);
}

static uint32_t diff_tiles(const struct rapt_blt_desc *d, const uint8_t *fb, uint8_t *hashes,
                           uint8_t *bits, unsigned w, unsigned h)
{
    unsigned side = d->command & RAPT_BLT_TILE_64 ? 64 : 32;
    uint32_t dirty = 0, index = 0, word = 0;
    for (unsigned y = 0; y < h; y += side) {
        for (unsigned x = 0; x < w; x += side, ++index) {
            size_t bytes = (w - x < side ? w - x : side) * 4;
            uint32_t crc = UINT32_MAX;
            for (unsigned j = y; j < y + side && j < h; ++j)
                crc = crc_step(crc, fb + (size_t)j * d->dst_stride + x * 4, bytes);
            crc = ~crc;
            if (crc != load32(hashes + index * 4)) {
                word |= UINT32_C(1) << (index % 32);
                ++dirty;
                if (d->command & RAPT_BLT_DIFF_UPDATE_HASH)
                    store32(hashes + index * 4, crc);
            }
            if (index % 32 == 31 || (x + side >= w && y + side >= h)) {
                store32(bits + (index / 32) * 4, word);
                word = 0;
            }
        }
    }
    return dirty;
}

int rapt_blt_reference(const struct rapt_blt_desc *d, void *dst, void *src, void *aux,
                       uint32_t *dirty_count)
{
    if (!d || !valid_desc(d, UINT64_MAX))
        return RAPT_BLT_INVALID;
    unsigned op = d->command & 15;
    if (op == RAPT_BLT_NOP)
        return RAPT_BLT_OK;
    if (!dst || (op != RAPT_BLT_FILL_RECT && !src))
        return RAPT_BLT_INVALID;
    unsigned w = (uint16_t)(d->command >> 16);
    unsigned h = (uint16_t)(d->command >> 32);
    if (op == RAPT_BLT_TILE_DIFF) {
        if (!aux)
            return RAPT_BLT_INVALID;
        uint32_t n = diff_tiles(d, dst, src, aux, w, h);
        if (dirty_count)
            *dirty_count = n;
        return RAPT_BLT_OK;
    }

    unsigned sf = (d->command >> 8) & 15;
    unsigned df = (d->command >> 12) & 15;
    bool yuv = sf == RAPT_BLT_YUYV422;
    bool deferred = false;
    for (unsigned pass = 0; pass == 0 || (pass == 1 && deferred); ++pass) {
        for (unsigned j = 0; j < h; ++j) {
            unsigned y = pass ? h - 1 - j : j;
            size_t dy = (size_t)y * d->dst_stride;
            size_t sy = (size_t)y * d->src_stride;
            unsigned forward = w;
            if (op != RAPT_BLT_FILL_RECT) {
                uint64_t to = d->dst_addr + dy;
                uint64_t from = d->src_addr + sy;
                if (to > from)
                    forward = 0;
                else if (yuv && (from - to) / 2 < w)
                    forward = (unsigned)((from - to) / 2);
            }
            deferred |= forward < w;
            unsigned count = pass ? w - forward : forward;
            for (unsigned i = 0; i < count; ++i) {
                unsigned x = pass ? w - 1 - i : i;
                uint8_t *out = (uint8_t *)dst + dy + x * 4;
                if (op == RAPT_BLT_FILL_RECT) {
                    store32(out, d->fill_color);
                    continue;
                }
                const uint8_t *in = (const uint8_t *)src + sy + (yuv ? x / 2 : x) * 4;
                uint32_t p = yuv ? rapt_blt_yuyv422(load32(in), x & 1)
                                 : unpack_pixel(load32(in), sf);
                if (op == RAPT_BLT_BLEND_OVER)
                    p = rapt_blt_blend_pixel(p, unpack_pixel(load32(out), df),
                                             (uint8_t)(d->command >> 48),
                                             (d->command & RAPT_BLT_SRC_PREMUL) != 0);
                store32(out, pack_pixel(p, df));
            }
        }
    }
    return RAPT_BLT_OK;
}
