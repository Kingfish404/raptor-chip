# RV64 Mainline EBBR & U-Boot Netboot Guide (Zero to SSH)

Raptor boots mainline Linux, Ubuntu, Debian, Alpine, NetBSD, and FreeBSD through
one unified **EBBR firmware stack** with **zero custom Ethernet/TFTP bootloaders
and zero out-of-tree kernel drivers**:

```text
ebbr_bootrom (416 B / 504 B SMP) -> Stock OpenSBI (fw_dynamic) -> Stock U-Boot (S-mode)
  ├─ Path A (Netboot): VirtIO-Net DHCP -> TFTP boot.scr.uimg -> Image (+ initrd/NFS) -> SSH
  └─ Path B (Disk):    GPT ESP -> GRUB (BOOTRISCV64.EFI) -> Upstream Ubuntu .img + CIDATA -> SSH
```

The FPGA supplies only two board-specific artifacts: the tiny reset ROM
(`ebbr_bootrom.hex`) and a static hardware DTB (`raptor-ku15p-ebbr.dts`,
`raptor-ku15p-ebbr-smp2.dts`, or `raptor-ku5p-ebbr.dts`). KU15P maps 4 GiB DDR4
and KU5P maps 2 GiB DDR4. Both expose IO-coherent `dma-coherent` VirtIO/SDHCI/NVMe
devices, a 50 MHz NS16550 UART, a 1 MHz CLINT timebase, a Goldfish RTC, and a
DesignWare APB watchdog (`snps,dw-wdt`).
[OpenSBI handoff ABI][sbi] · [S-mode U-Boot][uboot] · [Ubuntu RISC-V images][ubuntu]

| Hardware | Physical address | PLIC IRQ |
| --- | --- | --- |
| BootROM / scratch SRAM | `0x20000000` / `0x20010000` | |
| CLINT / PLIC (31 sources) | `0x02000000` / `0x0c000000` | |
| NS16550 UART | `0x10000000` | 1 |
| Syscon finisher / Goldfish RTC | `0x00100000` / `0x00101000` | RTC 6 |
| Watchdog (`snps,dw-wdt`, FPGA boards) | `0x1000a000` | 8 |
| VirtIO block 0 (Ubuntu) / net | `0x10001000` / `0x10002000` | 3 / 2 |
| VirtIO RNG / block 1 (seed) | `0x10003000` / `0x10004000` | 5 / 7 |
| SDHCI | `0x42000000` | 4 |
| PCIe ECAM / MMIO (NVMe) | `0x41000000` / `0x50000000` | INTx 11–14 |

All six DMA devices declare `dma-coherent` and use the hardware IO-coherent path,
so stock `u-boot-qemu` and upstream Linux kernels work unmodified with L1/L2
write-back caches enabled. Syscon writes of `0x7777` reboot and `0x5555` power off.

## 1. Host Setup From Zero

### 1.1 Install host packages (Ubuntu / Debian host)

```sh
sudo apt update
sudo apt install -y \
  python3 make curl device-tree-compiler gcc-riscv64-unknown-elf \
  binutils-riscv64-unknown-elf openssh-client util-linux \
  qemu-system-riscv64 qemu-utils

# Optional: needed for FPGA LAN netboot (DHCP/NFS) and JTAG loading
sudo apt install -y dnsmasq nfs-kernel-server openocd mtools
```

Generate an Ed25519 SSH key if you do not already have one:

```sh
test -f ~/.ssh/id_ed25519 || ssh-keygen -t ed25519 -N "" -f ~/.ssh/id_ed25519
```

### 1.2 Configure the board LAN (`192.168.50.1/24`) for FPGA Netboot

Assign a static IP to the host Ethernet interface connected to the board (replace
`<HOST_IFACE>` with your NIC name, e.g. `eth0` or `enp3s0`):

```sh
sudo ip addr replace 192.168.50.1/24 dev <HOST_IFACE>
sudo ip link set <HOST_IFACE> up
```

Configure `dnsmasq` (for example in `/etc/dnsmasq.d/raptor.conf`) so stock U-Boot
receives its IP address, TFTP server address, and `boot.scr.uimg` filename via
standard DHCP:

```ini
interface=<HOST_IFACE>
bind-interfaces
dhcp-range=192.168.50.80,192.168.50.120,255.255.255.0,12h
dhcp-host=02:52:41:50:05:01,192.168.50.88
dhcp-host=02:52:41:50:15:01,192.168.50.90
dhcp-boot=boot.scr.uimg,raptor-host,192.168.50.1
```

If booting with an NFS root filesystem, export it in `/etc/exports` (use `async`
and `no_root_squash` to avoid per-write stalls):

```text
/srv/nfs/raptor 192.168.50.0/24(rw,async,no_subtree_check,no_root_squash)
```

