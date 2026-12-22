#!/usr/bin/env python3
"""Boot stock Ubuntu and BSD images on QEMU or an already configured Raptor board.

Ubuntu uses the signed cloud image, persistent guest storage and a NoCloud seed.
BSD can boot a pristine snapshot or provision a separate copy with benchmarks.
The optional counter firmware and direct kernel payload serve the BSD targets.
"""
from __future__ import annotations

import argparse
from contextlib import closing
import os
from pathlib import Path
import re
import select
import shutil
import signal
import subprocess
import sys
import time

REPO = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(REPO / "fpga/common/scripts"))
sys.path.insert(0, str(REPO / "linux"))

from board_dtb import STORAGE_BUSES, rewrite_io_dtb  # noqa: E402
from bsd_provision import QEMU_CPU_FLAGS, provision_image  # noqa: E402
import ebbr_firmware as fw  # noqa: E402
from ebbr_firmware import ensure_ebbr_upstream  # noqa: E402
from ebbr_image import sha256_file  # noqa: E402
import ebbr_qemu as qemu  # noqa: E402
import netboot  # noqa: E402
from raptor_qemu_bridge import serve_session, udp_bridge_command  # noqa: E402
from rqio import BuiltinBackend, RawEthernetTransport  # noqa: E402
import ubuntu_ebbr  # noqa: E402


def run_cmd(cmd: list[str], *, cwd: Path | None = None) -> None:
    print("+", " ".join(str(x) for x in cmd), flush=True)
    subprocess.run([str(x) for x in cmd], cwd=cwd, check=True)


def build_ebbr_bundle(work_dir: Path, *, dts: Path | None = None, dtb: Path | None = None,
                      smp: bool = False, scounteren: bool = False,
                      jobs: int = 8) -> dict[str, Path]:
    """Use the same manifest, ROM and slot checks for BSD as for Ubuntu."""
    directory = work_dir / ("ebbr-smp" if smp else "ebbr")
    firmware, uboot = ensure_ebbr_upstream()
    digest = None
    if scounteren:
        firmware, _ = build_firmware(work_dir, uboot, jobs=jobs, scounteren=True)
        digest = sha256_file(firmware)
    fw.prepare_ebbr(
        directory, firmware, uboot, dts=dts or (fw.KU15P_SMP2_DTS if smp else fw.KU15P_DTS),
        dtb=dtb, smp=smp, opensbi_sha256=digest,
    )
    return {
        "dir": directory,
        "bootrom": directory / "ebbr_bootrom.bin",
        "fw_dynamic": directory / "fw_dynamic.bin",
        "uboot": directory / "u-boot.bin",
        "dtb": directory / "ebbr.dtb",
        "header": directory / "ebbr.header",
    }


def stage_opensbi_scounteren(src_dir: Path, dst_dir: Path) -> Path:
    """Stage OpenSBI source with U-mode CY/TM/IR counters (CSR_SCOUNTEREN |= 0x07)."""
    stamp = dst_dir / ".raptor_scounteren_v1"
    if stamp.is_file():
        return dst_dir
    if dst_dir.exists():
        shutil.rmtree(dst_dir)
    shutil.copytree(src_dir, dst_dir)

    hart_c = dst_dir / "lib/sbi/sbi_hart.c"
    txt = hart_c.read_text()
    old = "csr_write(CSR_SCOUNTEREN, 0x02);"
    if old not in txt:
        raise RuntimeError(f"expected '{old}' in {hart_c}")
    hart_c.write_text(txt.replace(old, "csr_write(CSR_SCOUNTEREN, 0x07);", 1))

    timer_c = dst_dir / "lib/sbi/sbi_timer.c"
    ttxt = timer_c.read_text()
    t_old = "void sbi_timer_process(void)\n{\n"
    t_new = (
        "void sbi_timer_process(void)\n{\n"
        "\tif (misa_extension('S'))\n"
        "\t\tcsr_set(CSR_SCOUNTEREN, 0x07);\n"
    )
    if t_old not in ttxt:
        raise RuntimeError(f"expected sbi_timer_process in {timer_c}")
    timer_c.write_text(ttxt.replace(t_old, t_new, 1))

    ecall_c = dst_dir / "lib/sbi/sbi_ecall.c"
    etxt = ecall_c.read_text()
    e_old = "\text = sbi_ecall_find_extension(extension_id);\n"
    e_new = (
        "\tif (misa_extension('S'))\n"
        "\t\tcsr_set(CSR_SCOUNTEREN, 0x07);\n"
        + e_old
    )
    if e_old not in etxt:
        raise RuntimeError(f"expected sbi_ecall_find_extension in {ecall_c}")
    ecall_c.write_text(etxt.replace(e_old, e_new, 1))

    stamp.write_text("ok\n")
    return dst_dir


