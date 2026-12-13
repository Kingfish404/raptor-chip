"""Exercise opt-in RV64 VS/G-stage HLV/HSV through the DiffTest ABI."""

import argparse
import ctypes
import hashlib
import json
from pathlib import Path

from isa._h_gstage import (
    CBO_CLEAN, CBO_ZERO, EXTENSION, HCOUNTEREN, HEDELEG, HENVCFG, HFENCE_GVMA,
    HFENCE_VVMA, HGATP, HGEIE, HGEIP, HIDELEG, HIE, HINVAL_GVMA, HINVAL_VVMA,
    HIP, HLV_W, HLVX_HU, HLVX_WU, HSTATUS, HSV_W, HTIMEDELTA, HTINST, HTVAL,
    HVIP, HGStageContext, MCAUSE, MCOUNTEREN, MENVCFG, MIDELEG, MIE, MIP,
    MTINST, MTVAL2, SCOUNTEREN, SENVCFG, SSNPM, SSTATUS, SVNAPOT, TIME, VECTOR,
    VSATP, VSCAUSE, VSEPC, VSIE, VSIP, VSSTATUS, VSTIMECMP, VSTVEC,
)
from isa._h_gstage.env_and_multi import (
    run_env_and_vector_checks, run_multihart_checks,
)
from isa._h_gstage.translation import run_translation_checks
from isa._h_gstage.traps import run_csr_interrupt_checks, run_trap_checks
from lib.reference import ISAAPI, Reference


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--reference", type=Path, required=True)
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("--xlen", type=int, choices=(32, 64), default=64)
    parser.add_argument("--enable", action="store_true")
    parser.add_argument("--multihart", action="store_true",
                        help="also exercise the two-hart state-copy ABI")
    parser.add_argument("--svnapot", action="store_true")
    parser.add_argument("--pointer-mask", action="store_true")
    parser.add_argument("--vector", action="store_true")
    args = parser.parse_args()
    if args.enable and args.xlen != 64:
        parser.error("G-stage preview requires RV64")
    if args.multihart and not args.enable:
        parser.error("multi-hart state checks require the hypervisor extension")
    if args.pointer_mask and not args.enable:
        parser.error("pointer masking requires the G-stage preview")
    if args.svnapot and not args.enable:
        parser.error("Svnapot guest checks require the G-stage preview")
    if args.vector and not args.enable:
        parser.error("vector guest checks require the G-stage preview")

    library = ctypes.CDLL(str(args.reference.resolve()))
    query = library.nemu_difftest_isa_query
    query.argtypes = [ctypes.c_uint32, ctypes.c_uint32]
    query.restype = ctypes.POINTER(ISAAPI)
    api = query(1, ctypes.sizeof(ISAAPI)).contents
    rows = []

    def check(name, actual, expected):
        rows.append(dict(name=name, actual=actual, expected=expected,
                         passed=actual == expected))

    check("supported", bool(api.supported & EXTENSION), args.xlen == 64)
    enabled_extensions = (EXTENSION | (SVNAPOT if args.svnapot else 0) |
                          (SSNPM if args.pointer_mask else 0) |
                          (VECTOR if args.vector else 0)) if args.enable else 0
    check("configure", api.configure(enabled_extensions), 0)
    reference = Reference(args.reference, args.xlen)
    check("locked", query(1, ctypes.sizeof(ISAAPI)).contents.locked, 1)
    check("late-config-rejected", api.configure(0), -1)
    ctx = HGStageContext(library, reference, args, rows)
    state = ctx.state

    reference.reset()
    check("misa-h", bool(state.misa[0] & (1 << 7)), args.enable)
    ctx.write_csr(0x301, 0)
    check("misa-write-zero-preserves-h",
          bool(ctx.read_csr(0x301)[0] & (1 << 7)), args.enable)
    ctx.write_csr(0x301, 1 << 7)
    check("misa-write-h-preserves-mode",
          bool(ctx.read_csr(0x301)[0] & (1 << 7)), args.enable)
    if not args.enable:
        for csr in (HGATP, HSTATUS, HEDELEG, HIDELEG, HIE, HIP, HVIP,
                    HTIMEDELTA, HCOUNTEREN, HGEIE, HGEIP, HENVCFG, HTVAL,
                    HTINST, MTVAL2, MTINST, VSSTATUS, VSIE, VSIP, VSTIMECMP,
                    VSATP):
            _, pc = ctx.read_csr(csr)
            check(f"disabled-csr-{csr:x}", [state.mcause[0], state.mepc[0]],
                  [2, pc])
        pc = ctx.execute("disabled-hlv", HLV_W)
        check("disabled-hlv", [state.mcause[0], state.mepc[0]], [2, pc])
        for name, opcode in (("hu", HLVX_HU), ("wu", HLVX_WU)):
            pc = ctx.execute(f"disabled-hlvx-{name}", opcode)
            check(f"disabled-hlvx-{name}", [state.mcause[0], state.mepc[0]],
                  [2, pc])
        for name, opcode in (("hfence-vvma", HFENCE_VVMA),
                             ("hinval-vvma", HINVAL_VVMA)):
            pc = ctx.execute(f"disabled-{name}", opcode)
            check(f"disabled-{name}", [state.mcause[0], state.mepc[0]],
                  [2, pc])
    else:
        run_csr_interrupt_checks(ctx)
        run_translation_checks(ctx)
        run_trap_checks(ctx)
        run_env_and_vector_checks(ctx)

    if args.enable and args.multihart:
        run_multihart_checks(ctx)

    failures = [row for row in rows if not row["passed"]]
    args.output.parent.mkdir(parents=True, exist_ok=True)
    args.output.write_text(json.dumps(dict(
        xlen=args.xlen, enabled=args.enable, svnapot=args.svnapot,
        pointer_mask=args.pointer_mask,
        vector=args.vector,
        multihart=args.multihart,
        reference_sha256=hashlib.sha256(args.reference.read_bytes()).hexdigest(),
        checker_sha256=hashlib.sha256(Path(__file__).read_bytes()).hexdigest(),
        cases=rows, failures=len(failures)), indent=2) + "\n")
    for failure in failures:
        print("FAIL", failure)
    print(f"NEMU_H_GSTAGE cases={len(rows)} failures={len(failures)} "
          f"xlen={args.xlen} enabled={args.enable}")
    return bool(failures)


if __name__ == "__main__":
    raise SystemExit(main())
