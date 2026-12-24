import ast
import importlib.util
import json
import os
from pathlib import Path
import pty
import re
import shutil
import struct
import subprocess
import sys
import tempfile
import threading
import types
import unittest
from unittest.mock import patch
import zlib

FPGA = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(FPGA / "common/scripts"))
import upload

import fpga_build as build
build.configure(FPGA / "mlk-cu08-ku15p")


class NativeToolsTests(unittest.TestCase):
    def test_board_density_and_vector_widths(self):
        features = ("RAPT_VLSU_128", "RAPT_VPU_FP_WIDE", "RAPT_VPU_SEG_TRANSPOSE",
                    "RAPT_VPU_ROW_GATHER", "RAPT_VPU_VIQ_ENTRIES", "RAPT_VPU_CHAINING",
                    "RAPT_MEM_DATA_W")
        for preset in ("default", "default-w4", "default-w4-l2"):
            with self.subTest(preset=preset):
                header = build.REPO / "rtl/configs" / preset / "rapt_config.svh"
                macros = build.parse_rapt_config(header, True)
                wide = preset != "default"
                expected = (1, 1, 1, 1, 4, 1, 128) if wide else (0, 0, 0, 0, 1, 0, 64)
                self.assertEqual(tuple(int(macros[key]) for key in features), expected)
                self.assertTrue(build.high_density(64, preset, "xcku5p-ffvb676-2-i"))
                self.assertEqual(build.high_density(64, preset, "xcku15p-ffva1156-2-e"), wide)
                self.assertFalse(build.high_density(32, preset, "xcku5p-ffvb676-2-i"))

    def test_vector_preset_and_explicit_override_match_hardware(self):
        for xlen in (32, 64):
            for preset in ("small", "default", "default-w8", "large"):
                for selected in ("auto", "0", "1"):
                    with self.subTest(xlen=xlen, preset=preset, selected=selected):
                        args = types.SimpleNamespace(xlen=xlen, preset=preset, vector=selected)
                        build.resolve_vector(args)
                        expected = preset != "small" if selected == "auto" else selected == "1"
                        self.assertEqual(args.vector, int(expected))
                        self.assertEqual(args.rva23u64, expected and xlen == 64)
        args = types.SimpleNamespace(xlen=32, preset="chip32-small", vector="1")
        with self.assertRaisesRegex(ValueError, "requires.*F and D"):
            build.resolve_vector(args)

    def test_smp_preset_sets_default_nharts_and_allows_override(self):
        for preset, expected in (("default", 1), ("default-smp2", 2),
                                 ("small-smp2", 2), ("middle-smp4", 4)):
            command = [sys.executable, str(FPGA / "common/scripts/fpga_build.py"),
                       "info", "--board", str(FPGA / "mlk-cu08-ku15p"),
                       "--preset", preset, "--cm005-bridge", "0"]
            result = subprocess.run(command, text=True, capture_output=True, check=True)
            payload = json.loads(result.stdout)
            self.assertEqual(payload["configuration"].get("nharts", 1), expected)
            self.assertNotIn(f"-smp{expected}-smp{expected}", payload["output"])
        override = [sys.executable, str(FPGA / "common/scripts/fpga_build.py"),
                    "info", "--board", str(FPGA / "mlk-cu08-ku15p"),
                    "--preset", "default-smp2", "--nharts", "4", "--cm005-bridge", "0"]
        result = subprocess.run(override, text=True, capture_output=True, check=True)
        payload = json.loads(result.stdout)
        self.assertEqual(payload["configuration"]["nharts"], 4)

    def test_cu08_exact_mmcm_and_native_clock_domains(self):
        profile = json.loads((FPGA / "mlk-cu08-ku15p/board.json").read_text())
        table = profile["mmcm_mult_div_out"]
        clocks = (25, 50, 60, 75, 80, 85, 90, 95, 96, 100, 105)
        self.assertEqual(set(map(int, table)), set(clocks))
        for mhz in clocks:
            with self.subTest(mhz=mhz):
                mult, div, out = table[str(mhz)]
                self.assertEqual(mult * 8, int(mult * 8))
                self.assertEqual(out * 8, int(out * 8))
                self.assertTrue(2 <= out <= 128)
                self.assertTrue(800 * div <= 100 * mult <= 1600 * div)
                self.assertEqual(profile["reference_hz"] * mult, mhz * 1_000_000 * div * out)
                cmd = [sys.executable, build.__file__, "--board", FPGA / "mlk-cu08-ku15p",
                       "info", "--clock-mhz", str(mhz), "--cm005-bridge", "1",
                       "--cm005-ethernet", "1", "--virtio-net", "1"]
                result = subprocess.run(cmd, text=True, capture_output=True)
                if mhz == 25:
                    self.assertIn("CM005 forwarding requires", result.stderr)
                    self.assertNotEqual(result.returncode, 0)
                else:
                    self.assertEqual(result.returncode, 0, result.stderr)
                    cfg = json.loads(result.stdout)["configuration"]
                    with tempfile.TemporaryDirectory() as tmp:
                        build.device_tree(types.SimpleNamespace(**cfg), Path(tmp), 1 << 32)
                        tree = (Path(tmp) / "board.dts").read_text()
                    self.assertIn(f"clock-frequency = <{mhz * 1_000_000}>", tree)
                    self.assertIn("timebase-frequency = <1000000>", tree)
                    self.assertIn('compatible = "virtio,mmio"', tree)
                    self.assertIn("virtio_mmio@10002000", tree)
                    self.assertIn('compatible = "snps,dw-wdt"', tree)
                    self.assertIn("dma-coherent;", tree)

    def test_sampling_clock_has_an_exact_integer_timer_divider(self):
        for clock, sampling, valid in ((25, True, False), (50, True, True),
                                       (100, True, True), (25, False, True)):
            with self.subTest(clock=clock, sampling=sampling):
                command = [sys.executable, str(FPGA / "common/scripts/fpga_build.py"),
                           "info", "--board", str(FPGA / "mlk-cu08-ku15p"),
                           "--clock-mhz", str(clock), "--cm005-bridge", "0"]
                if sampling:
                    command.append("--sampling")
                result = subprocess.run(command, text=True, capture_output=True, check=False)
                self.assertEqual(result.returncode == 0, valid, result.stderr)
                if valid:
                    self.assertEqual(json.loads(result.stdout)["configuration"]["clock_mhz"], clock)
                else:
                    self.assertIn("integer 10 MHz timer divider", result.stderr)

    def test_sampling_timebase_matches_the_captured_machine(self):
        build.configure(FPGA / "mlk-cu08-ku15p")
        with tempfile.TemporaryDirectory() as temp, patch.object(build, "run"):
            args = types.SimpleNamespace(xlen=64, clock_mhz=50, sampling=True)
            build.device_tree(args, Path(temp), 0x80000000)
            self.assertIn("timebase-frequency = <10000000>",
                          (Path(temp) / "board.dts").read_text())

    def test_cu08_cpu_nic_device_tree_keeps_forwarder_and_packet_geometry(self):
        build.configure(FPGA / "mlk-cu08-ku15p")
        with tempfile.TemporaryDirectory() as temp, patch.object(build, "run"):
            args = types.SimpleNamespace(xlen=64, clock_mhz=50, cm005_bridge=1, cm005_ethernet=1,
                                         sampling=False)
            build.device_tree(args, Path(temp), 0x80000000)
            tree = (Path(temp) / "board.dts").read_text()
            self.assertIn('compatible = "raptor,cm005-forwarder-v1"', tree)
            self.assertIn('compatible = "litex,liteeth"', tree)
            self.assertIn('reg-names = "mac", "mdio", "buffer"', tree)
            self.assertIn('0 0x18004000 0 0x5000', tree)
            self.assertIn('local-mac-address = [02 52 41 50 15 01]', tree)
            self.assertIn('litex,rx-slots = <8>', tree)
            self.assertIn('litex,tx-slots = <2>', tree)
            self.assertIn('interrupts = <2>', tree)

    def test_native_io_dma_devices_advertise_hardware_coherence(self):
        build.configure(FPGA / "mlk-cu08-ku15p")
        devices = ("virtio_mmio@10002000", "virtio_mmio@10001000", "virtio_mmio@10003000",
                   "sdhci@42000000", "pci@41000000")
        for preset in ("default", "default-w4-l2"):
            with self.subTest(preset=preset), tempfile.TemporaryDirectory() as temp:
                args = types.SimpleNamespace(xlen=64, clock_mhz=50, preset=preset,
                                             virtio_net=1, qemu_bridge=1)
                with patch.object(build, "run"):
                    build.device_tree(args, Path(temp), 1 << 32)
                tree = (Path(temp) / "board.dts").read_text()
                for device in devices:
                    node = tree.split(device + " {", 1)[1].split("};", 1)[0]
                    self.assertIn("dma-coherent;", node)

    def test_optional_local_dma_devices(self):
        build.configure(FPGA / "rk-xcku5p-f")
        self.addCleanup(build.configure, FPGA / "mlk-cu08-ku15p")
        devices = (
            ("blitter", "raptor,2d-blitter-v1", "1000b000", 15),
            ("virtio_blk", "virtio,mmio", "1000c000", 16),
        )
        for xlen in (32, 64):
            command = [sys.executable, build.__file__, "info", "--board", build.BOARD,
                       "--xlen", str(xlen)]
            default = json.loads(subprocess.check_output(command))
            invalid = subprocess.run(command + ["--virtio-blk", "1", "--memory", "bram"],
                                     capture_output=True, text=True)
            self.assertNotEqual(invalid.returncode, 0)
            self.assertIn("--memory ddr", invalid.stderr)
            for blitter, blk in ((0, 0), (1, 0), (0, 1), (1, 1)):
                with self.subTest(xlen=xlen, blitter=blitter, blk=blk):
                    options = ["--blitter", str(blitter), "--virtio-blk", str(blk)]
                    info = json.loads(subprocess.check_output(command + options))
                    if not (blitter or blk):
                        self.assertEqual(default, info)
                    cfg = info["configuration"]
                    self.assertEqual(cfg.get("blitter", 0), blitter)
                    self.assertEqual(cfg.get("virtio_blk", 0), blk)
                    self.assertFalse(cfg.get("ethernet"))
                    args = types.SimpleNamespace(**cfg)
                    tree = build.render_board_dts(args, 1 << 30, build.PROFILE,
                                                  build.region_map(), build.coherent_dma(args))
                    self.assertNotIn("virtio_mmio@10002000", tree)
                    self.assertEqual("virtio_blk_backing@90000000" in tree, bool(blk))
                    if blk:
                        self.assertEqual(cfg["memory"], "ddr")
                        self.assertIn("reg = <0 0x90000000 0 0x1000000>;", tree)
                        with self.assertRaisesRegex(ValueError, "0x90000000"):
                            build.render_board_dts(args, 1 << 28, build.PROFILE,
                                                   build.region_map(), build.coherent_dma(args))
                    for name, compatible, addr, irq in devices:
                        key = f"{name}@{addr} {{"
                        self.assertEqual(tree.count(key), cfg.get(name, 0))
                        if cfg.get(name):
                            node = tree.split(key)[1].split("};")[0]
                            self.assertIn(f'compatible = "{compatible}";', node)
                            self.assertIn(f"reg = <0 0x{addr} 0 0x1000>;", node)
                            self.assertIn("interrupt-parent = <&plic>;", node)
                            self.assertIn(f"interrupts = <{irq}>;", node)
                            self.assertIn("dma-coherent;", node)
                    result = subprocess.run(["dtc", "-I", "dts", "-O", "dtb"], input=tree.encode(),
                                            capture_output=True, check=True)
                    self.assertEqual(result.stderr, b"")
                    self.assertEqual(result.stdout[:4], bytes.fromhex("d00dfeed"))

    def test_vector_configuration_and_device_tree_agree(self):
        build.configure(FPGA / "mlk-cu08-ku15p")
        for xlen in (32, 64):
            for enabled in (0, 1):
                with self.subTest(xlen=xlen, vector=enabled), tempfile.TemporaryDirectory() as temp:
                    args = types.SimpleNamespace(xlen=xlen, clock_mhz=50, vector=enabled)
                    with patch.object(build, "run"):
                        build.device_tree(args, Path(temp), 131072)
                    tree = (Path(temp) / "board.dts").read_text()
                    isa = f'riscv,isa = "rv{xlen}imafdc'
                    profile = xlen == 64 and enabled
                    letters = 'bvh' if profile else 'v' if enabled else ''
                    self.assertIn(isa + letters + '_', tree)
                    extensions = tree.split('riscv,isa-extensions = ', 1)[1].split(';', 1)[0]
                    self.assertEqual('"v"' in extensions, bool(enabled))
                    self.assertEqual('"ssnpm"' in extensions, bool(profile))
                    self.assertEqual('"h"' in extensions, bool(profile))
                    self.assertEqual('"svnapot"' in extensions, bool(profile))
                    self.assertEqual('riscv,cboz-block-size = <64>' in tree, bool(profile))

    def test_source_identity_tracks_generated_rtl_and_phy_helper_but_not_chisel_cache(self):
        with tempfile.TemporaryDirectory() as temp:
            repo = Path(temp)
            rtl = repo / "rtl/generated/decoder.sv"
            cache = repo / "tools/decodegen/target/out/value/cache.json"
            helper = repo / "fpga/litex/scripts/vivado_retry_timing.tcl"
            overlay = repo / "fpga/common/sampling/core.patch"
            rtl.parent.mkdir(parents=True)
            cache.parent.mkdir(parents=True)
            helper.parent.mkdir(parents=True)
            rtl.write_text("module decoder; endmodule\n")
            cache.write_text('{"cache": 1}')
            helper.write_text("# PHY repair\n")
            with patch.object(build, "REPO", repo), \
                    patch.object(build, "COMMON", repo / "fpga/common"), \
                    patch.object(build, "BOARD", repo / "fpga/board"):
                before = build.input_hashes()
                self.assertEqual(set(before), {
                    "rtl/generated/decoder.sv", "fpga/litex/scripts/vivado_retry_timing.tcl"})
                cache.write_text('{"cache": 2}')
                self.assertEqual(build.input_hashes(), before)
                rtl.write_text("module decoder(input wire enable); endmodule\n")
                generated_changed = build.input_hashes()
                self.assertNotEqual(generated_changed, before)
                helper.write_text("# Changed PHY repair\n")
                self.assertNotEqual(build.input_hashes(), generated_changed)
                previous = build.input_hashes()
                overlay.parent.mkdir(parents=True)
                overlay.write_text("FPGA-only source overlay\n")
                self.assertNotEqual(build.input_hashes(), previous)

    def test_rk_ddr_pins_cover_top_level_ports(self):
        board = FPGA / "rk-xcku5p-f"
        top = (board / "rtl/rapt_rk_top.sv").read_text()
        expected = set()
        for high, low, name in re.findall(
                r"(?:output|inout)\s+wire\s+(?:\[(\d+):(\d+)\]\s+)?(ddram_\w+)", top):
            if high:
                expected.update(f"{name}[{i}]" for i in range(int(low), int(high) + 1))
            else:
                expected.add(name)
        assignments = re.findall(
            r"set_property PACKAGE_PIN (\w+) \[get_ports \{([^}]+)\}\]",
            (board / "constraints/ddr4.xdc").read_text())
        actual = {port: pin for pin, port in assignments}
        self.assertEqual(len(expected), 71)
        self.assertEqual(set(actual), expected)
        self.assertEqual(len(assignments), len(actual))
        self.assertEqual(len(set(actual.values())), len(actual))

    def test_board_selection_and_device_tree(self):
        try:
            for board, device in (("mlk-cu08-ku15p", "xcku15p"), ("rk-xcku5p-f", "xcku5p")):
                build.configure(FPGA / board)
                self.assertEqual(build.PROFILE["device"], device)
                for xlen in (32, 64):
                    with tempfile.TemporaryDirectory() as temp, patch.object(build, "run"):
                        args = types.SimpleNamespace(xlen=xlen, clock_mhz=50, sampling=False)
                        build.device_tree(args, Path(temp), 131072)
                        tree = (Path(temp) / "board.dts").read_text()
                        self.assertIn(build.PROFILE["compatible"], tree)
                        self.assertIn(build.PROFILE["model"], tree)
        finally:
            build.configure(FPGA / "mlk-cu08-ku15p")

    def test_real_uart_chunk_transport(self):
        master, slave = pty.openpty()
        serial = upload.Serial(os.ttyname(slave))
        data = bytes(range(256)) * 35
        received = bytearray()
        errors = []

        def exact(count):
            result = bytearray()
            while len(result) < count:
                result.extend(os.read(master, count - len(result)))
            return bytes(result)

        def rom():
            try:
                while len(received) < len(data):
                    magic, command, address, length, crc = struct.unpack("<4sBIII", exact(17))
                    self.assertEqual((magic, command, address), (b"RAPT", 1, 0x80000000 + len(received)))
                    self.assertLessEqual(length, 4096)
                    chunk = exact(length)
                    self.assertEqual(zlib.crc32(chunk), crc)
                    received.extend(chunk)
                    os.write(master, b"K")
            except BaseException as exc:
                errors.append(exc)

        thread = threading.Thread(target=rom, daemon=True)
        thread.start()
        try:
            upload.load(serial, 0x80000000, data)
            thread.join(5)
            self.assertFalse(thread.is_alive())
            self.assertFalse(errors, errors)
            self.assertEqual(received, data)
        finally:
            serial.close()
            os.close(slave)
            os.close(master)

    def test_rejection_stops_upload(self):
        class Rejected:
            def __init__(self):
                self.reply = iter((b"E", b"\x03"))
                self.writes = []

            def read(self, **kwargs):
                return next(self.reply)

            def write(self, data):
                self.writes.append(data)

        serial = Rejected()
        with self.assertRaisesRegex(RuntimeError, "error 3"):
            upload.load(serial, 0x80000000, b"x" * 9000)
        self.assertEqual(len(serial.writes), 1)

    def test_memory_map_and_xlen(self):
        regions = build.region_map()
        with tempfile.TemporaryDirectory() as temp:
            out = Path(temp)
            (out / "sources").mkdir()
            for xlen, memory, expected in ((32, "bram", 131072), (32, "ddr", 0x40000000),
                                           (64, "ddr", 0x100000000)):
                args = types.SimpleNamespace(xlen=xlen, memory=memory, ram_bytes=131072, clock_mhz=50)
                values, size = build.write_map(args, out)
                self.assertEqual(size, expected)
                self.assertEqual(values["RomBase"], regions["mrom"]["base"])
                self.assertEqual(values["UartBase"], regions["ns16550"]["base"])
                with patch.object(build, "run"):
                    build.device_tree(args, out, size)
                tree = (out / "board.dts").read_text()
                self.assertIn("timebase-frequency = <1000000>", tree)
                self.assertIn("interrupts = <1>", tree)
                self.assertIn(f"0x{expected >> 32:x} 0x{expected & 0xffffffff:x}>", tree)
                self.assertIn(f'riscv,isa-base = "rv{xlen}i"', tree)
                self.assertNotIn("rng-seed", tree)
                # Linux OF fixes the 16550A type: both capacity and TX batch
                # need explicit limits even though IIR reports a non-FIFO UART.
                self.assertIn("fifo-size = <1>", tree)
                self.assertIn("tx-threshold = <0>", tree)
                self.assertIn("no-loopback-test;", tree)
                self.assertNotIn("skip-test;", tree)
                self.assertIn('compatible = "sifive,test1", "sifive,test0", "syscon";', tree)
                self.assertIn('compatible = "syscon-reboot";', tree)
                self.assertIn("value = <0x7777>;", tree)
                hdr = (out / "fpga_map.h").read_text()
                if expected >= 0x40000000:
                    self.assertIn("warm_reboot@bfc00000", tree)
                    self.assertIn("#define WARM_REBOOT_ADDR 0xbfc00000u", hdr)
                else:
                    self.assertNotIn("warm_reboot@bfc00000", tree)
                    self.assertIn("#define WARM_REBOOT_ADDR 0x0u", hdr)

    def test_warm_reboot_bundle_packing(self):
        seg0 = b"\x13\x00\x00\x00" * 16 + b"\xab"
        seg1 = b"\xd0\x0d\xfe\xed" + b"\x00" * 60
        bundle = upload.pack_warm_bundle(
            [(0x80000000, seg0), (0x82000000, seg1)], entry=0x80000000, dtb=0x82000000
        )
        magic, version, entry, dtb, nsegs, total_size = upload.WARM_PREFIX.unpack_from(bundle, 0)
        header_crc, reserved = struct.unpack_from("<II", bundle, 24)
        self.assertEqual((magic, version, entry, dtb, nsegs, reserved),
                         (upload.WARM_MAGIC, 1, 0x80000000, 0x82000000, 2, 0))
        self.assertEqual(total_size, len(bundle))
        expected_hcrc = zlib.crc32(bundle[:24] + bundle[32:32 + nsegs * 16]) & 0xFFFFFFFF
        self.assertEqual(header_crc, expected_hcrc)
        for idx, (exp_dst, exp_data) in enumerate(((0x80000000, seg0), (0x82000000, seg1))):
            dst, off, length, crc = upload.WARM_SEG.unpack_from(bundle, 32 + idx * 16)
            self.assertEqual((dst, length, crc),
                             (exp_dst, len(exp_data), zlib.crc32(exp_data) & 0xFFFFFFFF))
            self.assertEqual(bundle[off:off + length], exp_data)
        with self.assertRaisesRegex(ValueError, "overlaps warm-reboot"):
            upload.pack_warm_bundle([(0xBFC00000, b"1234")], entry=0x80000000)
        with self.assertRaisesRegex(ValueError, "exceeds"):
            upload.pack_warm_bundle([(0x80000000, b"x" * 1024)], entry=0x80000000, max_bytes=256)

    def test_cu08_pin_parity_without_litex(self):
        path = FPGA / "litex/mlk_cu08_ku15p_platform.py"
        tree = ast.parse(path.read_text())
        node = next(n.value for n in tree.body if isinstance(n, ast.Assign) and
                    any(isinstance(t, ast.Name) and t.id == "_io" for t in n.targets))
        constructors = {name: (lambda *args, name=name: (name, *args))
                        for name in ("Pins", "IOStandard", "Subsignal", "Misc")}
        io = eval(compile(ast.Expression(node), str(path), "eval"), {"__builtins__": {}, **constructors})
        constraints = "\n".join(p.read_text() for p in (FPGA / "mlk-cu08-ku15p/constraints").glob("*.xdc"))
        import re
        actual = dict((port, pin) for pin, port in re.findall(
            r"set_property PACKAGE_PIN (\w+) \[get_ports \{([^}]+)\}\]", constraints))
        expected = {}
        for name, num, *items in io:
            if name not in ("clk100", "clk100_ddr", "cpu_resetn", "serial", "user_led", "ddram"):
                continue
            for item in items:
                if item[0] == "Pins":
                    expected[name + (f"[{num}]" if name == "user_led" else "")] = item[1]
                elif item[0] == "Subsignal":
                    signal = item[1]
                    pins = " ".join(s for entry in item[2:] if entry[0] == "Pins" for s in entry[1:]).split()
                    for i, pin in enumerate(pins):
                        if name == "ddram" and signal in ("a", "we_n", "cas_n", "ras_n"):
                            start = {"a": 0, "we_n": 14, "cas_n": 15, "ras_n": 16}[signal]
                            port = f"ddram_adr[{start + i}]"
                        else:
                            port = f"{name}_{signal}" + (f"[{i}]" if len(pins) > 1 else "")
                        expected[port] = pin
        self.assertEqual(actual, expected)
        self.assertEqual(len(set(actual.values())), len(actual))

    def test_load_rejects_stale_and_tampered_results(self):
        with tempfile.TemporaryDirectory() as temp:
            out = Path(temp)
            (out / "rapt_cu08.bit").write_bytes(b"test bitstream")
            result = {"identity": "current", "timing_pass": True,
                      "artifacts": {"rapt_cu08.bit": build.sha(out / "rapt_cu08.bit")}}
            (out / "result.json").write_text(json.dumps(result))
            with patch.object(build, "identity", return_value={"sha256": "other"}):
                with self.assertRaisesRegex(RuntimeError, "differ"):
                    build.validate_load(None, out)
            with patch.object(build, "identity", return_value={"sha256": "current"}):
                build.validate_load(None, out)
                (out / "rapt_cu08.bit").write_bytes(b"changed")
                with self.assertRaisesRegex(RuntimeError, "changed"):
                    build.validate_load(None, out)

    def test_software_refresh_requires_identical_hardware(self):
        for change in ("dtb", "rtl", "rom", "constraints", "script", "configuration", "bitstream"):
            with self.subTest(change=change), tempfile.TemporaryDirectory() as temp:
                out = Path(temp)
                files = ("sources/board_sources.sv", "sources/rapt_pack.sv", "sources/board.xdc",
                         "boot.hex", "config.tcl", "board.dtb", "rapt_cu08.bit", "timing.pass",
                         "timing_summary.rpt", "utilization.rpt")
                for name in files:
                    (out / name).parent.mkdir(parents=True, exist_ok=True)
                    (out / name).write_text("original " + name)
                before = {"sha256": "old", "configuration": {"memory": "bram", "clock_mhz": 50},
                          "inputs": {"fpga/common/scripts/fpga_build.tcl": "original script"},
                          "artifacts": {n: build.sha(out / n) for n in files[:6]}}
                (out / "manifest.json").write_text(json.dumps(before))
                old_bit = build.sha(out / "rapt_cu08.bit")
                result = {"identity": "old", "timing_pass": True, "artifacts": {
                    n: build.sha(out / n) for n in (*files[6:], "manifest.json")}}
                (out / "result.json").write_text(json.dumps(result))

                def prepare(args, destination):
                    after = json.loads(json.dumps(before))
                    after["sha256"] = "new"
                    (out / "board.dtb").write_text("corrected UART properties")
                    changed = {"rtl": "sources/rapt_pack.sv", "rom": "boot.hex",
                               "constraints": "sources/board.xdc", "bitstream": "rapt_cu08.bit"}
                    if change in changed:
                        (out / changed[change]).write_text("modified")
                    if change == "script":
                        after["inputs"]["fpga/common/scripts/fpga_build.tcl"] = "changed script"
                    if change == "configuration":
                        after["configuration"]["clock_mhz"] = 100
                    after["artifacts"] = {n: build.sha(out / n) for n in files[:6]}
                    (out / "manifest.json").write_text(json.dumps(after))
                    return after

                with patch.object(build, "prepare", side_effect=prepare):
                    if change == "dtb":
                        build.refresh_software(None, out)
                        with patch.object(build, "identity", return_value={"sha256": "new"}):
                            build.validate_load(None, out)
                        self.assertEqual(build.sha(out / "rapt_cu08.bit"), old_bit)
                        self.assertEqual(json.loads((out / "implemented_manifest.json").read_text()), before)
                        res_json = json.loads((out / "result.json").read_text())
                        self.assertEqual(res_json["implementation_identity"], "old")
                    else:
                        with self.assertRaisesRegex(RuntimeError, "Hardware inputs changed|artifact changed"):
                            build.refresh_software(None, out)
                        self.assertFalse((out / "result.json").exists())

    def test_refresh_excludes_ddr_files_only_in_bram_mode(self):
        artifacts = dict.fromkeys(("sources/board_sources.sv", "sources/rapt_pack.sv", "boot.hex",
                                  "config.tcl", "sources/rapt_cu08_ddr.sv"), "original")
        manifest = {"configuration": {"memory": "bram"}, "artifacts": artifacts,
                    "inputs": {"fpga/common/scripts/fpga_build.tcl": "script"}}
        original = build.hardware_inputs(manifest)
        artifacts["sources/rapt_cu08_ddr.sv"] = "changed DDR"
        self.assertEqual(build.hardware_inputs(manifest), original)
        manifest["configuration"]["memory"] = "ddr"
        original = build.hardware_inputs(manifest)
        artifacts["sources/rapt_cu08_ddr.sv"] = "changed again"
        self.assertNotEqual(build.hardware_inputs(manifest), original)



