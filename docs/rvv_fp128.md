---
title: Vector FP row execution and verification
---

# Vector FP row execution and verification

`RAPT_VPU_FP_WIDE` enables the row datapath in `default-w4`, `default-w4-cache`,
`default-w4-l2` and `default-w4-l2-smp2`. The `default` and `small` presets keep
the compact lane. See [Pass 1B](rvv_pass1b.md) for the combined measurements.
The wide path requires ELEN 64 and a 2x64-bit VRF. The reduction tree also
requires VLEN 128. All other geometries retain the sequential reducer.

## P0-2C measurement setup

These historical results compare `d489d3b4` with the standalone FP change
`85395efa`. The latter enabled wide FP on `default` at that time. Both
runs used the default preset, VLEN 128, ELEN 64
and two 64-bit VRF banks. The standalone latency harness uses the same single
command interface for both designs.

## Datapath

The compact engine streams elements through one mixed-precision FMA and
pads responses to eight stages. The wide engine has two mixed lanes and two
FP32-only lanes. Each row shares a four-cycle credit queue and carries its
original lane mask to writeback. The arithmetic pipelines can accept four
FP32 or two FP64 operations per cycle. The single VRF read port still needs
two source reads per vector-vector add or multiply and three per fused MAC.

Unordered sums form adjacent pairs within rows, combine neighboring partials
across rows and add the seed last. Each node rounds at SEW. The identity for
inactive elements is negative zero except in RDN, which uses positive zero.
Min/max use quiet NaNs. An entirely masked reduction copies the raw seed.
An ordered sum starts with the seed and processes active elements in index
order. Widening reductions retain the original sequential path.

The default VIQ now holds two entries. The four-wide presets keep four.
Equal-width streamed arithmetic uses the per-row scoreboard. Behind an older
VLSU operation the immediately following ROB slot may read released rows and
compute privately. A matching head grant rechecks VL, vtype, vstart, FP
enable, frm and any scalar FP operand. A changed snapshot triggers replay.
A kill, rewind or flush discards ungranted work. Only authorized FP commands
can write VRF, complete or supply flags to the scalar retirement path.
The integrated core still authorizes memory requests at the ROB head. A
younger store must wait for that grant. The standalone chaining test also
covers a store granted while FP is still executing.

## Command cycles

Each cell gives baseline / V6. The endpoint is the first valid response.
The harness spends six cycles reaching the matching authorization edge,
including deliberate hold and wrong-tag tests. It reproduced 37 and 225
cycles for e32,m4 MAC and unordered sum. From authorization these measure
31 / 21 and 219 / 36 cycles, respectively.

| SEW, LMUL | VL | vfadd.vv | vfmul.vv | vfmacc.vv | vfredusum.vs | vfredosum.vs | vfredmin/max.vs |
|---|---:|---:|---:|---:|---:|---:|---:|
| e32,m1 | 4 | 24 / 17 | 24 / 17 | 25 / 18 | 69 / 29 | 69 / 53 | 37 / 20 |
| e32,m4 | 16 | 36 / 23 | 36 / 23 | 37 / 27 | 225 / 42 | 225 / 161 | 97 / 27 |
| e64,m1 | 2 | 22 / 17 | 22 / 17 | 23 / 18 | 43 / 24 | 43 / 35 | 27 / 18 |
| e64,m4 | 8 | 28 / 23 | 28 / 23 | 32 / 27 | 121 / 37 | 121 / 89 | 57 / 25 |

## Full-core cycles with NEMU Difftest

Each iteration reads two 64-byte vectors, computes y = y + 2*x and stores y.
The 32-iteration and single-iteration runs use the same code layout. Subtracting
the latter isolates 31 additional iterations, including pointer updates, branches
and memory effects. The first two columns include boot, setup and result checks.

| Configuration | 1 iteration | 32 iterations | 31 additional iterations | FP directed program |
|---|---:|---:|---:|---:|
| RV64 baseline | 257 | 4487 | 4230 | 17337 |
| RV64 V6, chaining disabled | 244 | 4215 | 3971 | 10998 |
| RV64 V6 | 231 | 3799 | 3568 | 10848 |
| RV32 baseline | 398 | 8893 | 8495 | 19701 |
| RV32 V6 | 373 | 8148 | 7775 | 13192 |

## Mapped VPU timing and area

