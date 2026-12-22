"""RQIO v1 wire protocol constants, SLIP+CRC16 framing, transports, and DMA requester."""

from __future__ import annotations

import os
import socket
import struct
import time

MAGIC = b"RQ"
PROTO_VER = 1

MSG_MMIO_REQ = 0x01
MSG_MMIO_RESP = 0x02
MSG_DMA_READ_REQ = 0x03
MSG_DMA_READ_RESP = 0x04
MSG_DMA_WRITE_RESP = 0x05
MSG_DMA_WRITE_REQ = 0x06
MSG_IRQ_UPDATE = 0x07

SLIP_END = 0xC0
SLIP_ESC = 0xDB
SLIP_ESC_END = 0xDC
SLIP_ESC_ESC = 0xDD

RAM_BASE = 0x8000_0000
RAM_MAX_SIZE = 0x8000_0000
BLK0_BASE = 0x1000_1000
BLK1_BASE = 0x1000_4000
BLK1_IRQ = 7
MMIO_SLOT_SIZE = 0x1000


def crc16_ccitt(data: bytes) -> int:
    crc = 0xFFFF
    for byte in data:
        crc ^= byte << 8
        for _ in range(8):
            if crc & 0x8000:
                crc = ((crc << 1) ^ 0x1021) & 0xFFFF
            else:
                crc = (crc << 1) & 0xFFFF
    return crc


def slip_encode(payload: bytes) -> bytes:
    crc = crc16_ccitt(payload)
    raw = payload + struct.pack(">H", crc)
    out = bytearray([SLIP_END])
    for b in raw:
        if b == SLIP_END:
            out.extend((SLIP_ESC, SLIP_ESC_END))
        elif b == SLIP_ESC:
            out.extend((SLIP_ESC, SLIP_ESC_ESC))
        else:
            out.append(b)
    out.append(SLIP_END)
    return bytes(out)


def slip_decode_frame(encoded: bytes) -> bytes:
    body = encoded.strip(bytes([SLIP_END]))
    out = bytearray()
    esc = False
    for b in body:
        if esc:
            if b == SLIP_ESC_END:
                out.append(SLIP_END)
            elif b == SLIP_ESC_ESC:
                out.append(SLIP_ESC)
            else:
                raise ValueError(f"invalid SLIP escape 0x{b:02x}")
            esc = False
        elif b == SLIP_ESC:
            esc = True
        else:
            out.append(b)
    if len(out) < 2:
        raise ValueError("short SLIP frame")
    if crc16_ccitt(bytes(out)) != 0:
        raise ValueError("SLIP CRC16 mismatch")
    return bytes(out[:-2])


class Transport:
    """Abstract packet transport carrying raw RQIO v1 messages."""

    def recv_msg(self) -> bytes | None:
        raise NotImplementedError

    def recv_msg_timeout(self, timeout_sec: float) -> bytes | None:
        _ = timeout_sec
        return self.recv_msg()

    def send_msg(self, payload: bytes) -> None:
        raise NotImplementedError

    def close(self) -> None:
        pass


class UnixStreamTransport(Transport):
    """Length-prefixed (`<H` + payload) RQIO framing over a connected AF_UNIX socket."""

    def __init__(self, conn: socket.socket) -> None:
        self.conn = conn

    def _recv_exact(self, n: int) -> bytes | None:
        buf = bytearray()
        while len(buf) < n:
            chunk = self.conn.recv(n - len(buf))
            if not chunk:
                return None
            buf.extend(chunk)
        return bytes(buf)

    def recv_msg(self) -> bytes | None:
        hdr = self._recv_exact(2)
        if hdr is None:
            return None
        (length,) = struct.unpack("<H", hdr)
        return self._recv_exact(length)

    def send_msg(self, payload: bytes) -> None:
        self.conn.sendall(struct.pack("<H", len(payload)) + payload)

    def close(self) -> None:
        self.conn.close()


