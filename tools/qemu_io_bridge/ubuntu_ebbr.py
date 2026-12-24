"""Verified Ubuntu cloud images on QEMU or native KU5P and KU15P boards with the RAPT UART ROM."""

import argparse
import base64
from dataclasses import dataclass
import fcntl
import json
import os
from pathlib import Path
import re
import select
import subprocess
import sys
import tempfile
import termios
import time

import ebbr_cidata
import ebbr_firmware as fw
from ebbr_image import checked_digest, detect_image_format, verify_image
from ebbr_qemu import qemu_ebbr_command
from raptor_qemu_bridge import udp_bridge_command
import ubuntu_cloud
import upload

# The archived ROM speaks RAPT. Run the position-independent EBBR stage in DDR
# past the header. ROM op 4 verifies and restores all five segments on warm reset.
ENTRY = fw.HEADER_ADDR + 4096
CPU = "/cpus/cpu@0"
UART = "/soc/serial@10000000"


@dataclass(frozen=True)
class Board:
    dts: Path
    bitstream: str
    compatible: str
    memory: str
    ethernet_flags: tuple[str, ...]


BOARDS = {
    "ku15p": Board(fw.KU15P_DTS, "rapt_cu08.bit", "raptor,cu08", "0 80000000 1 0",
                   ("cm005_bridge", "cm005_ethernet")),
    "ku5p": Board(fw.KU5P_DTS, "rapt_rk.bit", "raptor,rk-xcku5p-f", "0 80000000 0 80000000",
                  ("ethernet",)),
}


def check_adapter(target, port, board="ku15p"):
    """Match the JTAG channel A serial to the same adapter's channel B UART."""
    match = re.fullmatch(r"\*/([A-Za-z0-9]+)A", target)
    path = Path(port)
    if (not match or path.parent != Path("/dev/serial/by-id")
            or not path.name.endswith(f"_{match[1]}-if01-port0")):
        raise ValueError("supply matching HW_TARGET (*/<id>A) and UART_PORT by-id paths")
    if board == "ku5p":
        tags = ("FTDI", "FT2232", "Xilinx")
        if (not any(tag in path.name for tag in tags)
                or any(tag in path.name for tag in ("MiLianKe", "Digilent"))):
            raise ValueError("KU5P needs its FTDI/Xilinx interface 01 UART")
    elif "Xilinx" not in path.name:
        raise ValueError("KU15P needs its Xilinx interface 01 UART")


def check_archive(archive, target="ku15p"):
    profile = BOARDS[target]
    manifest = json.loads((archive / "manifest.json").read_text())
    config = manifest.get("configuration") if isinstance(manifest, dict) else None
    if not isinstance(config, dict):
        raise ValueError("expected a configuration object in manifest.json")
    for flag in (*profile.ethernet_flags, "qemu_bridge", "virtio_net", "coherent_dma", "vector"):
        if config.get(flag) != 1:
            raise ValueError(f"{target} archive needs {flag}=1")
    if config.get("xlen") != 64 or config.get("memory") != "ddr":
        raise ValueError("expected an RV64 DDR bitstream")
    if config.get("nharts", 1) != 1 or config.get("sampling"):
        raise ValueError("expected a single-hart RAPT UART bitstream")
    if (archive / "timing.pass").read_text().strip() != "PASS":
        raise ValueError("archive lacks a timing pass")
    sums = (archive / "SHA256SUMS").read_text().splitlines()
    for name in ("board.dtb", "manifest.json", profile.bitstream):
        digests = [s.partition("  ")[0] for s in sums if s.partition("  ")[2] == name]
        if len(digests) != 1:
            raise ValueError(f"expected one SHA256SUMS entry for {name}")
        checked_digest(archive / name, digests[0])
    board = archive / "board.dtb"
    nodes = subprocess.check_output(["fdtget", "-l", board, "/cpus"], text=True).split()
    if (profile.compatible not in prop(board, "/", "compatible").split()
            or [node for node in nodes if node.startswith("cpu@")] != ["cpu@0"]
            or prop(board, CPU, "mmu-type") != "riscv,sv48"
            or prop(board, "/memory@80000000", "reg", "x") != profile.memory):
        raise ValueError(f"expected a single-hart Sv48 {target} with DDR reg <{profile.memory}>")
    return board


