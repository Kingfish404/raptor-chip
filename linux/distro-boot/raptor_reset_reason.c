/* Read Raptor SiFive Finisher atomic reset-cause & WDT Flight Recorder MMIO.
 * Works identically on Ubuntu, Debian, and Alpine (zero runtime deps; never
 * opens /dev/watchdog0).
 */
#include <errno.h>
#include <fcntl.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

#define FINISHER_PAGE  0x00100000UL
#define WDT_PAGE       0x1000a000UL
#define PAGE_BYTES     4096UL
#define WDT_FR_MAGIC   0x52465231U

static uint32_t rd32(const volatile uint8_t *base, size_t off)
{
    return *(const volatile uint32_t *)(base + off);
}

static void wr32(volatile uint8_t *base, size_t off, uint32_t val)
{
    *(volatile uint32_t *)(base + off) = val;
}

static void write_file_line(const char *path, const char *line, int append)
{
    int flags = O_WRONLY | O_CREAT | (append ? O_APPEND : O_TRUNC);
    int fd = open(path, flags, 0644);
    if (fd < 0) return;
    size_t len = strlen(line);
    ssize_t unused = write(fd, line, len);
    (void)unused;
    close(fd);
}

int main(int argc, char **argv)
{
    int boot_mode = 0;
    int clear_fr = 0;
    for (int i = 1; i < argc; i++) {
        if (strcmp(argv[i], "--boot") == 0) boot_mode = 1;
        else if (strcmp(argv[i], "--clear-fr") == 0) clear_fr = 1;
    }

    int oflags = (clear_fr ? O_RDWR : O_RDONLY) | O_SYNC;
    int fd = open("/dev/mem", oflags);
    if (fd < 0) return boot_mode ? 0 : 1;

    int prot = clear_fr ? (PROT_READ | PROT_WRITE) : PROT_READ;
    volatile uint8_t *fin = mmap(NULL, PAGE_BYTES, PROT_READ, MAP_SHARED,
                                 fd, (off_t)FINISHER_PAGE);
    volatile uint8_t *wdt = mmap(NULL, PAGE_BYTES, prot, MAP_SHARED,
                                 fd, (off_t)WDT_PAGE);
    if (fin == MAP_FAILED || wdt == MAP_FAILED) {
        if (fin != MAP_FAILED) munmap((void *)fin, PAGE_BYTES);
        if (wdt != MAP_FAILED) munmap((void *)wdt, PAGE_BYTES);
        close(fd);
        return boot_mode ? 0 : 1;
    }

    uint32_t fin_stat  = rd32(fin, 0x00);
    uint32_t sw_cnt    = rd32(fin, 0x04);
    uint32_t cause_reg = rd32(fin, 0x08);
    uint32_t fr_magic  = rd32(wdt, 0x100);
    uint32_t fr_stat   = rd32(wdt, 0x104);
    uint64_t snap_com  = (uint64_t)rd32(wdt, 0x120)
                       | ((uint64_t)rd32(wdt, 0x124) << 32);
    uint32_t snap_idle = rd32(wdt, 0x128);
    uint64_t snap_up   = (uint64_t)rd32(wdt, 0x12c)
                       | ((uint64_t)rd32(wdt, 0x130) << 32);
    uint32_t snap_cfg  = rd32(wdt, 0x134);
    uint32_t tick_div  = rd32(wdt, 0x138);

    if (clear_fr && fr_magic == WDT_FR_MAGIC) {
        wr32(wdt, 0x104, 0x80000000U);
    }

    munmap((void *)fin, PAGE_BYTES);
    munmap((void *)wdt, PAGE_BYTES);
    close(fd);

    static const char *const names[] = {
        "COLD", "SW_WARM", "SW_HARD_FALLBACK", "WDT_WARM", "WDT_HARD_FALLBACK"
    };
    uint32_t cause = cause_reg & 0xfU;
    uint32_t wdt_warm_cnt = (cause_reg >> 8) & 0xffU;
    uint32_t hard_cnt = (cause_reg >> 16) & 0xffU;
    const char *cname = (cause <= 4U) ? names[cause] : "UNKNOWN";

    char line[512];
    int n = snprintf(line, sizeof(line),
        "Last reset: %s (sw_cnt=%u wdt_warm=%u hard=%u fin=0x%04x)",
        cname, sw_cnt, wdt_warm_cnt, hard_cnt, fin_stat & 0xffffU);

    if (fr_magic == WDT_FR_MAGIC && n > 0 && (size_t)n < sizeof(line)) {
        uint32_t wdt_rst = fr_stat & 1U;
        uint32_t wb_err  = (fr_stat >> 1) & 1U;
        uint32_t wdt_cnt = (fr_stat >> 8) & 0xffU;
        uint32_t wb_cnt  = (fr_stat >> 16) & 0xffU;
        if (cause == 3U || cause == 4U || wdt_rst || wb_err) {
            const char *suspect = "ok";
            if (cause == 3U || cause == 4U) {
                uint32_t clk_approx = (tick_div > 1U) ? (tick_div * 1000000U) : 50000000U;
                suspect = (snap_idle >= clk_approx) ? "hw_hang" : "sw_lockup_or_unfed";
            }
            snprintf(line + n, sizeof(line) - (size_t)n,
                " wdt_fr(rst=%u cnt=%u wb_err=%u/%u idle_cyc=%u commit=%llu "
                "up_cyc=%llu cfg=0x%04x div=%u suspect=%s)",
                wdt_rst, wdt_cnt, wb_err, wb_cnt, snap_idle,
                (unsigned long long)snap_com, (unsigned long long)snap_up,
                snap_cfg & 0xffffU, tick_div, suspect);
        }
    }

    if (boot_mode) {
        (void)mkdir("/run", 0755);
        (void)mkdir("/var/log", 0755);
        (void)mkdir("/var/lib", 0755);

        char out[544];
        snprintf(out, sizeof(out), "%s\n", line);
        write_file_line("/run/raptor-reset-reason", out, 0);

        char ts[32] = "unknown";
        time_t now = time(NULL);
        struct tm tm_utc;
        if (gmtime_r(&now, &tm_utc) != NULL) {
            strftime(ts, sizeof(ts), "%Y-%m-%dT%H:%M:%SZ", &tm_utc);
        }
        char log_line[600];
        snprintf(log_line, sizeof(log_line), "%s %s\n", ts, line);
        write_file_line("/var/log/raptor-reset-reason.log", log_line, 1);
        write_file_line("/var/lib/raptor-reset-history.log", log_line, 1);

        int kfd = open("/dev/kmsg", O_WRONLY);
        if (kfd >= 0) {
            char kmsg[600];
            int lvl = (cause >= 2U) ? 4 : 5;
            int kn = snprintf(kmsg, sizeof(kmsg), "<%d>raptor-reset: %s\n", lvl, line);
            if (kn > 0) {
                ssize_t unused = write(kfd, kmsg, (size_t)kn);
                (void)unused;
            }
            close(kfd);
        }
    } else {
        printf("%s\n", line);
    }
    return 0;
}
