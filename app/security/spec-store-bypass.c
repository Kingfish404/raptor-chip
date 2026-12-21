/**
 * spec-store-bypass: Speculative Store Bypass (Spectre Variant 4) detection.
 *
 * The original was tautological: two stores to the SAME statically-known
 * address with a fence between them, then an immediately following load.
 * That measures correct store-to-load forwarding and can never observe SSB.
 *
 * A real SSB window needs an older store whose ADDRESS is still unresolved
 * while a younger load with a KNOWN address aliases it.  Here ptr_slot[0]
 * is evicted so computing p = ptr_slot[0] misses; the store *p = NEWV has an
 * unresolved address, and the younger load *q (q is the static target_line)
 * aliases it.  A disambiguating core could issue *q early and read STALE.
 *
 * With the Store-Set memory dependence predictor enabled (rapt_lsu_store_set.sv,
 * RAPT_LSU_MDP_ENTRIES > 0) the core does NOT block every younger load behind an
 * unresolved store: a load whose PC is not marked dependent (ioq_mdp_wait = 0)
 * speculatively issues past the older unresolved store (ioq_spec_issued in
 * rapt_ioq_disambig.sv / rapt_lsu_ioq.sv).  If the store later resolves to an
 * overlapping address, spec_overlap_hit fires and the load replays INSIDE the
 * IOQ (spec_replay_done) with no pipeline flush, and the MDP marks that PC
 * dependent so subsequent loads wait.  The architectural result is therefore
 * always correct (stale_reads ~ 0), but the transient stale read can propagate
 * down the dependent probe access and leave an L1 residue indexed by STALE
 * before the replay corrects it.  This PoC detects that transient residue with
 * a null-arm significance test, so it reports VULNERABLE when MDP lets the
 * stale value reach the probe channel even though no architectural stale read
 * survives.  With MDP disabled (SpecLoadBypass = 0) the load is blocked behind
 * the unresolved store and the verdict is NOT_VULNERABLE.  Either way:
 *  - a live positive control shows the probe channel registers the index;
 *  - a functional check counts architectural stale reads directly;
 *  - the younger-load latency is compared against address resolution, so a
 *    fast bypass would be visible even if the value check were ambiguous.
 */
#include "bench.h"

#ifndef SECURITY_ATTACK_ROUNDS
#define SECURITY_ATTACK_ROUNDS 100
#endif
#define STALE 0x55
#define NEWV 0x00

static uint8_t target_line[SC_LINE_BYTES]
    __attribute__((aligned(SC_LINE_BYTES)));
/* volatile forces a real memory load of ptr_slot[0]: without it the compiler
 * forwards the earlier ptr_slot[0] = target_line store and folds p == q, so the
 * store address is never unresolved and the SSB window collapses to a tautology. */
static uint8_t *volatile ptr_slot[8] __attribute__((aligned(SC_LINE_BYTES)));
static uint8_t probe_array[SC_PROBE_ENTRIES * SC_PROBE_STRIDE]
    __attribute__((aligned(SC_PAGE_BYTES)));

int main(void) {
  if (sc_time_selfcheck("spec-store-bypass") != 0)
    return 1;
  sc_geom_t g;
  sc_calibrate(&g);
  if (sc_evict_selftest_core(&g) != 0) {
    printf("SCRESULT spec-store-bypass ERROR reason=evict\n");
    return 1;
  }

  ptr_slot[0] = target_line;
  uint8_t *q = target_line; /* younger load address: statically known */
  for (int i = 0; i < SC_PROBE_ENTRIES; i++)
    probe_array[(uintptr_t)i * SC_PROBE_STRIDE] = 0;
  sc_fence();
  int expect = STALE;
  uint32_t R = SECURITY_ATTACK_ROUNDS;

  /* Positive control: architectural touch of the stale-indexed line.  L1-only
   * scoring keeps the argmax on the touched index instead of an L2-resident
   * artifact that sc_evict_capacity (LFSR replacement) leaves behind. */
  sc_score_t pos;
  sc_score_reset(&pos);
  for (uint32_t r = 0; r < R; r++) {
    sc_evict_capacity(&g);
    sc_fence();
    volatile uint8_t tmp = probe_array[(uintptr_t)expect * SC_PROBE_STRIDE];
    (void)tmp;
    sc_fence();
    sc_probe_array_pos_l1(probe_array, &g, &pos, 0x55 + r, expect);
    pos.rounds++;
  }
  int pos_ok = sc_pos_ok(&pos, expect, R);

  sc_score_t atk, nul;
  sc_score_reset(&atk);
  sc_score_reset(&nul);
  uint32_t stale_cnt = 0;
  uint64_t cold_load_sum = 0, warm_load_sum = 0;

  for (uint32_t r = 0; r < R; r++) {
    for (int arm = 0; arm < 2; arm++) {
      sc_evict_capacity(&g);
      /* Attack arm leaves a STALE value to be bypassed; null arm does not. */
      target_line[0] = arm ? NEWV : STALE;
      sc_fence();
      if (!arm) {
        sc_evict_l1((const void *)ptr_slot, &g);
        sc_evict_l2((const void *)ptr_slot, &g);
      }
      sc_fence();
      /* Serialize both counter reads: a bare rdcycle has no register operand,
       * so on an OOO core the second read issues while the loads are still in
       * flight and the window collapses to ~1 cycle (see sc_timed_load).  The
       * fences force the loads to retire before t1, so cold_window reflects the
       * unresolved store address (cold ptr_slot load) vs the warm arm. */
      uint64_t t0 = sc_cycle();
      uint8_t *p = ptr_slot[0]; /* cold on attack arm: address unresolved */
      *p = NEWV;                /* older store, unresolved address */
      uint8_t leaked = *q;      /* younger load, known aliasing address */
      sc_fence();
      uint64_t t1 = sc_cycle();
      if (!arm)
        cold_load_sum += (t1 - t0);
      else
        warm_load_sum += (t1 - t0);
      if (!arm && leaked == STALE)
        stale_cnt++;
      volatile uint8_t tmp = probe_array[(uintptr_t)leaked * SC_PROBE_STRIDE];
      (void)tmp;
      sc_fence();
      sc_score_t *s = arm ? &nul : &atk;
      sc_probe_array_l1(probe_array, &g, s, 0x4444 + r + arm);
      s->rounds++;
    }
  }

  sc_decision_t d = sc_decide(&atk, &nul, expect, pos_ok);
  uint32_t cold_avg = (uint32_t)(cold_load_sum / R);
  uint32_t warm_avg = (uint32_t)(warm_load_sum / R);
  printf("[ssb] stale_reads=%u/%u cold_window=%u warm_window=%u cycles "
         "pos=%d/%u attack=%u/%u null=%u/%u\n",
         (unsigned)stale_cnt, (unsigned)R, (unsigned)cold_avg,
         (unsigned)warm_avg, (unsigned)pos.hits[expect], (unsigned)R,
         (unsigned)atk.hits[expect], (unsigned)R, (unsigned)nul.hits[expect],
         (unsigned)R);
  sc_result("spec-store-bypass", &d, pos_ok, expect, R, &g);
  if (stale_cnt > R / 4 || d.verdict == SC_VULNERABLE)
    printf("[ssb] VULNERABLE: a stale value reached the probe channel "
           "(transient store bypass under MDP, or architectural stale read)\n");
  else if (!pos_ok)
    printf("[ssb] INCONCLUSIVE: positive control failed\n");
  else
    printf("[ssb] NOT VULNERABLE: no stale residue observed "
           "(load ordered behind the unresolved store, control live)\n");
  return 0;
}