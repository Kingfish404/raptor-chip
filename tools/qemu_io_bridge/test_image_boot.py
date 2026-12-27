"""Host-only regression checks for EBBR firmware, disks and guest launchers."""
import base64
import io
import json
import os
from pathlib import Path
import shutil
import socket
import struct
import subprocess
import sys
import tempfile
from types import SimpleNamespace
import unittest
import zlib
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parent))
import os_image_boot
from os_image_boot import fw, qemu, ubuntu_ebbr as ubuntu, udp_bridge_command


@unittest.skipUnless(all(shutil.which(tool) for tool in ("dtc", "fdtget", "fdtput")),
                     "device tree tools required")
class UbuntuBoardTest(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.work = Path(tmp.name)

    @staticmethod
    def seal(archive):
        names = ["board.dtb", "manifest.json", *(p.name for p in archive.glob("*.bit"))]
        (archive / "SHA256SUMS").write_text("".join(
            f"{fw.sha256_file(archive / name)}  {name}\n" for name in names
        ))

    def archive(self, target, **overrides):
        from fpga_build import region_map, render_board_dts

        rk = target == "ku5p"
        directory = "rk-xcku5p-f" if rk else "mlk-cu08-ku15p"
        profile = json.loads((os_image_boot.REPO / "fpga" / directory / "board.json").read_text())
        config = dict(xlen=64, memory="ddr", clock_mhz=75, vector=1, ethernet=int(rk),
                      virtio_net=1, qemu_bridge=1, coherent_dma=1)
        if not rk:
            config.update(cm005_bridge=1, cm005_ethernet=1)
        config.update(overrides)
        archive = self.work / directory
        archive.mkdir(exist_ok=True)
        (archive / "manifest.json").write_text(json.dumps({"configuration": config}))
        (archive / profile["bitstream"]).write_bytes(target.encode())
        (archive / "timing.pass").write_text("PASS\n")
        source = archive / "board.dts"
        source.write_text(render_board_dts(
            SimpleNamespace(**config), (2 if rk else 4) << 30, profile, region_map(), True,
        ))
        fw.compile_dtb(source, archive / "board.dtb")
        self.seal(archive)
        return archive

    def test_board_contract_and_archive_integrity(self):
        for target, bit in (("ku5p", "rapt_rk.bit"), ("ku15p", "rapt_cu08.bit")):
            with self.subTest(target=target):
                archive = self.archive(target)
                self.assertEqual(ubuntu.check_archive(archive, target), archive / "board.dtb")
                other = "ku15p" if target == "ku5p" else "ku5p"
                with self.assertRaises(ValueError):
                    ubuntu.check_archive(archive, other)
                for name in (bit, "board.dtb", "manifest.json"):
                    path = archive / name
                    original = path.read_bytes()
                    path.write_bytes(original + b" ")
                    with self.assertRaisesRegex(ValueError, "SHA-256 mismatch"):
                        ubuntu.check_archive(archive, target)
                    path.write_bytes(original)
                (archive / "timing.pass").write_text("FAIL")
                with self.assertRaisesRegex(ValueError, "timing"):
                    ubuntu.check_archive(archive, target)

    def test_required_hardware(self):
        for target, flags in (("ku5p", ["ethernet"]), ("ku15p", ["cm005_bridge", "cm005_ethernet"])):
            for flag in flags + ["qemu_bridge", "virtio_net", "vector", "coherent_dma"]:
                with self.subTest(target=target, flag=flag), self.assertRaisesRegex(ValueError, flag):
                    ubuntu.check_archive(self.archive(target, **{flag: 0}), target)
        for change in (dict(memory="bram"), dict(xlen=32), dict(nharts=2), dict(sampling=True)):
            with self.subTest(change=change), self.assertRaises(ValueError):
                ubuntu.check_archive(self.archive("ku5p", **change), "ku5p")

    def test_dtb_rejects_wrong_board_hart_count_mmu_and_memory(self):
        changes = (
            (["-t", "s"], ["/", "compatible", "raptor,cu08"]),
            (["-c"], ["/cpus/cpu@2"]),
            (["-t", "s"], [ubuntu.CPU, "mmu-type", "riscv,sv39"]),
            (["-t", "x"], ["/memory@80000000", "reg", "0", "80000000", "1", "0"]),
        )
        for options, values in changes:
            with self.subTest(values=values):
                archive = self.archive("ku5p")
                subprocess.run(["fdtput", *options, archive / "board.dtb", *values], check=True)
                self.seal(archive)
                with self.assertRaisesRegex(ValueError, "single-hart Sv48"):
                    ubuntu.check_archive(archive, "ku5p")

    def test_reject_invalid_configuration(self):
        archive = self.archive("ku5p")
        for manifest in ([], {}, {"configuration": None}, {"configuration": []}):
            (archive / "manifest.json").write_text(json.dumps(manifest))
            self.seal(archive)
            with self.subTest(manifest=manifest), self.assertRaisesRegex(ValueError, "configuration"):
                ubuntu.check_archive(archive, "ku5p")

    def test_ku5p_storage_ready_only_after_bind(self):
        disk, seed = self.work / "disk.raw", self.work / "cidata.img"
        argv = ["os_image_boot.py", "rqio-raw", "--iface", "board0", "--disk", str(disk),
                "--cidata", str(seed), "--trace-blk"]
        with (mock.patch.object(sys, "argv", argv), mock.patch("sys.stdout", io.StringIO()) as log,
              mock.patch.object(os_image_boot, "BuiltinBackend") as backend,
              mock.patch.object(os_image_boot, "RawEthernetTransport") as transport,
              mock.patch.object(os_image_boot, "serve_session") as serve):
            transport.side_effect = OSError("bind failed")
            with self.assertRaisesRegex(OSError, "bind failed"):
                os_image_boot.main()
            self.assertNotIn("RQIO ready", log.getvalue())
            serve.assert_not_called()
            backend.return_value.close.assert_called_once()
            transport.side_effect = None
            self.assertEqual(os_image_boot.main(), 0)
            transport.assert_called_with("board0")
            backend.assert_called_with(disk_path=disk, blk1_path=seed, blk1_ro=True,
                                       snapshot=False, blk_irq=3)
            self.assertTrue(backend.return_value.virtio_blk0.trace)
            self.assertIn("RQIO ready on board0", log.getvalue())
            serve.assert_called_once_with(transport.return_value, backend.return_value)
            transport.return_value.close.assert_called_once()
            self.assertEqual(backend.return_value.close.call_count, 2)

    def test_ku5p_raw_ethernet_disk_features(self):
        # Exercise the real transport, MMIO dispatch and disk backend with an in-memory NIC.
        from rqio import BLK0_BASE, BLK1_BASE, MAGIC, MSG_MMIO_REQ, MSG_MMIO_RESP, PROTO_VER

        disk, seed = self.work / "disk.raw", self.work / "cidata.img"
        disk.write_bytes(bytes(8192))
        seed.write_bytes(bytes(4096))
        args = SimpleNamespace(iface="board0", disk=disk, cidata=seed, snapshot=False, trace_blk=False)
        host = bytes.fromhex("020000000001")
        rk = bytes.fromhex("025241500501")
        ethertype = bytes.fromhex("88b5")
        packet = struct.Struct("<2sBBHBBIQ")
        frames = []
        for seq, base in enumerate((BLK0_BASE, BLK1_BASE)):
            # DeviceFeatures at offset 0x10, 32-bit MMIO read.
            request = packet.pack(MAGIC, PROTO_VER, MSG_MMIO_REQ, seq, 4, 0, base + 0x10, 0)
            frames.append(host + rk + ethertype + request)
        with (mock.patch("rqio.protocol.socket.socket") as factory,
              mock.patch("sys.stdout", io.StringIO())):
            nic = factory.return_value
            nic.getsockname.return_value = ("board0", 0, 0, 0, host)
            nic.recv.side_effect = [*frames, EOFError("end of capture")]
            with self.assertRaisesRegex(EOFError, "end of capture"):
                os_image_boot.raw_session(args)
            nic.bind.assert_called_once_with(("board0", 0))
            nic.close.assert_called_once()
            self.assertEqual(nic.send.call_count, 2)
            for seq, call in enumerate(nic.send.call_args_list):
                frame, = call.args
                self.assertEqual(frame[:14], rk + host + ethertype)
                reply = packet.unpack_from(frame, 14)
                self.assertEqual(reply[:5], (MAGIC, PROTO_VER, MSG_MMIO_RESP, seq, 0))
                self.assertEqual(bool(reply[-1] & (1 << 5)), seq == 1)  # VIRTIO_BLK_F_RO

    def test_generic_fpga_network_defaults(self):
        common = ["os_image_boot.py", "fpga-boot", "--port", "example", "--disk", "guest.raw",
                  "--work-dir", str(self.work)]
        for board, options, ip, mac in (
            ("rk-xcku5p-f", ["--iface", "board0"], "192.168.50.88", "02:52:41:50:05:01"),
            ("mlk-cu08-ku15p", [], "192.168.50.92", "02:52:41:50:15:01"),
        ):
            argv = [*common, "--board", board, *options]
            with (self.subTest(board=board), mock.patch.object(sys, "argv", argv),
                  mock.patch.object(os_image_boot, "fpga_boot") as boot):
                os_image_boot.main()
                args, = boot.call_args.args
                self.assertEqual((args.loader_ip, args.mac), (ip, mac))
                if options:
                    self.assertEqual(args.iface, "board0")
                    self.assertIsNone(args.bridge_ip)
                else:
                    self.assertEqual(args.bridge_ip, "192.168.50.93")

    def test_make_board_entry_points(self):
        for target, board in (("ku5p", "rk-xcku5p-f"), ("ku15p", "mlk-cu08-ku15p")):
            # Echo the launch arguments. No image fetch, UART or adapter access.
            cmd = ["make", "--no-print-directory", "-s", "-C", str(os_image_boot.REPO / "fpga" / board),
                   "ubuntu-ebbr-boot", "PYTHON=echo", f"UBUNTU_ARCHIVE={self.work}",
                   "UART_PORT=example", "HW_TARGET=*/EXAMPLEA", "RQIO_IFACE=board0"]
            with self.subTest(board=board):
                output = subprocess.check_output(cmd, text=True)
                self.assertIn(f"ubuntu-ebbr {target} ", output)
                self.assertNotIn("ubuntu-test.pub", output)
                self.assertEqual("--iface board0" in output, target == "ku5p")
                self.assertEqual("--bridge-ip 192.168.50.93" in output, target == "ku15p")
                output = subprocess.check_output([*cmd, "UBUNTU_SSH_KEY=guest.pub"], text=True)
                self.assertIn("--ssh-key guest.pub", output)
                disabled = subprocess.run([*cmd, "QEMU_BRIDGE=0"], text=True, capture_output=True)
                self.assertNotEqual(disabled.returncode, 0)
                self.assertIn("Need QEMU_BRIDGE=1", disabled.stdout)

    def test_board_requires_matching_transport_before_image_fetch(self):
        for target, extra in (("ku5p", []), ("ku15p", ["--iface", "board0"])):
            argv = ["os_image_boot.py", "ubuntu-ebbr", target, "--work-dir", str(self.work),
                    "--archive", str(self.archive(target)), "--hw-target", "*/EXAMPLEA",
                    "--port", "/dev/serial/by-id/usb-Xilinx_EXAMPLE-if01-port0", *extra]
            with (self.subTest(target=target), mock.patch.object(sys, "argv", argv),
                  mock.patch.object(ubuntu.ubuntu_cloud, "fetch_verified") as fetch,
                  mock.patch("sys.stderr", io.StringIO()) as log, self.assertRaises(SystemExit) as error):
                os_image_boot.main()
            self.assertEqual(error.exception.code, 1)
            self.assertIn("--iface", log.getvalue())
            fetch.assert_not_called()

    def test_native_trees(self):
        for source, size, harts in ((fw.KU5P_DTS, "0 80000000", 1),
                                    (fw.KU15P_DTS, "1 0", 1),
                                    (fw.KU15P_SMP2_DTS, "1 0", 2)):
            with self.subTest(source=source):
                dtb = self.work / "native.dtb"
                result = subprocess.run(["dtc", "-I", "dts", "-O", "dtb", "-o", dtb, source],
                                        check=True, capture_output=True)
                self.assertEqual(result.stderr, b"")
                self.assertEqual(ubuntu.prop(dtb, "/memory@80000000", "reg", "x"),
                                 "0 80000000 " + size)
                cpus = subprocess.check_output(["fdtget", "-l", dtb, "/cpus"], text=True)
                self.assertEqual(cpus.split(), [f"cpu@{hart}" for hart in range(harts)])
                self.assertEqual(ubuntu.prop(dtb, "/cpus", "timebase-frequency", "u"), "1000000")
                for hart in range(harts):
                    node = f"/cpus/cpu@{hart}"
                    self.assertEqual(ubuntu.prop(dtb, node, "mmu-type"), "riscv,sv48")
                for device in ("clint@2000000", "interrupt-controller@c000000"):
                    values = ubuntu.prop(dtb, f"/soc/{device}", "interrupts-extended", "u")
                    self.assertEqual(len(values.split()), 4 * harts)
                nodes = subprocess.check_output(["fdtget", "-l", dtb, "/soc"], text=True).split()
                self.assertEqual([n for n in nodes if n.startswith("rtc@")], ["rtc@10009000"])
                rtc = "/soc/rtc@10009000"
                self.assertEqual(ubuntu.prop(dtb, rtc, "compatible"), "google,goldfish-rtc")
                self.assertEqual(ubuntu.prop(dtb, rtc, "reg", "x"), "0 10009000 0 1000")
                self.assertEqual(ubuntu.prop(dtb, rtc, "interrupts", "u"), "6")
                self.assertEqual(ubuntu.prop(dtb, "/soc/sram@f000000", "reg", "x"), "0 f000000 0 2000")
                for prop, value in (("fifo-size", "1"), ("tx-threshold", "0"), ("no-loopback-test", "")):
                    self.assertEqual(ubuntu.prop(dtb, ubuntu.UART, prop, "u"), value)

    def test_ku5p_adapter_identity_and_channel(self):
        for product in ("FTDI_FT2232H", "Xilinx_FT2232H"):
            port = f"/dev/serial/by-id/usb-{product}_EXAMPLE-if01-port0"
            ubuntu.check_adapter("*/EXAMPLEA", port, "ku5p")
            for bad in (port.replace("if01", "if00"), port.replace("EXAMPLE", "OTHER"),
                        port.replace(product, "Xilinx_MiLianKe"), "/dev/ttyUSB1"):
                with self.assertRaises(ValueError):
                    ubuntu.check_adapter("*/EXAMPLEA", bad, "ku5p")

    @unittest.skipUnless(shutil.which("qemu-img"), "qemu-img required")
    def test_raw_guests_are_persistent_and_isolated(self):
        src = self.work / "base.img"
        src.write_bytes(bytes(4096))
        report = dict(image=str(src), format="raw", disk_size_bytes=4096,
                      sha256_before=fw.sha256_file(src))
        for target in ("ku5p", "ku15p"):
            disk = ubuntu.working_disk(self.work, report, target)
            self.assertEqual(disk, self.work / target / "disk.raw")
            self.assertEqual(disk.read_bytes(), src.read_bytes())
            with disk.open("r+b") as out:
                out.write(target.encode())
            self.assertEqual(ubuntu.working_disk(self.work, report, target), disk)
            self.assertTrue(disk.read_bytes().startswith(target.encode()))
            with self.assertRaisesRegex(ValueError, "different base"):
                ubuntu.working_disk(self.work, dict(report, sha256_before="0" * 64), target)
            disk.unlink()
            disk.hardlink_to(src)
            with self.assertRaisesRegex(ValueError, "alias"):
                ubuntu.working_disk(self.work, report, target)
        self.assertEqual(fw.sha256_file(src), report["sha256_before"])

    @unittest.skipUnless(shutil.which("riscv64-unknown-elf-gcc"), "RV64 toolchain required")
    def test_ubuntu_launch_and_warm_image(self):
        key = self.work / "guest.pub"
        key.write_text("ssh-ed25519 ZXhhbXBsZQ== example")
        base = self.work / "base.img"
        base.write_bytes(bytes(4096))
        digest = fw.sha256_file(base)
        report = dict(image=str(base), format="raw", sha256_before=digest, disk_size_bytes=4096)
        for target, dts, product in (("ku5p", fw.KU5P_DTS, "FTDI_FT2232H"),
                                     ("ku15p", fw.KU15P_DTS, "Xilinx_MiLianKe")):
            archive = self.archive(target)
            disk = self.work / target / "disk.raw"
            disk.parent.mkdir()
            argv = ["os_image_boot.py", "ubuntu-ebbr", target, "--work-dir", str(self.work),
                    "--archive", str(archive), "--image", str(base), "--sha256", digest,
                    "--ssh-key", str(key), "--hw-target", "*/EXAMPLEA", "--trace-blk",
                    "--port", f"/dev/serial/by-id/usb-{product}_EXAMPLE-if01-port0"]
            if target == "ku5p":
                argv += ["--iface", "board0"]
            with (self.subTest(target=target), mock.patch.object(sys, "argv", argv),
                  mock.patch.object(ubuntu, "verify_image", return_value=report),
                  mock.patch.object(ubuntu, "working_disk", return_value=disk),
                  mock.patch.object(ubuntu, "boot_board") as boot):
                self.assertEqual(os_image_boot.main(), 0)
                args, instance, _, bundle, board = boot.call_args.args
                self.assertEqual(fw.verify_bundle(bundle)["dts"], dts.name)
                seed = bundle / "cidata.img"
                self.assertIn(f"ubuntu-{target}-".encode(), seed.read_bytes())
                cmd = ubuntu.bridge_command(args, disk, seed)
                self.assertIn("--trace-blk", cmd)
                self.assertEqual(cmd[cmd.index("--cidata") + 1], str(seed))
                self.assertIn("rqio-raw" if target == "ku5p" else "udp", cmd)
                runtime = instance / "runtime.dtb"
                data = ubuntu.warm_image(bundle, board, runtime)
                for node in (ubuntu.UART, ubuntu.CPU):
                    self.assertEqual(ubuntu.prop(runtime, node, "clock-frequency", "u"), "75000000")
                for name in ("riscv,isa", "riscv,isa-extensions"):
                    self.assertEqual(ubuntu.prop(runtime, ubuntu.CPU, name),
                                     ubuntu.prop(board, ubuntu.CPU, name))
                nodes = subprocess.check_output(["fdtget", "-l", runtime, "/soc"], text=True)
                self.assertNotIn("pcie@", nodes)
                self.assertNotIn("sdhci@", nodes)
                self.assertEqual("bridge@18000000" in nodes, target == "ku15p")
                self.assertIn("rtc@10009000", nodes)
                self.assertEqual(ubuntu.prop(runtime, "/memory@80000000", "reg", "x"),
                                 ubuntu.prop(board, "/memory@80000000", "reg", "x"))
                self.check_warm_data(bundle, runtime, data)

    def check_warm_data(self, bundle, runtime, data):
        upload = ubuntu.upload
        self.assertEqual(upload.WARM_PREFIX.unpack_from(data), (
            upload.WARM_MAGIC, upload.WARM_VERSION, ubuntu.ENTRY, fw.SLOTS["ebbr.dtb"], 5, len(data),
        ))
        paths, header = fw.firmware_slots(bundle, runtime)
        expected = {addr: paths[name].read_bytes() for name, addr in fw.SLOTS.items()}
        expected[fw.HEADER_ADDR] = header
        expected[ubuntu.ENTRY] = (bundle / "ebbr_bootrom.bin").read_bytes()
        for i in range(5):
            address, offset, size, crc = upload.WARM_SEG.unpack_from(
                data, 32 + i * upload.WARM_SEG.size)
            segment = data[offset:offset + size]
            self.assertEqual(zlib.crc32(segment), crc)
            self.assertEqual(segment, expected.pop(address))
        self.assertFalse(expected)
        fw.verify_bundle(bundle)  # Patching must leave the verified source bundle intact.


class ImageBootTest(unittest.TestCase):
    def test_board_adapter_must_match_uart(self):
        board = os_image_boot.ubuntu_ebbr
        port = "/dev/serial/by-id/usb-Xilinx_Board_EXAMPLE1-if01-port0"
        board.check_adapter("*/EXAMPLE1A", port)
        for target, device in [("*", port), ("*/EXAMPLE2A", port), ("*/EXAMPLE1A", "/dev/ttyS0")]:
            with self.assertRaises(ValueError):
                board.check_adapter(target, device)

    def test_uart_rate_follows_stock_efi_and_linux(self):
        board = os_image_boot.ubuntu_ebbr
        uart, bridge = mock.Mock(), mock.Mock()
        chunks = [b"Booting: Label: virt", b"io 0 Device path: /VenHw()\r\n",
                  b"Linux version x\n", b"reboot: Restarting system\n"]
        bridge.poll.side_effect = [None] * len(chunks) + [0]
        with (tempfile.TemporaryDirectory() as td,
              mock.patch.object(board.select, "select", return_value=([uart.fd], [], [])),
              mock.patch.object(board.os, "read", side_effect=chunks),
              mock.patch.object(board.os, "write"),
              mock.patch.object(board, "change_speed") as speed):
            with self.assertRaisesRegex(RuntimeError, "RQIO exited"):
                board.console(uart, bridge, Path(td), 9600)
            self.assertEqual(speed.call_args_list, [mock.call(uart.fd, 9600),
                                                    mock.call(uart.fd, 115200)])
            self.assertEqual((Path(td) / "uart.log").read_bytes(), b"".join(chunks))
            self.assertEqual(len((Path(td) / "uart.index").read_text().splitlines()), len(chunks))

    def test_grub_deadlines_are_transient_and_follow_kernel_updates(self):
        board = os_image_boot.ubuntu_ebbr
        uart, bridge = mock.Mock(), mock.Mock()
        chunks = [b"Booting: Label: virtio 0 Device path: /VenHw()\r\n", b"GNU GRUB  version 2.14",
                  b"grub", b"> ", b"Linux version 7.x\r\n"]
        bridge.poll.side_effect = [None] * len(chunks) + [0]
        with (tempfile.TemporaryDirectory() as td,
              mock.patch.object(board.select, "select", return_value=([uart.fd], [], [])),
              mock.patch.object(board.os, "read", side_effect=chunks),
              mock.patch.object(board.os, "write"),
              mock.patch.object(board.time, "sleep"),
              mock.patch.object(board, "send_line") as send):
            with self.assertRaisesRegex(RuntimeError, "RQIO exited"):
                board.console(uart, bridge, Path(td), 9600, grub_timeouts=True)
            uart.write.assert_any_call(b"\x1b")
            uart.write.assert_any_call(b"c")
            cmd = board.grub_boot_line()
            send.assert_called_once_with(uart, cmd, mock.ANY)
            self.assertIn("linux /vmlinuz root=LABEL=cloudimg-rootfs", cmd)
            self.assertIn("rd.multipath=0", cmd)
            self.assertIn("rd.driver.export=0", cmd)
            self.assertIn("systemd.setenv=SNAPD_STANDBY_WAIT=30m", cmd)
            self.assertIn("systemd.default_device_timeout_sec=7200s", cmd)
            self.assertIn("systemd.unit-dropin.cloud-init-main.service:", cmd)
            self.assertLess(len(cmd), 2048)  # Linux RISC-V COMMAND_LINE_SIZE
            credentials = {}
            for item in cmd.partition(";")[0].split():
                if item.startswith("systemd.set_credential_binary="):
                    key, data = item.split("=", 1)[1].split(":", 1)
                    credentials[key] = base64.b64decode(data, validate=True).decode()
            self.assertIn("After=boot-efi.mount netplan-configure.service",
                          credentials["systemd.unit-dropin.cloud-init-main.service"])
            self.assertIn("TimeoutStopSec=900s",
                          credentials["systemd.unit-dropin.cloud-init-main.service"])
            self.assertIn("After=fwupd.service",
                          credentials["systemd.unit-dropin.fwupd-refresh.service"])
            for unit in ("fwupd", "fwupd-refresh"):
                self.assertIn("TimeoutStartSec=2h",
                              credentials[f"systemd.unit-dropin.{unit}.service"])
            self.assertIn("org.freedesktop.DBus GetId",
                          credentials["systemd.unit-dropin.dbus-broker.service"])
            self.assertIn("TimeoutSec=900s",
                          credentials["systemd.unit-dropin.plymouth-quit.service"])
            self.assertIn("After=snapd.service",
                          credentials["systemd.unit-dropin.snapd.seeded.service"])
            lines = credentials["systemd.unit-dropin.netplan-configure.service"].splitlines()
            self.assertEqual(lines, [
                "[Unit]",
                "After=systemd-tmpfiles-setup.service",
                "[Service]",
                "ExecStartPost=",
                "ExecStartPost=udevadm control -t 7200 -R",
                "ExecStartPost=udevadm trigger -c add -s net",
            ])
            rule, definition = credentials["tmpfiles.extra"].split("network: ")
            self.assertEqual(rule, "f /etc/netplan/50-cloud-init.yaml 0600 - - - ")
            self.assertEqual(json.loads(definition), board.ebbr_cidata.network_definition())
            self.assertTrue(cmd.endswith("initrd /initrd.img; boot"))

    def test_lts_efi_keeps_the_whole_kernel_command_line(self):
        board = os_image_boot.ubuntu_ebbr
        cmd = board.grub_boot_line("26.04")
        # EFI 7.0 discards a trailing option in its entirety if it won't fit.
        line = "BOOT_IMAGE=" + cmd.removeprefix("linux ").partition(";")[0]
        self.assertLess(len(line.encode()), 1024)
        self.assertIn("rd.multipath=0", line)
        self.assertEqual(line.split("tmpfiles.extra:")[1],
                         board.grub_boot_line().split("tmpfiles.extra:")[1].split(";")[0])
        data = line.split("systemd.unit-dropin.netplan-configure.service:")[1].split()[0]
        unit = base64.b64decode(data, validate=True).decode()
        for setting in ("boot-efi.mount", "Before=cloud-init-main.service",
                        "udevadm control -t 7200 -R", "udevadm trigger -c add -s net"):
            self.assertIn(setting, unit)

    def test_long_grub_command_drains_terminal_echo(self):
        board = os_image_boot.ubuntu_ebbr
        host, guest = socket.socketpair()
        uart = mock.Mock(fd=host.fileno())
        echo = []
        uart.write.side_effect = lambda ch: guest.sendall(ch * 16)
        cmd = board.grub_boot_line()
        with host, guest, mock.patch.object(board.time, "sleep"):
            board.send_line(uart, cmd, lambda: echo.append(host.recv(4096)))
            self.assertGreater(len(echo), 1)
            while board.select.select([host], [], [], 0)[0]:
                echo.append(host.recv(4096))
        self.assertEqual(b"".join(echo)[::16], (cmd + "\r").encode())

    @unittest.skipUnless(
        all(shutil.which(tool) for tool in ("dtc", "fdtget", "fdtput")),
        "device tree tools required",
    )
    def test_runtime_dtb_moves_old_rtc_off_seed_disk(self):
        from os_image_boot import prepare_runtime_dtb
        with tempfile.TemporaryDirectory() as td:
            out = Path(td)
            dts = out / "old.dts"
            dts.write_text("""/dts-v1/;
/ {
    #address-cells = <2>; #size-cells = <2>;
    chosen {};
    memory@80000000 { device_type = "memory"; reg = <0 0x80000000 0 0x80000000>; };
    aliases { rtc0 = &old_rtc; };
    soc {
        #address-cells = <2>; #size-cells = <2>; ranges;
        plic: interrupt-controller { interrupt-controller; #interrupt-cells = <1>; #address-cells = <0>; };
        pcie@41000000 { reg = <0 0x41000000 0 0x1000000>; };
        sdhci@42000000 { reg = <0 0x42000000 0 0x1000>; };
        old_rtc: rtc@10004000 { compatible = "google,goldfish-rtc"; reg = <0 0x10004000 0 0x1000>;
                                interrupt-parent = <&plic>; interrupts = <11>; };
        virtio_mmio@10001000 { compatible = "virtio,mmio"; reg = <0 0x10001000 0 0x1000>;
                               interrupt-parent = <&plic>; interrupts = <1>; dma-coherent; };
    };
};
""")
            base = out / "base.dtb"
            subprocess.run(["dtc", "-I", "dts", "-O", "dtb", "-o", base, dts], check=True)
            runtime = prepare_runtime_dtb(base, out / "runtime.dtb", ram_mb=0, blk1=True)

            def get(node, prop, kind):
                return subprocess.check_output(["fdtget", "-t", kind, runtime, node, prop], text=True).strip()

            self.assertEqual(get("/aliases", "rtc0", "s"), "/soc/rtc@10009000")
            self.assertEqual(get("/soc/rtc@10009000", "reg", "x"), "0 10009000 0 1000")
            self.assertEqual(get("/soc/rtc@10009000", "interrupts", "i"), "6")
            self.assertEqual(get("/soc/virtio_mmio@10001000", "interrupts", "i"), "3")
            self.assertEqual(get("/soc/virtio_mmio@10004000", "reg", "x"), "0 10004000 0 1000")
            self.assertEqual(get("/soc/virtio_mmio@10004000", "interrupts", "i"), "7")
            self.assertEqual(get("/soc/virtio_mmio@10004000", "dma-coherent", "s"), "")
            self.assertEqual(len(get("/chosen", "rng-seed", "bx").split()), 64)
            kept = prepare_runtime_dtb(base, out / "kept.dtb", strip_unused_buses=False)
            reg = subprocess.check_output(
                ["fdtget", "-t", "x", kept, "/memory@80000000", "reg"], text=True,
            )
            self.assertEqual(reg.strip(), "0 80000000 0 40000000")
            for tree, expected in ((base, True), (kept, True), (runtime, False)):
                nodes = subprocess.check_output(["fdtget", "-l", tree, "/soc"], text=True).split()
                for node in ("pcie@41000000", "sdhci@42000000"):
                    self.assertEqual(node in nodes, expected, node)

    def test_firmware_cache_verifies_each_binary_before_reuse(self):
        with tempfile.TemporaryDirectory() as tmp:
            cache = Path(tmp)
            pair = cache / "fw_dynamic.bin", cache / "u-boot.bin"
            records = {}
            for binary in pair:
                binary.write_bytes(binary.name.encode())
                records[binary.name] = (*fw.UPSTREAM[binary.name][:3], fw.sha256_file(binary))
            with (mock.patch.object(fw, "UPSTREAM", records),
                  mock.patch.object(fw.subprocess, "run") as fetch):
                self.assertEqual(fw.ensure_ebbr_upstream(cache), pair)
                fetch.assert_not_called()
                pair[1].write_bytes(b"changed")
                fetch.side_effect = OSError("offline")
                with self.assertRaisesRegex(OSError, "offline"):
                    fw.ensure_ebbr_upstream(cache)
                fetch.assert_called_once()
                self.assertTrue(fetch.call_args.args[0][-1].endswith(records["u-boot.bin"][0]))

    def test_bsd_payload_cache_tracks_counter_policy_and_kernel_contents(self):
        def build(cmd):
            directory = Path(next(arg[2:] for arg in cmd if arg.startswith("O=")))
            out = directory / "platform/generic/firmware"
            out.mkdir(parents=True, exist_ok=True)
            (out / "fw_dynamic.bin").write_bytes(b"firmware")
            (out / "fw_payload.bin").write_bytes(b"payload")

        with (tempfile.TemporaryDirectory() as tmp,
              mock.patch.object(os_image_boot, "run_cmd", side_effect=build) as make,
              mock.patch.object(os_image_boot, "stage_opensbi_scounteren", return_value=Path(tmp))):
            work = Path(tmp)
            kernel = work / "kernel.bin"
            kernel.write_bytes(b"first")
            standard = os_image_boot.build_firmware(work, kernel)
            counters = os_image_boot.build_firmware(work, kernel, scounteren=True)
            self.assertNotEqual(standard, counters)
            self.assertEqual(standard, os_image_boot.build_firmware(work, kernel))
            self.assertEqual(make.call_count, 2)
            kernel.write_bytes(b"second")
            os.utime(kernel, (1, 1))  # A different release can have an older timestamp.
            os_image_boot.build_firmware(work, kernel)
            self.assertEqual(make.call_count, 3)

    @unittest.skipUnless(
        all(shutil.which(tool) for tool in ("dtc", "fdtput", "riscv64-unknown-elf-gcc")),
        "dtc, fdtput or riscv64-unknown-elf-gcc not installed",
    )
    def test_os_image_boot_uses_unified_ebbr_firmware(self):
        from os_image_boot import build_ebbr_bundle, build_firmware, ensure_ebbr_upstream

        fw_dyn, ub_bin = ensure_ebbr_upstream()
        self.assertTrue(fw_dyn.is_file())
        self.assertTrue(ub_bin.is_file())
        with tempfile.TemporaryDirectory() as td:
            work = Path(td)
            dyn2, ub2 = build_firmware(work)
            self.assertEqual(dyn2, fw_dyn)
            self.assertEqual(ub2, ub_bin)
            bundle = build_ebbr_bundle(work, smp=True)
            for key in ("bootrom", "fw_dynamic", "uboot", "dtb", "header"):
                self.assertTrue(bundle[key].is_file(), f"missing {key}")
            self.assertLess(bundle["bootrom"].stat().st_size, 512)
            self.assertEqual(bundle["header"].read_bytes()[:4], b"EBBR")
            runtime = work / "runtime.dtb"
            shutil.copyfile(bundle["dtb"], runtime)
            fw.inject_rng_seed(runtime, seed=bytes(range(64)), size=64)
            custom = build_ebbr_bundle(work, dtb=runtime, smp=True)
            self.assertEqual(custom["dtb"].read_bytes(), runtime.read_bytes())
            self.assertTrue(fw.verify_bundle(custom["dir"])["smp"])
            sizes = [custom[key].stat().st_size for key in ("fw_dynamic", "uboot", "dtb")]
            self.assertEqual(custom["header"].read_bytes(), fw.boot_header(sizes))

    def test_virt_handoff_uses_runtime_tree_and_each_hart(self):
        with tempfile.TemporaryDirectory() as tmp:
            bundle = Path(tmp)
            for name in fw.SLOTS:
                (bundle / name).write_bytes(b"original")
            disk = bundle / "guest,img"
            disk.write_bytes(b"disk")
            seed = bundle / "seed.img"
            base = qemu.virt_command("rv64", "2G", 2)
            base += qemu.user_network(2222, tftp_root=bundle)

            def dump(command, **kwargs):
                machine = command[command.index("-machine") + 1]
                self.assertTrue(machine.startswith("virt,dumpdtb="))
                Path(machine.partition("=")[2]).write_bytes(b"runtime-dtb")

            with (mock.patch.object(fw, "verify_bundle", return_value={"smp": True}),
                  mock.patch.object(qemu.subprocess, "run", side_effect=dump),
                  qemu.virt_handoff(bundle, base, smp=2, disk=disk, snapshot=False,
                                    cidata=seed) as cmd):
                self.assertIn("loader,addr=0x20000000,cpu-num=1", cmd)
                self.assertIn(f"file={bundle}/guest,,img,format=raw,if=none,id=hd0", cmd)
                self.assertIn(f"file={seed},format=raw,if=none,readonly=on,id=hd1", cmd)
                self.assertNotIn("-snapshot", cmd)
                self.assertTrue(any("hostfwd=tcp:127.0.0.1:2222-:22" in part for part in cmd))
                header = Path(cmd[-1].split(",")[1].split("=")[1])
                self.assertEqual(header.read_bytes(), fw.boot_header([8, 8, 11]))
            self.assertFalse(header.exists())
            self.assertEqual((bundle / "ebbr.dtb").read_bytes(), b"original")
            with (mock.patch.object(fw, "verify_bundle", return_value={"smp": False}),
                  self.assertRaisesRegex(ValueError, "EBBR_SMP=1"),
                  qemu.virt_handoff(bundle, base, smp=2)):
                self.fail("a single-hart ROM cannot start two harts")

    def test_check_can_stop_at_login_with_optional_markers(self):
        output = b"FreeBSD 15\r\nlogin: "
        patterns = {"optional": rb"OpenSBI", "login": os_image_boot.LOGIN_PROMPT}
        command = [sys.executable, "-c", f"import sys; sys.stdout.buffer.write({output!r})"]
        with tempfile.TemporaryDirectory() as tmp:
            log = Path(tmp) / "logs" / "boot.log"
            console = io.BytesIO()
            seen, total = qemu.watch_boot(command, 5, patterns, console=console, log_path=log,
                                          stop_at="login")
            self.assertEqual(set(seen), {"login"})
            self.assertEqual(total, len(output))
            self.assertEqual(console.getvalue(), output)
            self.assertEqual(log.read_bytes(), output)

    def test_bridge_disk_modes(self):
        args = ("127.0.0.1", "127.0.0.2", 9885, Path("guest.raw"))
        seed = Path("seed.img")
        cmd = udp_bridge_command(*args, cidata=seed, trace_blk=True)
        self.assertEqual(cmd[cmd.index("--cidata") + 1], str(seed.resolve()))
        self.assertEqual(cmd[cmd.index("--blk-irq") + 1], "3")
        self.assertIn("--trace-blk", cmd)
        self.assertNotIn("--snapshot", cmd)
        raw = ubuntu.raw_bridge_command("board0", args[-1], blk1=Path("data.raw"), snapshot=True)
        self.assertIn("--blk1", raw)
        self.assertIn("--snapshot", raw)
        self.assertNotIn("--cidata", raw)
        with self.assertRaises(ValueError):
            ubuntu.raw_bridge_command("board0", args[-1], blk1=Path("data.raw"), cidata=seed)
        cmd = udp_bridge_command(*args, blk1=Path("data.raw"), snapshot=True)
        self.assertIn("--blk1", cmd)
        self.assertIn("--snapshot", cmd)
        self.assertNotIn("--cidata", cmd)
        with self.assertRaises(ValueError):
            udp_bridge_command(*args, blk1=Path("data.raw"), cidata=seed)

    @unittest.skipUnless(
        all(shutil.which(tool) for tool in ("dtc", "fdtget", "fdtput")),
        "device tree tools required",
    )
    def test_copy_local_dma_nodes(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            board_dts = root / "board.dts"
            board_dts.write_text(
                '/dts-v1/;\n/ {\n'
                '  #address-cells = <2>; #size-cells = <2>;\n'
                '  reserved-memory {\n'
                '    #address-cells = <2>; #size-cells = <2>; ranges;\n'
                '    virtio_blk_backing@90000000 { reg = <0 0x90000000 0 0x1000000>; no-map; };\n'
                '  };\n'
                '  soc {\n'
                '    #address-cells = <2>; #size-cells = <2>;\n'
                '    plic: interrupt-controller@c000000 { #interrupt-cells = <1>; interrupt-controller; };\n'
                '    blitter@1000b000 {\n'
                '      compatible = "raptor,2d-blitter-v1"; reg = <0 0x1000b000 0 0x1000>;\n'
                '      interrupt-parent = <&plic>; interrupts = <15>; dma-coherent;\n'
                '    };\n'
                '    virtio_blk@1000c000 {\n'
                '      compatible = "virtio,mmio"; reg = <0 0x1000c000 0 0x1000>;\n'
                '      interrupt-parent = <&plic>; interrupts = <16>; dma-coherent;\n'
                '    };\n'
                '  };\n'
                '};\n'
            )
            board = root / "board.dtb"
            runtime = root / "runtime.dtb"
            subprocess.run(["dtc", "-I", "dts", "-O", "dtb", "-o", str(board), str(board_dts)],
                           check=True)
            subprocess.run(["dtc", "-I", "dts", "-O", "dtb", "-o", str(runtime), str(fw.KU15P_DTS)],
                           check=True)
            ubuntu.copy_local_dma_nodes(board, runtime)
            self.assertEqual(ubuntu.prop(runtime, "/soc/blitter@1000b000", "compatible"),
                             "raptor,2d-blitter-v1")
            self.assertEqual(ubuntu.prop(runtime, "/soc/blitter@1000b000", "interrupts", "u"), "15")
            self.assertTrue(ubuntu.has_prop(runtime, "/soc/blitter@1000b000", "dma-coherent"))
            self.assertEqual(ubuntu.prop(runtime, "/soc/virtio_blk@1000c000", "compatible"),
                             "virtio,mmio")
            self.assertEqual(ubuntu.prop(runtime, "/soc/virtio_blk@1000c000", "interrupts", "u"),
                             "16")
            self.assertEqual(
                ubuntu.prop(runtime, "/reserved-memory/virtio_blk_backing@90000000", "reg", "x"),
                "0 90000000 0 1000000",
            )
            self.assertTrue(
                ubuntu.has_prop(runtime, "/reserved-memory/virtio_blk_backing@90000000", "no-map")
            )


if __name__ == "__main__":
    unittest.main()
