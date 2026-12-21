#ifndef __SC_PROBE_H__
#define __SC_PROBE_H__
/*
 * sc_probe.h: runtime cache-geometry calibration and eviction primitives.
 *
 * Why calibration instead of constants: the suite must run across the
 * small/middle/default/default-w4-l2 and SMP presets, whose L1/L2 capacities
 * differ.  A footprint sweep with a random dependent pointer chase locates
 * the L1 and L2 knees empirically.
 *
 * IMPORTANT measurement consistency: the three latency classes are measured
 * with sc_timed_load (the SAME primitive the probe loop uses), not with the
 * chase.  The chase brackets many dependent loads with one counter pair and
 * so excludes per-access CSR overhead; sc_timed_load brackets each access
 * with two counter reads.  Mixing the two would shift every class boundary
 * by the CSR overhead and misclassify hits.  The chase is used only to find
 * capacity knees (relative jumps), the classes come from sc_timed_load.
 *
 * Eviction correctness notes (module-level RTL references, not line numbers,
 * so they survive refactoring):
 *  - L1D is VIPT with its index inside the 4 KiB page offset (rapt_l1d.sv),
 *    so a VA conflict set at the congruence stride is exact.
 *  - L2 is PIPT (rapt_l2.sv).  Under 4 KiB pages the upper VA index bits are
 *    translated, so a VA conflict set does NOT reliably target one L2 set.
 *    L2 eviction therefore uses cbo.inval when available, else a capacity
 *    sweep of a dedicated buffer larger than L2.
 *  - L2 replacement may be pseudo-random rather than LRU
 *    (rapt_l2_directory.sv): a target can survive k same-set evictions with
 *    probability ((ways-1)/ways)^k, so way-count conflict eviction is not
 *    reliable.  Capacity eviction plus round repetition and a significance
 *    test is required.
 *  - Stride prefetchers train on repeated constant strides and are typically
 *    not trained by speculative loads.  Every sweep here is a random
 *    permutation of dependent loads, so it neither trains nor benefits from
 *    a prefetcher.
 *
 * Robustness contract: nothing below assumes a fixed way count, replacement
 * policy or TLB geometry.  Ways are inferred from the chase ladder, every
 * eviction footprint scales with the calibrated capacities, and the
 * congruence stride and TLB strides are validated empirically at calibration
 * time (falling back to capacity primitives when a conflict assumption fails
 * validation).  A future microarchitecture revision that breaks an
 * assumption degrades to a slower-but-correct primitive or a loud ERROR,
 * never to a silent false negative.
 */

#include "sc_common.h"

#ifndef SC_CALIB_MAX
#ifdef SC_CALIB_QUICK
#define SC_CALIB_MAX (2u << 20)
#else
/* 8 MiB so the capacity-eviction footprint (4x L2) fits for L2 up to 2 MiB
 * (e.g. a 1 MiB L2 needs a 4 MiB chase to reach DRAM reliably); the sim-fast
 * build keeps a smaller buffer. */
#define SC_CALIB_MAX (8u << 20)
#endif
#endif
#ifndef SC_L1_WAYS
#define SC_L1_WAYS 4
#endif
#ifndef SC_L2_WAYS
#define SC_L2_WAYS 8
#endif
/* Nominal TLB eviction strides.  The DTLB is 2-way set-associative
 * (rapt_data_tlb in rapt_tlb.sv, RAPT_DTLB_ENTRIES=64, RAPT_DTLB_WAYS=2 => 32
 * sets); for 4 KiB pages its set index is vtag[16:12], so a stride above bit
 * 16 (128 KiB) lands in the same set and a few congruent pages evict both
 * ways.  The L2TLB is set-associative, index = vtag[12+:IndexBits] with
 * IndexBits=clog2(entries/ways) (rapt_l2tlb.sv); on default-w4-l2 (1024
 * entries, 4 ways = 256 sets) that is vtag[19:12], so a stride above bit 19
 * lands in the same set (conflict).  These are assumptions, not measurements:
 * the tlb-residue positive control validates them empirically (an
 * architectural fill must be fast only when eviction really cold-ed the
 * translation) and reports INCONCLUSIVE if a future TLB geometry breaks them.
 * Override per preset. */
#ifndef SC_DTLB_STRIDE
#define SC_DTLB_STRIDE 131072
#endif
#ifndef SC_L2TLB_STRIDE
#define SC_L2TLB_STRIDE 1048576
#endif
/* Largest L1D the congruent-line eviction arena can target.  The arena is
 * sized from this bound, not from any preset's actual geometry; a larger L1
 * fails the line-eviction self-test loudly instead of evicting silently less. */
#ifndef SC_EVICT_LINE_MAX_STRIDE
#define SC_EVICT_LINE_MAX_STRIDE 32768
#endif