@unittest.skipUnless(shutil.which("tclsh"), "tclsh is required")
class NativePlacementTests(unittest.TestCase):
    def place(self, slack, dense=0, part="xcku15p-ffva1156-2-e"):
        # Stop at the first route. Exercise the actual build script up to
        # that point, including the setup margins on either side of placement.
        config = r'''
set out [pwd]
set jobs 1
set top top
set part $::env(PART)
set with_ethernet 0
set with_cm005_bridge 0
set with_ddr 0
set with_sampling 0
set high_density $::env(DENSE)
set sys_setup_margin_ns 0.5
foreach cmd {set_param set_msg_config create_project current_project current_fileset
             read_verilog read_xdc update_compile_order get_runs launch_runs wait_on_run open_run
             write_checkpoint report_utilization report_timing_summary get_nets opt_design} {
    proc $cmd {args} {}
}
proc set_property {key value args} {
    if {$key eq "STEPS.SYNTH_DESIGN.ARGS.DIRECTIVE"} {puts "SYNTH $value"}
}
proc get_property {key obj} {
    if {$key eq "PROGRESS"} {return 100%}
    if {$key eq "SLACK" && $obj eq "worst"} {return $::env(WNS)}
    error "Unexpected property $key"
}
proc get_clocks {args} {return sys}
proc get_timing_paths {args} {
    if {$args ne "-quiet -delay_type max -max_paths 1"} {error "Expected worst setup path"}
    if {$::env(WNS) ne "missing"} {return worst}
}
proc set_clock_uncertainty {args} {puts "STEP margin [lindex $args end]"}
proc place_design {args} {puts "STEP place $args"}
proc phys_opt_design {args} {puts "STEP phys $args"}
proc route_design {args} {puts "STEP route $args"; exit 0}
'''
        with tempfile.TemporaryDirectory() as temp:
            path = Path(temp) / "config.tcl"
            path.write_text(config)
            return subprocess.run(
                ["tclsh", FPGA / "common/scripts/fpga_build.tcl", path, "build"],
                cwd=temp, env={**os.environ, "WNS": slack, "DENSE": str(dense), "PART": part},
                capture_output=True, text=True)

    def test_ku5p_area_directive(self):
        for part in ("xcku5p-ffvb676-2-i", "xcku15p-ffva1156-2-e"):
            for dense in (0, 1):
                with self.subTest(part=part, dense=dense):
                    result = self.place("-0.32", dense, part)
                    self.assertEqual(result.returncode, 0, result.stderr)
                    self.assertEqual("SYNTH AreaOptimized_high" in result.stdout,
                                     bool(dense and part.startswith("xcku5p-")))
                    self.assertIn("STEP place -directive Explore", result.stdout)
                    if dense:
                        self.assertIn("STEP phys -directive Explore", result.stdout)
                        self.assertNotIn("AggressiveExplore", result.stdout)

    def test_post_place_effort(self):
        for dense in (0, 1):
            for slack, directive in (("0.20", None), ("0.19", "Explore"), ("-0.15", "Explore"),
                                     ("-0.16", "Explore" if dense else "AggressiveExplore")):
                with self.subTest(slack=slack, dense=dense):
                    result = self.place(slack, dense)
                    self.assertEqual(result.returncode, 0, result.stderr)
                    expected = ["STEP margin 0.5", "STEP place -directive Explore"]
                    if directive:
                        expected.append(f"STEP phys -directive {directive}")
                    expected += ["STEP margin 0.2", "STEP route -directive Explore"]
                    self.assertEqual(re.findall(r"^STEP .*$", result.stdout, re.M), expected)

    def test_missing_or_invalid_setup_slack_stops_before_route(self):
        for slack in ("missing", "", "N/A", "Inf", "NaN"):
            with self.subTest(slack=slack):
                result = self.place(slack)
                self.assertNotEqual(result.returncode, 0)
                self.assertNotIn("STEP route", result.stdout)