class RawEthernetTransport(Transport):
    """L2 Ethernet (EtherType 0x88B5) transport for direct FPGA Gigabit link."""

    def __init__(
        self,
        iface: str,
        ethertype: int = 0x88B5,
        fpga_mac: bytes = b"\x02\x52\x41\x50\x05\x01",
    ) -> None:
        self.ethertype = ethertype
        self.fpga_mac = fpga_mac
        self.sock = socket.socket(socket.AF_PACKET, socket.SOCK_RAW, socket.htons(ethertype))
        self.sock.bind((iface, 0))
        info = self.sock.getsockname()
        self.host_mac = (
            info[4][:6]
            if len(info) >= 5 and len(info[4]) >= 6
            else b"\x02\x00\x00\x00\x00\x01"
        )

    def recv_msg(self) -> bytes | None:
        while True:
            frame = self.sock.recv(2048)
            if len(frame) < 22:
                continue
            etype = struct.unpack(">H", frame[12:14])[0]
            if etype != self.ethertype:
                continue
            self.fpga_mac = frame[6:12]
            return frame[14:]

    def send_msg(self, payload: bytes) -> None:
        padded = payload if len(payload) >= 46 else payload + b"\x00" * (46 - len(payload))
        hdr = self.fpga_mac + self.host_mac + struct.pack(">H", self.ethertype)
        self.sock.send(hdr + padded)

    def close(self) -> None:
        self.sock.close()


class UdpTransport(Transport):
    """Unprivileged IPv4/UDP RQIO transport (works without root/CAP_NET_RAW)."""

    HELLO_PKT = MAGIC + bytes([PROTO_VER, 0x00, 0x00, 0x00, 0x00, 0x00])

    def __init__(
        self,
        bind_host: str = "192.168.50.1",
        bind_port: int = 9885,
        peer_host: str = "192.168.50.93",
        peer_port: int = 9885,
    ) -> None:
        self.peer = (socket.gethostbyname(peer_host), peer_port)
        self.sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        try:
            self.sock.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 4 * 1024 * 1024)
            self.sock.setsockopt(socket.SOL_SOCKET, socket.SO_SNDBUF, 4 * 1024 * 1024)
        except OSError:
            pass
        try:
            self.sock.bind((bind_host, bind_port))
        except OSError:
            self.sock.close()
            raise
        self.last_hello = 0.0
        self.last_rx = 0.0
        self._msg_confirm = getattr(socket, "MSG_CONFIRM", 0)
        self._send_hello()

    def _send_hello(self) -> None:
        try:
            self.sock.sendto(self.HELLO_PKT, self.peer)
            self.last_hello = time.monotonic()
        except OSError:
            pass

    def recv_msg(self) -> bytes | None:
        while True:
            self.sock.settimeout(0.5)
            try:
                data, sender = self.sock.recvfrom(2048)
            except socket.timeout:
                self._send_hello()
                continue
            if sender == self.peer and len(data) >= 8:
                self.last_rx = time.monotonic()
                return data

    def recv_msg_timeout(self, timeout_sec: float) -> bytes | None:
        deadline = time.monotonic() + timeout_sec
        while True:
            rem = deadline - time.monotonic()
            if rem <= 0:
                return b""
            self.sock.settimeout(rem)
            try:
                data, sender = self.sock.recvfrom(2048)
            except socket.timeout:
                return b""
            if sender == self.peer and len(data) >= 8:
                self.last_rx = time.monotonic()
                return data

    def send_msg(self, payload: bytes) -> None:
        flags = self._msg_confirm if (time.monotonic() - self.last_rx) < 5.0 else 0
        self.sock.sendto(payload, flags, self.peer)

    def close(self) -> None:
        self.sock.close()