def build_firmware(out_dir: Path, payload_bin: Path | None = None,
                   jobs: int = 8, scounteren: bool = False) -> tuple[Path, Path]:
    """Return OpenSBI fw_dynamic.bin and fw_payload.bin (or u-boot.bin when stock).

    When scounteren is False and payload_bin is None, returns the pinned stock
    upstream OpenSBI 1.9 + U-Boot 2025.10 binaries without compiling OpenSBI.
    When payload_bin is provided (direct-kernel or legacy netboot TFTP) or
    scounteren is True, compiles OpenSBI fw_payload.bin around payload_bin.
    """
    out_dir.mkdir(parents=True, exist_ok=True)
    if payload_bin is None and not scounteren:
        return ensure_ebbr_upstream()
    opensbi_orig = REPO / "third_party/riscv-software-src/opensbi"
    opensbi_src = (
        stage_opensbi_scounteren(opensbi_orig, out_dir / "opensbi-src")
        if scounteren else opensbi_orig
    )
    if payload_bin is None:
        _, payload_bin = ensure_ebbr_upstream()

    # Old per-name directories could contain either counter policy. Keep the
    # two builds separate and bind reuse to the actual kernel or U-Boot bytes.
    mode = "counters" if scounteren else "standard"
    build_dir = out_dir / "opensbi-payload" / mode / payload_bin.stem
    fw_dyn = build_dir / "platform/generic/firmware/fw_dynamic.bin"
    fw_pay = build_dir / "platform/generic/firmware/fw_payload.bin"
    stamp = build_dir / "payload.sha256"
    digest = sha256_file(payload_bin)
    if (fw_dyn.is_file() and fw_pay.is_file() and stamp.is_file()
            and stamp.read_text().strip() == digest):
        return fw_dyn, fw_pay

    build_dir.mkdir(parents=True, exist_ok=True)
    stamp.unlink(missing_ok=True)
    (build_dir / "platform/generic/firmware/fw_payload.o").unlink(missing_ok=True)
    cmd = [
        "make", "-C", str(opensbi_src),
        "CROSS_COMPILE=riscv64-linux-gnu-",
        "PLATFORM=generic",
        "PLATFORM_RISCV_XLEN=64",
        "PLATFORM_RISCV_ISA=rv64imafdc_zicsr_zifencei",
        "FW_PAYLOAD=y",
        f"FW_PAYLOAD_PATH={payload_bin.resolve()}",
        "FW_PAYLOAD_OFFSET=0x200000",
        f"O={build_dir.resolve()}",
        f"-j{jobs}",
    ]
    run_cmd(cmd)
    if not (fw_dyn.is_file() and fw_pay.is_file()):
        raise RuntimeError("OpenSBI build did not produce fw_dynamic.bin / fw_payload.bin")
    stamp.write_text(digest + "\n")
    return fw_dyn, fw_pay


def prepare_runtime_dtb(base_dtb: Path, out_dtb: Path, bootargs: str = "",
                        strip_unused_buses: bool = True,
                        ram_mb: int = 1024, blk1: bool = False) -> Path:
    """Create runtime DTB with fresh rng-seed and without unused PCIe/SDHCI scans."""
    out_dtb.parent.mkdir(parents=True, exist_ok=True)
    remove = ["syscon@102000"]
    if strip_unused_buses:
        remove.extend(STORAGE_BUSES)
    rewrite_io_dtb(base_dtb, out_dtb, rqio=True, blk1=blk1, remove=remove)
    if ram_mb > 0:
        ram_bytes = ram_mb * 1024 * 1024
        subprocess.run(
            [
                "fdtput", "-t", "x", str(out_dtb), "/memory@80000000", "reg",
                "0", "0x80000000",
                f"0x{(ram_bytes >> 32) & 0xFFFFFFFF:x}",
                f"0x{ram_bytes & 0xFFFFFFFF:x}",
            ],
            check=True,
        )
    fw.inject_rng_seed(out_dtb, size=64)
    if bootargs:
        subprocess.run(
            ["fdtput", "-t", "s", str(out_dtb), "/chosen", "bootargs", bootargs],
            check=True,
        )
    else:
        subprocess.run(
            ["fdtput", "-d", str(out_dtb), "/chosen", "bootargs"],
            check=False, stderr=subprocess.DEVNULL,
        )
    return out_dtb