@unittest.skipUnless(shutil.which("tclsh"), "tclsh is required")
class NativeLoadTests(unittest.TestCase):
    def invoke(self, targets="host/ku15p host/0ABC01A", devices="xcku5p", explicit=True):
        harness = r'''
proc open_hw_manager {} {}
proc connect_hw_server {args} {}
proc disconnect_hw_server {} {}
proc close_hw_manager {} {}
proc get_hw_targets {pattern} {return [lsearch -all -inline -glob $::env(TARGETS) $pattern]}
proc open_hw_target {target} {puts "OPENED=$target"}
proc close_hw_target {} {}
proc get_hw_devices {args} {return $::env(DEVICES)}
proc refresh_hw_device {args} {}
proc get_property {property device} {return $device}
proc current_hw_device {device} {}
proc set_property {args} {}
proc program_hw_devices {device} {puts "PROGRAMMED=$device"}
set argv [list $::env(BIT) xcku5p]
if {$::env(EXPLICIT)} {lappend argv */0ABC01A}
set argc [llength $argv]
source $::env(SCRIPT)
'''
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            (root / "image.bit").write_bytes(b"test")
            (root / "test.tcl").write_text(harness)
            return subprocess.run(["tclsh", root / "test.tcl"], text=True, capture_output=True,
                env={**os.environ, "TARGETS": targets, "DEVICES": devices, "BIT": str(root / "image.bit"),
                     "EXPLICIT": str(int(explicit)), "SCRIPT": str(
                         FPGA / "common/scripts/vivado_load.tcl")})

    def test_only_requested_target_is_opened(self):
        result = self.invoke()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("PROGRAMMED=xcku5p", result.stdout)
        self.assertIn("OPENED=host/0ABC01A", result.stdout)
        self.assertNotIn("OPENED=host/ku15p", result.stdout)

    def test_missing_and_ambiguous_target_are_rejected_before_open(self):
        for targets in ("host/ku15p", "first/0ABC01A second/0ABC01A"):
            with self.subTest(targets=targets):
                result = self.invoke(targets=targets)
                self.assertNotEqual(result.returncode, 0)
                self.assertNotIn("OPENED=", result.stdout)
                self.assertNotIn("PROGRAMMED=", result.stdout)

    def test_wrong_or_duplicate_part_never_programs(self):
        for devices in ("xcku15p", "", "xcku5p xcku5p"):
            with self.subTest(devices=devices):
                result = self.invoke(devices=devices)
                self.assertNotEqual(result.returncode, 0)
                self.assertNotIn("PROGRAMMED=", result.stdout)

    def test_default_scan_still_requires_unique_part(self):
        self.assertEqual(self.invoke(targets="host/0ABC01A", explicit=False).returncode, 0)
        result = self.invoke(explicit=False)
        self.assertNotEqual(result.returncode, 0)
        self.assertNotIn("PROGRAMMED=", result.stdout)


if __name__ == "__main__":
    unittest.main()
