# Boot official Ubuntu 26 images with mainline EBBR

Use `ubuntu-ebbr-boot` for **Ubuntu 26.10** (default) or **26.04 LTS** on RV64.
Raptor boots the official RISC-V cloud disk through its EFI System Partition.
The disk supplies GRUB, the distribution kernel, its modules, the initrd and
the ext4 root. Only the Raptor handoff ROM is built locally.

```text
Raptor ROM -> OpenSBI fw_dynamic -> S-mode U-Boot -> BOOTRISCV64.EFI
           -> Ubuntu GRUB -> Ubuntu kernel + initrd -> cloud-init (NoCloud)
```

| Goal | Entry point from the repository root | Guest writes |
| --- | --- | --- |
| Verify a signed image | `make -C linux ubuntu-ebbr-fetch` | None |
| Run Ubuntu in QEMU | `make -C linux ubuntu-ebbr-boot` | Persistent qcow2 overlay |
| Run Ubuntu on KU15P | `make -C fpga/mlk-cu08-ku15p ubuntu-ebbr-boot` | Raw disk via UDP RQIO |
| Run Ubuntu on KU5P | `make -C fpga/rk-xcku5p-f ubuntu-ebbr-boot` | Raw disk via Ethernet RQIO |
| Test the entire boot chain once | `make -C linux boot-qemu-ebbr EBBR_IMAGE="$base"` | Disposable snapshot |