def prop(dtb, node, name, kind="s"):
    return subprocess.check_output(["fdtget", "-t", kind, dtb, node, name], text=True).strip()


def subnodes(dtb, path):
    proc = subprocess.run(["fdtget", "-l", dtb, path], text=True, capture_output=True)
    return proc.stdout.split() if proc.returncode == 0 else []


def has_prop(dtb, node, name):
    return subprocess.run(["fdtget", dtb, node, name], capture_output=True).returncode == 0


def copy_local_dma_nodes(board, dtb):
    """Propagate optional local blitter and VirtIO block nodes from the board DTB."""
    soc_nodes = set(subnodes(board, "/soc"))
    for name in ("blitter@1000b000", "virtio_blk@1000c000"):
        if name not in soc_nodes:
            continue
        node = f"/soc/{name}"
        subprocess.run(["fdtput", "-c", dtb, node], check=True)
        for key, kind in (("compatible", "s"), ("reg", "x"), ("interrupts", "u")):
            values = prop(board, node, key, kind).split()
            subprocess.run(["fdtput", "-t", kind, dtb, node, key, *values], check=True)
        if has_prop(board, node, "dma-coherent"):
            subprocess.run(["fdtput", dtb, node, "dma-coherent"], check=True)
    for name in subnodes(board, "/reserved-memory"):
        if not name.startswith("virtio_blk_backing@"):
            continue
        node = f"/reserved-memory/{name}"
        subprocess.run(["fdtput", "-c", dtb, node], check=True)
        values = prop(board, node, "reg", "x").split()
        subprocess.run(["fdtput", "-t", "x", dtb, node, "reg", *values], check=True)
        if has_prop(board, node, "no-map"):
            subprocess.run(["fdtput", dtb, node, "no-map"], check=True)


def warm_image(bundle, board, dtb):
    fw.verify_bundle(bundle)
    dtb.write_bytes((bundle / "ebbr.dtb").read_bytes())
    # The UART divisor and the CPU clock must both follow the running bitstream.
    for node, name, kind in ((CPU, "riscv,isa", "s"), (CPU, "riscv,isa-extensions", "s"),
                             (CPU, "clock-frequency", "u"), (UART, "clock-frequency", "u")):
        values = prop(board, node, name, kind).split()
        subprocess.run(["fdtput", "-t", kind, dtb, node, name, *values], check=True)
    for node in ("/soc/pcie@41000000", "/soc/sdhci@42000000"):
        subprocess.run(["fdtput", "-r", dtb, node], check=True)
    copy_local_dma_nodes(board, dtb)
    paths, header = fw.firmware_slots(bundle, dtb)
    files = [(addr, paths[name].read_bytes()) for name, addr in fw.SLOTS.items()]
    files.extend([(fw.HEADER_ADDR, header), (ENTRY, (bundle / "ebbr_bootrom.bin").read_bytes())])
    return upload.pack_warm_bundle(files, ENTRY, fw.SLOTS["ebbr.dtb"])


def wait_rom(serial, seconds):
    print("Waiting for RAPT ready on the selected UART", flush=True)
    deadline = time.monotonic() + seconds
    tail = b""
    while time.monotonic() < deadline:
        if select.select([serial.fd], [], [], 0.5)[0]:
            tail = (tail + os.read(serial.fd, 4096))[-4096:]
            if b"RAPT ready\r\n" in tail:
                serial.write(b" ")  # interrupt the one-second automatic warm restore
                time.sleep(0.1)
                return
    raise TimeoutError("no RAPT ready banner. No firmware was sent")


def change_speed(fd, baud):
    attrs = termios.tcgetattr(fd)
    attrs[4] = attrs[5] = getattr(termios, f"B{baud}")
    termios.tcsetattr(fd, termios.TCSANOW, attrs)


def send_line(serial, line, capture=None):
    for pos, char in enumerate((line + "\r").encode(), 1):
        serial.write(bytes([char]))
        time.sleep(0.01)
        # GRUB redraws the cursor around every character. Drain the host TTY
        # before the expanded ANSI echo can fill its receive buffer.
        if capture and pos % 48 == 0:
            while select.select([serial.fd], [], [], 0)[0]:
                capture()


def record_chunk(serial, log, index):
    chunk = os.read(serial.fd, 4096)
    if not chunk:
        raise OSError("UART disconnected")
    index.write(f"{time.time():.6f} {log.tell()} {len(chunk)}\n")
    index.flush()
    log.write(chunk)
    log.flush()
    try:
        os.write(1, chunk)
    except BrokenPipeError:
        pass
    return chunk


