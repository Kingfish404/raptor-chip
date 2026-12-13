"""Floating-point vector transfer, arithmetic, conversion and reduction checks."""

import ctypes
import struct

from isa._vector_data import instruction


def run_fp_cases(ctx):
    """Exercise vector FP moves, divide, FMA, sqrt, class, conversions and estimates."""
    reference = ctx.reference
    state = ctx.state
    vector_api = ctx.vector_api
    check = ctx.check
    vector_get = ctx.vector_get
    csr_write = ctx.csr_write
    vset = ctx.vset
    fp_address = 0x80003000

    def fp_seed(bits):
        reference.write(fp_address, bits.to_bytes(8, 'little'))
        state.gpr[4] = fp_address
        reference.run([(4 << 15) | (3 << 12) | (5 << 7) | 0x07])

    def fp_result():
        state.gpr[4] = fp_address
        reference.run([(6 << 20) | (4 << 15) | (3 << 12) | 0x27])
        return int.from_bytes(reference.read(fp_address, 8), 'little')

    fp_saved = vector_get()
    vector = vector_get()
    vector.reg[0][0] = 0x05
    vector.reg[8][:12] = (ctypes.c_uint8 * 12)(*range(12))
    vector.reg[24][:16] = (ctypes.c_uint8 * 16)(*[0xa5] * 16)
    check('seed-fp-transfer', vector_api.set_state(0, ctypes.byref(vector)), 0)
    fp_seed(0xffffffff3f800000)
    vset(0xd0, 3)
    reference.run([instruction(0x17, 1, 0, 5, 5, 24)])
    check('vfmv-v-f', list(vector_get().reg[24][:12]), list((0x3f800000).to_bytes(4, 'little')) * 3)
    reference.run([instruction(0x17, 0, 8, 5, 5, 24)])
    check('vfmerge-vfm', list(vector_get().reg[24][:12]),
          list((0x3f800000).to_bytes(4, 'little')) + list(range(4, 8)) +
          list((0x3f800000).to_bytes(4, 'little')))
    reference.run([instruction(0x10, 1, 0, 5, 5, 25)])
    check('vfmv-s-f', list(vector_get().reg[25][:4]), list((0x3f800000).to_bytes(4, 'little')))
    reference.run([instruction(0x10, 1, 25, 0, 1, 6)])
    check('vfmv-f-s-boxed', fp_result(), 0xffffffff3f800000)
    reference.run([instruction(0x0e, 1, 8, 5, 5, 24)])
    check('vfslide1up-vf', list(vector_get().reg[24][:12]),
          list((0x3f800000).to_bytes(4, 'little')) + list(range(8)))
    reference.run([instruction(0x0f, 1, 8, 5, 5, 24)])
    check('vfslide1down-vf', list(vector_get().reg[24][:12]),
          list(range(4, 12)) + list((0x3f800000).to_bytes(4, 'little')))
    csr_write(0x008, 16)
    before = list(vector_get().reg[25])
    reference.run([instruction(0x10, 1, 0, 5, 5, 25)])
    check('vfmv-s-f-vstart-noop', list(vector_get().reg[25]), before)
    reference.run([(0x008 << 20) | (2 << 12) | (3 << 7) | 0x73])
    check('vfmv-s-f-vstart-cleared', state.gpr[3], 0)
    fp_seed(0x000000003f800000)
    reference.run([instruction(0x17, 1, 0, 5, 5, 24)])
    check('vfmv-v-f-unboxed', list(vector_get().reg[24][:4]),
          list((0x7fc00000).to_bytes(4, 'little')))
    fp_seed(0x3ff0000000000000)
    vset(0xd8, 2)
    reference.run([instruction(0x17, 1, 0, 5, 5, 24)])
    check('vfmv-v-f64', list(vector_get().reg[24][:16]),
          list((0x3ff0000000000000).to_bytes(8, 'little')) * 2)
    reference.run([instruction(0x10, 1, 24, 0, 1, 6)])
    check('vfmv-f-s64', fp_result(), 0x3ff0000000000000)
    vset(0xd0, 1)
    vector = vector_get()
    vector.reg[8][:4] = (ctypes.c_uint8 * 4)(0, 0, 0x80, 0x3f)
    vector.reg[16][:4] = (ctypes.c_uint8 * 4)(0, 0, 0, 0)
    check('seed-fp-divide', vector_api.set_state(0, ctypes.byref(vector)), 0)
    csr_write(0x003, 0)
    reference.run([instruction(0x20, 1, 8, 16, 1, 24)])
    check('vfdiv-vv-zero', list(vector_get().reg[24][:4]), list((0x7f800000).to_bytes(4, 'little')))
    reference.run([(0x003 << 20) | (2 << 12) | (3 << 7) | 0x73])
    check('vfdiv-vv-dz-flag', state.gpr[3] & 0x1f, 8)
    vector = vector_get()
    vector.reg[0][0] = 0
    check('seed-fp-divide-mask', vector_api.set_state(0, ctypes.byref(vector)), 0)
    csr_write(0x003, 0)
    before = list(vector_get().reg[24])
    reference.run([instruction(0x20, 0, 8, 16, 1, 24)])
    check('vfdiv-vv-masked-noop', list(vector_get().reg[24]), before)
    reference.run([(0x003 << 20) | (2 << 12) | (3 << 7) | 0x73])
    check('vfdiv-vv-masked-flags', state.gpr[3] & 0x1f, 0)
    vector = vector_get()
    vector.reg[8][:4] = (ctypes.c_uint8 * 4).from_buffer_copy((0x40000000).to_bytes(4, 'little'))
    vector.reg[16][:4] = (ctypes.c_uint8 * 4).from_buffer_copy((0x40400000).to_bytes(4, 'little'))
    for function, expected in ((0x28, 14), (0x29, -14), (0x2a, 10), (0x2b, -10),
                               (0x2c, 10), (0x2d, -10), (0x2e, 2), (0x2f, -2)):
        vector.reg[24][:4] = (ctypes.c_uint8 * 4).from_buffer_copy(
            (0x40800000).to_bytes(4, 'little'))
        check(f'seed-fma-{function:x}', vector_api.set_state(0, ctypes.byref(vector)), 0)
        reference.run([instruction(function, 1, 8, 16, 1, 24)])
        check(f'vfma-vv-{function:x}', list(vector_get().reg[24][:4]),
              list(struct.pack('<f', expected)))
    fp_seed(0xffffffff40400000)
    check('seed-fma-vf', vector_api.set_state(0, ctypes.byref(vector)), 0)
    reference.run([instruction(0x2c, 1, 8, 5, 5, 24)])
    check('vfmacc-vf', list(vector_get().reg[24][:4]), list(struct.pack('<f', 10)))
    vector.reg[8][:4] = (ctypes.c_uint8 * 4).from_buffer_copy(struct.pack('<f', 4))
    check('seed-vfsqrt', vector_api.set_state(0, ctypes.byref(vector)), 0)
    reference.run([instruction(0x13, 1, 8, 0, 1, 24)])
    check('vfsqrt-v', list(vector_get().reg[24][:4]), list(struct.pack('<f', 2)))
    vector.reg[8][:4] = (ctypes.c_uint8 * 4).from_buffer_copy(struct.pack('<f', -1))
    check('seed-vfsqrt-negative', vector_api.set_state(0, ctypes.byref(vector)), 0)
    csr_write(0x003, 0)
    reference.run([instruction(0x13, 1, 8, 0, 1, 24)])
    check('vfsqrt-v-negative', list(vector_get().reg[24][:4]),
          list((0x7fc00000).to_bytes(4, 'little')))
    reference.run([(0x003 << 20) | (2 << 12) | (3 << 7) | 0x73])
    check('vfsqrt-v-nv-flag', state.gpr[3] & 0x1f, 16)
    vector.reg[8][:4] = (ctypes.c_uint8 * 4).from_buffer_copy(
        (0x7f800001).to_bytes(4, 'little'))
    check('seed-vfclass', vector_api.set_state(0, ctypes.byref(vector)), 0)
    csr_write(0x003, 0)
    reference.run([instruction(0x13, 1, 8, 16, 1, 24)])
    check('vfclass-v-snan', list(vector_get().reg[24][:4]),
          list((0x100).to_bytes(4, 'little')))
    reference.run([(0x003 << 20) | (2 << 12) | (3 << 7) | 0x73])
    check('vfclass-v-no-flags', state.gpr[3] & 0x1f, 0)
    pc = reference.run([instruction(0x13, 1, 8, 1, 1, 24)])
    check('vfclass-reserved-source1-trap', [state.mcause[0], state.mepc[0]], [2, pc])
    vector.reg[8][:4] = (ctypes.c_uint8 * 4).from_buffer_copy(struct.pack('<f', 3.5))
    check('seed-vfcvt-f32', vector_api.set_state(0, ctypes.byref(vector)), 0)
    csr_write(0x003, 0)
    reference.run([instruction(0x12, 1, 8, 1, 1, 24)])
    check('vfcvt-x-f-rne', list(vector_get().reg[24][:4]), [4, 0, 0, 0])
    reference.run([(0x003 << 20) | (2 << 12) | (3 << 7) | 0x73])
    check('vfcvt-x-f-rne-inexact', state.gpr[3] & 0x1f, 1)
    csr_write(0x003, 0)
    reference.run([instruction(0x12, 1, 8, 7, 1, 24)])
    check('vfcvt-rtz-x-f', list(vector_get().reg[24][:4]), [3, 0, 0, 0])
    vector.reg[8][:4] = (ctypes.c_uint8 * 4).from_buffer_copy((-2).to_bytes(4, 'little', signed=True))
    check('seed-vfcvt-i32', vector_api.set_state(0, ctypes.byref(vector)), 0)
    reference.run([instruction(0x12, 1, 8, 3, 1, 24)])
    check('vfcvt-f-x', list(vector_get().reg[24][:4]), list(struct.pack('<f', -2)))
    vset(0xd8, 1)
    vector.reg[8][:8] = (ctypes.c_uint8 * 8).from_buffer_copy(struct.pack('<d', 3.5))
    check('seed-vfcvt-f64', vector_api.set_state(0, ctypes.byref(vector)), 0)
    csr_write(0x003, 0)
    reference.run([instruction(0x12, 1, 8, 1, 1, 24)])
    check('vfcvt-x-f64-rne', list(vector_get().reg[24][:8]),
          list((4).to_bytes(8, 'little')))
    vset(0xd0, 1)
    vector.reg[8][:4] = (ctypes.c_uint8 * 4).from_buffer_copy(struct.pack('<f', 1.5))
    check('seed-vfwcvt-f32', vector_api.set_state(0, ctypes.byref(vector)), 0)
    csr_write(0x003, 0)
    reference.run([instruction(0x12, 1, 8, 12, 1, 24)])
    check('vfwcvt-f-f', list(vector_get().reg[24][:8]), list(struct.pack('<d', 1.5)))
    vector.reg[8][:8] = (ctypes.c_uint8 * 8).from_buffer_copy(
        (0x3ff0000010000000).to_bytes(8, 'little'))
    check('seed-vfncvt-f64', vector_api.set_state(0, ctypes.byref(vector)), 0)
    csr_write(0x003, 0)
    reference.run([instruction(0x12, 1, 8, 20, 1, 24)])
    check('vfncvt-f-f-rne', list(vector_get().reg[24][:4]),
          list((0x3f800000).to_bytes(4, 'little')))
    reference.run([(0x003 << 20) | (2 << 12) | (3 << 7) | 0x73])
    check('vfncvt-f-f-rne-inexact', state.gpr[3] & 0x1f, 1)
    csr_write(0x003, 0)
    reference.run([instruction(0x12, 1, 8, 21, 1, 24)])
    check('vfncvt-rod-f-f', list(vector_get().reg[24][:4]),
          list((0x3f800001).to_bytes(4, 'little')))
    reference.run([(0x003 << 20) | (2 << 12) | (3 << 7) | 0x73])
    check('vfncvt-rod-f-f-inexact', state.gpr[3] & 0x1f, 1)
    vector.reg[8][:4] = (ctypes.c_uint8 * 4).from_buffer_copy(struct.pack('<f', 2))
    vector.reg[16][:4] = (ctypes.c_uint8 * 4).from_buffer_copy(struct.pack('<f', 3))
    vector.reg[24][:8] = (ctypes.c_uint8 * 8).from_buffer_copy(struct.pack('<d', 4))
    for function, expected in ((0x30, 5), (0x32, -1), (0x38, 6), (0x3c, 10)):
        check(f'seed-fp-wide-{function:x}', vector_api.set_state(0, ctypes.byref(vector)), 0)
        reference.run([instruction(function, 1, 8, 16, 1, 24)])
        check(f'fp-wide-{function:x}', list(vector_get().reg[24][:8]),
              list(struct.pack('<d', expected)))
    fp_seed(0xffffffff40400000)
    check('seed-vfwadd-vf', vector_api.set_state(0, ctypes.byref(vector)), 0)
    reference.run([instruction(0x30, 1, 8, 5, 5, 24)])
    check('vfwadd-vf', list(vector_get().reg[24][:8]), list(struct.pack('<d', 5)))
    vector.reg[8][:8] = (ctypes.c_uint8 * 8).from_buffer_copy(struct.pack('<d', 2))
    check('seed-vfwadd-wv', vector_api.set_state(0, ctypes.byref(vector)), 0)
    reference.run([instruction(0x34, 1, 8, 16, 1, 24)])
    check('vfwadd-wv', list(vector_get().reg[24][:8]), list(struct.pack('<d', 5)))
    pc = reference.run([instruction(0x34, 1, 8, 9, 1, 24)])
    check('vfwadd-wv-source-eew-overlap-illegal',
          [state.mcause[0], state.mepc[0]], [2, pc])
    pc = reference.run([instruction(0x34, 1, 8, 10, 1, 24)])
    check('vfwadd-wv-source-eew-disjoint-legal', state.pc[0], pc + 4)
    vset(0xc8, 2)
    vector.reg[8][:8] = (ctypes.c_uint8 * 8).from_buffer_copy(
        struct.pack('<ff', 40000, -40000))
    check('seed-vfncvt-i16', vector_api.set_state(0, ctypes.byref(vector)), 0)
    csr_write(0x003, 0)
    reference.run([instruction(0x12, 1, 8, 17, 1, 24)])
    check('vfncvt-x-f-i16-saturation', list(vector_get().reg[24][:4]),
          list((32767).to_bytes(2, 'little', signed=True) +
               (-32768).to_bytes(2, 'little', signed=True)))
    reference.run([(0x003 << 20) | (2 << 12) | (3 << 7) | 0x73])
    check('vfncvt-x-f-i16-nv-flag', state.gpr[3] & 0x1f, 16)
    vector.reg[8][:4] = (ctypes.c_uint8 * 4).from_buffer_copy(
        struct.pack('<hh', -2, 3))
    check('seed-vfwcvt-i16', vector_api.set_state(0, ctypes.byref(vector)), 0)
    csr_write(0x003, 0)
    reference.run([instruction(0x12, 1, 8, 11, 1, 24)])
    check('vfwcvt-f-x-i16', list(vector_get().reg[24][:8]),
          list(struct.pack('<ff', -2, 3)))
    vset(0xd0, 1)
    vector.reg[8][:4] = (ctypes.c_uint8 * 4).from_buffer_copy(struct.pack('<f', 3.5))
    check('seed-vfwcvt-i64', vector_api.set_state(0, ctypes.byref(vector)), 0)
    csr_write(0x003, 0)
    reference.run([instruction(0x12, 1, 8, 9, 1, 24)])
    check('vfwcvt-x-f-i64', list(vector_get().reg[24][:8]), list((4).to_bytes(8, 'little')))
    reference.run([(0x003 << 20) | (2 << 12) | (3 << 7) | 0x73])
    check('vfwcvt-x-f-i64-nx-flag', state.gpr[3] & 0x1f, 1)
    vector.reg[8][:8] = (ctypes.c_uint8 * 8).from_buffer_copy(
        (-2).to_bytes(8, 'little', signed=True))
    check('seed-vfncvt-i64', vector_api.set_state(0, ctypes.byref(vector)), 0)
    csr_write(0x003, 0)
    reference.run([instruction(0x12, 1, 8, 19, 1, 24)])
    check('vfncvt-f-x-i64', list(vector_get().reg[24][:4]),
          list(struct.pack('<f', -2)))
    vset(0xd0, 3)
    vector.reg[0][0] = 0x05
    vector.reg[8][:12] = (ctypes.c_uint8 * 12).from_buffer_copy(
        struct.pack('<fff', 2, 3, 4))
    vector.reg[16][:4] = (ctypes.c_uint8 * 4).from_buffer_copy(struct.pack('<f', 1))
    check('seed-vfred', vector_api.set_state(0, ctypes.byref(vector)), 0)
    csr_write(0x003, 0)
    for function, expected in ((0x03, 10), (0x05, 1), (0x07, 4)):
        reference.run([instruction(function, 1, 8, 16, 1, 24)])
        check(f'vfred-{function:x}', list(vector_get().reg[24][:4]),
              list(struct.pack('<f', expected)))
    reference.run([instruction(0x01, 0, 8, 16, 1, 24)])
    check('vfredusum-masked', list(vector_get().reg[24][:4]),
          list(struct.pack('<f', 7)))
    vector.reg[16][:8] = (ctypes.c_uint8 * 8).from_buffer_copy(struct.pack('<d', 1))
    check('seed-vfwred', vector_api.set_state(0, ctypes.byref(vector)), 0)
    csr_write(0x003, 0)
    reference.run([instruction(0x33, 1, 8, 16, 1, 24)])
    check('vfwredosum', list(vector_get().reg[24][:8]), list(struct.pack('<d', 10)))
    reference.run([instruction(0x31, 0, 8, 16, 1, 24)])
    check('vfwredusum-masked', list(vector_get().reg[24][:8]),
          list(struct.pack('<d', 7)))
    vset(0xd1, 4)
    pc = reference.run([instruction(0x31, 1, 8, 9, 1, 24)])
    check('vfwredusum-source-eew-overlap-illegal',
          [state.mcause[0], state.mepc[0]], [2, pc])
    pc = reference.run([instruction(0x31, 1, 8, 10, 1, 24)])
    check('vfwredusum-source-eew-disjoint-legal', state.pc[0], pc + 4)
    vset(0xd0, 3)
    vector.reg[0][0] = 0
    check('seed-vfwred-all-masked', vector_api.set_state(0, ctypes.byref(vector)), 0)
    csr_write(0x003, 0)
    reference.run([instruction(0x31, 0, 8, 16, 1, 24)])
    check('vfwred-all-masked-seed', list(vector_get().reg[24][:8]),
          list(struct.pack('<d', 1)))
    reference.run([(0x003 << 20) | (2 << 12) | (3 << 7) | 0x73])
    check('vfwred-all-masked-flags', state.gpr[3] & 0x1f, 0)
    vset(0xd0, 0)
    before = list(vector_get().reg[24])
    reference.run([instruction(0x33, 1, 8, 16, 1, 24)])
    check('vfwred-vl-zero', list(vector_get().reg[24]), before)
    vset(0xd0, 3)
    csr_write(0x008, 1)
    pc = reference.run([instruction(0x33, 1, 8, 16, 1, 24)])
    check('vfwred-vstart-illegal', [state.mcause[0], state.mepc[0]], [2, pc])
    vset(0xd0, 1)
    for name, operand, source1, rounding, expected, flags in (
        ('vfrec7-positive-zero', 0x00000000, 5, 0, 0x7f800000, 8),
        ('vfrsqrt7-negative-zero', 0x80000000, 4, 0, 0xff800000, 8),
        ('vfrsqrt7-negative-one', 0xbf800000, 4, 0, 0x7fc00000, 16),
        ('vfrec7-positive-infinity', 0x7f800000, 5, 0, 0x00000000, 0),
        ('vfrec7-snan', 0x7f800001, 5, 0, 0x7fc00000, 16),
        ('vfrec7-subnormal-rne', 0x00000001, 5, 0, 0x7f800000, 5),
        ('vfrec7-subnormal-rtz', 0x00000001, 5, 1, 0x7f7fffff, 5),
    ):
        vector = vector_get()
        vector.reg[8][:4] = (ctypes.c_uint8 * 4).from_buffer_copy(
            operand.to_bytes(4, 'little'))
        check(f'seed-{name}', vector_api.set_state(0, ctypes.byref(vector)), 0)
        csr_write(0x003, rounding << 5)
        reference.run([instruction(0x13, 1, 8, source1, 1, 24)])
        check(name, list(vector_get().reg[24][:4]), list(expected.to_bytes(4, 'little')))
        reference.run([(0x003 << 20) | (2 << 12) | (3 << 7) | 0x73])
        check(f'{name}-fflags', state.gpr[3] & 0x1f, flags)
    csr_write(0x002, 5)
    pc = reference.run([instruction(0x17, 1, 0, 5, 5, 24)])
    check('vfmv-v-f-invalid-frm', [state.mcause[0], state.mepc[0]], [2, pc])
    csr_write(0x002, 0)
    csr_write(0x300, state.mstatus[0] & ~0x6000)
    pc = reference.run([instruction(0x17, 1, 0, 5, 5, 24)])
    check('vfmv-v-f-fs-off', [state.mcause[0], state.mepc[0]], [2, pc])
    csr_write(0x300, (state.mstatus[0] & ~0x6000) | 0x2000)
    vset(0xd0, 0)
    reference.run([instruction(0x17, 1, 0, 5, 5, 24)])
    check('vfmv-v-f-vl-zero-fs-dirty', state.mstatus[0] & 0x6000, 0x6000)
    check('restore-fp-transfer', vector_api.set_state(0, ctypes.byref(fp_saved)), 0)