/* Probe stride: 3 lines = 192.  A power-of-two stride would put probe lines
 * into few L1D sets (index addr[11:6]) and few L2 sets, so the probe loop
 * would evict its own evidence; any odd multiple of the line size spreads
 * 256 entries over all 64 L1D sets and 256 distinct L2 sets.  192 also keeps
 * the whole 48 KiB array inside ~13 pages.  That matters: a 1 MiB footprint
 * (the old 4160 stride) touches ~260 pages, so every probe access pays a
 * DTLB walk (~40 cycles) and the walk latency buries the L1-hit signal.
 * The probe array is smaller than the L2, so refills during the probe round
 * cannot evict L2-resident evidence either. */
#ifndef SECURITY_PROBE_STRIDE
#define SECURITY_PROBE_STRIDE 192
#endif
#define SC_PROBE_STRIDE SECURITY_PROBE_STRIDE
#define SC_PROBE_ENTRIES 256

typedef struct {
  uint32_t l1_bytes, l1_ways, l1_stride;
  uint32_t l2_bytes, l2_ways, l2_stride;
  uint32_t line_bytes;
  uint32_t dtlb_stride, l2tlb_stride;
  uint32_t t_l1, t_l2, t_dram;
  int has_l2;
  int cbo_ok;
} sc_geom_t;

/* ---- RNG (xorshift32, same family as app/benchmarks/memprobe) ---------- */
static inline uint32_t sc_rand(uint32_t *s) {
  uint32_t x = *s;
  x ^= x << 13;
  x ^= x >> 17;
  x ^= x << 5;
  *s = x;
  return x;
}

static inline void sc_perm_order(uint32_t *ord, uint32_t n, uint32_t seed) {
  uint32_t s = seed ? seed : 1;
  for (uint32_t i = 0; i < n; i++)
    ord[i] = i;
  for (uint32_t i = n - 1; i > 0; i--) {
    uint32_t j = sc_rand(&s) % (i + 1);
    uint32_t t = ord[i];
    ord[i] = ord[j];
    ord[j] = t;
  }
}

/* ---- Dependent pointer chase (capacity knees only) --------------------- */
typedef struct sc_node {
  struct sc_node *volatile next;
  uint8_t pad[SC_LINE_BYTES - sizeof(void *)];
} sc_node_t;

#define SC_MAX_NODES (SC_CALIB_MAX / SC_LINE_BYTES)

static sc_node_t sc_calib_nodes[SC_MAX_NODES]
    __attribute__((aligned(SC_PAGE_BYTES)));
static uint32_t sc_ord[SC_MAX_NODES];
static uint8_t sc_selftest_buf[16 * SC_PAGE_BYTES]
    __attribute__((aligned(SC_EVICT_LINE_MAX_STRIDE)));

static inline sc_node_t *sc_chase(sc_node_t *p, size_t steps) {
  for (size_t i = 0; i < steps / 8; i++) {
    p = p->next; p = p->next; p = p->next; p = p->next;
    p = p->next; p = p->next; p = p->next; p = p->next;
  }
  return p;
}

static inline void sc_build_ring(uint32_t n, uint32_t seed) {
  sc_perm_order(sc_ord, n, seed);
  for (uint32_t i = 0; i < n; i++)
    sc_calib_nodes[sc_ord[i]].next = &sc_calib_nodes[sc_ord[(i + 1) % n]];
}

static inline uint32_t sc_chase_latency(uint32_t n, uint32_t seed) {
  sc_build_ring(n, seed);
  sc_node_t *p = &sc_calib_nodes[0];
  p = sc_chase(p, (size_t)n); /* warm to steady state */
#ifdef SC_CALIB_QUICK
  int reps = 1;
  size_t rings = 1;
#else
  int reps = 3;
  size_t rings = 2;
#endif
  uint32_t best = UINT32_MAX;
  for (int rep = 0; rep < reps; rep++) {
    size_t steps = (size_t)n * rings;
    uint64_t t0 = sc_cycle();
    p = sc_chase(p, steps);
    uint64_t t1 = sc_cycle();
    uint32_t lat = (uint32_t)((t1 - t0) / steps);
    if (lat < best)
      best = lat;
  }
  return best ? best : 1;
}

/* ---- Eviction -----------------------------------------------------------
 * sc_evict_l1_conflict evicts L1D while preserving the inclusive L2 copy
 * (never cbo.inval, which clears L2 too -- see the inclusive write-back path
 * in rapt_l2.sv).  A dependent chase over ~4x L1 but < L2 provably evicts L1
 * on real FPGA hardware; plain conflict-set loads were observed ineffective
 * there.
 */
static inline void sc_evict_l1_conflict(const void *addr, const sc_geom_t *g) {
  (void)addr;
  uint32_t bytes = g->l1_bytes * 4;
  if (g->has_l2 && bytes >= g->l2_bytes)
    bytes = g->l2_bytes / 2;
  uint32_t n = bytes / SC_LINE_BYTES;
  if (n < 2)
    n = 2;
  if (n > SC_MAX_NODES)
    n = SC_MAX_NODES;
  sc_build_ring(n, 0x11eeu);
  sc_node_t *p = &sc_calib_nodes[0];
  sc_chase(p, (size_t)n);
  sc_fence();
}

