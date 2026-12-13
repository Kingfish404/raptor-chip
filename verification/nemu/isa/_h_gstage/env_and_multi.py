"""Hypervisor CMO/envcfg, guest vector and multi-hart state-copy checks."""

import ctypes

from isa._h_gstage import (
    CBO_CLEAN, CBO_ZERO, GUEST, GUEST_VIRTUAL, HCOUNTEREN, HEDELEG,
    HENVCFG, HSTATUS, HTIMEDELTA, LEAF, MCOUNTEREN, MENVCFG, MTVAL2,
    SCOUNTEREN, SECOND, SENVCFG, TIME_READ, VS_LEAF_HOST, VSEPC,
    VSSTATUS, VSTIMECMP, VSTVEC,
)
from isa.vector_data import VectorAPI, VectorState


def run_env_and_vector_checks(ctx):
    """Verify guest counter/CMO envcfg gating and optional guest vector state."""
    args = ctx.args
    library = ctx.library
    reference = ctx.reference
    state = ctx.state
    check = ctx.check
    write_csr = ctx.write_csr
    read_csr = ctx.read_csr
    execute = ctx.execute
    write_pte = ctx.write_pte
    leaf, guest, second = LEAF, GUEST, SECOND
    guest_virtual, vs_leaf_host = GUEST_VIRTUAL, VS_LEAF_HOST
    time_read = TIME_READ
    write_csr(HENVCFG, 0x20)
    check("henvcfg-cbie-reserved-normalized", read_csr(HENVCFG)[0] & 0xF0, 0x30)
    write_csr(HENVCFG, 0xF0)
    check("henvcfg-cmo-bits", read_csr(HENVCFG)[0] & 0xF0, 0xF0)
    state.medeleg[0] = 0
    state.mstatus[0] &= ~(1 << 19)
    write_csr(VSSTATUS, 0)
    write_pte(vs_leaf_host, (guest >> 12) << 10 | 0xDF)
    write_pte(leaf, (second >> 12) << 10 | 0xDF)
    reference.write(second, CBO_CLEAN.to_bytes(4, "little") +
                    (0x00000073).to_bytes(4, "little"))
    state.gpr[1] = guest_virtual

    def run_guest_cmo(name, supervisor=False):
        state.mstatus[0] &= ~(3 << 11)
        state.mstatus[0] |= (1 << 39) | ((1 << 11) if supervisor else 0)
        state.mepc[0] = guest_virtual
        execute(f"{name}-enter", 0x30200073)
        reference.lib.difftest_exec(1)

    reference.write(second, time_read.to_bytes(4, "little") +
                    (0x00000073).to_bytes(4, "little"))
    write_csr(MCOUNTEREN, 2)
    write_csr(HCOUNTEREN, 2)
    write_csr(SCOUNTEREN, 0)
    state.time[0] = 100
    run_guest_cmo("vu-time-scounteren-off")
    check("vu-time-scounteren-off", [state.pc[0], state.mcause[0],
                                      state.mtval[0]],
          [0x80FF0000, 22, time_read])
    write_csr(SCOUNTEREN, 2)
    run_guest_cmo("vu-time-enabled")
    check("vu-time-enabled", [state.pc[0], state.gpr[12]],
          [guest_virtual + 4, 100])
    reference.lib.difftest_exec(1)
    write_csr(HCOUNTEREN, 0)
    run_guest_cmo("vu-time-hcounteren-off")
    check("vu-time-hcounteren-off", [state.pc[0], state.mcause[0]],
          [0x80FF0000, 22])
    write_csr(HCOUNTEREN, 2)
    write_csr(MCOUNTEREN, 0)
    run_guest_cmo("vu-time-mcounteren-off")
    check("vu-time-mcounteren-off", [state.pc[0], state.mcause[0]],
          [0x80FF0000, 2])
    write_csr(MCOUNTEREN, 2)
    write_csr(SCOUNTEREN, 0)
    pc = execute("u-time-scounteren-off", time_read, 0)
    check("u-time-scounteren-off", [state.pc[0], state.mcause[0], state.mepc[0]],
          [0x80FF0000, 2, pc])
    write_csr(MCOUNTEREN, 0)
    write_csr(HCOUNTEREN, 0)
    write_csr(SCOUNTEREN, 0)
    state.time[0] = 0
    reference.write(second, CBO_CLEAN.to_bytes(4, "little") +
                    (0x00000073).to_bytes(4, "little"))

    write_csr(MENVCFG, 0x40)
    write_csr(SENVCFG, 0x40)
    write_csr(HENVCFG, 0)
    run_guest_cmo("vu-cmo-henvcfg-off")
    check("vu-cmo-henvcfg-off", [state.pc[0], state.mcause[0], state.mepc[0]],
          [0x80FF0000, 22, guest_virtual])
    write_csr(MENVCFG, 0)
    write_csr(HENVCFG, 0x40)
    run_guest_cmo("vu-cmo-menvcfg-off")
    check("vu-cmo-menvcfg-off", [state.pc[0], state.mcause[0], state.mepc[0]],
          [0x80FF0000, 2, guest_virtual])
    write_csr(MENVCFG, 0x40)
    write_csr(SENVCFG, 0)
    run_guest_cmo("vu-cmo-senvcfg-off")
    check("vu-cmo-senvcfg-off", [state.pc[0], state.mcause[0], state.mepc[0]],
          [0x80FF0000, 22, guest_virtual])
    write_csr(SENVCFG, 0x40)
    run_guest_cmo("vu-cmo-enabled")
    check("vu-cmo-enabled", state.pc[0], guest_virtual + 4)
    reference.lib.difftest_exec(1)
    check("vu-cmo-enabled-return", [state.pc[0], state.mcause[0]],
          [0x80FF0000, 8])

    write_pte(vs_leaf_host, (guest >> 12) << 10 | 0xCF)
    write_csr(SENVCFG, 0)
    write_csr(HENVCFG, 0)
    run_guest_cmo("vs-cmo-henvcfg-off", supervisor=True)
    check("vs-cmo-henvcfg-off", [state.pc[0], state.mcause[0], state.mepc[0]],
          [0x80FF0000, 22, guest_virtual])
    write_csr(HENVCFG, 0x40)
    run_guest_cmo("vs-cmo-senvcfg-ignored", supervisor=True)
    check("vs-cmo-senvcfg-ignored", state.pc[0], guest_virtual + 4)
    reference.lib.difftest_exec(1)
    check("vs-cmo-enabled-return", [state.pc[0], state.mcause[0]],
          [0x80FF0000, 10])

    write_csr(SENVCFG, 0x40)
    write_pte(vs_leaf_host, (guest >> 12) << 10 | 0x5B)
    run_guest_cmo("vu-cmo-read-only-no-dirty")
    check("vu-cmo-read-only-no-dirty", state.pc[0], guest_virtual + 4)
    reference.lib.difftest_exec(1)
    write_pte(leaf, (second >> 12) << 10 | 0x5B)
    run_guest_cmo("vu-cmo-g-read-only-no-dirty")
    check("vu-cmo-g-read-only-no-dirty", state.pc[0], guest_virtual + 4)
    reference.lib.difftest_exec(1)
    write_pte(leaf, (second >> 12) << 10 | 0xDF)
    write_pte(vs_leaf_host, (guest >> 12) << 10 | 0x59)
    run_guest_cmo("vu-cmo-vs-page-fault")
    check("vu-cmo-vs-page-fault", [state.pc[0], state.mcause[0],
                                    state.mtval[0]],
          [0x80FF0000, 15, guest_virtual])
    write_pte(vs_leaf_host, (guest >> 12) << 10 | 0x5B)
    write_pte(leaf, (second >> 12) << 10 | 0x59)
    run_guest_cmo("vu-cmo-g-page-fault")
    check("vu-cmo-g-page-fault", [state.pc[0], state.mcause[0],
                                   state.mtval[0], read_csr(MTVAL2)[0]],
          [0x80FF0000, 23, guest_virtual, guest >> 2])
    write_pte(leaf, (second >> 12) << 10 | 0xDF)

    zero_operand = guest_virtual + 0x90
    zero_physical = second + 0x80
    reference.write(second, CBO_ZERO.to_bytes(4, "little") +
                    (0x00000073).to_bytes(4, "little"))
    reference.write(zero_physical, bytes([0xA5]) * 64)
    state.gpr[1] = zero_operand
    write_pte(vs_leaf_host, (guest >> 12) << 10 | 0xDF)
    write_csr(MENVCFG, 0x80)
    write_csr(SENVCFG, 0x80)
    write_csr(HENVCFG, 0)
    run_guest_cmo("vu-zero-henvcfg-off")
    check("vu-zero-henvcfg-off", [state.pc[0], state.mcause[0],
                                   reference.read(zero_physical, 64).hex()],
          [0x80FF0000, 22, (bytes([0xA5]) * 64).hex()])
    write_csr(HENVCFG, 0x80)
    run_guest_cmo("vu-zero-enabled")
    check("vu-zero-enabled", [state.pc[0], reference.read(zero_physical, 64).hex()],
          [guest_virtual + 4, bytes(64).hex()])
    reference.lib.difftest_exec(1)

    reference.write(zero_physical, bytes([0xA5]) * 64)
    write_pte(vs_leaf_host, (guest >> 12) << 10 | 0x5B)
    run_guest_cmo("vu-zero-vs-read-only")
    check("vu-zero-vs-read-only", [state.pc[0], state.mcause[0], state.mtval[0],
                                    reference.read(zero_physical, 64).hex()],
          [0x80FF0000, 15, zero_operand, (bytes([0xA5]) * 64).hex()])
    write_pte(vs_leaf_host, (guest >> 12) << 10 | 0x5F)
    run_guest_cmo("vu-zero-vs-no-dirty")
    check("vu-zero-vs-no-dirty", [state.pc[0], state.mcause[0], state.mtval[0],
                                   reference.read(zero_physical, 64).hex()],
          [0x80FF0000, 15, zero_operand, (bytes([0xA5]) * 64).hex()])
    write_pte(vs_leaf_host, (guest >> 12) << 10 | 0xDF)
    write_pte(leaf, (second >> 12) << 10 | 0x5B)
    run_guest_cmo("vu-zero-g-read-only")
    check("vu-zero-g-read-only", [state.pc[0], state.mcause[0], state.mtval[0],
                                   read_csr(MTVAL2)[0],
                                   reference.read(zero_physical, 64).hex()],
          [0x80FF0000, 23, zero_operand, (guest + 0x90) >> 2,
           (bytes([0xA5]) * 64).hex()])
    write_pte(leaf, (second >> 12) << 10 | 0xDF)

    if args.vector:
        vsetvli = (0xD0 << 20) | (1 << 15) | (7 << 12) | (3 << 7) | 0x57
        state.gpr[1] = 4
        reference.write(second, vsetvli.to_bytes(4, "little") +
                        (0x00000073).to_bytes(4, "little"))
        write_csr(0x300, (state.mstatus[0] & ~0x600) | 0x200)
        write_csr(VSSTATUS, 0)
        run_guest_cmo("vu-vector-vs-off")
        check("vu-vector-vs-off", [state.pc[0], state.mcause[0], state.mepc[0]],
              [0x80FF0000, 2, guest_virtual])
        write_csr(VSSTATUS, 0x200)
        write_csr(0x300, state.mstatus[0] & ~0x600)
        run_guest_cmo("vu-vector-host-vs-off")
        check("vu-vector-host-vs-off", [state.pc[0], state.mcause[0], state.mepc[0]],
              [0x80FF0000, 2, guest_virtual])
        write_csr(0x300, state.mstatus[0] | 0x200)
        run_guest_cmo("vu-vector-config-enabled")
        check("vu-vector-config-enabled", [state.pc[0], state.gpr[3],
                                            state.mstatus[0] & 0x600],
              [guest_virtual + 4, 4, 0x600])
        reference.lib.difftest_exec(1)
        check("vu-vector-vs-dirty", read_csr(VSSTATUS)[0] & ((1 << 63) | 0x600),
              (1 << 63) | 0x600)

        vector_csr_read = (0xC21 << 20) | (2 << 12) | (3 << 7) | 0x73
        reference.write(second, vector_csr_read.to_bytes(4, "little") +
                        (0x00000073).to_bytes(4, "little"))
        write_csr(VSSTATUS, 0)
        run_guest_cmo("vu-vector-csr-vs-off")
        check("vu-vector-csr-vs-off", [state.pc[0], state.mcause[0],
                                        state.mepc[0]],
              [0x80FF0000, 2, guest_virtual])
        write_csr(VSSTATUS, 0x200)
        run_guest_cmo("vu-vector-csr-enabled")
        check("vu-vector-csr-enabled", [state.pc[0], state.gpr[3]],
              [guest_virtual + 4, 0xD0])
        reference.lib.difftest_exec(1)

        vmv_v_x = (0x17 << 26) | (1 << 25) | (1 << 15) | (4 << 12) | (1 << 7) | 0x57
        vmv_x_s = (0x10 << 26) | (1 << 25) | (1 << 20) | (2 << 12) | (3 << 7) | 0x57
        reference.write(second, vmv_v_x.to_bytes(4, "little") +
                        vmv_x_s.to_bytes(4, "little") +
                        (0x00000073).to_bytes(4, "little"))
        state.gpr[1] = 7
        write_csr(VSSTATUS, 0)
        run_guest_cmo("vu-vector-exec-vs-off")
        check("vu-vector-exec-vs-off", [state.pc[0], state.mcause[0]],
              [0x80FF0000, 2])
        write_csr(VSSTATUS, 0x200)
        run_guest_cmo("vu-vector-exec-enabled")
        check("vu-vector-exec-enabled", state.pc[0], guest_virtual + 4)
        reference.lib.difftest_exec(1)
        check("vu-vector-exec-readback", [state.pc[0], state.gpr[3]],
              [guest_virtual + 8, 7])
        reference.lib.difftest_exec(1)
        check("vu-vector-exec-vs-dirty", read_csr(VSSTATUS)[0] & 0x600, 0x600)

        vmv_s_x = (0x10 << 26) | (1 << 25) | (1 << 15) | (6 << 12) | (2 << 7) | 0x57
        vmv_x_s_v2 = (vmv_x_s & ~(31 << 20)) | (2 << 20)
        reference.write(second, vmv_s_x.to_bytes(4, "little") +
                        vmv_x_s_v2.to_bytes(4, "little") +
                        (0x00000073).to_bytes(4, "little"))
        state.gpr[1] = 0x80000001
        write_csr(VSSTATUS, 0)
        run_guest_cmo("vu-vector-insert-vs-off")
        check("vu-vector-insert-vs-off", [state.pc[0], state.mcause[0]],
              [0x80FF0000, 2])
        write_csr(VSSTATUS, 0x200)
        run_guest_cmo("vu-vector-insert-enabled")
        check("vu-vector-insert-enabled", state.pc[0], guest_virtual + 4)
        reference.lib.difftest_exec(1)
        check("vu-vector-insert-readback", [state.pc[0], state.gpr[3]],
              [guest_virtual + 8, 0xFFFFFFFF80000001])
        reference.lib.difftest_exec(1)

        vle32 = (1 << 25) | (1 << 15) | (6 << 12) | (2 << 7) | 0x07
        reference.write(second, vle32.to_bytes(4, "little") +
                        vmv_x_s_v2.to_bytes(4, "little") +
                        (0x00000073).to_bytes(4, "little"))
        reference.write(second + 0x80, (0x12345678).to_bytes(4, "little") * 4)
        state.gpr[1] = guest_virtual + 0x80
        write_csr(VSSTATUS, 0)
        run_guest_cmo("vu-vector-load-vs-off")
        check("vu-vector-load-vs-off", [state.pc[0], state.mcause[0]],
              [0x80FF0000, 2])
        write_csr(VSSTATUS, 0x200)
        run_guest_cmo("vu-vector-load-enabled")
        check("vu-vector-load-enabled", state.pc[0], guest_virtual + 4)
        reference.lib.difftest_exec(1)
        check("vu-vector-load-readback", [state.pc[0], state.gpr[3]],
              [guest_virtual + 8, 0x12345678])
        reference.lib.difftest_exec(1)

        vfadd = (1 << 25) | (4 << 20) | (3 << 15) | (1 << 12) | (2 << 7) | 0x57
        reference.write(second, vfadd.to_bytes(4, "little") +
                        (0x00000073).to_bytes(4, "little"))
        write_csr(VSSTATUS, 0x200)
        run_guest_cmo("vu-vector-fp-guest-fs-off")
        check("vu-vector-fp-guest-fs-off", [state.pc[0], state.mcause[0]],
              [0x80FF0000, 2])
        write_csr(VSSTATUS, 0x2200)
        run_guest_cmo("vu-vector-fp-enabled")
        check("vu-vector-fp-enabled", [state.pc[0], state.mstatus[0] & 0x6600],
              [guest_virtual + 4, 0x6600])
        reference.lib.difftest_exec(1)
        check("vu-vector-fp-vs-dirty", read_csr(VSSTATUS)[0] & 0x6600,
              0x6600)

        fadd_s = (1 << 7) | 0x53
        reference.write(second, fadd_s.to_bytes(4, "little") +
                        (0x00000073).to_bytes(4, "little"))
        write_csr(VSSTATUS, 0x600)
        run_guest_cmo("vu-scalar-fp-guest-fs-off")
        check("vu-scalar-fp-guest-fs-off", [state.pc[0], state.mcause[0]],
              [0x80FF0000, 2])
        write_csr(VSSTATUS, 0x2600)
        write_csr(0x300, state.mstatus[0] & ~0x6000)
        run_guest_cmo("vu-scalar-fp-host-fs-off")
        check("vu-scalar-fp-host-fs-off", [state.pc[0], state.mcause[0]],
              [0x80FF0000, 2])
        write_csr(0x300, state.mstatus[0] | 0x2000)
        run_guest_cmo("vu-scalar-fp-enabled")
        check("vu-scalar-fp-enabled", [state.pc[0], state.mstatus[0] & 0x6000],
              [guest_virtual + 4, 0x6000])
        reference.lib.difftest_exec(1)
        check("vu-scalar-fp-vs-dirty", read_csr(VSSTATUS)[0] & 0x6000,
              0x6000)

        vset_e8 = (0xC0 << 20) | (1 << 15) | (7 << 12) | (3 << 7) | 0x57
        vle8ff = (1 << 25) | (16 << 20) | (6 << 15) | (2 << 7) | 0x07
        read_vl = (0xC20 << 20) | (2 << 12) | (7 << 7) | 0x73
        read_vstart = (0x008 << 20) | (2 << 12) | (8 << 7) | 0x73
        reference.write(second, vset_e8.to_bytes(4, "little") +
                        vle8ff.to_bytes(4, "little") +
                        read_vl.to_bytes(4, "little") +
                        read_vstart.to_bytes(4, "little") +
                        (0x00000073).to_bytes(4, "little"))
        reference.write(second + 0xFFE, b"\x11\x22")
        saved_vs_leaf = reference.read(vs_leaf_host + 8, 8)
        saved_g_leaf = reference.read(leaf + 8, 8)
        write_pte(vs_leaf_host + 8, ((guest + 0x1000) >> 12) << 10 | 0xD7)
        write_pte(leaf + 8, 0)
        state.gpr[1] = 4
        state.gpr[6] = guest_virtual + 0xFFE
        state.gpr[7] = 0
        state.gpr[8] = 1
        write_csr(VSSTATUS, 0x2600)
        run_guest_cmo("vu-vector-fof-later-g-fault")
        check("vu-vector-fof-vset", state.pc[0], guest_virtual + 4)
        reference.lib.difftest_exec(1)
        check("vu-vector-fof-later-g-fault-trim", state.pc[0], guest_virtual + 8)
        reference.lib.difftest_exec(2)
        check("vu-vector-fof-later-g-fault-guest-vl", state.gpr[7], 2)
        check("vu-vector-fof-later-g-fault-vstart", state.gpr[8], 0)
        vector_query = library.nemu_difftest_vector_query
        vector_query.argtypes = [ctypes.c_uint32, ctypes.c_uint32]
        vector_query.restype = ctypes.POINTER(VectorAPI)
        vector_api = vector_query(1, ctypes.sizeof(VectorAPI)).contents
        vector_state = VectorState()
        check("vu-vector-fof-get-state", vector_api.get_state(
            0, ctypes.byref(vector_state)), 0)
        check("vu-vector-fof-later-g-fault-data", list(vector_state.reg[2][:2]),
              [0x11, 0x22])

        reference.lib.difftest_exec(1)
        check("vu-vector-fof-return-to-m", state.pc[0], 0x80FF0000)
        state.gpr[1] = 4
        state.gpr[6] = guest_virtual + 0x1000
        run_guest_cmo("vu-vector-fof-first-g-fault")
        reference.lib.difftest_exec(1)
        check("vu-vector-fof-first-g-fault-trap",
              [state.pc[0], state.mcause[0], state.mtval[0], read_csr(MTVAL2)[0]],
              [0x80FF0000, 21, guest_virtual + 0x1000,
               (guest + 0x1000) >> 2])
        check("vu-vector-fof-first-g-fault-vl", read_csr(0xC20)[0], 4)
        reference.write(vs_leaf_host + 8, saved_vs_leaf)
        reference.write(leaf + 8, saved_g_leaf)


