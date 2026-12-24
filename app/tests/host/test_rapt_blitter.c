#include "../../lib/rapt_blitter.h"

#include <assert.h>
#include <stdio.h>
#include <string.h>

_Static_assert(sizeof(struct rapt_blt_desc) == 64, "one cache line");
_Static_assert(_Alignof(struct rapt_blt_desc) == 64, "aligned ring slots");
_Static_assert(offsetof(struct rapt_blt_desc, command) == 0, "word 0");
_Static_assert(offsetof(struct rapt_blt_desc, dst_addr) == 8, "word 1");
_Static_assert(offsetof(struct rapt_blt_desc, src_addr) == 16, "word 2");
_Static_assert(offsetof(struct rapt_blt_desc, aux_addr) == 24, "word 3");
_Static_assert(offsetof(struct rapt_blt_desc, dst_stride) == 32, "word 4 low");
_Static_assert(offsetof(struct rapt_blt_desc, src_stride) == 36, "word 4 high");
_Static_assert(offsetof(struct rapt_blt_desc, fill_color) == 40, "word 5");
_Static_assert(offsetof(struct rapt_blt_desc, cookie) == 48, "word 6");
_Static_assert(offsetof(struct rapt_blt_desc, reserved2) == 56, "word 7");

static uint32_t regs[0x1000 / 4];
static struct rapt_blt_desc slots[4];
static struct rapt_blt_ring ring;
static const struct rapt_blt_surface fb = {0x10004, 160, RAPT_BLT_ARGB8888};

static void setup(unsigned size)
{
    memset(regs, 0, sizeof(regs));
    regs[RAPT_BLT_ID / 4] = RAPT_BLT_ID_VALUE;
    regs[RAPT_BLT_VERSION / 4] = RAPT_BLT_VERSION_VALUE;
    regs[RAPT_BLT_CAPS / 4] = RAPT_BLT_CAPS_VALUE(64);
    assert(rapt_blt_init(&ring, regs, slots, UINT64_C(0x180000040), size, true) == 0);
    assert(regs[RAPT_BLT_CTRL / 4] == 3);
    assert(regs[RAPT_BLT_RING_BASE_LO / 4] == 0x80000040);
    assert(regs[RAPT_BLT_RING_BASE_HI / 4] == 1);
    assert(regs[RAPT_BLT_RING_SIZE / 4] == size);
}

static void test_ring(void)
{
    assert(rapt_blt_init(&ring, regs, slots, 0, 4, false) == RAPT_BLT_NO_DEVICE);
    setup(1);
    struct rapt_blt_surface src = {UINT64_C(0xe13000088), 128, RAPT_BLT_RGBA8888};
    struct rapt_blt_surface dst = {0x1000, 88, RAPT_BLT_ABGR8888};
    memset(slots, 0xaa, sizeof(slots));
    unsigned flags = RAPT_BLT_IRQ_ON_DONE | RAPT_BLT_SRC_PREMUL;
    assert(rapt_blt_blend_over(&ring, dst, src, 19, 7, 157, flags, 0x12345678) == 0);
    assert(slots[0].command == UINT64_C(0x009d000700131393));
    assert(slots[0].src_addr == src.addr && slots[0].dst_addr == dst.addr);
    assert(slots[0].dst_stride == 88 && slots[0].src_stride == 128);
    assert(!slots[0].fill_color && !slots[0].aux_addr && slots[0].cookie == 0x12345678);
    assert(!slots[0].reserved0 && !slots[0].reserved1 && !slots[0].reserved2);
    assert(regs[RAPT_BLT_RING_TAIL / 4] == 1);
    assert(rapt_blt_poll(&ring, 1) == RAPT_BLT_AGAIN);
    assert(rapt_blt_fill_rect(&ring, dst, 3, 1, 4, 0, 5) == RAPT_BLT_AGAIN);
    assert(slots[0].cookie == 0x12345678 && ring.tail == 1);
    regs[RAPT_BLT_RING_HEAD / 4] = 1;
    assert(rapt_blt_poll(&ring, 1) == 0);
    assert(rapt_blt_fill_rect(&ring, dst, 3, 1, 4, 0, 5) == 0);
    assert(slots[0].cookie == 5 && ring.tail == 2);

    setup(2);
    regs[RAPT_BLT_RING_HEAD / 4] = ring.tail = UINT32_MAX - 1;
    assert(rapt_blt_copy(&ring, dst, src, 5, 1, 0, 6) == 0);
    assert(rapt_blt_copy(&ring, dst, src, 6, 2, 0, 7) == 0);
    assert(slots[0].cookie == 6 && slots[1].cookie == 7 && ring.tail == 0);
    assert(rapt_blt_poll(&ring, 0) == RAPT_BLT_AGAIN);
    regs[RAPT_BLT_RING_HEAD / 4] = 0;
    assert(rapt_blt_poll(&ring, UINT32_MAX) == 0 && rapt_blt_poll(&ring, 0) == 0);
    regs[RAPT_BLT_STATUS / 4] = RAPT_BLT_ERR;
    assert(rapt_blt_poll(&ring, 0) == RAPT_BLT_FAULT);
    assert(rapt_blt_copy(&ring, dst, src, 1, 1, 0, 0) == RAPT_BLT_FAULT);

    regs[RAPT_BLT_CAPS / 4] = RAPT_BLT_CAPS_VALUE(32);
    assert(rapt_blt_init(&ring, regs, slots, 4, 4, false) == RAPT_BLT_INVALID);
    assert(rapt_blt_init(&ring, regs, slots, 0, 3, false) == RAPT_BLT_INVALID);
    assert(rapt_blt_init(&ring, regs, slots, 0xffffffc0, 2, false) == RAPT_BLT_INVALID);
    assert(rapt_blt_init(&ring, regs, slots, 0, 2, false) == 0);
    regs[RAPT_BLT_STATUS / 4] = 0;
    assert(rapt_blt_copy(&ring, dst, src, 5, 1, 0, 0) == RAPT_BLT_INVALID);
    assert(rapt_blt_fill_rect(&ring, dst, 23, 2, 0, 0, 0) == RAPT_BLT_INVALID);
    dst.addr = 0xfffffffc;
    assert(rapt_blt_fill_rect(&ring, dst, 2, 1, 0, 0, 0) == RAPT_BLT_INVALID);
    assert(rapt_blt_fill_rect(&ring, dst, 1, 1, 0, 0, 0) == 0);
}

