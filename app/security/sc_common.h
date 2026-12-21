#ifndef __SC_COMMON_H__
#define __SC_COMMON_H__
/*
 * sc_common.h: platform, timing and privilege helpers for the side-channel
 * detection suite.
 *
 * Header-only on purpose: app/common.mk compiles every *.c in this directory
 * into its own ELF, so shared code must not live in a .c file.
 *
 * Runs under riscv-pk (U-mode, picolibc) and Linux userspace (glibc).
 * __linux__ distinguishes the two: only Linux has signal machinery, so the
 * Zicbom runtime probe and mmap-based alias arenas are Linux-only.
 *
 * Counter portability: Raptor and some Linux kernels expose the U-mode `cycle`
 * CSR directly, but many distro kernels gate it behind scounteren and only
 * enable it once a perf event is opened AND mmap'd (cap_user_rdpmc).  Others
 * have no hardware PMU at all.  sc_timer_init() therefore pins the process to
 * one hart, opens and maps the perf counters, then probes rdcycle under a
 * SIGILL guard; sc_time_selfcheck() SKIPs the test cleanly where no U-mode
 * cycle counter exists rather than trapping or measuring with a coarse clock.
 */

#ifndef _GNU_SOURCE
#define _GNU_SOURCE
#endif
#include <stdio.h>
#include <stdint.h>
#include <stdbool.h>
#include <stdlib.h>
#include <string.h>

#if defined(__linux__) || defined(__FreeBSD__) || defined(__NetBSD__)
#define SC_POSIX_OS 1
#include <signal.h>
#include <sys/mman.h>
#include <ucontext.h>
#include <unistd.h>
#ifndef MAP_ANONYMOUS
#define MAP_ANONYMOUS MAP_ANON
#endif
#endif

#if defined(__linux__)
#include <linux/perf_event.h>
#include <sys/syscall.h>
#include <sched.h>
#include <errno.h>
#endif

#define SC_LINE_BYTES 64
#define SC_PAGE_BYTES 4096

/* ---- Counters ----------------------------------------------------------
 * mcycle increments every core clock (rapt_csr.sv) and the U/S `cycle`
 * alias maps onto it.  `time` is CLINT mtime: on FPGA it ticks once per
 * 50-75 core cycles, far too coarse for a ~20-cycle cache hit, so the suite
 * must never use rdtime for latency measurement.
 */
static inline uint64_t sc_cycle(void) {
#if __riscv_xlen == 64
  uint64_t v;
  asm volatile("csrr %0, cycle" : "=r"(v));
  return v;
#else
  uint32_t hi, lo, hi2;
  do {
    asm volatile("csrr %0, cycleh" : "=r"(hi));
    asm volatile("csrr %0, cycle" : "=r"(lo));
    asm volatile("csrr %0, cycleh" : "=r"(hi2));
  } while (hi != hi2);
  return ((uint64_t)hi << 32) | lo;
#endif
}

static inline uint64_t sc_instret(void) {
#if __riscv_xlen == 64
  uint64_t v;
  asm volatile("csrr %0, instret" : "=r"(v));
  return v;
#else
  uint32_t hi, lo, hi2;
  do {
    asm volatile("csrr %0, instreth" : "=r"(hi));
    asm volatile("csrr %0, instret" : "=r"(lo));
    asm volatile("csrr %0, instreth" : "=r"(hi2));
  } while (hi != hi2);
  return ((uint64_t)hi << 32) | lo;
#endif
}

static inline void sc_fence(void) { asm volatile("fence" ::: "memory"); }
static inline void sc_fence_i(void) { asm volatile("fence.i" ::: "memory"); }

/* Time one byte load.  One asm block keeps the two counter reads and the
 * load in program order for an in-order pipe; a C-level load can be sunk
 * past the second read.
 *
 * The fence after the load is load-bearing on an out-of-order core: rdcycle
 * has no register operand, so nothing data-orders the second counter read
 * behind the load, and the read can issue while the load is still in
 * flight (measured 1-cycle warm and cold).  A fence dispatches only when
 * the ROB is empty, which forces the older load to retire (its data has
 * arrived) before the second rdcycle can issue, restoring the latency
 * signal at a constant ~10-cycle serialization overhead that calibration
 * subtracts.  Do not remove it. */
