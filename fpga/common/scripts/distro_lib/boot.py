"""NFS export, bundle verification, LAN proxy relay, runtime DTB stamping, and boot."""
import asyncio
import contextlib
import ipaddress
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
import threading
import time
import urllib.parse

ALLOWED_BLOCK_ROOTS = (
    "/dev/vda", "/dev/vda1", "/dev/nvme0n1", "/dev/nvme0n1p1",
    "/dev/mmcblk0", "/dev/mmcblk0p1",
)


def validate_nfs_path(path):
    import distro

    root = Path(path).resolve()
    distro.require(
        root.is_absolute() and not re.search(r"[\s,:]", str(root)),
        "invalid NFS root path",
    )
    return root


def bootargs(args):
    import distro

    root_dev = getattr(args, "root_device", "nfs") or "nfs"
    distro_name = getattr(args, "distro", "ubuntu") or "ubuntu"
    systemd_target = getattr(args, "systemd_target", "default") or "default"
    distro.require(
        systemd_target in ("default", "minimal"),
        "unsupported systemd target: " + str(systemd_target),
    )
    unit_arg = (
        " systemd.unit=raptor-minimal.target"
        if systemd_target == "minimal" and distro_name != "alpine"
        else ""
    )
    if root_dev == "squashfs":
        ipaddress.IPv4Address(args.server)
        distro.validate_nfs_path(getattr(args, "host_nfs", None) or args.rootfs)
        return (
            "console=ttyS0,115200 earlycon=sbi rdinit=/init ip=dhcp "
            "net.ifnames=0 random.trust_bootloader=on "
            "unaligned_scalar_speed=fast unaligned_vector_speed=fast" + unit_arg
        )
    if root_dev == "ramroot":
        ipaddress.IPv4Address(args.server)
        distro.validate_nfs_path(getattr(args, "host_nfs", None) or args.rootfs)
        return (
            "console=ttyS0,115200 earlycon=sbi rootfstype=tmpfs rdinit=/sbin/init ip=dhcp "
            "net.ifnames=0 random.trust_bootloader=on "
            "unaligned_scalar_speed=fast unaligned_vector_speed=fast" + unit_arg
        )
    if root_dev != "nfs":
        distro.require(
            root_dev in ALLOWED_BLOCK_ROOTS,
            "unsupported block root device: " + str(root_dev),
        )
        return (
            f"console=ttyS0,115200 earlycon=sbi root={root_dev} rootfstype=ext4 rw rootwait "
            "init=/sbin/init net.ifnames=0 random.trust_bootloader=on "
            "unaligned_scalar_speed=fast unaligned_vector_speed=fast" + unit_arg
        )
    server = str(ipaddress.IPv4Address(args.server))
    root = distro.validate_nfs_path(args.rootfs)
    nfs_opts = "vers=3,tcp,nolock,nocto,actimeo=3600,lookupcache=all,rsize=32768,wsize=32768"
    return (
        f"console=ttyS0,115200 earlycon=sbi root=/dev/nfs "
        f"nfsroot={server}:{root},{nfs_opts} "
        "rw ip=dhcp init=/sbin/init net.ifnames=0 random.trust_bootloader=on "
        "unaligned_scalar_speed=fast unaligned_vector_speed=fast" + unit_arg
    )


def prune_unused_io_dtb(dtb_path, root_dev, qemu_bridge=False):
    """Strip unmapped legacy rtc@101000 and unused RQIO nodes in standalone boots."""
    import distro

    dts = subprocess.check_output(
        ["dtc", "-I", "dtb", "-O", "dts", str(dtb_path)],
        text=True,
        stderr=subprocess.DEVNULL,
    )
    original = dts
    if qemu_bridge:
        dts = distro.upgrade_rqio_dts(dts, blk1=True)
    patterns = [r"\n\s*rtc@101000\s*\{.*?\n\s*\};"]
    if not qemu_bridge and root_dev in ("nfs", "ramroot", "squashfs"):
        patterns += [
            r"\n\s*virtio_mmio@10001000\s*\{.*?\n\s*\};",
            r"\n\s*virtio_mmio@10003000\s*\{.*?\n\s*\};",
            r"\n\s*virtio_mmio@10004000\s*\{.*?\n\s*\};",
            r"\n\s*sdhci@42000000\s*\{.*?\n\s*\};",
            r"\n\s*pci@41000000\s*\{.*?\n\s*\};",
        ]
    for pat in patterns:
        dts = re.sub(pat, "", dts, flags=re.S)
    if dts != original:
        with tempfile.TemporaryDirectory(prefix=".prune-dts-", dir=dtb_path.parent) as temp:
            dts_file = Path(temp) / "ubuntu.dts"
            dts_file.write_text(dts)
            distro.run(["dtc", "-I", "dts", "-O", "dtb", "-o", str(dtb_path), str(dts_file)])


