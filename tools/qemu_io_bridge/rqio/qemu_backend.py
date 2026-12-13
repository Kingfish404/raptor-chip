"""Live upstream qemu-system-riscv64 proxy backend over shared-memory mailbox."""

from __future__ import annotations

import mmap
from pathlib import Path
import shutil
import struct
import subprocess
import tempfile
import time

from .devices import _VirtioQueue
from .protocol import (
    BLK0_BASE,
    BLK1_BASE,
    BLK1_IRQ,
    MMIO_SLOT_SIZE,
    RAM_BASE,
    DmaRequester,
)


class QemuQtestBackend:
    """Forwards Raptor MMIO + DMA directly to unmodified upstream `qemu-system-riscv64`.

    Uses a tiny self-relocating RV64I proxy stub (`-bios`) + POSIX shared-memory
    mailbox (`memory-backend-file(..., share=on)`), so it works on any stock
    packaged `qemu-system-riscv64` without needing `--enable-qtest`.
    Walks active VirtIO split-virtqueue descriptor chains and NVMe Admin/I/O
    PRP1/PRP2/PRP-list pages so arbitrary Linux kernel physical pages across
    hundreds of MiB of guest RAM synchronize on demand via RQIO DMA requests.
    """

    MBOX_IDLE = 0
    MBOX_REQ = 1
    MBOX_RESP = 2
    MBOX_READY = 0x5251_5244
    MBOX_QUIT = 0x0000_DEAD

    def __init__(
        self,
        qemu_bin: str = "qemu-system-riscv64",
        disk_path: Path | None = None,
        nvme_path: Path | None = None,
        sdhci_path: Path | None = None,
        ram_mb: int = 1024,
        blk_irq: int = 3,
        nvme_irq: int = 11,
        cross_prefix: str = "riscv64-linux-gnu-",
        *,
        blk1_path: Path | None = None,
        blk1_ro: bool = False,
        snapshot: bool = False,
    ) -> None:
        resolved = shutil.which(qemu_bin)
        if not resolved:
            raise RuntimeError(f"cannot find {qemu_bin}")
        self.nvme_irq = nvme_irq
        self.tmpdir = Path(tempfile.mkdtemp(prefix="raptor-qemu-io-"))
        # Reserve 1 extra MiB at top of QEMU RAM for the relocated proxy + mailbox
        total_mb = ram_mb + 1
        self.ram_size = ram_mb * 1024 * 1024
        self.total_bytes = total_mb * 1024 * 1024
        self.mbox_off = self.ram_size
        self.mbox_gpa = RAM_BASE + self.mbox_off

        self.ram_file = self.tmpdir / "guest_ram.bin"
        with self.ram_file.open("wb") as fp:
            fp.truncate(self.total_bytes)
        self.ram_fd = self.ram_file.open("r+b")
        self.ram_mmap = mmap.mmap(
            self.ram_fd.fileno(), self.total_bytes, access=mmap.ACCESS_WRITE
        )

        bios_bin = self._build_proxy_bios(cross_prefix)

        cmd = [
            resolved,
            "-machine", "virt",
            "-cpu", "rv64",
            "-smp", "1",
            "-m", f"{total_mb}M",
            "-object",
            f"memory-backend-file,id=mem0,size={total_mb}M,mem-path={self.ram_file},share=on",
            "-numa", "node,memdev=mem0",
            "-bios", str(bios_bin),
            "-display", "none",
            "-serial", "none",
            "-monitor", "none",
            "-no-reboot",
            "-global", "virtio-mmio.force-legacy=false",
        ]
        if snapshot:
            cmd.append("-snapshot")
        self.block_irqs = {}
        blk_specs = (
            (BLK0_BASE, disk_path, blk_irq, False),
            (BLK1_BASE, blk1_path, BLK1_IRQ, blk1_ro),
        )
        for index, (base, path, irq, ro) in enumerate(blk_specs):
            if path is None:
                continue
            self.block_irqs[base] = irq
            bus = (base - BLK0_BASE) // MMIO_SLOT_SIZE
            filename = str(path).replace(",", ",,")
            ro_flag = "on" if ro else "off"
            cmd += [
                "-drive",
                f"file={filename},if=none,format=raw,id=hd{index},readonly={ro_flag}",
                "-device",
                f"virtio-blk-device,drive=hd{index},bus=virtio-mmio-bus.{bus},"
                f"serial=raptor-virtio-blk{index},iommu_platform=on,"
                "indirect_desc=off,packed=off,event_idx=off,queue_reset=off,num-queues=1",
            ]
        if nvme_path:
            cmd += [
                "-drive", f"file={nvme_path},if=none,format=raw,id=nvme0",
                "-device", "nvme,drive=nvme0,serial=RAPTORNVME0",
            ]
        if sdhci_path:
            cmd += [
                "-drive", f"file={sdhci_path},if=none,format=raw,id=sd0",
                "-device", "sdhci-pci",
                "-device", "sd-card,drive=sd0",
            ]

        self.proc = subprocess.Popen(cmd, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE)
        deadline = time.monotonic() + 10.0
        while time.monotonic() < deadline:
            (st,) = struct.unpack_from("<I", self.ram_mmap, self.mbox_off)
            if st == self.MBOX_READY:
                struct.pack_into("<I", self.ram_mmap, self.mbox_off, self.MBOX_IDLE)
                break
            if self.proc.poll() is not None:
                err = self.proc.stderr.read().decode(errors="replace") if self.proc.stderr else ""
                self.close()
                raise RuntimeError(f"QEMU exited early: {err}")
            time.sleep(0.002)
        else:
            self.close()
            raise TimeoutError("timed out waiting for QEMU proxy BIOS ready")

        # Enable QEMU PLIC interrupt sources 1..31 (0x0c00_2000) AND PCIe INTx
        # sources 32..35 (0x0c00_2004) so pending words track all lines.
        self.irq_bits = 0
        self._proxy_io(0x0C00_2000, 2, True, 0xFFFF_FFFE)
        self._proxy_io(0x0C00_2004, 2, True, 0x0000_000F)

        # Track VirtIO split-virtqueue rings and NVMe Admin/I/O SQ/CQ rings
        self.virtio_queues: dict[tuple[int, int], _VirtioQueue] = {}
        self.virtio_qsel: dict[int, int] = {}
        self.nvme_bar_raptor = 0x5000_0000
        self.nvme_aqa = 0
        self.nvme_asq = 0
        self.nvme_acq = 0
        self.nvme_sqs: dict[int, dict[str, int]] = {}
        self.nvme_cqs: dict[int, dict[str, int]] = {}

    def _build_proxy_bios(self, cross_prefix: str) -> Path:
        gcc = shutil.which(cross_prefix + "gcc") or shutil.which("riscv64-unknown-elf-gcc")
        objcopy = (
            shutil.which(cross_prefix + "objcopy")
            or shutil.which("riscv64-unknown-elf-objcopy")
        )
        if not gcc or not objcopy:
            raise RuntimeError("RISC-V gcc/objcopy required to assemble QEMU proxy BIOS")
        asm_src = self.tmpdir / "proxy.S"
        elf_out = self.tmpdir / "proxy.elf"
        bin_out = self.tmpdir / "proxy.bin"
        code_gpa = self.mbox_gpa + 0x100
        asm_src.write_text(f"""
.option norvc
.section .text
.globl _start
_start:
  la a0, _loop_start
  la a1, _loop_end
  li a2, 0x{code_gpa:x}
1:
  ld t0, 0(a0)
  sd t0, 0(a2)
  addi a0, a0, 8
  addi a2, a2, 8
  bltu a0, a1, 1b
  fence rw, rw
  fence.i
  li s0, 0x{self.mbox_gpa:x}
  li t0, 0x{self.MBOX_READY:x}
  sw t0, 0(s0)
  fence rw, rw
  li t1, 0x{code_gpa:x}
  jr t1

.balign 8
_loop_start:
  li s0, 0x{self.mbox_gpa:x}
  li s1, 0x0c001000
2:
  lw t0, 0(s0)
  li t1, {self.MBOX_REQ}
  beq t0, t1, 3f
  li t1, 0x{self.MBOX_QUIT:x}
  beq t0, t1, 9f
  j 2b
3:
  fence r, rw
  lw t1, 4(s0)
  ld a0, 8(s0)
  ld a1, 16(s0)
  andi t2, t1, 1
  srli t3, t1, 1
  andi t3, t3, 3
  bnez t2, 5f
  li t4, 0
  beq t3, t4, 40f
  li t4, 1
  beq t3, t4, 41f
  li t4, 2
  beq t3, t4, 42f
  ld a2, 0(a0)
  j 6f
40:
  lbu a2, 0(a0)
  j 6f
41:
  lhu a2, 0(a0)
  j 6f
42:
  lwu a2, 0(a0)
  j 6f
5:
  li t4, 0
  beq t3, t4, 50f
  li t4, 1
  beq t3, t4, 51f
  li t4, 2
  beq t3, t4, 52f
  sd a1, 0(a0)
  li a2, 0
  j 6f
50:
  sb a1, 0(a0)
  li a2, 0
  j 6f
51:
  sh a1, 0(a0)
  li a2, 0
  j 6f
52:
  sw a1, 0(a0)
  li a2, 0
6:
  fence iorw, iorw
  lwu t5, 0(s1)
  lwu t6, 4(s1)
  sd a2, 24(s0)
  sw t5, 32(s0)
  sw t6, 36(s0)
  fence rw, w
  li t0, {self.MBOX_RESP}
  sw t0, 0(s0)
  j 2b
9:
  li a0, 0x100000
  li a1, 0x5555
  sw a1, 0(a0)
10:
  wfi
  j 10b
.balign 8
_loop_end:
""")
        subprocess.run(
            [
                gcc, "-march=rv64i_zifencei", "-mabi=lp64", "-nostdlib",
                "-fno-pie", "-no-pie", "-Wl,-Ttext=0x80000000",
                "-Wl,--build-id=none", str(asm_src), "-o", str(elf_out),
            ],
            check=True,
        )
        subprocess.run([objcopy, "-O", "binary", str(elf_out), str(bin_out)], check=True)
        return bin_out

    def _remap_plic(self, plic_lo: int, plic_hi: int) -> int:
        # The proxy never claims block IRQs in its own PLIC. Its pending
        # bits can stay latched after ACK. Read each transport's level in irq_mask().
        mapped = plic_lo & ~((1 << 1) | (1 << 4))
        if plic_hi & 0xF:
            mapped |= 1 << self.nvme_irq
        return mapped & 0xFFFF_FFFF

    def _proxy_io(self, qaddr: int, size: int, is_write: bool, wdata: int = 0) -> int:
        op = ((size & 3) << 1) | (1 if is_write else 0)
        struct.pack_into("<IQQ", self.ram_mmap, self.mbox_off + 4, op, qaddr, wdata)
        struct.pack_into("<I", self.ram_mmap, self.mbox_off, self.MBOX_REQ)
        deadline = time.monotonic() + 5.0
        while time.monotonic() < deadline:
            (st,) = struct.unpack_from("<I", self.ram_mmap, self.mbox_off)
            if st == self.MBOX_RESP:
                rdata, plic_lo, plic_hi = struct.unpack_from(
                    "<QII", self.ram_mmap, self.mbox_off + 24
                )
                self.irq_bits = self._remap_plic(plic_lo, plic_hi)
                struct.pack_into("<I", self.ram_mmap, self.mbox_off, self.MBOX_IDLE)
                return rdata
        raise TimeoutError(f"QEMU proxy MMIO timeout at 0x{qaddr:x}")

    def _valid_gpa(self, pa: int, sz: int) -> bool:
        return sz > 0 and RAM_BASE <= pa and (pa + sz) <= (RAM_BASE + self.ram_size)

    def _pull_dma(self, dma: DmaRequester, pa: int, sz: int) -> bytes:
        if not self._valid_gpa(pa, sz):
            return b"\x00" * sz
        data = dma.dma_read(pa, sz)
        off = pa - RAM_BASE
        self.ram_mmap[off:off + sz] = data
        return data

    def _push_dma(self, dma: DmaRequester, pa: int, sz: int) -> None:
        if not self._valid_gpa(pa, sz):
            return
        off = pa - RAM_BASE
        dma.dma_write(pa, bytes(self.ram_mmap[off:off + sz]))

    def _map_addr(self, addr: int) -> int | None:
        if BLK0_BASE <= addr < 0x1000_9000:
            return addr
        if 0x4100_0000 <= addr < 0x4200_0000:
            return 0x3000_0000 + (addr - 0x4100_0000)
        if 0x5000_0000 <= addr < 0x6000_0000:
            return 0x4000_0000 + (addr - 0x5000_0000)
        return None

    def _translate_pci_bar_write(self, addr: int, size: int, val: int) -> int:
        if 0x4100_0000 <= addr < 0x4200_0000 and 0x10 <= (addr & 0xFFF) < 0x28 and size == 2:
            if 0x5000_0000 <= (val & 0xFFFF_FFF0) < 0x6000_0000 and val != 0xFFFF_FFFF:
                if (addr & 0xFFF) == 0x10:
                    self.nvme_bar_raptor = val & 0xFFFF_FFF0
                return 0x4000_0000 + (val - 0x5000_0000)
        return val

    def _vq(self, slot_base: int) -> _VirtioQueue:
        qsel = self.virtio_qsel.get(slot_base, 0)
        key = (slot_base, qsel)
        if key not in self.virtio_queues:
            self.virtio_queues[key] = _VirtioQueue()
        return self.virtio_queues[key]

    def _record_virtio_write(self, slot_base: int, off: int, val: int) -> None:
        if off == 0x070 and val == 0:
            for k in [k for k in self.virtio_queues if k[0] == slot_base]:
                del self.virtio_queues[k]
            self.virtio_qsel[slot_base] = 0
            return
        if off == 0x030:
            self.virtio_qsel[slot_base] = val
            return
        vq = self._vq(slot_base)
        if off == 0x038:
            vq.num = val
        elif off == 0x080:
            vq.desc = (vq.desc & ~0xFFFF_FFFF) | (val & 0xFFFF_FFFF)
        elif off == 0x084:
            vq.desc = (vq.desc & 0xFFFF_FFFF) | ((val & 0xFFFF_FFFF) << 32)
        elif off == 0x090:
            vq.driver = (vq.driver & ~0xFFFF_FFFF) | (val & 0xFFFF_FFFF)
        elif off == 0x094:
            vq.driver = (vq.driver & 0xFFFF_FFFF) | ((val & 0xFFFF_FFFF) << 32)
        elif off == 0x0A0:
            vq.device = (vq.device & ~0xFFFF_FFFF) | (val & 0xFFFF_FFFF)
        elif off == 0x0A4:
            vq.device = (vq.device & 0xFFFF_FFFF) | ((val & 0xFFFF_FFFF) << 32)

    def _handle_virtio_notify(
        self,
        slot_base: int,
        qaddr: int,
        size: int,
        val: int,
        dma: DmaRequester,
    ) -> None:
        vq = self.virtio_queues.get((slot_base, val & 0xFFFF))
        if vq is None or vq.num == 0 or not self._valid_gpa(vq.driver, 6):
            self._proxy_io(qaddr, size, True, val)
            return

        qnum = vq.num
        avail_bytes = 4 + 2 * qnum
        avail_raw = self._pull_dma(dma, vq.driver, avail_bytes)
        used_raw = self._pull_dma(dma, vq.device, 4)
        (avail_flags, avail_idx) = struct.unpack_from("<HH", avail_raw, 0)
        (_uflags, orig_used_idx) = struct.unpack_from("<HH", used_raw, 0)

        writebacks: list[tuple[int, int]] = []
        pending = (avail_idx - vq.last_avail) & 0xFFFF
        if not pending:
            self._proxy_io(qaddr, size, True, val)
            return
        # QEMU sees a snapshot of avail.flags. Request a real completion IRQ,
        # then sample the live guest flag after publishing used.idx to the FPGA.
        prior_isr = self._proxy_io(slot_base + 0x060, 2, False)
        struct.pack_into("<H", self.ram_mmap, vq.driver - RAM_BASE, avail_flags & ~1)
        while vq.last_avail != avail_idx:
            ring_pos = 4 + (vq.last_avail % qnum) * 2
            (head,) = struct.unpack_from("<H", avail_raw, ring_pos)
            vq.last_avail = (vq.last_avail + 1) & 0xFFFF
            idx = head
            hops = 0
            while hops < qnum:
                hops += 1
                raw_desc = self._pull_dma(dma, vq.desc + idx * 16, 16)
                b_addr, b_len, b_flags, b_next = struct.unpack("<QIHH", raw_desc)
                if b_flags & 2:  # VRING_DESC_F_WRITE (device -> guest)
                    writebacks.append((b_addr, b_len))
                else:
                    self._pull_dma(dma, b_addr, b_len)
                if not (b_flags & 1):
                    break
                idx = b_next

        self._proxy_io(qaddr, size, True, val)

        if self._valid_gpa(vq.device, 4):
            target_used = (orig_used_idx + pending) & 0xFFFF
            used_off = vq.device - RAM_BASE + 2
            deadline = time.monotonic() + 5.0
            while time.monotonic() < deadline:
                (cur_used,) = struct.unpack_from("<H", self.ram_mmap, used_off)
                if cur_used == target_used:
                    break
                time.sleep(0.0005)
            else:
                raise TimeoutError(f"QEMU virtqueue completion timeout at {slot_base:#x}")

        for b_addr, b_len in writebacks:
            self._push_dma(dma, b_addr, b_len)
        for i in range(pending):
            slot = (orig_used_idx + i) % qnum
            self._push_dma(dma, vq.device + 4 + slot * 8, 8)
        self._push_dma(dma, vq.device, 2)  # used.flags
        self._push_dma(dma, vq.device + 2, 2)  # publish completed entries last
        if not (prior_isr & 1) and (int.from_bytes(dma.dma_read(vq.driver, 2), "little") & 1):
            self._proxy_io(slot_base + 0x064, 2, True, 1)

    def _prp_segments(
        self,
        dma: DmaRequester,
        prp1: int,
        prp2: int,
        total_len: int,
    ) -> list[tuple[int, int]]:
        if total_len <= 0:
            return []
        first = min(total_len, 4096 - (prp1 & 0xFFF))
        segs = [(prp1, first)]
        rem = total_len - first
        if rem <= 0:
            return segs
        if rem <= 4096:
            segs.append((prp2, rem))
            return segs
        list_pa = prp2
        while rem > 0:
            if (list_pa & 0xFFF) == 0xFF8 and rem > 4096:
                raw_next = self._pull_dma(dma, list_pa, 8)
                (list_pa,) = struct.unpack("<Q", raw_next)
            raw_entry = self._pull_dma(dma, list_pa, 8)
            (page_pa,) = struct.unpack("<Q", raw_entry)
            take = min(rem, 4096)
            segs.append((page_pa, take))
            rem -= take
            list_pa += 8
        return segs

    def _record_nvme_write(self, off: int, size: int, val: int) -> None:
        writes: list[tuple[int, int]] = []
        if size == 3:
            writes.append((off, val & 0xFFFF_FFFF))
            writes.append((off + 4, (val >> 32) & 0xFFFF_FFFF))
        elif size == 2:
            writes.append((off, val & 0xFFFF_FFFF))
        for roff, w32 in writes:
            if roff == 0x0014:
                if w32 & 1:
                    asqs = (self.nvme_aqa & 0x0FFF) + 1
                    acqs = ((self.nvme_aqa >> 16) & 0x0FFF) + 1
                    self.nvme_cqs[0] = {
                        "addr": self.nvme_acq, "size": acqs, "tail": 0, "phase": 1,
                    }
                    self.nvme_sqs[0] = {
                        "addr": self.nvme_asq, "size": asqs, "head": 0, "cqid": 0,
                    }
                else:
                    self.nvme_sqs.clear()
                    self.nvme_cqs.clear()
            elif roff == 0x0024:
                self.nvme_aqa = w32
            elif roff == 0x0028:
                self.nvme_asq = (self.nvme_asq & ~0xFFFF_FFFF) | w32
            elif roff == 0x002C:
                self.nvme_asq = (self.nvme_asq & 0xFFFF_FFFF) | (w32 << 32)
            elif roff == 0x0030:
                self.nvme_acq = (self.nvme_acq & ~0xFFFF_FFFF) | w32
            elif roff == 0x0034:
                self.nvme_acq = (self.nvme_acq & 0xFFFF_FFFF) | (w32 << 32)

    def _handle_nvme_doorbell(
        self,
        off: int,
        qaddr: int,
        size: int,
        val: int,
        dma: DmaRequester,
    ) -> None:
        db_idx = (off - 0x1000) >> 2
        qid = db_idx >> 1
        is_cq = db_idx & 1
        if is_cq:
            self._proxy_io(qaddr, size, True, val)
            return

        sq = self.nvme_sqs.get(qid)
        if sq is None or sq["size"] == 0:
            self._proxy_io(qaddr, size, True, val)
            return

        cq = self.nvme_cqs.get(sq["cqid"])
        if cq is not None:
            self._pull_dma(dma, cq["addr"], cq["size"] * 16)

        new_tail = val & 0xFFFF
        writebacks: list[tuple[int, int]] = []
        sync_cmds = 0
        while sq["head"] != new_tail:
            cmd_pa = sq["addr"] + sq["head"] * 64
            cmd = self._pull_dma(dma, cmd_pa, 64)
            sq["head"] = (sq["head"] + 1) % sq["size"]
            cdw0, _nsid, _r1, _mptr, prp1, prp2, cdw10, cdw11, cdw12 = struct.unpack_from(
                "<IIQQQQIII", cmd, 0
            )
            opc = cdw0 & 0xFF
            if qid == 0:
                if opc == 0x0C:  # Async Event Request stays armed without immediate CQE
                    continue
                sync_cmds += 1
                if opc == 0x05:  # Create I/O CQ
                    cqid = cdw10 & 0xFFFF
                    qsize = ((cdw10 >> 16) & 0xFFFF) + 1
                    self.nvme_cqs[cqid] = {
                        "addr": prp1, "size": qsize, "tail": 0, "phase": 1,
                    }
                    self._pull_dma(dma, prp1, qsize * 16)
                elif opc == 0x01:  # Create I/O SQ
                    sqid = cdw10 & 0xFFFF
                    qsize = ((cdw10 >> 16) & 0xFFFF) + 1
                    cqid = (cdw11 >> 16) & 0xFFFF
                    self.nvme_sqs[sqid] = {
                        "addr": prp1, "size": qsize, "head": 0, "cqid": cqid,
                    }
                elif opc in (0x02, 0x06):  # Get Log Page / Identify (device -> host)
                    nbytes = 4096 if opc == 0x06 else (((cdw10 >> 16) & 0xFFF) + 1) * 4
                    writebacks.extend(self._prp_segments(dma, prp1, prp2, nbytes))
            else:
                sync_cmds += 1
                nlb = (cdw12 & 0xFFFF) + 1
                if opc == 0x01:  # NVMe Write (host -> device)
                    for seg_pa, seg_len in self._prp_segments(dma, prp1, prp2, nlb * 512):
                        self._pull_dma(dma, seg_pa, seg_len)
                elif opc == 0x02:  # NVMe Read (device -> host)
                    writebacks.extend(self._prp_segments(dma, prp1, prp2, nlb * 512))

        self._proxy_io(qaddr, size, True, val)

        if cq is not None and sync_cmds > 0 and self._valid_gpa(cq["addr"], cq["size"] * 16):
            for _ in range(sync_cmds):
                cqe_off = (cq["addr"] - RAM_BASE) + cq["tail"] * 16 + 14
                exp_phase = cq["phase"] & 1
                deadline = time.monotonic() + 0.25
                while time.monotonic() < deadline:
                    (sf,) = struct.unpack_from("<H", self.ram_mmap, cqe_off)
                    if (sf & 1) == exp_phase:
                        break
                    time.sleep(0.0005)
                cq["tail"] += 1
                if cq["tail"] >= cq["size"]:
                    cq["tail"] = 0
                    cq["phase"] ^= 1
            self._proxy_io(0x0C00_1000, 2, False, 0)

        for seg_pa, seg_len in writebacks:
            self._push_dma(dma, seg_pa, seg_len)
        if cq is not None:
            self._push_dma(dma, cq["addr"], cq["size"] * 16)

    def irq_mask(self) -> int:
        block_levels = 0
        for base, irq in self.block_irqs.items():
            if self._proxy_io(base + 0x060, 2, False):
                block_levels |= 1 << irq
        return self.irq_bits | block_levels

    def mmio_access(
        self,
        addr: int,
        size: int,
        is_write: bool,
        wstrb: int,
        wdata: int,
        dma: DmaRequester,
    ) -> tuple[int, int]:
        del wstrb
        qaddr = self._map_addr(addr)
        if qaddr is None:
            return 1, 0

        lane_shift = (addr & 7) * 8
        if not is_write:
            val = self._proxy_io(qaddr, size, False, 0)
            if 0x4100_0000 <= addr < 0x4200_0000 and 0x10 <= (addr & 0xFFF) < 0x28:
                if 0x4000_0000 <= (val & 0xFFFF_FFF0) < 0x5000_0000 and val != 0xFFFF_FFFF:
                    val = 0x5000_0000 + (val - 0x4000_0000)
            return 0, (val << lane_shift) & 0xFFFF_FFFF_FFFF_FFFF

        val = (wdata >> lane_shift) & ((1 << ((1 << size) * 8)) - 1)
        val = self._translate_pci_bar_write(addr, size, val)

        if 0x1000_1000 <= addr < 0x1000_9000:
            slot_base = addr & ~0xFFF
            off = addr & 0xFFF
            if off == 0x050:
                self._handle_virtio_notify(slot_base, qaddr, size, val, dma)
                return 0, 0
            self._record_virtio_write(slot_base, off, val)
        elif self.nvme_bar_raptor <= addr < self.nvme_bar_raptor + 0x4000:
            off = addr - self.nvme_bar_raptor
            if off >= 0x1000:
                self._handle_nvme_doorbell(off, qaddr, size, val, dma)
                return 0, 0
            self._record_nvme_write(off, size, val)

        self._proxy_io(qaddr, size, True, val)
        return 0, 0

    def close(self) -> None:
        try:
            struct.pack_into("<I", self.ram_mmap, self.mbox_off, self.MBOX_QUIT)
        except (ValueError, BufferError):
            pass
        try:
            self.proc.wait(timeout=2)
        except subprocess.TimeoutExpired:
            self.proc.terminate()
            try:
                self.proc.wait(timeout=3)
            except subprocess.TimeoutExpired:
                self.proc.kill()
        if self.proc.stderr:
            self.proc.stderr.close()
        self.ram_mmap.close()
        self.ram_fd.close()
        shutil.rmtree(self.tmpdir, ignore_errors=True)
