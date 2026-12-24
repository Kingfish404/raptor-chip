#!/usr/bin/env python3
"""Check RAPT_AXI_OBSERVE traces from mem_bus.S and summarize cold DRAM traffic."""

import argparse
from collections import Counter, defaultdict, deque
from pathlib import Path
from statistics import mean


def check_writes(path, requests, data, responses, width):
    # AW and W are independent. W has no ID and stays in AW order.
    uart = bytearray()
    spans = []
    for wid, addr, size, length, burst, _ in requests:
        responses[wid] -= 1
        if addr == 0x10000000:
            _, value, mask, last = data.popleft()
            if size or length or mask != 1 or not last:
                raise ValueError(f"{path} invalid UART write")
            uart.append(value & 255)
            continue

        # With no L2 the legacy L1D issues eight independent writes per
        # dirty line. A wide line writeback must instead use a single AW.
        shape = (4, 3, 1) if width == 128 else (3, 0, 0)
        if (size, length, burst) != shape or addr % ((length + 1) << size):
            raise ValueError(f"{path} unexpected AW at {addr:#x}")
        first = data[0][0]
        for beat in range(length + 1):
            cycle, _, mask, last = data.popleft()
            if mask != (1 << (width // 8)) - 1 or last != (beat == length):
                raise ValueError(f"{path} invalid W at cycle {cycle}")
        spans.append(cycle - first + 1)
    if data or any(responses.values()):
        raise ValueError(f"{path} unmatched write transactions")
    if spans:
        print(f"  DRAM writes {len(spans)}  W span min {min(spans)} max {max(spans)}")
    return [int(x, 16) for x in uart.splitlines()]


def measure(path):
    reads = defaultdict(deque)
    cold = {}
    widths = set()
    requests = []
    data = deque()
    responses = Counter()
    success = False
    for line in path.read_text(errors="replace").splitlines():
        success |= "HIT GOOD TRAP" in line
        _, marker, trace = line.partition("AXI_OBS ")
        if not marker:
            continue
        cycle, event, *args = trace.split()
        cycle = int(cycle)
        fields = [int(x, 16) for x in args]
        if event == "AR":
            rid, addr, size, length, burst, _ = fields
            if 0x80010000 <= addr < 0x80020000 and (size, length, burst) not in (
                (3, 7, 1), (4, 3, 1)
            ):
                raise ValueError(f"{path} unexpected AR at {addr:#x}")
            reads[rid].append((addr, size, length, cycle, []))
        elif event == "R":
            rid, resp, last = fields
            addr, size, length, issued, beats = reads[rid][0]
            beats.append(cycle)
            if resp or last != (len(beats) == length + 1):
                raise ValueError(f"{path} invalid R at cycle {cycle}")
            if last:
                reads[rid].popleft()
                if 0x80010000 <= addr < 0x80020000:
                    if addr % 64 or len(beats) << size != 64 or addr in cold:
                        raise ValueError(f"{path} unexpected refill at {addr:#x}")
                    cold[addr] = (issued, beats[0], beats[-1])
                    widths.add(8 << size)
        elif event == "AW":
            requests.append(fields)
        elif event == "W":
            data.append((cycle, *fields))
        elif event == "B":
            wid, resp = fields
            if resp:
                raise ValueError(f"{path} invalid B at cycle {cycle}")
            responses[wid] += 1
    if not success or len(cold) != 1024 or len(widths) != 1 or any(reads.values()):
        raise ValueError(f"{path} incomplete run ({len(cold)} cold lines, widths {widths})")
    width = widths.pop()
    print(path.name, "bus bits", width)
    read, copy, fill = check_writes(path, requests, data, responses, width)
    starts, firsts, lasts = zip(*cold.values())
    span = max(lasts) - min(starts) + 1
    delays = [f - a for a, f, _ in cold.values()]
    durations = [l - a for a, _, l in cold.values()]
    transfers = [l - f + 1 for _, f, l in cold.values()]
    for name, cycles in zip(("read", "memcpy", "memset", "outer"), (read, copy, fill, span)):
        print(f"  {name:<8} {cycles:>7} cycles   {65536 / cycles:.6f} B/cycle")
    for name, samples in zip(("AR to R", "AR to RLAST", "R span"), (delays, durations, transfers)):
        print(f"  {name:<12} min {min(samples)} mean {mean(samples):.6f} max {max(samples)}")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("logs", type=Path, nargs="+")
    for log in parser.parse_args().logs:
        measure(log)
