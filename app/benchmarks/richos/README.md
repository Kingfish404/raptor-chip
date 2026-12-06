# Rich-OS Benchmark Aggregation & Frequency Normalization

`app/benchmarks/richos/report.py` combines rich-OS Linux benchmark logs into a single comparable scorecard with clock-normalized metrics so low-frequency FPGA prototypes (e.g. 50 MHz) can be evaluated fairly against GHz-class ASIC SoCs.

## Supported Inputs

- **UnixBench (`--unixbench`)**: Official `kdlucas/byte-unixbench` logs (computes `Index / GHz` and compares against SPARCstation 20-61, SiFive U74, XuanTie C910, ARM Cortex-A72, and measured peer JSONs).
- **SysIO (`--sysio`)**: `app/benchmarks/sysio` logs covering memory (STREAM + L1/L2/DRAM pointer-chase latency), storage/VFS I/O, TCP/UDP networking (loopback and physical NIC), and kernel/IPC latency.
- **Optional upstream tools (`--iperf3`, `--fio`)**: Normalizes `iperf3 -J` and `fio --output-format=json` outputs into `Mbps/GHz`, `cycles/byte`, `link_util_pct`, `MiB/s/GHz`, and `kIOPS/GHz`.

## Example

```sh
python3 app/benchmarks/richos/report.py \
  --target "Raptor-KU15P-w4-l2-50MHz" --clock-mhz 50 --link-mbps 1000 \
  --unixbench /tmp/ub.log \
  --sysio /tmp/sysio-tmpfs-lo.log \
  --sysio /tmp/sysio-nic.log \
  --markdown /tmp/richos-report.md --json /tmp/richos-report.json
```
