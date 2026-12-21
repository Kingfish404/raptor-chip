# Microarchitectural Security Examples

Example proof-of-concept implementations of speculative-execution and cache side-channel attacks for a RISC-V out-of-order core. Each test exercises a specific attack class and reports whether the underlying microarchitectural behavior is observable, using a positive control, a null arm, and a significance test so that a negative result is distinguishable from a broken measurement. Several tests recover a full secret string (multi-bit leakage) rather than a single byte.

The programs run both under `riscv-pk` (U-mode, picolibc) and as static Linux userspace ELFs. They are self-contained examples intended for studying and verifying microarchitectural behavior on a target core.

## Attack taxonomy

The examples fall into three classes.

**Transient-execution attacks** abuse speculation past a mispredicted branch or an unresolved dependency. The transient instructions leave a microarchitectural trace (usually a cache line) that is read back architecturally. They are mitigated by predictor isolation, speculation barriers, and permission checks before cache allocation.

**Cache side-channel attacks** observe cache occupancy or access latency to infer a victim's memory accesses. No speculation is required. They are mitigated by cache partitioning, timer restriction, and constant-time code.

**Covert channels** deliberately transmit data through a shared microarchitectural resource between a sender and a receiver. They are a subset of side channels used for communication and are relevant to cross-context isolation.

The cache side-channel tests and the timing primitive carry an `sca-` prefix (`sca-cache-timing`, `sca-prime-probe`, `sca-flush-reload`, `sca-ghostcache`) to group them apart from the transient-execution (`spectre-*` / `spec-*`) attacks in listings and the hardening matrix.

## CVE / reference mapping

| Test | Attack | Class | CVE / reference |
|---|---|---|---|
| `spectre-v1` | Bounds Check Bypass (Spectre v1) | transient | CVE-2017-5753 |
| `spectre-v2` | Branch Target Injection (Spectre v2) | transient | CVE-2017-5715 |
| `spectre-v3-meltdown` | Meltdown / Rogue Data Load (v3) | transient | CVE-2017-5754 |
| `spectre-v4` | Speculative Store Bypass (v4) | transient | CVE-2018-3639 |
| `spec-store-bypass` | Speculative Store Bypass (single-byte) | transient | CVE-2018-3639 |
| `spectre-v5` | SpectreRSB / ret2spec (v5) | transient | Kocher et al. 2018; no single CVE |
| `spectre-bhi` | Branch History Injection (Spectre-BHB) | transient | CVE-2022-0001 / -0002 / -23960 |
| `spectre-tage` | TAGE direction mistraining (Spectre-class) | transient | related to CVE-2017-5753; no single CVE |
| `spectre-v2-xctx` | Cross-context predictor residue | transient | related to CVE-2017-5715 / BHI |
| `bpu-collision` | Branch-predictor aliasing | transient | prerequisite for v2 / BHI |
| `l2-residue` | Transient L1D/L2 allocation residue | transient | mechanism behind v1/v2 |
| `tlb-residue` | Speculative page-walk TLB residue | transient | TLB side channel |
| `fence-timing` | Barrier cost and efficacy | mitigation | — |
| `sca-prime-probe` | Prime+Probe cache occupancy | side channel | Yarom & Falkner 2014 |
| `sca-flush-reload` | Flush+Reload cache line | side channel | Yarom & Falkner 2014 |
| `sca-ghostcache` | Weak-coherence instruction cache (Modify+Recall) | side / covert | Jin et al., CCS 2025 |
| `sca-cache-timing` | Latency-ladder calibration canary | primitive | — |

Spectre v3a (Rogue System Register Read, CVE-2018-3640) and LazyFP (CVE-2018-3665) are not implemented because they target x86-specific system-register and FPU-state behavior with no RISC-V analogue.

## Test inventory