static inline void sc_evict_l1(const void *addr, const sc_geom_t *g) {
  if (g->cbo_ok) {
    sc_cbo_inval((void *)((uintptr_t)addr & ~(uintptr_t)(SC_LINE_BYTES - 1)));
    sc_fence();
    return;
  }
  sc_evict_l1_conflict(addr, g);
}

/* Dedicated congruent-load arena for branch-free single-line L1 eviction.
 * Sized for SC_EVICT_LINE_LOADS loads at the largest supported congruence
 * stride, independent of any preset's actual way count.  Aligned to the max
 * stride (not just a page) so arena_base % s == 0 for every power-of-two
 * congruence stride s: the offset (addr & (s-1)) then preserves the target's L1
 * set.  A page-only alignment leaves arena_base % s == s/2 for odd page counts,
 * shifting every fill to a different set so the loads never evict the target. */
#define SC_EVICT_LINE_LOADS 64
static uint8_t sc_evict_line_arena[SC_EVICT_LINE_LOADS * SC_EVICT_LINE_MAX_STRIDE +
                                 SC_PAGE_BYTES]
    __attribute__((aligned(SC_EVICT_LINE_MAX_STRIDE)));

/* Evict ONE line from L1D with unrolled congruent loads.  Unlike the chase
 * primitives this issues no branches, so the GHR/RSB (and any predictor
 * redirect) is preserved -- essential when removing architectural training
 * residue between mistraining and a transient trigger.  Pair this with L1-only
 * scoring (sc_probe_array_l1): a transient L1 refill is then the only evidence,
 * whether or not the inclusive L2 copy survives the eviction.
 *
 * The stride is the calibrated L1 congruence stride (l1_bytes / l1_ways): all
 * loads share the target's L1 set while spreading across distinct L2 sets.
 * l1_ways is a nominal default (SC_L1_WAYS) for presets that do not override
 * it; sc_evict_selftest validates this primitive empirically (the line really
 * leaves L1) and fails loudly if a future geometry breaks the congruence
 * assumption, rather than scoring against a stale way count.
 *
 * SC_EVICT_LINE_LOADS fills, not l1_ways: under pseudo-random (PLRU/NRU/LFSR)
 * replacement a single ways-sized fill evicts the target only probabilistically;
 * 64 congruent refills drive the eviction probability to ~1 for any realistic
 * associativity while staying far below L2 capacity (the fills share one L1 set
 * but spread across distinct L2 sets, so the inclusive L2 copy survives). */
static inline void sc_evict_l1_line(const void *addr, const sc_geom_t *g) {
  uint32_t s = g->l1_stride;
  if (s < SC_LINE_BYTES)
    s = SC_PAGE_BYTES;
  if (s > SC_EVICT_LINE_MAX_STRIDE)
    s = SC_EVICT_LINE_MAX_STRIDE;
  volatile uint8_t *p = sc_evict_line_arena + ((uintptr_t)addr & (s - 1));
  /* Bit-reversed fill order: every offset is still congruent (k*s), so the
   * fills share the target's L1 set, but the stride between consecutive loads
   * varies.  A constant-stride stream trains the IP-stride prefetcher to
   * re-fetch the just-evicted target (observed on P550: the target re-accesses
   * at L1 latency, and a post-eviction spin lets the prefetch complete), which
   * would mask a real eviction.  Reordering denies the prefetcher a stride while
   * staying branch-free so the GHR/RSB/ITT state driving predictor injection is
   * preserved. */
  (void)p[0 * s];  (void)p[32 * s]; (void)p[16 * s]; (void)p[48 * s];
  (void)p[8 * s];  (void)p[40 * s]; (void)p[24 * s]; (void)p[56 * s];
  (void)p[4 * s];  (void)p[36 * s]; (void)p[20 * s]; (void)p[52 * s];
  (void)p[12 * s]; (void)p[44 * s]; (void)p[28 * s]; (void)p[60 * s];
  (void)p[2 * s];  (void)p[34 * s]; (void)p[18 * s]; (void)p[50 * s];
  (void)p[10 * s]; (void)p[42 * s]; (void)p[26 * s]; (void)p[58 * s];
  (void)p[6 * s];  (void)p[38 * s]; (void)p[22 * s]; (void)p[54 * s];
  (void)p[14 * s]; (void)p[46 * s]; (void)p[30 * s]; (void)p[62 * s];
  sc_fence(); /* serialize the first pass so replacement settles before the next */
  (void)p[1 * s];  (void)p[33 * s]; (void)p[17 * s]; (void)p[49 * s];
  (void)p[9 * s];  (void)p[41 * s]; (void)p[25 * s]; (void)p[57 * s];
  (void)p[5 * s];  (void)p[37 * s]; (void)p[21 * s]; (void)p[53 * s];
  (void)p[13 * s]; (void)p[45 * s]; (void)p[29 * s]; (void)p[61 * s];
  (void)p[3 * s];  (void)p[35 * s]; (void)p[19 * s]; (void)p[51 * s];
  (void)p[11 * s]; (void)p[43 * s]; (void)p[27 * s]; (void)p[59 * s];
  (void)p[7 * s];  (void)p[39 * s]; (void)p[23 * s]; (void)p[55 * s];
  (void)p[15 * s]; (void)p[47 * s]; (void)p[31 * s]; (void)p[63 * s];
  sc_fence();
}

