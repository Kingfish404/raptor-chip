"""Run the RV64 Sv39/Sv48 and VS/G translation guest on the NEMU reference."""

import argparse
import ctypes
import json
from pathlib import Path

from isa._h_gstage import EXTENSION, SSNPM, VECTOR
from lib.reference import ISAAPI, Reference

SMNPM = 1 << 4
ZICCLSM_VECTOR = 1 << 11


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--reference", type=Path, required=True)
    parser.add_argument("--image", type=Path, required=True)
    parser.add_argument("--output", type=Path, required=True)
    args = parser.parse_args()

    lib = ctypes.CDLL(str(args.reference.resolve()))
    query = lib.nemu_difftest_isa_query
    query.argtypes = [ctypes.c_uint32, ctypes.c_uint32]
    query.restype = ctypes.POINTER(ISAAPI)
    api = query(1, ctypes.sizeof(ISAAPI)).contents
    required = EXTENSION | SSNPM | SMNPM | VECTOR | ZICCLSM_VECTOR
    if api.xlen != 64 or api.configure(required):
        raise RuntimeError("RV64 H, pointer masking and misaligned vector access required")
    ref = Reference(args.reference, 64)
    ref.reset()
    state = ref.state
    ref.write(0x80000000, args.image.read_bytes())
    state.pc[0] = 0x80000000
    # Stop before the platform finisher store. The shared reference has no
    # MMIO devices and the same guest reports its status in mscratch first.
    for steps in range(1, 2001):
        ref.lib.difftest_exec(1)
        if state.mscratch[0]:
            break
    report = {key: hex(getattr(state, key)[0]) for key in
              ("pc", "mcause", "mepc", "mtval", "satp", "mscratch")}
    report.update(steps=steps, stage=state.gpr[27], passed=state.mscratch[0] == 0x5555)
    args.output.parent.mkdir(parents=True, exist_ok=True)
    args.output.write_text(json.dumps(report, indent=2) + "\n")
    print("PASS" if report["passed"] else "FAIL", "Sv39/Sv48 and Sv48x4", report)
    return int(not report["passed"])


if __name__ == "__main__":
    raise SystemExit(main())
