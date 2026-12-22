# Linux distribution boot on FPGA

Start with [mainline EBBR](../../docs/ebbr.md) for official, unmodified
**Ubuntu 26.10 or 26.04 LTS** images. Run `make -C linux ubuntu-ebbr-boot`
for QEMU or follow the guide's `ubuntu-ebbr-boot` instructions for a configured
single-hart KU15P. Ubuntu boots its own kernel and initrd through U-Boot and
GRUB. A separate NoCloud seed supplies the guest configuration. Writes go to
a QEMU overlay or a KU15P raw copy, leaving the verified image unchanged.

## Legacy / Optional custom kernel and extracted rootfs

The board targets below use [`distro.py`](scripts/distro.py) and
[`distro_lib`](scripts/distro_lib/) for KU5P, SMP, custom storage or a shared
kernel across Ubuntu, Debian and Alpine. They can build a board kernel and
extract a distribution rootfs. The EBBR image workflow skips both steps.
For LiteX BIOS and Buildroot, see [LiteX netboot](../litex/NETBOOT.md).

The `ubuntu-boot`, `debian-boot` and `alpine-boot` targets use each board's SystemVerilog SoC.
Shared code, Linux sources, and benchmark tools live under `fpga/common/`; board
profiles select the physical NIC, MAC address, loader IP, and hostname. The boot chain is
boot ROM -> small RAM TFTP loader -> OpenSBI/Linux -> Ethernet -> distribution `/sbin/init`
(`systemd` for Ubuntu 26.10 / Debian 13 `Trixie`, `OpenRC` + `BusyBox` + `musl` for
Alpine 3.24) over persistent NFS, DDR4 `squashfs` (`OverlayFS`), DDR4 `ramroot`, or
VirtIO/NVMe/SDHCI block storage. The default preset is RV64 `default` (RVA23U64/RVA23S64;
Debian 13 and Alpine 3.24 are RV64GC and also run on non-vector presets such as `small`
and `middle`), 50 MHz, a 1 MHz CLINT timebase and a 115200-baud console. KU5P has
2 GiB of DDR4 and KU15P has 4 GiB.
The default CPU NIC on both boards is the RTL VirtIO-MMIO network device at
`0x10002000`, PLIC IRQ 2. KU5P connects it to the onboard gigabit MAC
(`02:52:41:50:05:01`). KU15P connects it to the third port of the CM005 switch
(`02:52:41:50:15:01`), alongside the A/B forwarding ports. U-Boot, Ubuntu
`linux-image-generic`, Debian, Alpine, FreeBSD and NetBSD can use their standard
VirtIO drivers. The distribution targets build mainline Linux `7.3.5` from the
RISC-V defconfig and the common configuration fragment with standard mainline
`virtio_mmio` / `virtio_net` and `snps,dw-wdt` drivers (no out-of-tree NIC
drivers or kernel patches). The three Linux distributions share the resulting
VirtIO kernel. [Kernel configuration](linux/distro.config)

Programming KU15P reconfigures the FPGA and temporarily interrupts any network
using its A/B bridge. Schedule that operation after dependent KU5P work has
finished; starting/stopping the Linux CPU NIC does not reset those links.

Additional host prerequisites are `riscv64-linux-gnu-gcc`, kernel build tools
(`make`, `bison`, `flex`, `bc`, `libssl-dev`, `libelf-dev`), `curl`, `dtc`,
`nfs-kernel-server`, `ssh-keygen`, and the initialized OpenSBI source under
`third_party/riscv-software-src/opensbi`. The board network must already provide
DHCP; the defaults assume the host is `192.168.50.1/24`.

