#!/usr/bin/env python3
"""Shared RV32/RV64 vector integration payloads; all generated files live in --output."""

import argparse
import json
from pathlib import Path
import re
import sys


try:
    from vector_program_sources import PROFILE_SYSTEM, SOURCES
except ImportError:
    from .vector_program_sources import PROFILE_SYSTEM, SOURCES


def smoke(directory, xlen):
    directory.mkdir(parents=True, exist_ok=True)
    program = [
        0x00300213,  # addi x4, x0, 3
        0x000272d7,  # vsetvli x5, x4, e8, m1, tu, mu
        0x5e02b457,  # vmv.v.i v8, 5
        0x00700313,  # addi x6, x0, 7
        0x02834457,  # vadd.vx v8, v8, x6
        0x42802557,  # vmv.x.s x10, v8
        0x00150593,  # addi x11, x10, 1
    ]
    def binary(words):
        return b"".join(word.to_bytes(4, "little") for word in words)
    enable_vs = [0x20000e13, 0x300e2073]  # li t3, 0x200; csrs mstatus, t3
    trace = enable_vs + program + [0x00000013] * 120
    (directory / "trace.bin").write_bytes(binary(trace))
    # A prior scalar store exercises drain; the taken branch skips a poison vector
    # operation. A wrongly issued poison changes the checked scalar result.
    core = enable_vs + [0x00900613, 0x800013b7, 0x00c3a023] + program[:4]
    core += [0x00000463, 0x0280b457] + program[4:] + [0x00100073]
    (directory / "core.bin").write_bytes(binary(core))
    (directory / "boot.bin").write_bytes(binary([0x800002b7, 0x00028067]))
    lines = [f"{0x80000000 + 4*i:08x} {word:08x} {0x80000004 + 4*i:08x}"
             for i, word in enumerate(trace)]
    (directory / "trace.inst").write_text("\n".join(lines) + "\n")
    # Use SRAM when an L2 write-back hit can hide an injected PMEM fault.
    for name, base in (("fault", 0x80001000), ("fault-sram", 0x0f001000)):
        fault = enable_vs + [
            base | 0xb7,  # lui x1, base >> 12
            0xc10272d7,  # vsetivli x5, 4, e32, m1, tu, mu
            0x5e02b457,  # vmv.v.i v8, 5
            0x0200e427,  # vse32.v v8, (x1)
        ] + [0x00000013] * 120
        (directory / f"{name}.bin").write_bytes(binary(fault))
        lines = [f"{0x80000000 + 4*i:08x} {word:08x} {0x80000004 + 4*i:08x}"
                 for i, word in enumerate(fault)]
        (directory / f"{name}.inst").write_text("\n".join(lines) + "\n")
    if xlen == 64:
        memory = enable_vs + [
            0x800013b7, 0x00a00313, 0x0063b023, 0x00b00313, 0x0063b423,
            0xc18172d7, 0x0203f407, 0x0282b457, 0x02038493, 0x0204f427,
            0x0004b503, 0x0084b583,
        ]
    else:
        memory = enable_vs + [
            0x800013b7, 0x00a00313, 0x0063a023, 0x00b00313, 0x0063a223,
            0x00c00313, 0x0063a423, 0x00d00313, 0x0063a623, 0xc10272d7,
            0x0203e407, 0x0282b457, 0x02038493, 0x0204e427, 0x0004a503,
            0x00c4a583,
        ]
    memory += [0x00000013] * 120
    (directory / "memory.bin").write_bytes(binary(memory))
    lines = [f"{0x80000000 + 4*i:08x} {word:08x} {0x80000004 + 4*i:08x}"
             for i, word in enumerate(memory)]
    (directory / "memory.inst").write_text("\n".join(lines) + "\n")