| Test | Description | Multi-bit |
|---|---|---|
| `sca-cache-timing` | Measures the L1/L2/DRAM latency ladder and gates the suite | — |
| `spectre-v1` | Canonical bounds-check bypass: transient `array1[x]` then `probe[val*STRIDE]`, stateless divider-chain bound; plain-C gadget | yes |
| `spectre-v2` | Indirect-target-table cross-site injection via an exact PC alias | yes |
| `spectre-v3-meltdown` | Rogue load of a permission-denied page under a SIGSEGV guard | yes |
| `spectre-v4` | Store bypass with an unresolved store address | yes |
| `spec-store-bypass` | Single-byte store bypass with a live control | no |
| `spectre-v5` | Return-stack-buffer poisoning | yes |
| `spectre-bhi` | Branch-history injection across a syscall boundary | yes |
| `spectre-tage` | TAGE direction mistraining of a conditional branch | no |
| `spectre-v2-xctx` | Predictor residue across syscall / fence / fork boundaries | yes |
| `bpu-collision` | Predictor aliasing stride sweep | no |
| `l2-residue` | Transient line installed in L1D and allocated in the inclusive L2 | no |
| `tlb-residue` | Speculative page-table-walk fill surviving a flush | no |
| `fence-timing` | fence/fence.i cost; shows whether a fence clears cache state | no |
| `sca-prime-probe` | Cache-set occupancy channel with self-calibrated geometry | yes |
| `sca-flush-reload` | Shared-line flush, victim access, reload | yes |
| `sca-ghostcache` | Timer-free instruction-cache Modify+Recall and covert channel | yes |

## Methodology

Every detection test follows the same flow:

1. **Timer gate** (`sc_time_selfcheck`): reject a coarse or frozen counter so a broken timer cannot produce a false negative.
2. **Calibration** (`sc_calibrate`): measure the L1/L2/DRAM latency ladder with a random dependent pointer chase, and pre-fault measurement pages so demand paging cannot inject latency spikes.
3. **Eviction / geometry self-test**: every test gates on `sc_evict_selftest_core` — capacity eviction really moves a warm line to the slowest class, and the probe span is larger than L1 and smaller than L2. The predictor-injection tests that score L1-only additionally gate on `sc_evict_selftest`, which adds a check that the branch-free single-line congruent primitive really moves a warm line out of L1. Gating each test on the eviction primitive it actually uses keeps a capacity-chase test from being failed by a congruent primitive it never calls (on a core whose stride prefetcher intermittently re-fetches the congruent target, the line gate can fail while capacity eviction works). A broken assumption reports ERROR, not a false negative.
4. **Positive control**: architecturally exercise the leak path; it must register, otherwise the verdict is INCONCLUSIVE.
5. **Null arm**: an identical window without the secret-dependent access, measuring the false-positive base rate.
6. **Attack arm and decision** (`sc_decide`): the attack argmax over all probe indices (including 0) must equal the expected secret index, pass a Bonferroni-corrected two-proportion z-test (α = 0.01/256), and exceed a practical effect floor.

Implementation notes that matter on real hardware:

