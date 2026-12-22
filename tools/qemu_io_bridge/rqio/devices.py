"""MMIO device models shared by the built-in RQIO backend and unit tests."""

from __future__ import annotations

import mmap
import os
import struct
import time
from typing import Callable

from .protocol import DmaRequester


class _VirtioQueue:
    def __init__(self) -> None:
        self.num = 0
        self.ready = 0
        self.desc = 0
        self.driver = 0
        self.device = 0
        self.last_avail = 0
        self.used_idx = 0

    def push_used(self, head: int, length: int, dma: DmaRequester) -> None:
        qnum = self.num if self.num else 256
        slot = self.used_idx % qnum
        dma.dma_write(self.device + 4 + slot * 8, struct.pack("<II", head, length))
        self.used_idx = (self.used_idx + 1) & 0xFFFF
        dma.dma_write(self.device + 2, struct.pack("<H", self.used_idx))

    def read_chain(self, head: int, dma: DmaRequester) -> list[tuple[int, int, int]]:
        chain: list[tuple[int, int, int]] = []
        idx = head
        for _ in range(256):
            raw = dma.dma_read(self.desc + idx * 16, 16)
            addr, length, flags, nxt = struct.unpack("<QIHH", raw)
            chain.append((addr, length, flags))
            if not (flags & 1):
                break
            idx = nxt
        return chain


def _read_backing(buf: bytearray | mmap.mmap, offset: int, length: int) -> bytes:
    if offset >= len(buf):
        return b"\x00" * length
    end = min(len(buf), offset + length)
    chunk = bytes(buf[offset:end])
    return chunk + b"\x00" * (length - len(chunk))


def _write_backing(buf: bytearray | mmap.mmap, offset: int, data: bytes) -> bool:
    if offset + len(data) > len(buf):
        return False
    buf[offset:offset + len(data)] = data
    return True


class _VirtioMmioBase:
    """Shared OASIS VirtIO 1.2 Modern (VERSION=2) virtio-mmio register file."""

    MAGIC_VAL = 0x74726976
    VERSION_VAL = 2
    VENDOR_ID_VAL = 0x52415054
    DEVICE_ID_VAL = 0
    NUM_QUEUES = 1

    def __init__(self) -> None:
        self.reset()

    def reset(self) -> None:
        self.feat_sel = 0
        self.drv_sel = 0
        self.qsel = 0
        self.status = 0
        self.int_status = 0
        self.qs = [_VirtioQueue() for _ in range(self.NUM_QUEUES)]

    @property
    def q(self) -> _VirtioQueue:
        return self.qs[0]

    def irq_active(self) -> bool:
        return self.int_status != 0

    def _features(self, sel: int) -> int:
        return 0x0000_0003 if sel == 1 else 0

    def _read_config(self, offset: int, size: int) -> int:
        _ = (offset, size)
        return 0

    def _on_notify(self, qidx: int, dma: DmaRequester) -> None:
        _ = (qidx, dma)

    def access(
        self,
        offset: int,
        is_write: bool,
        wdata: int,
        dma: DmaRequester,
        size: int = 2,
    ) -> int:
        aligned = offset & ~3
        w32 = (wdata >> 32) & 0xFFFF_FFFF if (offset & 4) else (wdata & 0xFFFF_FFFF)
        valid_q = self.qsel < len(self.qs)
        cur_q = self.qs[self.qsel] if valid_q else None
        if not is_write:
            if offset >= 0x100:
                return self._read_config(offset, size)
            r32 = {
                0x000: self.MAGIC_VAL,
                0x004: self.VERSION_VAL,
                0x008: self.DEVICE_ID_VAL,
                0x00C: self.VENDOR_ID_VAL,
                0x010: self._features(self.feat_sel),
                0x034: 256 if valid_q else 0,
                0x044: cur_q.ready if cur_q is not None else 0,
                0x060: self.int_status,
                0x070: self.status,
            }.get(aligned, 0)
            return (r32 << 32) if (offset & 4) else r32

        if aligned == 0x014:
            self.feat_sel = w32
        elif aligned == 0x024:
            self.drv_sel = w32
        elif aligned == 0x030:
            self.qsel = w32
        elif aligned == 0x038 and cur_q is not None:
            cur_q.num = w32 & 0xFFFF
        elif aligned == 0x044 and cur_q is not None:
            cur_q.ready = w32 & 1
        elif aligned == 0x050:
            self._on_notify(w32, dma)
        elif aligned == 0x064:
            self.int_status &= ~w32
        elif aligned == 0x070:
            if w32 == 0:
                self.reset()
            else:
                self.status = w32 & 0xFF
        elif cur_q is not None and aligned in (0x080, 0x084, 0x090, 0x094, 0x0A0, 0x0A4):
            attr = {0x080: "desc", 0x090: "driver", 0x0A0: "device"}[aligned & ~4]
            cur = getattr(cur_q, attr)
            updated = (
                ((cur & 0xFFFF_FFFF) | (w32 << 32))
                if (aligned & 4)
                else ((cur & ~0xFFFF_FFFF) | w32)
            )
            setattr(cur_q, attr, updated)
        return 0