def catalog(output):
    """Exercise the baseline encoding catalogue through real CPU retirement."""
    header = Path(__file__).resolve().parents[1] / "vpu/catalog_entries.h"
    entries = re.findall(r'\{"([^"]+)",0x([0-9a-f]+)u,(true|false),(true|false)\}',
                         header.read_text())
    if len(entries) != 375:
        raise ValueError("Review the baseline V catalogue before changing its scope")
    lines = [".option norvc", ".section .text", ".global _start", "_start:",
             "    la t0, trap_handler", "    csrw mtvec, t0", "    li t0, 0x2200",
             "    csrs mstatus, t0", "    csrr t0, misa", "    li t1, 0x200000",
             "    and t0, t0, t1", "    beqz t0, fail", "    csrr t0, vlenb",
             "    li t1, 16", "    bne t0, t1, fail",
             "    li sp, 0x800f0000", "    li gp, 64",
             "    li s0, 0", "    li t0, -1", "    vsetvli zero, t0, e8, m8, tu, mu",
             "    vmv.v.i v0, -1", "    vmv.v.i v8, -1",
             "    vmv.v.i v16, 0", "    vmv.v.i v24, 0"]
    cases = []
    for name, raw, segment, mask in entries:
        for nf in range(8 if segment == "true" else 1):
            for vm in ((0, 1) if mask == "true" else (1,)):
                for sew in (8, 16, 32, 64):
                    for start in (0, 2):
                        insn = int(raw, 16) | (nf << 29)
                        if mask == "true":
                            insn = (insn & ~(1 << 25)) | (vm << 25)
                        label = f"vector_case_{len(cases)}"
                        lines += [f"    vsetivli zero, 4, e{sew}, m1, tu, mu",
                                  f"    csrwi vstart, {start}", f".global {label}",
                                  label + ":", f"    .word 0x{insn:08x}"]
                        cases.append(dict(label=label, name=name, insn=f"{insn:08x}",
                                          fields=nf+1, vm=vm, sew=sew, vstart=start))
    lines += ["    li a0, VECTOR_SUCCESS_CODE", "    ebreak", "1: j 1b",
              "trap_handler:", "    csrr t0, mcause", "    li t1, 2",
              "    bne t0, t1, fail", "    addi s0, s0, 1", "    csrr t0, mepc",
              "    addi t0, t0, 4", "    csrw mepc, t0", "    mret",
              "fail:", "    li a0, -1", "    ebreak", "    j fail"]
    output.with_suffix(".json").write_text(json.dumps(cases, indent=2) + "\n")
    return "\n".join(lines) + "\n"


