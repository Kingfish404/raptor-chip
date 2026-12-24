# Pass 1A - Combined memory hierarchy

Compared with `d489d3b4`, RV64 `default-w4-l2` eliminates **192 of 192 RFOs**
across three 4 KiB writes. Four-stream reads speed up **1.3203x to 1.3979x**.
Nangate45 L2 Fmax rises **1.09%** while its standard-cell area falls **1.01%**.

The merge combines `7f357f7b`, `cd7489dc` and `4d271285` (including the
coalescing implementation in `5cc96e17`). W4 means `default-w4-l2` with a
512 KiB non-inclusive L2. The RV64 override uses `-DRAPT_MEM_DATA_W=64`.
Both W4 builds have eight normal MSHRs and four physical streams with
degree 2-4. The two `default` controls have no L2. Widths are XLEN/bus bits.

## Framebuffer

Each cell gives **base / combined cycles (speedup)**. Speedup is base cycles
divided by combined cycles.
Each image checksums 64 KiB. The counts printed over UART cover the loop, with
17,922 retired instructions on RV64 and 34,306 on RV32. Latencies are
extra memory read cycles from reset.

| Preset, width | Stream | +0 | +32 | +64 |
|---|---|---:|---:|---:|
| W4, RV64/128 | linear | 22,021 / 17,907 (1.2297x) | 28,078 / 24,658 (1.1387x) | 36,388 / 33,309 (1.0924x) |
| W4, RV64/128 | four | 23,939 / 18,132 (1.3203x) | 32,013 / 22,900 (1.3979x) | 39,460 / 28,269 (1.3959x) |
| W4, RV64/64 | linear | 22,021 / 20,978 (1.0497x) | 28,078 / 25,061 (1.1204x) | 36,388 / 31,549 (1.1534x) |
| W4, RV64/64 | four | 23,939 / 22,977 (1.0419x) | 32,013 / 27,251 (1.1747x) | 39,460 / 33,550 (1.1762x) |
| default, RV64/128 | linear | 15,044 / 13,366 (1.1255x) | 22,250 / 21,001 (1.0595x) | 29,800 / 27,978 (1.0651x) |
| default, RV64/128 | four | 15,398 / 13,330 (1.1551x) | 23,927 / 21,559 (1.1098x) | 33,770 / 30,673 (1.1010x) |
| default, RV32/32 | linear | 29,512 / 29,512 (1.0000x) | 34,915 / 34,915 (1.0000x) | 43,354 / 43,354 (1.0000x) |
| default, RV32/32 | four | 28,666 / 28,666 (1.0000x) | 38,413 / 38,413 (1.0000x) | 47,574 / 47,574 (1.0000x) |

Wide W4 improves every case against base. At +64 the linear loop takes
1,760 more cycles than the combined 64-bit override. The four-stream case
at that latency saves 5,281 cycles against the override.

## Cold writes

Each cell uses the same cycle convention, now for the whole run through
`fence.i` and good trap. Read latency is +12 and write latency is zero.
Separate `-DVERIFY` runs clean, flush, invalidate and check every word.

| Preset, width | SET | COPY | ZERO |
|---|---:|---:|---:|
| W4, RV64/128 | 6,404 / 3,365 (1.9031x) | 8,712 / 4,915 (1.7725x) | 5,552 / 2,541 (2.1850x) |
| W4, RV64/64 | 6,404 / 4,409 (1.4525x) | 8,712 / 6,191 (1.4072x) | 5,552 / 3,580 (1.5508x) |
| default, RV64/128 | 1,860 / 1,602 (1.1610x) | 3,386 / 2,987 (1.1336x) | 1,027 / 771 (1.3320x) |
| default, RV32/32 | 3,318 / 3,318 (1.0000x) | 5,791 / 5,791 (1.0000x) | 1,449 / 1,449 (1.0000x) |

For each timed W4 run, accepted outer ARs in `[0x80040000,0x80041000)`
are destination RFOs. COPY source reads are outside that span. AR and R
totals include boot and instruction traffic. Each entry shows base / combined.

