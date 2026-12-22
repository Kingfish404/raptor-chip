#!/usr/bin/env python3
"""Host RQIO v1 MMIO + IRQ + DMA bridge for Raptor FPGA softcore and Verilator.

Connects Raptor's `rapt_qemu_io_bridge.sv` (or Verilator `--qemu-io-socket`)
to either:
  1. Unmodified upstream `qemu-system-riscv64 -M virt` via a shared-memory
     proxy stub exposing VirtIO-Blk, VirtIO-Net, PCIe NVMe, and SDHCI (`--backend qemu`), or
  2. Deterministic built-in VirtIO-Blk, VirtIO-Net, Platform SDHCI (SDMA/ADMA2),
     and PCIe ECAM + NVMe 1.4 models (`--backend builtin`),
over L2 Raw Ethernet (`0x88B5`), SLIP+CRC16 serial/JTAG, or Unix domain socket.
"""

from __future__ import annotations

import argparse
import os
from pathlib import Path
import socket
import struct
import sys
import time
from typing import Callable

from rqio import (  # noqa: F401 - re-exported for backward compatibility
    BLK0_BASE,
    BLK1_BASE,
    BLK1_IRQ,
    MAGIC,
    MMIO_SLOT_SIZE,
    MSG_DMA_READ_REQ,
    MSG_DMA_READ_RESP,
    MSG_DMA_WRITE_REQ,
    MSG_DMA_WRITE_RESP,
    MSG_IRQ_UPDATE,
    MSG_MMIO_REQ,
    MSG_MMIO_RESP,
    PROTO_VER,
    RAM_BASE,
    RAM_MAX_SIZE,
    SLIP_END,
    SLIP_ESC,
    SLIP_ESC_END,
    SLIP_ESC_ESC,
    BuiltinBackend,
    DmaRequester,
    GoldfishRtcMmio,
    QemuQtestBackend,
    RawEthernetTransport,
    SlipFdTransport,
    Transport,
    UdpTransport,
    UnixStreamTransport,
    VirtioBlkDevice,
    VirtioNetDevice,
    VirtioRngMmio,
    crc16_ccitt,
    slip_decode_frame,
    slip_encode,
)


def serve_session(
    transport: Transport,
    backend: BuiltinBackend | QemuQtestBackend,
    on_step: Callable[[], None] | None = None,
) -> None:
    dma = DmaRequester(transport)
    last_req_key: tuple[int, int, int, int, int] | None = None
    last_resp: bytes = b""
    last_time = 0.0
    while True:
        msg = transport.recv_msg()
        if msg is None:
            break
        if len(msg) < 20:
            continue
        magic, ver, mtype, seq, op, wstrb, addr, wdata = struct.unpack(
            "<2sBBHBB I Q", msg[:20]
        )
        if magic != MAGIC or ver != PROTO_VER or mtype != MSG_MMIO_REQ:
            continue
        req_key = (seq, op, wstrb, addr, wdata)
        now = time.monotonic()
        if req_key == last_req_key and (now - last_time) < 2.0:
            transport.send_msg(last_resp)
            continue
        is_write = bool(op & 1)
        size = (op >> 1) & 3
        status, rdata = backend.mmio_access(addr, size, is_write, wstrb, wdata, dma)
        resp = struct.pack(
            "<2sBBHBB I Q",
            MAGIC,
            PROTO_VER,
            MSG_MMIO_RESP,
            seq,
            status,
            0,
            backend.irq_mask() & 0xFFFF_FFFF,
            rdata & 0xFFFF_FFFF_FFFF_FFFF,
        )
        last_req_key = req_key
        last_resp = resp
        last_time = time.monotonic()
        transport.send_msg(resp)
        if on_step is not None:
            on_step()


def _parse_host_port(spec: str, default_port: int = 9885) -> tuple[str, int]:
    if ":" in spec:
        host, port_s = spec.rsplit(":", 1)
        return host, int(port_s)
    return spec, default_port


