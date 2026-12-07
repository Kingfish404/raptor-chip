"""Consolidated unit tests for tools/bringup/tests/test_native_flash.py."""


import json
from pathlib import Path
import struct
import tempfile
import unittest
from tools.bringup.client import BringupError
from tools.bringup.native_flash import (
    CONTROL, END, ERASE, EXPECTED_ID, FIRST, NativeFlash, PartitionSession,
    PROGRAM, SECTOR, Sba32, XIP, mutation_range,
)
import shutil
import subprocess
from tools.bringup.native_flash import Sba32
from tools.bringup.native_links import OpenOcdTarget, TransportError
from tools.bringup.native_flash import NativeFlash
from unittest.mock import patch
from tools.bringup.io25 import check_gpio
from tools.bringup.native_flash import CONTROL, FIRST, NativeFlash, PartitionSession, SECTOR
from tools.bringup.silicon import Report, bench_evidence, main, scratch, switch_backend


# --- test_native_flash.py ---
class Bus:
    def __init__(self):
        self.registers = {0: 8, 0x10: 9, 0x14: EXPECTED_ID, 0x24: 0x10007,
                          0x28: END - FIRST, 0x2c: SECTOR,
                          0x30: FIRST, 0x34: FIRST, 0x38: END}
        self.memory = {}
        self.writes = []
        self.mutations = []
        self.halted = True
        self.fail_after_accept = False
        self.corrupt_neighbour = False
        self.startup_reads = 0

    def require_halted(self):
        if not self.halted:
            raise BringupError("core is running")

    def read32(self, address):
        if CONTROL <= address < CONTROL + 0x3c:
            offset = address - CONTROL
            if offset == 0x10 and self.startup_reads:
                self.startup_reads -= 1
                return 6
            return self.registers.get(offset, 0)
        if XIP <= address < XIP + END - FIRST:
            physical = self.registers[0x30] + address - XIP
            return int.from_bytes(bytes(self.memory.get(physical + i, 255) for i in range(4)),
                                  "little")
        raise AssertionError(f"unexpected native bus address {address:08x}")

    def write32(self, address, value):
        self.writes.append((address, value))
        offset = address - CONTROL
        if offset == 0x20:
            physical = self.registers[0x30] + self.registers[0x18]
            if value == PROGRAM:
                word = struct.pack("<I", self.registers[0x1c])
                for i, byte in enumerate(word):
                    self.memory[physical + i] = self.memory.get(physical + i, 255) & byte
            elif value == ERASE:
                for i in range(SECTOR):
                    self.memory.pop(physical + i, None)
            else:
                raise AssertionError("unexpected mutation command")
            self.mutations.append((value, physical))
            if self.corrupt_neighbour:
                self.memory[(physical // SECTOR + 1) * SECTOR] = 0
            if self.fail_after_accept:
                raise BringupError("accepted operation lost its owner")
        else:
            self.registers[offset] = value


class HostSafetyTests(unittest.TestCase):
    def setUp(self):
        self.bus = Bus()
        self.flash = NativeFlash(self.bus)

    def test_guard_readback_blocks_old_or_wrong_bitstream(self):
        self.bus.registers[0x34] = 0
        with self.assertRaises(BringupError):
            self.flash.identify()
        with self.assertRaises(BringupError):
            self.flash.erase(FIRST + SECTOR)
        self.assertFalse(self.bus.writes)

    def test_recovery_checks_live_guards_without_mutating(self):
        self.bus.registers[0x34] = 0
        with self.assertRaises(BringupError):
            self.flash.recover()
        self.assertFalse(self.bus.writes)

    def test_recovery_requires_halted_core(self):
        self.bus.halted = False
        with self.assertRaises(BringupError):
            self.flash.recover()
        self.assertFalse(self.bus.writes)

    def test_initialization_waits_for_real_ready(self):
        self.bus.startup_reads = 4
        result = self.flash.identify()
        self.assertEqual(result["half_period"], 8)
        self.assertEqual(self.bus.startup_reads, 0)
        self.assertFalse(self.bus.writes)

    def test_initialization_error_does_not_recover(self):
        self.bus.registers[0x10] = 0x104
        with self.assertRaises(BringupError):
            self.flash.identify()
        self.assertFalse(self.bus.writes)

    def test_legacy_device_and_unsafe_divider_are_rejected(self):
        for offset, value in ((0x14, 0xef6017), (0, 2)):
            with self.subTest(offset=offset):
                bus = Bus()
                bus.registers[offset] = value
                with self.assertRaises(BringupError):
                    NativeFlash(bus).identify()
                self.assertFalse(bus.writes)

    def test_every_protected_or_wrapped_request_stops_before_io(self):
        self.flash.identify()
        cases = ((0, 4), (FIRST - 4, 4), (END, 4), (END - 4, 8),
                 (FIRST, 0), (FIRST + 2, 4), (-1, 4), (True, 4), (FIRST, 0x100000000))
        for offset, length in cases:
            with self.subTest(offset=offset, length=length):
                with self.assertRaises(ValueError):
                    self.flash.program(offset, bytes(length) if 0 <= length < 32 else b"")
                with self.assertRaises(ValueError):
                    mutation_range(offset, length)
        self.assertFalse(self.bus.writes)

    def test_native_api_does_not_fake_lower_partition_reads(self):
        with self.assertRaises(ValueError):
            self.flash.read(0, SECTOR)

    def test_physical_offsets_are_translated_once(self):
        self.flash.identify()
        offset = FIRST + 0x10204
        self.flash.program(offset, b"test")
        self.assertEqual(self.bus.mutations, [(PROGRAM, offset)])
        self.assertIn((CONTROL + 0x18, 0x10204), self.bus.writes)
        self.assertEqual(self.flash.read(offset + 1, 2), b"es")

    def test_running_core_cannot_mutate(self):
        self.flash.identify()
        self.bus.halted = False
        with self.assertRaises(BringupError):
            self.flash.erase(FIRST + SECTOR)
        self.assertFalse(self.bus.writes)

    def test_whole_image_preflight_prevents_partial_nor_program(self):
        self.flash.identify()
        offset = FIRST + SECTOR
        self.bus.memory[offset + 4] = 0
        with self.assertRaises(ValueError):
            self.flash.program(offset, b"test" + bytes([255]) * 4)
        self.assertFalse(self.bus.writes)

    def test_entire_erase_sector_is_verified(self):
        self.flash.identify()
        offset = FIRST + SECTOR
        self.bus.memory[offset + SECTOR - 1] = 0
        self.flash.erase(offset)
        self.assertEqual(self.bus.mutations, [(ERASE, offset)])
        self.assertEqual(self.flash.read(offset, SECTOR), b"\xff" * SECTOR)

    def session(self, directory, identity="test-board"):
        self.flash.identify()
        return PartitionSession(self.flash, directory, [FIRST + 0x10000], identity)

    def test_first_use_nonblank_sector_is_never_adopted(self):
        with tempfile.TemporaryDirectory() as directory:
            self.bus.memory[FIRST + 0x10000] = 0
            with self.assertRaises(BringupError):
                self.session(directory)
            self.assertFalse(self.bus.mutations)
            state = json.loads((Path(directory) / "manifest.json").read_text())
            self.assertTrue(state["refused"])
            self.assertTrue((Path(directory) / "original-00810000.bin").is_file())

    def test_device_ownership_and_modified_backup_stop_new_session(self):
        with tempfile.TemporaryDirectory() as directory:
            self.session(directory)
            with self.assertRaises(BringupError):
                self.session(directory, "different-board")
            (Path(directory) / "original-00800000.bin").write_bytes(b"changed")
            with self.assertRaises(BringupError):
                self.session(directory)
            self.assertFalse(self.bus.mutations)

    def test_interrupted_acceptance_stays_uncertain_across_reconnect(self):
        with tempfile.TemporaryDirectory() as directory:
            session = self.session(directory)
            self.bus.fail_after_accept = True
            with self.assertRaises(BringupError):
                session.program(FIRST + 0x10000, b"test")
            with self.assertRaises(BringupError):
                self.session(directory)
            self.assertEqual(len(self.bus.mutations), 1)
            state = json.loads((Path(directory) / "manifest.json").read_text())
            self.assertIsNotNone(state["inflight"])

    def test_neighbour_corruption_keeps_uncertainty(self):
        with tempfile.TemporaryDirectory() as directory:
            session = self.session(directory)
            self.bus.corrupt_neighbour = True
            with self.assertRaises(BringupError):
                session.program(FIRST + 0x10000, b"test")
            self.assertIsNotNone(session.state["inflight"])

    def test_owned_cleanup_compares_boot_and_both_neighbours(self):
        with tempfile.TemporaryDirectory() as directory:
            session = self.session(directory)
            session.program(FIRST + 0x10000, b"test")
            session.erase(FIRST + 0x10000)
            session.compare()
            self.assertEqual(self.flash.read(FIRST + 0x10000, SECTOR), b"\xff" * SECTOR)
            self.assertIsNone(self.session(directory).state["inflight"])


class Dmi:
    def __init__(self, statuses):
        self.statuses = iter(statuses)
        self.calls = []

    def dmi(self, address, value=None):
        self.calls.append((address, value))
        return next(self.statuses) if address == 0x38 and value is None else 0


class SbaSafetyTests(unittest.TestCase):
    def test_alignment_and_values_are_validated_before_dmi(self):
        target = Dmi([])
        bus = Sba32(target)
        for address, value in ((1, 0), (0, -1), (0, 0x100000000), (True, 0)):
            with self.assertRaises(ValueError):
                bus.write32(address, value)
        self.assertFalse(target.calls)

    def test_busy_or_missing_capability_is_not_silently_cleared(self):
        for status in (0, 0x20200004):
            with self.subTest(status=status):
                target = Dmi([status])
                with self.assertRaises(BringupError):
                    Sba32(target).require()
                self.assertNotIn((0x38, 0x407000), target.calls)

    def test_error_never_replays_write(self):
        target = Dmi([0, 0x2000])
        with self.assertRaises(BringupError):
            Sba32(target).write32(0x1000, 7)
        self.assertEqual(target.calls.count((0x3c, 7)), 1)
        self.assertNotIn((0x38, 0x407000), target.calls)

    def test_busy_timeout_preserves_the_outstanding_request(self):
        target = Dmi([0x200000])
        with self.assertRaises(BringupError):
            Sba32(target, timeout=0).wait()
        self.assertEqual(target.calls, [(0x38, None)])


class AutoDmi:
    def __init__(self):
        self.configuration = 0
        self.address = 0
        self.data = 0
        self.reads = []
        self.calls = []

    def trigger(self):
        self.reads.append(self.address)
        self.data = self.address ^ 0x12345678
        if self.configuration & 0x10000:
            self.address += 4

    def dmi(self, address, value=None):
        self.calls.append((address, value))
        if address == 0x38:
            if value is not None:
                self.configuration = value
            return 0x20000004 | self.configuration
        if address == 0x39 and value is not None:
            self.address = value
            if self.configuration & 0x100000:
                self.trigger()
        if address == 0x3c and value is None:
            result = self.data
            if self.configuration & 0x8000:
                self.trigger()
            return result
        return 0


class BlockSbaTests(unittest.TestCase):
    def test_block_reads_do_not_issue_a_trailing_access(self):
        target = AutoDmi()
        words = Sba32(target).read_words(0x307ffff4, 3)
        self.assertEqual(target.reads, [0x307ffff4, 0x307ffff8, 0x307ffffc])
        self.assertEqual(words, [a ^ 0x12345678 for a in target.reads])
        self.assertFalse(target.configuration & 0x8000)

    def test_single_word_at_last_address_has_no_speculative_read(self):
        target = AutoDmi()
        self.assertEqual(Sba32(target).read_words(0xfffffffc, 1), [0xfffffffc ^ 0x12345678])
        self.assertEqual(target.reads, [0xfffffffc])

    def test_bad_block_bounds_fail_before_any_dmi(self):
        for address, count in ((0, 0), (0xfffffffc, 2), (0, True), (2, 1)):
            target = AutoDmi()
            with self.assertRaises(ValueError):
                Sba32(target).read_words(address, count)
            self.assertFalse(target.calls)


# --- test_sba_batch.py ---
class BatchTarget:
    batch_sba = True

    def __init__(self):
        self.calls = []

    def sba_read_words(self, address, count, timeout):
        self.calls.append(("read", address, count))
        return list(range(count))

    def sba_write_words(self, address, words, timeout):
        self.calls.append(("write", address, words))


class BatchTests(unittest.TestCase):
    def test_bus_dispatch_and_full_preflight(self):
        target = BatchTarget()
        bus = Sba32(target)
        self.assertEqual(bus.read_words(0xfffffffc, 1), [0])
        bus.write_words(0x1000, [0, 0xffffffff])
        before = list(target.calls)
        for address, words in ((0xfffffffc, [0, 0]), (0, [1, -1]), (2, [0]),
                               (0, [True]), (0, [])):
            with self.assertRaises(ValueError):
                bus.write_words(address, words)
        self.assertEqual(target.calls, before)

    def transport(self, reply):
        target = OpenOcdTarget.__new__(OpenOcdTarget)
        target.metrics = dict(read_blocks=0, read_words=0, write_blocks=0, write_words=0)
        target.calls = []

        def rpc(command):
            target.calls.append(command)
            return reply(command)

        target.rpc = rpc
        return target

    def test_sector_crosses_rpc_boundary_four_times_without_extra_read(self):
        target = self.transport(lambda c: "{" + " ".join(["ffffffff"] * int(c.split()[2])) + "}")
        self.assertEqual(target.sba_read_words(0x307ff000, 1024, 2), [0xffffffff] * 1024)
        self.assertEqual(len(target.calls), 4)
        self.assertEqual([int(c.split()[1]) for c in target.calls],
                         [0x307ff000, 0x307ff400, 0x307ff800, 0x307ffc00])
        self.assertEqual(target.metrics["read_words"], 1024)

    def test_write_batches_validate_entire_input_before_first_rpc(self):
        target = self.transport(lambda c: "256" if c.count(" ") > 256 else "1")
        with self.assertRaises(ValueError):
            target.sba_write_words(0, [0] * 256 + [-1], 2)
        self.assertFalse(target.calls)
        target.sba_write_words(0x1000, [0] * 257, 2)
        self.assertEqual(len(target.calls), 2)
        self.assertEqual(target.metrics["write_words"], 257)

    def test_malformed_read_or_lost_write_ack_is_never_replayed(self):
        for write in (False, True):
            target = self.transport(lambda c: "bad")
            with self.assertRaises(BringupError):
                if write:
                    target.sba_write_words(0, [1], 2)
                else:
                    target.sba_read_words(0, 1, 2)
            self.assertEqual(len(target.calls), 1)

    def test_disconnect_is_distinct_from_target_error_and_not_retried(self):
        class Socket:
            def sendall(self, data):
                pass

            def recv(self, length):
                return b""

        target = OpenOcdTarget.__new__(OpenOcdTarget)
        target.metrics = {"rpc_calls": 0}
        target.socket = Socket()
        with self.assertRaises(TransportError):
            target.rpc("rapt_batch_read 0 1 1000")
        self.assertEqual(target.metrics["rpc_calls"], 1)


# Runs the actual OpenOCD Jim interpreter with a mock DMI procedure. The script
# shuts down during configuration, before init: no adapter or USB is ever opened.
MOCK = r'''
set cfg 0
set addr 0
set data 0
set reads {}
set writes {}
set calls {}
set fault 0
set fault_after_write 0
proc trigger {} {
    global addr cfg data reads
    lappend reads $addr
    set data [expr {$addr ^ 0x12345678}]
    if {$cfg & 0x10000} {incr addr 4}
}
proc rapt_dmi {reg value op} {
    global cfg addr data reads writes calls fault fault_after_write
    lappend calls [list $reg $value $op]
    if {$reg == 0x38} {
        if {$op == 2} {set cfg $value}
        return [expr {0x20000004 | $cfg | $fault}]
    }
    if {$reg == 0x39 && $op == 2} {
        set addr $value
        if {$cfg & 0x100000} {trigger}
    }
    if {$reg == 0x3c} {
        if {$op == 1} {
            set result $data
            if {$cfg & 0x8000} {trigger}
            return $result
        }
        lappend writes [list $addr $value]
        if {$fault_after_write} {set fault 0x2000}
        if {$cfg & 0x10000} {incr addr 4}
    }
    return 0
}
proc assert {condition} {
    if {![uplevel 1 [list expr $condition]]} {error "assertion failed: $condition"}
}
'''


@unittest.skipUnless(shutil.which("openocd"), "OpenOCD Jim interpreter unavailable")
class TclBatchTests(unittest.TestCase):
    def run_script(self, body):
        source = Path(__file__).resolve().parents[1] / "sba_batch.tcl"
        with tempfile.TemporaryDirectory() as directory:
            script = Path(directory) / "check.tcl"
            script.write_text(MOCK + f"\nsource {{{source}}}\n" + body + "\nshutdown\n")
            result = subprocess.run([shutil.which("openocd"), "-f", str(script)],
                                    capture_output=True, text=True, timeout=10)
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def test_boundary_autoincrement_and_no_trailing_access(self):
        self.run_script('''
set words [rapt_batch_read 0xfffffff4 3 1000]
assert {[llength $words] == 3}
assert {[llength $reads] == 3}
foreach actual $reads expected {4294967284 4294967288 4294967292} {
    assert {$actual == $expected}
}
assert {($cfg & 0x8000) == 0}
rapt_batch_write 0x1000 {1 2 4294967295} 1000
assert {[llength $writes] == 3}
foreach pair $writes address {4096 4100 4104} value {1 2 4294967295} {
    assert {[lindex $pair 0] == $address && [lindex $pair 1] == $value}
}
''')

    def test_all_data_and_bounds_checked_before_io(self):
        self.run_script('''
foreach command {
    {rapt_batch_read 0xfffffffc 2 1000}
    {rapt_batch_read 0 257 1000}
    {rapt_batch_write 0 {0 -1} 1000}
    {rapt_batch_write 2 {0} 1000}
    {rapt_batch_write 0 {0 1.5} 1000}
    {rapt_batch_read 0 1.5 1000}
} {
    assert {[catch {eval $command}] == 1}
    assert {[llength $calls] == 0}
}
''')

    def test_busy_and_target_error_never_clear_or_replay(self):
        self.run_script('''
foreach fault {0x200000 0x2000} {
    set calls {}
    assert {[catch {rapt_batch_write 0 {7} 2}] == 1}
    foreach call $calls {assert {[lindex $call 2] == 1}}
    assert {[llength $writes] == 0}
}
''')


    def test_error_after_accepted_write_stops_before_next_word(self):
        self.run_script('''
set fault_after_write 1
assert {[catch {rapt_batch_write 0x1000 {7 8} 1000}] == 1}
assert {[llength $writes] == 1}
assert {[lindex [lindex $writes 0] 1] == 7}
foreach call $calls {
    if {[lindex $call 0] == 0x38 && [lindex $call 2] == 2} {
        assert {([lindex $call 1] & 0x407000) == 0}
    }
}
''')




class FastBus(Bus):
    def write_words(self, address, words):
        for index, word in enumerate(words):
            self.write32(address + 4 * index, word)


class FastFlashSafetyTests(HostSafetyTests):
    """Run the existing adversarial Flash cases through batched command staging."""

    def setUp(self):
        self.bus = FastBus()
        self.flash = NativeFlash(self.bus)


# --- test_silicon.py ---
class ProfileTests(unittest.TestCase):
    def silicon(self, part="mt35xu256aba"):
        bus = Bus()
        bus.registers.update({0x30: 0, 0x34: 0, 0x38: 0x800000})
        if part == "w25q64jw-iq":
            bus.registers.update({0x14: 0xef6017, 0x10: 1})
        flash = NativeFlash(bus, "silicon", part)
        flash.identify()
        return bus, flash

    def test_two_real_descriptors_have_distinct_protocol_status(self):
        for part, expected in (("mt35xu256aba", 0x2c5b19), ("w25q64jw-iq", 0xef6017)):
            bus, flash = self.silicon(part)
            self.assertEqual(flash.identity, expected)
            self.assertEqual(flash.read(0, 4), b"\xff" * 4)
            self.assertFalse(bus.writes)

    def test_crossed_profiles_stop_before_any_mutation(self):
        with self.assertRaises(BringupError):
            NativeFlash(Bus(), "silicon").identify()
        bus, _ = self.silicon()
        with self.assertRaises(BringupError):
            NativeFlash(bus).identify()
        self.assertFalse(bus.writes)

    def test_larger_part_does_not_expand_frozen_aperture_or_boot_write_policy(self):
        bus, flash = self.silicon()
        for offset in (0, 0xfffc, 0x800000, 0x810000, 0x1000000):
            with self.subTest(offset=offset), self.assertRaises(ValueError):
                flash.program(offset, b"test")
        self.assertFalse(bus.writes)
        flash.program(0x10000, b"test")
        self.assertIn((CONTROL + 0x18, 0x10000), bus.writes)
        self.assertEqual(flash.read(0x10000, 4), b"test")

    def test_wrong_part_identity_cannot_be_adopted(self):
        bus, _ = self.silicon()
        with self.assertRaises(BringupError):
            NativeFlash(bus, "silicon", "w25q64jw-iq").identify()
        self.assertFalse(bus.writes)

    def test_native_partition_still_rejects_every_lower_write(self):
        bus = Bus()
        flash = NativeFlash(bus)
        flash.identify()
        for address in (0, 0x10000, FIRST - 4):
            with self.assertRaises(ValueError):
                flash.program(address, b"test")
        self.assertFalse(bus.writes)

    def test_silicon_session_backs_up_boot_and_both_neighbours(self):
        bus, flash = self.silicon()
        bus.memory[0] = 0x13
        with tempfile.TemporaryDirectory() as directory:
            result = scratch(flash, Path(directory), 0x10000, b"test", {"chip": "unit"})
            self.assertTrue(result["original_blank_restored"])
            state = json.loads((Path(directory) / "manifest.json").read_text())
            expected = {"00000000", "0000f000", "00010000", "00011000"}
            self.assertEqual(set(state["original"]), expected)
            self.assertIsNone(state["inflight"])
            self.assertEqual(bus.memory[0], 0x13)

    def test_uncertain_command_is_not_retried_or_restored(self):
        bus, flash = self.silicon()
        bus.fail_after_accept = True
        with tempfile.TemporaryDirectory() as directory:
            with self.assertRaises(BringupError):
                scratch(flash, Path(directory), 0x10000, b"test", {})
            self.assertEqual(len(bus.mutations), 1)
            with self.assertRaises(BringupError):
                PartitionSession(flash, directory, [0x10000], {})
            self.assertEqual(len(bus.mutations), 1)

    def test_nonblank_silicon_scratch_stops_before_erase(self):
        bus, flash = self.silicon()
        bus.memory[0x10000] = 0
        with tempfile.TemporaryDirectory() as directory, self.assertRaises(BringupError):
            scratch(flash, Path(directory), 0x10000, b"test", {})
        self.assertFalse(bus.mutations)


class Target:
    def __init__(self):
        self.status = 0x383
        self.events = []
        self.closed = False

    def idcode(self):
        return 0x10001913

    def dmi(self, address, value=None):
        self.events.append(("dmi", address, value))
        if address == 0x10 and value is not None:
            self.status = 0x3083 if value & 2 else 0x383
        return self.status

    def register(self, address):
        return 0 if address == 0x1000 else 0x30000000

    def close(self):
        self.closed = True


class Memory:
    def __init__(self, target):
        self.target = target
        self.words = {0x20000000: 0x300002b7, 0x20000004: 0x00028067,
                      0x20000008: 0x13, 0x2000fffc: 0x13, 0x00100808: 0x30003}
        self.selection = 3

    def require(self):
        pass

    def read32(self, address):
        self.target.events.append(("read", address, self.target.status))
        if address == 0x00100808 and self.target.status & 0x3000:
            self.words[address] = self.selection | self.selection << 16
        return self.words.get(address, 0)

    def write32(self, address, value):
        self.words[address] = value
        if address == 0x00100808:
            self.selection = value

    def read_words(self, address, count):
        return [self.read32(address + 4 * n) for n in range(count)]


class AcceptanceTests(unittest.TestCase):
    def test_gpio_mismatch_releases_outputs_even_if_saved_state_was_enabled(self):
        class GpioBus:
            def __init__(self):
                self.words = {0x10000204: 0, 0x10000208: 5, 0x1000020c: 7}

            def read32(self, address):
                if address == 0x10000200:
                    return 0
                return self.words[address]

            def write32(self, address, value):
                self.words[address] = value

        bus = GpioBus()
        with self.assertRaises(BringupError):
            check_gpio(bus)
        self.assertEqual(bus.words[0x10000208], 0)

    def test_switch_checks_active_while_held_and_never_resumes_absent_bridge(self):
        target = Target()
        switch_backend(target, Memory(target), 0, 1)
        self.assertNotIn(("dmi", 0x10, 0x40000001), target.events)
        reads = [row for row in target.events if row[0:2] == ("read", 0x00100808)]
        self.assertEqual([row[2] for row in reads], [0x383, 0x3083, 0x3083, 0x383])

    def test_failed_step_saves_failure_and_blocks_later_actions(self):
        with tempfile.TemporaryDirectory() as directory:
            report = Report(Path(directory), {})
            def fail():
                raise BringupError("uncertain operation")
            report.step("write", fail)
            report.step("later", lambda: self.fail("must not run"))
            self.assertEqual(report.finish(), 1)
            saved = json.loads(report.path.read_text())
            self.assertFalse(saved["pass"])
            self.assertEqual([r["status"] for r in saved["steps"]], ["FAIL", "NOT_RUN"])

    def test_skip_cannot_become_complete_acceptance(self):
        with tempfile.TemporaryDirectory() as directory:
            report = Report(Path(directory), {})
            report.step("wire", missing="no instrument")
            self.assertEqual(report.finish(), 0)
            self.assertFalse(report.result["complete"])
            self.assertEqual(report.result["untested"], ["wire"])

    def test_real_debug_cli_selects_serial_executable_and_never_configures_fpga(self):
        target = Target()
        with tempfile.TemporaryDirectory() as directory:
            out = Path(directory) / "result"
            with patch("tools.bringup.silicon.OpenOcdTarget", return_value=target) as openocd:
                with patch("tools.bringup.silicon.SbaBytes", return_value=Memory(target)):
                    status = main(["--target", "silicon", "--probe-serial", "selected-probe",
                                   "--board-serial", "fixture", "--chip-serial", "sample",
                                   "--openocd", "/a/wrapper", "--clock-hz", "10000000",
                                   "--phase", "debug", "--output", str(out)])
            self.assertEqual(status, 0)
            self.assertTrue(target.closed)
            self.assertEqual(openocd.call_args.args[0], "selected-probe")
            self.assertEqual(openocd.call_args.args[2], "/a/wrapper")
            self.assertTrue(json.loads((out / "result.json").read_text())["pass"])

    def test_clock_guard_stops_before_probe_connection(self):
        with patch("tools.bringup.silicon.OpenOcdTarget") as openocd:
            with self.assertRaises(SystemExit):
                main(["--probe-serial", "probe", "--board-serial", "fixture",
                      "--chip-serial", "sample", "--clock-hz", "1000000", "--adapter-khz", "500",
                      "--output", "/tmp/unused-acceptance-output"])
            openocd.assert_not_called()

    def test_missing_boot_input_is_logged_before_opening_a_probe(self):
        with tempfile.TemporaryDirectory() as directory:
            out = Path(directory) / "result"
            with patch("tools.bringup.silicon.OpenOcdTarget") as openocd:
                status = main(["--probe-serial", "probe", "--board-serial", "fixture",
                               "--chip-serial", "sample", "--clock-hz", "10000000",
                               "--boot-bin", str(Path(directory) / "missing.bin"),
                               "--output", str(out)])
                openocd.assert_not_called()
            self.assertEqual(status, 1)
            result = json.loads((out / "result.json").read_text())
            self.assertEqual(result["steps"][0]["status"], "FAIL")
            self.assertFalse(result["pass"])

    def test_bench_evidence_fails_a_rail_at_current_limit(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "bench.json"
            rail = {"name": "rail", "min_v": 1, "max_v": 2, "voltage_v": 1.5,
                    "current_ma": 5, "limit_ma": 5}
            evidence = {"approved_settings": True, "reset_low_observed": True,
                        "clock_hz": 10000000, "rails": [rail]}
            path.write_text(json.dumps(evidence))
            with self.assertRaises(BringupError):
                bench_evidence(path, 10000000)


if __name__ == "__main__":
    unittest.main()
