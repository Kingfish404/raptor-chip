"""Host-only regression checks for EBBR firmware, disks and guest launchers."""
import base64
import io
import json
import os
from pathlib import Path
import shutil
import socket
import subprocess
import sys
import tempfile
import unittest
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parent))
import os_image_boot
from os_image_boot import fw, qemu, udp_bridge_command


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
        shutil.which("dtc") and shutil.which("fdtget"),
        "dtc/fdtget not installed",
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
        cmd = udp_bridge_command(*args, blk1=Path("data.raw"), snapshot=True)
        self.assertIn("--blk1", cmd)
        self.assertIn("--snapshot", cmd)
        self.assertNotIn("--cidata", cmd)
        with self.assertRaises(ValueError):
            udp_bridge_command(*args, blk1=Path("data.raw"), cidata=seed)


if __name__ == "__main__":
    unittest.main()