class VirtioRngMmio(_VirtioMmioBase):
    """OASIS VirtIO 1.2 Modern (VERSION=2, DEVICE_ID=4) virtio-mmio RNG."""

    DEVICE_ID_VAL = 4

    def __init__(self, entropy_fn: Callable[[int], bytes] = os.urandom) -> None:
        self.entropy_fn = entropy_fn
        super().__init__()

    def _on_notify(self, qidx: int, dma: DmaRequester) -> None:
        q = self.q
        if qidx != 0 or not q.ready or not (self.status & 4):
            return
        qnum = q.num if q.num else 256
        _, avail_idx = struct.unpack("<HH", dma.dma_read(q.driver, 4))
        while q.last_avail != avail_idx:
            slot = q.last_avail % qnum
            (head,) = struct.unpack("<H", dma.dma_read(q.driver + 4 + slot * 2, 2))
            q.last_avail = (q.last_avail + 1) & 0xFFFF
            written = 0
            for addr, length, flags in q.read_chain(head, dma):
                if (flags & 2) and length > 0:
                    payload = self.entropy_fn(length)
                    dma.dma_write(addr, payload)
                    written += len(payload)
            q.push_used(head, written, dma)
            self.int_status |= 1


class GoldfishRtcMmio:
    """Google Goldfish RTC (`google,goldfish-rtc`) MMIO register model."""

    def __init__(
        self,
        clock_ns: Callable[[], int] = time.monotonic_ns,
        initial_time_ns: int | None = None,
    ) -> None:
        self._clock_ns = clock_ns
        start_wall = time.time_ns() if initial_time_ns is None else initial_time_ns
        self.time_offset_ns = start_wall - self._clock_ns()
        self.time_high_latch = 0
        self.alarm_ns = 0
        self.alarm_armed = False
        self.irq_enabled = False
        self.irq_pending = False

    def now_ns(self) -> int:
        return (self._clock_ns() + self.time_offset_ns) & 0xFFFF_FFFF_FFFF_FFFF

    def _check_alarm(self) -> None:
        if self.alarm_armed and self.now_ns() >= self.alarm_ns:
            self.alarm_armed = False
            self.irq_pending = True

    def irq_active(self) -> bool:
        self._check_alarm()
        return self.irq_pending and self.irq_enabled

    def access(self, offset: int, is_write: bool, wdata: int) -> int:
        aligned = offset & ~3
        w32 = (wdata >> 32) & 0xFFFF_FFFF if (offset & 4) else (wdata & 0xFFFF_FFFF)
        self._check_alarm()

        if not is_write:
            if aligned == 0x00:
                now = self.now_ns()
                self.time_high_latch = (now >> 32) & 0xFFFF_FFFF
                r32 = now & 0xFFFF_FFFF
            elif aligned == 0x04:
                r32 = self.time_high_latch
            elif aligned == 0x08:
                r32 = self.alarm_ns & 0xFFFF_FFFF
            elif aligned == 0x0C:
                r32 = (self.alarm_ns >> 32) & 0xFFFF_FFFF
            elif aligned == 0x10:
                r32 = 1 if self.irq_enabled else 0
            elif aligned == 0x18:
                r32 = 1 if self.alarm_armed else 0
            else:
                r32 = 0
            return (r32 << 32) if (offset & 4) else r32

        if aligned == 0x00:
            cur = self.now_ns()
            new_time = (cur & ~0xFFFF_FFFF) | w32
            self.time_offset_ns = new_time - self._clock_ns()
        elif aligned == 0x04:
            cur = self.now_ns()
            new_time = (w32 << 32) | (cur & 0xFFFF_FFFF)
            self.time_offset_ns = new_time - self._clock_ns()
        elif aligned == 0x08:
            self.alarm_ns = (self.alarm_ns & ~0xFFFF_FFFF) | w32
            self.alarm_armed = True
            self._check_alarm()
        elif aligned == 0x0C:
            self.alarm_ns = (self.alarm_ns & 0xFFFF_FFFF) | (w32 << 32)
        elif aligned == 0x10:
            self.irq_enabled = bool(w32 & 1)
        elif aligned == 0x14:
            self.alarm_armed = False
        elif aligned == 0x1C:
            self.irq_pending = False
        return 0