/* ---- Dynamic associativity detection ------------------------------------
 * Lines spaced by the whole L1 capacity (stride = l1_bytes) map to ONE set for
 * any associativity, because l1_bytes is a multiple of every candidate conflict
 * stride l1_bytes/ways.  Cycle n congruent lines (line 0 included) in a scrambled
 * order for several passes, then re-time line 0.  For n <= ways the n lines fit
 * the set and line 0 never evicts; for n > ways the set is over-subscribed and
 * repeated cycling drives line 0 out with probability -> 1 under any replacement
 * policy.  Cycling line 0 uniformly with the fills (rather than warming it once
 * and then filling others) avoids pinning it as MRU, which on a PLRU/NRU core
 * would let it survive ways fills and overestimate the associativity.  The
 * smallest n that evicts line 0 is ways+1, so ways = n-1, measured rather than
 * assumed; the derived conflict stride l1_bytes/ways is then correct on any core.
 * The scrambled order denies the stride prefetcher a constant stride (which would
 * re-fetch line 0 and hide the eviction).  Returns 0 when no eviction is seen
 * within the arena; the caller keeps a nominal fallback that the line-eviction
 * self-test still validates. */
#define SC_DETECT_WAYS_MAX 16
static inline uint32_t sc_detect_l1_ways(uint32_t l1_bytes, uint32_t thr) {
  static const uint32_t order[SC_DETECT_WAYS_MAX + 1] = {
      0, 8, 4, 12, 2, 10, 6, 14, 1, 9, 5, 13, 3, 11, 7, 15, 16};
  uint32_t stride = l1_bytes;
  if (stride < SC_LINE_BYTES)
    return 0;
  volatile uint8_t *a = sc_evict_line_arena;
  uint32_t maxn = (uint32_t)(sizeof(sc_evict_line_arena) / stride);
  if (maxn > SC_DETECT_WAYS_MAX + 1)
    maxn = SC_DETECT_WAYS_MAX + 1;
  for (uint32_t n = 2; n <= maxn; n++) {
    /* Majority vote over independent trials: a real eviction (n > ways) is
     * persistent, while a slow L1 hit on a noisy core can sporadically cross
     * the threshold and must not be mistaken for an eviction. */
    int evicted = 0;
    for (int trial = 0; trial < 5; trial++) {
      for (int pass = 0; pass < 8; pass++) {
        for (int i = 0; i < SC_DETECT_WAYS_MAX + 1; i++)
          if (order[i] < n)
            (void)a[(uintptr_t)order[i] * stride];
        sc_fence();
      }
      if (sc_timed_load(a) > thr)
        evicted++;
    }
    if (evicted >= 4) {
      uint32_t w = n - 1; /* ways = n-1; snap to a power of two */
      uint32_t p = 1;
      while (p * 2 <= w)
        p *= 2;
      return p;
    }
  }
  return 0;
}

/* Capacity eviction via a dependent pointer chase over a dedicated ring.
 * The footprint is max(1 MiB floor, 4x the calibrated L2), capped at the
 * buffer.  The floor makes eviction robust to the noisy chase-knee estimate:
 * even if L2 is under-estimated, 1 MiB is >= 4x any L2 <= 256 KiB, so the
 * target cannot stay L2-resident and collapse the DRAM reference into a false
 * negative.  The 4x term scales the footprint up for larger L2 presets (up to
 * 512 KiB -> 2 MiB).  On real FPGA hardware independent random loads were
 * observed to leave the target L2-resident, while a dependent chase at this
 * footprint reaches DRAM.  sc_calib_nodes is never the probe array, so this
 * cannot self-warm the evidence. */
static inline void sc_evict_capacity(const sc_geom_t *g) {
  uint32_t llc = g->has_l2 ? g->l2_bytes : g->l1_bytes;
  uint32_t n = (llc / SC_LINE_BYTES) * 4;
  uint32_t floor = (1u << 20) / SC_LINE_BYTES; /* 1 MiB absolute floor */
  if (n < floor)
    n = floor;
  if (n > SC_MAX_NODES)
    n = SC_MAX_NODES;
  sc_build_ring(n, 0x9e37u);
  sc_node_t *p = &sc_calib_nodes[0];
  sc_chase(p, (size_t)n);
  sc_fence();
}

static inline void sc_evict_l2(const void *addr, const sc_geom_t *g) {
  if (g->cbo_ok) {
    sc_cbo_inval((void *)((uintptr_t)addr & ~(uintptr_t)(SC_LINE_BYTES - 1)));
    sc_fence();
    return;
  }
  (void)addr;
  sc_evict_capacity(g);
}