```sh
sudo systemctl restart dnsmasq
sudo exportfs -ra
```

## 2. Fetch Latest Upstream OpenSBI & U-Boot

`linux/uboot_efi.py` pins the latest official Ubuntu archive stock packages and
verifies every `.deb` and unpacked binary by SHA-256:
- **OpenSBI**: `opensbi 1.9-1` (`fw_dynamic.bin`, SBI v3.0)
- **U-Boot**: `u-boot-qemu 2025.10-0ubuntu6` (`u-boot.bin`, S-mode with `EFI_LOADER`,
  `virtio-net`, `virtio-blk`, `nvme`, `sdhci`, DHCP/TFTP/PXE)

```sh
make -C linux ebbr-fetch ebbr-verify-upstream
make -C linux ebbr-bootrom ebbr-dtb ebbr-test
```

For multi-hart SMP bitstreams (`default-smp2` / `default-w4-l2-smp2`), pass
`EBBR_SMP=1` and `EBBR_DTS=dts/raptor-ku15p-ebbr-smp2.dts` so `ebbr_bootrom`
releases all secondary harts into OpenSBI HSM instead of parking them.

To pin another stock release (for example an LTS package or a future U-Boot
release), override `EBBR_FW`, `EBBR_UBOOT`, `EBBR_OPENSBI_SHA256`, and
`EBBR_UBOOT_SHA256` without editing any repository files. Set `EBBR_MIRROR` to
use a regional mirror.

## 3. Path A: Mainline U-Boot Netboot to SSH (Zero `netboot.c`)

Stock `u-boot-qemu` automatically performs `DHCP -> TFTP boot.scr.uimg` over
`virtio-net#0` whenever no local UEFI disk takes precedence. This replaces the
legacy custom `netboot.c` ARP/IPv4/TFTP loader.

### 3.1 Prepare the TFTP root (`boot.scr.uimg` + `pxelinux.cfg/default` + `Image`)

For **NFS root** on a real FPGA board:

```sh
make -C linux ebbr-netboot-prepare \
  EBBR_KERNEL=/path/to/Image \
  EBBR_NETBOOT_MODE=nfs \
  EBBR_NFS_SERVER=192.168.50.1 \
  EBBR_NFS_ROOT=/srv/nfs/raptor
```

Or for an **initrd / ramroot** or **VirtIO disk** root:

```sh
make -C linux ebbr-netboot-prepare \
  EBBR_KERNEL=/path/to/Image \
  EBBR_INITRD=/path/to/initrd.img \
  EBBR_NETBOOT_MODE=initrd
```

### 3.2 Serve TFTP on the host and boot the board

Start the built-in RFC 2348 (`blksize=1468`) read-only TFTP server:

```sh
sudo make -C linux ebbr-tftp-serve EBBR_TFTP_PORT=69
```

Load the EBBR firmware bundle once onto the board (Section 5 below). U-Boot will
automatically obtain its IP via DHCP, download `boot.scr.uimg` and `Image`, boot
Linux, mount the root filesystem, and start `sshd`.

### 3.3 Quick verification in QEMU (no FPGA hardware required)

Verify the exact `ebbr_bootrom (SMP=2) -> OpenSBI -> U-Boot -> TFTP -> Linux`
chain locally in QEMU before touching hardware:

```sh
make -C linux boot-qemu-netboot \
  EBBR_SMP=1 \
  EBBR_DTS=dts/raptor-ku15p-ebbr-smp2.dts \
  EBBR_DISK=/path/to/rootfs.ext4 \
  EBBR_LOG=/tmp/raptor-netboot.log
```

## 4. Path B: Unmodified Upstream Ubuntu `.img` (UEFI + `cidata` -> SSH)

Download an official Ubuntu 26.04 LTS (`resolute`) or 26.10 RISC-V server/cloud
image and verify it without modifying a single byte:

```sh
make -C linux verify-image EBBR_IMAGE=/path/to/ubuntu-26.04-server-cloudimg-riscv64.img
```

Create a NoCloud `cidata.img` seed disk that injects your SSH public key and
optional serial autologin (leaving the Ubuntu `.img` untouched):

```sh
python3 linux/uboot_efi.py cidata \
  --format fat16 \
  --ssh-key ~/.ssh/id_ed25519.pub \
  --report-boot \
  -o /tmp/cidata.img
```

Assemble the EBBR firmware bundle (add `EBBR_SMP=1` and
`EBBR_DTS=dts/raptor-ku15p-ebbr-smp2.dts` for dual-hart SMP):

```sh
make -C linux prepare-ebbr \
  EBBR_DTS=dts/raptor-ku15p-ebbr.dts \
  EBBR_CIDATA=/tmp/cidata.img
```