```sh
# Use a build host with the required Vivado/device support.
make -C fpga/rk-xcku5p-f ethernet-test
make -C fpga/rk-xcku5p-f ubuntu-test
make -C fpga/rk-xcku5p-f ubuntu-bitstream

# On the UART/NFS host; official source archives are SHA-256 verified.
make -C fpga/rk-xcku5p-f ubuntu-kernel JOBS=8
make -C fpga/rk-xcku5p-f ubuntu-rootfs
make -C fpga/rk-xcku5p-f ubuntu-bundle ubuntu-check
make -C fpga/rk-xcku5p-f ubuntu-serve

# Program a matching timing-validated bitstream on the selected JTAG target.
make -C fpga/rk-xcku5p-f ubuntu-load HW_TARGET='*/<KU5P-JTAG-ID>'
make -C fpga/rk-xcku5p-f ubuntu-boot \
  UART_PORT='/dev/serial/by-id/<KU5P-UART>'

# Equivalent targets exist for Debian 13 (debian-*) and Alpine 3.24 (alpine-*),
# including *-apps to pre-install static RV64 app/ benchmarks under /opt/raptor:
make -C fpga/rk-xcku5p-f debian-rootfs debian-apps debian-bundle debian-check
make -C fpga/rk-xcku5p-f alpine-rootfs alpine-apps alpine-bundle alpine-check

# Lightweight multi-hart SMP verification uses Alpine 3.24 + DDR4 SquashFS by default
# (SMP_RAPT_CONFIG defaults to default-smp2 on KU15P and small-smp2 on KU5P, with
# /usr/local/bin/raptor-smp-check pre-installed):
make -C fpga/mlk-cu08-ku15p alpine-smp-bitstream
make -C fpga/mlk-cu08-ku15p alpine-smp-rootfs alpine-smp-bundle alpine-smp-check
make -C fpga/mlk-cu08-ku15p alpine-smp-load HW_TARGET='*/<KU15P-JTAG-ID>'
make -C fpga/mlk-cu08-ku15p alpine-smp-boot \
  UART_PORT='/dev/serial/by-id/<KU15P-UART>'
```

`ubuntu-rootfs` uses sudo to preserve the official Ubuntu file ownership and
modes. Its default persistent directory is `build/ubuntu/rootfs`. The overlay
replaces disk-specific fstab entries, disables cloud-init, keeps the kernel's
network configuration while systemd-networkd starts, and enables root autologin
on the **serial console**. On KU5P, `UBUNTU_SSH_KEY` defaults to the checked-in
[`keys/ubuntu-test.pub`](../rk-xcku5p-f/keys/ubuntu-test.pub), a test public key.
Select your own key with `UBUNTU_SSH_KEY=/path/to/your.pub` or set
`UBUNTU_SSH_KEY=` to omit authorized-key provisioning. KU15P has no
default key for `ubuntu-rootfs`. This setting is independent of the
Ubuntu cloud guest's default `~/.ssh/id_ed25519.pub` for `ubuntu-ebbr-boot`.
The selected public key goes into root's `authorized_keys` with mode 0600
inside a 0700 `.ssh` directory.
The rootfs manifest records the key's SHA-256. Different rootfs inputs require
a new rootfs directory, preserving the existing persistent installation.
The key enables root SSH; password SSH is disabled when a key is provisioned.
Provisioning generates unique SSH host keys for this rootfs on the
host, avoiding slow first-boot RSA generation on the board. They remain in the
NFS root; do not clone that tree to another board without regenerating its host
keys. The SSH service creates any missing keys. Journald uses a bounded volatile
journal. Ubuntu's package manager,
glibc and systemd remain the distribution versions.

Serial login and SSH authentication allow ten minutes for initialization on the 50 MHz core. The
profile suppresses dynamic news, cloud, firmware and system-summary MOTD scripts;
the basic banner and reboot notices remain.
The user manager also allows ten minutes for unit startup; D-Bus clients use
`SYSTEMD_BUS_TIMEOUT=600`. The GPG SSH-agent, snap session socket and Launchpad
cache-clean timer are disabled in this serial profile. The normal user manager
and D-Bus session remain enabled.
APT's optional Pro news/cache, PackageKit, AppStream, command-suggestion and
MOTD hooks are disabled. Package indexes, repository signature checks, debconf,
needrestart and package-maintainer scripts retain their normal behavior.