static inline uint32_t sc_timed_load(const volatile uint8_t *p) {
  uint64_t t0, t1;
  uint64_t v;
  asm volatile(
      "fence rw, rw\n\t"
      "rdcycle %0\n\t"
      "lbu %2, 0(%3)\n\t"
      "fence rw, rw\n\t"
      "rdcycle %1\n\t"
      : "=&r"(t0), "=&r"(t1), "=&r"(v)
      : "r"(p)
      : "memory");
  return (uint32_t)(t1 - t0);
}

/* Spin until `cycles` of the cycle counter have elapsed.  Used to let an
 * in-flight L2 refill finish after a pipeline flush killed the L1D MSHR. */
static inline void sc_wait(uint32_t cycles) {
  uint64_t start = sc_cycle();
  while ((uint32_t)(sc_cycle() - start) < cycles)
    asm volatile("" ::: "memory");
}

/* ---- Counter enable ----------------------------------------------------
 * A firmware PMU (OpenSBI SBI-PMU + Linux riscv-pmu-sbi) may leave
 * mcountinhibit.CY/IR set after boot, freezing the free-running mcycle/minstret
 * that rdcycle/rdinstret read while the 1 MHz `time` keeps ticking.  Opening a
 * hardware cycles/instructions perf event makes the kernel start the counter
 * through SBI-PMU, clearing the inhibit; the fds are kept open for the whole
 * run so the counters stay live.
 *
 * Distro kernels additionally gate U-mode access to the `cycle` CSR behind
 * scounteren: some enable it when a perf event is scheduled on the hart, others
 * only when the event page is mmap'd (cap_user_rdpmc), and some have no hardware
 * PMU at all.  So we pin to one hart (scounteren is per-hart), open AND mmap the
 * events, then probe rdcycle under a SIGILL guard.  sc_cycle_avail records the
 * result; where it is 0 the suite cannot measure cycle latency and SKIPs.
 * No-op where perf_event_open is unavailable (bare metal): sc_cycle_avail stays
 * 1 and the self-check below fails loudly if the counter is frozen. */
static int sc_cycle_avail = 1;

#if defined(__linux__) && defined(REG_PC)
static volatile int sc_cyc_armed, sc_cyc_hit;
static void sc_cyc_handler(int sig, siginfo_t *si, void *ucv) {
  ucontext_t *uc = (ucontext_t *)ucv;
  (void)si;
  if (sc_cyc_armed) {
    sc_cyc_armed = 0;
    sc_cyc_hit = 1;
    /* csrr is a fixed 4-byte instruction: skip it and resume. */
    uc->uc_mcontext.__gregs[REG_PC] += 4;
    return;
  }
  signal(sig, SIG_DFL);
  raise(sig);
}
/* Returns 1 only if rdcycle executed without trapping. */
static int sc_cycle_probe(void) {
  struct sigaction sa, old;
  memset(&sa, 0, sizeof(sa));
  sa.sa_sigaction = sc_cyc_handler;
  sa.sa_flags = SA_SIGINFO;
  sigemptyset(&sa.sa_mask);
  if (sigaction(SIGILL, &sa, &old) != 0)
    return 0;
  sc_cyc_hit = 0;
  sc_cyc_armed = 1;
  uint64_t v;
  asm volatile("csrr %0, cycle" : "=r"(v));
  (void)v;
  sc_cyc_armed = 0;
  sigaction(SIGILL, &old, NULL);
  return sc_cyc_hit ? 0 : 1;
}
#endif