def discover_guest_ip(mac: str, server_ip: str) -> str | None:
    mac_l = mac.lower()
    lease_dirs = [
        Path("/var/lib/NetworkManager"),
        Path("/var/lib/misc"),
    ]
    best_ts = -1
    best_ip = None
    for d in lease_dirs:
        try:
            if not d.is_dir():
                continue
            lease_files = list(d.glob("*leases*"))
        except OSError:
            continue
        for lf in lease_files:
            try:
                for line in lf.read_text().splitlines():
                    parts = line.split()
                    if len(parts) >= 3 and parts[1].lower() == mac_l:
                        ts = int(parts[0]) if parts[0].isdigit() else 0
                        if ts >= best_ts:
                            best_ts = ts
                            best_ip = parts[2]
            except OSError:
                continue
    if best_ip:
        return best_ip
    # Fallback: inspect kernel neighbor / ARP cache (`ip neigh`)
    try:
        out = subprocess.check_output(["ip", "neigh"], text=True)
        prefix = ".".join(server_ip.split(".")[:3]) + "."
        fallback_ip = None
        for line in out.splitlines():
            if mac_l in line.lower() and line.startswith(prefix):
                cand = line.split()[0]
                if "REACHABLE" in line or "DELAY" in line:
                    return cand
                fallback_ip = cand
        if fallback_ip:
            return fallback_ip
    except (OSError, subprocess.SubprocessError):
        pass
    return None


LOGIN_PROMPT = rb"(?:^|[\r\n])[^\r\n]{0,80}login:[ \t]*"
KERNEL_BANNER = rb"FreeBSD |NetBSD |Linux version "


def qemu_boot(args: argparse.Namespace) -> int:
    """Boot a raw or qcow2 UEFI disk on virt, optionally checking for a login prompt."""
    disk = args.disk.resolve()
    if not disk.is_file():
        raise FileNotFoundError(f"disk image not found: {disk}")
    bundle = build_ebbr_bundle(
        args.work_dir.resolve(), smp=args.smp > 1, scounteren=args.opensbi_scounteren, jobs=args.jobs,
    )
    base = qemu.virt_command(args.cpu, args.memory, args.smp, interactive=not args.boot_check)
    base += ["-device", "virtio-rng-device"]
    base += qemu.user_network(args.ssh_port, mac=args.mac)
    with qemu.virt_handoff(bundle["dir"], base, smp=args.smp, disk=disk,
                           snapshot=args.snapshot, cidata=args.cidata) as cmd:
        print("+", " ".join(cmd), flush=True)
        if not args.boot_check:
            return subprocess.call(cmd)
        patterns = {
            "opensbi_s": rb"OpenSBI v",
            "uboot_s": rb"U-Boot ",
            "efi_s": rb"EFI|NetBSD/riscv64 efiboot",
            "kernel_s": KERNEL_BANNER,
            "login_prompt_s": LOGIN_PROMPT,
        }
        milestones, total = qemu.watch_boot(
            cmd, args.boot_timeout, patterns, log_path=args.log, stop_at="login_prompt_s",
        )
        print(f"\n[qemu-boot] milestones={milestones} bytes={total}", flush=True)
        if "login_prompt_s" not in milestones:
            raise TimeoutError(f"OS did not reach login: within {args.boot_timeout}s")
        return 0


