/*
 * Native RISC-V Linux user-space runner for Cascade-generated flat binaries.
 *
 * Maps the Cascade image at its linked boot address (default 0x80000000) and
 * the dump page (default 0x0f000000), patches final_pc with ebreak so the
 * SIGTRAP handler captures all architectural GPRs and FPRs from ucontext_t,
 * and prints a single JSON result line to stdout.
 */
#define _GNU_SOURCE
#include <errno.h>
#include <inttypes.h>
#include <setjmp.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <ucontext.h>
#include <unistd.h>

#define EBREAK_INSN 0x00100073U
#define ALT_STACK_SIZE (64 * 1024)

static sigjmp_buf g_jmp_env;
static volatile sig_atomic_t g_in_guest = 0;
static volatile int g_signum = 0;
static volatile uint64_t g_fault_pc = 0;
static volatile uint64_t g_fault_addr = 0;
static uint64_t g_gprs[32];
static uint64_t g_fprs[32];
static uint32_t g_fcsr = 0;
static uint64_t g_saved_gp = 0;
static uint64_t g_saved_tp = 0;

static void guest_signal_handler(int sig, siginfo_t *info, void *uctx_void) {
#if defined(__riscv)
    __asm__ volatile(
        "mv gp, %0\n"
        "mv tp, %1\n"
        :
        : "r"(g_saved_gp), "r"(g_saved_tp)
        : "memory");
#endif
    if (!g_in_guest) {
        _exit(128 + sig);
    }
    g_in_guest = 0;
    g_signum = sig;
    g_fault_addr = info ? (uint64_t)(uintptr_t)info->si_addr : 0;

#if defined(__riscv)
    ucontext_t *uc = (ucontext_t *)uctx_void;
    g_fault_pc = (uint64_t)uc->uc_mcontext.__gregs[REG_PC];
    g_gprs[0] = 0;
    for (int i = 1; i < 32; i++) {
        g_gprs[i] = (uint64_t)uc->uc_mcontext.__gregs[i];
    }
    for (int i = 0; i < 32; i++) {
        g_fprs[i] = (uint64_t)uc->uc_mcontext.__fpregs.__d.__f[i];
    }
    g_fcsr = (uint32_t)uc->uc_mcontext.__fpregs.__d.__fcsr;
#else
    (void)uctx_void;
#endif
    siglongjmp(g_jmp_env, 1);
}

static uint64_t parse_u64(const char *s) {
    char *end = NULL;
    errno = 0;
    unsigned long long val = strtoull(s, &end, 0);
    if (errno != 0 || !end || *end != '\0') {
        fprintf(stderr, "Invalid integer argument: %s\n", s);
        exit(2);
    }
    return (uint64_t)val;
}

static void *map_fixed_rwx(uint64_t addr, size_t size) {
    void *p = mmap((void *)(uintptr_t)addr, size,
                   PROT_READ | PROT_WRITE | PROT_EXEC,
                   MAP_PRIVATE | MAP_ANONYMOUS | MAP_FIXED_NOREPLACE, -1, 0);
    if (p == MAP_FAILED) {
        p = mmap((void *)(uintptr_t)addr, size,
                 PROT_READ | PROT_WRITE | PROT_EXEC,
                 MAP_PRIVATE | MAP_ANONYMOUS | MAP_FIXED, -1, 0);
    }
    return p;
}

static void usage(const char *prog) {
    fprintf(stderr,
            "Usage: %s <flat.bin> <boot_addr> <final_pc> "
            "[mem_bytes] [timeout_sec] [dump_addr]\n",
            prog);
    exit(2);
}