def run_multihart_checks(ctx):
    """Verify the two-hart hypervisor and optional vector state-copy ABI."""
    args = ctx.args
    library = ctx.library
    reference = ctx.reference
    check = ctx.check
    class MultiState(ctypes.Structure):
        _fields_ = [("pc", ctypes.c_uint64),
                    ("gpr", ctypes.c_uint64 * 32),
                    ("fpr", ctypes.c_uint64 * 32),
                    ("csr", ctypes.c_uint64 * 4096),
                    ("reservation", ctypes.c_uint64),
                    ("mtimecmp", ctypes.c_uint64),
                    ("privilege", ctypes.c_uint32),
                    ("reservation_bytes", ctypes.c_uint32),
                    ("stip", ctypes.c_uint32),
                    ("seip", ctypes.c_uint32)]

    class MultiMemory(ctypes.Structure):
        _fields_ = [("address", ctypes.c_uint64),
                    ("data", ctypes.c_uint64),
                    ("size", ctypes.c_uint32),
                    ("write", ctypes.c_uint32)]

    class MultiFrame(ctypes.Structure):
        _fields_ = [("state", MultiState),
                    ("memory", MultiMemory * 64),
                    ("count", ctypes.c_uint32),
                    ("error", ctypes.c_uint32),
                    ("trapped", ctypes.c_uint32),
                    ("ended", ctypes.c_uint32)]

    class MultiAPI(ctypes.Structure):
        _fields_ = [("version", ctypes.c_uint32),
                    ("size", ctypes.c_uint32),
                    ("xlen", ctypes.c_uint32),
                    ("max_harts", ctypes.c_uint32),
                    ("capabilities", ctypes.c_uint64),
                    ("ram_base", ctypes.c_uint64),
                    ("ram_size", ctypes.c_uint64),
                    ("isa_features", ctypes.c_uint64),
                    ("init", ctypes.CFUNCTYPE(ctypes.c_int, ctypes.c_uint32)),
                    ("set_state", ctypes.CFUNCTYPE(ctypes.c_int, ctypes.c_uint32,
                                                    ctypes.POINTER(MultiState))),
                    ("get_state", ctypes.CFUNCTYPE(ctypes.c_int, ctypes.c_uint32,
                                                    ctypes.POINTER(MultiState))),
                    ("memory_copy", ctypes.CFUNCTYPE(ctypes.c_int, ctypes.c_uint64,
                                                      ctypes.c_void_p, ctypes.c_size_t,
                                                      ctypes.c_uint32)),
                    ("step", ctypes.CFUNCTYPE(ctypes.c_int, ctypes.c_uint32,
                                               ctypes.c_uint64,
                                               ctypes.POINTER(MultiFrame)))]

    multi_query = library.nemu_difftest_query
    multi_query.argtypes = [ctypes.c_uint32, ctypes.c_uint32]
    multi_query.restype = ctypes.POINTER(MultiAPI)
    multi_api = multi_query(1, ctypes.sizeof(MultiAPI)).contents
    check("multi-init", multi_api.init(2), 0)
    if args.vector:
        vector_query = library.nemu_difftest_vector_query
        vector_query.argtypes = [ctypes.c_uint32, ctypes.c_uint32]
        vector_query.restype = ctypes.POINTER(VectorAPI)
        vector_api = vector_query(1, ctypes.sizeof(VectorAPI)).contents
        check("multi-vector-api", [vector_api.xlen, vector_api.max_harts], [64, 4])
        vector_program = (
            (0xD0 << 20) | (1 << 15) | (7 << 12) | (3 << 7) | 0x57,
            (0x17 << 26) | (1 << 25) | (1 << 15) | (4 << 12) | (1 << 7) | 0x57,
            (0x10 << 26) | (1 << 25) | (1 << 20) | (2 << 12) | (3 << 7) | 0x57,
            (0x10 << 26) | (1 << 25) | (1 << 15) | (6 << 12) | (2 << 7) | 0x57,
            (0x10 << 26) | (1 << 25) | (2 << 20) | (2 << 12) | (3 << 7) | 0x57,
        )
        vector_code = ctypes.create_string_buffer(
            b"".join(opcode.to_bytes(4, "little") for opcode in vector_program))
        check("multi-vector-program", multi_api.memory_copy(
            0x80001000, vector_code, 20, 1), 0)
    program = ctypes.create_string_buffer(
        (0x00500193).to_bytes(4, "little") +
        (0x00600213).to_bytes(4, "little") +
        (0).to_bytes(4, "little"))
    check("multi-program", multi_api.memory_copy(0x80000000, program, 12, 1), 0)
    for hart, privilege in ((0, 4), (1, 5)):
        guest_state = MultiState()
        check(f"multi-get-{hart}", multi_api.get_state(hart, guest_state), 0)
        guest_state.pc = 0x80000000 + 4 * hart
        guest_state.privilege = privilege
        guest_state.csr[0x3A0] = 15
        guest_state.csr[0x3B0] = reference.mask
        guest_state.csr[HTIMEDELTA] = 5 + hart
        guest_state.csr[HCOUNTEREN] = 2
        guest_state.csr[VSTIMECMP] = 100 + hart
        guest_state.csr[HSTATUS] |= 1 << (20 + hart)
        if args.vector:
            guest_state.csr[0x300] |= 0x200
            guest_state.csr[VSSTATUS] |= 0x200
            guest_state.gpr[1] = 4 + hart
            seeded_vector = VectorState()
            seeded_vector.reg[1][0] = 0x80 + hart
            check(f"multi-vector-seed-{hart}", vector_api.set_state(
                hart, ctypes.byref(seeded_vector)), 0)
        if hart == 0:
            guest_state.csr[0x302] = 1 << 2
            guest_state.csr[HEDELEG] = 1 << 2
            guest_state.csr[VSTVEC] = 0x80001000
        check(f"multi-set-{hart}", multi_api.set_state(hart, guest_state), 0)
    frame = MultiFrame()
    check("multi-step-vu", multi_api.step(0, 0, frame), 0)
    check("multi-state-vu", [frame.state.privilege, frame.state.gpr[3],
                              frame.state.pc, frame.trapped,
                              frame.state.csr[HTIMEDELTA],
                              frame.state.csr[VSTIMECMP],
                              frame.state.csr[HSTATUS] & (7 << 20)],
          [4, 5, 0x80000004, 0, 5, 100, 1 << 20])
    check("multi-step-vs", multi_api.step(1, 1, frame), 0)
    check("multi-state-vs", [frame.state.privilege, frame.state.gpr[4],
                              frame.state.pc, frame.trapped,
                              frame.state.csr[HTIMEDELTA],
                              frame.state.csr[VSTIMECMP],
                              frame.state.csr[HSTATUS] & (7 << 20)],
          [5, 6, 0x80000008, 0, 6, 101, 1 << 21])
    check("multi-step-vu-next", multi_api.step(0, 2, frame), 0)
    check("multi-vu-delegation-state", [frame.state.privilege,
                                        frame.state.csr[0x302] & 4,
                                        frame.state.csr[HEDELEG] & 4,
                                        frame.state.pc],
          [4, 4, 4, 0x80000008])
    check("multi-step-vu-illegal", multi_api.step(0, 3, frame), 0)
    check("multi-vu-to-vs-trap", [frame.state.privilege, frame.state.pc,
                                  frame.state.csr[0x242],
                                  frame.state.csr[VSEPC], frame.trapped],
          [5, 0x80001000, 2, 0x80000008, 1])
    if args.vector:
        for sequence in range(4, 9):
            check(f"multi-vector-step-{sequence}", multi_api.step(0, sequence, frame), 0)
        check("multi-vector-vs-result", [frame.state.privilege, frame.state.pc,
                                          frame.state.gpr[3], frame.trapped,
                                          frame.state.csr[0x300] & 0x600,
                                          frame.state.csr[VSSTATUS] & 0x600],
              [5, 0x80001014, 4, 0, 0x600, 0x600])
        for hart in range(2):
            observed_vector = VectorState()
            check(f"multi-vector-get-{hart}", vector_api.get_state(
                hart, ctypes.byref(observed_vector)), 0)
            expected = (4).to_bytes(4, "little") * 4 if hart == 0 else (
                bytes([0x81]) + bytes(15))
            check(f"multi-vector-isolation-{hart}", bytes(observed_vector.reg[1]).hex(),
                  expected.hex())
            inserted = (4).to_bytes(4, "little") + bytes(12) if hart == 0 else bytes(16)
            check(f"multi-vector-insert-isolation-{hart}",
                  bytes(observed_vector.reg[2]).hex(), inserted.hex())