| W4 RV64/128 | All outer AR | All outer R beats | RFO AR | RFO R beats | Inner AW | Inner W |
|---|---:|---:|---:|---:|---:|---:|
| SET | 82 / 19 | 544 / 28 | 64 / 0 | 512 / 0 | 512 / 64 | 512 / 256 |
| COPY | 151 / 86 | 1,096 / 296 | 64 / 0 | 512 / 0 | 512 / 64 | 512 / 256 |
| ZERO | 82 / 19 | 544 / 28 | 64 / 0 | 512 / 0 | 512 / 64 | 512 / 256 |

Each wide line has one INCR AW, AWSIZE 4, AWLEN 3 and four accepted W beats
with WSTRB 0xffff. WLAST occurs on beat four. Each run strobes every one of
4,096 destination bytes exactly once. All 64 lines stay in L2 during timing.
The RV64 override also eliminates all 64 RFOs per run, using 512 single-beat
writes. Without L2, RV64 outer AW/W changes from 512/512 to 64/256 and RV32
stays at 1,024/1,024. Both no-L2 controls have zero RFOs throughout.

## CoreMark IPC

Full-run committed instructions divided by cycles at +12, two iterations,
identical CRCs. This short run does not qualify for a timed CoreMark score.

| Preset, width | Instructions | Cycles base / combined | IPC base / combined | Speedup |
|---|---:|---:|---:|---:|
| W4, RV64/128 | 646,274 | 319,649 / 318,020 | 2.021824 / 2.032180 | 1.005122x |
| W4, RV64/64 | 646,274 | 319,649 / 319,229 | 2.021824 / 2.024484 | 1.001316x |
| default, RV64/128 | 646,274 | 400,620 / 400,454 | 1.613185 / 1.613853 | 1.000415x |
| default, RV32/32 | 620,466 | 390,228 / 390,228 | 1.590009 / 1.590009 | 1.000000x |

## Pre-layout timing and area

RV64 `default` for D-cache (`l1d`) and `memory`, W4 for `l2` with
`Inclusive=0`. The memory block includes the D-cache, so the areas overlap.
Area in um^2 includes the flow's abstract Sky130 SRAM models for both
libraries. WNS is setup slack in ns at 100 MHz. Fmax in MHz comes from
solving for zero slack on the fixed mapping with 20% input/output delays
and 5 fF loads. These estimates exclude routed interconnect.

| PDK | Block | Area base | Area combined | Change | WNS base | WNS combined | MHz base | MHz combined | Change |
|---|---|---:|---:|---:|---:|---:|---:|---:|---:|
| nangate45 | l1d | 636,837.020 | 638,830.956 | +0.31% | +1.8694 | +1.9299 | 145.258 | 147.418 | +1.49% |
| nangate45 | l2 | 10,072,293.866 | 10,113,954.376 | +0.41% | +4.1417 | +4.3555 | 258.815 | 261.643 | +1.09% |
| nangate45 | memory | 1,857,635.882 | 1,862,137.400 | +0.24% | +1.9428 | +1.9378 | 147.886 | 147.703 | -0.12% |
| asap7 | l1d | 316,597.090 | 316,796.573 | +0.06% | +3.5965 | +3.4691 | 249.634 | 237.069 | -5.03% |
| asap7 | l2 | 9,763,503.041 | 9,808,411.506 | +0.46% | +4.8577 | +4.8353 | 375.827 | 372.368 | -0.92% |
| asap7 | memory | 1,210,567.765 | 1,210,855.574 | +0.02% | +3.5060 | +3.4743 | 240.573 | 237.561 | -1.25% |

The first integrated Nangate45 L2 mapped at 250.915 MHz. The final design
checks each prefetch candidate in parallel with training, keeps the two
reserved scheduler contexts out of the refill storage and banks the 32-deep
Put payload in 1R1W SRAMs with head bypass. Followers cannot claim the
hit write port. A separate directory-select rewrite measured 254.368 MHz
and was dropped. The limiting L2 path now ends at the directory SRAM,
from release valid on Nangate45 and the forwarded-write journal on ASAP7.
On both libraries, the combined D-cache path runs from LSU write valid to
the read strobes. The combined memory path runs from the same input to
`l2_client.writeback_pending`. The largest Fmax loss is 5.03% on ASAP7 L1D.

