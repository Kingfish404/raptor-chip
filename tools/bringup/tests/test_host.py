"""Consolidated unit tests for tools/bringup/tests/test_host.py."""


import ast
import importlib.util
from pathlib import Path
import re
import tempfile
import unittest
import binascii
import json
import os
import struct
import threading
from tools.bringup.client import (BinaryTransport, Board, BringupError, bootrom, decode,
                                  packet, write_result)
import signal
import subprocess
import sys
import time
from tools.bringup.client import BringupError
from tools.bringup.native_flash import SECTOR
from tools.bringup.provision import BootFlash, BootSession
from tools.bringup.tests.test_native_flash import Bus


# --- test_build.py ---
ROOT = Path(__file__).resolve().parents[3]
SPEC = importlib.util.spec_from_file_location("bringup_build", ROOT / "fpga/bringup/build.py")
BUILD = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(BUILD)


class BuildTests(unittest.TestCase):
    def test_shared_source_selection_preserves_native_scope(self):
        native = BUILD.rtl_sources(ROOT)
        chip = BUILD.rtl_sources(ROOT, pin_limited=True)
        self.assertEqual(chip[:len(native)], native)
        self.assertEqual(native[0], ROOT / "rtl/rapt_pkg.sv")
        self.assertEqual(len(chip), len(set(chip)))
        extra = chip[len(native):]
        self.assertTrue(extra)
        self.assertTrue(all(p.parent == ROOT / "synth/configs/pin-limited/rtl" for p in extra))
        self.assertIn(ROOT / "synth/configs/pin-limited/rtl/rapt_chip_pads.sv", extra)
        self.assertEqual([p.name for p in chip if p.parent.name == "generated"],
                         ["rapt_idu_decoder.sv", "rapt_idu_decoder_c.sv"])
        self.assertEqual(BUILD.sources()[:len(chip)], chip)

    def test_missing_test_dependency_is_an_error(self):
        with tempfile.TemporaryDirectory(prefix="bringup-dependency-") as directory:
            with self.assertRaisesRegex(ValueError, "Missing AM cpu-tests"):
                BUILD.cpu_tests(Path(directory))

    def test_io25_source_selection_includes_shared_chip_and_uart(self):
        chip = BUILD.rtl_sources(ROOT, pin_limited=True)
        expanded = BUILD.rtl_sources(ROOT, io25=True)
        self.assertEqual(expanded[:len(chip)], chip)
        self.assertEqual(len(expanded), len(set(expanded)))
        self.assertIn(ROOT / "synth/configs/io25/rtl/rapt_chip_pads25.sv", expanded)
        self.assertIn(ROOT / "fpga/common/rtl/rapt_native_uart.sv", expanded)

    def test_cpu_test_sources_are_present(self):
        tests, sources = BUILD.cpu_tests(ROOT)
        self.assertTrue((tests / "include/trap.h").is_file())
        self.assertGreater(len(sources), 1)
        self.assertTrue(all(p.suffix == ".c" for p in sources))

    def test_connector_agrees_with_existing_board_mapping(self):
        # Read public mapping literals without loading Migen/LiteEth dependencies.
        tree = ast.parse((ROOT / "fpga/litex/cm005.py").read_text())
        values = next(n.value for n in tree.body if isinstance(n, ast.Assign)
                      and any(isinstance(t, ast.Name) and t.id == "PINOUTS" for t in n.targets))
        pinouts = {}
        for key, value in zip(values.keys, values.values):
            self.assertIsInstance(value, ast.Call)
            self.assertEqual(value.func.attr, "split")
            self.assertFalse(value.args or value.keywords)
            pinouts[ast.literal_eval(key)] = ast.literal_eval(value.func.value).split()
        a = pinouts[("mlk_cu08_ku15p", "c", "a")]
        b = pinouts[("mlk_cu08_ku15p", "c", "b")]
        expected = dict(zip(
            ["pad_xspi_sclk", "pad_clk", "pad_xspi_cs_n",
             *[f"pad_xspi_dq[{i}]" for i in range(4)], "pad_reset_n",
             *[f"pad_xspi_dq[{i}]" for i in range(4, 8)],
             "pad_irq", "pad_jtag_tck", "pad_jtag_tms"], a))
        expected.update(external_clock=b[0], pad_jtag_tdi=b[8],
                        pad_jtag_tdo=b[9], pad_diag=b[10])
        xdc = (ROOT / "fpga/bringup/cu08/pins.xdc").read_text()
        actual = dict((name.strip("{}"), pin) for pin, name in re.findall(
            r"set_property PACKAGE_PIN (\w+) \[get_ports ([^\n]+)\]", xdc))
        for name, pin in expected.items():
            self.assertEqual(actual[name], pin, name)