def vector_profile(output, xlen):
    """Check the RVA23 vector additions through architectural retirement."""
    sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "nemu"))
    from isa.zvbb import OPERATIONS, expected_value, instruction

    source_a = bytes(8) + bytes((37 * i + 0x81) & 255 for i in range(24))
    source_b = bytes((29 * i + 0x35) & 255 for i in range(32))
    seed = bytes((11 * i + 0xa5) & 255 for i in range(64))
    predicate = bytes([0x55, 0x05] + [0] * 14)
    scalar = 0x88776655f102030b & ((1 << xlen) - 1)
    signed_scalar = scalar - (1 << xlen) if scalar >> (xlen - 1) else scalar
    lines = [".option norvc", ".section .text", ".global _start", "_start:",
             "    la t0, trap_handler", "    csrw mtvec, t0", "    li t0, 0x2200",
             "    csrs mstatus, t0", "    li s2, 1", "    li s3, 0",
             "    la s0, destination_seed", "    la s1, observed",
             "    la t1, source_a", "    vl2re8.v v8, (t1)",
             "    la t1, source_b", "    vl2re8.v v16, (t1)",
             "    la t1, predicate", "    vl1re8.v v0, (t1)"]
    tables = {"source_a": source_a, "source_b": source_b,
              "destination_seed": seed, "predicate": predicate}
    cases = []
    for sew in range(4):
        width = 1 << sew
        for lmul in (-1, 0, 1):
            vl = min(11, (16 << max(lmul, 0)) >> max(-lmul, 0) >> sew)
            if sew == 3 and lmul < 0:
                continue
            vtype = (sew << 3) | (lmul & 7)  # tu, mu
            for name, funct6, form, src1 in OPERATIONS:
                widening = name.startswith("vwsll")
                if widening and sew == 3:
                    continue
                groups = 1 << max(0, lmul + int(widening))
                length = 16 * groups
                result_width = width * (2 if widening else 1)
                for masked, start in ((False, 0), (True, 0), (False, 1)):
                    index = len(cases)
                    label = f"expected_{index}"
                    expected = bytearray(seed[:length])
                    for element in range(start, vl):
                        if masked and not predicate[element // 8] >> (element % 8) & 1:
                            continue
                        offset = element * width
                        value = int.from_bytes(source_a[offset:offset + width], "little")
                        operand = signed_scalar
                        if form == 0:
                            operand = int.from_bytes(source_b[offset:offset + width], "little")
                        if form == 3:
                            operand = src1 | (32 if name == "vror.vi-high" else 0)
                        bits = expected_value(name, value, operand, 8 * width)
                        dest = element * result_width
                        expected[dest:dest + result_width] = bits.to_bytes(result_width, "little")
                    tables[label] = expected
                    encoded = instruction(funct6, int(not masked), 8, src1, form, 24)
                    cases.append(dict(name=name, sew=8 * width, lmul=lmul, vl=vl,
                                      masked=masked, vstart=start, insn=f"{encoded:08x}"))
                    lines += [f"    li s2, {index + 1}", f"    vl{groups}re8.v v24, (s0)",
                              f"    li t0, {vl}", f"    li t1, {vtype}", "    vsetvl t0, t0, t1",
                              f"    li t1, {vl}", "    bne t0, t1, fail",
                              f"    csrwi vstart, {start}", f"    li t0, {scalar:#x}",
                              f"    .word {encoded:#010x}", "    csrr t0, vstart",
                              "    bnez t0, fail", f"    vs{groups}r.v v24, (s1)",
                              f"    la a1, {label}", f"    li a2, {length}", "    jal check_bytes"]

    wide = instruction(0x12, 1, 8, 12, 1, 24)
    narrow = instruction(0x12, 1, 8, 20, 1, 24)
    tables["half_source"] = b"".join(value.to_bytes(2, "little") for value in
                                    (0, 0x8000, 1, 0x03ff, 0x7bff, 0x7c00, 0x7e55, 0x7c01))
    tables["single_source"] = b"".join(value.to_bytes(4, "little") for value in
                                      (0x3f801000, 0xbf801000, 0x33000000, 0x33800000,
                                       0x47800000, 0xc7800000, 0x7fc12345, 0xff812345))
    widened = (0, 0x80000000, 0x33800000, 0x387fc000, 0x477fe000,
               0x7f800000, 0x7fc00000, 0x7fc00000)
    narrow_results = (
        (0x3c00, 0xbc00, 0, 1, 0x7c00, 0xfc00, 0x7e00, 0x7e00),  # RNE
        (0x3c00, 0xbc00, 0, 1, 0x7bff, 0xfbff, 0x7e00, 0x7e00),  # RTZ
        (0x3c00, 0xbc01, 0, 1, 0x7bff, 0xfc00, 0x7e00, 0x7e00),  # RDN
        (0x3c01, 0xbc00, 1, 1, 0x7c00, 0xfbff, 0x7e00, 0x7e00),  # RUP
        (0x3c01, 0xbc01, 1, 1, 0x7c00, 0xfc00, 0x7e00, 0x7e00),  # RMM
    )
    # Raptor ignores frm on exact widening. Include the three reserved
    # encodings in the result, restart, masking and exception-flag checks.
    paths = [(wide, "half_source", 4, rm, widened, (0, 0, 0, 0, 0, 0, 0, 16))
             for rm in range(8)]
    paths += [(narrow, "single_source", 2, rm, result, (1, 1, 3, 0, 5, 5, 0, 16))
              for rm, result in enumerate(narrow_results)]
    for encoded, source, width, rm, values, flags in paths:
        for masked, start, vl in ((False, 0, 8), (True, 0, 8), (False, 3, 7),
                                  (False, 8, 8), (False, 0, 0)):
            index = len(cases)
            label = f"expected_{index}"
            groups = width // 2
            length = 16 * groups
            expected = bytearray(seed[:length])
            masked_insn = encoded & ~(1 << 25) if masked else encoded
            fflags = 8  # Check that accrued flags from earlier instructions are preserved.
            for element in range(start, vl):
                if masked and not predicate[0] >> element & 1:
                    continue
                offset = element * width
                expected[offset:offset + width] = values[element].to_bytes(width, "little")
                fflags |= flags[element]
            tables[label] = expected
            cases.append(dict(name="vfwcvt.f.f.v" if width == 4 else "vfncvt.f.f.w", sew=16, lmul=0,
                              vl=vl, masked=masked, vstart=start, frm=rm, fflags=fflags,
                              insn=f"{masked_insn:08x}"))
            lines += [f"    li s2, {index + 1}", f"    vl{groups}re8.v v24, (s0)",
                      f"    la t1, {source}", f"    vl{3 - groups}re8.v v8, (t1)",
                      f"    vsetivli t0, {vl}, e16, m1, tu, mu", f"    li t1, {vl}",
                      "    bne t0, t1, fail", f"    csrwi frm, {rm}", "    csrwi fflags, 8",
                      f"    csrwi vstart, {start}", f"    .word {masked_insn:#010x}",
                      "    csrr t0, fflags", f"    li t1, {fflags}", "    bne t0, t1, fail",
                      "    csrr t0, vstart", "    bnez t0, fail", f"    vs{groups}r.v v24, (s1)",
                      f"    la a1, {label}", f"    li a2, {length}", "    jal check_bytes"]

    illegal = ((0x00, instruction(0x01, 1, 8, 3, 3, 24)),  # vandn.vi
               (0x00, instruction(0x12, 1, 8, 11, 2, 24)),  # reserved unary
               (0x18, instruction(0x35, 1, 8, 3, 3, 24)),  # widened EEW > ELEN
               (0x00, instruction(0x35, 1, 8, 3, 3, 8)),  # low overlap
               (0x00, instruction(0x12, 0, 8, 8, 2, 0)),  # masked write to v0
               (0x01, instruction(0x01, 1, 9, 16, 0, 24)),  # unaligned source
               (0x08, instruction(0x12, 1, 8, 21, 1, 24)),  # half vfncvt.rod
               (0x08, instruction(0x00, 1, 8, 16, 1, 24)),  # half vfadd
               (0x08, instruction(0x12, 1, 8, 12, 1, 25)),  # unaligned widened destination
               (0x00, wide), (0x18, narrow))
    for index, (vtype, encoded) in enumerate(illegal):
        label = f"illegal_{index}"
        lines += [f"    li s2, {len(cases) + index + 1}", "    li t0, 2",
                  f"    li t1, {vtype}", "    vsetvl zero, t0, t1", f"    la s3, {label}",
                  label + ":", f"    .word {encoded:#010x}", "    bnez s3, fail"]
    # The trap handler clobbers t0. Keep the FS/VS restore mask in s4.
    # Narrowing uses dynamic rounding and must reject a reserved frm.
    disabled = ((wide, "li s4, 0x6000", "csrc mstatus, s4", "csrs mstatus, s4"),
                (wide, "li s4, 0x0600", "csrc mstatus, s4", "csrs mstatus, s4"),
                (narrow, "csrwi frm, 5", "nop", "csrwi frm, 0"))
    for index, (encoded, prepare, before, restore) in enumerate(disabled, len(illegal)):
        label = f"illegal_{index}"
        lines += [f"    li s2, {len(cases) + index + 1}", "    vsetivli zero, 8, e16, m1, tu, mu",
                  "    csrwi frm, 0", "    " + prepare, "    " + before, f"    la s3, {label}",
                  label + ":", f"    .word {encoded:#010x}", "    bnez s3, fail", "    " + restore]
    lines += ["    li a0, VECTOR_SUCCESS_CODE", "    ebreak", "1: j 1b",
              "check_bytes:", "    mv a3, s1", "2: lbu t0, (a3)", "    lbu t1, (a1)",
              "    bne t0, t1, fail", "    addi a3, a3, 1", "    addi a1, a1, 1",
              "    addi a2, a2, -1", "    bnez a2, 2b", "    ret",
              "trap_handler:", "    beqz s3, fail", "    csrr t0, mcause", "    li t1, 2",
              "    bne t0, t1, fail", "    csrr t0, mepc", "    bne t0, s3, fail",
              f"    {'lwu' if xlen == 64 else 'lw'} t1, (t0)", "    csrr t2, mtval",
              "    bne t1, t2, fail", "    addi t0, t0, 4", "    csrw mepc, t0",
              "    li s3, 0", "    mret", "fail:", "    addi a0, s2, 16", "    ebreak", "    j fail"]
    for name, data in tables.items():
        lines += [".balign 16", name + ":"]
        for offset in range(0, len(data), 16):
            lines.append("    .byte " + ",".join(str(value) for value in data[offset:offset + 16]))
    lines += [".balign 64", "observed:", "    .space 64"]
    output.with_suffix(".json").write_text(json.dumps(cases, indent=2) + "\n")
    return "\n".join(lines) + "\n"


def zfa_profile(output):
    """Use the reference test's independent expected values on the full core."""
    sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "nemu"))
    from isa.zfa import generate_cases

    cases = []
    sentinel = 0x1122334455667788

    def add(name, code, width=64, lhs=0, rhs=0, result=0, flags=0, integer=False,
            illegal=False, fs=1, frm=0, missing=0, raw=False, registers=None,
            requires_extension=True):
        if missing:
            # Raptor's implemented MISA extensions are read-only.
            return
        if width == 32 and not raw:
            lhs |= 0xffffffff00000000
            rhs |= 0xffffffff00000000
        expected_fp = sentinel if integer or illegal else result
        if width == 32 and not (integer or illegal):
            expected_fp |= 0xffffffff00000000
        expected_int = result if integer and not illegal else 0x76543210
        expected_fs = 3 if not illegal and (not integer or flags) else fs
        fcsr = (frm << 5) | 8
        expected_fcsr = fcsr | (0 if illegal else flags)
        control = (fcsr, fs << 13, expected_fcsr, expected_fs, int(illegal))
        cases.append(dict(name=name, code=code, values=(lhs, rhs, expected_fp, expected_int),
                          control=control))

    generate_cases(64, True, add)
    body = """
    .option norvc
    .option norelax
    .section .text
    .globl _start
_start:
    la t0, trap
    csrw mtvec, t0
    li s6, 0x6000
    csrs mstatus, s6
    la s0, zfa_data
    la s4, zfa_code
    li s1, CASE_COUNT
    li s2, 16
    li s5, 0x1122334455667788
zfa_next:
    fld f1, 0(s0)
    fld f2, 8(s0)
    fmv.d.x f3, s5
    li gp, 0x76543210
    lw t0, 32(s0)
    csrw fcsr, t0
    lw t0, 36(s0)
    csrc mstatus, s6
    csrs mstatus, t0
    lw s3, 48(s0)
    jr s4
zfa_check:
    bnez s3, fail
    csrr t0, mstatus
    srli t0, t0, 13
    andi t0, t0, 3
    lw t1, 44(s0)
    bne t0, t1, fail
    csrs mstatus, s6
    csrr t0, fcsr
    lw t1, 40(s0)
    bne t0, t1, fail
    fmv.x.d t0, f3
    ld t1, 16(s0)
    bne t0, t1, fail
    ld t1, 24(s0)
    bne gp, t1, fail
    addi s0, s0, 56
    addi s4, s4, 8
    addi s2, s2, 1
    addi s1, s1, -1
    bnez s1, zfa_next
    li a0, VECTOR_SUCCESS_CODE
    ebreak
    j fail
trap:
    beqz s3, fail
    csrr t0, mcause
    li t1, 2
    bne t0, t1, fail
    csrr t0, mepc
    bne t0, s4, fail
    lwu t1, 0(s4)
    csrr t2, mtval
    bne t1, t2, fail
    addi t0, t0, 4
    csrw mepc, t0
    li s3, 0
    mret
fail:
    mv a0, s2
    ebreak
    j fail
zfa_code:
"""
    code = [f"    .word {case['code']:#010x}\n    j zfa_check" for case in cases]
    data = [".balign 8", "zfa_data:"]
    for case in cases:
        dwords = [f"{value & ((1 << 64) - 1):#x}" for value in case["values"]]
        words = [str(item) for item in (*case["control"], 0)]
        data.append("    .dword " + ", ".join(dwords))
        data.append("    .word " + ", ".join(words))
    output.with_suffix(".json").write_text(json.dumps(cases, indent=2) + "\n")
    return "\n".join([body.replace("CASE_COUNT", str(len(cases))), *code, *data, ""])



