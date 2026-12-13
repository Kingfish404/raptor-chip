"""Integer arithmetic, carry/mask logic, reductions, slides, gather and compress checks."""

import ctypes

from isa._vector_data import instruction


def run_arith_mask_cases(ctx):
    """Exercise vector integer arithmetic, fixed-point, widening, masks and permutations."""
    reference = ctx.reference
    state = ctx.state
    vector_api = ctx.vector_api
    check = ctx.check
    vector_get = ctx.vector_get
    csr_write = ctx.csr_write
    vset = ctx.vset
    vset(0xc8, 3)
    reference.run([instruction(0x17, 1, 0, 31, 3, 4)])
    check('vmv-v-i', list(vector_get().reg[4][:8]), [0xff] * 6 + [0xa5] * 2)
    state.gpr[1] = 2
    reference.run([instruction(0, 1, 4, 1, 4, 6)])
    check('vadd-v-x', list(vector_get().reg[6][:8]), [1, 0, 1, 0, 1, 0, 0xa5, 0xa5])

    vset(0xc0, 4)
    vector = vector_get()
    vector.reg[0][0] = 0x05
    vector.reg[8][:4] = (ctypes.c_uint8 * 4)(255, 1, 0, 0)
    vector.reg[9][:4] = (ctypes.c_uint8 * 4)(0, 255, 0, 1)
    vector.reg[10][0] = 0xa5
    check('seed-carry', vector_api.set_state(0, ctypes.byref(vector)), 0)
    reference.run([instruction(0x10, 0, 8, 9, 0, 11)])
    check('vadc-vvm', list(vector_get().reg[11][:4]), [0, 0, 1, 1])
    reference.run([instruction(0x11, 0, 8, 9, 0, 10)])
    check('vmadc-vvm', vector_get().reg[10][0] & 15, 3)
    reference.run([instruction(0x11, 1, 8, 9, 0, 10)])
    check('vmadc-vv-no-carry', vector_get().reg[10][0] & 15, 2)
    reference.run([instruction(0x12, 0, 8, 9, 0, 11)])
    check('vsbc-vvm', list(vector_get().reg[11][:4]), [254, 2, 255, 255])
    reference.run([instruction(0x13, 0, 8, 9, 0, 10)])
    check('vmsbc-vvm', vector_get().reg[10][0] & 15, 14)
    saved_vector = vector_get()
    vset(0xc1, 8)
    vector = vector_get()
    vector.reg[8][:8] = (ctypes.c_uint8 * 8)(*range(1, 9))
    vector.reg[16][:8] = (ctypes.c_uint8 * 8)(*range(1, 9))
    check('seed-mask-result-overlap', vector_api.set_state(0, ctypes.byref(vector)), 0)
    reference.run([instruction(0x18, 1, 8, 16, 0, 8)])
    check('vmseq-low-source-overlap', vector_get().reg[8][0], 0xff)
    before = list(vector_get().reg[9])
    pc = reference.run([instruction(0x18, 1, 8, 16, 0, 9)])
    check('vmseq-high-source-overlap-illegal', [state.mcause[0], state.mepc[0]], [2, pc])
    check('vmseq-high-source-overlap-undisturbed', list(vector_get().reg[9]), before)
    before = list(vector_get().reg[17])
    pc = reference.run([instruction(0x11, 1, 8, 16, 0, 17)])
    check('vmadc-high-source-overlap-illegal', [state.mcause[0], state.mepc[0]], [2, pc])
    check('vmadc-high-source-overlap-undisturbed', list(vector_get().reg[17]), before)
    vset(0xc0, 4)
    check('restore-mask-result-overlap', vector_api.set_state(0, ctypes.byref(saved_vector)), 0)
    vector = vector_get()
    vector.reg[8][0] = 0x0a
    vector.reg[9][0] = 0x0c
    vector.reg[12][0] = 0xa5
    check('seed-mask-logic', vector_api.set_state(0, ctypes.byref(vector)), 0)
    csr_write(0x008, 1)
    reference.run([instruction(0x19, 1, 8, 9, 2, 12)])
    check('vmand-mm-vstart', vector_get().reg[12][0] & 15, 9)
    for name, invalid_instruction in (
        ('vadc-unmasked-illegal', instruction(0x10, 1, 8, 9, 0, 11)),
        ('vsbc-immediate-illegal', instruction(0x12, 0, 8, 1, 3, 11)),
        ('vmand-masked-illegal', instruction(0x19, 0, 8, 9, 2, 12)),
        ('vadc-v0-destination-illegal', instruction(0x10, 0, 8, 9, 0, 0)),
    ):
        pc = reference.run([invalid_instruction])
        check(name, [state.mcause[0], state.mepc[0]], [2, pc])
    vector = vector_get()
    vector.reg[0][0] = 0x05
    vector.reg[24][:4] = (ctypes.c_uint8 * 4)(1, 2, 3, 4)
    vector.reg[25][0] = 5
    vector.reg[26][0] = 0xa5
    check('seed-reduction', vector_api.set_state(0, ctypes.byref(vector)), 0)
    reference.run([instruction(0, 1, 24, 25, 2, 26)])
    check('vredsum-vs', vector_get().reg[26][0], 15)
    reference.run([instruction(0, 0, 24, 25, 2, 26)])
    check('vredsum-vs-masked', vector_get().reg[26][0], 9)
    csr_write(0x008, 1)
    pc = reference.run([instruction(0, 1, 24, 25, 2, 26)])
    check('vredsum-vstart-illegal', [state.mcause[0], state.mepc[0]], [2, pc])
    reference.run([(0x008 << 20) | (2 << 12) | (3 << 7) | 0x73])
    check('vredsum-vstart-unchanged', state.gpr[3], 1)
    vset(0xc0, 0)
    reference.run([instruction(0, 1, 24, 25, 2, 26)])
    check('vredsum-vl-zero', vector_get().reg[26][0], 9)
    vset(0xc0, 2)
    vector = vector_get()
    vector.reg[24][:2] = (ctypes.c_uint8 * 2)(0xff, 1)
    vector.reg[25][:2] = (ctypes.c_uint8 * 2)(0, 1)
    check('seed-wide-reduction', vector_api.set_state(0, ctypes.byref(vector)), 0)
    reference.run([instruction(0x30, 1, 24, 25, 0, 26)])
    check('vwredsumu-vs', list(vector_get().reg[26][:2]), [0, 2])
    reference.run([instruction(0x31, 1, 24, 25, 0, 26)])
    check('vwredsum-vs', list(vector_get().reg[26][:2]), [0, 1])
    vset(0xc1, 4)
    pc = reference.run([instruction(0x30, 1, 8, 9, 0, 26)])
    check('vwredsumu-source-eew-overlap-illegal',
          [state.mcause[0], state.mepc[0]], [2, pc])
    pc = reference.run([instruction(0x30, 1, 8, 10, 0, 26)])
    check('vwredsumu-source-eew-disjoint-legal', state.pc[0], pc + 4)
    pc = reference.run([instruction(0, 1, 8, 9, 2, 26)])
    check('vredsum-source-same-eew-overlap-legal', state.pc[0], pc + 4)
    vset(0xc0, 4)
    vector = vector_get()
    vector.reg[0][0] = 0x05
    vector.reg[24][:4] = (ctypes.c_uint8 * 4)(255, 128, 7, 5)
    vector.reg[25][:4] = (ctypes.c_uint8 * 4)(0, 255, 2, 0)
    vector.reg[26][:4] = (ctypes.c_uint8 * 4)(*[0xa5] * 4)
    check('seed-muldiv', vector_api.set_state(0, ctypes.byref(vector)), 0)
    reference.run([instruction(0x20, 1, 24, 25, 2, 26)])
    check('vdivu-vv', list(vector_get().reg[26][:4]), [255, 0, 3, 255])
    reference.run([instruction(0x21, 1, 24, 25, 2, 26)])
    check('vdiv-vv', list(vector_get().reg[26][:4]), [255, 128, 3, 255])
    reference.run([instruction(0x23, 1, 24, 25, 2, 26)])
    check('vrem-vv', list(vector_get().reg[26][:4]), [255, 0, 1, 5])
    reference.run([instruction(0x24, 1, 24, 25, 2, 26)])
    check('vmulhu-vv', list(vector_get().reg[26][:4]), [0, 127, 0, 0])
    reference.run([instruction(0x26, 1, 24, 25, 2, 26)])
    check('vmulhsu-vv', list(vector_get().reg[26][:4]), [0, 128, 0, 0])
    state.gpr[5] = 2
    reference.run([instruction(0x20, 1, 24, 5, 6, 26)])
    check('vdivu-vx', list(vector_get().reg[26][:4]), [127, 64, 3, 2])
    original_vector = vector_get()
    source_values = [2, 3, 4, 5]
    operand_values = [3, 4, 5, 6]
    old_values = [7, 8, 9, 10]
    for function, name in ((0x29, 'vmadd'), (0x2b, 'vnmsub'),
                           (0x2d, 'vmacc'), (0x2f, 'vnmsac')):
        for form in (2, 6):
            vector = vector_get()
            vector.reg[24][:4] = (ctypes.c_uint8 * 4)(*source_values)
            vector.reg[25][:4] = (ctypes.c_uint8 * 4)(*operand_values)
            vector.reg[26][:4] = (ctypes.c_uint8 * 4)(*old_values)
            check(f'seed-{name}-{form}', vector_api.set_state(0, ctypes.byref(vector)), 0)
            state.gpr[5] = 3
            reference.run([instruction(function, 1, 24, 25 if form == 2 else 5,
                                       form, 26)])
            expected = []
            for source, operand, old in zip(source_values, operand_values, old_values):
                if form == 6:
                    operand = 3
                product = (source if function & 4 else old) * operand
                addend = old if function & 4 else source
                expected.append((addend - product if function & 2 else
                                 addend + product) & 0xff)
            check(f'{name}-{form}', list(vector_get().reg[26][:4]), expected)
    vector = vector_get()
    vector.reg[0][0] = 0x05
    vector.reg[24][:4] = (ctypes.c_uint8 * 4)(*source_values)
    vector.reg[25][:4] = (ctypes.c_uint8 * 4)(*operand_values)
    vector.reg[26][:4] = (ctypes.c_uint8 * 4)(*old_values)
    check('seed-vmadd-masked', vector_api.set_state(0, ctypes.byref(vector)), 0)
    reference.run([instruction(0x29, 0, 24, 25, 2, 26)])
    check('vmadd-vv-masked', list(vector_get().reg[26][:4]), [23, 8, 49, 10])
    check('seed-vmadd-vstart', vector_api.set_state(0, ctypes.byref(vector)), 0)
    csr_write(0x008, 2)
    reference.run([instruction(0x29, 1, 24, 25, 2, 26)])
    check('vmadd-vv-vstart', list(vector_get().reg[26][:4]), [7, 8, 49, 65])
    reference.run([(0x008 << 20) | (2 << 12) | (3 << 7) | 0x73])
    check('vmadd-vstart-cleared', state.gpr[3], 0)
    check('seed-vmadd-overlap', vector_api.set_state(0, ctypes.byref(vector)), 0)
    reference.run([instruction(0x29, 1, 24, 26, 2, 26)])
    check('vmadd-source1-destination-overlap', list(vector_get().reg[26][:4]),
          [51, 67, 85, 105])
    pc = reference.run([instruction(0x2d, 0, 24, 25, 2, 0)])
    check('vmacc-masked-v0-illegal', [state.mcause[0], state.mepc[0]], [2, pc])
    vset(0xd8, 2)
    vector = vector_get()
    vector.reg[24][:8] = (ctypes.c_uint8 * 8)(2, 0, 0, 0, 0, 0, 0, 0)
    vector.reg[24][8:16] = (ctypes.c_uint8 * 8)(5, 0, 0, 0, 0, 0, 0, 0)
    vector.reg[26][:8] = (ctypes.c_uint8 * 8)(1, 0, 0, 0, 0, 0, 0, 0x80)
    vector.reg[26][8:16] = (ctypes.c_uint8 * 8)(*([0] * 8))
    check('seed-vmadd-sew64', vector_api.set_state(0, ctypes.byref(vector)), 0)
    state.gpr[5] = (-2) & reference.mask
    reference.run([instruction(0x29, 1, 24, 5, 6, 26)])
    check('vmadd-vx-sew64-signed-scalar', list(vector_get().reg[26]),
          [0] * 8 + [5] + [0] * 7)
    vset(0xc0, 4)
    check('restore-muldiv-state',
          vector_api.set_state(0, ctypes.byref(original_vector)), 0)
    vector = vector_get()
    vector.reg[26][:4] = (ctypes.c_uint8 * 4)(*[0xa5] * 4)
    check('seed-muldiv-mask', vector_api.set_state(0, ctypes.byref(vector)), 0)
    reference.run([instruction(0x25, 0, 24, 25, 2, 26)])
    check('vmul-vv-masked', list(vector_get().reg[26][:4]), [0, 0xa5, 14, 0xa5])
    csr_write(0x009, 0)
    reference.run([instruction(0x20, 1, 24, 25, 0, 26)])
    check('vsaddu-vv', list(vector_get().reg[26][:4]), [255, 255, 9, 5])
    reference.run([(0x009 << 20) | (2 << 12) | (3 << 7) | 0x73])
    check('vsaddu-vxsat', state.gpr[3], 1)
    reference.run([(0x00f << 20) | (2 << 12) | (3 << 7) | 0x73])
    check('vsaddu-vcsr', state.gpr[3], 1)
    pc = reference.run([instruction(0x22, 1, 24, 1, 3, 26)])
    check('vssubu-vi-illegal', [state.mcause[0], state.mepc[0]], [2, pc])
    vector = vector_get()
    vector.reg[24][:2] = (ctypes.c_uint8 * 2)(5, 3)
    check('seed-fixed-rounding', vector_api.set_state(0, ctypes.byref(vector)), 0)
    state.gpr[5] = 1
    for mode, expected in enumerate(((3, 2), (2, 2), (2, 1), (3, 1))):
        csr_write(0x00a, mode)
        reference.run([instruction(0x2a, 1, 24, 5, 4, 26)])
        check(f'vssrl-rm{mode}', list(vector_get().reg[26][:2]), list(expected))
    vector = vector_get()
    vector.reg[24][0] = 0x80
    vector.reg[25][0] = 0x80
    check('seed-vsmul-saturation', vector_api.set_state(0, ctypes.byref(vector)), 0)
    csr_write(0x009, 0)
    reference.run([instruction(0x27, 1, 24, 25, 0, 26)])
    check('vsmul-saturated-result', vector_get().reg[26][0], 0x7f)
    reference.run([(0x009 << 20) | (2 << 12) | (3 << 7) | 0x73])
    check('vsmul-vxsat', state.gpr[3], 1)
    reference.run([(0x00f << 20) | (2 << 12) | (3 << 7) | 0x73])
    check('vsmul-vcsr', state.gpr[3], 7)
    vset(0xc0, 1)
    vector = vector_get()
    vector.reg[24][:2] = (ctypes.c_uint8 * 2)(0xff, 0xff)
    check('seed-vnclipu-saturation', vector_api.set_state(0, ctypes.byref(vector)), 0)
    csr_write(0x009, 0)
    reference.run([instruction(0x2e, 1, 24, 0, 3, 26)])
    check('vnclipu-saturated-result', vector_get().reg[26][0], 0xff)
    reference.run([(0x009 << 20) | (2 << 12) | (3 << 7) | 0x73])
    check('vnclipu-vxsat', state.gpr[3], 1)
    vector = vector_get()
    vector.reg[24][:2] = (ctypes.c_uint8 * 2)(0, 0x80)
    check('seed-vnclip-saturation', vector_api.set_state(0, ctypes.byref(vector)), 0)
    csr_write(0x009, 0)
    reference.run([instruction(0x2f, 1, 24, 0, 3, 26)])
    check('vnclip-saturated-result', vector_get().reg[26][0], 0x80)
    reference.run([(0x009 << 20) | (2 << 12) | (3 << 7) | 0x73])
    check('vnclip-vxsat', state.gpr[3], 1)
    vset(0xc0, 4)
    vector = vector_get()
    vector.reg[16][:4] = (ctypes.c_uint8 * 4)(1, 1, 1, 2)
    vector.reg[24][:4] = (ctypes.c_uint8 * 4)(255, 128, 0, 1)
    check('seed-wide-addsub', vector_api.set_state(0, ctypes.byref(vector)), 0)
    for name, function, expected in (
        ('vwaddu-vv', 0x30, [0, 1, 129, 0, 1, 0, 3, 0]),
        ('vwadd-vv', 0x31, [0, 0, 129, 255, 1, 0, 3, 0]),
        ('vwsubu-vv', 0x32, [254, 0, 127, 0, 255, 255, 255, 255]),
        ('vwsub-vv', 0x33, [254, 255, 127, 255, 255, 255, 255, 255]),
    ):
        reference.run([instruction(function, 1, 24, 16, 2, 28)])
        check(name, list(vector_get().reg[28][:8]), expected)
    state.gpr[5] = 1
    reference.run([instruction(0x30, 1, 24, 5, 6, 28)])
    check('vwaddu-vx', list(vector_get().reg[28][:8]),
          [0, 1, 129, 0, 1, 0, 2, 0])
    state.gpr[5] = 0xff
    reference.run([instruction(0x31, 1, 24, 5, 6, 28)])
    check('vwadd-vx-signed', list(vector_get().reg[28][:8]),
          [254, 255, 127, 255, 255, 255, 0, 0])
    vector = vector_get()
    vector.reg[24][:8] = (ctypes.c_uint8 * 8)(0, 1, 255, 255, 0, 0, 255, 127)
    check('seed-wide-source', vector_api.set_state(0, ctypes.byref(vector)), 0)
    reference.run([instruction(0x34, 1, 24, 16, 2, 28)])
    check('vwaddu-wv', list(vector_get().reg[28][:8]),
          [1, 1, 0, 0, 1, 0, 1, 128])
    pc = reference.run([instruction(0x34, 1, 24, 25, 2, 28)])
    check('vwaddu-wv-source-eew-overlap-illegal',
          [state.mcause[0], state.mepc[0]], [2, pc])
    pc = reference.run([instruction(0x34, 1, 24, 26, 2, 28)])
    check('vwaddu-wv-source-eew-disjoint-legal', state.pc[0], pc + 4)
    reference.run([instruction(0x35, 1, 24, 16, 2, 28)])
    check('vwadd-wv', list(vector_get().reg[28][:8]),
          [1, 1, 0, 0, 1, 0, 1, 128])
    vector = vector_get()
    vector.reg[16][:4] = (ctypes.c_uint8 * 4)(255, 2, 128, 1)
    vector.reg[24][:4] = (ctypes.c_uint8 * 4)(255, 128, 2, 0)
    for name, function, form, source1, expected in (
        ('vwmulu-vv', 0x38, 2, 16, [1, 254, 0, 1, 0, 1, 0, 0]),
        ('vwmulsu-vv', 0x3a, 2, 16, [1, 255, 0, 255, 0, 1, 0, 0]),
        ('vwmul-vv', 0x3b, 2, 16, [1, 0, 0, 255, 0, 255, 0, 0]),
        ('vwmaccu-vv', 0x3c, 2, 16, [2, 254, 1, 1, 1, 1, 1, 0]),
        ('vwmacc-vv', 0x3d, 2, 16, [2, 0, 1, 255, 1, 255, 1, 0]),
        ('vwmaccsu-vv', 0x3f, 2, 16, [2, 255, 1, 1, 1, 255, 1, 0]),
        ('vwmaccus-vx', 0x3e, 6, 5, [2, 255, 129, 128, 255, 1, 1, 0]),
    ):
        vector.reg[28][:8] = (ctypes.c_uint8 * 8)(1, 0, 1, 0, 1, 0, 1, 0)
        check(f'seed-{name}', vector_api.set_state(0, ctypes.byref(vector)), 0)
        state.gpr[5] = 255
        reference.run([instruction(function, 1, 24, source1, form, 28)])
        check(name, list(vector_get().reg[28][:8]), expected)
    for name, function, form in (
        ('vwmul-reserved-illegal', 0x39, 2),
        ('vwmaccus-vv-illegal', 0x3e, 2),
    ):
        pc = reference.run([instruction(function, 1, 24, 16, form, 28)])
        check(name, [state.mcause[0], state.mepc[0]], [2, pc])
    vset(0xd0, 1)
    vector = vector_get()
    vector.reg[24][:4] = (ctypes.c_uint8 * 4)(4, 3, 2, 1)
    vector.reg[28][:8] = (ctypes.c_uint8 * 8)(1, 0, 0, 0, 0, 0, 0, 0)
    check('seed-vwmaccsu-negative-scalar', vector_api.set_state(0, ctypes.byref(vector)), 0)
    state.gpr[5] = reference.mask
    reference.run([instruction(0x3f, 1, 24, 5, 6, 28)])
    check('vwmaccsu-negative-scalar',
          int.from_bytes(bytes(vector_get().reg[28][:8]), 'little'),
          (1 - 0x01020304) & ((1 << 64) - 1))
    vset(0xd0, 2)
    vector = vector_get()
    vector.reg[24][:4] = (ctypes.c_uint8 * 4)(1, 128, 255, 255)
    check('seed-extension', vector_api.set_state(0, ctypes.byref(vector)), 0)
    reference.run([instruction(0x12, 1, 24, 6, 2, 28)])
    check('vzext-vf2', list(vector_get().reg[28][:8]),
          [1, 128, 0, 0, 255, 255, 0, 0])
    reference.run([instruction(0x12, 1, 24, 7, 2, 28)])
    check('vsext-vf2', list(vector_get().reg[28][:8]),
          [1, 128, 255, 255, 255, 255, 255, 255])
    vset(0xc0, 2)
    vector = vector_get()
    vector.reg[16][:2] = (ctypes.c_uint8 * 2)(12, 12)
    vector.reg[24][:4] = (ctypes.c_uint8 * 4)(0, 128, 255, 127)
    check('seed-narrow-shift', vector_api.set_state(0, ctypes.byref(vector)), 0)
    reference.run([instruction(0x2c, 1, 24, 16, 0, 28)])
    check('vnsrl-wv', list(vector_get().reg[28][:2]), [8, 7])
    pc = reference.run([instruction(0x2c, 1, 24, 25, 0, 28)])
    check('vnsrl-wv-source-eew-overlap-illegal',
          [state.mcause[0], state.mepc[0]], [2, pc])
    pc = reference.run([instruction(0x2c, 1, 24, 26, 0, 28)])
    check('vnsrl-wv-source-eew-disjoint-legal', state.pc[0], pc + 4)
    reference.run([instruction(0x2d, 1, 24, 12, 3, 28)])
    check('vnsra-wi', list(vector_get().reg[28][:2]), [248, 7])
    state.gpr[5] = reference.mask
    reference.run([instruction(0x2d, 1, 24, 5, 4, 28)])
    check('vnsra-wx-masked-shift', list(vector_get().reg[28][:2]), [255, 0])
    vset(0xd8, 1)
    vector = vector_get()
    vector.reg[24][0] = 0x80
    check('seed-extension-vf8', vector_api.set_state(0, ctypes.byref(vector)), 0)
    reference.run([instruction(0x12, 1, 24, 3, 2, 28)])
    check('vsext-vf8', list(vector_get().reg[28][:8]),
          [128, 255, 255, 255, 255, 255, 255, 255])
    pc = reference.run([instruction(0x30, 1, 24, 16, 2, 28)])
    check('vwaddu-e64-illegal', [state.mcause[0], state.mepc[0]], [2, pc])
    vset(0xc0, 8)
    vector = vector_get()
    vector.reg[0][0] = 0x24
    vector.reg[24][0] = 0xa4
    check('seed-mask-scan', vector_api.set_state(0, ctypes.byref(vector)), 0)
    reference.run([instruction(0x10, 1, 24, 16, 2, 3)])
    check('vcpop-m', state.gpr[3], 3)
    reference.run([instruction(0x10, 0, 24, 16, 2, 3)])
    check('vcpop-m-masked', state.gpr[3], 2)
    reference.run([instruction(0x10, 0, 24, 17, 2, 3)])
    check('vfirst-m-masked', state.gpr[3], 2)
    reference.run([instruction(0x10, 0, 0, 16, 2, 3)])
    check('vcpop-m-v0-source', state.gpr[3], 2)
    vector = vector_get()
    vector.reg[24][0] = 0
    check('seed-mask-scan-empty', vector_api.set_state(0, ctypes.byref(vector)), 0)
    reference.run([instruction(0x10, 1, 24, 17, 2, 3)])
    check('vfirst-m-none', state.gpr[3], reference.mask)
    vset(0xc0, 0)
    reference.run([instruction(0x10, 1, 24, 16, 2, 3)])
    check('vcpop-m-vl-zero', state.gpr[3], 0)
    reference.run([instruction(0x10, 1, 24, 17, 2, 3)])
    check('vfirst-m-vl-zero', state.gpr[3], reference.mask)
    vset(0xc0, 8)
    csr_write(0x008, 1)
    pc = reference.run([instruction(0x10, 1, 24, 16, 2, 3)])
    check('vcpop-m-vstart-illegal', [state.mcause[0], state.mepc[0]], [2, pc])
    vset(0xc0, 5)
    vector = vector_get()
    vector.reg[0][0] = 0x15
    vector.reg[8][:5] = (ctypes.c_uint8 * 5)(10, 20, 30, 40, 50)
    vector.reg[9][:5] = (ctypes.c_uint8 * 5)(*[0xa5] * 5)
    check('seed-slide', vector_api.set_state(0, ctypes.byref(vector)), 0)
    reference.run([instruction(0x0e, 1, 8, 2, 3, 9)])
    check('vslideup-vi', list(vector_get().reg[9][:5]), [0xa5, 0xa5, 10, 20, 30])
    reference.run([instruction(0x0f, 1, 8, 2, 3, 9)])
    check('vslidedown-vi', list(vector_get().reg[9][:5]), [30, 40, 50, 0xa5, 0xa5])
    state.gpr[5] = 3
    reference.run([instruction(0x0e, 1, 8, 5, 4, 9)])
    check('vslideup-vx', list(vector_get().reg[9][:5]), [30, 40, 50, 10, 20])
    state.gpr[5] = reference.mask
    reference.run([instruction(0x0f, 1, 8, 5, 4, 9)])
    check('vslidedown-vx-large', list(vector_get().reg[9][:5]), [0] * 5)
    state.gpr[5] = 0x78
    reference.run([instruction(0x0e, 1, 8, 5, 6, 9)])
    check('vslide1up-vx', list(vector_get().reg[9][:5]), [0x78, 10, 20, 30, 40])
    reference.run([instruction(0x0f, 1, 8, 5, 6, 9)])
    check('vslide1down-vx', list(vector_get().reg[9][:5]), [20, 30, 40, 50, 0x78])
    vector = vector_get()
    vector.reg[9][:5] = (ctypes.c_uint8 * 5)(*[0xa5] * 5)
    check('seed-slide-mask', vector_api.set_state(0, ctypes.byref(vector)), 0)
    reference.run([instruction(0x0f, 0, 8, 2, 3, 9)])
    check('vslidedown-vi-masked', list(vector_get().reg[9][:5]),
          [30, 0xa5, 50, 0xa5, 0xa5])
    csr_write(0x008, 2)
    reference.run([instruction(0x0f, 1, 8, 1, 3, 9)])
    check('vslidedown-vi-vstart', list(vector_get().reg[9][:5]),
          [30, 0xa5, 40, 50, 0xa5])
    csr_write(0x008, 7)
    reference.run([instruction(0x0f, 1, 8, 1, 3, 9)])
    check('vslidedown-vstart-past-vl', list(vector_get().reg[9][:5]),
          [30, 0xa5, 40, 50, 0xa5])
    reference.run([(0x008 << 20) | (2 << 12) | (3 << 7) | 0x73])
    check('vslide-vstart-cleared', state.gpr[3], 0)
    pc = reference.run([instruction(0x0e, 1, 8, 1, 3, 8)])
    check('vslideup-overlap-illegal', [state.mcause[0], state.mepc[0]], [2, pc])
    pc = reference.run([instruction(0x0f, 0, 8, 1, 3, 0)])
    check('vslidedown-masked-v0-illegal', [state.mcause[0], state.mepc[0]], [2, pc])
    reference.run([instruction(0x0f, 1, 8, 2, 3, 8)])
    check('vslidedown-overlap', list(vector_get().reg[8][:5]),
          [30, 40, 50, 0xa5, 0xa5])
    vset(0xc0, 0)
    reference.run([instruction(0x0e, 1, 8, 1, 3, 9)])
    check('vslideup-vl-zero', list(vector_get().reg[9][:5]),
          [30, 0xa5, 40, 50, 0xa5])
    vset(0xc0, 5)
    vector = vector_get()
    vector.reg[0][0] = 0x15
    vector.reg[8][:5] = (ctypes.c_uint8 * 5)(10, 20, 30, 40, 50)
    vector.reg[9][:5] = (ctypes.c_uint8 * 5)(4, 2, 0, 15, 16)
    vector.reg[10][:5] = (ctypes.c_uint8 * 5)(*[0xa5] * 5)
    for index, selected in enumerate((4, 2, 0, 15, 16)):
        vector.reg[12][index * 2] = selected
        vector.reg[12][index * 2 + 1] = 0
    check('seed-gather', vector_api.set_state(0, ctypes.byref(vector)), 0)
    reference.run([instruction(0x0c, 1, 8, 9, 0, 10)])
    check('vrgather-vv', list(vector_get().reg[10][:5]), [50, 30, 10, 0xa5, 0])
    vector = vector_get()
    vector.reg[10][:5] = (ctypes.c_uint8 * 5)(*[0xa5] * 5)
    check('seed-gather-mask', vector_api.set_state(0, ctypes.byref(vector)), 0)
    reference.run([instruction(0x0c, 0, 8, 9, 0, 10)])
    check('vrgather-vv-masked', list(vector_get().reg[10][:5]),
          [50, 0xa5, 10, 0xa5, 0])
    state.gpr[5] = 3
    reference.run([instruction(0x0c, 1, 8, 5, 4, 10)])
    check('vrgather-vx', list(vector_get().reg[10][:5]), [40] * 5)
    reference.run([instruction(0x0c, 1, 8, 31, 3, 10)])
    check('vrgather-vi-out-of-range', list(vector_get().reg[10][:5]), [0] * 5)
    reference.run([instruction(0x0e, 1, 8, 12, 0, 10)])
    check('vrgatherei16-vv', list(vector_get().reg[10][:5]),
          [50, 30, 10, 0xa5, 0])
    csr_write(0x008, 2)
    reference.run([instruction(0x0c, 1, 8, 9, 0, 10)])
    check('vrgather-vstart', list(vector_get().reg[10][:5]),
          [50, 30, 10, 0xa5, 0])
    for name, invalid_instruction in (
        ('vrgather-data-overlap-illegal', instruction(0x0c, 1, 8, 9, 0, 8)),
        ('vrgather-index-overlap-illegal', instruction(0x0c, 1, 8, 9, 0, 9)),
        ('vrgatherei16-misaligned-index-illegal', instruction(0x0e, 1, 8, 13, 0, 10)),
    ):
        pc = reference.run([invalid_instruction])
        check(name, [state.mcause[0], state.mepc[0]], [2, pc])
    vset(0xc0, 5)
    pc = reference.run([instruction(0x0e, 1, 8, 8, 0, 10)])
    check('vrgatherei16-different-eew-source-overlap-illegal',
          [state.mcause[0], state.mepc[0]], [2, pc])
    vset(0xc8, 5)
    pc = reference.run([instruction(0x0e, 1, 8, 8, 0, 10)])
    check('vrgatherei16-same-eew-source-overlap-legal', state.pc[0], pc + 4)
    vset(0xc3, 5)
    pc = reference.run([instruction(0x0e, 1, 8, 16, 0, 24)])
    check('vrgatherei16-emul-too-large', [state.mcause[0], state.mepc[0]], [2, pc])
    vset(0xc0, 8)
    vector = vector_get()
    vector.reg[0][0] = 0xb5
    vector.reg[24][0] = 0x28
    for reg in (25, 26, 27, 28, 29):
        vector.reg[reg][:8] = (ctypes.c_uint8 * 8)(*[0xa5] * 8)
    check('seed-mask-prefix', vector_api.set_state(0, ctypes.byref(vector)), 0)
    reference.run([instruction(0x14, 1, 24, 1, 2, 25)])
    check('vmsbf-m', vector_get().reg[25][0], 0x07)
    reference.run([instruction(0x14, 1, 24, 2, 2, 26)])
    check('vmsof-m', vector_get().reg[26][0], 0x08)
    reference.run([instruction(0x14, 1, 24, 3, 2, 27)])
    check('vmsif-m', vector_get().reg[27][0], 0x0f)
    vector = vector_get()
    vector.reg[25][0] = 0xa5
    check('seed-mask-prefix-masked', vector_api.set_state(0, ctypes.byref(vector)), 0)
    reference.run([instruction(0x14, 0, 24, 1, 2, 25)])
    check('vmsbf-m-masked', vector_get().reg[25][0], 0x15)
    reference.run([instruction(0x14, 1, 24, 16, 2, 28)])
    check('viota-m', list(vector_get().reg[28][:8]), [0, 0, 0, 0, 1, 1, 2, 2])
    vector = vector_get()
    vector.reg[28][:8] = (ctypes.c_uint8 * 8)(*[0xa5] * 8)
    check('seed-viota-masked', vector_api.set_state(0, ctypes.byref(vector)), 0)
    reference.run([instruction(0x14, 0, 24, 16, 2, 28)])
    check('viota-m-masked', list(vector_get().reg[28][:8]),
          [0, 0xa5, 0, 0xa5, 0, 0, 0xa5, 1])
    reference.run([instruction(0x14, 0, 0, 17, 2, 29)])
    check('vid-v-masked', list(vector_get().reg[29][:8]),
          [0, 0xa5, 2, 0xa5, 4, 5, 0xa5, 7])
    csr_write(0x008, 1)
    for name, invalid_instruction in (
        ('vmsbf-vstart-illegal', instruction(0x14, 1, 24, 1, 2, 25)),
        ('viota-vstart-illegal', instruction(0x14, 1, 24, 16, 2, 28)),
    ):
        pc = reference.run([invalid_instruction])
        check(name, [state.mcause[0], state.mepc[0]], [2, pc])
    vset(0xc0, 8)
    for name, invalid_instruction in (
        ('vmsbf-source-overlap-illegal', instruction(0x14, 1, 24, 1, 2, 24)),
        ('vmsbf-mask-overlap-illegal', instruction(0x14, 0, 24, 1, 2, 0)),
        ('viota-source-overlap-illegal', instruction(0x14, 1, 24, 16, 2, 24)),
        ('viota-mask-overlap-illegal', instruction(0x14, 0, 24, 16, 2, 0)),
        ('vid-source-nonzero-illegal', instruction(0x14, 1, 24, 17, 2, 29)),
    ):
        pc = reference.run([invalid_instruction])
        check(name, [state.mcause[0], state.mepc[0]], [2, pc])
    vector = vector_get()
    vector.reg[8][:8] = (ctypes.c_uint8 * 8)(10, 20, 30, 40, 50, 60, 70, 80)
    vector.reg[12][:8] = (ctypes.c_uint8 * 8)(*[0xa5] * 8)
    vector.reg[24][0] = 0x2d
    check('seed-compress', vector_api.set_state(0, ctypes.byref(vector)), 0)
    reference.run([instruction(0x17, 1, 8, 24, 2, 12)])
    check('vcompress-vm', list(vector_get().reg[12][:8]),
          [10, 30, 40, 60, 0xa5, 0xa5, 0xa5, 0xa5])
    csr_write(0x008, 1)
    pc = reference.run([instruction(0x17, 1, 8, 24, 2, 12)])
    check('vcompress-vstart-illegal', [state.mcause[0], state.mepc[0]], [2, pc])
    vset(0xc0, 8)
    for name, invalid_instruction in (
        ('vcompress-masked-illegal', instruction(0x17, 0, 8, 24, 2, 12)),
        ('vcompress-data-overlap-illegal', instruction(0x17, 1, 8, 24, 2, 8)),
        ('vcompress-mask-overlap-illegal', instruction(0x17, 1, 8, 24, 2, 24)),
        ('vcompress-data-mask-v0-illegal', instruction(0x17, 1, 0, 0, 2, 12)),
    ):
        pc = reference.run([invalid_instruction])
        check(name, [state.mcause[0], state.mepc[0]], [2, pc])
    pc = reference.run([instruction(0x17, 1, 8, 0, 2, 12)])
    check('vcompress-mask-v0-legal', state.pc[0], pc + 4)
    vset(0xc1, 8)
    pc = reference.run([instruction(0x17, 1, 8, 9, 2, 24)])
    check('vcompress-data-mask-group-overlap-illegal',
          [state.mcause[0], state.mepc[0]], [2, pc])
    vset(0xc0, 8)
    vector = vector_get()
    vector.reg[9][:] = (ctypes.c_uint8 * 16)(*[0xa5] * 16)
    check('restore-carry-source', vector_api.set_state(0, ctypes.byref(vector)), 0)