def serve(args, remove=False):
    import distro

    root = args.rootfs.resolve()
    distro.require(distro.has_rootfs_marker(root), "prepare the Ubuntu rootfs first")
    distro.bootargs(args)  # Also validates the export path.
    client = str(ipaddress.IPv4Network(args.client, strict=False))
    options = "rw,async,no_subtree_check,no_root_squash"
    args.output.mkdir(parents=True, exist_ok=True)
    (args.output / "nfs-export.exports").write_text(f"{root} {client}({options})\n")
    exportfs = shutil.which("exportfs") or "/usr/sbin/exportfs"
    distro.require(Path(exportfs).is_file(), "install nfs-kernel-server before ubuntu-serve")
    privilege = [] if os.geteuid() == 0 else ["sudo", "-n"]
    if remove:
        distro.run(privilege + [exportfs, "-u", f"{client}:{root}"])
    else:
        distro.run(privilege + ["systemctl", "start", "nfs-kernel-server.service"])
        distro.run(privilege + [exportfs, "-i", "-o", options, f"{client}:{root}"])
    print(("UNEXPORTED=" if remove else "EXPORTED=") + str(root), flush=True)


def check(args):
    import distro

    directory = args.output / "bundle"
    record = distro.verify(directory)

    def get(node, prop):
        return subprocess.check_output(
            ["fdtget", "-t", "s", str(directory / "ubuntu.dtb"), node, prop],
            text=True,
        ).strip()

    allowed_board_compat = {
        distro.PROFILE["compatible"],
        distro.PROFILE["compatible"] + "-native",
    }
    distro.require(
        get("/", "compatible") in allowed_board_compat,
        "bundle belongs to another board",
    )
    board_cfg = record.get("board_configuration") or record.get("native_configuration", {})
    net = distro.network_profile(board_cfg)
    distro.require(record["network"] == net, "bundle Ethernet profile changed")
    if board_cfg.get("virtio_net") or board_cfg.get("qemu_bridge"):
        distro.require(
            get("/soc/virtio_mmio@10002000", "compatible") == "virtio,mmio",
            "bundle lacks virtio-mmio NIC node",
        )
    else:
        node = distro.PROFILE["ubuntu"]["ethernet_node"]
        if net["driver"] in ("raptor_dma", "native_dma"):
            allowed_eth = {"raptor,ethernet-v2", "raptor,native-ethernet-v2"}
        elif net["driver"] == "liteeth":
            allowed_eth = {"litex,liteeth"}
        else:
            allowed_eth = {"raptor,ethernet-v1", "raptor,native-ethernet-v1"}
        distro.require(get(node, "compatible") in allowed_eth, "bundle Ethernet driver mismatch")
        if net["driver"] in ("raptor", "native") or (
                net["driver"] in ("raptor_dma", "native_dma") and not net.get("fixed_link")):
            distro.require(get(node, "phy-mode") == "rgmii-txid", "wrong PHY delay mode")
    root_dev = getattr(args, "root_device", "nfs") or "nfs"
    has_rqio_disk = bool(
        record.get("rqio_blk1_args")
        or getattr(args, "blk1", None)
        or getattr(args, "cidata", None)
    )
    rqio_active = bool(board_cfg.get("qemu_bridge")) and (
        root_dev not in ("nfs", "ramroot", "squashfs") or has_rqio_disk
    )
    if rqio_active:
        for addr, irq in ((0x10001000, 3), (0x10004000, 7)):
            node = f"/soc/virtio_mmio@{addr:x}"
            distro.require(get(node, "compatible") == "virtio,mmio", f"missing block slot {node}")
            actual = subprocess.check_output(
                ["fdtget", "-t", "i", directory / "ubuntu.dtb", node, "interrupts"],
                text=True,
            )
            distro.require(int(actual) == irq, f"wrong PLIC IRQ for {node}")
    distro.require(get("/chosen", "bootargs") == record["bootargs"], "bundle bootargs mismatch")
    distro.require(
        root_dev in ("nfs", "ramroot", "squashfs") or board_cfg.get("qemu_bridge"),
        "block root devices are served through --qemu-bridge 1",
    )
    if root_dev == "squashfs":
        distro.require(
            "rdinit=/init" in record["bootargs"],
            "squashfs bundle does not boot switch_root initramfs via rdinit=/init",
        )
        distro.require(
            "initrd.img" in record["files"] and (directory / "initrd.img").is_file(),
            "squashfs bundle is missing initrd.img",
        )
        phram_node = f"/phram@{distro.INITRD_ADDRESS + distro.PHRAM_OFFSET:x}"
        distro.require(
            get(phram_node, "compatible") == "phram",
            "squashfs bundle DTB lacks phram rootfs node",
        )
    elif root_dev == "ramroot":
        distro.require(
            "rdinit=/sbin/init" in record["bootargs"],
            "ramroot bundle does not boot Ubuntu systemd via rdinit=/sbin/init",
        )
        distro.require(
            "initrd.img" in record["files"] and (directory / "initrd.img").is_file(),
            "ramroot bundle is missing initrd.img",
        )
    else:
        expected_root = "root=/dev/nfs" if root_dev == "nfs" else f"root={root_dev}"
        distro.require(
            "init=/sbin/init" in record["bootargs"] and expected_root in record["bootargs"],
            "bundle does not boot Ubuntu systemd from " + expected_root,
        )
    if root_dev == "nfs":
        distro.require(distro.has_rootfs_marker(args.rootfs), "rootfs is not prepared")
    print("PASS Ubuntu artifact checks (hardware boot is a separate acceptance step)")