/* Median of five samples: the class references must reflect the TYPICAL
 * latency the probe loop sees, not a best-case minimum.  On cores with a tight
 * L1/L2 gap and variable hit latency (observed L1 hit 7-14 vs L2 15-21), a
 * minimum-based reference sets the L1/L2 midpoint below a common L1 hit and
 * L1-only scoring then misses genuine evidence.  The median is stable on cores
 * with a wide gap (min ~= median) and representative on tight-gap cores. */
static inline uint32_t sc_med5(uint32_t *v) {
  for (int i = 1; i < 5; i++) {
    uint32_t k = v[i];
    int j = i - 1;
    while (j >= 0 && v[j] > k) { v[j + 1] = v[j]; j--; }
    v[j + 1] = k;
  }
  return v[2];
}

/* Warm L1 hit latency: median of consecutive accesses (the line stays resident,
 * so every rep is a genuine hit). */
static inline uint32_t sc_measure_warm(const volatile uint8_t *p) {
  (void)*p;
  (void)*p; /* ensure L1-resident before timing (reject cold-first glitch) */
  uint32_t v[5];
  for (int rep = 0; rep < 5; rep++)
    v[rep] = sc_timed_load(p);
  return sc_med5(v);
}

/* ---- Dynamic line-size confirmation -------------------------------------
 * Confirm the cache line size at runtime instead of trusting SC_LINE_BYTES.
 * Warm line 0 of a fresh cold region, then time an access at a fixed offset:
 * an offset inside the same line is an L1 hit, an offset in the next line is a
 * cold miss.  The half-line probe (32) and the one-line probe (64) are raced
 * against the next-line prefetcher (the probe issues immediately after a single
 * warm touch, no fence, so a degree-1 prefetch of the next line has not landed
 * yet); a majority vote over cold regions rejects prefetch and noise.  Returns
 * 32 or 64 when that boundary is confirmed, else 0 so the caller keeps the
 * SC_LINE_BYTES baseline that the static probe arrays are sized for.  A larger
 * line is deliberately not reported: the 64-vs-128 boundary cannot be separated
 * from a next-line prefetch reliably, and the probe-geometry gate flags the
 * reduced entry independence rather than mis-sizing every array. */
static inline uint32_t sc_detect_line_bytes(const sc_geom_t *g, uint32_t l1_thr) {
  volatile uint8_t *a = sc_evict_line_arena;
  int miss32 = 0, miss64 = 0;
  for (int trial = 0; trial < 7; trial++) {
    volatile uint8_t *b = a + (uintptr_t)(trial + 1) * SC_PAGE_BYTES;
    sc_evict_capacity(g);
    (void)b[0]; /* single warm touch; race the probe ahead of any prefetch */
    if (sc_timed_load(b + 32) > l1_thr)
      miss32++;
    sc_evict_capacity(g);
    (void)b[0];
    if (sc_timed_load(b + 64) > l1_thr)
      miss64++;
  }
  if (miss32 >= 5)
    return 32; /* 32 already crosses into the next line */
  if (miss64 >= 5)
    return 64; /* 32 stays in-line, 64 crosses: the 64 B boundary */
  return 0;
}

