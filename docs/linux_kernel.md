---
title: Linux Kernel Boot
---

# Linux Kernel Boot

## Official Ubuntu on RV64

Start with [mainline EBBR](./ebbr.md) to boot official, unmodified Ubuntu
**26.10** and **26.04 LTS** images on QEMU or a configured single-hart KU15P.
OpenSBI `fw_dynamic` starts U-Boot, which loads Ubuntu GRUB from the disk's
EFI System Partition. Ubuntu boots its own kernel, modules and initrd and
reads a separate NoCloud seed.

After installing the host dependencies and setting up an SSH public key, run
these commands from the repository root. The boot target also verifies the
image, so the separate fetch is optional.

```sh
make -C linux ubuntu-ebbr-fetch
make -C linux ubuntu-ebbr-boot
# For a separate LTS guest
make -C linux ubuntu-ebbr-boot UBUNTU_SERIES=26.04
```

QEMU saves changes in a per-series overlay. KU15P uses a persistent raw copy
served by the [RQIO bridge](../tools/qemu_io_bridge/README.md). Both leave the
downloaded image unchanged.

## Simulator payloads

For RV32 and RV64 CI, NEMU and the RTL simulator use a combined payload.

```text
reset/MROM -> OpenSBI (M-mode) -> Linux (S-mode) -> init/userspace
```

