# FreeBSD for Raptor

This directory fetches, verifies, and boots unmodified upstream **FreeBSD 15.0-RELEASE
(`riscv64`)** VM disk images (`FreeBSD-15.0-RELEASE-riscv-riscv64-ufs.raw.xz`) on both
QEMU and Raptor FPGA hardware (`rapt_fpga_soc`).

Zero FreeBSD kernel or world source modifications are required:

- **Boot Chain (Unified EBBR)**: `ebbr_bootrom` -> stock `OpenSBI 1.9-1` -> stock
  `U-Boot 2025.10-0ubuntu6` (`EFI_LOADER`) -> `EFI/BOOT/BOOTRISCV64.EFI` (`loader.efi`)
  -> upstream FreeBSD `GENERIC` kernel. Pass `OPENSBI_SCOUNTEREN=1` only if you need
  direct user-mode `rdcycle`/`rdinstret` counters for microbenchmarks.
- **Hardware I/O & Coherent DMA**: Raptor's `rapt_fpga_soc` exposes standard
  Modern `VirtIO-MMIO v2` NIC (`vtnet0 @ 0x10002000`), `VirtIO-MMIO v2` Block
  (`vtblk0 @ 0x10001000`) and RNG (`vtrnd0 @ 0x10003000`) via
  `raptor_qemu_bridge.py` (`--transport udp`), `Goldfish RTC`
  (`goldfish_rtc0 @ 0x00101000`), and `NS16550A` UART (`uart0 @ 0x10000000`) with
  hardware cache-coherent DMA.

## Quick Start (QEMU)

```sh
cd app/freebsd
make check
make fetch          # Downloads & SHA256-verifies FreeBSD-15.0-RELEASE .raw.xz
make qemu-pristine  # Boots the 100% unmodified upstream .raw image (-snapshot)
```

To clone the upstream image into `build/fpga/freebsd-riscv64.raw` and pre-install
your `~/.ssh/*.pub` keys, fast `sshd` ciphers (`curve25519-sha256` /
`chacha20-poly1305`), `autoboot_delay="0"`, and natively compiled Raptor `app/`
microbenchmarks (`coremark.elf`, `memprobe.elf`, `sca-cache-timing.elf`,
`bpu-collision.elf`, `spectre-v1.elf`, `rv_zicsr.elf`, etc.):

```sh
make prepare-fpga
make qemu           # SSH forwarded on localhost:2225 -> guest :22
```

## Booting Directly on Raptor FPGA (MLK-CU08-KU15P)

1. Ensure the KU15P `IO_SOC` bitstream (`rv64-default-w4` DDR 50 MHz with
   `--cm005-bridge 1 --cm005-ethernet 1 --virtio-net 1 --qemu-bridge 1`) is built
   and loaded onto the board.
2. Boot either the **unmodified upstream `.raw` image** (copy-on-write in host RAM)
   or the **SSH-provisioned image** (persistent UFS2):

```sh
# Zero-modification upstream .raw boot (defaults to unified raptor-ku15p-ebbr.dtb):
make -C app/freebsd fpga-boot-pristine FPGA_PORT=/dev/ttyUSB0

# Unified EBBR JTAG SBA boot (zero netboot.c; add EBBR_SMP=1 for dual-hart SMP):
make -C app/freebsd fpga-boot-pristine \
  FPGA_PORT=/dev/ttyUSB0 OPENOCD_CFG=/path/to/board-target.cfg

# SSH + microbenchmark provisioned boot (add OPENSBI_SCOUNTEREN=1 for U-mode rdcycle):
make -C app/freebsd fpga-boot FPGA_PORT=/dev/ttyUSB0 OPENSBI_SCOUNTEREN=1
```

Once `vtnet0` acquires its DHCP address, connect via SSH and run microbenchmarks
directly from `/usr/local/bin` or `/opt/raptor/bin`:

```sh
ssh root@<fpga-dhcp-ip> 'uname -a && coremark-quick.elf && sca-cache-timing.elf'
```
