#include <stdint.h>
#include "fpga_map.h"

#define UART ((volatile uint8_t *)(uintptr_t)UART_BASE)
#define FINISHER_BASE       0x00100000u
#define FINISHER_CNT_ADDR   (FINISHER_BASE + 4u)
#define FINISHER_CAUSE_ADDR (FINISHER_BASE + 8u)
#define WDT_FR_BASE         0x1000a100u
#define WDT_FR_MAGIC        0x52465231u
#define CAUSE_COLD          0u
#define CAUSE_SW_WARM       1u
#define CAUSE_SW_HARD       2u
#define CAUSE_WDT_WARM      3u
#define CAUSE_WDT_HARD      4u
#define CHUNK_LIMIT         4096u

#ifndef WARM_REBOOT_ADDR
#define WARM_REBOOT_ADDR 0u
#endif
#ifndef WARM_REBOOT_MAX
#define WARM_REBOOT_MAX 0x00400000u
#endif
#ifndef WARM_BOOT_DELAY_TICKS
#define WARM_BOOT_DELAY_TICKS 1000000u
#endif

#define WARM_MAGIC        0x4d525752u
#define WARM_VERSION      1u
#define WARM_MAX_SEGMENTS 6u
#define WARM_HEADER_BYTES (32u + WARM_MAX_SEGMENTS * 16u)

static void putc_uart(uint8_t c)
{
    while (!(UART[5] & 0x20)) {}
    UART[0] = c;
}

static void puts_uart(const char *s)
{
    while (*s) putc_uart((uint8_t)*s++);
}

static uint32_t ticks(void)
{
    unsigned long value;
    __asm__ volatile ("rdtime %0" : "=r" (value));
    return (uint32_t)value;
}

static int getbyte(int timeout)
{
    uint32_t start = ticks();
    while (!(UART[5] & 1)) {
        if (timeout && (uint32_t)(ticks() - start) >= 2000000u) return -1;
    }
    return UART[0];
}

static uint32_t crc_byte(uint32_t crc, uint8_t value)
{
    static const uint32_t tab[16] = {
        0x00000000u, 0x1db71064u, 0x3b6e20c8u, 0x26d930acu,
        0x76dc4190u, 0x6b6b51f4u, 0x4db26158u, 0x5005713cu,
        0xedb88320u, 0xf00f9344u, 0xd6d6a3e8u, 0xcb61b38cu,
        0x9b64c2b0u, 0x86d3d2d4u, 0xa00ae278u, 0xbdbdf21cu,
    };
    crc ^= value;
    crc = (crc >> 4) ^ tab[crc & 15u];
    crc = (crc >> 4) ^ tab[crc & 15u];
    return crc;
}

static uint32_t read_u32(uintptr_t addr)
{
    const volatile uint8_t *p = (const volatile uint8_t *)addr;
    return (uint32_t)p[0] | (uint32_t)p[1] << 8 |
           (uint32_t)p[2] << 16 | (uint32_t)p[3] << 24;
}

static uint32_t crc_region(uint32_t crc, uintptr_t addr, uint32_t len)
{
    const volatile uint8_t *p = (const volatile uint8_t *)addr;
    for (uint32_t i = 0; i < len; i++) crc = crc_byte(crc, p[i]);
    return crc;
}

static void copy_region(uintptr_t dst, uintptr_t src, uint32_t len)
{
    if (((dst | src) & 3u) == 0u) {
        volatile uint32_t *d32 = (volatile uint32_t *)dst;
        const volatile uint32_t *s32 = (const volatile uint32_t *)src;
        uint32_t words = len >> 2;
        for (uint32_t i = 0; i < words; i++) d32[i] = s32[i];
        uint32_t done = words << 2;
        dst += done;
        src += done;
        len -= done;
    }
    volatile uint8_t *d8 = (volatile uint8_t *)dst;
    const volatile uint8_t *s8 = (const volatile uint8_t *)src;
    for (uint32_t i = 0; i < len; i++) d8[i] = s8[i];
}

static int ram_range(uint32_t addr, uint32_t count)
{
    uint64_t a = addr, c = count, bytes = (uint64_t)RAM_BYTES;
    return c != 0 && a >= RAM_BASE && c <= bytes &&
           a - RAM_BASE <= bytes - c;
}

static uint32_t word(const uint8_t *p)
{
    return (uint32_t)p[0] | (uint32_t)p[1] << 8 | (uint32_t)p[2] << 16 | (uint32_t)p[3] << 24;
}

static void hex(unsigned long value)
{
    for (int i = (int)sizeof(value) * 2 - 1; i >= 0; i--)
        putc_uart("0123456789abcdef"[(value >> (i * 4)) & 15]);
}

static void hex32(uint32_t value)
{
    for (int i = 7; i >= 0; i--)
        putc_uart("0123456789abcdef"[(value >> (i * 4)) & 15u]);
}

static uint32_t read_mmio32(uintptr_t addr)
{
    return *(const volatile uint32_t *)addr;
}