int main(int argc, char **argv) {
    if (argc < 4) {
        usage(argv[0]);
    }

    const char *bin_path = argv[1];
    uint64_t boot_addr = parse_u64(argv[2]);
    uint64_t final_pc = parse_u64(argv[3]);
    uint64_t mem_bytes = (argc >= 5) ? parse_u64(argv[4]) : 0x400000ULL;
    unsigned int timeout_sec = (argc >= 6) ? (unsigned int)parse_u64(argv[5]) : 10U;
    uint64_t dump_addr = (argc >= 7) ? parse_u64(argv[6]) : 0x0f000000ULL;

    size_t page_size = (size_t)sysconf(_SC_PAGESIZE);
    if (mem_bytes < 65536ULL) {
        mem_bytes = 65536ULL;
    }
    mem_bytes = (mem_bytes + page_size - 1) & ~(uint64_t)(page_size - 1);

    FILE *fp = fopen(bin_path, "rb");
    if (!fp) {
        fprintf(stderr, "Failed to open %s: %s\n", bin_path, strerror(errno));
        return 2;
    }
    struct stat st;
    if (fstat(fileno(fp), &st) != 0 || st.st_size <= 0) {
        fprintf(stderr, "Invalid binary size for %s\n", bin_path);
        fclose(fp);
        return 2;
    }
    size_t bin_size = (size_t)st.st_size;
    if ((uint64_t)bin_size > mem_bytes) {
        mem_bytes = ((uint64_t)bin_size + page_size - 1) & ~(uint64_t)(page_size - 1);
    }
    if (final_pc < boot_addr || final_pc + 4 > boot_addr + mem_bytes) {
        fprintf(stderr, "final_pc 0x%" PRIx64 " outside mapped range\n", final_pc);
        fclose(fp);
        return 2;
    }

    void *guest_mem = map_fixed_rwx(boot_addr, (size_t)mem_bytes);
    if (guest_mem == MAP_FAILED) {
        fprintf(stderr, "mmap(0x%" PRIx64 ") failed: %s\n", boot_addr, strerror(errno));
        fclose(fp);
        return 2;
    }
    void *dump_mem = map_fixed_rwx(dump_addr, page_size);
    if (dump_mem == MAP_FAILED) {
        fprintf(stderr, "mmap(dump 0x%" PRIx64 ") failed: %s\n", dump_addr, strerror(errno));
        fclose(fp);
        return 2;
    }

    size_t nread = fread(guest_mem, 1, bin_size, fp);
    fclose(fp);
    if (nread != bin_size) {
        fprintf(stderr, "Short read on %s\n", bin_path);
        return 2;
    }

    /* Patch final_pc with ebreak so SIGTRAP captures architectural state cleanly. */
    uint32_t *final_slot = (uint32_t *)(uintptr_t)final_pc;
    *final_slot = EBREAK_INSN;

#if defined(__riscv)
    __asm__ volatile("fence.i" ::: "memory");
#endif

    static uint8_t alt_stack_buf[ALT_STACK_SIZE];
    stack_t ss;
    ss.ss_sp = alt_stack_buf;
    ss.ss_size = sizeof(alt_stack_buf);
    ss.ss_flags = 0;
    if (sigaltstack(&ss, NULL) != 0) {
        fprintf(stderr, "sigaltstack failed: %s\n", strerror(errno));
        return 2;
    }

    struct sigaction sa;
    memset(&sa, 0, sizeof(sa));
    sa.sa_sigaction = guest_signal_handler;
    sa.sa_flags = SA_SIGINFO | SA_ONSTACK;
    sigemptyset(&sa.sa_mask);
    int sigs[] = {SIGTRAP, SIGILL, SIGSEGV, SIGBUS, SIGFPE, SIGALRM};
    for (size_t i = 0; i < sizeof(sigs) / sizeof(sigs[0]); i++) {
        if (sigaction(sigs[i], &sa, NULL) != 0) {
            fprintf(stderr, "sigaction(%d) failed: %s\n", sigs[i], strerror(errno));
            return 2;
        }
    }

    memset(g_gprs, 0, sizeof(g_gprs));
    memset(g_fprs, 0, sizeof(g_fprs));
    g_signum = 0;
    g_fault_pc = 0;
    g_fault_addr = 0;
    g_fcsr = 0;

    if (sigsetjmp(g_jmp_env, 1) == 0) {
        alarm(timeout_sec);
        g_in_guest = 1;
#if defined(__riscv)
        __asm__ volatile(
            "mv %0, gp\n"
            "mv %1, tp\n"
            : "=r"(g_saved_gp), "=r"(g_saved_tp)
            :
            : "memory");
        /* Clear FPRs & fcsr before entering guest so initial FP state matches Spike. */
        __asm__ volatile(
            "fscsr zero\n"
            "fmv.d.x f0, zero\n"  "fmv.d.x f1, zero\n"  "fmv.d.x f2, zero\n"  "fmv.d.x f3, zero\n"
            "fmv.d.x f4, zero\n"  "fmv.d.x f5, zero\n"  "fmv.d.x f6, zero\n"  "fmv.d.x f7, zero\n"
            "fmv.d.x f8, zero\n"  "fmv.d.x f9, zero\n"  "fmv.d.x f10, zero\n" "fmv.d.x f11, zero\n"
            "fmv.d.x f12, zero\n" "fmv.d.x f13, zero\n" "fmv.d.x f14, zero\n" "fmv.d.x f15, zero\n"
            "fmv.d.x f16, zero\n" "fmv.d.x f17, zero\n" "fmv.d.x f18, zero\n" "fmv.d.x f19, zero\n"
            "fmv.d.x f20, zero\n" "fmv.d.x f21, zero\n" "fmv.d.x f22, zero\n" "fmv.d.x f23, zero\n"
            "fmv.d.x f24, zero\n" "fmv.d.x f25, zero\n" "fmv.d.x f26, zero\n" "fmv.d.x f27, zero\n"
            "fmv.d.x f28, zero\n" "fmv.d.x f29, zero\n" "fmv.d.x f30, zero\n" "fmv.d.x f31, zero\n"
            "jr %0\n"
            :
            : "r"(boot_addr)
            : "memory");
#endif
        g_in_guest = 0;
    }
    alarm(0);

    int reached_final = (g_signum == SIGTRAP && g_fault_pc == final_pc);
    printf("{\"signum\":%d,\"reached_final\":%s,\"pc\":\"0x%" PRIx64 "\",\"fault_addr\":\"0x%" PRIx64
           "\",\"fcsr\":\"0x%" PRIx32 "\",\"gprs\":[",
           g_signum, reached_final ? "true" : "false", g_fault_pc, g_fault_addr, g_fcsr);
    for (int i = 1; i < 32; i++) {
        printf("%s\"0x%" PRIx64 "\"", (i > 1) ? "," : "", g_gprs[i]);
    }
    printf("],\"fprs\":[");
    for (int i = 0; i < 32; i++) {
        printf("%s\"0x%" PRIx64 "\"", (i > 0) ? "," : "", g_fprs[i]);
    }
    printf("]}\n");
    fflush(stdout);
    return reached_final ? 0 : 1;
}