The Ubuntu rootfs profile retains the fstab and serial-getty generators and
masks the other cloud-image generators. Their combined startup work exceeds
systemd's 90-second generator-batch deadline on this core. SSH runs
as `ssh.service`, without socket activation. Service startup waits are ten
minutes; device waits are thirty minutes to allow serial-device coldplug on the
50 MHz core. Coldplug prioritizes tty/net, with two workers and a ten-minute
event timeout; all other devices are still processed. The kernel omits
virtual terminals and loop block devices;
the UART console and Unix98 PTYs remain available. Cloud provisioning, snap/LXD
services, disk-management
daemons, local-display setup, duplicate syslog, fwupd firmware refresh, and
background apt/Ubuntu Pro tasks are masked; explicit apt commands remain
available. Module-loading units
are skipped when `/proc/modules` is absent, and Plymouth cleanup is skipped
unless its daemon is running. These are configuration files under
`/etc/systemd`; the distribution binaries are unchanged. Enabling one of these
features later requires removing its corresponding masks and providing its
hardware or service dependencies.

DNS uses the configured server directly through `/etc/resolv.conf` and the
distribution's `files dns` NSS configuration; `systemd-resolved` is masked.

The SoC instantiates a volatile `rapt_goldfish_rtc` (`0x10009000`, PLIC IRQ 6),
and `distro.py boot` stamps `/chosen/raptor,host-epoch` (plus optional
`--http-proxy` / `UBUNTU_HTTP_PROXY` and `--apt-mirror` / `UBUNTU_APT_MIRROR`
settings) into the temporary DTB for early `raptor-boot-env` synchronization
(`systemd` unit on Ubuntu/Debian, `OpenRC` boot script on Alpine). When a proxy
URL is passed (or relayed from `127.0.0.1` via `distro.py proxy`), `raptor-boot-env`
configures `/etc/profile.d/raptor-proxy.sh`, `/etc/apt/apt.conf.d/98-raptor-proxy.conf`,
and `/etc/ssh/sshd_config.d/98-raptor-proxy.conf` (`SetEnv`), so serial logins,
interactive SSH sessions, and non-interactive `ssh root@<ip> 'apk add ...'` /
`apt-get` commands all inherit internet proxy access automatically. NFSv3 root
mounts include `nolock` so `apk` and `dpkg` database locks work locally without
requiring `rpcbind`/`rpc.statd`. Because the boards have no battery-backed RTC
across standalone resets, if booting without `distro.py boot` or NTP, set the
board's clock from a host with correct time before using `apk`, `apt`, or TLS:

```sh
ssh root@192.168.50.88 "date -u -s '@$(date +%s)'"
```

For a userspace and package-persistence check on Ubuntu/Debian (`apt-get`) or
Alpine (`apk`), run these commands in the board's serial or SSH shell:

```sh
# Ubuntu 26.10 / Debian 13:
systemctl is-active ssh.service
apt-get --error-on=any update
apt-get install -y --no-install-recommends hello

# Alpine 3.24 (persistent over NFS when booted with UBUNTU_ROOT_DEVICE=nfs):
apk update && apk add curl htop
curl -sSI https://alpinelinux.org | head -n 5
printf 'Raptor Linux\n' > /root/persistence-check.txt
sync
```

After another FPGA load and Ubuntu boot using the same NFS root, check
`dpkg-query -W hello`, `hello` and `cat /root/persistence-check.txt`. The
50 MHz core takes minutes to initialize userspace and process package indexes;
the firmware transfer alone is much shorter.

`ubuntu-serve` installs a runtime NFS export for this tree and
`UBUNTU_CLIENT=192.168.50.0/24`; `ubuntu-unserve` removes that export. It does not
provide DHCP, DNS or NAT. Use `UBUNTU_SERVER`, `UBUNTU_CLIENT`, `UBUNTU_ROOTFS` and
`UBUNTU_OUTPUT` consistently if overriding the defaults. Rootfs contents persist
across board resets; an existing rootfs with different provisioning inputs is
rejected rather than overwritten.

The default boot bundle contains a kernel with VirtIO-MMIO, virtio-net and the NFS client
built in, an empty embedded initramfs, OpenSBI `fw_payload.bin`, and a board DTB with
`root=/dev/nfs ... init=/sbin/init`. Each boot injects fresh host entropy and
`/chosen/raptor,host-epoch` into a temporary DTB. By default the ROM receives only
a small TFTP loader at `0x8f000000`; firmware and DTB travel over Ethernet with
1024-byte TFTP blocks, retries and whole-file size/CRC checks. The host serves only those two
files on `UBUNTU_SERVER:UBUNTU_TFTP_PORT` (default UDP 6969), using ephemeral
transfer ports. Reserve `UBUNTU_BOOT_IP` (default `192.168.50.88`) for this MAC on
the same LAN; Linux subsequently obtains its address by DHCP. The existing NFS
and DHCP services remain in use. This path needs no separately installed TFTP
server and does not require privileged port binding.