- L2 standard-cell area after subtracting SRAM changes from 335,692.266 to
  332,296.776 um^2 on Nangate45 and 26,901.441 to 26,753.906 um^2 on ASAP7.
  One extra 256x64 journal bank and two 32x64 Put banks add 45,056 um^2
  of modeled SRAM area.
- Yosys UltraScale+ mapping of W4 L2 with URAM enabled gives the following
  routing indicators. Fanout counts input pin loads. No placement or routing
  was performed. The combined design reduces the initial mux count, but
  more nets still drive over 128 input pins than in the baseline.

| L2 | LUT1-6 | FF | MUXF7/8 | Max LUT fanout | Internal nets over 128 loads | URAM | BRAM36/18 |
|---|---:|---:|---:|---:|---:|---:|---:|
| Base | 17,218 | 8,909 | 17 | 527 | 28 | 16 | 10/3 |
| Initial merge | 18,784 | 9,043 | 53 | 521 | 61 | 16 | 11/3 |
| Combined | 19,062 | 9,300 | 29 | 516 | 57 | 16 | 11/3 |

## Gates

| Gate | Result | Evidence |
|---|---|---|
| Native SV, structure, config, directed registry, all-scope format | PASS | 26 presets. Largest RTL file 1,499 lines. Added SV is ASCII and fits 100 columns. |
| Packed elaboration | PASS | `make sta-check RAPT_CONFIG=default XLEN=64` |
| Nonfatal lint and strict warning delta | PASS | No added diagnostics by category, source and message, ignoring line and column. |
| Absolute strict lint | FAIL on both | RV32/RV64 default 234/239 unchanged. W4 374/379 to 369/371. |
| Directed checks | PASS | 65 distinct cases including L1D, L1I, refill IDs, prefetch, coalescing, error handling, coherence, dual-hart atomics and DMA. |
| L2 arbitration | PASS | One-step symbolic read/write grant checks on RV32 and RV64/128. |
| Random L2 | PASS | 8.6M cycles across 27 runs, including 4M in the 128-bit combined profile. |
| Verilator and NEMU Difftest | PASS | 91/91 matrix runs, including 21 separate write readbacks. |
| Multi-PDK synthesis and STA | PASS | All 12 mapped designs have positive 100 MHz setup slack. |

Directed cases exercise 16 x 32, 8 x 64 and 4 x 128 refills, inclusive and
non-inclusive owners, dirty victim retry, a 128-beat burst with stalls, page
crossings and reverse-order refills. Slot 7 uses outer ID 8. Direct ID 8
works after drain and ID 7 remains reserved for SBA. XLEN-only fixtures
use the 64-bit override on RV64.

Combined profile 7 ran one million cycles per seed (107, 121, 138 and 247).
All four seeds reached eight live MSHRs. Together they exercised 4,762
prefetch allocations, 10,600 scalar merges and 1,775 full-line Puts.
Profiles 0-6 ran 200k cycles each. The 64- and 32-bit controls ran profiles 0-7 for 200k
cycles each, with seed 100 plus the profile. The error-injection profile
checks protocol and progress with data comparison disabled. All four
million-cycle runs used the data scoreboard.

## Reproduction notes

Start with `source env.sh`. Use the [directed and framebuffer commands](../verification/README.md#l2-prefetch-and-refill-capacity),
[write images](./perf-iterations.md#l2-full-line-write-coalescing) and
[module STA recipe](./p0-m6-bus128.md#reproduction). Use identical images
per ISA on both revisions. The simulator uses `-DRAPT_AXI_OBSERVE`,
NEMU Difftest, assertions, one simulation thread and no waveform.
The baseline inner-write counts come from a second run with the same
simulation-only L2 probe, matching the original cycle counts and outer events.
Each of seven builds runs six framebuffer cases, three timed writes, three
readbacks and CoreMark. The extra build is W4 with the 64-bit override.

Tools were Verilator 5.055 (cb98c223d), GCC 14.2.0 for the images,
Yosys 0.72+113 (9e486d9dc) with built-in Slang and OpenSTA 3.0.1.
The flow used the supplied generated decoders and omitted redundant Slang
plugin loads. Optimized Yosys Verilog without source attributes matched
byte for byte between the final RTL and all three timed source snapshots.