def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("source", choices=("smoke", "catalog", "profile", "zfa", "profile-system", *SOURCES))
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("--xlen", type=int, choices=(32, 64), default=32)
    parser.add_argument("--success-code", type=int, choices=(0, 10), default=10,
                        help="NPC exits on zero; the directed RTL harness expects ten")
    args = parser.parse_args()
    if args.source == "smoke":
        smoke(args.output, args.xlen)
    else:
        args.output.parent.mkdir(parents=True, exist_ok=True)
        if args.source == "catalog":
            source = catalog(args.output)
        elif args.source == "profile":
            source = vector_profile(args.output, args.xlen)
        elif args.source == "zfa":
            if args.xlen != 64:
                parser.error("zfa requires RV64")
            source = zfa_profile(args.output)
        elif args.source == "profile-system":
            if args.xlen != 64:
                parser.error("profile-system requires RV64")
            source = PROFILE_SYSTEM
        else:
            source = SOURCES[args.source]
        source = source.replace("li a0, 10", "li a0, VECTOR_SUCCESS_CODE")
        source = source.replace("? 10 : -1", "? VECTOR_SUCCESS_CODE : -1")
        args.output.write_text(f"#define VECTOR_SUCCESS_CODE {args.success_code}\n" + source)


if __name__ == "__main__":
    main()