Verify the full chain (`ebbr_bootrom -> OpenSBI -> U-Boot -> GRUB -> upstream
vmlinuz/initrd -> cloud-init`) in a disposable QEMU snapshot:

```sh
make -C linux boot-qemu-ebbr \
  EBBR_IMAGE=/path/to/ubuntu-26.04-server-cloudimg-riscv64.img \
  EBBR_CIDATA=/tmp/cidata.img
```

## 5. Load Firmware onto the FPGA and SSH In

### 5.1 Attach RQIO dual-disk bridge (for Path B `.img` + `cidata.img` only)

Path A (pure NFS/initrd netboot) does **not** need RQIO. For Path B (booting a
disk `.img` over RQIO), leave the host bridge running during boot:

```sh
python3 tools/qemu_io_bridge/raptor_qemu_bridge.py \
  --transport udp --backend qemu \
  --disk /path/to/working.raw \
  --cidata /tmp/cidata.img \
  --blk-irq 3
```

### 5.2 Load `fw_dynamic.bin` + `u-boot.bin` + `ebbr.dtb` via JTAG SBA

Use a bitstream built with `ebbr_bootrom.hex` as `RomFile`:

```sh
make -C linux jtag-load-script EBBR_DTS=dts/raptor-ku15p-ebbr.dts
openocd -f /path/to/board-target.cfg -f linux/build/ebbr/load.tcl
```

Or run both steps together with `make -C linux boot-fpga-ebbr OPENOCD_CFG=...`.
Attach a serial terminal (`115200 8N1`) to watch OpenSBI, U-Boot, and Linux:

```sh
picocom -b 115200 /dev/serial/by-id/<BOARD-UART>
```

Alternative loading modes supported by `ebbr_bootrom.S`:
- **Memory-mapped Flash**: pass `EBBR_FLASH_HEADER=<aligned-phys-addr>` to
  `prepare-ebbr` and program `ebbr.flash` once for standalone cold boot.
- **UART fallback**: on a cold board without a DDR/Flash header, the ROM prints
  `EBBR\r\n` at 115200 8N1; send the bundle directly:
  ```sh
  stty -F "$UART" 115200 raw -echo -crtscts
  cat ebbr.header fw_dynamic.bin u-boot.bin ebbr.dtb > "$UART"
  ```

| DDR destination | Contents |
| --- | --- |
| `0x80000000` | Generic `fw_dynamic.bin` |
| `0x80200000` | S-mode `u-boot.bin` |
| `0x82000000` | `ebbr.dtb` |
| `0x82200000` | 32-byte `ebbr.header` (offset `+24` carries `"SMP0"` when `EBBR_SMP=1`) |

### 5.3 Connect over SSH (with fast multiplexing)

Add connection sharing to `~/.ssh/config` so repeated commands on 50–100 MHz FPGA
cores reuse a single SSH handshake:

```sshconfig
Host raptor-fpga
    HostName 192.168.50.90
    User ubuntu
    IdentityFile ~/.ssh/id_ed25519
    IdentitiesOnly yes
    Compression no
    ConnectTimeout 600
    ControlMaster auto
    ControlPersist 30m
    ControlPath ~/.ssh/raptor-%C
```

Then connect (use `User root` for NFS/Alpine roots, `User ubuntu` for `cidata`
Ubuntu cloud images; KU5P defaults to `192.168.50.88`):

```sh
ssh raptor-fpga "uname -a && nproc && ip -brief addr"
```

## 6. Troubleshooting Checklist

- **NFS mount fails with `Unknown parameter`**: keep `nfsroot=` strictly to
  `vers=3,tcp,nolock,rsize=32768,wsize=32768` (`pxe-prepare` generates this
  automatically; never put `noatime` inside `nfsroot=`).
- **U-Boot DHCP succeeds but TFTP says `File not found`**: confirm `dnsmasq`
  advertises `dhcp-boot=boot.scr.uimg,raptor-host,192.168.50.1` and
  `ebbr-tftp-serve` is running on UDP port 69 of `192.168.50.1`.
- **`apt` / TLS certificate errors after cold reset**: the FPGA Goldfish RTC is
  volatile across power cycles; sync the clock from the host if NTP has not yet
  converged:
  ```sh
  ssh raptor-fpga "sudo date -u -s '@$(date +%s)'"
  ```

[sbi]: https://github.com/riscv-software-src/opensbi/blob/master/include/sbi/fw_dynamic.h
[uboot]: https://docs.u-boot.org/en/latest/board/emulation/qemu-riscv.html
[ubuntu]: https://ubuntu.com/hardware/docs/boards/how-to/ubuntu_supported/qemu-riscv/
[release]: https://cdimage.ubuntu.com/releases/26.04/release/
[cloud]: https://cloud-images.ubuntu.com/releases/26.04/release-20261108/
