# Raptor RQIO Direct FPGA / RTL to QEMU I/O & DMA Bridge

`raptor_qemu_bridge.py` connects the Raptor RVA23S64 softcore (on FPGA via
[`rapt_qemu_io_bridge.sv`](../../fpga/common/rtl/rapt_qemu_io_bridge.sv) or in Verilator
simulation via [`mmio-qemu-bridge.cc`](../../sim/csrc/mem/mmio-qemu-bridge.cc)) directly
to upstream `qemu-system-riscv64` (or the self-contained `builtin` device model).

## Boot official OS images

Start with [Ubuntu 26.10 or 26.04 LTS via mainline EBBR](../../docs/ebbr.md).
The Ubuntu launcher verifies the signed image manifest, checks the EFI fallback
and uses a separate read-only NoCloud disk. From the repository root, with the
host tools and public key described in the guide, run

```sh
make -C linux ubuntu-ebbr-fetch
make -C linux ubuntu-ebbr-boot
# Select the LTS release for either target with UBUNTU_SERIES=26.04
```

QEMU runs the entire guest locally and writes to a qcow2 overlay. On an already
configured single-hart KU15P, the board's `ubuntu-ebbr-boot` target starts
the [Ubuntu launcher](ubuntu_ebbr.py) with an RQIO UDP backend serving a
writable raw copy and the seed. Keep the backend running until the guest has
shut down. The base stays unchanged in both cases.

[os_image_boot.py](os_image_boot.py) also boots FreeBSD and NetBSD with the
same [firmware](../../linux/ebbr_firmware.py) and [QEMU helpers](../../linux/ebbr_qemu.py).
Use `make -C app/freebsd qemu-pristine` or `make -C app/netbsd qemu-image-pristine-rv64`
for a snapshot. Optional [BSD provisioning](bsd_provision.py) works on a separate
disk. The FPGA path can load firmware over TFTP using the board's RAM loader.

## Memory Map & Interrupts

| Device | Raptor Physical Address | Size | PLIC IRQ (FPGA / Sim) |
| --- | --- | --- | --- |
| `Goldfish RTC` (`google,goldfish-rtc`) | `0x10009000` (native FPGA) / `0x00101000` (sim) | `4 KiB` | `6` / `6` |
| `virtio_blk0` (`virtio,mmio` v2) | `0x10001000` | `4 KiB` | `3` / `1` |
| `VirtIO-Net` (`virtio,mmio` v2) | `0x10002000` | `4 KiB` | `2` / `2` |
| `VirtIO-RNG` (`virtio,mmio` v2) | `0x10003000` | `4 KiB` | `5` / `5` |
| `virtio_blk1` (`virtio,mmio` v2) | `0x10004000` | `4 KiB` | `7` / `7` |
| `PCIe ECAM` (`pci-host-ecam-generic`) | `0x41000000` | `16 MiB` | INTx `11..14` |
| `SDHCI` (`arasan,sdhci-8.9a` v3.00) | `0x42000000` | `4 KiB` | `4` / `4` |
| `PCIe 32-bit MMIO` (`NVMe` BAR0) | `0x50000000` | `256 MiB` | `11` (`INTA`) |

Both backends attach the root disk with `--disk` and an optional second
raw disk with `--blk1`. For a FAT or ISO9660 NoCloud seed, use `--cidata` to
open the image read-only and advertise VIRTIO_BLK_F_RO. `--blk1-ro` also
write-protects an explicit `--blk1` image. Each disk owns its virtqueue, used
index and interrupt status. RQIO serializes transfer messages on the link while
both queues can have outstanding requests and pending interrupts.
Use raw disks with `--backend builtin`. Convert a qcow2 image into a separate
raw copy before serving it. For disposable writes, add `--snapshot`.

## Transports & Backends

- `--transport udp --udp-bind 192.168.50.1:9885 --udp-peer 192.168.50.93:9885`:
  Unprivileged IPv4/UDP RQIO tunnel (requires **no `sudo` or `CAP_NET_RAW`**).
  Multiplexed in hardware alongside guest `VirtIO-Net` traffic by
  `rapt_eth_rqio_mux.sv` (`UdpMode=1`, hardware ARP responder + IPv4/UDP header
  offload).
- `--transport raw-eth --iface <host-nic>`: L2 raw Ethernet tunnel using IEEE
  local experimental EtherType `0x88B5`. Multiplexed alongside guest Ethernet
  traffic on the same physical RJ45 port by `rapt_eth_rqio_mux.sv`.
- `--transport serial --device /dev/ttyUSBx`: SLIP (`0xC0`/`0xDB`) + CRC-16-CCITT
  byte-stream fallback over UART/JTAG-UART.
- `--transport unix --socket /tmp/raptor-rqio.sock`: Local Unix stream socket
  for Verilator simulation (`--qemu-io-socket=/tmp/raptor-rqio.sock`).
- `--backend builtin`: Self-contained OASIS VirtIO 1.2 (`VirtIO-Blk`,
  `VirtIO-Net`, `VirtIO-RNG`), Goldfish RTC, SDHCI v3.00 (SDMA + ADMA2), and
  PCIe ECAM + NVMe 1.4 backend with zero-copy `mmap` disk backing (persistent
  `MAP_SHARED` by default, or copy-on-write `--snapshot` to boot unmodified
  upstream `.img`/`.raw` OS images without touching disk files).
- `--backend qemu`: Spawns stock `qemu-system-riscv64 -machine virt` with a
  self-relocating RV64I shared-memory proxy stub (`memory-backend-file,share=on`),
  forwarding MMIO, PLIC pending interrupts, and VirtIO/NVMe DMA descriptors
  directly to QEMU's upstream `virtio-blk-device`, `nvme`, and `sdhci-pci`.

## Usage Examples

```sh
# Run unit and live qemu-system-riscv64 DMA integration tests:
python3 -m unittest discover -s tools/qemu_io_bridge -p 'test_*.py' -v

# Set HOST_IFACE to the host Ethernet interface connected to the FPGA.
sudo python3 tools/qemu_io_bridge/raptor_qemu_bridge.py \
  --transport raw-eth --iface "$HOST_IFACE" --backend qemu \
  --disk rootfs.ext4 --cidata cidata.img --nvme data.ext4

# Connect Verilator simulation over Unix socket to stock QEMU:
python3 tools/qemu_io_bridge/raptor_qemu_bridge.py \
  --transport unix --socket /tmp/raptor-rqio.sock --backend qemu \
  --blk-irq 1 --disk rootfs.ext4 --nvme data.ext4
```