def grub_boot_line(series="26.10"):
    """Load Ubuntu's package-maintained symlinks with transient, public boot settings."""
    # Let Netplan see the seed's exact DHCP policy on its first invocation.
    # The tmpfiles 'f' operation creates a missing file without replacing one.
    # Cloud-init skips a second generate and its fixed-timeout daemon-reload
    # when the existing config and the NoCloud network-config are identical.
    policy = json.dumps(ebbr_cidata.network_definition(), separators=(",", ":"))
    credentials = {}
    args = [
        "root=LABEL=cloudimg-rootfs ro console=ttyS0,115200n8 earlycon=sbi",
        "systemd.default_timeout_start_sec=7200s systemd.default_device_timeout_sec=7200s",
        # RQIO presents one path. Starting multipathd in dracut can exceed
        # the initrd shutdown deadline on the way to the real root.
        "udev.event_timeout=7200 udev.children_max=2 rd.retry=1800 rd.multipath=0",
    ]
    if series == "26.04":
        # The 7.0 EFI stub drops whole trailing options above 1023 bytes.
        # Order cloud-init from the Netplan unit and use udevadm's short flags.
        ordering = "After=systemd-tmpfiles-setup.service boot-efi.mount\nBefore=cloud-init-main.service"
    else:
        # The Ubuntu root already contains the matching module tree.
        args.append("rd.driver.export=0 systemd.setenv=SYSTEMD_BUS_TIMEOUT=900s")
        credentials["systemd.unit-dropin.cloud-init-main.service"] = (
            "[Unit]\nAfter=boot-efi.mount netplan-configure.service\n"
            "[Service]\nTimeoutStopSec=900s\n"
        )
        # The broker can signal READY before it can answer clients. Confirm
        # a round trip before basic.target starts competing for this hart.
        credentials["systemd.unit-dropin.dbus-broker.service"] = (
            "[Service]\nExecStartPost=busctl --system --timeout=900s call "
            "org.freedesktop.DBus /org/freedesktop/DBus org.freedesktop.DBus GetId\n"
        )
        # Ubuntu overrides the manager default with a 20 s Plymouth deadline.
        credentials["systemd.unit-dropin.plymouth-quit.service"] = "[Service]\nTimeoutSec=900s\n"
        # On an empty system the daemon can go back to standby before
        # 'snap wait' has finished starting. Keep it up for this request.
        args.append("systemd.setenv=SNAPD_STANDBY_WAIT=30m")
        credentials["systemd.unit-dropin.snapd.seeded.service"] = (
            "[Unit]\nWants=snapd.service\nAfter=snapd.service\n"
        )
        # On cold start fwupdmgr can exhaust its own timer launching the
        # D-Bus daemon. Let the daemon start before requesting metadata.
        credentials["systemd.unit-dropin.fwupd.service"] = "[Service]\nTimeoutStartSec=2h\n"
        credentials["systemd.unit-dropin.fwupd-refresh.service"] = (
            "[Unit]\nWants=fwupd.service\nAfter=fwupd.service\n"
            "[Service]\nTimeoutStartSec=2h\n"
        )
        ordering = "After=systemd-tmpfiles-setup.service"
    credentials.update({
        "systemd.unit-dropin.systemd-modules-load.service": "[Service]\nTimeoutSec=900s\n",
        # udevadm control normally waits 60s for its own Varlink reply. Keep both
        # Ubuntu 26 post-start operations, including the network device trigger.
        "systemd.unit-dropin.netplan-configure.service": (
            f"[Unit]\n{ordering}\n"
            "[Service]\nExecStartPost=\n"
            "ExecStartPost=udevadm control -t 7200 -R\n"
            "ExecStartPost=udevadm trigger -c add -s net\n"
        ),
        "tmpfiles.extra": f"f /etc/netplan/50-cloud-init.yaml 0600 - - - network: {policy}\n",
    })
    for name, contents in credentials.items():
        value = base64.b64encode(contents.encode()).decode()
        args.append(f"systemd.set_credential_binary={name}:{value}")
    return "linux /vmlinuz " + " ".join(args) + "; initrd /initrd.img; boot"