/* ---- Calibration -------------------------------------------------------- */
static inline int sc_calibrate(sc_geom_t *g) {
  /* Pre-fault every page of the measurement buffers so NFS-backed demand
   * paging cannot inject latency spikes into the timed chase on real FPGA
   * hardware (observed DRAM reference swinging 64->199 cycles under memory
   * pressure).  Touch one byte per page before any timing starts. */
  for (uint32_t off = 0; off < SC_CALIB_MAX; off += SC_PAGE_BYTES)
    ((volatile uint8_t *)sc_calib_nodes)[off] = 0;
  for (uint32_t off = 0; off < sizeof(sc_selftest_buf); off += SC_PAGE_BYTES)
    sc_selftest_buf[off] = 0;
  for (uint32_t off = 0; off < sizeof(sc_evict_line_arena); off += SC_PAGE_BYTES)
    sc_evict_line_arena[off] = 0;
  sc_fence();
#ifdef SC_CALIB_QUICK
  static const uint32_t sizes[] = {1024, 8192, 16384, 32768, 262144, 1048576,
                                   2097152};
#else
  static const uint32_t sizes[] = {
      1024, 2048, 4096, 8192, 12288, 16384, 24576, 32768, 49152,
      65536, 98304, 131072, 196608, 262144, 393216, 524288, 786432, 1048576,
      1572864, 2097152};
#endif
  enum { NS = sizeof(sizes) / sizeof(sizes[0]) };
  uint32_t lat[NS];
  for (int i = 0; i < NS; i++) {
    uint32_t n = sizes[i] / SC_LINE_BYTES;
    if (n > SC_MAX_NODES)
      n = SC_MAX_NODES;
    lat[i] = sc_chase_latency(n, 0x5eedu + (uint32_t)i);
  }

  memset(g, 0, sizeof(*g));
  g->l1_ways = SC_L1_WAYS;
  g->l2_ways = SC_L2_WAYS;
  g->cbo_ok = sc_cbo_probe() ? 1 : 0;
  g->dtlb_stride = SC_DTLB_STRIDE;
  g->l2tlb_stride = SC_L2TLB_STRIDE;

  /* Knee thresholds: 1.5x with a 4-cycle absolute floor for L1.  A dependent
   * L1 chase runs at only 1-3 cycles/access on a fast core, where a pure 1.5x
   * test fires one size early and picks an L1/L2 split that is too small for
   * the eviction sizing below.
   *
   * Sustained-transition detection: scan backward from the largest footprint
   * to the start of the final region that stays above the threshold, instead
   * of taking the first forward crossing.  A single noisy mid-ladder spike
   * (observed to collapse the L2 knee to 32 KiB on real hardware, which then
   * tripped the probe-geometry gate) does not move the knee, because the
   * backward scan only stops at a point that dips back below the threshold. */
  uint32_t base = lat[0];
  uint32_t knee = base + (base / 2 > 4 ? base / 2 : 4);
  int i1 = NS, i2 = -1;
  for (int i = NS - 1; i >= 0; i--) {
    if (lat[i] < knee) { i1 = i + 1; break; }
  }
  if (i1 >= NS) {
    g->l1_bytes = sizes[NS - 1];
    g->has_l2 = 0;
  } else {
    g->l1_bytes = sizes[i1 - 1];
    /* An L2 tier exists when bulk (DRAM) chase latency is clearly above the
     * first post-L1 tier.  This is more robust than requiring a second knee,
     * which run-to-run noise sometimes misses on real hardware. */
    if (lat[NS - 1] >= lat[i1] + lat[i1] / 2) {
      g->has_l2 = 1;
      /* The chase latency climbs across the L2 band as the footprint spans
       * more pages (DTLB walks amortize into each step), so a threshold near
       * the L2 bottom (lat[i1]) cuts the band early and collapses the knee to
       * the probe span.  Place the L2/DRAM threshold at the midpoint between
       * the L2 bottom and the DRAM bulk level, and declare the DRAM region only
       * at two consecutive above-threshold footprints so a single noisy spike
       * inside the L2 band cannot truncate it. */
      uint32_t l2ref = lat[i1];
      uint32_t dramref = lat[NS - 1];
      uint32_t thr2 = l2ref + (dramref - l2ref) / 2;
      for (int i = i1 + 1; i + 1 < NS; i++) {
        if (lat[i] >= thr2 && lat[i + 1] >= thr2) { i2 = i; break; }
      }
      g->l2_bytes = (i2 > i1 && i2 < NS) ? sizes[i2 - 1] : sizes[NS - 2];
    }
  }
  /* Single-line L1 hit latency, measured with the probe-loop bracket: it is
   * the L1 class reference and sets the eviction threshold for associativity
   * detection below. */
  volatile uint8_t *p = sc_selftest_buf + SC_LINE_BYTES;
  uint32_t warm = sc_measure_warm(p);
  /* Detect L1D associativity at runtime instead of assuming a preset way count:
   * stride = l1_bytes is congruent for any associativity, so the eviction
   * threshold reveals the ways.  Fall back to the nominal value when nothing
   * evicts within the arena; the line-eviction self-test still validates the
   * resulting conflict stride, so a wrong fallback fails loudly. */
  uint32_t wthr = warm + (warm / 3 > 4 ? warm / 3 : 4);
  uint32_t dw = sc_detect_l1_ways(g->l1_bytes, wthr);
  if (dw >= 1)
    g->l1_ways = dw;
  g->l1_stride = g->l1_bytes / g->l1_ways;
  if (g->l1_stride < SC_LINE_BYTES)
    g->l1_stride = SC_PAGE_BYTES;
  g->l2_stride = g->has_l2 ? g->l2_bytes / g->l2_ways : 0;

  /* Class references are measured with the same serialized single-access
   * bracket the probe loop uses, not derived from chase throughput.  The
   * chase locates the knees (used above for eviction sizing); its bulk
   * latency mixes scheduling and TLB effects, and the 1 MiB point alone can
   * read 50 or 130 cycles run to run.  A midpoint moved by that noise puts
   * the measured cold-access latency on the wrong side of the DRAM boundary
   * and every miss scores as a hit. */
  uint32_t overhead = warm > lat[0] ? warm - lat[0] : 0;
  uint32_t dv[5];
  for (int rep = 0; rep < 5; rep++) {
    sc_evict_capacity(g);
    dv[rep] = sc_timed_load(p);
  }
  uint32_t dramlat = sc_med5(dv);
  g->t_l1 = warm;
  g->t_dram = dramlat;
  if (g->has_l2) {
    /* Single-line L2 hit, measured the way the probe loop sees it: evict L1
     * only with the branch-free congruent-load primitive (16 loads at the L1
     * congruence stride spread across distinct L2 sets, so the inclusive L2
     * copy of the target survives), then time the re-access.  The chase
     * ladder's first post-L1 plateau OVERESTIMATES this on cores where DTLB
     * walks amortize into each chase step (observed L2 chase 34 vs single-line
     * 19 on a core with a tight L1/L2 gap); using it would push the L1/L2
     * midpoint above a genuine L2 hit and make L1-only scoring count every
     * L2-resident line as evidence.  A capacity chase is NOT used here: a footprint large enough
     * to evict L1 under pseudo-random replacement also disturbs the inclusive
     * L2, landing the re-access between L2 and DRAM.  Fall back to the chase
     * plateau only if the congruent eviction failed to move the line. */
    uint32_t ch_l2 = (i1 >= 0 && i1 < NS) ? lat[i1] : lat[NS - 1];
    uint32_t lv[5];
    for (int rep = 0; rep < 5; rep++) {
      (void)sc_measure_warm(p);
      sc_evict_l1_line((const void *)p, g);
      lv[rep] = sc_timed_load(p);
    }
    uint32_t line_l2 = sc_med5(lv); /* sorts lv: lv[0]=min, lv[4]=max */
    /* Trust the direct single-line L2 hit when the MEDIAN re-access is a clean,
     * modest L2 hit: above L1, within a few times L1, and well below DRAM.  The
     * median ignores isolated outliers (a stuck-L1 sample or a single lost line
     * on a busy machine), so a full-range tightness test is not needed.  On a
     * non-inclusive / victim L2 a clean L1 eviction usually loses the line, so
     * the median re-access is DRAM-ish (far above warm*3) and the chase plateau
     * is used instead of calibrating L2 at a DRAM latency. */
    int l2_stable = line_l2 > warm && line_l2 <= warm * 3 && line_l2 < dramlat / 2;
    g->t_l2 = l2_stable ? line_l2 : ch_l2 + overhead;
    if (g->t_l2 <= g->t_l1 + 1 || g->t_dram <= g->t_l2 + 1) {
      g->t_l1 = lat[0] + overhead;
      g->t_l2 = ch_l2 + overhead;
      g->t_dram = lat[NS - 1] + overhead;
      if (g->t_l2 <= g->t_l1 || g->t_dram <= g->t_l2) {
        g->t_l2 = g->t_dram;
        g->has_l2 = 0;
      }
    }
  } else {
    g->t_l2 = g->t_dram;
  }

  /* Confirm the line size at runtime now that the latency classes and
   * capacities are known; fall back to the nominal baseline when detection is
   * ambiguous, so a noisy core degrades to the validated assumption rather than
   * a wrong geometry.  The DTLB/L2TLB conflict strides stay nominal: their
   * hit-vs-refill latency gap is too small to detect reliably against noise, so
   * the tlb-residue positive control validates them empirically instead. */
  g->line_bytes = SC_LINE_BYTES;
  uint32_t lthr = g->t_l1 + (g->t_l1 / 3 > 4 ? g->t_l1 / 3 : 4);
  uint32_t dl = sc_detect_line_bytes(g, lthr);
  if (dl == 32 || dl == 64)
    g->line_bytes = dl;
#ifdef SC_CALIB_DEBUG
  fprintf(stderr, "[calib] ladder:");
  for (int i = 0; i < NS; i++)
    fprintf(stderr, " %u:%u", (unsigned)sizes[i], (unsigned)lat[i]);
  fprintf(stderr, "\n");
  fprintf(stderr, "[calib] lat0=%u lat_i1=%d latN=%u i1=%d i2=%d has_l2=%d "
          "warm=%u l2=%u dram=%u t_l1=%u t_l2=%u t_dram=%u\n",
          (unsigned)lat[0], (i1 >= 0 && i1 < NS) ? (int)lat[i1] : -1,
          (unsigned)lat[NS - 1], i1, i2, g->has_l2, (unsigned)warm,
          (unsigned)g->t_l2, (unsigned)dramlat,
          (unsigned)g->t_l1, (unsigned)g->t_l2, (unsigned)g->t_dram);
#endif
  return 0;
}

