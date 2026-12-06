# RV64 EBBR boot on Raptor

The FPGA supplies two board-specific artifacts. The reset ROM loads generic OpenSBI, S-mode
U-Boot and a static hardware DTB into DDR. The DTB describes the board to every later stage.
The KU15P tree describes 4 GiB, the KU5P and unified trees describe 2 GiB. All three describe
one RVA23 hart, a 50 MHz UART clock and a 1 MHz timebase.

OpenSBI enters the stock `qemu-riscv64_smode` U-Boot at supervisor privilege. U-Boot discovers
the EFI System Partition (ESP) by GPT type and runs `EFI/BOOT/BOOTRISCV64.EFI`. Ubuntu's GRUB
loads the distribution's generic kernel and initrd. The initrd mounts the image's ext4 root.
Cloud-init reads its NoCloud configuration from a separate disk labelled `CIDATA`.
[OpenSBI handoff ABI][sbi] · [S-mode U-Boot][uboot] · [Ubuntu RISC-V images][ubuntu]

| Hardware | Physical address | PLIC IRQ |
| --- | --- | --- |
| BootROM / scratch SRAM | `0x20000000` / `0x20010000` | |
| CLINT / PLIC (31 sources) | `0x02000000` / `0x0c000000` | |
| NS16550 UART | `0x10000000` | 1 |
| Syscon finisher / Goldfish RTC | `0x00100000` / `0x00101000` | RTC 6 |
| VirtIO block 0 (Ubuntu) / net | `0x10001000` / `0x10002000` | 3 / 2 |
| VirtIO RNG / block 1 (seed) | `0x10003000` / `0x10004000` | 5 / 7 |
| SDHCI | `0x42000000` | 4 |
| PCIe ECAM / MMIO (NVMe) | `0x41000000` / `0x50000000` | INTx 11–14 |

All six DMA devices declare `dma-coherent` and require the IO-coherent hardware path. Syscon
writes of `0x7777` reboot and `0x5555` power off.

## Prepare and verify

From the repository root, use Python 3.11+, GNU Make 4.3+, RV64 bare-metal GCC and binutils,
`dtc`, `curl`, `dpkg-deb`, mtools and `blkid`. QEMU tests also use `qemu-system-riscv64` with
`rva23s64` support, `qemu-img` for QCOW2, and `genisoimage` for the legacy ISO test.

```sh
make -C linux ebbr-fetch ebbr-verify-upstream
make -C linux ebbr-bootrom ebbr-dtb ebbr-cidata ebbr-test
make -C linux prepare-ebbr EBBR_DTS=dts/raptor-ku15p-ebbr.dts
make -C linux verify-image EBBR_IMAGE=/path/to/ubuntu.img
```

The fetch target checks pinned Ubuntu package and binary SHA-256 digests. Preparation copies
`opensbi` 1.8.1-1 and `u-boot-qemu` 2025.10-0ubuntu2.2 byte for byte and writes
`linux/build/ebbr/manifest.json`. For another stock release, supply `EBBR_FW`, `EBBR_UBOOT`,
`EBBR_OPENSBI_SHA256` and `EBBR_UBOOT_SHA256` from a trusted package. Set `EBBR_MIRROR` to
use another Ubuntu archive. Select `dts/raptor-ku5p-ebbr.dts` for KU5P.

To provision an SSH key, create a seed and pass its path as `EBBR_CIDATA` when preparing or
booting. The QEMU acceptance test uses the serial report enabled below.

```sh
python3 linux/uboot_efi.py cidata --format fat16 --no-serial-autologin --report-boot \
    --ssh-key ~/.ssh/id_ed25519.pub -o /tmp/cidata.img
```

Use an official generic RISC-V preinstalled server image or server cloud image. For an
`.img.xz`, check the archive against Ubuntu's signed `SHA256SUMS` before decompression.
`verify-image` checks the protective MBR, primary GPT and table CRCs, an ext4 Linux partition
and the RV64 PE32+ EFI application inside the FAT ESP. It hashes the input before and after.
Set `EBBR_IMAGE_SHA256` to check a published digest of the actual input file.
[Ubuntu server release][release] · [Ubuntu cloud release][cloud]