static inline void sc_timer_init(void) {
#if defined(__linux__)
  static int done = 0;
  static int fd_cyc = -1, fd_ins = -1;
  static void *map_cyc, *map_ins;
  if (done)
    return;
  done = 1;
  /* Pin to hart 0: U-mode counter access (scounteren) is enabled per-hart by
   * the kernel when a perf event is scheduled there, and hart 0 reliably has
   * it; migrating between harts makes rdcycle trap intermittently. */
  cpu_set_t set;
  CPU_ZERO(&set);
  CPU_SET(0, &set);
  sched_setaffinity(0, sizeof(set), &set);
  struct perf_event_attr a;
  memset(&a, 0, sizeof(a));
  a.type = PERF_TYPE_HARDWARE;
  a.size = sizeof(a);
  a.disabled = 0;
  a.exclude_hv = 1;
  a.exclude_kernel = 1;
  a.config = PERF_COUNT_HW_CPU_CYCLES;
  fd_cyc = (int)syscall(__NR_perf_event_open, &a, 0, -1, -1, 0);
  a.config = PERF_COUNT_HW_INSTRUCTIONS;
  fd_ins = (int)syscall(__NR_perf_event_open, &a, 0, -1, -1, 0);
  /* Mapping the event page enables scounteren on kernels that gate U-mode
   * rdcycle behind cap_user_rdpmc.  Intentionally never unmapped or closed:
   * either stops the counter / revokes access for the rest of the run. */
  if (fd_cyc >= 0)
    map_cyc = mmap(NULL, SC_PAGE_BYTES, PROT_READ, MAP_SHARED, fd_cyc, 0);
  if (fd_ins >= 0)
    map_ins = mmap(NULL, SC_PAGE_BYTES, PROT_READ, MAP_SHARED, fd_ins, 0);
  (void)map_cyc;
  (void)map_ins;
  (void)fd_ins;
#if defined(REG_PC)
  sc_cycle_avail = sc_cycle_probe();
#endif
#endif
}

/* ---- Timer resolution gate ---------------------------------------------
 * A dependent addi chain retires at ~1 cycle/iteration.  If the counter is
 * unavailable, frozen, or coarse (e.g. accidentally wired to mtime) the
 * measured total collapses.  Fail loudly rather than emit a false negative.
 */
static inline int sc_time_selfcheck(const char *name) {
  sc_timer_init();
  if (!sc_cycle_avail) {
    printf("SCRESULT %s SKIP reason=no-user-cycle\n", name);
    printf("[%s] SKIP: no U-mode cycle counter on this platform\n", name);
    exit(0);
  }
  enum { N = 1000 };
  uint64_t acc = 1;
  uint64_t t0 = sc_cycle();
  for (int i = 0; i < N; i++)
    asm volatile("addi %0, %0, 1" : "+r"(acc));
  uint64_t t1 = sc_cycle();
  uint64_t el = t1 - t0;
  /* The dangerous failure is a coarse/frozen counter (el << N): it would
   * collapse cache-hit resolution and fake a negative.  A fine counter reads
   * ~1 cycle/iteration but can under-count by a few cycles from read granularity
   * on a superscalar core (observed 998 for 1000 dependent addi), so gate at N/2
   * rather than N: a coarse time counter reads ~5-11 and a frozen one reads 0,
   * both far below N/2.  No upper bound: on a shared FPGA board preemption can
   * legitimately stretch this loop far beyond its nominal ~1 cycle/iteration. */
  if (t1 <= t0 || el < N / 2) {
    printf("SCRESULT %s ERROR reason=timer elapsed=%llu expect>=%d\n",
           name, (unsigned long long)el, N);
    return -1;
  }
  return 0;
}

/* ---- Zicbom ------------------------------------------------------------
 * The app -march string lacks zicbom, so emit raw encodings: MISC-MEM
 * (0x0F), funct3=010, rd=x0, funct12 = 0x000 inval / 0x002 flush
 * (decoded in rapt_decode_slot.sv).
 *
 * U-mode legality needs menvcfg.CBIE && senvcfg.CBIE for inval, and
 * menvcfg.CBCFE && senvcfg.CBCFE for flush (gated in rapt_decode_slot.sv).
 * pk deliberately skips those senvcfg bits (app/pk/src/pk.c), so CBO
 * is illegal under pk and the conflict-set fallback is mandatory there.
 */