static void print_reset_cause(uint32_t cause_reg)
{
    static const char *const names[] = {
        "COLD", "SW_WARM", "SW_HARD_FALLBACK", "WDT_WARM", "WDT_HARD_FALLBACK"
    };
    uint32_t cause = cause_reg & 0xfu;
    if (cause == CAUSE_COLD) return;
    puts_uart("Reset cause: ");
    puts_uart(cause <= CAUSE_WDT_HARD ? names[cause] : "UNKNOWN");
    puts_uart(" sw=");
    hex32(read_mmio32((uintptr_t)FINISHER_CNT_ADDR));
    puts_uart(" wdt_warm=");
    hex32((cause_reg >> 8) & 0xffu);
    puts_uart(" hard=");
    hex32((cause_reg >> 16) & 0xffu);
    if ((cause == CAUSE_WDT_WARM || cause == CAUSE_WDT_HARD) &&
        read_mmio32((uintptr_t)WDT_FR_BASE) == WDT_FR_MAGIC) {
        puts_uart(" fr=");
        hex32(read_mmio32((uintptr_t)(WDT_FR_BASE + 0x04u)));
        puts_uart(" idle=");
        hex32(read_mmio32((uintptr_t)(WDT_FR_BASE + 0x28u)));
        puts_uart(" up=");
        hex32(read_mmio32((uintptr_t)(WDT_FR_BASE + 0x2cu)));
    }
    puts_uart("\r\n");
}

void boot_trap(unsigned long cause, unsigned long pc, unsigned long address)
{
    puts_uart("\r\nBOOT TRAP cause=");
    hex(cause);
    puts_uart(" pc=");
    hex(pc);
    puts_uart(" addr=");
    hex(address);
    puts_uart("\r\n");
    for (;;) __asm__ volatile ("wfi");
}

extern void boot_jump(uintptr_t entry, uintptr_t dtb) __attribute__((noreturn));

static int warm_validate(uint32_t base)
{
    uint32_t max_bytes = WARM_REBOOT_MAX ? WARM_REBOOT_MAX : 0x00400000u;
    if ((base & 3u) || !ram_range(base, WARM_HEADER_BYTES)) return 0;
    uint32_t magic = read_u32((uintptr_t)base);
    uint32_t version = read_u32((uintptr_t)(base + 4u));
    uint32_t entry = read_u32((uintptr_t)(base + 8u));
    uint32_t dtb = read_u32((uintptr_t)(base + 12u));
    uint32_t nsegs = read_u32((uintptr_t)(base + 16u));
    uint32_t total_size = read_u32((uintptr_t)(base + 20u));
    uint32_t header_crc = read_u32((uintptr_t)(base + 24u));
    if (magic != WARM_MAGIC || version != WARM_VERSION) return 0;
    if (nsegs == 0u || nsegs > WARM_MAX_SEGMENTS) return 0;
    if (total_size < WARM_HEADER_BYTES || total_size > max_bytes) return 0;
    if (!ram_range(base, total_size)) return 0;
    if ((entry & 1u) || !ram_range(entry, 4u)) return 0;
    if (dtb != 0u && ((dtb & 7u) || !ram_range(dtb, 40u))) return 0;
    uint32_t hcrc = crc_region(~0u, (uintptr_t)base, 24u);
    hcrc = crc_region(hcrc, (uintptr_t)(base + 32u), nsegs * 16u);
    if (~hcrc != header_crc) return 0;
    uint64_t src0 = base, src1 = src0 + total_size;
    for (uint32_t s = 0; s < nsegs; s++) {
        uintptr_t desc = (uintptr_t)(base + 32u + s * 16u);
        uint32_t dst_addr = read_u32(desc);
        uint32_t src_off = read_u32(desc + 4u);
        uint32_t length = read_u32(desc + 8u);
        uint32_t seg_crc = read_u32(desc + 12u);
        if (length == 0u || src_off < WARM_HEADER_BYTES ||
            src_off > total_size || length > total_size - src_off) return 0;
        if (!ram_range(dst_addr, length)) return 0;
        uint64_t dst0 = dst_addr, dst1 = dst0 + length;
        if (dst0 < src1 && src0 < dst1) return 0;
        if (~crc_region(~0u, (uintptr_t)(base + src_off), length) != seg_crc) return 0;
    }
    return 1;
}

static void warm_boot_checked(uint32_t base) __attribute__((noreturn));
static void warm_boot_checked(uint32_t base)
{
    uint32_t entry = read_u32((uintptr_t)(base + 8u));
    uint32_t dtb = read_u32((uintptr_t)(base + 12u));
    uint32_t nsegs = read_u32((uintptr_t)(base + 16u));
    for (uint32_t s = 0; s < nsegs; s++) {
        uintptr_t desc = (uintptr_t)(base + 32u + s * 16u);
        uint32_t dst_addr = read_u32(desc);
        uint32_t src_off = read_u32(desc + 4u);
        uint32_t length = read_u32(desc + 8u);
        copy_region((uintptr_t)dst_addr, (uintptr_t)(base + src_off), length);
    }
    __asm__ volatile ("fence rw, rw" ::: "memory");
    while (!(UART[5] & 0x40)) {}
    boot_jump((uintptr_t)entry, (uintptr_t)dtb);
}

