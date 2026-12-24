#!/usr/bin/env python3
"""Check non-VERIFY l2_write_stream.S logs collected with RAPT_AXI_OBSERVE."""

import argparse
from collections import defaultdict, deque
from pathlib import Path
import re


DEST = 0x80040000
END = DEST + 4096
TRACE = re.compile(r"(AXI|L2)_OBS (\d+) (AR|R|AW|W|B) ([0-9a-fA-F ]+)")


def measure(path, width, expect_rfo):
    log = path.read_text(errors="replace")
    if "HIT GOOD TRAP" not in log or "[difftest] reference ISA mask:" not in log:
        raise ValueError(f"{path} missing Difftest or good trap")
    # On an L2 hit or full install there may be no external write at all.
    source = "L2" if "L2_OBS " in log else "AXI"
    requests = []
    data = deque()
    reads = defaultdict(deque)
    rfo = []
    ar = r = rfo_beats = 0
    for bus, cycle, event, fields in TRACE.findall(log):
        args = [int(token, 16) for token in fields.split()]
        if event == "AR" and bus == "AXI":
            rid, addr, size, length, burst, _ = args
            ar += 1
            dest = DEST <= addr < END
            if dest:
                if addr % 64 or burst != 1 or (length + 1) << size != 64:
                    raise ValueError(f"{path} malformed RFO at {addr:#x}")
                rfo.append(addr)
            reads[rid].append([length + 1, dest])
        elif event == "R" and bus == "AXI":
            rid, resp, last = args
            if not reads[rid]:
                raise ValueError(f"{path} unexpected RID at {cycle}")
            head = reads[rid][0]
            head[0] -= 1
            r += 1
            rfo_beats += head[1]
            if resp or last != (head[0] == 0):
                raise ValueError(f"{path} RRESP/RLAST error at {cycle}")
            if last:
                reads[rid].popleft()
        elif event == "B" and args[1]:
            raise ValueError(f"{path} BRESP error at {cycle}")
        elif bus == source and event == "AW":
            requests.append(args)
        elif bus == source and event == "W":
            data.append(args)

    # AW and W need not arrive together. Pair them in transaction order.
    step = width // 8
    shape = (4, 3, 1) if width == 128 else (step.bit_length() - 1, 0, 0)
    strobed = []
    aw = 0
    for _, addr, size, length, burst, _ in requests:
        dest = DEST <= addr < END
        if dest:
            if (size, length, burst) != shape or addr % ((length + 1) * step):
                raise ValueError(f"{path} incorrect write shape at {addr:#x}")
            aw += 1
        for beat in range(length + 1):
            if not data:
                raise ValueError(f"{path} missing W at {addr:#x}")
            _, mask, last = data.popleft()
            if last != (beat == length):
                raise ValueError(f"{path} WLAST error at {addr:#x}")
            if dest:
                if mask != (1 << step) - 1:
                    raise ValueError(f"{path} incomplete WSTRB at {addr:#x}")
                strobed.append(addr + beat * step)
    if data or sorted(strobed) != list(range(DEST, END, step)):
        raise ValueError(f"{path} unmatched W or incomplete destination coverage")
    expected = list(range(DEST, END, 64)) if expect_rfo else []
    if sorted(rfo) != expected or rfo_beats != len(expected) * 64 // step:
        raise ValueError(f"{path} unexpected destination reads")
    print(f"{path.name} {source} AW={aw} W={len(strobed)} bytes={len(strobed) * step} "
          f"outer AR={ar} R={r} RFO={len(rfo)} RFO_beats={rfo_beats}")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--width", type=int, choices=(32, 64, 128), required=True)
    parser.add_argument("--expect-rfo", action="store_true", help="require one RFO per line")
    parser.add_argument("logs", type=Path, nargs="+")
    options = parser.parse_args()
    for filename in options.logs:
        measure(filename, options.width, options.expect_rfo)