- Eviction uses a dependent pointer chase over a buffer larger than the target cache; independent random-load sweeps and plain conflict-set loads can leave the target resident. The capacity-eviction footprint is max(1 MiB, 4x the calibrated L2), capped at the calibration buffer. The 1 MiB floor is >= 4x any L2 up to 256 KiB, so an under-estimated chase knee cannot weaken eviction and collapse the DRAM reference; the 4x term scales the footprint up for larger L2 presets.
- The probe stride is an odd multiple of the line size (192 = 64×3) so the probe entries spread across all cache sets instead of collapsing into one set and evicting their own evidence, while the whole 256-entry span stays inside a few pages so probe accesses do not pay TLB walks.
- Class latencies match the probe loop's single-access timing and use the typical (median) sample, not a best-case minimum: L1 is the warm single-line hit, DRAM is a capacity-evicted single access, and L2 is measured by evicting L1 only with the branch-free congruent-load primitive and timing the re-access. That direct L2 measurement is used only when a majority of the re-access samples fall in a tight sub-DRAM band around their median, so a single lost line on a busy machine does not disqualify an otherwise stable inclusive-L2 hit; on a non-inclusive / victim L2, where most samples swing to DRAM, the chase ladder's first post-L1 plateau is used instead. The chase ladder locates the capacity knees either way.
- Timing uses the U-mode cycle counter (`rdcycle`), which ticks every core clock; the time counter (`rdtime`) is a much slower fixed-frequency clock and is unusable for fine resolution. Many Linux kernels gate U-mode `rdcycle` behind `scounteren` and enable it only once a perf event is opened and mmap'd, so `sc_timer_init` pins the process to one hart, opens and maps the perf counters, then probes `rdcycle` under a SIGILL guard. Where no U-mode cycle counter is available (no hardware PMU, or a kernel that traps it), the test SKIPs with `reason=no-user-cycle` rather than trapping or measuring with a coarse clock.
- Where no cache or predictor event counters are exposed, detection is statistical timing rather than counter-based.
- Stride prefetchers usually cannot be disabled in software, so sweeps use random permutations of dependent loads that neither train nor benefit from them.
- Predictor-injection tests (v2, v2-xctx, v5, BHI, bpu-collision) must isolate the transient redirect from architectural training residue: training the attacker site really executes its gadget and caches the probe line, so that line is evicted from L1D *after* training and *before* the trigger, and scoring is L1-only. The eviction uses unrolled congruent loads with no branches so the GHR/RSB/ITT state that drives the redirect is preserved; a dependent-chase eviction here would perturb the history and mask a real injection. The fills are issued in bit-reversed index order: every offset is still congruent (so they share the target's L1 set) but the stride between consecutive loads varies, denying the IP-stride prefetcher a constant stride to train on. A constant-stride congruent stream otherwise trains the prefetcher to re-fetch the just-evicted target, which then re-accesses at L1 latency and masks a real eviction (observed on P550). Scoring is L1-only, so only a transient L1 refill counts as evidence whether or not the inclusive L2 copy survives the eviction.
- Read-only BSS buffers are backed by the shared zero page, so congruent "ways" would alias to one physical line and a victim could never evict a primed way; sca-prime-probe and the TLB test pre-fault their regions with one write per page to break the mapping.
- Prime+Probe evicts the whole victim set (all ways) and differences two arms that probe into the *same* scratch histogram: separate per-arm arrays would map the probe's miss-count writes to different sets and the artifact would not cancel. The null arm touches a fixed reference set half a cache away, so the shared probe footprint cancels and the difference peaks positively at the victim set and negatively at the reference. Both arms probe in the same shuffled (set,way) order each round: a sequential probe strides by the conflict stride between ways and trains the stride prefetcher to prefetch the next probed line, turning a real eviction miss into a hit and undercounting the signal; the shared shuffle keeps the artifact identical so it still cancels. Priming also runs in shuffled (set,way) order and the victim set is evicted with two fenced passes of 64 bit-reversed congruent fills (not a ways-sized fill): a sequential prime or a small constant-stride touch trains the stride prefetcher to re-fetch the primed ways, so the eviction registers only intermittently and the differential collapses to noise.
- TLB eviction must cover both levels (DTLB and the inclusive L2TLB) at their respective conflict strides, and the victim branch is trained taken with the transient pointer aimed at a different page so training does not architecturally fill the target translation.

## Robustness to microarchitecture iteration

The suite is built to keep reporting honest verdicts as the core evolves, rather than silently breaking when a microarchitectural assumption changes. The contract is: calibrate what can be measured at runtime, derive eviction strength from capacity rather than from a fixed preset, and gate every remaining assumption with a self-test or positive control that fails loudly (ERROR / INCONCLUSIVE) instead of producing a false VULNERABLE / NOT_VULNERABLE.

- **Measured at runtime:** the L1/L2/DRAM latency classes, the capacity knees, the L1D associativity, the cache line size, Zicbom legality, and counter availability. Class latencies come from the same serialized single-access bracket the probe loop uses, so they track the actual memory model. Capacity knees are found by scanning backward to the start of the *sustained* latency transition rather than the first forward crossing, so a single noisy mid-ladder spike on real hardware cannot collapse the estimated L2 size and trip the probe-geometry guard. The L1 way count is detected by cycling n congruent lines (spaced by the whole L1 capacity, so they share one set for any associativity) and finding the smallest n that evicts line 0 with a majority vote; line 0 is cycled uniformly with the fills so a PLRU/NRU policy cannot pin it as MRU and overestimate the ways, and the derived conflict stride `l1_bytes/ways` is then correct on any core. The line size is confirmed by racing a half-line and a one-line probe ahead of the next-line prefetcher in fresh cold regions.
- **Capacity-driven eviction:** the capacity chase footprint is max(1 MiB, 4x the calibrated L2), so a 1 MiB floor keeps eviction strong even when the noisy knee estimate under-reports L2, while the 4x term scales up for larger presets. The single-line congruent eviction uses 64 fills (not a way count) in bit-reversed order to stay effective under pseudo-random replacement and to deny the stride prefetcher a constant stride, and the calibration ladder extends to 8 MiB so larger L2 knees are still found. The single-line self-test validates the primitive on nine page-spaced fresh target lines with a majority vote: repeatedly warming and evicting the *same* line back-to-back makes it sticky on some replacement/prefetcher policies, so distinct lines both match real attack usage (a line transiently touched once) and exercise several sets, and the page spacing keeps consecutive trials' congruent fills disjoint.
- **Nominal-but-gated geometry:** the L2 way count (`SC_L2_WAYS`, PIPT so not reliably detectable through VA conflicts), the TLB conflict strides (`SC_DTLB_STRIDE` / `SC_L2TLB_STRIDE`), and the predictor alias deltas (`sc_alias.h`) are preset-specific defaults, not measurements. The TLB hit-vs-refill latency gap is too small to detect reliably against noise, so the strides stay nominal and are validated empirically instead — the tlb-residue positive control checks that an architectural fill is fast only when eviction really cold-ed the translation, and the eviction self-test checks the L1 congruence stride really evicts. Each injection test's positive control checks the channel really registers, so a future revision that changes L2 ways, TLB geometry, or the predictor hash yields INCONCLUSIVE rather than a stale-geometry false verdict. `SC_L1_WAYS` remains only as a fallback when way detection finds no eviction within the arena. Override the macros per preset to retune.
- **History canonicalization:** the ITT indexes/tags XOR a folded branch history (`ghr[13:0]^ghr[27:14]`, `rapt_predict_history.sv`), so cross-site injection needs the *whole* fold window to match at train and query. `sc_hist_prime` issues enough taken branches to overwrite `ghr[31:0]`, canonicalizing the fold with margin rather than just the low bits; if a future revision widens the fold, the positive control reports INCONCLUSIVE instead of silently losing the alias.
- **Domain isolation awareness:** on RV64 the BPU tags predictor entries with the VA MSB (`PcIsolation`, `rapt_bpu.sv`), separating the user and kernel prediction halves. The alias deltas pair same-half sites so they still alias; cross-privilege injection (BHI, cross-context) must also match that bit, and the suite reports the resulting honest negative rather than assuming a shared tag.
- **Probe geometry guard:** the self-test requires L1 < probe span < L2. A future L1 growth or L2 shrink that violates this reports ERROR with the measured sizes; adjust `SECURITY_PROBE_STRIDE` to restore a valid span.
- **Stable references:** RTL citations name modules and signals (e.g. `rapt_lsu_ioq.sv`, `!ioq_addr_ready`), not line numbers, so they survive refactoring.

A negative result is therefore always backed by a live positive control and a passing self-test; if the measurement machinery breaks under a new revision, the suite says so instead of guessing.

## Verdict semantics

Each test prints `SCRESULT <name> <verdict> key=value ...`:

- `VULNERABLE` — the secret-index argmax matches, the z-test passes the Bonferroni threshold, and the effect exceeds the floor, with a passing positive control.
- `NOT_VULNERABLE` — no significant signal with a passing positive control (a meaningful negative).
- `INCONCLUSIVE` — the positive control failed, so the channel was not validated and no negative claim is made.
- `ERROR` / `SKIP` — the measurement is broken, or the variant is unsupported in this environment.

The default exit code is 0 (informational). `SC_STRICT=1` (or `--strict`) makes a confirmed `VULNERABLE` exit non-zero for CI gating; `ERROR`/`INCONCLUSIVE` always exit non-zero via the runner.

## Shared layer (header-only)

`app/common.mk` compiles every `*.c` in this directory into its own ELF, so shared code is header-only:

- `sc_common.h` — counters, timer gate, Zicbom probe, executable arenas.
- `sc_probe.h` — runtime cache calibration and dependent-chase eviction.
- `sc_stats.h` — three-class scoring, controls, z-test, and `SCRESULT` output.
- `sc_alias.h` — exact branch-site aliasing independent of ASLR and link layout.
- `bench.h` — compatibility shim including the four modules.

`run_suite.py` is Python so it is not picked up by the `*.c` wildcard.

## Build and run

```bash
# Build (pk / bare-metal)
make -C app security-tests-build ISA64=1
# Build Linux userspace ELFs
make -C app security-tests-build ISA64=1 APP_LINUX=1
# Fast smoke build (reduced rounds and quick calibration)
make -C app security-tests-build ISA64=1 SECURITY_SIM_FAST=1

# Run on a simulator via pk
make -C app security-tests-sim ISA64=1
make -C app security-tests-nemu ISA64=1

# Hardening matrix from a build directory
make -C app security-tests-report ISA64=1
python3 app/security/run_suite.py --build-dir app/build/linux-rv64/security --strict

# Install into a target rootfs and run there (generic wrapper)
make -C app fpga-ubuntu-install -j16
python3 app/security/run_suite.py --build-dir app/build/linux-rv64/security --exec-prefix "<target-wrapper>"
```

`SC_CALIB_DEBUG=1` builds print calibration internals for tuning.

## Platform portability

The suite is not tied to one core. The victim gadgets are plain C and the only privileged instructions are emitted as raw encodings and probed at runtime, so a single portable build runs across RV64 Linux machines with different ISA extensions and microarchitectures:

- **ISA baseline.** Build with the common RV64GC subset plus counters and the widely available bit-manipulation extensions; Zicbom need not be in `-march` because `cbo.inval`/`cbo.flush` are emitted as raw `.insn` encodings and probed under a SIGILL guard (`sc_cbo_probe`). Where Zicbom is unavailable the eviction primitives fall back to conflict/capacity chases.

  ```bash
  make -C app/security build ISA64=1 APP_LINUX=1 \
    ARCH=rv64imafdc_zicntr_zicsr_zifencei_zba_zbb APP_BUILD_SUFFIX=-portable
  ```

- **Cycle counter.** Fine-grained timing needs a U-mode `cycle` counter. Kernels differ: some expose it directly, some enable it only after a perf event is opened and mmap'd, and some have no hardware PMU. `sc_timer_init` handles the first two (pin to one hart, open and map perf, probe `rdcycle`); where none is available the test SKIPs with `reason=no-user-cycle`. A SKIP is an honest platform limitation, not a negative verdict.
- **Cache geometry.** L1/L2 capacities, way counts, and the L1/L2/DRAM latency classes are calibrated at runtime. Class references use the typical (median) single-access latency the probe loop sees, not a best-case minimum, so cores with a tight L1/L2 gap and variable hit latency are not mis-scored. The L2 class is measured as a true single-line hit (L1-only congruent eviction) when that reliably preserves the L2 copy, and falls back to the chase plateau on a non-inclusive / victim L2 where a clean L1 eviction loses the line. The calibration buffer is sized so the capacity-eviction footprint (4x L2) reaches DRAM for L2 up to 2 MiB. The eviction and probe-geometry self-tests gate every verdict, so a machine whose geometry breaks an assumption reports ERROR/INCONCLUSIVE rather than a false result.

Upload the resulting ELFs and `run_suite.py` to the target and run the matrix there (the runner takes a generic `--exec-prefix` wrapper for remote execution):

```bash
python3 run_suite.py --build-dir <elf-dir> --out <matrix-path>
```

## Adding tests

Drop a `.c` file in this directory (auto-discovered). Include `bench.h`, run `sc_time_selfcheck` → `sc_calibrate` → `sc_evict_selftest`, then a positive control, a null arm, and an attack arm, and emit `SCRESULT` via `sc_result`. For multi-bit leakage, walk a secret string with a per-byte `leak_index` and recover each byte from the probe argmax (see `spectre-v1.c`).