static void test_copy(unsigned dst, unsigned src, unsigned dp, unsigned sp)
{
    uint32_t image[512], snapshot[512], want[512];
    setup(4);
    for (unsigned i = 0; i < 512; ++i)
        image[i] = snapshot[i] = want[i] = i * UINT32_C(0x9e3779b9);
    for (unsigned y = 0; y < 7; ++y)
        memcpy(want + dst + dp * y, snapshot + src + sp * y, 30 * sizeof(uint32_t));
    struct rapt_blt_surface d = {dst * 4, dp * 4, RAPT_BLT_ARGB8888};
    struct rapt_blt_surface s = {src * 4, sp * 4, RAPT_BLT_ARGB8888};
    assert(rapt_blt_copy(&ring, d, s, 30, 7, 0, 42) == 0);
    assert(rapt_blt_reference(slots, image + dst, image + src, NULL, NULL) == 0);
    assert(memcmp(want, image, sizeof(image)) == 0);
}

static void test_expand(unsigned offset)
{
    uint32_t pixels[96], snapshot[96];
    setup(1);
    for (unsigned i = 0; i < 96; ++i)
        pixels[i] = snapshot[i] = i * UINT32_C(0x82fa1927);
    struct rapt_blt_surface src = {fb.addr + offset * 4, 0, RAPT_BLT_YUYV422};
    assert(rapt_blt_copy(&ring, fb, src, 63, 1, 0, 0) == 0);
    assert(rapt_blt_reference(slots, pixels, pixels + offset, NULL, NULL) == 0);
    for (unsigned x = 0; x < 63; ++x)
        assert(pixels[x] == rapt_blt_yuyv422(snapshot[offset + x / 2], x & 1));
    assert(pixels[63] == snapshot[63]);
}