The top-level Makefile downloads prebuilt OpenSBI and Linux payloads from the
[rv-v6.18.51 release](https://github.com/Kingfish404/linux-build/releases/tag/rv-v6.18.51)
and keeps the NEMU reference and NPC configuration in sync.

## Quick Commands

```shell
# Download prebuilt RV32 + RV64 payloads
make linux-download

# RV32 Linux through NEMU / NPC
make linux-boot-nemu32 ARGS="-b -n"
make linux-boot-rv32 ARGS="-b -n"

# RV64 prebuilt payload and NPC paths
make linux-download-rv64
make linux-boot-rv64 ARGS="-b -n"
make linux-boot-nemu64-device

# Hard-float F/D Buildroot payloads (downloaded automatically)
make linux-boot-rv32gc
make linux-boot-rv64gc

# Complete RV32GC Buildroot payload used by the FPGA flow
make linux-download-rv32gc-fpga
```

Useful overrides:

```shell
make linux-boot-rv32 LINUX_BUILD_RELEASE=rv-v6.18.51 LINUX_BUILD_VERSION=v6.18.51 MAX_INST=100000000 ARGS="-b -n"
make linux-boot-rv32 LINUX_RV32_PAYLOAD=/path/to/fw_payload.bin ARGS="-b -n"
```

All NPC Linux boot targets use the matching RV32/RV64 NEMU difftest reference
by default, including the hard-float `rv32gc` and `rv64gc` targets. For focused
simulator diagnosis, pass `DIFF_REF_SO=` explicitly to disable comparison.

## Interactive Boot Guide

For an interactive serial shell (`ttyS0`), choose one of the simulators below.
Full distribution runs need the [kernel artifacts and rootfs preparation](../linux/README.md).
Prepare each distribution once in a fresh work directory.

1. **NEMU (fastest software simulation, seconds to shell):**

```shell
make linux-download-rv64
make linux-boot-nemu64gc
# Or RVA23 with 1..4 SMP harts:
make linux-boot-nemu-rva23 NEMU_RVA23_HARTS=2
# Or full Alpine 3.24 / Debian 13 / Ubuntu 26.10 userspace:
make -C linux nemu-distro-prepare DISTRO_BOOT=alpine
make -C linux nemu-distro-check DISTRO_BOOT=alpine
make -C linux nemu-distro-run   DISTRO_BOOT=alpine
```

   Press `Ctrl+C` or run `poweroff` inside the guest to exit.

2. **Verilator RTL simulation (NPC):**

```shell
# Omit -b (batch) to attach stdin/stdout to ttyS0; disable wave tracing (-n)
# and NEMU difftest (DIFF_REF_SO=) for interactive speed.
make linux-boot-rv64gc ARGS="-n" DIFF_REF_SO=
make linux-boot-rv32 ARGS="-n" DIFF_REF_SO=
# Full distribution ext4 boot on Verilator RTL sim (Alpine / Debian / Ubuntu):
make -C linux sim-distro-smoke DISTRO_BOOT=alpine DISTRO_SIM_MILESTONE="OpenRC "
make -C linux sim-distro-run   DISTRO_BOOT=alpine
```

## Other boot paths

For unmodified BSD disks in QEMU, use `make -C app/netbsd qemu-image-pristine-rv64`
or `make -C app/freebsd qemu-pristine`. The [image launcher](../tools/qemu_io_bridge/README.md)
keeps BSD provisioning separate from these snapshot boots.

For a custom board kernel with NFS, ramroot, SquashFS or block storage, see the
[legacy FPGA distribution workflow](../fpga/common/DISTRO.md). For LiteX BIOS and
Buildroot, see [FPGA netboot](#fpga-netboot).

OpenSBI provides the M-mode execution environment. On the default RV64
configuration Linux can use [RVA23S64](./README.md#rva23s64-support),
including Sv39/Sv48, Sstc and the H extension. The host kernel runs in HS-mode
when H is enabled and can run guests with VS-stage Sv39/Sv48 and G-stage
Sv39x4/Sv48x4. Default RV64 device trees advertise `riscv,sv48`.
It exposes [RVA23U64](./README.md#rva23u64-support) features to userspace through
the matching kernel configuration and device tree.

## Supported Modes

| Mode                | RTL path                              | Status                                                |
| ------------------- | ------------------------------------- | ----------------------------------------------------- |
| RV32 Linux          | Sv32 PTW/TLB + PMP + CLINT/PLIC       | Primary NPC/NEMU flow                                 |
| RV64 Linux | Sv39/Sv48 host, H and Sv39x4/Sv48x4 for guests | NPC kernel entry, NEMU boot and KVM probe |
| RV32/RV64 hard-float | `*gc` DTB + Buildroot F/D payload    | NPC targets are wired; payloads are built separately  |
| RV32/RV64 FPGA | LiteX BIOS + MIG DDR4 + OpenSBI/Linux | Ethernet/TFTP netboot targets for KU15P and KU5P |
| Ubuntu EBBR | RV64 QEMU virt or single-hart KU15P / KU5P | `ubuntu-ebbr-boot` with a signed cloud image |
| Custom FPGA kernel | RV64 KU5P and KU15P | Legacy / Optional with NFS, DDR4 or block storage |
| RV64 xv6 smoke path | Sv39 PTW/TLB + Svade (software-managed A/D) | Available via `app/tinyos` helpers               |

See [linux/README.md](../linux/README.md) and [app/tinyos/README.md](../app/tinyos/README.md)
for the lower-level payload and xv6/egos helpers.

## FPGA netboot

The LiteX BIOS fetches the boot bundle over Ethernet/TFTP. The UART console
is used for the BIOS command and boot logs.

```sh
make -C fpga/litex fpga-netboot-rv64-check RAPT_CONFIG=default
make -C fpga/litex fpga-netboot-rv64-build RAPT_CONFIG=default
```

Follow the netboot guide for host setup, serving the bundle, loading the
bitstream and entering the printed `netboot` command at the BIOS prompt.
Replace `rv64` with `rv32` for RV32. For KU5P use `FPGA_BOARD=rk_xcku5p_f`
throughout. KU15P CU08 defaults to `default`; KU5P RK defaults to `small`, so
select a vector-enabled preset explicitly for RVV on KU5P.
[LiteX netboot workflow](../fpga/litex/NETBOOT.md)

<a id="ubuntu-on-native-fpga-socs"></a>
<a id="ubuntu-on-fpga-socs"></a>

### Linux Distributions on FPGA SoCs

For stock Ubuntu on a single-hart KU15P or KU5P, use [`ubuntu-ebbr-boot`](./ebbr.md).

**Legacy / Optional** workflows use [`distro.py`](../fpga/common/scripts/distro.py)
and [`distro_lib`](../fpga/common/scripts/distro_lib/) for a custom kernel or an
extracted rootfs on KU5P and KU15P. The [board targets](../fpga/common/DISTRO.md)
include `alpine-kernel`, `debian-kernel` and `ubuntu-kernel` for RV64 `default`.
Alpine and Debian also support non-vector presets such as `small`. The loader
fetches the OpenSBI payload and DTB over TFTP. Linux mounts its root over
persistent NFS, DDR4 `ramroot`/`squashfs` or VirtIO/NVMe/SDHCI block storage.

The FPGA I/O options provide a VirtIO-MMIO NIC with cache-coherent DMA
and a bridge to host-backed VirtIO block, SDHCI and PCIe/NVMe devices.
Use the Ethernet transport on the board. NPC can connect to the same host
bridge through a local Unix socket.
[RQIO host bridge](../tools/qemu_io_bridge/README.md)

## RVA23U64 on Linux

Use an RV64 vector-enabled build with a matching DTB. Enable
`CONFIG_RISCV_ISA_V` for vector context management and
`CONFIG_RISCV_ISA_SUPM` for the tagged-address ABI. Check the generated DTB
for `v`, the applicable vector extensions and `ssnpm`.

```sh
make -C verification/subsystem rva23u64-smoke CONFIG=default
make -C verification/subsystem rva23u64-linux-probe BUILD_DIR=/tmp/raptor-rva23
```

The first command runs RTL tests. The second builds the static `rva23-check`
program. Include it as `/rva23-check` in the netboot initramfs and add
`rdinit=/rva23-check` to the kernel command line. The probe checks vector and
scalar instructions, cache-block operations and pointer masking in U-mode.
Successful completion prints `RVA23_LINUX_PASS`.

The November 19, 2026 integration run passed this probe on the
MLK-CU08-KU15P target with RV64, `default`, DDR4 and a 50 MHz core. BIOS
loaded Linux over TFTP. For a new board run, record the bitstream and DTB
identities with the boot log.

## RVA23S64 on Linux

Build an RV64 `default` system with H and a device tree that advertises it.
Enable `CONFIG_VIRTUALIZATION`, `CONFIG_KVM`, and the userspace options
described above. A probe running as PID 1 in an initramfs also needs
`CONFIG_DEVTMPFS` so it can mount `/dev`.

```sh
make -C verification/subsystem rva23s64-linux-probe BUILD_DIR=/tmp/raptor-rva23s64
```

Run the resulting `rva23s64-check` with access to `/dev/kvm`, or install it
as `/rva23s64-check` in the netboot initramfs and set
`rdinit=/rva23s64-check`. It runs the userspace checks, creates a KVM VM
and a vCPU, and runs a guest program that exits on an MMIO write. The guest
check prints `RVA23_KVM_PASS` before the final `RVA23_LINUX_PASS` marker.

## Payload Paths

Prebuilt qemu/NEMU payloads live under `linux/build/`. Distro/sim kernels from
`make -C linux build-rv*` land under `linux/build/raptor/<version>/`:

```text
linux/build/linux-riscv-qemu-rv32-fast-<version>/fw_payload.bin
linux/build/linux-riscv-qemu-rv64-m-<version>/fw_payload.bin
linux/build/raptor/v6.18.51/rv32-buildroot-sim/
linux/build/raptor/v6.18.51/rv64-alpine-sim/
```

Use the `linux/Makefile` helpers when another flow needs the exact path:

```shell
make -C linux print-rv32-payload
make -C linux print-rv64-payload
```

## Device Tree

NPC/NEMU Linux payloads use the platform device-tree data packaged with the
payload and simulator ROM flow. The RTL-visible platform devices are:

- Finisher / syscon poweroff at `0x0010_0000`
- Goldfish RTC (`google,goldfish-rtc`) at `0x0010_1000` (PLIC source 6)
- CLINT at `0x0200_0000` (standard 0x000c_0000 window)
- PLIC at `0x0c00_0000` (16 MB window, 31 sources, M/S contexts)
- UART/peripheral window at `0x1000_0000` (NS16550A UART, VirtIO-Blk at `0x1000_1000`,
  VirtIO-Net at `0x1000_2000`, VirtIO-RNG at `0x1000_3000` on PLIC source 5)
- Memory at `0x8000_0000` and related platform windows documented in [Ecosystem](./ecosystem.md)

`RAPT_MTIME_FREQ_MHZ` / `RAPT_MTIME_DIV` must match the device-tree
`timebase-frequency`, because CSR `time` and CLINT `mtime` are paced together.

The KU15P Linux DT advertises `zicbom` and `riscv,cbom-block-size` using the
selected RTL preset's `RAPT_CACHE_LINE_BYTES`. The boot firmware enables
supervisor cache maintenance, including `cbo.zero` for the profile. LiteSDCard
DMA is non-coherent; the BIOS calls a legacy no-range CPU cache-maintenance hook
after DMA.

The NEMU RV32GC/RV64GC configurations inject a fresh 256-bit host-random seed
into the external DTB `/chosen/rng-seed` property before each boot. This matches
QEMU's early-boot entropy handoff and works even when a pre-built guest kernel
does not contain a hardware RNG driver. They also expose a virtio-mmio entropy
device at `0x10003000` on PLIC source 3 for ongoing entropy. Guest kernels must
enable `CONFIG_HW_RANDOM=y` and `CONFIG_HW_RANDOM_VIRTIO=y` to use that device;
Buildroot then sees `virtio_rng.0` as `/dev/hwrng`.

## Build From Source

Use the [Linux build tools](../linux/README.md) for reproducible kernel and
initramfs builds. They verify the selected release and the source tarball from
[The Linux Kernel Archives](https://www.kernel.org/). Run from the repository root.

```sh
make -C linux build-rv32-sim
make -C linux build-rv64-sim
make -C linux build-rv64-fpga LINUX_DISTRO=debian
```

The separate `build_linux` and `opensbi-with-kernel` targets support the
minimal RV32 payload. The stock Ubuntu workflow uses the kernel on the disk.

For day-to-day RTL validation, prefer the top-level `linux-boot-*` targets so
the simulator config, payload path, and difftest reference stay aligned.