static inline void sc_cbo_inval(void *line) {
  asm volatile(".insn i 0x0F, 0x2, x0, %0, 0x000" ::"r"(line) : "memory");
}

static inline void sc_cbo_flush(void *line) {
  asm volatile(".insn i 0x0F, 0x2, x0, %0, 0x002" ::"r"(line) : "memory");
}

#if (defined(__linux__) && defined(REG_PC)) || defined(__FreeBSD__) || \
    (defined(__NetBSD__) && defined(_UC_MACHINE_SET_PC))
#define SC_HAS_SIGILL_SKIP 1
static volatile int sc_ill_armed;
static volatile int sc_ill_hit;

static void sc_ill_handler(int sig, siginfo_t *si, void *ucv) {
  ucontext_t *uc = (ucontext_t *)ucv;
  (void)si;
  if (sc_ill_armed) {
    sc_ill_armed = 0;
    sc_ill_hit = 1;
    /* .insn i is a fixed 4-byte instruction: skip it and resume. */
#if defined(__linux__) && defined(REG_PC)
    uc->uc_mcontext.__gregs[REG_PC] += 4;
#elif defined(__FreeBSD__)
    uc->uc_mcontext.mc_gpregs.gp_sepc += 4;
#elif defined(__NetBSD__)
    _UC_MACHINE_SET_PC(uc, _UC_MACHINE_PC(uc) + 4);
#endif
    return;
  }
  signal(sig, SIG_DFL);
  raise(sig);
}
#endif

/* One-shot runtime probe on a scratch line.  Returns true only if cbo.inval
 * actually executed.  Never traps under pk (no probe is attempted). */
static inline bool sc_cbo_probe(void) {
#if defined(SC_HAS_SIGILL_SKIP)
  static int done, ok;
  static uint8_t scratch[SC_LINE_BYTES] __attribute__((aligned(SC_LINE_BYTES)));
  if (done)
    return ok != 0;
  done = 1;
  struct sigaction sa, old;
  memset(&sa, 0, sizeof(sa));
  sa.sa_sigaction = sc_ill_handler;
  sa.sa_flags = SA_SIGINFO;
  sigemptyset(&sa.sa_mask);
  if (sigaction(SIGILL, &sa, &old) != 0)
    return false;
  scratch[0] = 1;
  sc_ill_hit = 0;
  sc_ill_armed = 1;
  sc_cbo_inval(scratch);
  sc_ill_armed = 0;
  ok = sc_ill_hit ? 0 : 1;
  sigaction(SIGILL, &old, NULL);
  return ok != 0;
#else
  return false;
#endif
}

/* ---- Executable arena ---------------------------------------------------
 * Alias sites must sit at an exact PC delta regardless of ASLR or link
 * layout, so they are placed as hand-assembled stubs inside one arena.
 * Linux: mmap RW, write stubs, mprotect RX, fence.i.  pk has no mmap-backed
 * exec arena; sc_alias.h supplies a .text blob for the primary 32 KiB delta.
 */
static inline void *sc_exec_alloc(size_t bytes) {
#if defined(SC_POSIX_OS)
  int prot = PROT_READ | PROT_WRITE;
#ifdef PROT_MPROTECT
  prot |= PROT_MPROTECT(PROT_EXEC);
#endif
  void *p = mmap(NULL, bytes, prot, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
  return (p == MAP_FAILED) ? NULL : p;
#else
  (void)bytes;
  return NULL;
#endif
}

static inline int sc_exec_publish(void *p, size_t bytes) {
#if defined(SC_POSIX_OS)
  if (mprotect(p, bytes, PROT_READ | PROT_EXEC) != 0)
    return -1;
  sc_fence_i();
  return 0;
#else
  (void)p;
  (void)bytes;
  return -1;
#endif
}

static inline void sc_exec_free(void *p, size_t bytes) {
#if defined(SC_POSIX_OS)
  if (p)
    munmap(p, bytes);
#else
  (void)p;
  (void)bytes;
#endif
}

#endif /* __SC_COMMON_H__ */