class VirtioBlkDevice(_VirtioMmioBase):
    """One modern virtio-mmio block transport and its private split queue."""

    DEVICE_ID_VAL = 2

    def __init__(
        self,
        disk: bytearray | mmap.mmap,
        serial: bytes,
        read_only: bool = False,
    ) -> None:
        self.disk = disk
        self.serial = serial.ljust(20, b"\0")
        self.read_only = read_only
        self.trace = False
        super().__init__()

    def _features(self, sel: int) -> int:
        # SIZE_MAX, SEG_MAX, RO and FLUSH. Persistent writes use a shared mmap.
        return {0: 6 | (int(self.read_only) << 5) | (1 << 9), 1: 3}.get(sel, 0)

    def _read_config(self, offset: int, size: int) -> int:
        sectors = len(self.disk) // 512
        cfg = struct.pack("<QII", sectors, 0x100000, 128)
        rel = offset - 0x100
        chunk = cfg[rel:rel + (1 << size)].ljust(8, b"\x00")
        val = struct.unpack("<Q", chunk[:8])[0]
        return val << ((offset & 7) * 8) if size < 3 else val

    def _on_notify(self, qidx: int, dma: DmaRequester) -> None:
        q = self.q
        if qidx != 0 or not q.ready or not (self.status & 4):
            return
        qnum = q.num if q.num else 256
        _, avail_idx = struct.unpack("<HH", dma.dma_read(q.driver, 4))
        if q.last_avail == avail_idx:
            return
        while q.last_avail != avail_idx:
            slot = q.last_avail % qnum
            (head,) = struct.unpack("<H", dma.dma_read(q.driver + 4 + slot * 2, 2))
            q.last_avail = (q.last_avail + 1) & 0xFFFF
            chain = q.read_chain(head, dma)
            if len(chain) < 2:
                continue
            req_type, _rsvd, sector = struct.unpack("<IIQ", dma.dma_read(chain[0][0], 16))
            status_addr = chain[-1][0]
            status = 0
            used_len = 1
            byte_off = sector * 512
            segments = chain[1:-1]
            if self.trace:
                size = sum(length for _, length, _ in segments)
                print(f"{time.time():.6f} op={req_type} lba={sector} bytes={size}", flush=True)
            if req_type in (0, 1) and (
                (req_type == 1 and self.read_only)
                or byte_off + sum(length for _, length, _ in segments) > len(self.disk)
                or any(bool(flags & 2) != (req_type == 0) for _, _, flags in segments)
            ):
                status = 1  # VIRTIO_BLK_S_IOERR, before modifying any sector
            elif req_type == 0:  # VIRTIO_BLK_T_IN
                for addr, length, _flags in segments:
                    dma.dma_write(addr, _read_backing(self.disk, byte_off, length))
                    byte_off += length
                    used_len += length
            elif req_type == 1:  # VIRTIO_BLK_T_OUT
                for addr, length, _flags in segments:
                    self.disk[byte_off:byte_off + length] = dma.dma_read(addr, length)
                    byte_off += length
            elif req_type == 8:  # VIRTIO_BLK_T_GET_ID
                if len(chain) >= 3 and (chain[1][2] & 2):
                    dev_id = self.serial[:chain[1][1]]
                    dma.dma_write(chain[1][0], dev_id)
                    used_len += len(dev_id)
            elif req_type == 4:  # VIRTIO_BLK_T_FLUSH
                if isinstance(self.disk, mmap.mmap) and not self.read_only:
                    try:
                        self.disk.flush()
                    except OSError:
                        status = 1
            else:
                status = 2
            dma.dma_write(status_addr, bytes([status]))
            q.push_used(head, used_len, dma)
        if not (int.from_bytes(dma.dma_read(q.driver, 2), "little") & 1):
            self.int_status |= 1