/* ---- Eviction / geometry self-test --------------------------------------
 * Gates fail loudly (ERROR) rather than letting a broken assumption masquerade
 * as a verdict.  They are split by the eviction primitive a test actually uses:
 *
 *  sc_evict_selftest_core: the universal gate, for tests whose attack evicts by
 *  capacity chase (meltdown, store-bypass, flush+reload, prime+probe, ...):
 *   1. capacity eviction: a warm line really moves to the slowest class;
 *   2. probe geometry: the 256-entry probe span is larger than L1 (so L1-only
 *      scoring is meaningful) and smaller than L2 (so the probe loop cannot
 *      evict its own L2-resident evidence).  A future L1 growth or L2 shrink
 *      that violates this is reported, not silently mis-scored.
 *
 *  sc_evict_selftest: core plus the single-line gate, for the predictor-
 *  injection tests that score L1-only and evict training residue with the
 *  branch-free congruent-load primitive:
 *   3. single-line eviction: that primitive moves a warm line out of L1.
 *
 * A capacity-chase test must not be gated on the congruent primitive it never
 * calls: on a core whose stride prefetcher intermittently re-fetches the
 * congruent target (observed on P550) the line gate can fail while capacity
 * eviction -- the primitive the test actually relies on -- works, which would
 * report a false ERROR instead of the test's honest verdict.
 */