# --- test_client.py ---
class EchoBoard:
    def __init__(self):
        self.calls = []
        self.memory = {0: 0x52504231, 4: 0, 0x3C: 524288}

    def exchange(self, raw):
        _, op, seq, _, addr, data, aux, _ = decode(raw)
        self.calls.append((op, addr, data, aux))
        if op == 2:
            self.memory[addr] = data
        result = self.memory.get(addr, 0) if op == 1 else 0
        return packet(0x5A, op, seq, addr, result, aux)


class HostTests(unittest.TestCase):
    def test_crc_known_vector(self):
        self.assertEqual(binascii.crc_hqx(b"123456789", 0xFFFF), 0x29B1)
        raw = packet(0xA5, 2, 17, 0x80000000, 0x12345678, 9)
        self.assertEqual(decode(raw)[1:3], (2, 17))
        self.assertEqual(raw[8:12], b"\x78\x56\x34\x12")

    def test_corruption_and_short_packet(self):
        raw = bytearray(packet(0x5A, 1, 0))
        for bit in range(128):
            corrupt = bytearray(raw)
            corrupt[bit // 8] ^= 1 << (bit % 8)
            with self.assertRaises(BringupError):
                decode(corrupt)
        with self.assertRaises(BringupError):
            decode(b"short")

    def test_reply_sequence_and_error(self):
        class Wrong:
            def exchange(self, raw):
                return packet(0x5A, 1, 7)
        with self.assertRaisesRegex(BringupError, "identity"):
            Board(Wrong()).read(0)
        class Error:
            def exchange(self, raw):
                _, op, seq, _, addr, _, aux, _ = decode(raw)
                return packet(0x5A, op, seq, addr, aux=aux, status=3)
        with self.assertRaisesRegex(BringupError, "status 3"):
            Board(Error()).write(8, 9)

    def test_load_holds_reset_and_verifies_partial_word(self):
        transport = EchoBoard()
        transport.memory[4] = 7
        board = Board(transport)
        board.load(0x80000000, b"abcde")
        self.assertEqual(transport.calls[:2], [(1, 4, 0, 0), (2, 4, 5, 0)])
        self.assertEqual(transport.memory[0x80000004], ord("e"))
        self.assertEqual(transport.memory[4], 5)

    def test_reset_clears_irq_request_and_release(self):
        transport = EchoBoard()
        transport.memory[4] = 0x1F
        Board(transport).reset()
        self.assertEqual(transport.memory[4], 0x15)
        self.assertEqual(transport.calls, [(1, 4, 0, 0), (2, 4, 0x15, 0)])

    def test_clock_clears_irq_before_external_reset_release(self):
        transport = EchoBoard()
        transport.memory[4] = 0x1F
        Board(transport).clock(2)
        self.assertEqual(transport.calls[:3],
                         [(1, 4, 0, 0), (2, 4, 0x14, 0), (2, 8, 2, 0)])
        self.assertTrue(all(not data & 8 for op, addr, data, _ in transport.calls
                            if op == 2 and addr == 4))

    def test_irq_is_an_ordinary_input(self):
        transport = EchoBoard()
        board = Board(transport)
        board.irq(1)
        self.assertEqual(transport.memory[4] & 8, 8)
        board.irq(0)
        self.assertEqual(transport.memory[4] & 8, 0)
        with self.assertRaises(ValueError):
            board.irq(2)

    def test_load_detects_corrupt_memory(self):
        class Broken(EchoBoard):
            def exchange(self, raw):
                result = super().exchange(raw)
                if decode(raw)[1] == 2 and decode(raw)[4] >= 0x80000000:
                    self.memory[decode(raw)[4]] ^= 1
                return result
        with self.assertRaisesRegex(BringupError, "verify"):
            Board(Broken()).load(0x80000000, b"abcd")

    def test_clock_changes_only_with_clock_off_and_reset_held(self):
        transport = EchoBoard()
        transport.memory[4] = 0x17
        Board(transport).clock(2)
        self.assertEqual(transport.calls[0:3],
                         [(1, 4, 0, 0), (2, 4, 0x14, 0), (2, 8, 2, 0)])
        self.assertIn((2, 4, 1, 0), transport.calls)

    def test_missing_clock_keeps_reset_held(self):
        class StoppedClock(Board):
            def clock_frequency(self):
                return 0
        transport = EchoBoard()
        with self.assertRaisesRegex(BringupError, "Clock 0"):
            StoppedClock(transport).power_on(external=True)
        self.assertEqual(transport.memory[4] & 2, 0)

    def test_bounds(self):
        board = Board(EchoBoard())
        for half in (0, 7):
            with self.assertRaises(ValueError):
                board.clock(half)
        with self.assertRaises(ValueError):
            board.load(1, b"a")
        with self.assertRaises(ValueError):
            board.wait(-1)
        with self.assertRaises(ValueError):
            board.jtag([1], [])
        with self.assertRaises(ValueError):
            bootrom(1)

    def test_bootrom_sets_frozen_local_link_register(self):
        words = struct.unpack("<6I", bootrom(9))
        base = words[0] & 0xFFFFF000
        immediate = words[1] >> 20
        immediate -= 4096 if immediate & 2048 else 0
        self.assertEqual(base + immediate, 0x00100800)
        self.assertEqual(words[2] >> 20, 9)
        self.assertEqual(words[4] & 0xFFFFF000, 0x80000000)

    def test_dmi_establishes_idle_after_external_reset(self):
        class TapBoard(Board):
            def __init__(self):
                self.events = []
            def tap_reset(self):
                self.events.append("reset")
            def scan(self, value, width, instruction=False):
                self.events.append(("scan", width, instruction))
                return 0
            def jtag(self, tms, tdi):
                self.events.append("idle")
                return [0]
        board = TapBoard()
        self.assertEqual(board.dmi(0x10, 1), 0)
        self.assertEqual(board.events[0:2], ["reset", ("scan", 5, True)])
        self.assertEqual(board.events[-1], ("scan", 41, False))

    def test_sequence_wrap(self):
        board = Board(EchoBoard())
        for _ in range(257):
            board.read(0)
        self.assertEqual(board.sequence, 1)

    def test_shmoo_records_each_axis_and_recovers(self):
        class SweepBoard(Board):
            def reset(self):
                pass
            def run(self, image, half, clock, timeout, sample, delay, tap):
                if half == 2:
                    raise BringupError("expected margin failure")
                return {"pass": True}
        results = SweepBoard(EchoBoard()).shmoo(b"", [2, 3], [0, 1], [2, 5], taps=[0, 64])
        self.assertEqual(len(results), 16)
        self.assertEqual(sum(row["pass"] for row in results), 8)
        self.assertEqual({row["input_taps"] for row in results}, {0, 64})

    def test_finisher_drains_console_tail_after_a_full_poll(self):
        class StreamingBoard(Board):
            def __init__(self):
                self.chunks = [bytearray(b"A" * 4096), bytearray(b"tail\n")]
            def reset(self):
                pass
            def load(self, address, data, verify=True):
                pass
            def write(self, address, data):
                pass
            def wait(self, cycles):
                pass
            def power_on(self, half_ticks=5, external=False):
                return {"clock_hz": 10_000_000, "diag_core_hz": 10_000_000}
            def console(self, limit=4096):
                return self.chunks.pop(0) if self.chunks else bytearray()
            def read(self, address):
                return 0x5555 if address == 0x40 else 0
            def stats(self):
                return dict.fromkeys(("frames", "bytes", "status_polls", "timeouts",
                                      "error_responses", "console_overflow"), 0)
        result = StreamingBoard().run(b"program")
        self.assertTrue(result["pass"])
        self.assertEqual(result["console"], "A" * 4096 + "tail\n")

    def test_fragmented_transport_and_eof(self):
        request_r, request_w = os.pipe()
        reply_r, reply_w = os.pipe()
        expected = packet(0x5A, 1, 0)
        def server():
            os.read(request_r, 16)
            for byte in expected:
                os.write(reply_w, bytes([byte]))
            os.close(reply_w)
        worker = threading.Thread(target=server)
        worker.start()
        try:
            transport = BinaryTransport(reply_r, request_w, 1)
            self.assertEqual(transport.exchange(packet(0xA5, 1, 0)), expected)
            with self.assertRaisesRegex(BringupError, "closed"):
                transport.exchange(packet(0xA5, 1, 1))
        finally:
            worker.join()
            for fd in (request_r, request_w, reply_r):
                os.close(fd)

    def test_result_serial_conditions_and_failure(self):
        with tempfile.TemporaryDirectory(prefix="bringup-test-") as directory:
            path = Path(directory) / "chip.json"
            record = write_result(path, "example-001", {"temperature_c": 25},
                                  [{"pass": True}, {"pass": False}])
            self.assertFalse(record["pass"])
            self.assertEqual(json.loads(path.read_text())["conditions"], {"temperature_c": 25})
            self.assertFalse(path.with_name(path.name + ".tmp").exists())
            with self.assertRaises(ValueError):
                write_result(path, "", {}, [])


# --- test_process_guard.py ---
GUARD = Path(__file__).resolve().parents[1] / "process_guard.py"


def wait_for(predicate, seconds=6):
    deadline = time.monotonic() + seconds
    while time.monotonic() < deadline:
        if predicate():
            return True
        time.sleep(0.02)
    return False


def alive(pid):
    try:
        os.kill(pid, 0)
        return True
    except ProcessLookupError:
        return False


class GuardTests(unittest.TestCase):
    def exercise(self, mode, nested=False):
        with tempfile.TemporaryDirectory() as directory:
            pidfile = Path(directory) / "child.pid"
            child = ("import os,signal,time; from pathlib import Path; "
                     "signal.signal(signal.SIGTERM,signal.SIG_IGN); "
                     f"Path({str(pidfile)!r}).write_text(str(os.getpid())); time.sleep(60)")
            command = [sys.executable, str(GUARD), "--grace", "0.3", "--",
                       sys.executable, "-c", child]
            if nested:
                command = [sys.executable, str(GUARD), "--grace", "1", "--", *command]
            process = subprocess.Popen(command, stdin=subprocess.PIPE, stdout=subprocess.DEVNULL,
                                       stderr=subprocess.DEVNULL)
            child_pid = None
            try:
                self.assertTrue(wait_for(pidfile.exists))
                child_pid = int(pidfile.read_text())
                if mode == "eof":
                    process.stdin.close()
                else:
                    process.send_signal(signal.SIGTERM)
                process.wait(timeout=5)
                self.assertTrue(wait_for(lambda: not alive(child_pid)))
            finally:
                if process.stdin and not process.stdin.closed:
                    process.stdin.close()
                if process.poll() is None:
                    process.terminate()
                    process.wait(timeout=5)
                if child_pid and alive(child_pid):
                    os.kill(child_pid, signal.SIGKILL)

    def test_eof_kills_and_reaps_child_ignoring_term(self):
        self.exercise("eof")

    def test_signal_kills_and_reaps_child(self):
        self.exercise("signal")

    def test_nested_guard_reaches_privileged_wrapper_position(self):
        self.exercise("eof", nested=True)

    def test_interrupted_transport_shutdown_or_wait_still_reaps_child(self):
        from unittest.mock import patch
        from tools.bringup.native_links import OpenOcdTarget

        for phase in ("shutdown", "wait"):
            with self.subTest(phase=phase), tempfile.TemporaryDirectory() as directory:
                pidfile = Path(directory) / "child.pid"
                child = ("import os,time; from pathlib import Path; "
                         f"Path({str(pidfile)!r}).write_text(str(os.getpid())); time.sleep(60)")
                process = subprocess.Popen(
                    [sys.executable, str(GUARD), "--grace", "0.3", "--",
                     sys.executable, "-c", child], stdin=subprocess.PIPE,
                    stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)

                class Socket:
                    def settimeout(self, timeout):
                        pass

                    def sendall(self, data):
                        if phase == "shutdown":
                            raise KeyboardInterrupt("deadline during shutdown")

                    def close(self):
                        pass

                target = OpenOcdTarget.__new__(OpenOcdTarget)
                target.socket, target.process = Socket(), process
                target.metrics_path = Path(directory) / "transport.json"
                target.metrics = {}
                target.log = (Path(directory) / "log").open("w")
                target.dmi_log = None
                child_pid = None
                real_wait = process.wait
                waits = []

                def wait(*args, **kwargs):
                    waits.append(True)
                    if phase == "wait" and len(waits) == 1:
                        raise KeyboardInterrupt("deadline during wait")
                    return real_wait(*args, **kwargs)

                try:
                    self.assertTrue(wait_for(pidfile.exists))
                    child_pid = int(pidfile.read_text())
                    with patch.object(process, "wait", side_effect=wait):
                        with self.assertRaises(KeyboardInterrupt):
                            target.close()
                    self.assertIsNotNone(process.poll())
                    self.assertTrue(wait_for(lambda: not alive(child_pid)))
                    self.assertTrue(target.log.closed)
                finally:
                    if not process.stdin.closed:
                        process.stdin.close()
                    if process.poll() is None:
                        process.terminate()
                        real_wait(timeout=5)
                    if child_pid and alive(child_pid):
                        os.kill(child_pid, signal.SIGKILL)
                    target.log.close()

    def test_driver_sigkill_closes_lifeline(self):
        with tempfile.TemporaryDirectory() as directory:
            child_pidfile = Path(directory) / "child.pid"
            guard_pidfile = Path(directory) / "guard.pid"
            child = ("import os,time; from pathlib import Path; "
                     f"Path({str(child_pidfile)!r}).write_text(str(os.getpid())); time.sleep(60)")
            command = [sys.executable, str(GUARD), "--grace", "0.3", "--",
                       sys.executable, "-c", child]
            owner = ("import subprocess,time; from pathlib import Path; "
                     f"p=subprocess.Popen({command!r},stdin=subprocess.PIPE); "
                     f"Path({str(guard_pidfile)!r}).write_text(str(p.pid)); time.sleep(60)")
            process = subprocess.Popen([sys.executable, "-c", owner], stdout=subprocess.DEVNULL,
                                       stderr=subprocess.DEVNULL)
            child_pid = guard_pid = None
            try:
                self.assertTrue(wait_for(child_pidfile.exists))
                child_pid = int(child_pidfile.read_text())
                guard_pid = int(guard_pidfile.read_text())
                process.kill()
                process.wait(timeout=5)
                self.assertTrue(wait_for(lambda: not alive(child_pid)))
            finally:
                if process.poll() is None:
                    process.kill()
                    process.wait()
                for pid in (child_pid, guard_pid):
                    if pid and alive(pid):
                        os.kill(pid, signal.SIGKILL)


# --- test_provision.py ---
class ProvisionTests(unittest.TestCase):
    def setup_flash(self):
        bus = Bus()
        bus.registers.update({0x30: 0, 0x34: 0, 0x38: 0x800000})
        flash = BootFlash(bus, "mt35xu256aba")
        flash.identify()
        return bus, flash

    def test_native_arty_guard_cannot_authorize_a_sector_zero_write(self):
        bus = Bus()
        flash = BootFlash(bus, "mt35xu256aba")
        with self.assertRaises(BringupError):
            flash.identify()
        with self.assertRaises(BringupError):
            flash.erase(0)
        self.assertFalse(bus.writes)

    def test_provision_capability_is_limited_to_first_sector(self):
        bus, flash = self.setup_flash()
        for offset, length in ((SECTOR, 4), (SECTOR-4, 8), (0x10000, 4), (0, 0)):
            with self.assertRaises(ValueError):
                flash.mutation_range(offset, length)
        self.assertFalse(bus.writes)

    def test_install_and_restore_nonblank_original_with_persistent_ownership(self):
        bus, flash = self.setup_flash()
        for i, byte in enumerate(b"ORIG"):
            bus.memory[i] = byte
        with tempfile.TemporaryDirectory() as temp:
            path = Path(temp)
            session = BootSession(flash, path, {"chip": "unit"})
            session.install(b"new")
            self.assertEqual(flash.read(0, 4), b"new\xff")
            resumed = BootSession(flash, path, {"chip": "unit"})
            resumed.restore()
            self.assertEqual(flash.read(0, SECTOR), b"ORIG" + b"\xff" * (SECTOR-4))
            self.assertIsNone(resumed.state["inflight"])
            self.assertEqual(resumed.state["current"], resumed.state["original"])

    def test_changed_backup_or_owner_or_live_neighbor_blocks_writes(self):
        for corrupt in ("owner", "backup", "neighbor"):
            bus, flash = self.setup_flash()
            with tempfile.TemporaryDirectory() as temp:
                path = Path(temp)
                session = BootSession(flash, path, {"chip": "one"})
                if corrupt == "owner":
                    with self.assertRaises(BringupError):
                        BootSession(flash, path, {"chip": "two"})
                elif corrupt == "backup":
                    session.original_path(0).write_bytes(b"changed")
                    with self.assertRaises(BringupError):
                        session.install(b"test")
                else:
                    bus.memory[SECTOR] = 0
                    with self.assertRaises(BringupError):
                        session.install(b"test")
                self.assertFalse(bus.mutations)

    def test_accepted_erase_with_lost_reply_refuses_reconnect_and_restore(self):
        bus, flash = self.setup_flash()
        with tempfile.TemporaryDirectory() as temp:
            session = BootSession(flash, temp, {})
            bus.fail_after_accept = True
            with self.assertRaises(BringupError):
                session.install(b"test")
            with self.assertRaises(BringupError):
                BootSession(flash, temp, {})
            with self.assertRaises(BringupError):
                session.restore()
            self.assertEqual(len(bus.mutations), 1)


if __name__ == "__main__":
    unittest.main()