def validate_http_url(url, label="URL"):
    import distro

    distro.require(
        bool(re.fullmatch(r"https?://[A-Za-z0-9._:/-]+", url)),
        f"invalid {label}: {url!r}",
    )
    parsed = urllib.parse.urlsplit(url)
    distro.require(
        parsed.scheme in ("http", "https") and bool(parsed.hostname),
        f"invalid {label}: {url!r}",
    )
    if parsed.port is not None:
        distro.require(1 <= parsed.port <= 65535, f"invalid port in {label}: {url!r}")
    return url


class ProxyRelay:
    """Thread-backed TCP relay exposing a localhost HTTP proxy on the FPGA LAN."""

    def __init__(self, bind_host, bind_port, upstream_host, upstream_port):
        self.bind_host = bind_host
        self.bind_port = bind_port
        self.upstream_host = upstream_host
        self.upstream_port = upstream_port
        self.port = None
        self._loop = None
        self._thread = None

    def start(self):
        import distro

        ready = threading.Event()
        errors = []

        async def pipe(reader, writer):
            try:
                while True:
                    chunk = await reader.read(65536)
                    if not chunk:
                        break
                    writer.write(chunk)
                    await writer.drain()
            except OSError:
                pass
            finally:
                with contextlib.suppress(OSError):
                    writer.close()

        async def handle_client(creader, cwriter):
            try:
                ureader, uwriter = await asyncio.open_connection(
                    self.upstream_host, self.upstream_port
                )
            except OSError:
                with contextlib.suppress(OSError):
                    cwriter.close()
                return
            await asyncio.gather(pipe(creader, uwriter), pipe(ureader, cwriter))

        def runner():
            loop = asyncio.new_event_loop()
            self._loop = loop
            asyncio.set_event_loop(loop)
            try:
                try:
                    srv = loop.run_until_complete(
                        asyncio.start_server(handle_client, self.bind_host, self.bind_port)
                    )
                except OSError:
                    if self.bind_port == 0:
                        raise
                    srv = loop.run_until_complete(
                        asyncio.start_server(handle_client, self.bind_host, 0)
                    )
                self.port = srv.sockets[0].getsockname()[1]
            except BaseException as exc:
                errors.append(exc)
                ready.set()
                return
            ready.set()
            loop.run_forever()
            srv.close()
            loop.run_until_complete(srv.wait_closed())
            pending = asyncio.all_tasks(loop)
            for task in pending:
                task.cancel()
            if pending:
                loop.run_until_complete(asyncio.gather(*pending, return_exceptions=True))
            loop.close()

        self._thread = threading.Thread(target=runner, daemon=True)
        self._thread.start()
        ready.wait(timeout=5.0)
        if errors:
            raise errors[0]
        distro.require(self.port is not None, "failed to start FPGA LAN proxy relay")
        return self

    def close(self):
        if self._loop is not None:
            self._loop.call_soon_threadsafe(self._loop.stop)
        if self._thread is not None:
            self._thread.join(timeout=2.0)