def console(serial, bridge, directory, kernel_baud, grub_timeouts=False, series="26.10"):
    """Stay attached after login. Losing stdout must never tear down a mounted root."""
    tail = b""
    paused = False
    in_guest = False
    menu_deadline = 0
    waiting_prompt = False
    with (directory / "uart.log").open("ab") as log, (directory / "uart.index").open("a") as index:
        while bridge.poll() is None:
            if menu_deadline:
                if time.monotonic() >= menu_deadline:
                    print("GRUB menu not observed. Following the stock serial rate.", file=sys.stderr)
                    change_speed(serial.fd, kernel_baud)
                    in_guest, menu_deadline = True, 0
                else:
                    serial.write(b"\x1b")
            if not select.select([serial.fd], [], [], 0.05 if menu_deadline else 1)[0]:
                continue
            chunk = record_chunk(serial, log, index)
            tail = (tail + chunk)[-4096:]
            if in_guest:
                if b"reboot: Restarting system" in tail:
                    change_speed(serial.fd, 115200)
                    in_guest, tail = False, b""
                continue
            if menu_deadline and b"GNU GRUB" in tail:
                # Allow the menu to finish drawing and discard any outstanding Escape keys.
                time.sleep(1.5)
                serial.write(b"c")
                menu_deadline, waiting_prompt, tail = 0, True, b""
            elif waiting_prompt and b"grub> " in tail:
                send_line(serial, grub_boot_line(series), lambda: record_chunk(serial, log, index))
                in_guest, waiting_prompt, tail = True, False, b""
            elif re.search(rb"Booting: Label: virtio [0-9]+[^\n]*\n", tail):
                tail = b""
                if grub_timeouts:
                    menu_deadline = time.monotonic() + 8
                else:
                    # Stock GRUB passes console=ttyS0 without a rate (Linux defaults to 9600).
                    change_speed(serial.fd, kernel_baud)
                    in_guest = True
            elif not paused and b"Hit any key to stop autoboot:" in tail:
                serial.write(b" ")
                paused, tail = True, b""
            elif paused and b"=> " in tail:
                # Goldfish resets to zero. Set both 32-bit halves before Linux reads it.
                now = time.time_ns() + 500_000_000  # paced UART command delivery
                commands = [f"mw.l 10009004 {now >> 32:x}; mw.l 10009000 {now & 0xffffffff:x}",
                            "setenv boot_targets virtio0 virtio1; run bootcmd"]
                for cmd in commands:
                    send_line(serial, cmd)
                    time.sleep(0.35)
                paused, tail = False, b""
    raise RuntimeError(f"RQIO exited with status {bridge.returncode}. See rqio.log")


def raw_bridge_command(iface, disk, *, cidata=None, blk1=None, snapshot=False, trace_blk=False):
    """Start the RK storage server in its own process on the selected Ethernet segment."""
    if cidata and blk1:
        raise ValueError("choose one of cidata or blk1")
    cmd = [sys.executable, "-u", str(Path(__file__).with_name("os_image_boot.py")),
           "rqio-raw", "--iface", iface, "--disk", str(disk)]
    if cidata:
        cmd += ["--cidata", str(cidata.resolve())]
    elif blk1:
        cmd += ["--blk1", str(blk1.resolve())]
    if snapshot:
        cmd.append("--snapshot")
    if trace_blk:
        cmd.append("--trace-blk")
    return cmd


def bridge_command(args, disk, seed):
    if args.target == "ku5p":
        # RK uses the SoC's raw EtherType transport. Only CU08 selects RqioUdpMode.
        return raw_bridge_command(args.iface, disk, cidata=seed, trace_blk=args.trace_blk)
    return udp_bridge_command(args.server, args.bridge_ip, args.rqio_port, disk,
                              cidata=seed, trace_blk=args.trace_blk)


def boot_board(args, work, disk, bundle, board):
    data = warm_image(bundle, board, work / "runtime.dtb")
    cmd = bridge_command(args, disk, bundle / "cidata.img")
    # Lock before setting termios so a competing invocation cannot change a live console.
    lock = os.open(args.port, os.O_RDONLY | os.O_NOCTTY | os.O_NONBLOCK)
    try:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        serial = upload.Serial(args.port)
        try:
            run_session(args, work, serial, cmd, data)
        finally:
            serial.close()
    finally:
        os.close(lock)


