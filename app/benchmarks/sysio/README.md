# SysIO (`sysio.elf`): Rich-OS Memory, Storage, Network & Kernel IPC Suite

`sysio.elf` is a zero-dependency POSIX C11 benchmark suite targeting full Linux user-space environments (RV64 static Linux ELF + native host binary). It complements `byte-unixbench` by measuring four rich-OS subsystems that bare-metal suites cannot exercise:

1. **Memory (`--suite mem`)**: STREAM-style `Copy`/`Scale`/`Add`/`Triad` bandwidth plus randomized pointer-chase latency across L1D (16 KiB), L2 (192 KiB), and DRAM (16 MiB).
2. **File & Storage I/O (`--suite io`)**: 64 KiB sequential read/write, 4 KiB random `pread`/`pwrite` IOPS, and VFS `create`/`stat`/`unlink` metadata rate (run on `/tmp` RAM `tmpfs` for pure VFS/page-cache CPU efficiency, or on NFS / VirtIO-Blk with `--io-dir` and `--fsync`).
3. **Network Stack (`--suite net`)**: TCP TX/RX bulk streams, 64B TCP request-response latency (`TCP_NODELAY`), and 1400B UDP packet rate over either kernel loopback (`127.0.0.1`) or a real physical NIC (`--net-host <SERVER_IP>` against a host running `sysio --server --port 5209`).
4. **OS Kernel & IPC (`--suite os`)**: `getpid()` syscall latency, 2-process pipe context-switch latency, 64 KiB `pipe()` and `AF_UNIX` stream bandwidth, 4 KiB anonymous `mmap` zero-fill minor page-fault latency (Sv39 PTW + `cbo.zero`), and `fork()+_exit()+waitpid()` process spawn latency.

## Frequency-Normalized Scoring

Every result reports both raw throughput/latency and frequency-normalized metrics (`MiB/s/GHz`, `bytes/cycle`, `Mbps/GHz`, `kIOPS/GHz`, `cycles/op`, `link_util_pct`) plus a geometric-mean `norm_index_per_ghz` per subsystem (anchored to a reference 1 GHz baseline = `100.0`).