## Run in QEMU

```sh
make -C linux boot-qemu-ebbr EBBR_IMAGE=/path/to/ubuntu.img
```

The test starts the actual reset ROM at `0x20000000`. QEMU supplies its own hardware DTB because
its timer and IRQ wiring differ from the FPGA. Both disks use disposable QEMU snapshots. The
test checks serial evidence for EFI, the generic kernel and initrd, and compares the fallback
loader with Ubuntu's GRUB or looks for a GRUB banner. Cloud-init reports its selected seed
and the mounted ext4 root through sysfs. Success requires block 0 for Ubuntu, block 1 for
NoCloud and an unchanged image SHA-256. Linux device letters depend on probe order.

## Load an FPGA

Use an RV64 bitstream with `ebbr_bootrom.hex` as the native bus `RomFile` and the device map
above. The hex file contains little-endian 64-bit ROM words. Attach a working copy or a
copy-on-write backing of the Ubuntu disk to block 0 and `cidata.img` to block 1. For a raw-only
disk backend, use the decompressed server image or convert the cloud disk to a separate raw file.
On a dual-block RQIO build, start the host bridge and leave it running during the JTAG load.

```sh
python3 tools/qemu_io_bridge/raptor_qemu_bridge.py --transport udp --backend qemu \
    --disk /path/to/working.raw --cidata linux/build/ebbr/cidata.img --blk-irq 3
```

```sh
make -C linux jtag-load-script EBBR_DTS=dts/raptor-ku15p-ebbr.dts
openocd -f /path/to/board-target.cfg -f linux/build/ebbr/load.tcl
```

The board config selects the adapter and hart 0. The script resets and halts the hart, loads and
verifies the three DDR slots over physical SBA, publishes the header last and resumes at reset.
`boot-fpga-ebbr` runs both steps with `OPENOCD_CFG` and the selected `EBBR_DTS`.

| DDR destination | Contents |
| --- | --- |
| `0x80000000` | Generic `fw_dynamic.bin` |
| `0x80200000` | S-mode `u-boot.bin` |
| `0x82000000` | `ebbr.dtb` |
| `0x82200000` | 32-byte `ebbr.header` |

The header is little-endian `<4sIIIQQ`. Bytes 0–3 are ASCII `EBBR`. Bytes 4–15 hold the
three payload lengths in slot order. Bytes 16–23 hold the packed source address (zero commits
preloaded DDR). Bytes 24–31 are reserved and zero. A previous stage can also enter with
preloaded slots, `a1 = 0x82000000` and a valid `a2`. Hart 0 checks the DTB magic, executes
`fence.i`, and jumps to OpenSBI with `a0 = mhartid`, `a1 = DTB` and `a2` pointing into ROM.
The six aligned RV64 words are `0x4942534f, 2, 0x80200000, 1, 0, 0`. Other harts park in WFI.

For mapped flash, set `EBBR_FLASH_HEADER` to its readable, 8-byte-aligned physical address
when preparing the bundle. Program the emitted `ebbr.flash` there and use the matching ROM.
The ROM copies the three packed payloads to their slots. SDHCI block storage is available to
U-Boot and Linux. The reset ROM's flash mode reads a memory-mapped byte stream.

On a cold board without a committed image, the UART prints `EBBR\r\n`. After the banner, send
the header followed immediately by the three raw payloads at 115200 8N1. For example, with
`UART` set to the serial device, run the following from the bundle directory.

```sh
stty -F "$UART" 115200 raw -echo -crtscts
cat ebbr.header fw_dynamic.bin u-boot.bin ebbr.dtb > "$UART"
```

[sbi]: https://github.com/riscv-software-src/opensbi/blob/master/include/sbi/fw_dynamic.h
[uboot]: https://docs.u-boot.org/en/latest/board/emulation/qemu-riscv.html
[ubuntu]: https://ubuntu.com/hardware/docs/boards/how-to/ubuntu_supported/qemu-riscv/
[release]: https://cdimage.ubuntu.com/releases/26.04/release/
[cloud]: https://cloud-images.ubuntu.com/releases/26.04/release-20261108/
