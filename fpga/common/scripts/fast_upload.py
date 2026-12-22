#!/usr/bin/env python3
"""RAM-resident UART loader; console/ROM remain at 115200 baud."""
import array
import fcntl
import hashlib
import json
from pathlib import Path
import subprocess
import sys
import termios
import time

COMMON = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(COMMON / "scripts"))
from upload import (STAGE_ADDRESS, Serial, build_stage, jump, load, start_stage,
                    stream_console, wait_for_rom)


def baudrate(serial, baud):
    """Linux termios2 supports exact rates such as 312500 (50 MHz / 16 / 10)."""
    if not sys.platform.startswith("linux"):
        raise RuntimeError("fast UART upload requires Linux termios2")
    value = array.array("I", [0] * 11)
    fcntl.ioctl(serial.fd, 0x802c542a, value, True)  # TCGETS2, 44-byte termios2
    value[2] = (value[2] & ~0x100f) | 0x1000       # CBAUD / BOTHER
    value[9] = value[10] = baud
    fcntl.ioctl(serial.fd, 0x402c542b, value)       # TCSETS2


def build(directory, clock_hz, baud, cross="riscv64-unknown-elf-"):
    if baud <= 0 or clock_hz % (16 * baud) or not 1 <= clock_hz // (16 * baud) <= 65535:
        raise ValueError("upload baud must divide the UART clock exactly")
    source = COMMON / "firmware/boot.c"
    sources = (Path(__file__), COMMON / "scripts/upload.py", source, source.with_name("start.S"))
    inputs = {"clock_hz": clock_hz, "baud": baud,
              "compiler": subprocess.check_output([cross + "gcc", "--version"], text=True),
              "sources": {p.name: hashlib.sha256(p.read_bytes()).hexdigest() for p in sources}}
    key = hashlib.sha256(json.dumps(inputs, sort_keys=True).encode()).hexdigest()[:20]
    out = directory / key
    out.mkdir(parents=True, exist_ok=True)
    binary = out / "loader.bin"
    if (out / "manifest.json").exists():
        saved = json.loads((out / "manifest.json").read_text())
        if saved["inputs"] == inputs and saved["sha256"] == hashlib.sha256(binary.read_bytes()).hexdigest():
            return binary
        raise RuntimeError("RAM loader artifact changed")
    (out / "fpga_map.h").write_text(
        '#define FPGA_BOARD_STRING "RAM loader"\n'
        '#define FPGA_XLEN_STRING "64"\n#define UART_BASE 0x10000000u\n'
        '#define RAM_BASE 0x80000000u\n#define RAM_BYTES 0x80000000u\n'
        f"#define UART_DIVISOR {clock_hz // (16 * baud)}u\n")
    binary = build_stage(out, source, cross, xlen=64, optimize="-Os", sram_kib=8, stack_bytes=2048)
    manifest = {"inputs": inputs, "sha256": hashlib.sha256(binary.read_bytes()).hexdigest()}
    (out / "manifest.json").write_text(json.dumps(manifest, indent=2) + "\n")
    return binary


def upload(port, firmware, dtb, stage, baud, *, wait_ready=False, console=False):
    payload = firmware.read_bytes()
    if 0x80000000 + len(payload) >= STAGE_ADDRESS:
        raise ValueError("firmware overlaps the RAM loader")
    serial = Serial(port)
    try:
        if wait_ready:
            wait_for_rom(serial)
        start_stage(serial, stage, STAGE_ADDRESS)
        baudrate(serial, baud)
        # Switching the USB UART can straddle the RAM loader's banner. Drain
        # that banner; the framed protocol resynchronizes on the next RAPT.
        time.sleep(0.25)
        termios.tcflush(serial.fd, termios.TCIFLUSH)
        print(f"RAM loader active; uploading {len(payload)} bytes at {baud} baud", flush=True)
        started = time.monotonic()
        for offset in range(0, len(payload), 1024 * 1024):
            chunk = payload[offset:offset + 1024 * 1024]
            load(serial, 0x80000000 + offset, chunk)
            print(f"Uploaded {offset + len(chunk)}/{len(payload)} bytes "
                  f"({time.monotonic() - started:.1f}s)", flush=True)
        load(serial, 0x8fff0000, dtb.read_bytes())
        jump(serial, 0x80000000, 0x8fff0000)
        baudrate(serial, 115200)
        print("Starting OpenSBI/Linux; console is 115200 baud", flush=True)
        if console:
            stream_console(serial)
    finally:
        serial.close()
