# UnixBench (`kdlucas/byte-unixbench`) for Raptor Linux

This directory integrates pinned upstream [`kdlucas/byte-unixbench`](https://github.com/kdlucas/byte-unixbench) (v6.0.1, commit `357c27188a54d3963bc4372dc7bf5c545e89e0fd`) as a static RV64 Linux benchmark suite and native host comparison target.

## Why UnixBench

Bare-metal benchmarks (CoreMark, Dhrystone, Embench) exercise only user-mode compute loops. UnixBench evaluates a full rich-OS Linux stack across 12 standard workloads:

- Compute: `dhry2reg`, `whetstone-double`
- Process & exec: `execl`, `spawn`, `shell1`, `shell8`
- Kernel IPC & syscalls: `pipe`, `context1`, `syscall`
- VFS & page-cache file I/O: File Copy 1024B / 256B / 4096B (`fstime`)

## Frequency Normalization

Upstream UnixBench anchors its **System Benchmarks Index Score** to a 60 MHz Sun SPARCstation 20-61 (`10.0`). Because FPGA prototypes run at 50–100 MHz while ASIC SoCs run at 1.5–4.0+ GHz, raw scores scale linearly with clock frequency. Use `app/benchmarks/richos/report.py` or `raptor-unixbench --clock-mhz 50` to report **UnixBench Index / GHz** alongside the raw official index.

## Build & Run

```sh
# Cross-compile static RV64 Linux bundle into app/build/linux-rv64/unixbench
make -C app/benchmarks/unixbench build

# Build native host bundle for apples-to-apples normalized comparison
make -C app/benchmarks/unixbench native-build

# On target Linux board (RAM tmpfs scratch, 50 MHz FPGA clock):
raptor-unixbench --clock-mhz 50 --copies 1 --iterations 1
# Official full run (upstream default 3/10 iterations):
raptor-unixbench --clock-mhz 50 --copies 1
```