def udp_bridge_command(server, peer, port, disk, *, cidata=None, blk1=None,
                       snapshot=False, trace_blk=False):
    """Build the host command for a native board's two RQIO storage slots."""
    if cidata and blk1:
        raise ValueError("choose one of cidata or blk1")
    cmd = [
        sys.executable, "-u", str(Path(__file__).resolve()),
        "--transport", "udp", "--udp-bind", f"{server}:{port}", "--udp-peer", f"{peer}:{port}",
        "--backend", "builtin", "--disk", str(disk), "--blk-irq", "3",
    ]
    if cidata:
        cmd += ["--cidata", str(cidata.resolve())]
    elif blk1:
        cmd += ["--blk1", str(blk1.resolve())]
    if snapshot:
        cmd.append("--snapshot")
    if trace_blk:
        cmd.append("--trace-blk")
    return cmd


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--transport", choices=("unix", "raw-eth", "udp", "serial"), default="unix"
    )
    parser.add_argument("--socket", type=Path, help="Unix domain socket path (--transport unix)")
    parser.add_argument("--iface", default="eth0", help="Host NIC (--transport raw-eth)")
    parser.add_argument(
        "--udp-bind", default="192.168.50.1:9885",
        help="Host UDP bind addr:port (--transport udp)",
    )
    parser.add_argument(
        "--udp-peer", default="192.168.50.93:9885",
        help="FPGA UDP peer addr:port (--transport udp)",
    )
    parser.add_argument("--device", help="Serial TTY/PTY device (--transport serial)")
    parser.add_argument("--backend", choices=("builtin", "qemu"), default="builtin")
    parser.add_argument("--qemu-bin", default="qemu-system-riscv64")
    parser.add_argument("--disk", type=Path, help="VirtIO-Blk raw disk image")
    disks = parser.add_mutually_exclusive_group()
    disks.add_argument("--blk1", type=Path, help="second raw VirtIO disk (IRQ 7)")
    disks.add_argument(
        "--cidata", type=Path, help="attach a read-only NoCloud seed as the second disk"
    )
    parser.add_argument("--blk1-ro", action="store_true", help="write-protect --blk1")
    parser.add_argument("--sdhci", type=Path, help="SDHCI raw SD card image")
    parser.add_argument("--nvme", type=Path, help="NVMe raw namespace image")
    parser.add_argument(
        "--snapshot", action="store_true",
        help="Map disk images copy-on-write in RAM without modifying files",
    )
    parser.add_argument("--ram-mb", type=int, default=1024, help="Guest RAM aperture in MiB")
    parser.add_argument("--blk-irq", type=int, default=3, help="PLIC IRQ for VirtIO-Blk")
    parser.add_argument("--trace-blk", action="store_true",
                        help="Log built-in disk 0 request times, types, sectors and lengths")
    args = parser.parse_args()

    if args.blk1_ro and not (args.blk1 or args.cidata):
        parser.error("--blk1-ro requires --blk1 or --cidata")
    if args.blk_irq == BLK1_IRQ and (args.blk1 or args.cidata):
        parser.error("IRQ 7 is reserved for the second disk")
    backend: BuiltinBackend | QemuQtestBackend
    if args.backend == "qemu":
        backend = QemuQtestBackend(
            qemu_bin=args.qemu_bin,
            disk_path=args.disk,
            blk1_path=args.blk1 or args.cidata,
            blk1_ro=args.blk1_ro or args.cidata is not None,
            nvme_path=args.nvme,
            sdhci_path=args.sdhci,
            ram_mb=args.ram_mb,
            snapshot=args.snapshot,
            blk_irq=args.blk_irq,
        )
    else:
        backend = BuiltinBackend(
            disk_path=args.disk,
            blk1_path=args.blk1 or args.cidata,
            blk1_ro=args.blk1_ro or args.cidata is not None,
            sdhci_path=args.sdhci,
            nvme_path=args.nvme,
            blk_irq=args.blk_irq,
            snapshot=args.snapshot,
        )

        backend.virtio_blk0.trace = args.trace_blk

    try:
        if args.transport == "unix":
            if not args.socket:
                parser.error("--socket is required for --transport unix")
            args.socket.unlink(missing_ok=True)
            srv = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
            srv.bind(str(args.socket))
            srv.listen(1)
            conn, _ = srv.accept()
            srv.close()
            tp: Transport = UnixStreamTransport(conn)
        elif args.transport == "raw-eth":
            tp = RawEthernetTransport(args.iface)
        elif args.transport == "udp":
            b_host, b_port = _parse_host_port(args.udp_bind)
            p_host, p_port = _parse_host_port(args.udp_peer)
            tp = UdpTransport(b_host, b_port, p_host, p_port)
            print(f"RQIO ready on {args.udp_bind} for {args.udp_peer}", flush=True)
        else:
            if not args.device:
                parser.error("--device is required for --transport serial")
            fd = os.open(args.device, os.O_RDWR | os.O_NOCTTY)
            tp = SlipFdTransport(fd, fd)

        try:
            serve_session(tp, backend)
        finally:
            tp.close()
    finally:
        backend.close()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
