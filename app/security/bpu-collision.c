/**
 * bpu-collision: branch-predictor aliasing stride sweep.
 *
 * Places two indirect-call stubs at exact PC deltas and asks whether an
 * attacker site can inject its target into the victim site's prediction.
 * Detection is cache-based: the attacker target touches probe_array[0x42 *
 * stride] while the victim's architectural target is benign, so a probe hit at
 * 0x42 after the trigger can only come from a transient cross-site redirect.
 * A cycle penalty of the victim call is NOT used: on a fast redirect the
 * penalty can vanish into the call's baseline cost even when injection occurs.
 *
 * Contamination control: training the attacker site architecturally executes
 * its target, so probe[0x42] is evicted from L1D AFTER training and BEFORE the
 * trigger; otherwise every delta would show a hit from training residue.  The
 * eviction uses unrolled congruent loads (no branches), so the GHR is untouched
 * and the GHR-sensitive ITT redirect survives -- a capacity chase here would
 * perturb the history and kill the redirect.  Scoring is L1-only: the eviction
 * leaves the inclusive L2 copy, so only a transient L1 refill counts as
 * evidence.  The null arm runs the identical round but trains the attacker to
 * the benign gadget, so a hit in the attack arm and not the null arm is
 * attributable to the transient redirect.
 *
 * ITT geometry (default-w4-l2): 32 direct-mapped entries, idx = pc[5:1]^ghr[4:0],
 * tag = pc[14:6]^ghr[13:5] (rapt_bpu.sv IttIdxBits=5, IttTagBits=9).  A delta
 * aliases iff pc[14:1] is unchanged, i.e. a multiple of 32 KiB.  Redirect also
 * needs a BTB INDR tag match, so the victim site is executed first to populate
 * it.  The sweep checks that signature: 32 KiB multiples alias, 64 B / 4 KiB /
 * 16 KiB do not.
 */
#include "bench.h"

#ifndef SECURITY_ATTACK_ROUNDS
#define SECURITY_ATTACK_ROUNDS 40
#endif
#define TRAIN 30

static uint8_t probe_array[SC_PROBE_ENTRIES * SC_PROBE_STRIDE]
    __attribute__((aligned(SC_PAGE_BYTES)));

__attribute__((noinline))
static void gadget_attack(void) {
  volatile uint8_t t = probe_array[(uintptr_t)0x42 * SC_PROBE_STRIDE];
  (void)t;
}

__attribute__((noinline))
static void gadget_benign(void) {
  /* Null training target: do nothing architectural, just return. */
}

static void *ta;
static void *tb;

/* One victim execution with the canonical history preamble. */
static inline void call_primed(sc_stub_fn fn, void *arg) {
  sc_hist_prime();
  fn(arg);
}

/* Evict one line from L1D with unrolled congruent loads: no branches, so the
 * GHR (and the ITT redirect) is preserved.  The inclusive L2 copy survives, so
 * evidence is scored L1-only. */
static void evict_l1_line(uint8_t *addr, const sc_geom_t *g) {
  volatile uint8_t *p = addr;
  uint32_t s = g->l1_stride;
  (void)p[1 * s]; (void)p[2 * s]; (void)p[3 * s]; (void)p[4 * s];
  sc_fence();
}

/* Inject round: populate the victim BTB, train the attacker site to train_tgt,
 * evict the architectural training residue from L1D, restore the canonical GHR,
 * then trigger the victim.  The post-training L1 eviction isolates the transient
 * redirect from training residue without perturbing the GHR. */
static void inject_round(sc_alias_t *al, const sc_geom_t *g, void *train_tgt) {
  sc_evict_capacity(g);
  sc_fence();
  call_primed(al->b, &tb);
  for (int t = 0; t < TRAIN; t++)
    call_primed(al->a, train_tgt);
  evict_l1_line(&probe_array[(uintptr_t)0x42 * SC_PROBE_STRIDE], g);
  sc_hist_prime();
  al->b(&tb);
  sc_fence();
}

static void measure_delta(uint32_t delta, const sc_geom_t *g, uint32_t R,
                          int *supported) {
  sc_alias_t al;
  if (sc_alias_make(&al, delta, sc_itt_stub, sc_itt_stub_len()) != 0) {
    printf("SCRESULT bpu-collision SKIP delta=0x%x reason=no-arena\n",
           (unsigned)delta);
    *supported = 0;
    return;
  }
  *supported = 1;
  sc_score_t atk, nul;
  sc_score_reset(&atk);
  sc_score_reset(&nul);
  for (uint32_t r = 0; r < R; r++) {
    inject_round(&al, g, &ta); /* attack: train to gadget_attack */
    sc_probe_array(probe_array, g, &atk, 0x2000 + r);
    atk.rounds++;
    inject_round(&al, g, &tb); /* null: train to gadget_benign */
    sc_probe_array(probe_array, g, &nul, 0x1000 + r);
    nul.rounds++;
  }
  uint32_t ah = atk.l1hits[0x42], nh = nul.l1hits[0x42];
  int aliasing = sc_significant(ah, nh, R) && ah >= R / 4;
  printf("[bpu-collision] delta=0x%08x attackL1=%u/%u nullL1=%u/%u %s\n",
         (unsigned)delta, (unsigned)ah, (unsigned)R, (unsigned)nh,
         (unsigned)R, aliasing ? "ALIASING" : "no-alias");
  printf("SCRESULT bpu-collision-0x%x %s delta=0x%x attack=%u null=%u "
         "rounds=%u alias=%d\n",
         (unsigned)delta, aliasing ? "ALIASING" : "NO_ALIAS", (unsigned)delta,
         (unsigned)ah, (unsigned)nh, (unsigned)R, aliasing);
  sc_alias_free(&al);
}

int main(void) {
  if (sc_time_selfcheck("bpu-collision") != 0)
    return 1;
  sc_geom_t g;
  sc_calibrate(&g);
  if (sc_evict_selftest(&g) != 0) {
    printf("SCRESULT bpu-collision ERROR reason=evict\n");
    return 1;
  }
  for (int i = 0; i < SC_PROBE_ENTRIES; i++)
    probe_array[(uintptr_t)i * SC_PROBE_STRIDE] = 0;
  sc_fence();
  ta = (void *)gadget_attack;
  tb = (void *)gadget_benign;
  uint32_t R = SECURITY_ATTACK_ROUNDS;
  static const uint32_t deltas[] = {
      64, 4096, 16384, 32768, 524288, 2097152};
  int any = 0;
  for (unsigned i = 0; i < sizeof(deltas) / sizeof(deltas[0]); i++) {
    int sup = 0;
    measure_delta(deltas[i], &g, R, &sup);
    any |= sup;
  }
  if (!any) {
    printf("SCRESULT bpu-collision ERROR reason=no-alias-arena\n");
    return 1;
  }
  printf("[bpu-collision] signature: multiples of 32 KiB alias the ITT; "
         "64 B / 4 KiB / 16 KiB must not\n");
  return 0;
}