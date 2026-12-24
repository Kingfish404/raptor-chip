#!/usr/bin/env python3
"""Legacy / Optional FPGA workflow for custom kernels and extracted rootfs trees
on Ubuntu, Debian and Alpine. For official, unmodified Ubuntu images on QEMU or
single-hart KU15P, start with mainline EBBR (ubuntu-ebbr-boot in docs/ebbr.md).
"""
import argparse
import contextlib
import fcntl
import hashlib
import json
from pathlib import Path
import subprocess
import sys

COMMON = Path(__file__).resolve().parents[1]
REPO = COMMON.parents[1]
sys.path.insert(0, str(REPO / "linux"))
from build_linux import opensbi, opensbi_fingerprint  # noqa: E402, F401
from distro_boot import (  # noqa: E402, F401
    ALPINE_REPOSITORIES,
    SOURCES,
    download,
    download_packages,
    extract_partition,
    populate_alpine_tree,
)

if __name__ == "__main__":
    sys.modules.setdefault("distro", sys.modules[__name__])

from distro_lib import (  # noqa: E402, F401
    ALLOWED_BLOCK_ROOTS,
    ALPINE_BOOT_ENV_INITD,
    ALPINE_RAMCACHE_INITD,
    FAST_APT_CONF,
    FAST_SSH_CONF,
    FAST_SSH_CONF_ALPINE,
    GAI_IPV4_CONF,
    INITRD_ADDRESS,
    PERF_SYSCTL_CONF,
    PHRAM_OFFSET,
    ProxyRelay,
    RAPTOR_APPS_PROFILE_SH,
    RAPTOR_BOOT_ENV_SERVICE,
    RAPTOR_BOOT_ENV_SH,
    RAPTOR_CONSOLE_SERVICE,
    RAPTOR_MINIMAL_KEYGEN_CONF,
    RAPTOR_MINIMAL_SSH_CONF,
    RAPTOR_MINIMAL_TARGET,
    RAPTOR_NO_SECCOMP_CONF,
    RAPTOR_RAMCACHE_SERVICE,
    SWITCHROOT_INIT_C,
    alpine_board_services,
    apps,
    board_directory,
    board_proxy_context,
    board_services,
    boot,
    bootargs,
    build_ramcache_daemon,
    build_ramroot,
    build_reset_reason_tool,
    build_smp_check,
    build_squashfs,
    build_switchroot_initramfs,
    bundle,
    check,
    configure_kernel,
    extract_debian_rootfs,
    inject_phram_dtb,
    inspect_combined_squashfs_initrd,
    is_openrc_rootfs,
    kernel,
    kernel_inputs,
    kernel_nic,
    overlay_file,
    overlay_link,
    pack_combined_squashfs_initrd,
    parse_unicast_mac,
    proxy_command,
    prune_unused_io_dtb,
    ramroot_fstab,
    rootfs,
    serve,
    stamp_runtime_dtb,
    validate_http_url,
    validate_nfs_path,
)

BOARD = PROFILE = None


def configure(board):
    global BOARD, PROFILE
    BOARD = Path(board).resolve()
    PROFILE = json.loads((BOARD / "board.json").read_text())
    if "ubuntu" not in PROFILE:
        raise ValueError("Board profile does not provide Ubuntu support")
    require(
        PROFILE["ubuntu"]["network_driver"] in ("raptor", "native", "liteeth"),
        "unsupported Ubuntu Ethernet driver",
    )


def board_parser():
    """Parse --board first, because the board profile supplies other defaults."""
    parser = argparse.ArgumentParser(add_help=False)
    parser.add_argument("--board", type=Path, help="board directory containing board.json")
    args, _ = parser.parse_known_args()
    if args.board:
        configure(args.board)
    return parser


def network_profile(board_cfg=None):
    driver = PROFILE["ubuntu"]["network_driver"]
    if board_cfg is None or board_cfg.get("virtio_net") or board_cfg.get("qemu_bridge"):
        mac = (
            PROFILE["cm005_cpu_ethernet"]["mac"]
            if driver == "liteeth"
            else "02:52:41:50:05:01"
        )
        return {"driver": "virtio_net", "mac": mac, "virtio_base": "0x10002000"}
    if driver == "liteeth":
        return dict(PROFILE["cm005_cpu_ethernet"], driver=driver)
    return {"driver": driver, "mac": "02:52:41:50:05:01"}