For a serial-only fallback, set `UBUNTU_TRANSPORT=uart`: the RAM uploader uses
`UBUNTU_UPLOAD_BAUD=312500`, or set that rate to `115200` for the ROM protocol.
The console stays at 115200 baud with TFTP. The DTB resides at `0x8fff0000`;
payload size checks prevent overlap with the loaders and DTB.

Validation separates software artifacts from FPGA acceptance. `ubuntu-check`
verifies hashes, the board DTB, PHY mode and NFS/systemd boot arguments. Board
acceptance additionally requires a routed timing pass, DDR initialization,
Ethernet/DHCP, an NFS root mount and an Ubuntu systemd login. Record the
bitstream, firmware and rootfs manifests with that result. A small-module timing
pass or a QEMU userspace boot is not whole-board validation.

### Access and profiling

For repeated commands, use SSH connection sharing and batch commands in one
shell session. Keep the control socket in a private directory and retain host-key
verification and public-key authentication:

```sshconfig
Host raptor-ku5p
    HostName 192.168.50.88
    User root
    IdentityFile ~/.ssh/id_ed25519
    IdentitiesOnly yes
    Compression no
    ConnectTimeout 600
    ControlMaster auto
    ControlPersist 15m
    ControlPath ~/.ssh/raptor-%C
```

The Ubuntu profile disables SSH DNS lookup and GSSAPI authentication while
retaining PAM account/session handling. CPU, session setup and NFS costs should
be measured separately; a new SSH connection is not a cold-boot measurement.
Use the [benchmark tools](tests/ubuntu_bench/README.md) for repeatable
CoreMark/Embench measurements. Keep per-run results, traces, build identities
and acceptance logs outside the source tree.

The board kernel omits legacy PTYs, block throttling, IPsec ESP and ftrace.
The latter two pulled in expensive boot-time crypto/trace work on the 50 MHz
core. Unix98 PTYs, normal kernel logs, stack traces, getrandom and userspace
SSH/TLS remain available. The kernel uses a 100 Hz scheduler tick to reduce
periodic interrupt overhead on the single 50 MHz core.

For KU5P physical Ethernet checks, see its [board documentation](../rk-xcku5p-f/README.md).

For KU15P, use the same `ubuntu-*` sequence with `-C fpga/mlk-cu08-ku15p`.
Supply `UBUNTU_SSH_KEY=/path/to/your.pub` when preparing its separate rootfs;
the KU15P flow has no default authorized key. Its loader address defaults to
`192.168.50.90` and hostname to `raptor-ku15p`. Reserve that address and provide
DHCP for its distinct MAC. Keep each board's `UBUNTU_OUTPUT`, rootfs, JTAG ID,
UART and runtime NFS export separate.

`UBUNTU_BOARD_BUILD=/path/to/board-build` selects a copied implementation
manifest and DTB. Their board, preset, clock, networking configuration and DTB
hash must match the request. `UBUNTU_KERNEL_DIR=/path/to/kernel-artifacts`
reuses a manifest-verified kernel. For a distribution Image with modular
VirtIO drivers, supply its matching initramfs via `UBUNTU_INITRD` or
`distro.py --initrd`. TFTP transfers the initramfs alongside the payload.
UART stages it at the ROM's 115200 baud before starting the kernel.
An early NFS or block-root boot needs its transport, network or storage drivers
available before mounting root. The shared builder uses upstream VirtIO
or LiteEth. A profile requiring a private NIC driver must supply a compatible
prebuilt kernel. See the [kernel checks](scripts/distro_lib/kernel.py).

Run the common host checks with `make -C fpga/mlk-cu08-ku15p ubuntu-test` or the
same target on KU5P. Run CM005 packet/switch/MMIO tests with the configured
LiteX Python environment:

