"""Shared ABI types, instruction encoders and context for vector_data checks."""

import ctypes


class VectorState(ctypes.Structure):
    _fields_ = [('reg', (ctypes.c_uint8 * 16) * 32)]


class VectorAPI(ctypes.Structure):
    _fields_ = [('version', ctypes.c_uint32), ('size', ctypes.c_uint32),
                ('xlen', ctypes.c_uint32), ('max_harts', ctypes.c_uint32),
                ('set_state', ctypes.CFUNCTYPE(ctypes.c_int, ctypes.c_uint32,
                                               ctypes.POINTER(VectorState))),
                ('get_state', ctypes.CFUNCTYPE(ctypes.c_int, ctypes.c_uint32,
                                               ctypes.POINTER(VectorState)))]


def instruction(function, vm, source2, source1, form, destination):
    return (function << 26) | (vm << 25) | (source2 << 20) | (source1 << 15) | (
        form << 12) | (destination << 7) | 0x57


def memory_instruction(store, width, vm, base, vector_reg):
    return (vm << 25) | (base << 15) | (width << 12) | (vector_reg << 7) | (
        0x27 if store else 0x07)


def strided_instruction(store, width, vm, base, stride_reg, vector_reg):
    return memory_instruction(store, width, vm, base, vector_reg) | (
        2 << 26) | (stride_reg << 20)


def indexed_instruction(store, width, vm, base, index_reg, vector_reg, ordered=False):
    return memory_instruction(store, width, vm, base, vector_reg) | (
        (3 if ordered else 1) << 26) | (index_reg << 20)


def whole_instruction(store, width, registers, base, vector_reg, vm=1):
    return ((registers - 1) << 29) | (vm << 25) | (8 << 20) | (
        base << 15) | (width << 12) | (vector_reg << 7) | (
        0x27 if store else 0x07)


def mask_instruction(store, base, vector_reg, vm=1):
    return memory_instruction(store, 0, vm, base, vector_reg) | (11 << 20)


def fof_instruction(width, vm, base, vector_reg):
    return memory_instruction(False, width, vm, base, vector_reg) | (16 << 20)


def segment_instruction(store, width, fields, vm, base, vector_reg, mop=0, selector=0):
    return (memory_instruction(store, width, vm, base, vector_reg) |
            ((fields - 1) << 29) | (mop << 26) | (selector << 20))


def group_move_instruction(registers, source, destination, vm=1):
    return instruction(0x27, vm, source, registers - 1, 3, destination)


class VectorDataContext:
    """Shared state and helper operations for vector_data check modules."""

    def __init__(self, reference, vector_api, args, rows):
        self.reference = reference
        self.state = reference.state
        self.vector_api = vector_api
        self.args = args
        self.rows = rows

    def check(self, name, actual, expected):
        self.rows.append(dict(name=name, actual=actual, expected=expected,
                              passed=actual == expected))

    def vector_get(self):
        vector = VectorState()
        self.check('get-state', self.vector_api.get_state(0, ctypes.byref(vector)), 0)
        return vector

    def csr_write(self, csr, value):
        self.state.gpr[4] = value & self.reference.mask
        return self.reference.run([(csr << 20) | (4 << 15) | (1 << 12) | 0x73])

    def vset(self, vtype, avl):
        self.state.gpr[1] = avl
        self.reference.run([(vtype << 20) | (1 << 15) | (7 << 12) | (3 << 7) | 0x57])