void boot_main(void)
{
    UART[1] = 0;
    UART[3] = 0x80;
    UART[0] = UART_DIVISOR & 255;
    UART[1] = UART_DIVISOR >> 8;
    UART[3] = 3;
    UART[2] = 6;
    puts_uart("Raptor " FPGA_BOARD_STRING " RV" FPGA_XLEN_STRING "\r\nRAPT ready\r\n");
    uint32_t cause_reg = read_mmio32((uintptr_t)FINISHER_CAUSE_ADDR);
    print_reset_cause(cause_reg);
    int pending_byte = -1;
#if WARM_REBOOT_ADDR != 0u
    uint32_t cause = cause_reg & 0xfu;
    if ((cause == CAUSE_SW_WARM || cause == CAUSE_WDT_WARM) &&
        ram_range(WARM_REBOOT_ADDR, WARM_HEADER_BYTES) &&
        read_u32((uintptr_t)WARM_REBOOT_ADDR) == WARM_MAGIC &&
        read_u32((uintptr_t)(WARM_REBOOT_ADDR + 4u)) == WARM_VERSION) {
        uint32_t start = ticks();
        while ((uint32_t)(ticks() - start) < WARM_BOOT_DELAY_TICKS) {
            if (UART[5] & 1) {
                pending_byte = UART[0];
                break;
            }
        }
        if (pending_byte < 0) {
            puts_uart("Warm reboot: restoring...\r\n");
            if (warm_validate(WARM_REBOOT_ADDR)) {
                puts_uart("Warm reboot: booting...\r\n");
                warm_boot_checked(WARM_REBOOT_ADDR);
            }
            puts_uart("Warm reboot: invalid image\r\n");
        }
    }
#endif
    for (;;) {
        // Framing resynchronizes on the next RAPT marker after a timeout/error.
        static const char magic[] = "RAPT";
        unsigned matched = 0;
        if (pending_byte >= 0) {
            matched = pending_byte == 'R' ? 1 : 0;
            pending_byte = -1;
        }
        while (matched < 4) {
            int c = getbyte(0);
            matched = c == magic[matched] ? matched + 1 : (c == 'R' ? 1 : 0);
        }
        uint8_t h[13];
        unsigned i;
        for (i = 0; i < sizeof(h); i++) {
            int c = getbyte(1);
            if (c < 0) break;
            h[i] = (uint8_t)c;
        }
        uint8_t error = 0;
        if (i != sizeof(h)) error = 1;
        else {
            uint32_t addr = word(h + 1), count = word(h + 5), expected = word(h + 9);
            if (h[0] == 1) {
                if (!ram_range(addr, count) || count > CHUNK_LIMIT) error = 2;
                else {
                    volatile uint8_t *dest = (volatile uint8_t *)(uintptr_t)addr;
                    uint32_t crc = ~0u;
                    for (i = 0; i < count; i++) {
                        int c = getbyte(1);
                        if (c < 0) break;
                        dest[i] = (uint8_t)c;
                        crc = crc_byte(crc, (uint8_t)c);
                    }
                    if (i != count) error = 1;
                    else if (~crc != expected) error = 3;
                }
            } else if (h[0] == 2) {
                // count carries the DTB physical address for the GO command.
                if ((addr & 1) || !ram_range(addr, 4) ||
                    (count != 0 && ((count & 7) || !ram_range(count, 40)))) error = 2;
                else {
                    putc_uart('K');
                    while (!(UART[5] & 0x40)) {}
                    boot_jump((uintptr_t)addr, (uintptr_t)count);
                }
            } else if (h[0] == 3) {
                if ((addr & 3) || (count & 3) || !ram_range(addr, count)) error = 2;
                else {
                    volatile uint32_t *dest = (volatile uint32_t *)(uintptr_t)addr;
                    for (uint32_t pass = 0; pass < 2; pass++) {
                        for (i = 0; i < count / 4; i++) dest[i] = (addr + i * 4) ^ (pass ? ~0u : 0u);
                        __asm__ volatile ("fence rw,rw" ::: "memory");
                        for (i = 0; i < count / 4; i++)
                            if (dest[i] != ((addr + i * 4) ^ (pass ? ~0u : 0u))) error = 4;
                    }
                }
            } else if (h[0] == 4) {
                if (!warm_validate(addr)) error = 3;
                else {
                    putc_uart('K');
                    while (!(UART[5] & 0x40)) {}
                    warm_boot_checked(addr);
                }
            } else error = 5;
        }
        if (error) {
            putc_uart('E');
            putc_uart(error);
        } else putc_uart('K');
    }
}
