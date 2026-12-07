"""Consolidated unit tests for verification/nemu/tests/test_devices.py."""


import copy
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from multihart.console import assess_output
import struct
from lib.net import NetReplay, NET_RX, NET_TX, NET_IRQ, NET_RX_RESULT, NET_BASE
from lib.rng import DMA_READ, DMA_WRITE, MASK64
from lib.rng import RngReplay, DMA_READ, DMA_WRITE, RNG_INPUT, RNG_IRQ, RNG_BASE
from isa.storage_linux import FAIL_MARKERS, network_round_trip, verdict
from lib.block import BlockReplay, BLOCK_BASE, BLOCK_READ, BLOCK_WRITE, BLOCK_IRQ
from lib.console import run_console
from lib.rng import DMA_READ, DMA_WRITE
import ctypes
import errno
import fcntl
import os
import time
from unittest.mock import MagicMock, patch
import json
import signal
from unittest.mock import patch
from lib.stream import supervise


# --- test_console.py ---
class UartOutputTest(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.output = Path(temporary.name)
        self.expected = b'NEMU_UART_OUTPUT hart=0\n'
        self.result = dict(status='OK', summaries={role: dict(uart_tx=len(self.expected)) for role in ('dut', 'ref')})

    def fixture(self, stdout):
        for name in ('dut.log', 'dut.stderr', 'ref.log', 'ref.stderr'):
            (self.output / name).write_bytes(b'')
        (self.output / ('dut.log' if stdout else 'dut.stderr')).write_bytes(self.expected)
        if stdout:
            (self.output / 'dut.stderr').write_bytes(b'NEMU_JOURNAL_PROGRESS events=1\n')

    def test_startup_failure_without_logs(self):
        result = dict(status='FAIL', error='[Errno 1] Operation not permitted')
        original = copy.deepcopy(result)
        self.assertEqual(assess_output(result, self.output, self.expected, True), (False, {}))
        self.assertEqual(result, original)

    def test_success_and_missing_logs(self):
        for stdout in (False, True):
            with self.subTest(stdout=stdout):
                self.fixture(stdout)
                passed, hashes = assess_output(self.result, self.output, self.expected, stdout)
                self.assertTrue(passed)
                self.assertEqual(len(hashes), 4)
                (self.output / 'ref.stderr').unlink()
                self.assertFalse(assess_output(self.result, self.output, self.expected, stdout)[0])

    def test_wrong_channel_and_progress(self):
        for stdout in (False, True):
            self.fixture(stdout)
            self.assertFalse(assess_output(self.result, self.output, self.expected, not stdout)[0])
        for name, data in (('dut.log', self.expected + b'NEMU_JOURNAL_PROGRESS'),
                           ('dut.stderr', b''), ('ref.stderr', b'runtime error: invalid access'),
                           ('ref.stderr', b'WARNING: ThreadSanitizer')):
            self.fixture(True)
            (self.output / name).write_bytes(data)
            self.assertFalse(assess_output(self.result, self.output, self.expected, True)[0])

    def test_missing_or_inconsistent_summaries(self):
        self.fixture(True)
        for summaries in (None, {}, dict(dut=None, ref=None),
                           dict(dut=dict(uart_tx=len(self.expected)), ref=dict(uart_tx=0))):
            result = dict(self.result, summaries=summaries)
            self.assertFalse(assess_output(result, self.output, self.expected, True)[0])

    def test_invalid_pipe_size_before_build(self):
        for size in (0, 1024, 1048577):
            process = subprocess.run([sys.executable, Path(__file__).resolve().parents[1] / 'check.py', 'console',
                                      '--pipe-bytes', str(size), '--output', str(self.output / 'unused')],
                                     capture_output=True, timeout=10)
            self.assertEqual(process.returncode, 2)
            self.assertIn(b'--pipe-bytes', process.stderr)
            self.assertFalse((self.output / 'unused').exists())


# --- test_net.py ---
class NetModelTest(unittest.TestCase):
    def setUp(self):
        self.memory = bytearray(131072)
        self.responses = []
        self.model = NetReplay(self.mapped, lambda address, size: bytes(self.memory[address:address + size]), self.store)
        for queue in range(2):
            for offset, value in ((0x30, queue), (0x38, 4), (0x80, 64 + queue * 256),
                                  (0x90, 128 + queue * 256), (0xa0, 192 + queue * 256), (0x44, 1)):
                self.access(offset, value)
            struct.pack_into('<HHH', self.memory, 128 + queue * 256, 0, 1, 0)
        self.access(0x70, 4)
        self.memory[1024:1280] = b'\xa5' * 256
        self.memory[2048:2112] = bytes(12) + bytes(range(52))
        struct.pack_into('<QIHH', self.memory, 64, 1024, 64, 2, 0)
        struct.pack_into('<QIHH', self.memory, 320, 2048, 64, 0, 0)

    def mapped(self, address, size, write=False):
        return 0 <= address < len(self.memory) and 0 < size <= len(self.memory) - address

    def store(self, address, data):
        self.memory[address:address + len(data)] = data

    def drive(self, generator):
        sent, events = None, []
        while True:
            try:
                kind, payload = generator.send(sent)
            except StopIteration as finished:
                return finished.value, events
            sent = None
            if kind == NET_RX and payload is None:
                sent = self.responses.pop(0) if self.responses else None
                if sent is None:
                    continue
                payload = struct.pack('<2Q', len(sent), 1) + sent
            events.append((kind, payload))

    def access(self, offset, value=0, write=True, size=4):
        return self.drive(self.model.access(NET_BASE + offset, value, size, write))

    def test_synchronous_rx_before_tx_used(self):
        self.responses = [bytes(range(52))]
        _, events = self.access(0x50, 1)
        self.assertEqual(self.memory[1024:1088], bytes(12) + bytes(range(52)))
        self.assertEqual(self.memory[1088:1280], b'\xa5' * 192)
        self.assertEqual(struct.unpack_from('<HHII', self.memory, 192), (0, 1, 0, 64))
        self.assertEqual(struct.unpack_from('<HHII', self.memory, 448), (0, 1, 0, 64))
        self.assertIn((NET_TX, struct.pack('<2Q', 52, 1) + bytes(range(52))), events)
        kinds = [kind for kind, _ in events]
        self.assertLess(kinds.index(NET_TX), kinds.index(NET_RX))
        self.assertEqual(kinds.count(NET_IRQ), 2)
        self.assertIn((NET_RX_RESULT, struct.pack('<3Q', 52, 1, 1)), events)
        self.assertEqual(self.access(0x60, write=False)[0], 1)
        self.access(0x64, 1)
        self.assertEqual(self.access(0x60, write=False)[0], 0)

    def test_idle_receive_and_drop(self):
        _, events = self.drive(self.model.receive(b'hello', False))
        self.assertIn((NET_IRQ, struct.pack('<2Q', 2, 0)), events)
        self.assertEqual(events[-1], (NET_RX_RESULT, struct.pack('<3Q', 5, 1, 0)))
        self.assertEqual(self.memory[1024:1041], bytes(12) + b'hello')
        _, events = self.drive(self.model.receive(b'again', False))
        self.assertEqual(events[-1], (NET_RX_RESULT, struct.pack('<3Q', 5, 0, 0)))
        self.assertEqual(len(events), 2)

    def test_empty_packet_and_short_header(self):
        struct.pack_into('<I', self.memory, 328, 12)
        self.responses = [b'']
        _, events = self.access(0x50, 1)
        self.assertIn((NET_TX, struct.pack('<2Q', 0, 1)), events)
        self.assertIn((NET_RX_RESULT, struct.pack('<3Q', 0, 1, 1)), events)
        self.setUp()
        struct.pack_into('<I', self.memory, 328, 11)
        _, events = self.access(0x50, 1)
        self.assertFalse(any(kind == NET_TX for kind, _ in events))
        self.assertEqual(struct.unpack_from('<I', self.memory, 456)[0], 11)

    def test_partial_copy_then_failure(self):
        struct.pack_into('<QIHH', self.memory, 64, 1024, 8, 3, 1)
        struct.pack_into('<QIHH', self.memory, 80, 1 << 32, 8, 2, 0)
        _, events = self.drive(self.model.receive(b'abcd', False))
        self.assertEqual(self.memory[1024:1040], bytes(8) + b'\xa5' * 8)
        self.assertIn((DMA_WRITE, struct.pack('<3Q', 1 << 32, 8, 0) + bytes(4) + b'abcd'), events)
        self.assertEqual(events[-1], (NET_RX_RESULT, struct.pack('<3Q', MASK64, 2, 0)))
        self.assertEqual(struct.unpack_from('<HHII', self.memory, 192), (0, 1, 0, 0))

    def test_used_commit_failure_preserves_prior_writes(self):
        self.access(0x30, 0)
        self.access(0xa0, len(self.memory) - 8)
        _, events = self.drive(self.model.receive(b'abc', True))
        self.assertEqual(self.memory[1024:1039], bytes(12) + b'abc')
        self.assertIn((DMA_WRITE, struct.pack('<3Q', len(self.memory), 4, 0) + struct.pack('<I', 15)), events)
        self.assertFalse(any(kind == NET_IRQ for kind, _ in events))
        self.assertEqual(events[-1], (NET_RX_RESULT, struct.pack('<3Q', MASK64, 2, 1)))

    def test_failed_available_head_read(self):
        self.access(0x30, 1)
        self.access(0x90, len(self.memory) - 4)
        struct.pack_into('<H', self.memory, len(self.memory) - 2, 1)
        _, events = self.access(0x50, 1)
        self.assertEqual(events[-1], (DMA_READ, struct.pack('<3Q', len(self.memory), 2, 0)))
        self.assertEqual(self.model.queues[1]['consumed'], 0)

    def test_cycle_and_oversized_frame(self):
        for length, flags in ((16, 1), (65537, 0)):
            self.setUp()
            struct.pack_into('<QIHH', self.memory, 320, 2048, length, flags, 0)
            _, events = self.access(0x50, 1)
            self.assertFalse(any(kind == NET_TX for kind, _ in events))
            self.assertEqual(struct.unpack_from('<HHII', self.memory, 448), (0, 1, 0, 0))

    def test_zero_descriptor_and_ring_wrap(self):
        struct.pack_into('<QIHH', self.memory, 64, MASK64, 0, 3, 1)
        struct.pack_into('<QIHH', self.memory, 80, 1024, 64, 2, 0)
        self.model.queues[0]['consumed'] = 65535
        struct.pack_into('<H', self.memory, 130, 0)
        struct.pack_into('<H', self.memory, 138, 0)
        struct.pack_into('<H', self.memory, 194, 65535)
        self.drive(self.model.receive(b'abc', True))
        self.assertEqual(self.model.queues[0]['consumed'], 0)
        self.assertEqual(struct.unpack_from('<H', self.memory, 194)[0], 0)
        self.assertEqual(struct.unpack_from('<II', self.memory, 220), (0, 15))
        self.assertEqual(self.memory[1024:1039], bytes(12) + b'abc')

    def test_maximum_frame(self):
        packet = b'\x5a' * 65524
        struct.pack_into('<QIHH', self.memory, 64, 4096, 65536, 2, 0)
        _, events = self.drive(self.model.receive(packet, False))
        self.assertEqual(self.memory[4096:69632], bytes(12) + packet)
        self.assertIn((DMA_WRITE, struct.pack('<3Q', 4096, 65536, 1) + bytes(12) + packet), events)

    def test_register_masks_and_reset(self):
        self.assertEqual(self.access(0x101, write=False, size=1)[0], 0x54)
        self.assertEqual(self.access(0x104, write=False, size=2)[0], 0x5634)
        self.access(0x38, 999)
        self.assertEqual(self.model.queues[1]['size'], 256)
        self.access(0x30, 2)
        self.access(0x38, 1)
        self.assertEqual(self.access(0x34, write=False)[0], 0)
        self.access(0x70, 0)
        self.assertEqual(self.access(0x50, 1)[1], [])
        self.assertEqual(self.model.queues[1]['size'], 0)


# --- test_rng.py ---
class RngModelTest(unittest.TestCase):
    def setUp(self):
        self.memory = bytearray(4096)
        self.entropy = bytes(range(256)) * 8
        self.position = 0
        self.model = RngReplay(lambda address, length, write=False: 0 <= address < 4096 and 0 < length <= 4096 - address,
                               lambda address, length: bytes(self.memory[address:address + length]), self.store)
        for offset, value in ((0x38, 4), (0x80, 64), (0x90, 128), (0xa0, 192), (0x44, 1), (0x70, 4)):
            self.access(offset, value)
        self.memory[512:1024] = b'\xa5' * 512
        struct.pack_into('<QIHH', self.memory, 64, 512, 300, 2, 0)
        struct.pack_into('<HHH', self.memory, 128, 0, 1, 0)

    def store(self, address, data):
        self.memory[address:address + len(data)] = data

    def drive(self, generator):
        sent = None
        events = []
        while True:
            try:
                kind, payload = generator.send(sent)
            except StopIteration as finished:
                return finished.value, events
            sent = None
            if kind == RNG_INPUT:
                length, = struct.unpack('<Q', payload)
                raw = self.entropy[self.position:self.position + length]
                self.position += len(raw)
                success = len(raw) == length
                payload += struct.pack('<Q', success) + (raw if success else b'')
                sent = raw if success else None
            events.append((kind, payload))

    def access(self, offset, value=0, write=True):
        return self.drive(self.model.access(RNG_BASE + offset, value, write))

    def test_chunks_and_ring(self):
        _, events = self.access(0x50)
        self.assertEqual(self.memory[512:812], self.entropy[:300])
        self.assertEqual(struct.unpack_from('<HHII', self.memory, 192), (0, 1, 0, 300))
        self.assertEqual([len(data) - 16 for kind, data in events if kind == RNG_INPUT], [256, 44])
        self.assertEqual(sum(kind == RNG_IRQ for kind, _ in events), 1)
        self.assertEqual(self.access(0x60, write=False)[0], 1)
        self.assertEqual(len(self.access(0x50)[1]), 1)
        self.access(0x64, 1)
        self.assertEqual(self.access(0x60, write=False)[0], 0)

    def test_partial_entropy_eof(self):
        self.entropy = self.entropy[:270]
        _, events = self.access(0x50)
        self.assertEqual(self.memory[512:768], self.entropy[:256])
        self.assertEqual(self.memory[768:812], b'\xa5' * 44)
        self.assertEqual(struct.unpack_from('<I', self.memory, 200)[0], 256)
        self.assertIn((RNG_INPUT, struct.pack('<2Q', 44, 0)), events)

    def test_failed_available_read(self):
        self.access(0x94, 1)
        _, events = self.access(0x50)
        self.assertEqual(events, [(DMA_READ, struct.pack('<3Q', (1 << 32) + 130, 2, 0))])
        self.assertEqual(self.model.available_index, 0)
        self.assertEqual(self.memory[512:1024], b'\xa5' * 512)

    def test_failed_used_update(self):
        self.access(0xa0, 4092)
        _, events = self.access(0x50)
        self.assertEqual(events[-1], (DMA_WRITE, struct.pack('<3Q', 4096, 4, 0) + bytes(4)))
        self.assertEqual(sum(kind == RNG_IRQ for kind, _ in events), 0)
        self.assertEqual(self.memory[512:812], self.entropy[:300])
        self.assertEqual(self.model.available_index, 1)

    def test_descriptor_chain_and_wrap(self):
        struct.pack_into('<QIHH', self.memory, 64, 512, 4, 3, 1)
        struct.pack_into('<QIHH', self.memory, 80, 516, 3, 2, 0)
        self.model.available_index = 65535
        struct.pack_into('<H', self.memory, 130, 0)
        struct.pack_into('<H', self.memory, 138, 0)
        struct.pack_into('<H', self.memory, 194, 65535)
        self.access(0x50)
        self.assertEqual(self.memory[512:519], self.entropy[:7])
        self.assertEqual(self.model.available_index, 0)
        self.assertEqual(struct.unpack_from('<H', self.memory, 194)[0], 0)
        self.assertEqual(struct.unpack_from('<II', self.memory, 220), (0, 7))

    def test_reset_and_masks(self):
        self.access(0x50)
        self.access(0x38, 255)
        self.assertEqual(self.model.registers[0x38], 8)
        self.access(0x44, 2)
        self.assertEqual(self.access(0x44, write=False)[0], 0)
        self.access(0x70, 0)
        self.assertEqual(self.model.available_index, 0)
        self.assertEqual(self.access(0x50)[1], [])
        self.assertEqual(self.access(0x60, write=False)[0], 0)


# --- test_storage.py ---
ROOT = Path(__file__).resolve().parents[3]


class BlockModelTest(unittest.TestCase):
    def setUp(self):
        self.memory = bytearray(262144)
        self.model = BlockReplay(lambda address, size, write=False: 0 <= address < len(self.memory) and 0 < size <= len(self.memory) - address,
                                 lambda address, size: bytes(self.memory[address:address + size]), self.store)
        self.model.disk_size = 131072
        self.disk = bytes((index * 7 + 3) & 255 for index in range(256)) * 512
        self.model.disk_write(0, self.disk)
        self.configure()

    def store(self, address, data):
        self.memory[address:address + len(data)] = data

    def configure(self, kind=0, sector=0):
        self.access(0x70, 0)
        for offset, value in ((0x38, 8), (0x80, 128), (0x90, 256), (0xa0, 320), (0x44, 1), (0x70, 4)):
            self.access(offset, value)
        struct.pack_into('<QIHH', self.memory, 128, 400, 16, 1, 1)
        struct.pack_into('<QIHH', self.memory, 144, 4096, 512, 1 if kind == 1 else 3, 2)
        struct.pack_into('<QIHH', self.memory, 160, 450, 1, 2, 0)
        struct.pack_into('<IIQ', self.memory, 400, kind, 0, sector)
        struct.pack_into('<HHH', self.memory, 256, 0, 1, 0)
        self.memory[320:388] = bytes(68)
        self.memory[450] = 0xa5

    def drive(self, generator):
        events = []
        while True:
            try:
                events.append(next(generator))
            except StopIteration as finished:
                return finished.value, events

    def access(self, offset, value=0, write=True):
        return self.drive(self.model.access(BLOCK_BASE + offset, value, write))

    def test_read_disk_to_guest(self):
        _, events = self.access(0x50)
        self.assertEqual(self.memory[4096:4608], self.disk[:512])
        self.assertEqual(self.memory[450], 0)
        self.assertEqual(struct.unpack_from('<HHII', self.memory, 320), (0, 1, 0, 513))
        self.assertIn((BLOCK_READ, struct.pack('<2Q', 0, 512) + self.disk[:512]), events)
        self.assertIn((BLOCK_IRQ, struct.pack('<2Q', 1, 1)), events)

    def test_write_readback_survives_reset(self):
        self.configure(1, 4)
        self.memory[4096:4608] = b'\x6c' * 512
        _, events = self.access(0x50)
        self.assertIn((BLOCK_WRITE, struct.pack('<2Q', 2048, 512) + b'\x6c' * 512), events)
        self.assertEqual(struct.unpack_from('<I', self.memory, 328)[0], 1)
        self.configure(0, 4)
        self.memory[4096:4608] = bytes(512)
        self.access(0x50)
        self.assertEqual(self.memory[4096:4608], b'\x6c' * 512)
        self.assertEqual(self.model.disk_read(0, 2048), self.disk[:2048])

    def test_sector_overflow_bounds_and_direction(self):
        for kind, sector, flags in ((0, 1 << 55, 3), (0, 256, 3), (0, 0, 1), (1, 0, 3), (99, 0, 3)):
            self.configure(kind, sector)
            struct.pack_into('<H', self.memory, 156, flags)
            _, events = self.access(0x50)
            self.assertEqual(self.memory[450], 1)
            self.assertEqual(struct.unpack_from('<I', self.memory, 328)[0], 1)
            self.assertFalse(any(kind in (BLOCK_READ, BLOCK_WRITE) for kind, _ in events))

    def test_partial_chunk_preserves_writes(self):
        for kind in (0, 1):
            self.configure(kind)
            struct.pack_into('<QIHH', self.memory, 144, len(self.memory) - 65536, 65568, 1 if kind else 3, 2)
            self.memory[-65536:] = b'\xa5' * 65536
            _, events = self.access(0x50)
            self.assertEqual(self.memory[450], 1)
            self.assertEqual(struct.unpack_from('<I', self.memory, 328)[0], 1 if kind else 65537)
            if kind:
                self.assertEqual(self.model.disk_read(0, 65536), b'\xa5' * 65536)
                self.assertEqual(self.model.disk_read(65536, 32), self.disk[65536:65568])
                self.assertEqual(sum(event == BLOCK_WRITE for event, _ in events), 1)
            else:
                self.assertEqual(self.memory[-65536:], self.disk[:65536])
                self.assertEqual(sum(event == BLOCK_READ for event, _ in events), 2)

    def test_get_id_and_sparse_zero_page(self):
        self.configure(8, (1 << 64) - 1)
        _, events = self.access(0x50)
        self.assertEqual(self.memory[4096:4608], b'NEMU-VIRTIO-BLK'.ljust(512, b'\0'))
        self.assertFalse(any(kind in (BLOCK_READ, BLOCK_WRITE) for kind, _ in events))
        self.configure(0, 8)
        del self.model.disk_pages[1]
        self.access(0x50)
        self.assertEqual(self.memory[4096:4608], bytes(512))

    def test_used_failure_and_wrap(self):
        self.access(0xa0, len(self.memory) - 4)
        _, events = self.access(0x50)
        self.assertEqual(self.memory[450], 0)
        self.assertFalse(any(kind == BLOCK_IRQ for kind, _ in events))
        self.assertEqual(events[-1], (DMA_WRITE, struct.pack('<3Q', len(self.memory), 4, 0) + bytes(4)))
        self.configure()
        struct.pack_into('<H', self.memory, 322, 65535)
        self.access(0x50)
        self.assertEqual(struct.unpack_from('<H', self.memory, 322)[0], 0)
        self.assertEqual(struct.unpack_from('<II', self.memory, 380), (0, 513))

    def test_failed_head_read_and_invalid_header(self):
        self.access(0x90, len(self.memory) - 4)
        struct.pack_into('<H', self.memory, len(self.memory) - 2, 1)
        _, events = self.access(0x50)
        self.assertEqual(events[-1], (DMA_READ, struct.pack('<3Q', len(self.memory), 2, 0)))
        self.assertEqual(self.model.consumed, 0)
        self.configure()
        struct.pack_into('<H', self.memory, 140, 3)
        self.access(0x50)
        self.assertEqual(struct.unpack_from('<HHII', self.memory, 320), (0, 1, 0, 0))
        self.assertEqual(self.memory[450], 0xa5)

    def test_cycles_lengths_and_zero_data(self):
        struct.pack_into('<H', self.memory, 158, 1)
        self.access(0x50)
        self.assertEqual(struct.unpack_from('<I', self.memory, 328)[0], 7 * 512)
        self.assertEqual(self.memory[450], 0xa5)
        for size, expected in ((0, 0), (0x100001, 1)):
            self.configure()
            struct.pack_into('<I', self.memory, 152, size)
            self.access(0x50)
            self.assertEqual(self.memory[450], expected)
            self.assertEqual(struct.unpack_from('<I', self.memory, 328)[0], 1)

    def test_disabled_image_and_registers(self):
        self.model.disk_size = 0
        self.assertEqual(self.access(8, write=False)[0], 0)
        self.assertEqual(self.access(0x34, write=False)[0], 0)
        self.assertEqual(self.access(0x50)[1], [])
        self.access(0x38, 999)
        self.assertEqual(self.model.queue_size(), 256)
        self.access(0x14, 2)
        self.assertEqual(self.access(0x10, write=False)[0], 6)


VOLATILE, READONLY, PERSISTENT = range(3)


class BlockImage(ctypes.Structure):
    _fields_ = [('fd', ctypes.c_int), ('mode', ctypes.c_int), ('size', ctypes.c_size_t),
                ('data', ctypes.c_void_p)]


class BlockImageTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.build = tempfile.TemporaryDirectory()
        cls.addClassCleanup(cls.build.cleanup)
        binary = Path(cls.build.name) / 'block.so'
        subprocess.run(['cc', '-std=gnu11', '-O2', '-Wall', '-Wextra', '-Werror', '-shared', '-fPIC',
                        '-I' + str(ROOT / 'nemu/include'), str(ROOT / 'app/tests/host/nemu_block_image.c'),
                        '-o', str(binary)], check=True, capture_output=True)
        cls.library = ctypes.CDLL(str(binary), use_errno=True)
        pointer = ctypes.POINTER(BlockImage)
        cls.library.nemu_block_open.argtypes = [pointer, ctypes.c_char_p, ctypes.c_int]
        cls.library.nemu_block_open.restype = ctypes.c_bool
        cls.library.nemu_block_close.argtypes = [pointer]
        for operation in ('read', 'write'):
            function = getattr(cls.library, 'nemu_block_' + operation)
            function.argtypes = [pointer, ctypes.c_size_t, ctypes.c_void_p, ctypes.c_size_t]
            function.restype = ctypes.c_bool
        cls.library.nemu_block_flush.argtypes = [pointer]
        cls.library.nemu_block_flush.restype = ctypes.c_bool
        cls.library.block_test_faults.argtypes = [ctypes.c_uint, ctypes.c_size_t]

    def setUp(self):
        self.directory = tempfile.TemporaryDirectory()
        self.addCleanup(self.directory.cleanup)
        self.path = Path(self.directory.name) / 'disk.raw'
        self.original = bytes(range(256)) * 1024
        self.path.write_bytes(self.original)
        self.library.block_test_faults(0, 0)

    def attach(self, mode, path=None):
        image = BlockImage(fd=-1)
        self.assertTrue(self.library.nemu_block_open(ctypes.byref(image), os.fsencode(path or self.path), mode),
                        os.strerror(ctypes.get_errno()))
        self.addCleanup(self.library.nemu_block_close, ctypes.byref(image))
        return image

    def test_volatile_snapshot_never_writes_host_file(self):
        image = self.attach(VOLATILE)
        self.assertTrue(image.data)
        contents = b'changed' * 10000
        self.assertTrue(self.library.nemu_block_write(ctypes.byref(image), 13, contents, len(contents)))
        output = ctypes.create_string_buffer(len(contents))
        self.assertTrue(self.library.nemu_block_read(ctypes.byref(image), 13, output, len(contents)))
        self.assertEqual(output.raw, contents)
        self.assertTrue(self.library.nemu_block_flush(ctypes.byref(image)))
        self.assertEqual(self.library.block_test_flush_calls(), 0)
        self.assertEqual(self.path.read_bytes(), self.original)

    def test_persistent_short_transfers_interrupts_and_reopen(self):
        image = self.attach(PERSISTENT)
        self.assertIsNone(image.data)
        contents = b'persist' * 20000
        self.library.block_test_faults(2, 137)
        self.assertTrue(self.library.nemu_block_write(ctypes.byref(image), 19, contents, len(contents)))
        self.library.block_test_faults(4, 0)
        self.assertTrue(self.library.nemu_block_flush(ctypes.byref(image)))
        self.assertEqual(self.library.block_test_flush_calls(), 2)
        self.library.nemu_block_close(ctypes.byref(image))
        image = self.attach(READONLY)
        self.assertIsNone(image.data)
        self.library.block_test_faults(1, 113)
        output = ctypes.create_string_buffer(len(contents))
        self.assertTrue(self.library.nemu_block_read(ctypes.byref(image), 19, output, len(contents)))
        self.assertEqual(output.raw, contents)
        self.assertFalse(self.library.nemu_block_write(ctypes.byref(image), 0, b'x', 1))
        self.assertEqual(ctypes.get_errno(), errno.EROFS)
        self.assertEqual(self.path.read_bytes(), self.original[:19] + contents + self.original[19 + len(contents):])

    def test_locking_and_failed_open_preserve_existing_handle(self):
        image = self.attach(VOLATILE)
        reader = self.attach(READONLY)
        alias = self.path.with_name('hardlink.raw')
        os.link(self.path, alias)
        other = BlockImage(fd=-1)
        self.assertFalse(self.library.nemu_block_open(ctypes.byref(other), os.fsencode(alias), PERSISTENT))
        self.assertIn(ctypes.get_errno(), (errno.EAGAIN, errno.EACCES))
        descriptor = image.fd
        self.assertFalse(self.library.nemu_block_open(ctypes.byref(image), b'/no/such/nemu-disk', PERSISTENT))
        self.assertEqual(image.fd, descriptor)
        self.library.nemu_block_close(ctypes.byref(image))
        self.library.nemu_block_close(ctypes.byref(reader))
        writer = self.attach(PERSISTENT, alias)
        for mode in (VOLATILE, READONLY, PERSISTENT):
            self.assertFalse(self.library.nemu_block_open(ctypes.byref(other), os.fsencode(self.path), mode))
        self.library.nemu_block_close(ctypes.byref(writer))
        self.attach(READONLY)

    def test_ranges_truncation_and_io_failures(self):
        image = self.attach(PERSISTENT)
        output = ctypes.create_string_buffer(512)
        for offset, size in ((image.size, 1), (image.size - 1, 2), (2**64 - 1, 2), (1, 2**64 - 1)):
            self.assertFalse(self.library.nemu_block_read(ctypes.byref(image), offset, output, size))
            self.assertFalse(self.library.nemu_block_write(ctypes.byref(image), offset, output, size))
        self.library.block_test_faults(16, 0)
        self.assertFalse(self.library.nemu_block_write(ctypes.byref(image), 0, b'no', 2))
        self.assertEqual(ctypes.get_errno(), errno.ENOSPC)
        self.library.block_test_faults(32, 0)
        self.assertFalse(self.library.nemu_block_flush(ctypes.byref(image)))
        self.assertEqual(ctypes.get_errno(), errno.EIO)
        self.library.block_test_faults(0, 0)
        self.assertEqual(self.path.read_bytes(), self.original)
        os.truncate(self.path, 0)
        self.assertFalse(self.library.nemu_block_read(ctypes.byref(image), 0, output, 512))
        self.assertEqual(ctypes.get_errno(), errno.EIO)

    def test_sparse_large_disk_does_not_allocate_an_image_buffer(self):
        os.truncate(self.path, 4 * 1024**3)
        image = self.attach(PERSISTENT)
        self.assertEqual(image.size, 4 * 1024**3)
        self.assertIsNone(image.data)
        contents = b'end' * 100
        self.assertTrue(self.library.nemu_block_write(ctypes.byref(image), image.size - len(contents), contents,
                                                    len(contents)))
        self.assertTrue(self.library.nemu_block_flush(ctypes.byref(image)))
        with self.path.open('rb') as source:
            source.seek(-len(contents), os.SEEK_END)
            self.assertEqual(source.read(), contents)

    def test_reject_nonfiles_and_failed_snapshot_read_releases_lock(self):
        empty = self.path.with_name('empty')
        empty.touch()
        fifo = self.path.with_name('fifo')
        os.mkfifo(fifo)
        image = BlockImage(fd=-1)
        for path in (empty, fifo, Path(self.directory.name)):
            self.assertFalse(self.library.nemu_block_open(ctypes.byref(image), os.fsencode(path), READONLY))
        self.library.block_test_faults(8, 0)
        self.assertFalse(self.library.nemu_block_open(ctypes.byref(image), os.fsencode(self.path), VOLATILE))
        self.assertEqual(ctypes.get_errno(), errno.EIO)
        self.library.block_test_faults(0, 0)
        self.attach(PERSISTENT)


class StorageDeviceTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.build = tempfile.TemporaryDirectory()
        cls.addClassCleanup(cls.build.cleanup)
        directory = Path(cls.build.name)
        cls.libraries = []
        for xlen in (32, 64):
            config = directory / str(xlen)
            (config / 'generated').mkdir(parents=True)
            (config / 'generated/autoconf.h').write_text(
                '#define CONFIG_ISA_riscv 1\n#define CONFIG_TARGET_NATIVE_ELF 1\n' +
                '#define CONFIG_MBASE 0x80000000\n#define CONFIG_MSIZE 0x4000\n' +
                ('#define CONFIG_RV64 1\n#define CONFIG_ISA64 1\n' if xlen == 64 else ''))
            binary = config / 'device.so'
            result = subprocess.run(['cc', '-std=gnu11', '-O2', '-Wall', '-Werror', '-shared', '-fPIC',
                            '-I' + str(config), '-I' + str(ROOT / 'nemu/include'),
                            '-I' + str(ROOT / 'nemu/src/isa/riscv/include'),
                            str(ROOT / 'app/tests/host/nemu_storage.c'),
                            str(ROOT / 'app/tests/host/nemu_block_image.c'), '-o', str(binary)],
                                    capture_output=True)
            if result.returncode:
                raise AssertionError(result.stderr.decode())
            library = ctypes.CDLL(str(binary))
            library.storage_test_attach.argtypes = [ctypes.c_char_p, ctypes.c_int]
            library.storage_test_memory.restype = ctypes.c_void_p
            library.storage_test_read.argtypes = [ctypes.c_uint]
            library.storage_test_read.restype = ctypes.c_uint32
            library.storage_test_write.argtypes = [ctypes.c_uint, ctypes.c_uint32]
            library.block_test_faults.argtypes = [ctypes.c_uint, ctypes.c_size_t]
            cls.libraries.append((xlen, library))

    def test_modes_and_flush_completion(self):
        for xlen, library in self.libraries:
            for mode in range(3):
                with self.subTest(xlen=xlen, mode=mode), tempfile.TemporaryDirectory() as temporary:
                    path = Path(temporary) / 'disk'
                    path.write_bytes(bytes(4096))
                    library.storage_test_attach(os.fsencode(path), mode)
                    try:
                        features = library.storage_test_read(0x10)
                        self.assertEqual(features, 6 | (32 if mode == 1 else 512 if mode == 2 else 0))
                        memory = library.storage_test_memory()
                        write_reg = library.storage_test_write

                        def request(kind, negotiated=True, faults=0, sector=1, extra_data=False):
                            write_reg(0x70, 0)
                            library.block_test_faults(faults, 17)
                            ctypes.memset(memory, 0, 16384)
                            header = struct.pack('<IIQ', kind, 0, sector)
                            ctypes.memmove(memory + 1024, header, len(header))
                            has_data = kind != 4 or extra_data
                            descriptors = struct.pack('<QIHH', 0x80000400, 16, 1, 1)
                            if has_data:
                                descriptors += struct.pack('<QIHH', 0x80000800, 512, 1 if kind == 1 else 3, 2)
                            descriptors += struct.pack('<QIHH', 0x80000c00, 1, 2, 0)
                            ctypes.memmove(memory, descriptors, len(descriptors))
                            ctypes.memmove(memory + 512, struct.pack('<HHH', 0, 1, 0), 6)
                            ctypes.memset(memory + 2048, 0x93, 512)
                            ctypes.memset(memory + 3072, 0xa5, 1)
                            write_reg(0x20, features if negotiated else 0)
                            write_reg(0x38, 8)
                            write_reg(0x80, 0x80000000)
                            write_reg(0x90, 0x80000200)
                            write_reg(0xa0, 0x80001000)
                            write_reg(0x44, 1)
                            write_reg(0x70, 4)
                            write_reg(0x50, 0)
                            self.assertEqual(struct.unpack('<H', ctypes.string_at(memory + 4098, 2))[0], 1)
                            self.assertEqual(library.storage_test_read(0x60), 1)
                            return ctypes.string_at(memory + 3072, 1)[0]

                        self.assertEqual(request(1), 1 if mode == 1 else 0)
                        self.assertEqual(library.block_test_flush_calls(), 0)
                        self.assertEqual(request(0), 0)
                        self.assertEqual(ctypes.string_at(memory + 2048, 512), bytes([0 if mode == 1 else 0x93]) * 512)
                        self.assertEqual(request(4, sector=0), 0 if mode == 2 else 1)
                        self.assertEqual(library.block_test_flush_calls(), int(mode == 2))
                        if mode == 2:
                            self.assertEqual(request(1, negotiated=False), 0)
                            self.assertEqual(library.block_test_flush_calls(), 1)
                            self.assertEqual(request(1, faults=16), 1)
                            self.assertEqual(request(0, faults=8), 1)
                            self.assertEqual(request(4, faults=32, sector=0), 1)
                            self.assertEqual(request(1, negotiated=False, faults=32), 1)
                            self.assertEqual(request(4, sector=1), 1)
                            self.assertEqual(library.block_test_flush_calls(), 0)
                            self.assertEqual(request(4, sector=0, extra_data=True), 1)
                            self.assertEqual(library.block_test_flush_calls(), 0)
                        self.assertEqual(path.read_bytes(), bytes(512) +
                                         (bytes([0x93]) * 512 if mode == 2 else bytes(512)) + bytes(3072))
                    finally:
                        library.block_test_faults(0, 0)
                        library.storage_test_close()


class StorageLinuxTest(unittest.TestCase):
    def test_network_round_trip_checks_partial_tcp_replies(self):
        tcp = MagicMock()
        tcp.__enter__.return_value = tcp
        reply = bytes(((index * 37 + 11) & 255) ^ 0x5a for index in range(8192))
        with patch('isa.storage_linux.socket.create_connection', return_value=tcp):
            tcp.recv.side_effect = [reply[:13], reply[13:]]
            network_round_trip(2222, 5)
            tcp.sendall.assert_called_with(b'K')
            for received, message in (([b''], 'ended early'), ([bytes(8192)], 'TCP reply mismatch')):
                tcp.recv.side_effect = received
                with self.assertRaisesRegex(ValueError, message):
                    network_round_trip(2222, 5)
            with self.assertRaises(TimeoutError):
                network_round_trip(2222, 0)

    def test_readiness_callback_runs_once_and_failures_stop_the_guest(self):
        with tempfile.TemporaryDirectory() as temporary:
            directory = Path(temporary)
            release = directory / 'release'
            script = ('from pathlib import Path; import time\nprint("READY", flush=True)\n'
                      f'while not Path({str(release)!r}).exists(): time.sleep(0.01)\n'
                      'time.sleep(0.2)\n')
            calls = []
            def ready(timeout):
                calls.append(timeout)
                release.touch()
            result = run_console([sys.executable, '-c', script], directory / 'log', 5,
                                 ready_marker=b'READY', on_ready=ready)
            self.assertEqual(result, (0, False))
            self.assertEqual(len(calls), 1)
            self.assertGreater(calls[0], 0)
            release.unlink()
            def failed(timeout):
                raise RuntimeError('host client failed')
            with self.assertRaisesRegex(RuntimeError, 'host client failed'):
                run_console([sys.executable, '-c', script], directory / 'failed.log', 5,
                            ready_marker=b'READY', on_ready=failed)

    def test_requires_phase_marker_clean_poweroff_and_no_errors(self):
        for marker in (b'NEMU_STORAGE_WRITE_PASS', b'NEMU_STORAGE_READ_PASS', b'NEMU_STORAGE_READONLY_PASS'):
            output = marker + b'\nNEMU_STORAGE_LINUX_PASS\nFinisher: poweroff\n'
            self.assertTrue(verdict(0, output, marker))
            self.assertFalse(verdict(0, output, marker, network=True))
            self.assertTrue(verdict(0, output + b'NEMU_NETWORK_PASS\n', marker, network=True))
            for missing in (marker, b'NEMU_STORAGE_LINUX_PASS', b'Finisher: poweroff'):
                self.assertFalse(verdict(0, output.replace(missing, b''), marker))
            for error in FAIL_MARKERS:
                self.assertFalse(verdict(0, output + error, marker))
            self.assertFalse(verdict(1, output, marker))
            self.assertFalse(verdict(0, output, marker, timed_out=True))

    def test_stops_on_storage_failure_and_preserves_console(self):
        with tempfile.TemporaryDirectory() as temporary:
            log = Path(temporary) / 'boot.log'
            command = [sys.executable, '-c', "import time;print('NEMU_STORAGE_FAIL', flush=True);time.sleep(30)"]
            returncode, timed_out = run_console(command, log, 5, failure_markers=FAIL_MARKERS)
            self.assertNotEqual(returncode, 0)
            self.assertFalse(timed_out)
            self.assertIn(b'NEMU_STORAGE_FAIL', log.read_bytes())

    def test_stops_descendants_and_releases_their_disk_locks(self):
        with tempfile.TemporaryDirectory() as temporary:
            directory = Path(temporary)
            lock = directory / 'disk'
            ready = directory / 'ready'
            child = ('import fcntl, signal, time; from pathlib import Path; '
                     'signal.signal(signal.SIGTERM, signal.SIG_IGN); '
                     f'lock = open({str(lock)!r}, "w"); fcntl.flock(lock, fcntl.LOCK_EX); '
                     f'Path({str(ready)!r}).touch(); time.sleep(30)')
            parent = ('import subprocess, sys, time; from pathlib import Path\n'
                      f'subprocess.Popen([sys.executable, "-c", {child!r}])\n'
                      f'while not Path({str(ready)!r}).exists(): time.sleep(0.01)\n'
                      'print("NEMU_STORAGE_FAIL", flush=True)\ntime.sleep(30)\n')
            returncode, timed_out = run_console([sys.executable, '-c', parent], directory / 'boot.log',
                                                5, failure_markers=FAIL_MARKERS)
            self.assertNotEqual(returncode, 0)
            self.assertFalse(timed_out)
            self.assertTrue(ready.exists())
            with lock.open('r') as stream:
                deadline = time.monotonic() + 2
                while True:
                    try:
                        fcntl.flock(stream, fcntl.LOCK_EX | fcntl.LOCK_NB)
                        break
                    except BlockingIOError:
                        if time.monotonic() >= deadline:
                            raise
                        time.sleep(0.01)


# --- test_stream.py ---
ENDPOINT = '''#!/usr/bin/env python3
import os, signal, sys, time
from pathlib import Path
role = 'dut' if '-b' in sys.argv else 'ref'
mode = os.environ.get('MODE', 'ok')
Path(os.environ['READY'], role).write_text(str(os.getpid()))
print('diagnostic-' + role, file=sys.stderr, flush=True)
descriptor = int(next(arg.split('=')[1] for arg in sys.argv if arg.startswith('--diff-stream-fd=' if role == 'dut' else '--fd=')))
if mode == 'hang':
    signal.signal(signal.SIGTERM, signal.SIG_IGN)
    time.sleep(60)
if mode == role + '-fail':
    if role == 'ref': time.sleep(0.05)
    sys.exit(3)
if role == 'dut':
    os.write(descriptor, b'hello')
    if mode in ('blocked', 'ref-fail'):
        while True: os.write(descriptor, b'x' * 65536)
    os.close(descriptor)
    if mode == 'prefixed-summary': print('UART', end='')
    print('NEMU_JOURNAL events=10 bytes=256 harts=2 buffer_bytes=65536 status=OK')
else:
    if mode == 'blocked': time.sleep(60)
    if mode == 'descendant':
        child = os.fork()
        if child == 0:
            time.sleep(60)
            sys.exit(0)
        Path(os.environ['READY'], 'descendant.pid').write_text(str(child))
    while os.read(descriptor, 4096): pass
    if mode == 'late':
        time.sleep(0.1)
        sys.exit(4)
    if mode == 'missing': sys.exit(0)
    size = 257 if mode == 'mismatch' else 256
    interrupts = 1 if mode == 'irq-mismatch' else 0
    clocks = 1 if mode == 'clock-mismatch' else 0
    io_requests = 1 if mode == 'io-mismatch' else 0
    plic_sources = 1 if mode == 'plic-mismatch' else 0
    uart = 'uart_rx=1' if mode == 'rx-mismatch' else ('uart_irqs=1' if mode == 'uart-irq-mismatch' else ('uart_tx=1' if mode == 'tx-mismatch' else ''))
    dma = mode.removesuffix('-mismatch') + '=1' if mode in ('dma_reads-mismatch', 'dma_writes-mismatch', 'dma_bytes-mismatch', 'rng_inputs-mismatch', 'rng_irqs-mismatch', 'net_rx-mismatch', 'net_tx-mismatch', 'net_irqs-mismatch', 'net_rx_bytes-mismatch', 'net_tx_bytes-mismatch', 'net_rx_drops-mismatch', 'block_reads-mismatch', 'block_writes-mismatch', 'block_bytes-mismatch', 'block_irqs-mismatch', 'block_image_size-mismatch', 'block_pages-mismatch') else ''
    print(f'NEMU_REPLAY checked=2 events=10 bytes={size} harts=2 buffer_bytes=65536 maximum_active=2 interleaved=1 interrupts={interrupts} clocks={clocks} io_requests={io_requests} plic_sources={plic_sources} {uart} {dma} status=OK')
'''


class StreamSupervisorTest(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)
        self.root = Path(self.temporary.name)
        self.endpoint = self.root / 'endpoint'
        self.endpoint.write_text(ENDPOINT)
        self.endpoint.chmod(0o700)

    def run_case(self, mode='ok', timeout=5, **kwargs):
        environment = dict(os.environ, MODE=mode, READY=str(self.root))
        result = supervise(self.endpoint, self.endpoint, self.endpoint, [], self.root / mode,
                           timeout=timeout, pipe_bytes=4096, environment=environment, **kwargs)
        for pid in result['pids'].values():
            with self.assertRaises(ProcessLookupError):
                os.kill(pid, 0)
        return result

    def test_success(self):
        result = self.run_case()
        self.assertEqual(result['status'], 'OK')
        self.assertEqual(result['stdio_pipe_capacity_bytes'], 135168)
        self.assertFalse(result['transcript_saved'])
        self.assertEqual(result['pipe_bytes_requested'], 4096)

    def test_pipe_sizing_failure(self):
        with patch('lib.stream.fcntl.fcntl', side_effect=PermissionError(errno.EPERM, 'pipe quota')) as sizing:
            result = self.run_case()
        self.assertEqual(result['status'], 'FAIL')
        self.assertIn('pipe quota', result['error'])
        self.assertEqual(result['pipe_bytes_requested'], 4096)
        self.assertEqual(result['pids'], {})
        self.assertEqual(result['commands'], {})
        sizing.assert_called_once()
        self.assertEqual(sizing.call_args.args[1:], (fcntl.F_SETPIPE_SZ, 4096))

    def test_separate_diagnostics(self):
        result = self.run_case(separate_stderr=True)
        self.assertEqual(result['status'], 'OK')
        self.assertTrue(result['stderr_separate'])
        for role in ('dut', 'ref'):
            self.assertNotIn('diagnostic-', (self.root / 'ok' / (role + '.log')).read_text())
            self.assertEqual((self.root / 'ok' / (role + '.stderr')).read_text(), 'diagnostic-' + role + '\n')

    def test_separate_diagnostics_failure(self):
        result = self.run_case('ref-fail', separate_stderr=True)
        self.assertEqual(result['status'], 'FAIL')
        self.assertEqual(result['returncodes']['ref'], 3)
        self.assertIn('diagnostic-ref', (self.root / 'ref-fail/ref.stderr').read_text())

    def test_failures(self):
        for mode in ('dut-fail', 'ref-fail', 'late', 'missing', 'mismatch', 'irq-mismatch',
                     'clock-mismatch', 'io-mismatch', 'plic-mismatch', 'rx-mismatch', 'uart-irq-mismatch', 'tx-mismatch',
                     'dma_reads-mismatch', 'dma_writes-mismatch', 'dma_bytes-mismatch', 'rng_inputs-mismatch', 'rng_irqs-mismatch',
                     'net_rx-mismatch', 'net_tx-mismatch', 'net_irqs-mismatch', 'net_rx_bytes-mismatch',
                     'net_tx_bytes-mismatch', 'net_rx_drops-mismatch',
                     'block_reads-mismatch', 'block_writes-mismatch', 'block_bytes-mismatch', 'block_irqs-mismatch',
                     'block_image_size-mismatch', 'block_pages-mismatch',
                     'prefixed-summary'):
            with self.subTest(mode=mode):
                result = self.run_case(mode)
                self.assertEqual(result['status'], 'FAIL')
                if mode in ('late', 'missing', 'mismatch'):
                    self.assertEqual(result['returncodes']['dut'], 0)

    def test_rng_requires_explicit_counters(self):
        result = supervise(self.endpoint, self.endpoint, self.endpoint, ['--diff-rng'], self.root / 'rng-counters',
                           environment=dict(os.environ, READY=str(self.root)))
        self.assertEqual(result['status'], 'FAIL')

    def test_net_requires_explicit_counters(self):
        result = supervise(self.endpoint, self.endpoint, self.endpoint, ['--diff-net'], self.root / 'net-counters',
                           environment=dict(os.environ, READY=str(self.root)))
        self.assertEqual(result['status'], 'FAIL')

    def test_block_requires_explicit_counters(self):
        result = supervise(self.endpoint, self.endpoint, self.endpoint, ['--diff-block'], self.root / 'block-counters',
                           environment=dict(os.environ, READY=str(self.root)))
        self.assertEqual(result['status'], 'FAIL')

    def test_timeout(self):
        popen = subprocess.Popen

        def launch(*args, **kwargs):
            return popen(*args, **kwargs, preexec_fn=lambda: signal.signal(signal.SIGTERM, signal.SIG_IGN))

        with patch('lib.stream.subprocess.Popen', side_effect=launch):
            result = self.run_case('hang', timeout=0.3)
        self.assertEqual(result['error'], 'timeout')
        self.assertEqual(len(result['returncodes']), 2)
        self.assertTrue(all(code == -signal.SIGKILL for code in result['returncodes'].values()))
        self.assertLess(result['elapsed_seconds'], 4)

    def test_cancel_during_startup(self):
        result = self.run_case(cancelled=lambda: True)
        self.assertEqual(result['error'], 'cancelled')
        self.assertEqual(result['status'], 'FAIL')
        self.assertEqual(len(result['returncodes']), 2)

    def test_backpressure_timeout(self):
        result = self.run_case('blocked', timeout=0.3)
        self.assertEqual(result['error'], 'timeout')
        self.assertLess(result['elapsed_seconds'], 4)

    def test_launch_failure(self):
        result = supervise(self.root / 'absent', self.endpoint, self.endpoint, [], self.root / 'launch',
                           environment=dict(os.environ, READY=str(self.root)))
        self.assertEqual(result['status'], 'FAIL')
        self.assertIsNotNone(result['returncodes']['ref'])

    def test_descendant_cleanup(self):
        self.assertEqual(self.run_case('descendant')['status'], 'OK')
        pid = int((self.root / 'descendant.pid').read_text())
        status = Path(f'/proc/{pid}/stat')
        deadline = time.monotonic() + 2
        while True:
            try:
                if status.read_text().split(')')[1].split()[0] == 'Z':
                    break
            except (FileNotFoundError, ProcessLookupError):
                break
            if time.monotonic() > deadline:
                self.fail('endpoint descendant survived cleanup')
            time.sleep(0.01)

    def test_refuses_overwrite(self):
        self.run_case()
        with self.assertRaises(FileExistsError):
            self.run_case()

    def test_invalid_options(self):
        for timeout in (0, -1, float('nan'), float('inf')):
            with self.assertRaises(ValueError):
                self.run_case(timeout=timeout)
        with self.assertRaises(ValueError):
            supervise(self.endpoint, self.endpoint, self.endpoint, ['--diff-record=x'], self.root / 'bad')
        for capacity in (0, 1024, 1048577):
            with self.assertRaises(ValueError):
                supervise(self.endpoint, self.endpoint, self.endpoint, [], self.root / 'bad', pipe_bytes=capacity)

    def test_cancel(self):
        for signum in (signal.SIGTERM, signal.SIGINT):
            output = self.root / str(signum)
            for role in ('dut', 'ref'):
                (self.root / role).unlink(missing_ok=True)
            command = [sys.executable, str(Path(__file__).resolve().parents[1] / 'check.py'), 'supervise',
                       '--nemu', str(self.endpoint), '--reference', str(self.endpoint),
                       '--replayer', str(self.endpoint), '--output', str(output)]
            process = subprocess.Popen(command, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                                       env=dict(os.environ, MODE='hang', READY=str(self.root)))
            try:
                deadline = time.monotonic() + 5
                while not all((self.root / role).exists() for role in ('dut', 'ref')):
                    if time.monotonic() > deadline:
                        self.fail('endpoints did not start')
                    time.sleep(0.01)
                process.send_signal(signum)
                process.communicate(timeout=5)
                self.assertEqual(process.returncode, 1)
                result = json.loads((output / 'result.json').read_text())
                self.assertEqual(result['error'], 'cancelled')
                for pid in result['pids'].values():
                    with self.assertRaises(ProcessLookupError):
                        os.kill(pid, 0)
            finally:
                if process.poll() is None:
                    process.kill()
                    process.communicate()


if __name__ == "__main__":
    unittest.main()
