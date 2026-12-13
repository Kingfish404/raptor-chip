"""Vector memory, FOF, whole-register, group-move and masked-memory checks."""

import ctypes

from isa._vector_data import (
    VectorState, fof_instruction, group_move_instruction, indexed_instruction,
    instruction, mask_instruction, memory_instruction, segment_instruction,
    strided_instruction, whole_instruction,
)


def run_memory_cases(ctx):
    """Exercise unit-stride, strided, indexed, FOF, whole-reg, mask mem and v0 overlap."""
    args = ctx.args
    reference = ctx.reference
    state = ctx.state
    vector_api = ctx.vector_api
    check = ctx.check
    vector_get = ctx.vector_get
    csr_write = ctx.csr_write
    vset = ctx.vset
    vset(0xc0, 4)
    data_address = 0x80071000
    reference.write(data_address, bytes([4, 5, 6, 7] + [0x99] * 12))
    state.gpr[1] = data_address + 1
    csr_write(0x008, 16)
    before = list(vector_get().reg[8])
    pc = reference.run([memory_instruction(False, 5, 1, 1, 8)])
    check('vle16-vstart-vlmax-noop-pc', state.pc[0], pc + 4)
    check('vle16-vstart-vlmax-noop-vector', list(vector_get().reg[8]), before)
    reference.run([(0x008 << 20) | (2 << 12) | (3 << 7) | 0x73])
    check('vle16-vstart-vlmax-noop-cleared', state.gpr[3], 0)
    state.gpr[1] = data_address
    reference.run([memory_instruction(False, 0, 1, 1, 8)])
    check('vle8', list(vector_get().reg[8][:4]), [4, 5, 6, 7])
    state.gpr[1] = data_address + 8
    reference.run([memory_instruction(True, 0, 1, 1, 8)])
    check('vse8', list(reference.read(data_address + 8, 4)), [4, 5, 6, 7])
    csr_write(0x008, 2)
    state.gpr[1] = data_address + 4
    reference.run([memory_instruction(True, 0, 1, 1, 8)])
    check('vse8-vstart', list(reference.read(data_address + 4, 4)), [0x99, 0x99, 6, 7])
    reference.run([(0x008 << 20) | (2 << 12) | (3 << 7) | 0x73])
    check('vse8-vstart-cleared', state.gpr[3], 0)

    stride_address = data_address + 384
    reference.write(stride_address, bytes(range(32)))
    vset(0xc0, 4)
    state.gpr[1] = stride_address
    state.gpr[2] = 2
    reference.run([strided_instruction(False, 0, 1, 1, 2, 8)])
    check('vlse8-positive', list(vector_get().reg[8][:4]), [0, 2, 4, 6])
    state.gpr[1] = stride_address + 6
    state.gpr[2] = (-2) & reference.mask
    reference.run([strided_instruction(False, 0, 1, 1, 2, 8)])
    check('vlse8-negative', list(vector_get().reg[8][:4]), [6, 4, 2, 0])
    state.gpr[1] = stride_address + 3
    state.gpr[2] = 0
    reference.run([strided_instruction(False, 0, 1, 1, 2, 8)])
    check('vlse8-zero', list(vector_get().reg[8][:4]), [3] * 4)

    vector = vector_get()
    vector.reg[0][0] = 0x0a
    vector.reg[8][:4] = (ctypes.c_uint8 * 4)(9, 10, 11, 12)
    check('seed-strided-store', vector_api.set_state(0, ctypes.byref(vector)), 0)
    state.gpr[1] = stride_address + 16
    state.gpr[2] = 3
    csr_write(0x008, 2)
    reference.run([strided_instruction(True, 0, 1, 1, 2, 8)])
    stored = list(reference.read(stride_address + 16, 12))
    check('vsse8-vstart', [stored[0], stored[3], stored[6], stored[9]],
          [16, 19, 11, 12])
    vector = vector_get()
    vector.reg[8][:4] = (ctypes.c_uint8 * 4)(*[0xa5] * 4)
    check('seed-strided-mask', vector_api.set_state(0, ctypes.byref(vector)), 0)
    state.gpr[1] = stride_address
    state.gpr[2] = 2
    reference.run([strided_instruction(False, 0, 0, 1, 2, 8)])
    check('vlse8-masked', list(vector_get().reg[8][:4]), [0xa5, 2, 0xa5, 6])
    vset(0xc8, 4)
    state.gpr[1] = stride_address
    state.gpr[2] = 3
    pc = reference.run([strided_instruction(False, 5, 1, 1, 2, 10)])
    check('vlse16-misaligned-stride-pc', state.pc[0], pc + 4)
    check('vlse16-misaligned-stride-data', list(vector_get().reg[10][:8]),
          [0, 1, 3, 4, 6, 7, 9, 10])
    reference.run([(0x008 << 20) | (2 << 12) | (3 << 7) | 0x73])
    check('vlse16-misaligned-stride-vstart', state.gpr[3], 0)
    csr_write(0x008, 0)

    vset(0xc0, 4)
    vector = vector_get()
    vector.reg[16][:4] = (ctypes.c_uint8 * 4)(0, 4, 8, 12)
    vector.reg[8][:4] = (ctypes.c_uint8 * 4)(*[0xa5] * 4)
    check('seed-indexed-ei8', vector_api.set_state(0, ctypes.byref(vector)), 0)
    state.gpr[1] = stride_address
    reference.run([indexed_instruction(False, 0, 1, 1, 16, 8)])
    check('vluxei8', list(vector_get().reg[8][:4]), [0, 4, 8, 12])
    state.gpr[1] = stride_address + 16
    reference.run([indexed_instruction(True, 0, 1, 1, 16, 8, ordered=True)])
    stored = list(reference.read(stride_address + 16, 32))
    check('vsoxei8', [stored[index] for index in (0, 4, 8, 12)], [0, 4, 8, 12])

    vector = vector_get()
    vector.reg[16][:8] = (ctypes.c_uint8 * 8)(0, 0, 4, 0, 8, 0, 12, 0)
    check('seed-indexed-ei16', vector_api.set_state(0, ctypes.byref(vector)), 0)
    state.gpr[1] = stride_address
    reference.run([indexed_instruction(False, 5, 1, 1, 16, 8)])
    check('vluxei16-data-e8', list(vector_get().reg[8][:4]), [0, 4, 8, 12])
    pc = reference.run([indexed_instruction(False, 5, 1, 1, 16, 17)])
    check('vluxei16-overlap-illegal', [state.mcause[0], state.mepc[0]], [2, pc])

    vset(0xc8, 4)
    vector = vector_get()
    vector.reg[16][:4] = (ctypes.c_uint8 * 4)(0, 4, 8, 12)
    check('seed-indexed-data-e16', vector_api.set_state(0, ctypes.byref(vector)), 0)
    state.gpr[1] = stride_address
    reference.run([indexed_instruction(False, 0, 1, 1, 16, 10, ordered=True)])
    check('vloxei8-data-e16', list(vector_get().reg[10][:8]),
          [0, 1, 4, 5, 8, 9, 12, 13])

    original_vector = vector_get()
    vector = vector_get()
    vector.reg[8][:8] = (ctypes.c_uint8 * 8)(0, 8, 16, 24, 32, 40, 48, 56)
    vector.reg[9][:8] = (ctypes.c_uint8 * 8)(1, 2, 3, 4, 5, 6, 7, 8)
    check('seed-indexed-store-overlap', vector_api.set_state(0, ctypes.byref(vector)), 0)
    overlap_address = stride_address + 48
    for ordered in (False, True):
        reference.write(overlap_address, bytes([0xee] * 32))
        state.gpr[1] = overlap_address
        opcode = indexed_instruction(True, 0, 1, 1, 8, 8, ordered=ordered) | (1 << 29)
        csr_write(0x008, 1)
        pc = reference.run([opcode])
        check(f'indexed-segment-store-overlap-illegal-{ordered}',
              [state.pc[0], state.mcause[0], state.mepc[0], state.mtval[0]],
              [state.mtvec[0], 2, pc, opcode])
        check(f'indexed-segment-store-overlap-memory-unchanged-{ordered}',
              list(reference.read(overlap_address, 32)), [0xee] * 32)
        check(f'indexed-segment-store-overlap-registers-unchanged-{ordered}',
              bytes(vector_get()).hex(), bytes(vector).hex())
        reference.run([(0x008 << 20) | (2 << 12) | (3 << 7) | 0x73])
        check(f'indexed-segment-store-overlap-vstart-preserved-{ordered}', state.gpr[3], 1)
    check('restore-indexed-store-overlap',
          vector_api.set_state(0, ctypes.byref(original_vector)), 0)

    vset(0xc0, 4)
    vector = vector_get()
    vector.reg[8][:4] = (ctypes.c_uint8 * 4)(4, 5, 6, 7)
    check('restore-unit-source', vector_api.set_state(0, ctypes.byref(vector)), 0)

    reference.write(data_address + 16, bytes(range(1, 10)))
    state.gpr[1] = data_address + 16
    reference.run([memory_instruction(False, 5, 1, 1, 10)])
    check('vle16-emul2', list(vector_get().reg[10][:8]), [1, 2, 3, 4, 5, 6, 7, 8])
    pc = reference.run([memory_instruction(False, 5, 1, 1, 11)])
    check('vle16-misaligned-group', [state.mcause[0], state.mepc[0]], [2, pc])
    state.gpr[1] = data_address + 17
    pc = reference.run([memory_instruction(False, 5, 1, 1, 10)])
    check('vle16-misaligned-address', state.pc[0], pc + 4)
    check('vle16-misaligned-data', list(vector_get().reg[10][:8]), list(range(2, 10)))
    reference.write(data_address + 16, bytes([0xee] * 10))
    pc = reference.run([memory_instruction(True, 5, 1, 1, 10)])
    check('vse16-misaligned-address', state.pc[0], pc + 4)
    check('vse16-misaligned-data', list(reference.read(data_address + 16, 10)),
          [0xee] + list(range(2, 10)) + [0xee])

    vset(0xc0, 16)
    reference.write(data_address + 64, bytes(range(64)))
    state.gpr[1] = data_address + 64
    reference.run([memory_instruction(False, 6, 1, 1, 16)])
    check('vle32-emul4-first', list(vector_get().reg[16]), list(range(16)))
    check('vle32-emul4-last', list(vector_get().reg[19]), list(range(48, 64)))
    state.gpr[1] = data_address + 128
    reference.run([memory_instruction(True, 6, 1, 1, 16)])
    check('vse32-emul4', list(reference.read(data_address + 128, 64)), list(range(64)))

    vset(0xd8, 2)
    state.gpr[1] = data_address + 64
    reference.run([memory_instruction(False, 7, 1, 1, 20)])
    check('vle64', list(vector_get().reg[20]), list(range(16)))
    state.gpr[1] = data_address + 192
    reference.run([memory_instruction(True, 7, 1, 1, 20)])
    check('vse64', list(reference.read(data_address + 192, 16)), list(range(16)))
    state.gpr[1] = data_address + 193
    pc = reference.run([memory_instruction(True, 7, 1, 1, 20)])
    check('vse64-misaligned', state.pc[0], pc + 4)
    check('vse64-misaligned-data', list(reference.read(data_address + 192, 17)),
          [0] + list(range(16)))
    vset(0xd8, 1)
    reference.write(data_address + 208, bytes(range(16)))
    state.gpr[1] = data_address + 208
    reference.run([segment_instruction(False, 7, 2, 1, 1, 20)])
    check('vlseg2e64-first', list(vector_get().reg[20][:8]), list(range(8)))
    check('vlseg2e64-second', list(vector_get().reg[21][:8]), list(range(8, 16)))
    state.gpr[1] = data_address + 224
    reference.run([segment_instruction(True, 7, 2, 1, 1, 20)])
    check('vsseg2e64', list(reference.read(data_address + 224, 16)), list(range(16)))
    vset(0xd8, 2)
    state.gpr[1] = data_address + 208
    if args.xlen == 32:
        for store in (False, True):
            opcode = indexed_instruction(store, 7, 1, 1, 8, 22)
            before = vector_get()
            pc = reference.run([opcode])
            check(f'{"vsuxei" if store else "vluxei"}64-rv32-illegal',
                  [state.mcause[0], state.mepc[0]], [2, pc])
            check(f'{"vsuxei" if store else "vluxei"}64-rv32-no-write',
                  list(vector_get().reg[22]), list(before.reg[22]))
            check(f'{"vsuxei" if store else "vluxei"}64-rv32-memory-unchanged',
                  list(reference.read(data_address + 208, 16)), list(range(16)))
    else:
        offsets = vector_get()
        original_vectors = VectorState.from_buffer_copy(offsets)
        offsets.reg[8][:16] = (ctypes.c_uint8 * 16).from_buffer_copy(
            (0).to_bytes(8, 'little') + (8).to_bytes(8, 'little'))
        check('seed-indexed-ei64', vector_api.set_state(0, ctypes.byref(offsets)), 0)
        reference.run([indexed_instruction(False, 7, 1, 1, 8, 22)])
        check('vluxei64-rv64', list(vector_get().reg[22]), list(range(16)))
        state.gpr[1] = data_address + 240
        reference.run([indexed_instruction(True, 7, 1, 1, 8, 22)])
        check('vsuxei64-rv64', list(reference.read(data_address + 240, 16)),
              list(range(16)))
        check('restore-indexed-ei64', vector_api.set_state(0, ctypes.byref(original_vectors)), 0)

    state.gpr[1] = data_address + 16
    vset(0xc0, 2)
    csr_write(0x008, 3)
    before = list(vector_get().reg[8])
    reference.run([memory_instruction(False, 0, 1, 1, 8)])
    check('vstart-ge-vl-noop', list(vector_get().reg[8]), before)
    reference.run([(0x008 << 20) | (2 << 12) | (3 << 7) | 0x73])
    check('vstart-ge-vl-cleared', state.gpr[3], 0)
    vset(0xc0, 0)
    reference.run([instruction(0x10, 1, 8, 0, 2, 3)])
    check('vmv-x-s-vl-zero', state.gpr[3], 4)

    vset(0xc0, 4)
    edge_address = 0x8ffffffe
    reference.write(edge_address, bytes([0x11, 0x22]))
    state.gpr[1] = edge_address
    pc = reference.run([memory_instruction(False, 0, 1, 1, 9)])
    check('vle8-fault', [state.mcause[0], state.mepc[0]], [5, pc])
    check('vle8-partial', list(vector_get().reg[9][:4]), [0x11, 0x22, 0xa5, 0xa5])
    reference.run([(0x008 << 20) | (2 << 12) | (3 << 7) | 0x73])
    check('vle8-fault-vstart', state.gpr[3], 2)

    vset(0xc0, 4)
    state.gpr[1] = edge_address
    pc = reference.run([memory_instruction(True, 0, 1, 1, 8)])
    check('vse8-fault', [state.mcause[0], state.mepc[0]], [7, pc])
    check('vse8-partial', list(reference.read(edge_address, 2)), [4, 5])
    reference.run([(0x008 << 20) | (2 << 12) | (3 << 7) | 0x73])
    check('vse8-fault-vstart', state.gpr[3], 2)

    vset(0xc0, 4)
    values = vector_get()
    values.reg[9][:] = (ctypes.c_uint8 * 16)(*[0xa5] * 16)
    check('seed-fof-destination', vector_api.set_state(0, ctypes.byref(values)), 0)
    reference.write(edge_address, bytes([0x11, 0x22]))
    state.gpr[1] = edge_address
    pc = reference.run([fof_instruction(0, 1, 1, 9)])
    check('vle8ff-trim-no-trap', state.pc[0], pc + 4)
    check('vle8ff-trim-data', list(vector_get().reg[9][:4]),
          [0x11, 0x22, 0xa5, 0xa5])
    reference.run([(0xc20 << 20) | (2 << 12) | (3 << 7) | 0x73])
    check('vle8ff-trim-vl', state.gpr[3], 2)
    reference.run([(0x008 << 20) | (2 << 12) | (3 << 7) | 0x73])
    check('vle8ff-trim-vstart', state.gpr[3], 0)

    vset(0xc0, 4)
    state.gpr[1] = edge_address + 2
    before = list(vector_get().reg[9][:4])
    pc = reference.run([fof_instruction(0, 1, 1, 9)])
    check('vle8ff-first-fault', [state.mcause[0], state.mepc[0], state.mtval[0]],
          [5, pc, edge_address + 2])
    check('vle8ff-first-fault-data', list(vector_get().reg[9][:4]), before)
    reference.run([(0xc20 << 20) | (2 << 12) | (3 << 7) | 0x73])
    check('vle8ff-first-fault-vl', state.gpr[3], 4)

    vset(0xc0, 4)
    values = vector_get()
    values.reg[0][0] = 0x02
    values.reg[9][:] = (ctypes.c_uint8 * 16)(*[0xa5] * 16)
    check('seed-fof-masked-first', vector_api.set_state(0, ctypes.byref(values)), 0)
    state.gpr[1] = edge_address + 2
    pc = reference.run([fof_instruction(0, 0, 1, 9)])
    check('vle8ff-masked-first-trim', state.pc[0], pc + 4)
    check('vle8ff-masked-first-data', list(vector_get().reg[9][:4]), [0xa5] * 4)
    reference.run([(0xc20 << 20) | (2 << 12) | (3 << 7) | 0x73])
    check('vle8ff-masked-first-vl', state.gpr[3], 1)
    reference.run([(0x008 << 20) | (2 << 12) | (3 << 7) | 0x73])
    check('vle8ff-masked-first-vstart', state.gpr[3], 0)

    vset(0xc8, 4)
    csr_write(0x008, 1)
    state.gpr[1] = data_address + 17
    before = list(vector_get().reg[10][:2])
    pc = reference.run([fof_instruction(5, 1, 1, 10)])
    check('vle16ff-restart-misaligned-no-trap', state.pc[0], pc + 4)
    check('vle16ff-restart-misaligned-data', list(vector_get().reg[10][:8]),
          before + list(reference.read(data_address + 19, 6)))
    reference.run([(0xc20 << 20) | (2 << 12) | (3 << 7) | 0x73])
    check('vle16ff-restart-misaligned-vl', state.gpr[3], 4)
    reference.run([(0x008 << 20) | (2 << 12) | (3 << 7) | 0x73])
    check('vle16ff-restart-misaligned-vstart', state.gpr[3], 0)

    vset(0xc0, 4)
    state.gpr[1] = data_address
    pc = reference.run([memory_instruction(True, 0, 1, 1, 9) | (16 << 20)])
    check('vse8-fof-illegal', [state.mcause[0], state.mepc[0]], [2, pc])

    if args.xlen == 64:
        root, middle, leaf = 0x82000000, 0x82001000, 0x82002000
        physical, virtual = 0x81000000, 0x41000000
        for table in (root, middle, leaf):
            reference.write(table, bytes(4096))
        for address, entry in (
            (root + ((virtual >> 30) & 511) * 8, ((middle >> 12) << 10) | 1),
            (middle + ((virtual >> 21) & 511) * 8, ((leaf >> 12) << 10) | 1),
            (leaf + ((virtual >> 12) & 511) * 8, ((physical >> 12) << 10) | 0xcf),
        ):
            reference.write(address, entry.to_bytes(8, 'little'))
        reference.write(physical + 4094, bytes([0x31, 0x32]))
        state.satp[0] = (8 << 60) | (root >> 12)
        state.mstatus[0] = (state.mstatus[0] & ~(3 << 11)) | (1 << 17) | (1 << 11)
        reference.run([0x12000073])
        vset(0xc0, 4)
        state.gpr[1] = virtual + 4094
        pc = reference.run([fof_instruction(0, 1, 1, 9)])
        check('vle8ff-page-trim-no-trap', state.pc[0], pc + 4)
        check('vle8ff-page-trim-data', list(vector_get().reg[9][:2]), [0x31, 0x32])
        reference.run([(0xc20 << 20) | (2 << 12) | (3 << 7) | 0x73])
        check('vle8ff-page-trim-vl', state.gpr[3], 2)
        reference.run([(0x008 << 20) | (2 << 12) | (3 << 7) | 0x73])
        check('vle8ff-page-trim-vstart', state.gpr[3], 0)
        vset(0xc0, 4)
        state.gpr[1] = virtual + 4096
        pc = reference.run([fof_instruction(0, 1, 1, 9)])
        check('vle8ff-first-page-fault',
              [state.mcause[0], state.mepc[0], state.mtval[0]],
              [13, pc, virtual + 4096])
        reference.run([(0xc20 << 20) | (2 << 12) | (3 << 7) | 0x73])
        check('vle8ff-first-page-fault-vl', state.gpr[3], 4)
        state.mstatus[0] &= ~(1 << 17)
        state.satp[0] = 0
        reference.run([0x12000073])

    vset(0xff, 0)
    reference.run([(0xc21 << 20) | (2 << 12) | (3 << 7) | 0x73])
    check('whole-vill', state.gpr[3], 1 << (args.xlen - 1))
    reference.run([(0xc20 << 20) | (2 << 12) | (3 << 7) | 0x73])
    check('whole-vl-zero', state.gpr[3], 0)
    values = vector_get()
    for reg in range(8, 24):
        for byte in range(16):
            values.reg[reg][byte] = (reg * 16 + byte) & 0xff
    check('seed-whole-registers', vector_api.set_state(0, ctypes.byref(values)), 0)

    whole_cases = [(1, 0, 9), (2, 5, 10), (4, 6, 12), (8, 0, 16), (8, 7, 16)]
    for case_index, (registers, width, source_reg) in enumerate(whole_cases):
        address = data_address + 512 + case_index * 256
        size = registers * 16
        expected_store = bytes((reg * 16 + byte) & 0xff
                               for reg in range(source_reg, source_reg + registers)
                               for byte in range(16))
        state.gpr[1] = address
        reference.run([whole_instruction(True, 0, registers, 1, source_reg)])
        check(f'vs{registers}r-vill', list(reference.read(address, size)), list(expected_store))
        expected_load = bytes((byte + case_index * 17) & 0xff for byte in range(size))
        reference.write(address, expected_load)
        reference.run([whole_instruction(False, width, registers, 1, 24)])
        loaded = bytes(byte for reg in range(24, 24 + registers)
                       for byte in vector_get().reg[reg])
        check(f'vl{registers}re{8 << (width - 4) if width else 8}-vill',
              list(loaded), list(expected_load))

    values = vector_get()
    values.reg[25][:] = (ctypes.c_uint8 * 16)(*[0xa5] * 16)
    check('seed-whole-restart', vector_api.set_state(0, ctypes.byref(values)), 0)
    state.gpr[1] = data_address + 2048
    reference.write(state.gpr[1], bytes(range(16)))
    csr_write(0x008, 2)
    reference.run([whole_instruction(False, 0, 1, 1, 25)])
    check('whole-vstart-prefix', list(vector_get().reg[25]), [0xa5, 0xa5] + list(range(2, 16)))
    csr_write(0x008, 16)
    before = list(vector_get().reg[25])
    pc = reference.run([whole_instruction(False, 0, 1, 1, 25)])
    check('whole-load-vstart-ge-evl-completes', state.pc[0], pc + 4)
    check('whole-load-vstart-ge-evl-undisturbed', list(vector_get().reg[25]), before)
    csr_write(0x008, 16)
    pc = reference.run([whole_instruction(True, 0, 1, 1, 9)])
    check('whole-store-vstart-ge-evl-completes', state.pc[0], pc + 4)
    check('whole-store-vstart-ge-evl-undisturbed',
          list(reference.read(state.gpr[1], 16)), list(range(16)))
    reference.run([(0x008 << 20) | (2 << 12) | (3 << 7) | 0x73])
    check('whole-vstart-cleared', state.gpr[3], 0)
    csr_write(0x008, 0)

    values = vector_get()
    values.reg[25][:] = (ctypes.c_uint8 * 16)(*[0xa5] * 16)
    check('seed-whole-fault', vector_api.set_state(0, ctypes.byref(values)), 0)
    reference.write(edge_address, bytes([0x11, 0x22]))
    state.gpr[1] = edge_address
    pc = reference.run([whole_instruction(False, 0, 1, 1, 25)])
    check('whole-load-fault', [state.mcause[0], state.mepc[0]], [5, pc])
    check('whole-load-partial', list(vector_get().reg[25][:4]), [0x11, 0x22, 0xa5, 0xa5])
    reference.run([(0x008 << 20) | (2 << 12) | (3 << 7) | 0x73])
    check('whole-load-fault-vstart', state.gpr[3], 2)
    csr_write(0x008, 0)
    state.gpr[1] = edge_address
    pc = reference.run([whole_instruction(True, 0, 1, 1, 9)])
    check('whole-store-fault', [state.mcause[0], state.mepc[0]], [7, pc])
    check('whole-store-partial', list(reference.read(edge_address, 2)), [144, 145])
    reference.run([(0x008 << 20) | (2 << 12) | (3 << 7) | 0x73])
    check('whole-store-fault-vstart', state.gpr[3], 2)
    csr_write(0x008, 0)

    state.gpr[1] = data_address + 512
    invalid_whole = [
        ('whole-nregs3-illegal', whole_instruction(False, 0, 3, 1, 24)),
        ('whole-group-align-illegal', whole_instruction(False, 0, 2, 1, 25)),
        ('whole-masked-illegal', whole_instruction(False, 0, 1, 1, 24, vm=0)),
        ('whole-store-width-illegal', whole_instruction(True, 5, 1, 1, 24)),
        ('whole-mop-illegal', whole_instruction(False, 0, 1, 1, 24) | (1 << 26)),
    ]
    for name, invalid_instruction in invalid_whole:
        pc = reference.run([invalid_instruction])
        check(name, [state.mcause[0], state.mepc[0]], [2, pc])

    pc = reference.run([group_move_instruction(1, 8, 24)])
    check('vmv1r-vill-illegal', [state.mcause[0], state.mepc[0]], [2, pc])
    vset(0xc0, 0)
    values = vector_get()
    for reg in range(8, 16):
        for byte in range(16):
            values.reg[reg][byte] = (reg * 16 + byte) & 0xff
    check('seed-whole-move-source', vector_api.set_state(0, ctypes.byref(values)), 0)
    for registers in (1, 2, 4, 8):
        values = vector_get()
        for reg in range(24, 32):
            for byte in range(16):
                values.reg[reg][byte] = 0xa5
        check('seed-whole-move-destination', vector_api.set_state(0, ctypes.byref(values)), 0)
        reference.run([group_move_instruction(registers, 8, 24)])
        moved = [byte for reg in range(24, 24 + registers)
                 for byte in vector_get().reg[reg]]
        expected = [byte for reg in range(8, 8 + registers)
                    for byte in vector_get().reg[reg]]
        check(f'vmv{registers}r-vl-zero', moved, expected)

    before = [byte for reg in range(8, 16) for byte in vector_get().reg[reg]]
    csr_write(0x008, 2)
    reference.run([group_move_instruction(8, 8, 8)])
    actual = [byte for reg in range(8, 16) for byte in vector_get().reg[reg]]
    check('vmv8r-same-group', actual, before)
    reference.run([(0x008 << 20) | (2 << 12) | (3 << 7) | 0x73])
    check('vmv8r-same-group-vstart-cleared', state.gpr[3], 0)

    values = vector_get()
    values.reg[25][:] = (ctypes.c_uint8 * 16)(*[0xa5] * 16)
    check('seed-move-restart', vector_api.set_state(0, ctypes.byref(values)), 0)
    csr_write(0x008, 2)
    reference.run([group_move_instruction(1, 8, 25)])
    check('vmv1r-vstart-byte', list(vector_get().reg[25]),
          [0xa5] * 2 + list(vector_get().reg[8][2:]))
    csr_write(0x008, 16)
    before = list(vector_get().reg[25])
    pc = reference.run([group_move_instruction(1, 8, 25)])
    check('vmv1r-vstart-eq-evl-completes', state.pc[0], pc + 4)
    check('vmv1r-vstart-eq-evl-undisturbed', list(vector_get().reg[25]), before)
    reference.run([(0x008 << 20) | (2 << 12) | (3 << 7) | 0x73])
    check('vmv1r-vstart-cleared', state.gpr[3], 0)
    csr_write(0x008, 17)
    pc = reference.run([group_move_instruction(1, 8, 25)])
    check('vmv1r-vstart-gt-evl-completes', state.pc[0], pc + 4)
    check('vmv1r-vstart-gt-evl-undisturbed', list(vector_get().reg[25]), before)
    csr_write(0x008, 0)

    vset(0xd0, 0)
    values = vector_get()
    values.reg[25][:] = (ctypes.c_uint8 * 16)(*[0xa5] * 16)
    check('seed-move-e32-restart', vector_api.set_state(0, ctypes.byref(values)), 0)
    csr_write(0x008, 1)
    reference.run([group_move_instruction(1, 8, 25)])
    check('vmv1r-vstart-e32', list(vector_get().reg[25]),
          [0xa5] * 4 + list(vector_get().reg[8][4:]))
    vset(0xc0, 0)
    invalid_moves = [
        ('vmv3r-illegal', group_move_instruction(3, 8, 24)),
        ('vmv2r-source-align-illegal', group_move_instruction(2, 9, 24)),
        ('vmv2r-destination-align-illegal', group_move_instruction(2, 8, 25)),
        ('vmv1r-masked-illegal', group_move_instruction(1, 8, 24, vm=0)),
    ]
    for name, invalid_instruction in invalid_moves:
        pc = reference.run([invalid_instruction])
        check(name, [state.mcause[0], state.mepc[0]], [2, pc])

    values = vector_get()
    for reg in (15, 24):
        for byte in range(16):
            values.reg[reg][byte] = 0xa5
    check('restore-ordinary-destinations', vector_api.set_state(0, ctypes.byref(values)), 0)
    vset(0xc0, 4)
    values = vector_get()
    values.reg[0][0] = 0x0a
    for index, value in enumerate([250, 1, 128, 127]):
        values.reg[1][index] = value
    for index, value in enumerate([10, 2, 1, 128]):
        values.reg[2][index] = value
    check('seed-integer-operands', vector_api.set_state(0, ctypes.byref(values)), 0)

    integer_cases = [
        ('vsub-vv', 0x02, 0, 2, [240, 255, 127, 255]),
        ('vrsub-vi', 0x03, 3, 5, [11, 4, 133, 134]),
        ('vmin-vv', 0x05, 0, 2, [250, 1, 128, 128]),
        ('vmaxu-vv', 0x06, 0, 2, [250, 2, 128, 128]),
        ('vand-vv', 0x09, 0, 2, [10, 0, 0, 0]),
        ('vor-vi', 0x0a, 3, 3, [251, 3, 131, 127]),
        ('vsll-vi', 0x25, 3, 1, [244, 2, 0, 254]),
        ('vsrl-vi', 0x28, 3, 1, [125, 0, 64, 63]),
        ('vsra-vi', 0x29, 3, 1, [253, 0, 192, 63]),
    ]
    for destination, (name, function, form, source1, expected) in enumerate(integer_cases, 3):
        reference.run([instruction(function, 1, 1, source1, form, destination)])
        check(name, list(vector_get().reg[destination][:4]), expected)

    state.gpr[1] = 0xff
    reference.run([instruction(0x0b, 1, 1, 1, 4, 12)])
    check('vxor-vx', list(vector_get().reg[12][:4]), [5, 254, 127, 128])
    reference.run([instruction(0x18, 1, 1, 1, 3, 20)])
    check('vmseq-vi', vector_get().reg[20][0] & 0x0f, 0x02)
    reference.run([instruction(0x1b, 1, 1, 2, 0, 21)])
    check('vmslt-vv', vector_get().reg[21][0] & 0x0f, 0x07)
    state.gpr[1] = 100
    reference.run([instruction(0x1e, 1, 1, 1, 4, 22)])
    check('vmsgtu-vx', vector_get().reg[22][0] & 0x0f, 0x0d)
    reference.run([instruction(0x17, 0, 1, 2, 0, 23)])
    check('vmerge-vvm', list(vector_get().reg[23][:4]), [250, 2, 128, 128])
    reference.run([instruction(0x17, 1, 0, 1, 0, 25)])
    check('vmv-v-v', list(vector_get().reg[25][:4]), [250, 1, 128, 127])
    reference.run([instruction(0, 0, 1, 2, 0, 15)])
    check('masked-vadd', list(vector_get().reg[15][:4]), [0xa5, 3, 0xa5, 255])

    reference.write(data_address + 256, bytes([100, 101, 102, 103]))
    state.gpr[1] = data_address + 256
    reference.run([memory_instruction(False, 0, 0, 1, 24)])
    check('masked-vle8', list(vector_get().reg[24][:4]), [0xa5, 101, 0xa5, 103])
    reference.write(data_address + 272, bytes([0x77] * 4))
    state.gpr[1] = data_address + 272
    reference.run([memory_instruction(True, 0, 0, 1, 24)])
    check('masked-vse8', list(reference.read(data_address + 272, 4)), [0x77, 101, 0x77, 103])

    saved_vector = vector_get()
    state.gpr[1] = data_address + 512
    reference.write(data_address + 512, bytes([0x77] * 16))
    pc = reference.run([instruction(0x10, 0, 0, 16, 2, 3)])
    check('vcpop-mask-source-v0-legal', [state.pc[0], state.gpr[3]], [pc + 4, 2])
    pc = reference.run([instruction(0x14, 0, 0, 1, 2, 25)])
    check('vmsbf-mask-source-v0-legal', state.pc[0], pc + 4)
    pc = reference.run([instruction(0, 1, 0, 8, 0, 24)])
    check('vadd-unmasked-data-v0-legal', state.pc[0], pc + 4)
    pc = reference.run([memory_instruction(True, 0, 1, 1, 0)])
    check('vse8-unmasked-data-v0-legal', state.pc[0], pc + 4)
    check('vse8-unmasked-data-v0-values', list(reference.read(data_address + 512, 4)),
          list(vector_get().reg[0][:4]))
    reference.write(data_address + 512, bytes([0x77] * 16))
    before_v0 = list(vector_get().reg[0])
    before_v24 = list(vector_get().reg[24])
    source_v8 = list(vector_get().reg[8])
    for name, source2, source1 in (
        ('vadd-mask-data-vs2-v0', 0, 8),
        ('vadd-mask-data-vs1-v0', 8, 0),
    ):
        pc = reference.run([instruction(0, 0, source2, source1, 0, 24)])
        check(name + '-legal', state.pc[0], pc + 4)
        expected = before_v24[:4]
        for index in range(4):
            if before_v0[0] & (1 << index):
                expected[index] = (before_v0[index] + source_v8[index]) & 255
        check(name + '-result', list(vector_get().reg[24][:4]), expected)
    pc = reference.run([instruction(0, 0, 8, 0, 2, 24)])
    check('vredsum-mask-seed-v0-legal', state.pc[0], pc + 4)
    check('vredsum-mask-seed-v0-result', vector_get().reg[24][0],
          (before_v0[0] + source_v8[1] + source_v8[3]) & 255)
    pc = reference.run([memory_instruction(True, 0, 0, 1, 0)])
    check('vse8-mask-data-v0-legal', state.pc[0], pc + 4)
    check('vse8-mask-data-v0-values', list(reference.read(data_address + 512, 4)),
          [0x77, before_v0[1], 0x77, before_v0[3]])
    pc = reference.run([indexed_instruction(False, 0, 0, 1, 0, 24)])
    check('vluxei8-mask-index-v0-legal', state.pc[0], pc + 4)
    check('vluxei8-mask-index-v0-source-undisturbed', list(vector_get().reg[0]), before_v0)
    pc = reference.run([instruction(0x18, 0, 0, 8, 0, 0)])
    check('vmseq-mask-data-v0-legal', state.pc[0], pc + 4)
    check('vmseq-mask-data-v0-result', vector_get().reg[0][0] & 0x0f,
          sum((before_v0[index] == source_v8[index]) << index for index in (1, 3)))
    check('restore-mask-before-fp-v0', vector_api.set_state(0, ctypes.byref(saved_vector)), 0)
    vset(0xd0, 4)
    pc = reference.run([instruction(0, 0, 8, 0, 1, 24)])
    check('vfadd-mask-data-vs1-v0-legal', state.pc[0], pc + 4)
    vset(0xc0, 4)
    check('restore-mask-data-v0', vector_api.set_state(0, ctypes.byref(saved_vector)), 0)

    reference.run([instruction(0x19, 0, 1, 1, 3, 20)])
    check('masked-vmsne-vi', vector_get().reg[20][0] & 0x0f, 0x08)
    reference.run([instruction(0x18, 0, 1, 1, 3, 0)])
    check('masked-vmseq-v0', vector_get().reg[0][0] & 0x0f, 0x02)

    before = list(vector_get().reg[0])
    pc = reference.run([instruction(0, 0, 1, 2, 0, 0)])
    check('masked-destination-v0-illegal', [state.mcause[0], state.mepc[0]], [2, pc])
    check('masked-destination-v0-unchanged', list(vector_get().reg[0]), before)
    pc = reference.run([memory_instruction(False, 0, 0, 1, 0)])
    check('masked-load-v0-illegal', [state.mcause[0], state.mepc[0]], [2, pc])
    pc = reference.run([instruction(0x02, 1, 1, 1, 3, 16)])
    check('vsub-vi-illegal', [state.mcause[0], state.mepc[0]], [2, pc])
    pc = reference.run([instruction(0x1a, 1, 1, 1, 3, 16)])
    check('vmsltu-vi-illegal', [state.mcause[0], state.mepc[0]], [2, pc])

    vset(0xc0, 11)
    values = vector_get()
    values.reg[0][0] = 0x5a
    values.reg[0][1] = 0xa5
    values.reg[24][0] = 0xa5
    values.reg[24][1] = 0xa5
    check('seed-mask-memory', vector_api.set_state(0, ctypes.byref(values)), 0)
    state.gpr[1] = data_address + 3072
    reference.run([mask_instruction(True, 1, 0)])
    check('vsm-v0-two-bytes', list(reference.read(state.gpr[1], 2)), [0x5a, 0xa5])
    reference.write(state.gpr[1], bytes([0x3c, 0xc3]))
    reference.run([mask_instruction(False, 1, 24)])
    check('vlm-two-bytes', list(vector_get().reg[24][:3]), [0x3c, 0xc3, 0xa5])
    reference.run([mask_instruction(False, 1, 0)])
    check('vlm-v0', list(vector_get().reg[0][:2]), [0x3c, 0xc3])

    csr_write(0x008, 1)
    values = vector_get()
    values.reg[24][0] = 0xa5
    values.reg[24][1] = 0xa5
    check('seed-mask-restart', vector_api.set_state(0, ctypes.byref(values)), 0)
    reference.run([mask_instruction(False, 1, 24)])
    check('vlm-vstart-byte', list(vector_get().reg[24][:2]), [0xa5, 0xc3])
    csr_write(0x008, 2)
    before = list(vector_get().reg[24])
    reference.run([mask_instruction(False, 1, 24)])
    check('vlm-vstart-ge-evl-noop', list(vector_get().reg[24]), before)
    reference.run([(0x008 << 20) | (2 << 12) | (3 << 7) | 0x73])
    check('vlm-vstart-cleared', state.gpr[3], 0)

    reference.write(edge_address + 1, bytes([0x7e]))
    state.gpr[1] = edge_address + 1
    values = vector_get()
    values.reg[24][0] = 0xa5
    values.reg[24][1] = 0xa5
    check('seed-mask-fault', vector_api.set_state(0, ctypes.byref(values)), 0)
    pc = reference.run([mask_instruction(False, 1, 24)])
    check('vlm-fault', [state.mcause[0], state.mepc[0]], [5, pc])
    check('vlm-fault-partial', list(vector_get().reg[24][:2]), [0x7e, 0xa5])
    reference.run([(0x008 << 20) | (2 << 12) | (3 << 7) | 0x73])
    check('vlm-fault-vstart-byte', state.gpr[3], 1)
    csr_write(0x008, 0)
    pc = reference.run([mask_instruction(True, 1, 0)])
    check('vsm-fault', [state.mcause[0], state.mepc[0]], [7, pc])
    check('vsm-fault-partial', list(reference.read(edge_address + 1, 1)), [0x3c])
    reference.run([(0x008 << 20) | (2 << 12) | (3 << 7) | 0x73])
    check('vsm-fault-vstart-byte', state.gpr[3], 1)
    csr_write(0x008, 0)

    state.gpr[1] = data_address + 3072
    invalid_masks = [
        ('vlm-masked-illegal', mask_instruction(False, 1, 24, vm=0)),
        ('vlm-nf-illegal', mask_instruction(False, 1, 24) | (1 << 29)),
        ('vlm-width-illegal', mask_instruction(False, 1, 24) | (5 << 12)),
    ]
    for name, invalid_instruction in invalid_masks:
        pc = reference.run([invalid_instruction])
        check(name, [state.mcause[0], state.mepc[0]], [2, pc])
    vset(0xff, 0)
    pc = reference.run([mask_instruction(False, 1, 24)])
    check('vlm-vill-illegal', [state.mcause[0], state.mepc[0]], [2, pc])
    check('hart-range', vector_api.get_state(1, ctypes.byref(VectorState())), -1)