```sh
fpga/litex/.venv/bin/python -m unittest discover \
  -s fpga/litex/tests -p 'test_cm005_*.py'
```

## Standard DMA block devices, VirtIO-MMIO NIC and RQIO host bridge

[`distro.config`](linux/distro.config) also builds in upstream mainline drivers for:

- **VirtIO-MMIO v2** (`CONFIG_VIRTIO_MMIO=y`, `CONFIG_VIRTIO_BLK=y`, `CONFIG_VIRTIO_NET=y`)
- **SDHCI / MMC** (`CONFIG_MMC=y`, `CONFIG_MMC_SDHCI_OF_ARASAN=y`, `CONFIG_MMC_SDHCI_PCI=y`)
- **PCIe Generic ECAM + NVMe 1.4** (`CONFIG_PCI_HOST_GENERIC=y`, `CONFIG_BLK_DEV_NVME=y`)

### NIC transport and DMA

The RTL reports MMIO version 2 and device ID 1. RX queue 0 and TX queue 1
support split rings of up to 256 entries. The device offers MAC, link status,
MTU 1500, VERSION_1 and ACCESS_PLATFORM. With these features the network header
occupies 12 bytes, including the little-endian RX `num_buffers = 1`. A buffer
can span multiple direct descriptors. Link changes increment ConfigGeneration
and signal a configuration interrupt when the driver has negotiated STATUS.
[OASIS VirtIO 1.2, sections 2.6, 4.2 and 5.1](https://docs.oasis-open.org/virtio/virtio/v1.2/virtio-v1.2.html)

U-Boot reads the MAC one byte at a time, submits the TX header and payload as
separate descriptors and polls used buffers. Its VirtIO uclass explicitly
preserves bits 32 and 33. The ring code calls bit 33 `VIRTIO_F_IOMMU_PLATFORM`
and supports bounce buffers for packet buffers when configured. The RTL also
accepts VERSION_1 as the only negotiated transport bit. Reset drains the
outstanding AXI transaction before the MMIO write completes, so a later driver
can reuse queue memory.
[U-Boot MMIO](https://github.com/u-boot/u-boot/blob/v2026.01/drivers/virtio/virtio_mmio.c) |
[Network](https://github.com/u-boot/u-boot/blob/v2026.01/drivers/virtio/virtio_net.c) |
[Features](https://github.com/u-boot/u-boot/blob/v2026.01/drivers/virtio/virtio-uclass.c) |
[Split ring](https://github.com/u-boot/u-boot/blob/v2026.01/drivers/virtio/virtio_ring.c)

Linux uses the DMA mapping API when ACCESS_PLATFORM is negotiated. The native
I/O SoC routes both DMA masters (`rapt_virtio_mmio_net` and `rapt_qemu_io_bridge`)
through the cluster coherence hub and L2 across write-back L1, L2, and SMP
configurations. The hub drains dirty L1D words before device access and
invalidates CPU reservations on a probed line, so the board DT defaults to
`dma-coherent;` (override with `COHERENT_DMA=0` / `--coherent-dma 0` only for
legacy non-coherent bitstreams). The RTL publishes `used.idx` before checking
the driver's interrupt suppression flag, allowing Linux to re-enable callbacks
while RX DMA is in flight.
[Linux MMIO](https://github.com/torvalds/linux/blob/v6.18/drivers/virtio/virtio_mmio.c) |
[Split ring](https://github.com/torvalds/linux/blob/v6.18/drivers/virtio/virtio_ring.c) |
[Network](https://github.com/torvalds/linux/blob/v6.18/drivers/net/virtio_net.c)

### Root and NoCloud disks

Enable `QEMU_BRIDGE=1` (Python `--qemu-bridge 1`) for either board. The RQIO
host serves two independent VirtIO-MMIO block slots. The native RTC is at
`0x10009000` on IRQ 6.

| Slot | MMIO base | PLIC IRQ | Host option |
| --- | --- | --- | --- |
| virtio_blk0 | `0x10001000` | 3 | `--disk rootfs.img` |
| virtio_blk1 | `0x10004000` | 7 | `--cidata cidata.img` or `--blk1 data.img` |

For a custom bundle, set `ROOT_DISK` to a writable raw root filesystem
and `SEED` to an absolute path to a raw ISO9660 or FAT filesystem labeled
`CIDATA`. A NoCloud guest reads the seed files at its root. The board rootfs
overlay above disables cloud-init. Use `ubuntu-ebbr-boot` to configure
a stock cloud guest automatically.

```sh
make -C fpga/mlk-cu08-ku15p ubuntu-bundle QEMU_BRIDGE=1 \
  UBUNTU_ROOT_DEVICE=/dev/vda CIDATA="$SEED"
python3 tools/qemu_io_bridge/raptor_qemu_bridge.py --transport udp \
  --backend builtin --disk "$ROOT_DISK" --cidata "$SEED"
```

The built-in RQIO host exposes `--cidata` as read-only with VIRTIO_BLK_F_RO.
Keep it running while the guest uses the disks. Use `--blk1` for a writable
second disk or `--blk1-ro` to write-protect it. The bundle records the host
arguments in `rqio_blk1_args`. Its DTB describes the slots independently of
the image filenames or root filesystem type. Check the root
device name for the guest's enumeration order. NoCloud discovers the seed by
volume label. The same hardware also routes
the RNG, SDHCI and PCIe/NVMe windows. [RQIO host and device map](../../tools/qemu_io_bridge/README.md)

## 5-OS Footprint, SSH Interactivity, and Microbenchmark Comparison (50 MHz KU15P)

Measurements used MLK-CU08-KU15P (`rv64-default-w4` at 50 MHz, no L2,
`rapt_fpga_soc` with `VirtIO-Net`). Each SSH metric covers five trials.
Warm SSH used `ControlMaster`. The `fork+exec` test ran `/bin/true`.

| OS (RV64) | Init & Libc | Idle RAM | Cold SSH | Warm SSH | `fork+exec` | CoreMark (CM/MHz / IPC) |
| --- | --- | ---: | ---: | ---: | ---: | ---: |
| **Alpine 3.24.4** | `OpenRC` + `musl` | **13.5 MiB** | **16.46 s** | **1.12 s** | **294.5 ms** | 2.90 / 0.932 |
| **NetBSD 11.1** | `rc.d` + BSD `libc` | **23.3 MiB** | **18.97 s** | 2.66 s | 842.5 ms | **3.18 / 1.086** |
| **FreeBSD 15.0** | `rc.d` + BSD `libc` | 51.9 MiB | 35.82 s | 4.28 s | 826.4 ms | 1.74 / 0.736 (Clang) |
| **Debian 13** | `systemd 257` + `glibc 2.41` | 58.7 MiB | 80.70 s | **2.47 s** | **509.1 ms** | 2.89 / 0.928 |
| **Ubuntu 26.10** | `systemd` + `glibc 2.42` | 70.9 MiB | 93.19 s | 6.25 s | 3,178.4 ms | 2.82 / 0.909 |

- **Cold SSH latency**: OpenSSH 10 spawns separate `sshd-session` and `sshd-auth`
  helpers per connection. On Debian 13 and Ubuntu 26.10, dynamic linking across
  12-22 shared libraries (`libcrypto`, `libkrb5`, `libpam`, `libselinux`,
  `libwtmpdb`) plus `pam_systemd` session setup dominates 50 MHz cold logins.
  Alpine (`musl` + BusyBox `ash`, no PAM) and NetBSD complete cold handshakes
  **4.9-5.7x faster**.
- **Warm SSH and shell `fork+exec`**: Ubuntu 26.10 ships ~11 MiB Rust `uutils`
  coreutils binaries, raising `/usr/bin/true` `fork+exec` to `3.18 s`. Debian 13
  retains compact C GNU coreutils (`509 ms`, **6.2x faster**), and Alpine's
  cache-hot `musl` + BusyBox reaches **`294.5 ms`** (**10.8x faster**) with
  **`1.12 s`** multiplexed SSH round-trip latency.
- **Interactive use** benefited most from Alpine 3.24 and NetBSD 11.1 in
  these runs. Enable `ControlMaster auto` for repeated SSH commands on a
  50 MHz board. These measurements cover the listed board-kernel and BSD
  configurations. They do not measure the stock Ubuntu cloud boot.