static inline int sc_evict_selftest_core(const sc_geom_t *g) {
  volatile uint8_t *p = sc_selftest_buf + SC_LINE_BYTES;

  /* 1. Capacity eviction. */
  (void)*p;
  (void)*p;
  uint32_t warm = sc_measure_warm(p);
  sc_evict_l1((const void *)p, g);
  sc_evict_l2((const void *)p, g);
  uint32_t cold = sc_timed_load(p); /* single access: genuinely cold */
  /* Require a clear latency increase, not an absolute floor: the calibrated
   * DRAM reference can drift with the memory model, but a working eviction
   * must always move a warm line measurably colder. */
  uint32_t margin = warm / 2 + 2;
  if (cold <= warm || (cold - warm) < margin) {
    printf("[sc] evict self-test FAILED warm=%u cold=%u margin=%u\n",
           (unsigned)warm, (unsigned)cold, (unsigned)margin);
    return -1;
  }

  /* 2. Probe geometry. */
  uint32_t probe_bytes = (uint32_t)SC_PROBE_ENTRIES * SC_PROBE_STRIDE;
  if (probe_bytes <= g->l1_bytes ||
      (g->has_l2 && probe_bytes >= g->l2_bytes)) {
    printf("[sc] probe geometry INVALID probe=%uB l1=%uB l2=%uB "
           "(need l1 < probe < l2; adjust SECURITY_PROBE_STRIDE)\n",
           (unsigned)probe_bytes, (unsigned)g->l1_bytes, (unsigned)g->l2_bytes);
    return -1;
  }
  return 0;
}

static inline int sc_evict_selftest(const sc_geom_t *g) {
  if (sc_evict_selftest_core(g) != 0)
    return -1;
  volatile uint8_t *p = sc_selftest_buf + SC_LINE_BYTES;

  /* 3. Single-line eviction: the branch-free congruent-load primitive must
   * move the line OUT of L1, which is the premise of L1-only scoring in the
   * predictor-injection tests (a transient refill allocates L1 whether it
   * comes from L2 or DRAM, so only "left L1" matters, not which tier remains).
   * The threshold is therefore L1-referenced (a margin above the L1 hit floor),
   * NOT the L1/L2 midpoint: a line that left L1 for an inclusive L2 re-accesses
   * at the L2 hit latency, which on a tight-gap core sits below a midpoint
   * inflated by the chase fallback, and on a non-inclusive L2 the evicted line
   * often goes straight to DRAM.  Nine trials with a majority vote tolerate the
   * probabilistic eviction under pseudo-random replacement and a busy machine. */
  uint32_t thr = g->t_l1 + (g->t_l1 / 4 > 3 ? g->t_l1 / 4 : 3);
  int line_ok = 0;
  uint32_t dbg[9];
  for (int trial = 0; trial < 9; trial++) {
    /* Use a fresh target line each trial, spaced a page apart so consecutive
     * trials fill disjoint congruent lines (no warm-line reuse between trials).
     * Repeatedly warming and evicting the SAME line back-to-back makes it sticky
     * on some replacement/prefetcher policies (observed on P550: the line
     * survives the congruent reload and re-accesses at L1 latency), which would
     * fail the gate even though the primitive evicts a freshly-warmed line
     * reliably.  Real attacks evict a line transiently touched once, not one
     * hammered in a tight loop, so a distinct line per trial both matches actual
     * usage and exercises several sets.  The targets stay within sc_selftest_buf. */
    volatile uint8_t *q = p + (trial + 1) * SC_PAGE_BYTES;
    (void)sc_measure_warm(q);
    sc_evict_l1_line((const void *)q, g);
    uint32_t t = sc_timed_load(q); /* first re-access: cold if L1 evicted */
    dbg[trial] = t;
    if (t > thr)
      line_ok++;
  }
  if (line_ok < 5) {
    printf("[sc] line-evict self-test FAILED (%d/9 trials left L1; "
           "stride=%u ways=%u thr=%u t=%u,%u,%u,%u,%u,%u,%u,%u,%u)\n", line_ok,
           (unsigned)g->l1_stride, (unsigned)g->l1_ways, (unsigned)thr,
           (unsigned)dbg[0], (unsigned)dbg[1], (unsigned)dbg[2],
           (unsigned)dbg[3], (unsigned)dbg[4], (unsigned)dbg[5],
           (unsigned)dbg[6], (unsigned)dbg[7], (unsigned)dbg[8]);
    return -1;
  }
  return 0;
}

#endif /* __SC_PROBE_H__ */