@contextlib.contextmanager
def board_proxy_context(proxy_url, server_ip):
    import distro

    if not proxy_url:
        yield None
        return
    clean = distro.validate_http_url(proxy_url, "HTTP proxy")
    parsed = urllib.parse.urlsplit(clean)
    if parsed.hostname in ("127.0.0.1", "localhost"):
        bind_ip = str(ipaddress.IPv4Address(server_ip))
        up_port = parsed.port or (443 if parsed.scheme == "https" else 80)
        relay = distro.ProxyRelay(bind_ip, up_port, "127.0.0.1", up_port).start()
        try:
            guest_url = f"http://{bind_ip}:{relay.port}"
            print(f"PROXY_RELAY={guest_url} -> 127.0.0.1:{up_port}", flush=True)
            yield guest_url
        finally:
            relay.close()
    else:
        yield clean


def parse_unicast_mac(mac_text):
    import distro

    distro.require(
        bool(re.fullmatch(r"[0-9A-Fa-f]{2}(:[0-9A-Fa-f]{2}){5}", mac_text)),
        f"invalid MAC address: {mac_text!r}",
    )
    octets = bytes.fromhex(mac_text.replace(":", ""))
    distro.require(
        len(octets) == 6 and not (octets[0] & 1),
        f"a unicast six-byte MAC address is required: {mac_text!r}",
    )
    return ":".join(f"{b:02x}" for b in octets), octets


def stamp_runtime_dtb(dtb, *, host_epoch=None, http_proxy=None, apt_mirror=None,
                      mac_override=None, eth_node=None):
    import distro

    subprocess.run(
        ["fdtput", "-t", "bx", str(dtb), "/chosen", "rng-seed",
         *[f"{b:02x}" for b in os.urandom(64)]],
        check=True,
    )
    epoch = int(time.time()) if host_epoch is None else int(host_epoch)
    distro.require(epoch >= 0, "invalid host epoch")
    subprocess.run(
        ["fdtput", "-t", "x", str(dtb), "/chosen", "raptor,host-epoch",
         f"{(epoch >> 32) & 0xffffffff:x}", f"{epoch & 0xffffffff:x}"],
        check=True,
    )
    if http_proxy:
        clean_proxy = distro.validate_http_url(http_proxy, "HTTP proxy")
        subprocess.run(
            ["fdtput", "-t", "s", str(dtb), "/chosen", "raptor,http-proxy", clean_proxy],
            check=True,
        )
    if apt_mirror:
        clean_mirror = distro.validate_http_url(apt_mirror, "APT mirror")
        if not clean_mirror.endswith("/"):
            clean_mirror += "/"
        subprocess.run(
            ["fdtput", "-t", "s", str(dtb), "/chosen", "raptor,apt-mirror", clean_mirror],
            check=True,
        )
    if mac_override:
        _, octets = distro.parse_unicast_mac(mac_override)
        node = eth_node or distro.PROFILE["ubuntu"]["ethernet_node"]
        subprocess.run(
            ["fdtput", "-t", "bx", str(dtb), node, "local-mac-address",
             *[f"{b:02x}" for b in octets]],
            check=True,
        )


