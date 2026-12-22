#!/usr/bin/env python3
"""Upload Raptor images over a POSIX UART (Python standard library only)."""
import argparse
import os
from pathlib import Path
import select
import struct
import termios
import time
import zlib

HEADER = struct.Struct("<4sBIII")
WARM_PREFIX = struct.Struct("<6I")
WARM_SEG = struct.Struct("<4I")
WARM_MAGIC = 0x4D525752
WARM_VERSION = 1
WARM_MAX_SEGMENTS = 6
WARM_HEADER_BYTES = 32 + WARM_MAX_SEGMENTS * 16
WARM_REBOOT_ADDR = 0xBFC00000
WARM_REBOOT_MAX = 0x00400000
CHUNK = 4096


def packet(op, address, count, crc=0):
    return HEADER.pack(b"RAPT", op, address, count, crc)


def pack_warm_bundle(images, entry, dtb=0, *, base=WARM_REBOOT_ADDR, max_bytes=WARM_REBOOT_MAX):
    """Pack RAM images + entry/DTB into a CRC32-checked RWRM warm-reboot bundle."""
    if not 1 <= len(images) <= WARM_MAX_SEGMENTS:
        raise ValueError(f"warm-reboot bundle requires 1..{WARM_MAX_SEGMENTS} images")
    if base & 3 or base < 0x80000000 or base + WARM_HEADER_BYTES > 0x100000000:
        raise ValueError("warm-reboot base address must be 4-byte aligned inside 32-bit RAM")
    seg_descs = bytearray()
    payload = bytearray()
    offset = WARM_HEADER_BYTES
    for dst_addr, data in images:
        if not data:
            raise ValueError("warm-reboot segment cannot be empty")
        seg_crc = zlib.crc32(data) & 0xFFFFFFFF
        seg_descs.extend(WARM_SEG.pack(dst_addr, offset, len(data), seg_crc))
        payload.extend(data)
        pad = (-len(data)) & 3
        if pad:
            payload.extend(b"\0" * pad)
        offset += len(data) + pad
    total_size = offset
    if total_size > max_bytes or base + total_size > 0x100000000:
        raise ValueError(
            f"warm-reboot bundle ({total_size} bytes) exceeds {max_bytes:#x} at {base:#x}")
    for dst_addr, data in images:
        if max(dst_addr, base) < min(dst_addr + len(data), base + total_size):
            raise ValueError(
                f"image at {dst_addr:#x} overlaps warm-reboot region {base:#x}..{base + total_size:#x}")
    prefix = WARM_PREFIX.pack(WARM_MAGIC, WARM_VERSION, entry, dtb, len(images), total_size)
    header_crc = zlib.crc32(prefix + bytes(seg_descs)) & 0xFFFFFFFF
    header = bytearray(prefix + struct.pack("<II", header_crc, 0) + seg_descs)
    header.extend(b"\0" * (WARM_HEADER_BYTES - len(header)))
    return bytes(header) + bytes(payload)


class Serial:
    def __init__(self, port, baud=115200):
        self.fd = os.open(port, os.O_RDWR | os.O_NOCTTY | os.O_NONBLOCK)
        self.previous = termios.tcgetattr(self.fd)
        attrs = termios.tcgetattr(self.fd)
        attrs[0] = attrs[1] = attrs[3] = 0
        attrs[2] = termios.CS8 | termios.CREAD | termios.CLOCAL
        attrs[4] = attrs[5] = getattr(termios, f"B{baud}")
        attrs[6][termios.VMIN] = attrs[6][termios.VTIME] = 0
        termios.tcsetattr(self.fd, termios.TCSANOW, attrs)

    def close(self):
        termios.tcsetattr(self.fd, termios.TCSANOW, self.previous)
        os.close(self.fd)

    def read(self, count=1, timeout=10):
        result = bytearray()
        deadline = time.monotonic() + timeout
        while len(result) < count:
            remain = deadline - time.monotonic()
            if remain <= 0 or not select.select([self.fd], [], [], remain)[0]:
                raise TimeoutError("UART response timed out; check board reset, baud and boot image")
            result.extend(os.read(self.fd, count - len(result)))
        return bytes(result)

    def write(self, data):
        view = memoryview(data)
        while view:
            if not select.select([], [self.fd], [], 10)[1]:
                raise TimeoutError("UART write timed out")
            try:
                view = view[os.write(self.fd, view):]
            except BlockingIOError:
                continue


def ack(serial, timeout=10):
    result = serial.read(timeout=timeout)
    if result == b"E":
        code = serial.read()[0]
        raise RuntimeError(f"Boot ROM rejected command: error {code}")
    if result != b"K":
        raise RuntimeError(f"Unexpected boot response {result!r}; wait for 'RAPT ready' before uploading")