def run_session(args, work, serial, cmd, data):
    if not args.rom_ready:
        wait_rom(serial, args.boot_timeout)
    if args.idle_check:
        subprocess.run([args.idle_check.resolve()], check=True)
    with (work / "rqio.log").open("ab") as log:
        start = log.tell()
        bridge = subprocess.Popen(cmd, stdout=log, stderr=subprocess.STDOUT,
                                  start_new_session=True)
        try:
            with (work / "rqio.log").open("rb") as status:
                status.seek(start)
                for _ in range(100):
                    if bridge.poll() is not None:
                        raise RuntimeError(f"bridge startup failed. See {log.name}")
                    if b"RQIO ready " in status.readline():
                        break
                    time.sleep(0.05)
                else:
                    raise TimeoutError(f"bridge startup timed out. See {log.name}")
            print(f"RQIO PID {bridge.pid}, log {log.name}", flush=True)
            termios.tcflush(serial.fd, termios.TCIFLUSH)
            print(f"Uploading {len(data)} bytes over UART", flush=True)
            upload.load(serial, upload.WARM_REBOOT_ADDR, data)
            if bridge.poll() is not None:
                raise RuntimeError(f"RQIO exited during upload. See {log.name}")
        except BaseException:
            bridge.terminate()
            bridge.wait()
            raise
        try:
            # After sending op 4, even a lost ACK can mean a running guest.
            serial.write(upload.packet(4, upload.WARM_REBOOT_ADDR, 0))
            upload.ack(serial, timeout=90)
            print(f"Warm image verified at {time.time():.6f}", flush=True)
            console(serial, bridge, work, args.kernel_baud, args.grub_timeouts, args.series)
        finally:
            if bridge.poll() is None:
                print(f"RQIO PID {bridge.pid} remains active. Stop only after guest shutdown.",
                      file=sys.stderr)


def working_disk(work, report, target):
    """Keep a separate persistent disk per board, including the original KU15P layout."""
    if target != "ku5p":
        return ubuntu_cloud.working_disk(work, report, target)

    # The cloud helper exposes its verified raw conversion only under "ku15p".
    # Stage it privately, then publish the complete instance under the KU5P name.
    instance = work / target
    src = Path(report["image"]).resolve()
    if instance.is_symlink() or src.is_relative_to(instance.resolve()):
        raise ValueError("keep the pristine image outside the writable guest directory")
    disk = instance / "disk.raw"
    if not instance.exists():
        with tempfile.TemporaryDirectory(dir=work) as tmp:
            staged = ubuntu_cloud.working_disk(Path(tmp), report, "ku15p")
            staged.parent.rename(instance)
        return disk

    size = report["disk_size_bytes"]
    expected = {"sha256": report["sha256_before"], "bytes": size}
    if json.loads((instance / "source.json").read_text()) != expected:
        raise ValueError("existing disk uses a different base. Select a new work directory")
    if disk.is_symlink() or not disk.is_file() or disk.samefile(src):
        raise ValueError("invalid working disk or alias of pristine image")
    if disk.stat().st_size != size or detect_image_format(disk) != "raw":
        raise ValueError("persistent raw disk size or format changed")
    return disk