class VirtioNetDevice(_VirtioMmioBase):
    """Built-in loopback/ARP+ICMP OASIS VirtIO 1.2 Modern virtio-mmio NIC."""

    DEVICE_ID_VAL = 1
    NUM_QUEUES = 2

    def __init__(self, mac: bytes = bytes([0x02, 0x52, 0x41, 0x50, 0x05, 0x02])) -> None:
        self.mac = mac
        self.rx_pending: list[bytes] = []
        super().__init__()

    def _features(self, sel: int) -> int:
        if sel == 0:
            return (1 << 5) | (1 << 16)
        return 3 if sel == 1 else 0

    def _read_config(self, offset: int, size: int) -> int:
        _ = size
        if offset >= 0x108:
            return 0
        cfg = self.mac + struct.pack("<H", 1)
        base = offset & ~7
        word = bytearray(8)
        for b in range(8):
            if 0x100 <= base + b < 0x108:
                word[b] = cfg[base + b - 0x100]
        return struct.unpack("<Q", bytes(word))[0]

    @staticmethod
    def _synthesize_reply(frame: bytes) -> bytes | None:
        if len(frame) < 14:
            return None
        src_mac = frame[6:12]
        gw_mac = b"\x52\x55\x0a\x00\x02\x02"
        etype = struct.unpack(">H", frame[12:14])[0]
        if etype == 0x0806 and len(frame) >= 42:
            htype, ptype, _hlen, _plen, oper = struct.unpack(">HHBBH", frame[14:22])
            if oper == 1 and htype == 1 and ptype == 0x0800:
                sha, spa, tpa = frame[22:28], frame[28:32], frame[38:42]
                arp_reply = (
                    struct.pack(">HHBBH", 1, 0x0800, 6, 4, 2) + gw_mac + tpa + sha + spa
                )
                return src_mac + gw_mac + b"\x08\x06" + arp_reply
        if etype == 0x0800 and len(frame) >= 42:
            ip = bytearray(frame[14:])
            ihl = (ip[0] & 0x0F) * 4
            if ihl >= 20 and ip[9] == 1 and len(ip) >= ihl + 8 and ip[ihl] == 8:
                ip[12:16], ip[16:20] = bytes(ip[16:20]), bytes(ip[12:16])
                ip[10:12] = b"\x00\x00"
                csum = sum((ip[i] << 8) | ip[i + 1] for i in range(0, ihl, 2))
                while csum >> 16:
                    csum = (csum & 0xFFFF) + (csum >> 16)
                struct.pack_into(">H", ip, 10, (~csum) & 0xFFFF)
                old_ic = struct.unpack_from(">H", ip, ihl + 2)[0]
                ip[ihl] = 0
                new_ic = old_ic + 0x0800
                new_ic = (new_ic & 0xFFFF) + (new_ic >> 16)
                struct.pack_into(">H", ip, ihl + 2, new_ic & 0xFFFF)
                return src_mac + gw_mac + b"\x08\x00" + bytes(ip)
        return None

    def _deliver_rx(self, dma: DmaRequester) -> None:
        q = self.qs[0]
        if not q.ready or not (self.status & 4) or not self.rx_pending:
            return
        qnum = q.num if q.num else 256
        _, avail_idx = struct.unpack("<HH", dma.dma_read(q.driver, 4))
        while self.rx_pending and q.last_avail != avail_idx:
            payload = b"\x00" * 10 + struct.pack("<H", 1) + self.rx_pending.pop(0)
            slot = q.last_avail % qnum
            (head,) = struct.unpack("<H", dma.dma_read(q.driver + 4 + slot * 2, 2))
            q.last_avail = (q.last_avail + 1) & 0xFFFF
            pos = 0
            for addr, length, flags in q.read_chain(head, dma):
                if not (flags & 2) or pos >= len(payload):
                    break
                take = min(length, len(payload) - pos)
                dma.dma_write(addr, payload[pos:pos + take])
                pos += take
            q.push_used(head, pos, dma)
            self.int_status |= 1

    def _process_tx(self, dma: DmaRequester) -> None:
        q = self.qs[1]
        if not q.ready or not (self.status & 4):
            return
        qnum = q.num if q.num else 256
        _, avail_idx = struct.unpack("<HH", dma.dma_read(q.driver, 4))
        while q.last_avail != avail_idx:
            slot = q.last_avail % qnum
            (head,) = struct.unpack("<H", dma.dma_read(q.driver + 4 + slot * 2, 2))
            q.last_avail = (q.last_avail + 1) & 0xFFFF
            raw = bytearray()
            for addr, length, _flags in q.read_chain(head, dma):
                raw.extend(dma.dma_read(addr, length))
            q.push_used(head, 0, dma)
            self.int_status |= 1
            if len(raw) > 12:
                reply = self._synthesize_reply(bytes(raw[12:]))
                if reply is not None:
                    self.rx_pending.append(reply)
        self._deliver_rx(dma)

    def _on_notify(self, qidx: int, dma: DmaRequester) -> None:
        if qidx == 1:
            self._process_tx(dma)
        elif qidx == 0:
            self._deliver_rx(dma)