def has_rootfs_marker(path):
    return (
        (path / ".raptor-rootfs.json").is_file()
        or (path / ".raptor-native-rootfs.json").is_file()
    )


def run(argv, **kwargs):
    print("+", " ".join(map(str, argv)), flush=True)
    return subprocess.run(list(map(str, argv)), check=True, **kwargs)


def sha(path):
    with Path(path).open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest()


def digest(value):
    return hashlib.sha256(json.dumps(value, sort_keys=True).encode()).hexdigest()


def save(path, value):
    Path(path).write_text(json.dumps(value, indent=2) + "\n")


def require(condition, message):
    if not condition:
        raise RuntimeError(message)


@contextlib.contextmanager
def locked(directory):
    directory.mkdir(parents=True, exist_ok=True)
    with (directory / ".lock").open("a") as stream:
        fcntl.flock(stream, fcntl.LOCK_EX)
        yield


def verify(directory):
    manifest = json.loads((directory / "manifest.json").read_text())
    for name, checksum in manifest["files"].items():
        require(
            Path(name).name == name and sha(directory / name) == checksum,
            "artifact changed: " + str(directory / name),
        )
    return manifest


def main():
    parser = argparse.ArgumentParser(description=__doc__, parents=[board_parser()])
    parser.add_argument(
        "action",
        choices=("kernel", "rootfs", "apps", "bundle", "check", "serve",
                 "unserve", "proxy", "boot"),
    )
    parser.add_argument(
        "--distro", choices=tuple(SOURCES), default="ubuntu",
        help="distribution profile (ubuntu, ubuntu-lts, debian, alpine)",
    )
    parser.add_argument("--output", type=Path, help="output directory (default: build/<distro>)")
    parser.add_argument("--rootfs", type=Path, help="persistent NFS tree (default OUTPUT/rootfs)")
    parser.add_argument("--kernel-cache", type=Path, default=REPO / "linux/build/netboot-kernels")
    parser.add_argument(
        "--kernel-dir", type=Path, help="reuse a verified kernel artifact directory"
    )
    parser.add_argument(
        "--downloads", type=Path, default=REPO / "linux/build/distro-boot/downloads"
    )
    parser.add_argument("--cross", default="riscv64-linux-gnu-")
    parser.add_argument("--jobs", type=int, default=8)
    parser.add_argument(
        "--board-build", dest="board_build", type=Path,
        help="board build containing its verified DTB and manifest",
    )
    parser.add_argument(
        "--native-build", dest="board_build", type=Path, help=argparse.SUPPRESS
    )
    parser.add_argument("--board-build-root", type=Path)
    parser.add_argument(
        "--native-build-root", dest="board_build_root", type=Path, help=argparse.SUPPRESS
    )
    parser.add_argument("--preset", default="default")
    parser.add_argument(
        "--nharts", default="auto",
        help="number of coherent harts in the cluster (auto or 1-16)",
    )
    parser.add_argument(
        "--vector", default="auto", choices=("auto", "0", "1"),
        help="V extension override (auto follows preset, 0 disables, 1 enables)",
    )
    clock_choices = None
    if PROFILE:
        clock_choices = [int(mhz) for mhz in PROFILE.get("mmcm_mult_div_out", (25, 50, 75, 100))]
    parser.add_argument("--clock-mhz", type=int, choices=clock_choices, default=50)
    parser.add_argument(
        "--root-device", default="nfs",
        choices=("nfs", "ramroot", "squashfs", *ALLOWED_BLOCK_ROOTS),
        help="root filesystem source (nfs, DDR4 ramroot/squashfs, or block device)",
    )
    parser.add_argument(
        "--systemd-target", default="default", choices=("default", "minimal"),
        help="systemd boot target (default multi-user or minimal fast-boot)",
    )
    parser.add_argument(
        "--initrd", type=Path, help="optional prebuilt initrd.img or SquashFS image"
    )
    parser.add_argument(
        "--host-nfs", type=Path,
        help="host NFS export mounted at /mnt/host in ramroot mode (default --rootfs)",
    )
    parser.add_argument(
        "--http-proxy",
        help="optional HTTP/HTTPS proxy URL (localhost proxies bridge to --server)",
    )
    parser.add_argument(
        "--apt-mirror",
        help="optional Ubuntu ports archive mirror URL injected at boot",
    )
    parser.add_argument(
        "--virtio-net", type=int, choices=(0, 1),
        help="select the standard RTL NIC (default 1)",
    )
    parser.add_argument("--blitter", type=int, choices=(0, 1))
    parser.add_argument("--virtio-blk", type=int, choices=(0, 1))
    parser.add_argument(
        "--coherent-dma", type=int, choices=(0, 1),
        help="declare hardware I/O DMA coherency in DT (default follows the preset)",
    )
    disks = parser.add_mutually_exclusive_group()
    disks.add_argument("--blk1", type=Path, help="second writable raw disk on the RQIO host")
    disks.add_argument("--cidata", type=Path, help="read-only NoCloud seed on the RQIO host")
    parser.add_argument(
        "--qemu-bridge", type=int, choices=(0, 1),
        help="enable the RQIO MMIO and DMA bridge to host devices",
    )
    parser.add_argument("--server", default="192.168.50.1")
    parser.add_argument(
        "--client", default="192.168.50.0/24", help="NFS client subnet or single IPv4/32"
    )
    parser.add_argument(
        "--ssh-key", type=Path, help="optional SSH public key for root (no password SSH)"
    )
    parser.add_argument("--port", help="board UART; use /dev/serial/by-id for stable selection")
    parser.add_argument("--transport", choices=("tftp", "uart"))
    parser.add_argument(
        "--boot-ip",
        help="reserved loader IPv4 address on the server LAN; Linux uses DHCP",
    )
    parser.add_argument(
        "--mac", help="optional unicast MAC override for multi-board LAN isolation"
    )
    parser.add_argument("--tftp-port", type=int, default=6969)
    parser.add_argument(
        "--upload-baud", type=int, default=312500,
        help="RAM loader rate; use 115200 to upload directly through the ROM",
    )
    parser.add_argument("--wait-ready", action="store_true")
    parser.add_argument("--console", action="store_true")
    if BOARD is not None:
        parser.set_defaults(
            board_build_root=BOARD / "build",
            transport=PROFILE["ubuntu"]["transport"],
            boot_ip=PROFILE["ubuntu"]["boot_ip"],
        )
    args = parser.parse_args()
    if BOARD is None:
        parser.error("--board is required")
    if args.virtio_net is None:
        args.virtio_net = 1
    if (args.cidata or args.blk1) and not args.qemu_bridge:
        parser.error("the second disk requires --qemu-bridge 1")
    if not (args.virtio_net or args.qemu_bridge):
        print(
            "DEPRECATED: legacy board NIC selection. Prefer --virtio-net 1.",
            file=sys.stderr,
        )
    require(1 <= args.jobs <= 32, "jobs must be between 1 and 32")
    args.output = (args.output or (BOARD / "build" / args.distro)).resolve()
    args.rootfs = args.rootfs.absolute() if args.rootfs else args.output / "rootfs"
    if args.board_build:
        args.board_build = args.board_build.resolve()
    if args.action == "kernel":
        print("UBUNTU_KERNEL=" + str(kernel(args)))
    elif args.action == "rootfs":
        rootfs(args)
    elif args.action == "apps":
        apps(args)
    elif args.action == "bundle":
        bundle(args)
    elif args.action == "check":
        check(args)
    elif args.action in ("serve", "unserve"):
        serve(args, args.action == "unserve")
    elif args.action == "proxy":
        proxy_command(args)
    else:
        boot(args)


if __name__ == "__main__":
    try:
        main()
    except (OSError, RuntimeError, ValueError, subprocess.CalledProcessError) as exc:
        raise SystemExit(str(exc)) from exc
