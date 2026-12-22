"""Built-in deterministic RQIO backend (VirtIO, Goldfish RTC, SDHCI, PCIe/NVMe 1.4)."""

from __future__ import annotations

import fcntl
import mmap
from pathlib import Path
import struct

from .devices import (
    GoldfishRtcMmio,
    VirtioBlkDevice,
    VirtioNetDevice,
    VirtioRngMmio,
    _read_backing,
    _write_backing,
)
from .protocol import (
    BLK0_BASE,
    BLK1_BASE,
    BLK1_IRQ,
    MMIO_SLOT_SIZE,
    DmaRequester,
)


class BuiltinBackend:
    """Standards-compliant VirtIO-Blk/Net/RNG, Goldfish RTC, SDHCI, and PCIe + NVMe 1.4."""

    def _open_backing(
        self,
        path: Path | None,
        default_bytes: int,
        snapshot: bool,
        read_only: bool = False,
    ) -> bytearray | mmap.mmap:
        if path is None:
            return bytearray(default_bytes)
        size = path.stat().st_size
        if size == 0:
            return bytearray(default_bytes)
        fh = path.open("rb" if snapshot or read_only else "r+b")
        try:
            mode = fcntl.LOCK_SH if snapshot or read_only else fcntl.LOCK_EX
            fcntl.flock(fh, mode | fcntl.LOCK_NB)
            if fh.read(4) == b"QFI\xfb":
                raise ValueError(f"{path} is qcow2. Convert to a separate raw disk first.")
        except (OSError, ValueError):
            fh.close()
            raise
        self._open_files.append(fh)
        acc = (
            mmap.ACCESS_READ
            if read_only
            else mmap.ACCESS_COPY
            if snapshot
            else mmap.ACCESS_WRITE
        )
        mm = mmap.mmap(fh.fileno(), 0, access=acc)
        self._open_mmaps.append(mm)
        return mm

    def __init__(
        self,
        disk_path: Path | None = None,
        sdhci_path: Path | None = None,
        nvme_path: Path | None = None,
        blk_irq: int = 3,
        net_irq: int = 2,
        sdhci_irq: int = 4,
        rng_irq: int = 5,
        rtc_irq: int = 6,
        nvme_irq: int = 11,
        snapshot: bool = False,
        *,
        blk1_path: Path | None = None,
        blk1_ro: bool = False,
    ) -> None:
        self._open_files: list[object] = []
        self._open_mmaps: list[mmap.mmap] = []
        self.disk = self._open_backing(disk_path, 4 * 1024 * 1024, snapshot)
        self.sd = self._open_backing(sdhci_path, 4 * 1024 * 1024, snapshot)
        self.nvme = self._open_backing(nvme_path, 8 * 1024 * 1024, snapshot)
        self.blk_irq = blk_irq
        self.net_irq = net_irq
        self.sdhci_irq = sdhci_irq
        self.rng_irq = rng_irq
        self.rtc_irq = rtc_irq
        self.nvme_irq = nvme_irq

        # VirtIO-RNG (0x1000_3000) & Goldfish RTC (0x0010_1000)
        self.virtio_rng = VirtioRngMmio()
        self.goldfish_rtc = GoldfishRtcMmio()

        self.virtio_blk0 = VirtioBlkDevice(self.disk, b"raptor-virtio-blk")
        self.virtio_blk1 = None
        if blk1_path is not None:
            backing = self._open_backing(blk1_path, 0, snapshot, read_only=blk1_ro)
            self.virtio_blk1 = VirtioBlkDevice(backing, b"raptor-virtio-blk1", blk1_ro)

        # VirtIO-Net (0x1000_2000)
        self.virtio_net = VirtioNetDevice()

        # Platform SDHCI v3.00 (0x4200_0000)
        self.sdhci_regs = bytearray(0x100)
        self._reset_sdhci()
        self.sd_app_cmd = False

        # PCIe ECAM (0x4100_0000) + NVMe 1.4 (BAR0 default 0x5000_0000)
        self.nvme_bar0 = 0x5000_0000
        self.nvme_bar0_probe = False
        self.pci_cmd = 0x0006
        self.pci_int_line = nvme_irq
        self.nvme_cc = 0
        self.nvme_csts = 0
        self.nvme_intms = 0
        self.nvme_aqa = 0
        self.nvme_asq = 0
        self.nvme_acq = 0
        self.nvme_int_active = False
        # Queue state: qid -> dict(addr, size, head/tail, ...)
        self.nvme_sqs: dict[int, dict[str, int]] = {}
        self.nvme_cqs: dict[int, dict[str, int]] = {}

    def _reset_sdhci(self) -> None:
        self.sdhci_regs[:] = b"\x00" * 0x100
        struct.pack_into("<I", self.sdhci_regs, 0x24, 0x01FF_0000)  # card inserted + stable
        struct.pack_into("<I", self.sdhci_regs, 0x40, 0x05E8_34B4)  # ADMA2 + SDMA + HS + 3.3V
        struct.pack_into("<H", self.sdhci_regs, 0xFC, 0x0002)       # SDHCI Spec v3.00

    def irq_mask(self) -> int:
        mask = 0
        if self.virtio_blk0.int_status:
            mask |= 1 << self.blk_irq
        if self.virtio_blk1 and self.virtio_blk1.int_status:
            mask |= 1 << BLK1_IRQ
        if self.virtio_net.irq_active():
            mask |= 1 << self.net_irq
        sd_stat = struct.unpack_from("<I", self.sdhci_regs, 0x30)[0]
        sd_sig = struct.unpack_from("<I", self.sdhci_regs, 0x38)[0]
        if sd_stat & sd_sig:
            mask |= 1 << self.sdhci_irq
        if self.virtio_rng.irq_active():
            mask |= 1 << self.rng_irq
        if self.goldfish_rtc.irq_active():
            mask |= 1 << self.rtc_irq
        if self.nvme_int_active and (self.nvme_intms & 1) == 0 and (self.pci_cmd & 0x400) == 0:
            mask |= 1 << self.nvme_irq
        return mask

    def _synthesize_net_reply(self, frame: bytes) -> bytes | None:
        return self.virtio_net._synthesize_reply(frame)

    def _sdhci_dma_transfer(
        self,
        is_write_card: bool,
        disk_off: int,
        total_bytes: int,
        dma: DmaRequester,
    ) -> None:
        host_ctrl = self.sdhci_regs[0x28]
        dma_sel = (host_ctrl >> 3) & 3
        if dma_sel >= 2:  # ADMA2 (32-bit or 64-bit descriptor table at 0x58)
            desc_addr = struct.unpack_from("<Q", self.sdhci_regs, 0x58)[0]
            rem = total_bytes
            cur_off = disk_off
            for _ in range(1024):
                if rem <= 0:
                    break
                entry = dma.dma_read(desc_addr, 8)
                attr, length, paddr32 = struct.unpack("<HHI", entry)
                if not (attr & 1):  # Valid bit
                    break
                seg_len = 65536 if length == 0 else length
                act = (attr >> 4) & 3
                if act == 2:  # Tran
                    take = min(seg_len, rem)
                    if is_write_card:
                        _write_backing(self.sd, cur_off, dma.dma_read(paddr32, take))
                    else:
                        dma.dma_write(paddr32, _read_backing(self.sd, cur_off, take))
                    cur_off += take
                    rem -= take
                elif act == 3:  # Link
                    desc_addr = paddr32
                    continue
                if attr & 2:  # End
                    break
                desc_addr += 8
        else:  # SDMA (address at 0x00)
            sdma_addr = struct.unpack_from("<I", self.sdhci_regs, 0x00)[0]
            if is_write_card:
                _write_backing(self.sd, disk_off, dma.dma_read(sdma_addr, total_bytes))
            else:
                dma.dma_write(sdma_addr, _read_backing(self.sd, disk_off, total_bytes))
            struct.pack_into(
                "<I", self.sdhci_regs, 0x00, (sdma_addr + total_bytes) & 0xFFFF_FFFF
            )

    def _handle_sdhci(
        self,
        offset: int,
        is_write: bool,
        wstrb: int,
        wdata: int,
        dma: DmaRequester,
    ) -> int:
        base = offset & ~7
        if not is_write:
            word = bytearray(8)
            for b in range(8):
                if base + b < 0x100:
                    word[b] = self.sdhci_regs[base + b]
            return struct.unpack("<Q", bytes(word))[0]

        cmd_triggered = False
        int_clear = 0
        for b in range(8):
            if not (wstrb & (1 << b)):
                continue
            reg = base + b
            if reg >= 0x100:
                continue
            val = (wdata >> (8 * b)) & 0xFF
            if 0x30 <= reg < 0x34:
                int_clear |= val << ((reg - 0x30) * 8)
                continue
            if reg == 0x2F and (val & 1):
                self._reset_sdhci()
                continue
            self.sdhci_regs[reg] = val
            if reg == 0x2C and (val & 1):
                self.sdhci_regs[0x2C] |= 0x02  # Internal Clock Stable
            if reg == 0x0F:
                cmd_triggered = True

        if int_clear:
            cur = struct.unpack_from("<I", self.sdhci_regs, 0x30)[0]
            struct.pack_into("<I", self.sdhci_regs, 0x30, cur & ~int_clear)

        if cmd_triggered:
            xfer_cmd = struct.unpack_from("<I", self.sdhci_regs, 0x0C)[0]
            cmd_idx = (xfer_cmd >> 24) & 0x3F
            arg = struct.unpack_from("<I", self.sdhci_regs, 0x08)[0]
            blk_size = struct.unpack_from("<H", self.sdhci_regs, 0x04)[0] & 0x0FFF
            if blk_size == 0:
                blk_size = 512
            blk_cnt = struct.unpack_from("<H", self.sdhci_regs, 0x06)[0]
            if not (xfer_cmd & 2) or blk_cnt == 0:
                blk_cnt = 1
            irq_bits = 0x0000_0001  # Command Complete

            if self.sd_app_cmd:
                self.sd_app_cmd = False
                if cmd_idx == 41:
                    struct.pack_into("<I", self.sdhci_regs, 0x10, 0xC0FF_8000)  # Ready + SDHC
                elif cmd_idx == 51:  # SCR (8 bytes via DMA)
                    scr = bytes([0x02, 0x35, 0x80, 0x00, 0x00, 0x00, 0x00, 0x00])
                    if xfer_cmd & 1:
                        sdma = struct.unpack_from("<I", self.sdhci_regs, 0x00)[0]
                        dma.dma_write(sdma, scr)
                        irq_bits |= 0x0000_0002
                else:
                    struct.pack_into("<I", self.sdhci_regs, 0x10, 0x0000_0920)
            else:
                if cmd_idx == 0:
                    struct.pack_into("<I", self.sdhci_regs, 0x10, 0)
                elif cmd_idx == 2:
                    struct.pack_into(
                        "<IIII", self.sdhci_regs, 0x10,
                        0x12345678, 0x52505430, 0x00415052, 0x00015241,
                    )
                elif cmd_idx == 3:
                    struct.pack_into("<I", self.sdhci_regs, 0x10, 0x0001_0500)
                elif cmd_idx == 8:
                    struct.pack_into("<I", self.sdhci_regs, 0x10, arg)
                elif cmd_idx == 9:
                    c_size = max(1, (len(self.sd) // (512 * 1024)) - 1)
                    struct.pack_into(
                        "<IIII", self.sdhci_regs, 0x10,
                        0x0A404000, ((c_size & 0xFFFF) << 16) | 0x7FFF,
                        0x5B590000 | ((c_size >> 16) & 0x3F), 0x400E0032,
                    )
                elif cmd_idx == 55:
                    self.sd_app_cmd = True
                    struct.pack_into("<I", self.sdhci_regs, 0x10, 0x0000_0920)
                elif cmd_idx in (17, 18):
                    disk_off = arg * 512
                    count = 1 if cmd_idx == 17 else blk_cnt
                    self._sdhci_dma_transfer(False, disk_off, count * blk_size, dma)
                    struct.pack_into("<I", self.sdhci_regs, 0x10, 0x0000_0900)
                    irq_bits |= 0x0000_0002  # Transfer Complete
                elif cmd_idx in (24, 25):
                    disk_off = arg * 512
                    count = 1 if cmd_idx == 24 else blk_cnt
                    self._sdhci_dma_transfer(True, disk_off, count * blk_size, dma)
                    struct.pack_into("<I", self.sdhci_regs, 0x10, 0x0000_0900)
                    irq_bits |= 0x0000_0002  # Transfer Complete
                else:
                    struct.pack_into("<I", self.sdhci_regs, 0x10, 0x0000_0900)

            en = struct.unpack_from("<I", self.sdhci_regs, 0x34)[0]
            if en == 0:
                en = 0xFFFF_FFFF
            cur = struct.unpack_from("<I", self.sdhci_regs, 0x30)[0]
            struct.pack_into("<I", self.sdhci_regs, 0x30, cur | (irq_bits & en))
        return 0

    def _nvme_prp_rw(
        self,
        prp1: int,
        prp2: int,
        length: int,
        is_write_host: bool,
        data: bytes,
        dma: DmaRequester,
    ) -> bytes:
        """Read (`is_write_host=False`) or write (`is_write_host=True`) via NVMe PRP1/PRP2."""
        page_size = 4096
        first_chunk = min(length, page_size - (prp1 & (page_size - 1)))
        segs: list[tuple[int, int]] = [(prp1, first_chunk)]
        rem = length - first_chunk
        if rem > 0:
            if rem <= page_size:
                segs.append((prp2, rem))
            else:
                list_addr = prp2
                while rem > 0:
                    (page_pa,) = struct.unpack("<Q", dma.dma_read(list_addr, 8))
                    take = min(page_size, rem)
                    segs.append((page_pa, take))
                    rem -= take
                    list_addr += 8
        if is_write_host:
            pos = 0
            for pa, sz in segs:
                dma.dma_write(pa, data[pos:pos + sz])
                pos += sz
            return b""
        out = bytearray()
        for pa, sz in segs:
            out.extend(dma.dma_read(pa, sz))
        return bytes(out)

    def _nvme_post_cqe(
        self,
        cqid: int,
        sqid: int,
        sq_head: int,
        cid: int,
        result: int,
        status: int,
        dma: DmaRequester,
    ) -> None:
        cq = self.nvme_cqs.get(cqid)
        if cq is None:
            return
        phase = cq["phase"] & 1
        cqe = struct.pack(
            "<IIHH HH",
            result & 0xFFFF_FFFF,
            0,
            sq_head & 0xFFFF,
            sqid & 0xFFFF,
            cid & 0xFFFF,
            ((status & 0x7FFF) << 1) | phase,
        )
        dma.dma_write(cq["addr"] + cq["tail"] * 16, cqe)
        cq["tail"] += 1
        if cq["tail"] >= cq["size"]:
            cq["tail"] = 0
            cq["phase"] ^= 1
        if cq["irq_en"]:
            self.nvme_int_active = True

    def _nvme_process_sq(self, sqid: int, new_tail: int, dma: DmaRequester) -> None:
        sq = self.nvme_sqs.get(sqid)
        if sq is None:
            return
        while sq["head"] != new_tail:
            cmd = dma.dma_read(sq["addr"] + sq["head"] * 64, 64)
            sq["head"] = (sq["head"] + 1) % sq["size"]
            cdw0, nsid, _r1, _mptr, prp1, prp2, cdw10, cdw11, cdw12 = struct.unpack_from(
                "<IIQQQQIII", cmd, 0
            )
            opc = cdw0 & 0xFF
            cid = (cdw0 >> 16) & 0xFFFF
            result = 0
            status = 0

            if sqid == 0:  # Admin Queue
                if opc == 0x0C:  # Async Event Request: leave pending without error
                    continue
                if opc == 0x06:  # Identify
                    cns = cdw10 & 0xFF
                    buf = bytearray(4096)
                    if cns == 0x01:  # Identify Controller
                        struct.pack_into("<HH", buf, 0, 0x1B36, 0x1B36)
                        buf[4:24] = b"RAPTORNVME0000000001"
                        buf[24:64] = b"Raptor RVA23 NVMe Controller            "
                        buf[64:72] = b"1.4     "
                        buf[77] = 8  # MDTS = 2^8 * 4KiB = 1 MiB
                        struct.pack_into("<I", buf, 80, 0x0001_0400)  # VS 1.4
                        buf[512] = 0x66  # SQES min=64B max=64B
                        buf[513] = 0x44  # CQES min=16B max=16B
                        struct.pack_into("<I", buf, 516, 1)  # NN = 1 namespace
                        buf[524] = 1  # VWC present
                    elif cns == 0x00 and nsid == 1:  # Identify Namespace 1
                        blocks = len(self.nvme) // 512
                        struct.pack_into("<QQQ", buf, 0, blocks, blocks, blocks)
                        buf[26] = 0  # FLBAS = format 0
                        struct.pack_into("<I", buf, 128, 0x0009_0000)  # LBADS = 9 (512B)
                    elif cns == 0x02:  # Active Namespace ID list
                        struct.pack_into("<I", buf, 0, 1)
                    elif cns == 0x03 and nsid == 1:  # Namespace Identification Descriptor
                        buf[0] = 3  # UUID type
                        buf[1] = 16
                        buf[4:20] = b"RAPTOR-NVME-NS01"
                    self._nvme_prp_rw(prp1, prp2, 4096, True, bytes(buf), dma)
                elif opc == 0x05:  # Create I/O Completion Queue
                    cqid = cdw10 & 0xFFFF
                    qsize = ((cdw10 >> 16) & 0xFFFF) + 1
                    irq_en = (cdw11 >> 1) & 1
                    self.nvme_cqs[cqid] = {
                        "addr": prp1, "size": qsize, "tail": 0, "phase": 1, "irq_en": irq_en,
                    }
                elif opc == 0x01:  # Create I/O Submission Queue
                    iosqid = cdw10 & 0xFFFF
                    qsize = ((cdw10 >> 16) & 0xFFFF) + 1
                    cqid = (cdw11 >> 16) & 0xFFFF
                    self.nvme_sqs[iosqid] = {
                        "addr": prp1, "size": qsize, "head": 0, "cqid": cqid,
                    }
                elif opc == 0x00:  # Delete I/O SQ
                    self.nvme_sqs.pop(cdw10 & 0xFFFF, None)
                elif opc == 0x04:  # Delete I/O CQ
                    self.nvme_cqs.pop(cdw10 & 0xFFFF, None)
                elif opc == 0x09:  # Set Features
                    fid = cdw10 & 0xFF
                    if fid == 0x07:  # Number of Queues (0-based -> allow 8 SQs / 8 CQs)
                        result = (7 << 16) | 7
                elif opc == 0x0A:  # Get Features
                    fid = cdw10 & 0xFF
                    if fid == 0x07:
                        result = (7 << 16) | 7
                self._nvme_post_cqe(0, 0, sq["head"], cid, result, status, dma)
            else:  # I/O Queue
                slba = cdw10 | (cdw11 << 32)
                nlb = (cdw12 & 0xFFFF) + 1
                nbytes = nlb * 512
                byte_off = slba * 512
                if opc == 0x02:  # Read
                    payload = _read_backing(self.nvme, byte_off, nbytes)
                    self._nvme_prp_rw(prp1, prp2, nbytes, True, payload, dma)
                elif opc == 0x01:  # Write
                    payload = self._nvme_prp_rw(prp1, prp2, nbytes, False, b"", dma)
                    if not _write_backing(self.nvme, byte_off, payload):
                        status = 0x0280
                elif opc == 0x08:  # Write Zeroes
                    _write_backing(self.nvme, byte_off, b"\x00" * nbytes)
                elif opc not in (0x00, 0x09):  # Flush / Dataset Management
                    status = 0x0001
                self._nvme_post_cqe(sq["cqid"], sqid, sq["head"], cid, result, status, dma)

    def _handle_pcie_ecam(self, offset: int, is_write: bool, wstrb: int, wdata: int) -> int:
        bus = (offset >> 20) & 0xFF
        dev = (offset >> 15) & 0x1F
        fn = (offset >> 12) & 0x07
        reg = offset & 0xFFF
        if bus != 0 or dev != 1 or fn != 0:
            return 0xFFFF_FFFF_FFFF_FFFF if not is_write else 0

        cfg = bytearray(256)
        struct.pack_into("<HH", cfg, 0x00, 0x1B36, 0x0010)  # Red Hat / QEMU NVMe
        struct.pack_into("<HH", cfg, 0x04, self.pci_cmd, 0x0010)
        struct.pack_into("<I", cfg, 0x08, 0x0108_0202)  # Class 0x010802 = NVM Express
        bar0_val = 0xFFFF_C000 if self.nvme_bar0_probe else (self.nvme_bar0 & 0xFFFF_C000)
        struct.pack_into("<I", cfg, 0x10, bar0_val)  # 32-bit Mem BAR0 (16 KiB)
        struct.pack_into("<HH", cfg, 0x2C, 0x1AF4, 0x1100)
        cfg[0x3C] = self.pci_int_line & 0xFF
        cfg[0x3D] = 1  # INTA

        base = reg & ~7
        if not is_write:
            word = bytearray(8)
            for b in range(8):
                if base + b < len(cfg):
                    word[b] = cfg[base + b]
            return struct.unpack("<Q", bytes(word))[0]

        for b in range(8):
            if not (wstrb & (1 << b)):
                continue
            r = base + b
            val = (wdata >> (8 * b)) & 0xFF
            if r == 0x04:
                self.pci_cmd = (self.pci_cmd & 0xFF00) | val
            elif r == 0x05:
                self.pci_cmd = (self.pci_cmd & 0x00FF) | (val << 8)
            elif r == 0x3C:
                self.pci_int_line = val

        # Check 32-bit write to BAR0 (0x10..0x13)
        if base == 0x10 and (wstrb & 0x0F) == 0x0F:
            w32 = wdata & 0xFFFF_FFFF
            if w32 == 0xFFFF_FFFF:
                self.nvme_bar0_probe = True
            else:
                self.nvme_bar0_probe = False
                if (w32 & 0xFFFF_C000) != 0:
                    self.nvme_bar0 = w32 & 0xFFFF_C000
        return 0

    def _handle_nvme_mmio(
        self,
        offset: int,
        is_write: bool,
        wstrb: int,
        wdata: int,
        dma: DmaRequester,
    ) -> int:
        base = offset & ~7
        # MQES=255, CQR=1, TO=15, CSS=NVM
        cap = 0x00FF | (1 << 16) | (15 << 24) | (1 << 37)
        if not is_write:
            regs64 = {
                0x0000: cap,
                0x0008: 0x0001_0400 | (self.nvme_intms << 32),
                0x0010: self.nvme_intms | (self.nvme_cc << 32),
                0x0018: self.nvme_csts << 32,
                0x0020: self.nvme_aqa << 32,
                0x0028: self.nvme_asq,
                0x0030: self.nvme_acq,
            }
            return regs64.get(base, 0)

        for half in (0, 1):
            sub_mask = (wstrb >> (half * 4)) & 0xF
            if not sub_mask:
                continue
            reg32 = base + half * 4
            val32 = (wdata >> (half * 32)) & 0xFFFF_FFFF
            if reg32 == 0x000C:  # INTMS
                self.nvme_intms |= val32
            elif reg32 == 0x0010:  # INTMC
                self.nvme_intms &= ~val32
            elif reg32 == 0x0014:  # CC
                was_en = self.nvme_cc & 1
                self.nvme_cc = val32
                if (val32 & 1) and not was_en:
                    self.nvme_csts = 1  # RDY = 1
                    asqs = (self.nvme_aqa & 0x0FFF) + 1
                    acqs = ((self.nvme_aqa >> 16) & 0x0FFF) + 1
                    self.nvme_cqs = {
                        0: {
                            "addr": self.nvme_acq,
                            "size": acqs,
                            "tail": 0,
                            "phase": 1,
                            "irq_en": 1,
                        }
                    }
                    self.nvme_sqs = {
                        0: {"addr": self.nvme_asq, "size": asqs, "head": 0, "cqid": 0}
                    }
                elif not (val32 & 1):
                    self.nvme_csts = 0
                    self.nvme_int_active = False
                if ((val32 >> 14) & 3) != 0:  # SHN shutdown notification
                    self.nvme_csts = (self.nvme_csts & ~0xC) | (2 << 2)
            elif reg32 == 0x0024:
                self.nvme_aqa = val32
            elif reg32 == 0x0028:
                self.nvme_asq = (self.nvme_asq & ~0xFFFF_FFFF) | val32
            elif reg32 == 0x002C:
                self.nvme_asq = (self.nvme_asq & 0xFFFF_FFFF) | (val32 << 32)
            elif reg32 == 0x0030:
                self.nvme_acq = (self.nvme_acq & ~0xFFFF_FFFF) | val32
            elif reg32 == 0x0034:
                self.nvme_acq = (self.nvme_acq & 0xFFFF_FFFF) | (val32 << 32)
            elif reg32 >= 0x1000:
                db_idx = (reg32 - 0x1000) >> 2
                qid = db_idx >> 1
                is_cq = db_idx & 1
                if not is_cq:
                    self._nvme_process_sq(qid, val32 & 0xFFFF, dma)
                else:
                    cq = self.nvme_cqs.get(qid)
                    if cq is not None and (val32 & 0xFFFF) == cq["tail"]:
                        self.nvme_int_active = False
        return 0

    def mmio_access(
        self,
        addr: int,
        size: int,
        is_write: bool,
        wstrb: int,
        wdata: int,
        dma: DmaRequester,
    ) -> tuple[int, int]:
        if (addr & ~0xFFF) in (0x0010_1000, 0x1000_9000):
            val = self.goldfish_rtc.access(addr & 0xFFF, is_write, wdata)
            return 0, val
        if BLK0_BASE <= addr < BLK0_BASE + MMIO_SLOT_SIZE:
            val = self.virtio_blk0.access(addr - BLK0_BASE, is_write, wdata, dma, size=size)
            return 0, val
        if 0x1000_2000 <= addr < 0x1000_3000:
            val = self.virtio_net.access(addr - 0x1000_2000, is_write, wdata, dma, size=size)
            return 0, val
        if 0x1000_3000 <= addr < 0x1000_4000:
            val = self.virtio_rng.access(addr - 0x1000_3000, is_write, wdata, dma)
            return 0, val
        if BLK1_BASE <= addr < BLK1_BASE + MMIO_SLOT_SIZE:
            if self.virtio_blk1 is None:  # Empty virtio-mmio transport, DeviceID = 0
                return 0, {0: 0x74726976, 4: 2 << 32}.get(addr - BLK1_BASE, 0)
            return 0, self.virtio_blk1.access(
                addr - BLK1_BASE, is_write, wdata, dma, size=size
            )
        if 0x1000_5000 <= addr < 0x1000_9000:
            return 0, 0
        if 0x4200_0000 <= addr < 0x4200_1000:
            val = self._handle_sdhci(addr - 0x4200_0000, is_write, wstrb, wdata, dma)
            return 0, val
        if 0x4100_0000 <= addr < 0x4200_0000:
            val = self._handle_pcie_ecam(addr - 0x4100_0000, is_write, wstrb, wdata)
            return 0, val
        if self.nvme_bar0 <= addr < self.nvme_bar0 + 0x4000:
            val = self._handle_nvme_mmio(addr - self.nvme_bar0, is_write, wstrb, wdata, dma)
            return 0, val
        if 0x5000_0000 <= addr < 0x6000_0000:
            return 0, 0xFFFF_FFFF_FFFF_FFFF
        return 1, 0

    def close(self) -> None:
        for mm in self._open_mmaps:
            try:
                mm.flush()
            except (BufferError, ValueError, OSError):
                pass
            mm.close()
        self._open_mmaps.clear()
        for fh in self._open_files:
            try:
                fh.close()  # type: ignore[attr-defined]
            except OSError:
                pass
        self._open_files.clear()