def proxy_command(args):
    import distro

    proxy_url = getattr(args, "http_proxy", None) or os.environ.get("HTTP_PROXY")
    distro.require(bool(proxy_url), "--http-proxy (or HTTP_PROXY) is required for proxy")
    with distro.board_proxy_context(proxy_url, args.server) as guest_url:
        print(
            f"Configure on board: export http_proxy={guest_url} https_proxy={guest_url}",
            flush=True,
        )
        try:
            while True:
                time.sleep(3600)
        except KeyboardInterrupt:
            pass


def boot(args):
    import distro

    distro.require(args.port, "--port is required for boot")
    distro.check(args)
    directory = args.output / "bundle"
    # Fresh trusted host entropy and UTC wall-clock for every physical boot; never
    # reuse an entropy seed from a saved firmware bundle or print it to a build log.
    with (
        tempfile.TemporaryDirectory(prefix="boot-", dir=args.output) as temporary,
        distro.board_proxy_context(getattr(args, "http_proxy", None), args.server) as guest_proxy,
    ):
        dtb = Path(temporary) / "runtime.dtb"
        shutil.copyfile(directory / "ubuntu.dtb", dtb)
        record = distro.verify(directory)
        board_cfg = record.get("board_configuration") or record["native_configuration"]
        net = dict(distro.network_profile(board_cfg))
        mac_override = getattr(args, "mac", None)
        if mac_override:
            clean_mac, _ = distro.parse_unicast_mac(mac_override)
            net["mac"] = clean_mac
        eth_node = (
            None
            if (board_cfg.get("virtio_net") or board_cfg.get("qemu_bridge"))
            else distro.PROFILE["ubuntu"]["ethernet_node"]
        )
        distro.stamp_runtime_dtb(
            dtb,
            http_proxy=guest_proxy,
            apt_mirror=getattr(args, "apt_mirror", None),
            mac_override=mac_override if eth_node else None,
            eth_node=eth_node,
        )
        distro.save(args.output / "last-boot.json", {
            "runtime_dtb_sha256": distro.sha(dtb),
            "bundle_manifest_sha256": distro.sha(directory / "manifest.json"),
            "port": args.port,
        })
        initrd = (directory / "initrd.img") if "initrd.img" in record["files"] else None
        if args.transport == "tftp":
            import netboot

            netboot.upload(
                args.port, directory / "fw_payload.bin", dtb, Path(temporary),
                args.server, args.boot_ip, args.tftp_port,
                wait_ready=args.wait_ready, console=args.console,
                network=net, initrd=initrd,
            )
            return
        rom = [sys.executable, distro.REPO / "fpga/common/scripts/upload.py", "--port", args.port]
        wait_ready = ["--wait-ready"] if args.wait_ready else []
        initrd_image = ["--image", f"{distro.INITRD_ADDRESS:#x}:{initrd}"] if initrd else []
        if args.upload_baud != 115200:
            import fast_upload

            stage = fast_upload.build(
                args.output / "upload-stage",
                board_cfg["clock_mhz"] * 1_000_000,
                args.upload_baud,
            )
            if initrd_image:
                # The fast loader accepts firmware and DTB. Stage the initrd
                # through the ROM before handing the UART to that loader.
                distro.run(rom + initrd_image + wait_ready)
            fast_upload.upload(
                args.port, directory / "fw_payload.bin", dtb, stage, args.upload_baud,
                wait_ready=args.wait_ready and not initrd_image, console=args.console,
            )
            return
        command = rom + initrd_image + wait_ready + [
            "--image", "0x80000000:" + str(directory / "fw_payload.bin"),
            "--image", "0x8fff0000:" + str(dtb),
            "--entry", "0x80000000", "--dtb", "0x8fff0000",
        ]
        if args.console:
            command += ["--console"]
        distro.run(command)