def fpga_boot(args: argparse.Namespace) -> int:
    disk = args.disk.resolve()
    if not disk.is_file():
        raise FileNotFoundError(f"disk image not found: {disk}")

    work_dir = args.work_dir.resolve()
    work_dir.mkdir(parents=True, exist_ok=True)

    if args.dtb:
        dtb_src = args.dtb.resolve()
    else:
        dts = fw.KU15P_SMP2_DTS if args.smp else fw.KU15P_DTS
        if args.board.resolve().name == "rk-xcku5p-f":
            if args.smp:
                raise ValueError("KU5P SMP requires a matching --dtb")
            dts = fw.KU5P_DTS
        dtb_src = fw.compile_dtb(dts, work_dir / "board.dtb")

    runtime_dtb = prepare_runtime_dtb(
        dtb_src,
        work_dir / "runtime.dtb",
        bootargs=args.bootargs or "",
        strip_unused_buses=not args.keep_pcie,
        ram_mb=args.ram_mb,
        blk1=bool(args.cidata or args.blk1),
    )

    storage = dict(cidata=args.cidata, blk1=args.blk1, snapshot=args.snapshot)
    if args.iface:
        bridge_cmd = ubuntu_ebbr.raw_bridge_command(args.iface, disk, **storage)
    else:
        bridge_cmd = udp_bridge_command(args.server, args.bridge_ip, args.rqio_port, disk, **storage)
    bridge_log = (work_dir / "rqio_bridge.log").open("w")
    print("+", " ".join(bridge_cmd), flush=True)
    bridge_proc = subprocess.Popen(
        bridge_cmd, stdout=bridge_log, stderr=subprocess.STDOUT
    )

    try:
        t0 = time.monotonic()
        if args.ebbr_openocd:
            ebbr = build_ebbr_bundle(
                work_dir, smp=args.smp, scounteren=args.opensbi_scounteren, dtb=runtime_dtb,
            )
            load_tcl = ebbr["dir"] / "load.tcl"
            fw.jtag_load_script(ebbr["dir"], load_tcl)
            run_cmd(["openocd", "-f", str(args.ebbr_openocd.resolve()), "-f", str(load_tcl)])
        else:
            payload_bin = args.kernel.resolve() if args.kernel else ensure_ebbr_upstream()[1]
            _, fw_payload = build_firmware(
                work_dir, payload_bin=payload_bin, scounteren=args.opensbi_scounteren,
            )
            netboot.upload(
                args.port,
                fw_payload,
                runtime_dtb,
                work_dir / "netboot",
                args.server,
                args.loader_ip,
                args.tftp_port,
                console=False,
                wait_ready=args.wait_ready,
                network={"driver": "virtio_net", "mac": args.mac},
                xlen=64,
            )
        t_tftp = time.monotonic()
        print(f"[fpga-boot] Firmware handoff complete in {t_tftp - t0:.2f}s", flush=True)

        # Monitor UART until login: (and optionally keep console or exit for SSH)
        from upload import Serial  # noqa: E402
        ser = Serial(args.port)
        log_path = work_dir / "uart_boot.log"
        uboot_nudged = False
        milestones: dict[str, float] = {"tftp_done_s": round(t_tftp - t0, 2)}
        buf = b""
        try:
            with log_path.open("wb") as lf:
                deadline = time.monotonic() + args.boot_timeout
                while time.monotonic() < deadline:
                    if bridge_proc.poll() is not None:
                        raise RuntimeError(
                            f"raptor_qemu_bridge exited early ({bridge_proc.returncode})"
                        )
                    if select.select([ser.fd], [], [], 0.25)[0]:
                        chunk = os.read(ser.fd, 4096)
                        if chunk:
                            os.write(1, chunk)
                            lf.write(chunk)
                            lf.flush()
                            buf = (buf + chunk)[-8192:]
                            rel = round(time.monotonic() - t_tftp, 2)
                            if "opensbi_s" not in milestones and b"OpenSBI" in buf:
                                milestones["opensbi_s"] = rel
                            if "uboot_s" not in milestones and b"U-Boot " in buf:
                                milestones["uboot_s"] = rel
                            if not uboot_nudged and b"Autoboot in " in buf:
                                os.write(ser.fd, b"\r")
                                uboot_nudged = True
                            if "kernel_s" not in milestones and re.search(KERNEL_BANNER, buf):
                                milestones["kernel_s"] = rel
                            if "root_mount_s" not in milestones and (
                                b"root on " in buf or b"Mounting from " in buf
                            ):
                                milestones["root_mount_s"] = rel
                            if "sshd_s" not in milestones and (
                                b"Starting sshd" in buf or b"Server listening on" in buf
                            ):
                                milestones["sshd_s"] = rel
                            if re.search(LOGIN_PROMPT, buf[-1024:]):
                                milestones["login_prompt_s"] = rel
                                break
        finally:
            ser.close()

        guest_ip = discover_guest_ip(args.mac, args.server)
        print(f"\n[fpga-boot] milestones={milestones} guest_ip={guest_ip}", flush=True)
        if "login_prompt_s" not in milestones:
            raise TimeoutError(f"OS did not reach login: within {args.boot_timeout}s")

        if args.keep_alive:
            signal.signal(signal.SIGTERM, lambda *_: (_ for _ in ()).throw(SystemExit(0)))
            print(
                f"[fpga-boot] RQIO bridge PID={bridge_proc.pid} active for {disk.name} "
                f"(guest_ip={guest_ip}); press Ctrl-C to stop.",
                flush=True,
            )
            try:
                while bridge_proc.poll() is None:
                    time.sleep(1.0)
            except KeyboardInterrupt:
                pass
        return 0
    finally:
        if bridge_proc.poll() is None:
            bridge_proc.terminate()
            try:
                bridge_proc.wait(timeout=5)
            except subprocess.TimeoutExpired:
                bridge_proc.kill()
        bridge_log.close()