The stock `MODULE=vpu` target elaborates `rapt_vpu_core` at 100 MHz with
20% input/output delay and 5 fF output load. This includes the configured
VIQ and chaining. Its default `ScalarFpAtHead=0` omits the integrated core's
speculative FP control. The flow uses abstract sky130 SRAM models for both
PDKs. These estimates exclude routing and physical clock distribution.

| PDK | Area in um^2, base / V6 | Delta | WNS in ns, base / V6 | Module MHz, base / V6 | Delta |
|---|---:|---:|---:|---:|---:|
| Nangate45 | 234072.204 / 319545.186 | +36.52% | +3.426979 / +2.109011 | 152.29 / 135.80 | -10.83% |
| ASAP7 | 28032.83662 / 35385.85138 | +26.23% | +5.238457 / +4.034955 | 237.66 / 201.76 | -15.10% |

All four runs had zero setup TNS. For each fixed netlist the minimum period
in ns is the maximum of `10 - slack / fraction` over register/register,
input/register, register/output and input/output paths. The fractions are
1.0, 0.8, 0.8 and 0.6. Reapplying the limiting period with scaled delays
gave absolute WNS below 0.000003 ns in all four runs. The baseline limit is
register to register. The V6 limit runs from reset to the VRF SRAM.
Register-only limits are 152.29 / 152.78 MHz and 237.66 / 226.63 MHz.

## Verification results

| Check | Result |
|---|---|
| Native SV, RTL structure, config macros, Verible all, RV64 sta-check | PASS |
| Strict lint RV32 / RV64 | FAIL, 234 / 239 warnings. The sorted diagnostics matched the baseline exactly. Both runs with LINT_EXTRA=-Wno-fatal passed. |
| FP leaf runs and reduction cache matrix | PASS, 23 runs plus 8 cache configurations |
| Full standalone VPU RV32 / RV64 | PASS, 349737 / 350341 commands |
| SoftFloat rows and tree | PASS, 12800 comparisons across five modes, 509 distinct tree versus ordered results or flags |
| FP and VLSU interleavings | PASS, 11 scenarios each with two and four VIQ entries |
| VIQ, scoreboard and VRF bounded formal | PASS, both chaining settings through depth 16, covers through depth 18 |
| NEMU full-core RV32 / RV64 | PASS, directed program and AXPY, also with memory delay 0 to 7 and seed 391 |
| Supplemental NEMU standalone FP sweep | FAIL, 75 baseline differences out of 19298 cases per XLEN |
| Nangate45 and ASAP7 VPU STA | PASS at 100 MHz |

NEMU and the pinned Spike reference both use a left fold for unordered sums.
The full-core program uses exactly representable values for this instruction.
The separate SoftFloat oracle checks arbitrary values and accumulated flags.
In the standalone NEMU sweep, only 20 results changed from baseline in each
XLEN. All 20 were unordered sums. The checker now invokes NEMU `vfadd` for
each tree node, retaining the original NEMU checks for admission, traps,
CSRs and undisturbed bytes. The remaining baseline mismatches comprise
47 reserved-frm cases, 24 `vfmv.s.f` restarts and four widening overlaps.

## Reproduction

Use the V6 harness at `85395efa` against both historical RTL trees. Set ROOT and BUILD_DIR for
the standalone baseline build. Use a separate NPC build profile for each
core variant and set `VFLAGS=-DRAPT_VPU_CHAINING=0` for the overlap control.
The runs used Verilator 5.055, Yosys 0.72+113 with built-in slang and
OpenSTA 3.0.1. The local flow skipped the separate slang plugin load and
used the supplied generated decoder RTL. SPIKE_BUILD points to the Spike
build with SoftFloat at 770ce31f7543f57472b35e66600085ea81184bb2.

```sh
source env.sh
make -C verification/vpu top TOP_SUITE=fp-latency JOBS=4
make -C verification/vpu top TOP_SUITE=fp-oracle SPIKE_BUILD="$SPIKE_BUILD" JOBS=4
make -C verification/vpu top TOP_SUITE=fp-chain JOBS=4
python3 verification/performance/rvv_loops.py --fp128 --xlen "$XLEN" \
  --cc riscv64-elf-gcc --objcopy riscv64-elf-objcopy --npc "$NPC" \
  --ref "$REF" --boot "$BOOT" --output "$PWD/build/fp128-$XLEN"
for pdk in nangate45 asap7
do
  make -j1 -C synth/yosys sta MODULE=vpu RAPT_CONFIG=default \
    EXTRA_DEFINES=-DRAPT_RV64 PDK="$pdk" FLOW_ROOT="$PWD/third_party/yosys-opensta"
done
```