class SlipFdTransport(Transport):
    """SLIP + CRC16 byte-stream transport over a serial TTY / PTY / pipe."""

    def __init__(self, rfd: int, wfd: int) -> None:
        self.rfd = rfd
        self.wfd = wfd

    def recv_msg(self) -> bytes | None:
        buf = bytearray()
        in_frame = False
        while True:
            ch = os.read(self.rfd, 1)
            if not ch:
                return None
            b = ch[0]
            if b == SLIP_END:
                if in_frame and len(buf) > 0:
                    try:
                        return slip_decode_frame(bytes(buf))
                    except ValueError:
                        buf.clear()
                        continue
                in_frame = True
                buf.clear()
            elif in_frame:
                buf.append(b)

    def send_msg(self, payload: bytes) -> None:
        frame = slip_encode(payload)
        view = memoryview(frame)
        sent = 0
        while sent < len(frame):
            sent += os.write(self.wfd, view[sent:])

    def close(self) -> None:
        os.close(self.rfd)
        if self.wfd != self.rfd:
            os.close(self.wfd)


class DmaRequester:
    """Issues chunked MSG_DMA_READ_REQ / MSG_DMA_WRITE_REQ back to FPGA/RTL."""

    def __init__(self, transport: Transport) -> None:
        self.transport = transport
        self.seq = 1

    def _exchange(self, req: bytes, expected_type: int, seq: int) -> bytes:
        for attempt in range(80):
            try:
                self.transport.send_msg(req)
            except OSError:
                time.sleep(0.05)
                continue
            wait_s = 0.05 if attempt < 8 else 0.25
            deadline = time.monotonic() + wait_s
            while True:
                rem = deadline - time.monotonic()
                if rem <= 0:
                    break
                resp = self.transport.recv_msg_timeout(rem)
                if resp is None:
                    raise RuntimeError(
                        f"EOF waiting for DMA response type=0x{expected_type:02x}"
                    )
                if resp == b"":
                    break
                if len(resp) < 12:
                    continue
                magic, ver, mtype, rseq = struct.unpack("<2sBBH", resp[:6])
                if magic != MAGIC or ver != PROTO_VER:
                    continue
                if mtype == expected_type and rseq == seq:
                    return resp
        raise RuntimeError(
            f"timeout waiting for DMA response type=0x{expected_type:02x} seq={seq}"
        )

    def dma_read(self, addr: int, length: int) -> bytes:
        out = bytearray()
        offset = 0
        while offset < length:
            chunk = min(256, length - offset)
            seq = self.seq & 0xFFFF
            self.seq += 1
            req = struct.pack(
                "<2sBBHHQ", MAGIC, PROTO_VER, MSG_DMA_READ_REQ, seq, chunk, addr + offset
            )
            resp = self._exchange(req, MSG_DMA_READ_RESP, seq)
            _magic, _ver, _mtype, _rseq, rlen, status = struct.unpack(
                "<2sBBHHB3x", resp[:12]
            )
            if status != 0:
                raise RuntimeError(f"FPGA DMA read error at 0x{addr + offset:x}")
            if rlen != chunk or len(resp) < 12 + chunk:
                raise RuntimeError(f"short FPGA DMA read at 0x{addr + offset:x}")
            out.extend(resp[12:12 + rlen])
            offset += chunk
        return bytes(out)

    def dma_write(self, addr: int, data: bytes) -> None:
        offset = 0
        length = len(data)
        while offset < length:
            chunk = data[offset:offset + 256]
            seq = self.seq & 0xFFFF
            self.seq += 1
            hdr = struct.pack(
                "<2sBBHHQ", MAGIC, PROTO_VER, MSG_DMA_WRITE_REQ, seq, len(chunk), addr + offset
            )
            resp = self._exchange(hdr + chunk, MSG_DMA_WRITE_RESP, seq)
            _magic, _ver, _mtype, _rseq, _rlen, status = struct.unpack(
                "<2sBBHHB3x", resp[:12]
            )
            if status != 0:
                raise RuntimeError(f"FPGA DMA write error at 0x{addr + offset:x}")
            offset += len(chunk)