def load(serial, address, data):
    for offset in range(0, len(data), CHUNK):
        chunk = data[offset:offset + CHUNK]
        serial.write(packet(1, address + offset, len(chunk), zlib.crc32(chunk)) + chunk)
        ack(serial)


def wait_for_rom(serial):
    """Echo the banner while waiting for the RAPT packet loader."""
    tail = b""
    while not tail.endswith(b"RAPT ready\r\n"):
        value = serial.read(timeout=60)
        os.write(1, value)
        tail = (tail + value)[-32:]


def start_stage(serial, stage, address):
    """Upload a RAM loader and transfer control to it using RAPT op 2."""
    termios.tcflush(serial.fd, termios.TCIFLUSH)
    load(serial, address, stage.read_bytes())
    serial.write(packet(2, address, 0))
    ack(serial)


def stream_console(serial):
    while True:
        if select.select([serial.fd], [], [], 1)[0]:
            os.write(1, os.read(serial.fd, 4096))


def number(value):
    return int(value, 0)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--port", required=True)
    parser.add_argument("--baud", type=int, default=115200)
    parser.add_argument("--image", action="append", default=[], metavar="ADDRESS:FILE")
    parser.add_argument("--entry", type=number)
    parser.add_argument("--dtb", type=number, default=0)
    parser.add_argument("--memtest", metavar="ADDRESS:LENGTH", help="destructively test the specified RAM range")
    parser.add_argument("--wait-ready", action="store_true", help="wait for boot banner after a board reset")
    parser.add_argument("--warm-reboot", action="store_true",
                        help="pack images into reserved DDR4 for autonomous warm reboot and boot via op 4")
    parser.add_argument("--warm-reboot-addr", type=number, default=WARM_REBOOT_ADDR,
                        help="reserved physical RAM base for the warm-reboot bundle")
    parser.add_argument("--console", action="store_true", help="stream UART output after commands")
    args = parser.parse_args()
    # Validate and read every input before contacting the board.
    images = []
    for item in args.image:
        address, path = item.split(":", 1)
        address, data = number(address), Path(path).read_bytes()
        if not data or address < 0x80000000 or address + len(data) > 0x100000000:
            parser.error(f"image is empty or outside the physical RAM window: {item}")
        images.append((address, data, path))
    for i, (address, data, path) in enumerate(images):
        for other, content, name in images[:i]:
            if max(address, other) < min(address + len(data), other + len(content)):
                parser.error(f"overlapping images: {path} and {name}")
    if args.entry is not None and (args.entry < 0x80000000 or args.entry >= 0x100000000 or args.entry & 1):
        parser.error("entry must be an aligned 32-bit RAM address")
    if args.dtb and (args.dtb < 0x80000000 or args.dtb >= 0x100000000 or args.dtb & 7):
        parser.error("DTB must be an 8-byte aligned 32-bit RAM address")
    memtest = tuple(map(number, args.memtest.split(":"))) if args.memtest else None
    if memtest and (len(memtest) != 2 or memtest[0] & 3 or memtest[1] & 3 or
                    memtest[0] < 0x80000000 or memtest[1] <= 0 or sum(memtest) > 0x100000000):
        parser.error("memtest requires an aligned, nonempty RAM range")
    warm_bundle = None
    if args.warm_reboot:
        if args.entry is None or not images:
            parser.error("--warm-reboot requires --entry and at least one --image")
        try:
            warm_bundle = pack_warm_bundle([(a, d) for a, d, _ in images], args.entry, args.dtb,
                                           base=args.warm_reboot_addr)
        except ValueError as exc:
            parser.error(str(exc))
    serial = Serial(args.port, args.baud)
    try:
        if args.wait_ready:
            wait_for_rom(serial)
        else:
            # Drain stale banner bytes; callers must already have seen ready.
            termios.tcflush(serial.fd, termios.TCIFLUSH)
        if memtest:
            serial.write(packet(3, *memtest))
            ack(serial, timeout=300)
            print("Memory test passed")
        if warm_bundle is not None:
            load(serial, args.warm_reboot_addr, warm_bundle)
            print(f"Loaded warm-reboot bundle ({len(warm_bundle)} bytes) at "
                  f"{args.warm_reboot_addr:#x}", flush=True)
            serial.write(packet(4, args.warm_reboot_addr, 0))
            ack(serial, timeout=30)
        else:
            for address, data, path in images:
                load(serial, address, data)
                print(f"Loaded {len(data)} bytes at {address:#x}: {path}", flush=True)
            if args.entry is not None:
                serial.write(packet(2, args.entry, args.dtb))
                ack(serial)
        if args.console:
            stream_console(serial)
    finally:
        serial.close()


if __name__ == "__main__":
    try:
        main()
    except KeyboardInterrupt:
        pass
    except (OSError, ValueError, RuntimeError, TimeoutError) as exc:
        raise SystemExit(str(exc)) from exc
