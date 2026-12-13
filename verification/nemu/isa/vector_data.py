"""Check opt-in V128 integer arithmetic, masks, memory and vector-state API."""
import argparse
import ctypes
import hashlib
import json
from pathlib import Path

from isa._vector_data import (
    VectorAPI, VectorDataContext, VectorState, fof_instruction,
    group_move_instruction, indexed_instruction, instruction,
    mask_instruction, memory_instruction, segment_instruction,
    strided_instruction, whole_instruction,
)
from isa._vector_data.arith_mask_cases import run_arith_mask_cases
from isa._vector_data.fp_cases import run_fp_cases
from isa._vector_data.memory_cases import run_memory_cases
from lib.reference import ISAAPI, Reference

__all__ = [
    'VectorAPI', 'VectorState', 'fof_instruction', 'group_move_instruction',
    'indexed_instruction', 'instruction', 'mask_instruction',
    'memory_instruction', 'segment_instruction', 'strided_instruction',
    'whole_instruction', 'main',
]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--reference', type=Path, required=True)
    parser.add_argument('--output', type=Path, required=True)
    parser.add_argument('--xlen', type=int, choices=(32, 64), required=True)
    args = parser.parse_args()
    library = ctypes.CDLL(str(args.reference.resolve()))
    isa_query = library.nemu_difftest_isa_query
    isa_query.argtypes = [ctypes.c_uint32, ctypes.c_uint32]
    isa_query.restype = ctypes.POINTER(ISAAPI)
    isa_api = isa_query(1, ctypes.sizeof(ISAAPI)).contents
    vector_query = library.nemu_difftest_vector_query
    vector_query.argtypes = [ctypes.c_uint32, ctypes.c_uint32]
    vector_query.restype = ctypes.POINTER(VectorAPI)
    rows = []

    def check(name, actual, expected):
        rows.append(dict(name=name, actual=actual, expected=expected,
                         passed=actual == expected))

    check('configure', isa_api.configure(1 << 6), 0)
    check('api-version-reject', bool(vector_query(0, ctypes.sizeof(VectorAPI))), False)
    check('api-size-reject', bool(vector_query(1, ctypes.sizeof(VectorAPI) - 1)), False)
    vector_api = vector_query(1, ctypes.sizeof(VectorAPI)).contents
    check('api-xlen', vector_api.xlen, args.xlen)
    check('api-vlenb', ctypes.sizeof(VectorState), 512)

    reference = Reference(args.reference, args.xlen)
    reference.reset()
    ctx = VectorDataContext(reference, vector_api, args, rows)
    state = ctx.state
    vector_get = ctx.vector_get
    csr_write = ctx.csr_write
    vset = ctx.vset

    seeded = VectorState()
    for reg in range(32):
        for byte in range(16):
            seeded.reg[reg][byte] = 0xa5
    check('set-state', vector_api.set_state(0, ctypes.byref(seeded)), 0)
    check('initial-regs', list(vector_get().reg[2]), [0xa5] * 16)
    csr_write(0x300, state.mstatus[0] | 0x200)
    vset(0xc0, 4)
    state.gpr[1] = 7
    reference.run([instruction(0x17, 1, 0, 1, 4, 1)])
    check('vmv-v-x', list(vector_get().reg[1]), [7] * 4 + [0xa5] * 12)
    reference.run([instruction(0, 1, 1, 1, 0, 2)])
    check('vadd-v-v', list(vector_get().reg[2]), [14] * 4 + [0xa5] * 12)
    reference.run([instruction(0x10, 1, 2, 0, 2, 3)])
    check('vmv-x-s', state.gpr[3], 14)

    state.gpr[1] = 0x123
    reference.run([instruction(0x10, 1, 0, 1, 6, 30)])
    check('vmv-s-x', list(vector_get().reg[30]), [0x23] + [0xa5] * 15)
    before = list(vector_get().reg[30])
    pc = reference.run([instruction(0x10, 0, 0, 1, 6, 30)])
    check('vmv-s-x-masked-illegal', [state.mcause[0], state.mepc[0]], [2, pc])
    pc = reference.run([instruction(0x10, 1, 8, 1, 6, 30)])
    check('vmv-s-x-vs2-illegal', [state.mcause[0], state.mepc[0]], [2, pc])
    check('vmv-s-x-illegal-undisturbed', list(vector_get().reg[30]), before)
    csr_write(0x008, 1)
    state.gpr[1] = 0x45
    reference.run([instruction(0x10, 1, 0, 1, 6, 30)])
    check('vmv-s-x-vstart-nonzero', list(vector_get().reg[30]), [0x45] + [0xa5] * 15)
    csr_write(0x008, 4)
    state.gpr[1] = 0x55
    reference.run([instruction(0x10, 1, 0, 1, 6, 30)])
    check('vmv-s-x-vstart-ge-vl', list(vector_get().reg[30]), [0x45] + [0xa5] * 15)
    reference.run([(0x008 << 20) | (2 << 12) | (3 << 7) | 0x73])
    check('vmv-s-x-vstart-cleared', state.gpr[3], 0)
    vset(0xd8, 2)
    state.gpr[1] = 0x80000001
    reference.run([instruction(0x10, 1, 0, 1, 6, 30)])
    scalar = 0xffffffff80000001 if args.xlen == 32 else 0x80000001
    check('vmv-s-x-sew64', list(vector_get().reg[30]),
          list(scalar.to_bytes(8, 'little')) + [0xa5] * 8)
    vset(0xc0, 4)
    state.gpr[1] = 7

    csr_write(0x008, 2)
    state.gpr[1] = 1
    reference.run([instruction(0, 1, 2, 1, 4, 2)])
    check('vstart-prefix', list(vector_get().reg[2]), [14, 14, 15, 15] + [0xa5] * 12)
    reference.run([(0x008 << 20) | (2 << 12) | (3 << 7) | 0x73])
    check('vstart-cleared', state.gpr[3], 0)
    csr_write(0x008, 16)
    before = list(vector_get().reg[2])
    pc = reference.run([instruction(0, 1, 2, 1, 4, 2)])
    check('vstart-vlmax-noop-pc', state.pc[0], pc + 4)
    check('vstart-vlmax-noop-vector', list(vector_get().reg[2]), before)
    reference.run([(0x008 << 20) | (2 << 12) | (3 << 7) | 0x73])
    check('vstart-vlmax-noop-cleared', state.gpr[3], 0)

    run_fp_cases(ctx)
    run_arith_mask_cases(ctx)
    run_memory_cases(ctx)

    failures = [row for row in rows if not row['passed']]
    args.output.parent.mkdir(parents=True, exist_ok=True)
    args.output.write_text(json.dumps(dict(
        xlen=args.xlen,
        reference_sha256=hashlib.sha256(args.reference.read_bytes()).hexdigest(),
        checker_sha256=hashlib.sha256(Path(__file__).read_bytes()).hexdigest(),
        cases=rows, failures=len(failures)), indent=2) + "\n")
    for failure in failures[:8]:
        print('FAIL', failure)
    print(f'NEMU_VECTOR_DATA xlen={args.xlen} cases={len(rows)} failures={len(failures)}')
    return bool(failures)


if __name__ == '__main__':
    raise SystemExit(main())