def ubuntu_boot(args: argparse.Namespace) -> int:
    """Prepare a signed, unmodified Ubuntu base plus an independent persistent guest."""
    work = args.work_dir.expanduser().resolve()
    board = None
    profile = BOARDS.get(args.target)
    if profile:
        if not (args.port and args.hw_target and args.archive):
            raise ValueError(f"{args.target} requires --port, --hw-target and --archive")
        check_adapter(args.hw_target, args.port, args.target)
        board = check_archive(args.archive, args.target)
        if args.target == "ku5p" and not args.iface:
            raise ValueError("ku5p requires --iface for raw Ethernet RQIO")
        if args.target == "ku15p" and args.iface:
            raise ValueError("ku15p uses UDP RQIO. Omit --iface")
    work.mkdir(parents=True, exist_ok=True)
    if args.sha256:
        if not args.image or not re.fullmatch("[a-fA-F0-9]{64}", args.sha256):
            raise ValueError("--sha256 requires --image and a published SHA-256 digest")
        report = verify_image(args.image, args.sha256)
    else:
        report = ubuntu_cloud.fetch_verified(work / "images", args.series, args.build,
                                             args.keyring, args.image)
    print(json.dumps(report, indent=2), flush=True)
    if args.target == "fetch":
        return 0
    key = args.ssh_key.expanduser().read_text().strip()
    if not re.fullmatch(r"(?:ssh-|ecdsa-|sk-)[^ ]+ [a-zA-Z0-9+/=]+(?: [^\n]*)?", key):
        raise ValueError("supply one OpenSSH public key via --ssh-key")
    with fw.bundle_lock(work, fcntl.LOCK_EX | fcntl.LOCK_NB):
        disk = working_disk(work, report, args.target)
    instance = disk.parent
    print(f"Persistent working disk {disk}", flush=True)
    with fw.bundle_lock(instance, fcntl.LOCK_EX | fcntl.LOCK_NB):
        seed = instance / "cidata.img"
        if seed.exists():
            if seed.is_symlink() or key.split()[1].encode() not in seed.read_bytes():
                raise ValueError("existing NoCloud instance needs its original SSH key")
        else:
            # Publish a complete seed. Cloud-init consumes the credentials on first boot.
            with tempfile.TemporaryDirectory(dir=instance) as tmp:
                staged = Path(tmp) / seed.name
                ebbr_cidata.create_cidata_image(
                    staged, fmt="fat16", instance_id=f"ubuntu-{args.target}-{report['sha256_before'][:12]}",
                    ssh_authorized_keys=[key], serial_autologin=False, report_boot=True,
                    slow_board=profile is not None,
                )
                staged.replace(seed)
        firmware, uboot = fw.ensure_ebbr_upstream()
        bundle = instance / "ebbr"
        fw.prepare_ebbr(bundle, firmware, uboot, dts=profile.dts if profile else fw.DEFAULT_DTS,
                        cidata=seed)
        try:
            if args.target == "qemu":
                with qemu_ebbr_command(
                    bundle, disk, cpu=args.cpu, snapshot=False, ssh_port=args.ssh_port,
                ) as cmd:
                    print(f"SSH with ssh -p {args.ssh_port} ubuntu@127.0.0.1", flush=True)
                    return subprocess.call(cmd)
            boot_board(args, instance, disk, bundle, board)
        finally:
            checked_digest(Path(report["image"]), report["sha256_before"])
    return 0


def add_ubuntu_parser(sub):
    p = sub.add_parser("ubuntu-ebbr", help="Fetch or boot a stock Ubuntu RV64 cloud disk")
    p.add_argument("target", choices=("fetch", "qemu", *BOARDS))
    p.add_argument("--work-dir", type=Path, required=True)
    p.add_argument("--series", choices=ubuntu_cloud.SERIES, default="26.10")
    p.add_argument("--build", default="release", help="release[-DATE], current or DATE")
    p.add_argument("--image", type=Path, help="Verify a local base instead of downloading it")
    p.add_argument("--sha256", help="Offline pin for --image, from a trusted SHA256SUMS")
    p.add_argument("--keyring", type=Path, default=ubuntu_cloud.KEYRING)
    p.add_argument("--ssh-key", type=Path, default=Path.home() / ".ssh/id_ed25519.pub")
    p.add_argument("--cpu", default="rva23s64")
    p.add_argument("--ssh-port", type=int, default=2222)
    p.add_argument("--archive", type=Path, help="Archive of the running board bitstream")
    p.add_argument("--port", help="Stable UART device by-id")
    p.add_argument("--hw-target", help="JTAG adapter identity for matching the UART only")
    p.add_argument("--iface", help="Host NIC for KU5P raw Ethernet RQIO")
    p.add_argument("--server", default="192.168.50.1")
    p.add_argument("--bridge-ip", default="192.168.50.93")
    p.add_argument("--rqio-port", type=int, default=9885)
    p.add_argument("--kernel-baud", type=int, choices=(9600, 115200), default=9600)
    p.add_argument("--grub-timeouts", action=argparse.BooleanOptionalAction, default=True,
                   help="Use GRUB's console to extend initrd and systemd timeouts on a slow hart")
    p.add_argument("--boot-timeout", type=int, default=900, help="Seconds waiting for RAPT ready")
    p.add_argument("--rom-ready", action="store_true", help="Already at the RAPT ready prompt")
    p.add_argument("--idle-check", type=Path, help="Run this executable before upload and require success")
    p.add_argument("--trace-blk", action="store_true")