The verified base stays unchanged. Each guest gets its own read-only NoCloud
seed. Ubuntu can update its kernel and boot files through its package manager.
Both FPGA launchers require a [configured single-hart board](#boot-a-configured-single-hart-board).
For multi-hart systems and custom roots see the
[board distribution targets](../fpga/common/DISTRO.md).
[U-Boot network boot](#u-boot-network-boot) is a separate option for a supplied Linux Image.

## Host setup

On Ubuntu, install the host tools and prepare a public key for persistent boots.
The QEMU executable must support `-cpu rva23s64` and emit
`riscv,isa-extensions` in its device tree. The host distribution's default
version may be too old. Check `qemu-system-riscv64 -cpu help` first.

```sh
sudo apt update
sudo apt install -y python3 make curl device-tree-compiler gcc-riscv64-unknown-elf \
  binutils-riscv64-unknown-elf openssh-client util-linux qemu-system-misc \
  qemu-utils mtools gpgv ubuntu-keyring
test -f ~/.ssh/id_ed25519.pub || ssh-keygen -t ed25519 -f ~/.ssh/id_ed25519
```

## Select and verify a release

Run from the repository root. Use absolute paths for Make variables that name
files because `make -C` changes directory. On a non-Ubuntu host, supply
`UBUNTU_KEYRING` pointing to a trusted Ubuntu cloud image keyring. The download
uses curl's proxy environment and verifies `SHA256SUMS.gpg` with `gpgv` before
selecting the RISC-V server cloud disk. Both the GPT and the RV64 EFI fallback
are inspected and the image digest is checked again.

```sh
state="$HOME/.local/share/raptor/ubuntu-26.10"
make -C linux ubuntu-ebbr-fetch UBUNTU_SERIES=26.10 UBUNTU_STATE="$state"
make -C linux ubuntu-ebbr-fetch UBUNTU_SERIES=26.04
```

Choose `UBUNTU_SERIES=26.04` (Resolute LTS) or `26.10` (Stonking).
`UBUNTU_BUILD=release` follows the latest published release, including point
releases. Use `current` for a daily, `release-YYYYMMDD` for a dated release or
`YYYYMMDD` for a dated daily. Append the published `.N` suffix when present.
See Ubuntu's [Resolute releases][cloud] and [Stonking releases][stonking].

Each boot target includes the fetch step. To use a local file, set
`EBBR_IMAGE="$base"`. The signed manifest for that series and build is still
checked. To pin a previous base offline, also pass
`EBBR_IMAGE_SHA256="$digest"` using the digest already verified against that
build's signed manifest. Firmware must be cached for a fully offline boot.
Keep the base and its pathname intact. A changed digest requires a fresh
`UBUNTU_STATE`. This protects the installed system and its updates from a
moving release or daily alias.

## Boot QEMU and check SSH

QEMU 10.2.4 works with both series. The virt machine supplies its own
device tree. Its handoff ROM, OpenSBI and U-Boot match the FPGA workflow.
The example uses 26.10. For LTS, set `UBUNTU_SERIES=26.04` and use a
separate state directory for that series.

```sh
make -C linux ubuntu-ebbr-boot UBUNTU_STATE="$state" UBUNTU_SSH_PORT=2222
# In a second terminal, after cloud-init has installed the key
ssh -p 2222 ubuntu@127.0.0.1
```

Set `UBUNTU_SSH_KEY` to one OpenSSH public key. By default the launcher reads
`~/.ssh/id_ed25519.pub`. The separate read-only NoCloud disk provides the
Ubuntu user, key and DHCP for Ethernet. Serial autologin is disabled. The first
boot consumes the key. Use guest account tools to change it later. QEMU writes
only to `$state/qemu/disk.qcow2`, an overlay backed by the verified image.

To check a previously verified base without creating a persistent guest,
set `base` to the absolute image path printed by `ubuntu-ebbr-fetch` and run
`make -C linux boot-qemu-ebbr EBBR_IMAGE="$base"`. The check waits for
firmware, EFI, the generic kernel, the initrd and NoCloud evidence, then
rechecks the base digest. Use the default seed or generate a custom seed with
`--report-boot` so the guest reports the root and seed devices.

## Boot a configured single-hart board

Use the archive that matches the running bitstream. Both boards need the RAPT
UART loader, RV64 with Sv48 and vectors, DDR, coherent DMA, VirtIO-Net and RQIO.
Use a single-hart preset such as `default` and enable `VIRTIO_NET=1 QEMU_BRIDGE=1`
when building. Setting these options at launch cannot change a loaded design.
The launcher checks the manifest, timing pass, SHA-256 entries for the manifest,
bitstream and `board.dtb`, and the DTB's board identity, CPU count, MMU and DDR.

| Board | Archive bitstream | RAM at `0x80000000` | Additional build settings |
| --- | --- | --- | --- |
| MLK-CU08-KU15P | `rapt_cu08.bit` | 4 GiB | `CM005_BRIDGE=1 CM005_ETHERNET=1` |
| RK-XCKU5P-F | `rapt_rk.bit` | 2 GiB | `WITH_ETHERNET=1` |

Set `ARCHIVE` to the archive directory and `TARGET` to `*/<adapter-id>A`.
Use the matching channel B `UART` path under `/dev/serial/by-id/`, ending in
`_<adapter-id>-if01-port0`. CU08 uses a Xilinx adapter. RK accepts FTDI or
Xilinx. On a shared link set `IDLE_CHECK` to an executable that exits nonzero
if the downstream board is busy. The launcher checks the adapter before opening
the UART. It never flashes or resets the FPGA. Supply DHCP for the guest.
Neither TFTP nor NFS is required.

CU08 carries storage over UDP. Set `UBUNTU_SERVER` and `RQIO_PEER` if the
configured host and FPGA differ from `192.168.50.1` and `192.168.50.93`.

```sh
make -C fpga/mlk-cu08-ku15p ubuntu-ebbr-boot \
  UBUNTU_STATE="$state" UBUNTU_SERIES=26.10 UBUNTU_ARCHIVE="$ARCHIVE" \
  UART_PORT="$UART" HW_TARGET="$TARGET" UBUNTU_IDLE_CHECK="$IDLE_CHECK" \
  CM005_BRIDGE=1 CM005_ETHERNET=1 QEMU_BRIDGE=1
```

RK uses raw Ethernet frames (EtherType `0x88b5`). Set `IFACE` to the dedicated
Linux host interface on the same isolated Ethernet segment. The backend needs
permission to open a packet socket (`CAP_NET_RAW`). Ordinary RK builds default
to `QEMU_BRIDGE=0` and cannot supply the two VirtIO disks.

```sh
make -C fpga/rk-xcku5p-f ubuntu-ebbr-boot \
  UBUNTU_STATE="$state" UBUNTU_SERIES=26.10 UBUNTU_ARCHIVE="$ARCHIVE" \
  UART_PORT="$UART" HW_TARGET="$TARGET" UBUNTU_IDLE_CHECK="$IDLE_CHECK" \
  RQIO_IFACE="$IFACE" WITH_ETHERNET=1 QEMU_BRIDGE=1
```

Both targets accept `UBUNTU_SSH_KEY` for the cloud user's public key. The
custom RK root's test key does not apply to this guest. The corresponding
`tools/qemu_io_bridge/os_image_boot.py` commands are `ubuntu-ebbr ku15p` and
`ubuntu-ebbr ku5p`. For the latter, `--iface` supplies `RQIO_IFACE`.

The launcher waits for `RAPT ready` and interrupts automatic warm restore.
If already stopped at that ROM prompt, add `ROM_READY=1`. It checks the idle
hook immediately before loading, starts RQIO, uploads a CRC-checked warm bundle
and sets the Goldfish clock from host UTC in U-Boot. The boot ROM runs from
DDR at `0x82201000`. The DTB keeps the 4 MiB warm buffer at `0xbfc00000`
reserved. The launcher copies the archived ISA, CPU clock and UART clock and
removes unused PCIe and SDHCI nodes from the runtime DTB. All native trees,
including the CU08 SMP2 tree, share the [FPGA device definitions](../linux/dts/raptor-fpga-ebbr.dtsi).
They advertise a one-byte TX FIFO, a zero TX threshold and no loopback test.
U-Boot must write the RTC at `0x10009000` on both boards. Accessing the QEMU
virt RTC at `0x00101000` can fault on the FPGA.

Firmware runs at 115200 8N1. The stock GRUB menu may be hidden with zero
timeout. When GRUB supplies `console=ttyS0` without a speed, Linux uses 9600.
The launcher switches rates after the EFI device label and switches back at
Linux reboot. Use `UBUNTU_KERNEL_BAUD=115200` for an image that specifies it.
The FPGA default, `GRUB_TIMEOUTS=1`, interrupts the menu and uses GRUB's own
console to load Ubuntu's `/vmlinuz` and `/initrd.img` symlinks. This requires
the standard separate Ubuntu boot partition and `cloudimg-rootfs` label.
The transient command changes no file in the image. It selects `earlycon=sbi`
and 115200 baud, allows two hours for device discovery and limits udev to two
workers. Public systemd drop-ins allow 900 seconds for the module loader and
start cloud-init after the EFI mount and Netplan setup. Netplan runs after
systemd-tmpfiles and keeps both Ubuntu 26 post-start commands with two hours
for the udev reload. Both commands use `rd.multipath=0` because the initrd
reaches each disk over a single path.

On 26.10 the launcher waits for a D-Bus round trip, extends the bus timeout
and uses the installed module tree with `rd.driver.export=0`. It allows 900
seconds for Plymouth and cloud-init cleanup. The snap seed check and firmware
metadata refresh wait for their daemons. The command sets
`SNAPD_STANDBY_WAIT=30m` and gives fwupd two hours to start and refresh.
These settings last for one boot. The 26.04 command keeps only the early
boot settings and combines ordering rules to fit the 7.0 EFI stub's 1024-byte
limit. Pass the correct `UBUNTU_SERIES` when booting a pinned local file.

For a new FPGA guest the seed sets the SSH login grace period to 600
seconds and allows the per-user systemd manager 900 seconds to stop after
the last logout. The distribution's five-second logout deadline can expire
even with no interactive programs open. These drop-ins persist in the guest.

On first boot the guest uses a `tmpfiles.extra` credential to create a missing
`/etc/netplan/50-cloud-init.yaml` with the same DHCP policy as NoCloud. The
create-only rule leaves existing contents intact. Cloud-init processes the
seed, sees identical network settings and skips a second `netplan generate`.
That command can otherwise exceed the fixed `systemctl daemon-reload`
deadline on a 50 MHz hart. Only the guest writes its persistent configuration.
Keep secrets out of kernel arguments. The SSH public key goes on the seed.
Inspect `/proc/cmdline` and `systemctl cat cloud-init-main netplan-configure`
to check the effective settings after a package upgrade.

The stock upki client can time out after 30 seconds while transferring the
first multi-megabyte revocation filter. When the Ubuntu cache is empty and
the default endpoint is configured, the FPGA seed runs a short helper as
the unprivileged `upki` user. It fetches the manifest and base filter from
`https://upki.ubuntu.com/revocation/`, checks size and SHA-256, and publishes
only a complete, missing filter. Each HTTPS request has a five-minute limit.
On a network failure boot continues. The distribution's `upki-fetch.service`
verifies the filter, fetches deltas and handles subsequent updates. Inspect
`journalctl -u upki-fetch` and run `upki verify` to check the resulting cache.

With `GRUB_TIMEOUTS=0` the launcher lets GRUB run its original default entry.
On a 50 MHz hart the default 90-second timeout can expire before systemd
finds the BOOT and UEFI partitions, sending the guest to emergency mode.

Find the board's address from its Ethernet MAC and DHCP lease. The RQIO
endpoint belongs to the bridge and has a different address. Check the guest
with the following commands after connecting as `ubuntu`. On first boot at
50 MHz, allow hours for provisioning. The listening SSH socket can precede
a usable shell by tens of minutes. The seed requests the stock KVM and
DW watchdog modules. Loading the watchdog module leaves the watchdog disarmed.

```sh
ssh -o ConnectTimeout=1800 -o ServerAliveInterval=120 -o ServerAliveCountMax=60 \
  -o KexAlgorithms=curve25519-sha256 -o Ciphers=chacha20-poly1305@openssh.com "ubuntu@$GUEST"
# In the guest
cloud-init status --wait --long
uname -a
dpkg-query -W 'linux-image*'
ls -l /dev/kvm /dev/watchdog0
lsblk -f
findmnt /
ip -brief addr
systemctl --failed
sudo dmesg --level=err
sudo systemctl start packagekit.service  # if installed
sudo apt-get -o APT::Update::Error-Mode=any update
apt-cache policy linux-image-virtual linux-image-generic
```

Some cloud disks install `linux-image-virtual` and a versioned `-generic`
kernel. Check the installed package and candidates before changing the
metapackage. On 50 MHz the first APT index build can take hours. Starting
PackageKit first gives its D-Bus service time to initialize before Ubuntu's
four-second APT notification hook. Keep the SSH session alive through the
post-update cache builders.

Each board has a separate raw disk under `$state/ku15p/disk.raw` or
`$state/ku5p/disk.raw`. The launcher compares it sector by sector before first use.
Reuse the same state and base on subsequent boots. Check free space in both
`/` and `/boot` before upgrading kernels. Shut down cleanly
before making a backup or moving a working disk. The original cloud image
remains a separate recovery source.

### Keep RQIO alive while a disk is mounted

Each board command starts a separate RQIO backend. It reports its PID and
writes `rqio.log`, `uart.log` and `uart.index` beside its working disk.
The index records host Unix time, byte offset and length. Use `TRACE_BLK=1`
for a timestamped disk 0 request trace. On CU08 allow UDP port 9885.
The FPGA
supplies VirtIO-Net independently. RQIO serves the writable raw OS disk
on IRQ 3 and the read-only NoCloud disk on IRQ 7.

Use only one backend per disk and endpoint. Keep the host awake. The launcher
starts RQIO in a separate session. Losing the launcher also loses automated
RTC setup and baud changes, and a login manager can kill the whole session
on logout. Run the complete Make command in a user service for unattended
operation. From the repository root with the same variables as in the KU15P boot example,
use this command in place of the foreground launch.

```sh
mkdir -p "$state"
systemd-run --user --unit=raptor-ubuntu --service-type=exec \
  --working-directory="$PWD" --setenv="PATH=$PATH" -p ExitType=cgroup \
  -p "StandardOutput=append:$state/console.log" -p "StandardError=append:$state/console.log" \
  make -C fpga/mlk-cu08-ku15p ubuntu-ebbr-boot UBUNTU_STATE="$state" \
  UBUNTU_ARCHIVE="$ARCHIVE" UART_PORT="$UART" HW_TARGET="$TARGET" \
  UBUNTU_IDLE_CHECK="$IDLE_CHECK" CM005_BRIDGE=1 CM005_ETHERNET=1 QEMU_BRIDGE=1
systemctl --user status raptor-ubuntu
tail -F "$state/console.log"
```

Ensure the user manager survives logout and check the service before leaving
the board unattended. These transient services expire at host shutdown.
If you use a separate firmware loader, run only the following standalone disk
service for an already prepared instance. Set `SERVER` and `PEER` to the host
and FPGA RQIO addresses.

```sh
systemd-run --user --unit=raptor-rqio --collect --service-type=exec \
  /usr/bin/python3 -u "$PWD/tools/qemu_io_bridge/raptor_qemu_bridge.py" \
  --transport udp --backend builtin \
  --udp-bind "$SERVER:9885" --udp-peer "$PEER:9885" \
  --disk "$state/ku15p/disk.raw" --cidata "$state/ku15p/ebbr/cidata.img" --blk-irq 3
journalctl --user -u raptor-rqio -f
```

For a standalone RK disk service use `--transport raw-eth --iface "$IFACE"`
in place of the UDP transport and both address flags. Point both disk paths at
`$state/ku5p/` and ensure the service has packet socket access.

The backend rejects qcow2 files and concurrent writers. Use `--snapshot` only
for disposable testing. Keep RQIO running through a guest reboot. After a
guest shutdown has completed, stop the corresponding service with
`systemctl --user stop raptor-ubuntu` or `systemctl --user stop raptor-rqio`.
For a foreground launch, send SIGTERM to the recorded backend PID after
shutdown. Stopping it under a mounted root can lose writes or hang the hart.

## Firmware and device trees

[Firmware preparation](../linux/ebbr_firmware.py) verifies the pinned Ubuntu
archive packages and extracted binaries by SHA-256. The
[command line](../linux/uboot_efi.py) also exposes image inspection, seed
creation, firmware packaging and QEMU checks.

The pinned versions are listed below.

- **OpenSBI** `opensbi 1.9-1` (`fw_dynamic.bin`, SBI v3.0)
- **U-Boot** `u-boot-qemu 2025.10-0ubuntu6` (`u-boot.bin`, S-mode with `EFI_LOADER`,
  `virtio-net`, `virtio-blk`, `nvme`, `sdhci`, DHCP/TFTP/PXE)

```sh
make -C linux ebbr-fetch ebbr-verify-upstream
make -C linux ebbr-bootrom ebbr-dtb ebbr-test
```

For multi-hart SMP bitstreams (`default-smp2` / `default-w4-l2-smp2`), pass
`EBBR_SMP=1` and `EBBR_DTS=dts/raptor-ku15p-ebbr-smp2.dts` so `ebbr_bootrom`
releases all secondary harts into OpenSBI HSM instead of parking them.

For the lower-level `prepare-ebbr` target, pin another stock release (for example an LTS package or a future U-Boot
release) by overriding `EBBR_FW`, `EBBR_UBOOT`, `EBBR_OPENSBI_SHA256`, and
`EBBR_UBOOT_SHA256` without editing any repository files. Set `EBBR_MIRROR` to
use a regional mirror for `ebbr-fetch`. The Ubuntu launcher uses the pinned pair.

The static trees describe 4 GiB DDR on KU15P and 2 GiB on KU5P.
Use the tree matching the configured hardware. The FPGA Ubuntu launcher
removes unused PCIe and SDHCI nodes. A QEMU guest uses the FDT generated
by its own virt machine, including its own interrupt assignments.

| Hardware | Physical address | PLIC IRQ |
| --- | --- | --- |
| BootROM / native FPGA scratch SRAM | `0x20000000` / `0x0f000000` | |
| CLINT / PLIC (31 sources) | `0x02000000` / `0x0c000000` | |
| NS16550 UART | `0x10000000` | 1 |
| Syscon finisher / Goldfish RTC | `0x00100000` / `0x10009000` (FPGA), `0x00101000` (generic) | RTC 6 |
| Watchdog (`snps,dw-wdt`, FPGA boards) | `0x1000a000` | 8 |
| VirtIO block 0 (Ubuntu) / net | `0x10001000` / `0x10002000` | 3 / 2 |
| VirtIO RNG / block 1 (seed) | `0x10003000` / `0x10004000` | 5 / 7 |
| SDHCI | `0x42000000` | 4 |
| PCIe ECAM / MMIO (NVMe) | `0x41000000` / `0x50000000` | INTx 11–14 |

### Dedicated EBBR ROM loading

These commands apply only to a bitstream that already uses
`ebbr_bootrom.hex` as `RomFile`. The RAPT UART workflow above loads a warm
bundle and needs none of these steps. For a dedicated EBBR ROM, generate
the OpenOCD script with the matching hardware DTS.

```sh
make -C linux jtag-load-script EBBR_DTS=dts/raptor-ku15p-ebbr.dts
openocd -f "$OPENOCD_CFG" -f linux/build/ebbr/load.tcl
```

The combined `boot-fpga-ebbr` target takes the same `EBBR_DTS` and
`OPENOCD_CFG` settings. Use a 115200 8N1 serial terminal for firmware logs.

```sh
picocom -b 115200 "$UART"
```

The dedicated ROM also supports flash and a UART fallback.

- **Memory-mapped flash** accepts `EBBR_FLASH_HEADER=<aligned-phys-addr>` at
  `prepare-ebbr` time. Program `ebbr.flash` once for standalone cold boot.
- **UART fallback** runs on a cold board without a DDR or flash header. The ROM prints
  `EBBR\r\n` at 115200 8N1. Close any terminal using the UART and send the bundle.
  ```sh
  stty -F "$UART" 115200 raw -echo -crtscts
  (cd linux/build/ebbr && cat ebbr.header fw_dynamic.bin u-boot.bin ebbr.dtb) > "$UART"
  ```

| DDR destination | Contents |
| --- | --- |
| `0x80000000` | Generic `fw_dynamic.bin` |
| `0x80200000` | S-mode `u-boot.bin` |
| `0x82000000` | `ebbr.dtb` |
| `0x82200000` | 32-byte `ebbr.header` (the ROM writes `"SMP0"` at offset `+24` when `EBBR_SMP=1`) |

## U-Boot network boot

Use this path for a separate Linux `Image` suitable for `booti` and a matching
initrd, NFS export or block root. Supply the necessary drivers before mounting
root. An EFI `vmlinuz` may require an EFI loader or decompression. The
[U-Boot TFTP server](../linux/ebbr_netboot.py) serves a directory of boot
files. The [board RAM loader](../fpga/common/scripts/netboot.py) serves a
different protocol with a per-boot list of approved payloads.

For a local check, use a kernel and initrd that start an interactive shell or
login service. QEMU provides DHCP and TFTP internally. This test uses a
two-hart handoff ROM and checks serial milestones up to the shell or login prompt.

```sh
make -C linux ebbr-netboot-prepare EBBR_KERNEL="$IMAGE" EBBR_INITRD="$INITRD" \
  EBBR_NETBOOT_MODE=initrd
make -C linux boot-qemu-netboot EBBR_SMP=1 EBBR_DTS=dts/raptor-ku15p-ebbr-smp2.dts
```

For a disk root use `EBBR_NETBOOT_MODE=disk` during preparation and pass a
partitioned `EBBR_DISK` with root on `/dev/vda1` to `boot-qemu-netboot`.
For a board on an isolated LAN, configure DHCP to advertise
`boot.scr.uimg` and the host TFTP address. Provide an NFS export if needed.
An example NFS setup uses the following commands on the host.

```sh
make -C linux ebbr-netboot-prepare EBBR_KERNEL="$IMAGE" EBBR_NETBOOT_MODE=nfs \
  EBBR_NFS_SERVER=192.168.50.1 EBBR_NFS_ROOT=/srv/nfs/raptor
sudo make -C linux ebbr-tftp-serve EBBR_TFTP_HOST=192.168.50.1 EBBR_TFTP_PORT=69
```

Use the matching firmware and hardware tree and select network boot in U-Boot.
The generated tree contains `Image`, `boot.cmd`, `boot.scr.uimg` and
`pxelinux.cfg/default`. Keep NFS options in `nfsroot=` compatible with the
kernel. SSH availability depends on the supplied root filesystem.

[OpenSBI handoff ABI][sbi] and [S-mode U-Boot][uboot] describe the firmware interface.

[sbi]: https://github.com/riscv-software-src/opensbi/blob/master/include/sbi/fw_dynamic.h
[uboot]: https://docs.u-boot.org/en/latest/board/emulation/qemu-riscv.html
[cloud]: https://cloud-images.ubuntu.com/releases/resolute/
[stonking]: https://cloud-images.ubuntu.com/releases/stonking/