def raw_session(args: argparse.Namespace) -> int:
    """Signal readiness to the UART loader only after locking storage and binding the NIC."""
    with closing(BuiltinBackend(disk_path=args.disk, blk1_path=args.cidata or args.blk1,
                                blk1_ro=args.cidata is not None, snapshot=args.snapshot,
                                blk_irq=3)) as backend:
        backend.virtio_blk0.trace = args.trace_blk
        with closing(RawEthernetTransport(args.iface)) as transport:
            print(f"RQIO ready on {args.iface}", flush=True)
            serve_session(transport, backend)
    return 0


def add_storage_args(parser):
    parser.add_argument("--disk", type=Path, required=True)
    disks = parser.add_mutually_exclusive_group()
    disks.add_argument("--cidata", type=Path, help="read-only NoCloud seed disk")
    disks.add_argument("--blk1", type=Path, help="second writable raw disk")
    parser.add_argument("--snapshot", action="store_true")


def main() -> int:
    p = argparse.ArgumentParser(description=__doc__)
    sub = p.add_subparsers(dest="cmd", required=True)

    ubuntu_ebbr.add_ubuntu_parser(sub)

    raw = sub.add_parser("rqio-raw", help="Serve KU5P disks over raw Ethernet")
    raw.add_argument("--iface", required=True)
    add_storage_args(raw)
    raw.add_argument("--trace-blk", action="store_true")

    pfw = sub.add_parser("firmware", help="Stage stock OpenSBI 1.9 + U-Boot 2025.10 (or build custom)")
    pfw.add_argument("--work-dir", type=Path, required=True)
    pfw.add_argument("--kernel", type=Path, help="Optional flat kernel instead of U-Boot")
    pfw.add_argument("--opensbi-scounteren", action="store_true",
                     help="Build custom OpenSBI with U-mode rdcycle/rdinstret enabled")
    pfw.add_argument("--jobs", type=int, default=8)

    pqb = sub.add_parser("qemu-boot",
                         help="Boot .img/.raw in QEMU via unified EBBR (OpenSBI 1.9 + U-Boot)")
    pqb.add_argument("--disk", type=Path, required=True)
    pqb.add_argument("--cidata", type=Path, help="Optional read-only NoCloud seed disk")
    pqb.add_argument("--work-dir", type=Path, required=True)
    pqb.add_argument("--cpu", default=QEMU_CPU_FLAGS)
    pqb.add_argument("--smp", type=int, default=2)
    pqb.add_argument("--memory", default="4G")
    pqb.add_argument("--mac", default="02:52:41:50:15:01")
    pqb.add_argument("--ssh-port", type=int, default=0)
    pqb.add_argument("--snapshot", action="store_true")
    pqb.add_argument("--opensbi-scounteren", action="store_true")
    pqb.add_argument("--boot-check", action="store_true",
                     help="Non-interactive boot until login: prompt and exit 0")
    pqb.add_argument("--log", type=Path, help="Save verbatim serial log (with --boot-check)")
    pqb.add_argument("--boot-timeout", type=int, default=300)
    pqb.add_argument("--jobs", type=int, default=8)

    ppr = sub.add_parser("provision", help="Provision NetBSD/FreeBSD image in QEMU")
    ppr.add_argument("--os", choices=("netbsd", "freebsd"), required=True)
    ppr.add_argument("--src", type=Path, required=True)
    ppr.add_argument("--dst", type=Path, required=True)
    ppr.add_argument("--work-dir", type=Path, required=True)
    ppr.add_argument("--kernel", type=Path, help="Optional NetBSD kernel for fast QEMU boot")
    ppr.add_argument("--timeout", type=int, default=420)

    pfb = sub.add_parser("fpga-boot", help="Boot .img/.raw on FPGA over VirtIO-Net and RQIO")
    pfb.add_argument("--board", type=Path, default=REPO / "fpga/mlk-cu08-ku15p")
    pfb.add_argument("--dtb", type=Path, help="Override the board EBBR device tree")
    add_storage_args(pfb)
    pfb.add_argument("--iface", help="Dedicated host NIC for native RK raw Ethernet RQIO")
    pfb.add_argument("--work-dir", type=Path, required=True)
    pfb.add_argument("--port", required=True, help="FPGA UART serial device")
    pfb.add_argument("--kernel", type=Path, help="Optional direct flat kernel binary")
    pfb.add_argument("--ebbr-openocd", type=Path,
                     help="Load unified EBBR OpenSBI+U-Boot+DTB via OpenOCD JTAG SBA (zero netboot.c)")
    pfb.add_argument("--smp", action="store_true", help="Enable EBBR_SMP=1 BootROM & SMP2 DTB")
    pfb.add_argument("--opensbi-scounteren", action="store_true",
                     help="Use OpenSBI with U-mode rdcycle/rdinstret enabled")
    pfb.add_argument("--bootargs", default="")
    pfb.add_argument("--server", default="192.168.50.1")
    pfb.add_argument("--loader-ip", help="FPGA TFTP loader address")
    pfb.add_argument("--bridge-ip", help="FPGA UDP peer for CU08 or a custom UDP build")
    pfb.add_argument("--mac", help="FPGA VirtIO-Net MAC address")
    pfb.add_argument("--tftp-port", type=int, default=6969)
    pfb.add_argument("--rqio-port", type=int, default=9885)
    pfb.add_argument("--wait-ready", action="store_true")
    pfb.add_argument("--keep-pcie", action="store_true")
    pfb.add_argument("--keep-alive", action="store_true")
    pfb.add_argument("--ram-mb", type=int, default=1024,
                     help="Guest DDR4 size in MiB in runtime DTB (0 keeps native DTB size)")
    pfb.add_argument("--boot-timeout", type=int, default=900)

    args = p.parse_args()
    if args.cmd == "rqio-raw":
        return raw_session(args)
    if args.cmd == "ubuntu-ebbr":
        try:
            return ubuntu_ebbr.ubuntu_boot(args)
        except (OSError, ValueError, RuntimeError, subprocess.SubprocessError) as exc:
            p.exit(1, f"{p.prog}: {exc}\n")
    if args.cmd == "firmware":
        dyn, pay = build_firmware(
            args.work_dir.resolve(), args.kernel, jobs=args.jobs,
            scounteren=args.opensbi_scounteren,
        )
        print(f"FW_DYNAMIC={dyn}\nFW_PAYLOAD={pay}")
        return 0
    if args.cmd == "qemu-boot":
        return qemu_boot(args)
    if args.cmd == "provision":
        provision_image(args.os, args.src.resolve(), args.dst.resolve(),
                        args.work_dir.resolve(), args.kernel, timeout_s=args.timeout)
        return 0
    rk = args.board.resolve().name == "rk-xcku5p-f"
    args.mac = args.mac or ("02:52:41:50:05:01" if rk else "02:52:41:50:15:01")
    args.loader_ip = args.loader_ip or ("192.168.50.88" if rk else "192.168.50.92")
    if rk and not (args.iface or args.bridge_ip):
        p.error("native RK requires --iface for raw Ethernet RQIO")
    if args.iface and args.bridge_ip:
        p.error("choose either --iface or --bridge-ip")
    if not args.iface and not args.bridge_ip:
        args.bridge_ip = "192.168.50.93"
    return fpga_boot(args)


if __name__ == "__main__":
    raise SystemExit(main())