static void test_pixels(void)
{
    assert(rapt_blt_blend_pixel(0x80de2037, 0xc0112233, 131, false) == 0xd0452134);
    assert(rapt_blt_blend_pixel(0x80101234, 0xc0112233, 131, true) == 0xd0142240);
    assert(rapt_blt_blend_pixel(0x80ff0000, 0xff0000ff, 255, false) == 0xff80007f);
    assert(rapt_blt_blend_pixel(0x80402010, 0x40102030, 128, true) == 0x6f2c282b);
    for (unsigned a = 0; a <= 255; ++a) {
        for (unsigned k = 0; k <= 255; ++k) {
            unsigned v = a * k / 255;
            uint32_t p = rapt_blt_blend_pixel((a << 24) | 0xffffff, 0, k, false);
            assert(p == v * UINT32_C(0x01010101));
        }
    }
    assert(rapt_blt_yuyv422(0x80eb8010, false) == 0xff000000);
    assert(rapt_blt_yuyv422(0x80eb8010, true) == 0xffffffff);
    assert(rapt_blt_yuyv422(0xf0515a51, true) == 0xffff0000);
    assert(rapt_blt_yuyv422(0x22a63641, false) == 0xff00a200);
    assert(rapt_blt_yuyv422(0x22a63641, true) == 0xff18ff19);

    setup(4);
    uint32_t pixels[4] = {0};
    uint32_t pairs[] = {0x80eb8010, 0xf0515a51};
    struct rapt_blt_surface s = {0x30000, 8, RAPT_BLT_YUYV422};
    assert(rapt_blt_fill_rect(&ring, fb, 4, 1, 0x12345678, 0, 1) == 0);
    assert(rapt_blt_reference(slots, pixels, NULL, NULL, NULL) == 0);
    assert(rapt_blt_blend_over(&ring, fb, s, 3, 1, 255, 0, 2) == 0);
    assert(rapt_blt_reference(slots + 1, pixels, pairs, NULL, NULL) == 0);
    assert(pixels[0] == 0xff000000 && pixels[1] == 0xffffffff);
    assert(pixels[2] == 0xffff0000 && pixels[3] == 0x12345678);
    s.format = RAPT_BLT_BGRA8888;
    uint32_t bgra = 0x12345678;
    assert(rapt_blt_copy(&ring, fb, s, 1, 1, 0, 3) == 0);
    assert(rapt_blt_reference(slots + 2, pixels, &bgra, NULL, NULL) == 0);
    assert(pixels[0] == 0x78563412);
}

static void test_crc(void)
{
    uint8_t bytes[256];
    for (unsigned i = 0; i < 256; ++i)
        bytes[i] = (uint8_t)i;
    assert(rapt_blt_crc32(NULL, 0) == 0);
    assert(rapt_blt_crc32("123456789", 9) == 0xcbf43926);
    assert(rapt_blt_crc32(bytes, sizeof(bytes)) == 0x29058c73);
    setup(4);
    uint32_t pixels[40 * 33] = {0};
    uint32_t hashes[4] = {0}, bits = UINT32_MAX, n = 0;
    assert(rapt_blt_tile_diff(&ring, fb, 33, 33, 0x9000, 0x8000,
                              RAPT_BLT_DIFF_UPDATE_HASH, 7) == 0);
    assert(slots[0].src_addr == 0x9000 && slots[0].aux_addr == 0x8000);
    assert(rapt_blt_reference(slots, pixels, hashes, &bits, &n) == 0);
    assert(n == 4 && bits == 15 && hashes[3] == 0x2144df1c);
    pixels[39] = 1; /* Padding is outside the tile. */
    assert(rapt_blt_reference(slots, pixels, hashes, &bits, &n) == 0);
    assert(n == 0 && !bits);
    pixels[40 * 32 + 32] = 1;
    assert(rapt_blt_tile_diff(&ring, fb, 33, 33, 0x9000, 0x8000, 0, 8) == 0);
    assert(rapt_blt_reference(slots + 1, pixels, hashes, &bits, &n) == 0);
    assert(n == 1 && bits == 8 && hashes[3] == 0x2144df1c);
    assert(rapt_blt_reference(slots, pixels, hashes, &bits, &n) == 0);
    assert(n == 1 && bits == 8 && hashes[3] != 0x2144df1c);
    assert(rapt_blt_reference(slots, pixels, hashes, &bits, &n) == 0);
    assert(n == 0 && !bits);
    assert(rapt_blt_tile_diff(&ring, fb, 33, 33, 0x9000, 0x8000, RAPT_BLT_TILE_64, 9) == 0);
    assert(rapt_blt_reference(slots + 2, pixels, hashes, &bits, &n) == 0);
    assert(n == 1 && bits == 1);
}

int main(void)
{
    test_ring();
    test_copy(0, 1, 48, 48);
    test_copy(1, 0, 48, 48);
    test_copy(48, 0, 48, 48);
    test_copy(0, 48, 48, 48);
    test_copy(63, 0, 32, 64);
    test_copy(0, 63, 64, 32);
    for (unsigned offset = 0; offset <= 32; ++offset)
        test_expand(offset);
    test_pixels();
    test_crc();
    puts("PASS test_rapt_blitter");
    return 0;
}
