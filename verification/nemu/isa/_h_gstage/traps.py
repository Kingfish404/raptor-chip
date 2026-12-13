"""Hypervisor CSR interrupt aliasing and VS/VU trap delegation checks."""

from isa._h_gstage import (
    GUEST, GUEST_VIRTUAL, HCOUNTEREN, HEDELEG, HENVCFG, HGEIE, HGEIP,
    HGATP, HIDELEG, HIE, HIP, HSTATUS, HTIMEDELTA, HVIP, LEAF, MCAUSE,
    MENVCFG, MCOUNTEREN, MIDELEG, MIE, MIP, MTVAL2, ROOT, SECOND,
    SSTATUS, TIME, VS_LEAF_HOST, VS_ROOT_GUEST, VSATP, VSCAUSE, VSEPC,
    VSIE, VSIP, VSSTATUS, VSTIMECMP, VSTVEC,
)


def run_csr_interrupt_checks(ctx):
    """Verify hypervisor interrupt aliases, WARL CSRs and vstip delivery."""
    reference = ctx.reference
    state = ctx.state
    check = ctx.check
    write_csr = ctx.write_csr
    read_csr = ctx.read_csr
    execute = ctx.execute
    write_csr(MIDELEG, 0)
    check("mideleg-virtual-forced", read_csr(MIDELEG)[0] & 0x444, 0x444)
    write_csr(HIDELEG, reference.mask)
    check("hideleg-warl", read_csr(HIDELEG)[0], 0x444)
    write_csr(HVIP, reference.mask)
    check("hvip-warl", read_csr(HVIP)[0], 0x444)
    check("hip-pending-alias", read_csr(HIP)[0], 0x444)
    check("mip-pending-alias", read_csr(MIP)[0] & 0x444, 0x444)
    check("vsip-pending-alias", read_csr(VSIP)[0], 0x222)
    write_csr(MIE, 0x444)
    check("hie-enable-alias", read_csr(HIE)[0], 0x444)
    check("vsie-enable-alias", read_csr(VSIE)[0], 0x222)
    write_csr(VSIE, 0)
    check("vsie-clear-alias", read_csr(HIE)[0], 0)
    write_csr(VSIE, 0x222)
    check("vsie-write-alias", read_csr(HIE)[0], 0x444)
    write_csr(HIP, 0)
    check("hip-software-only-write", read_csr(HVIP)[0], 0x440)
    write_csr(VSIP, 0x2)
    check("vsip-software-write", read_csr(HVIP)[0], 0x444)
    write_csr(HIDELEG, 0)
    check("vsip-hidden-without-delegation", read_csr(VSIP)[0], 0)
    check("vsie-hidden-without-delegation", read_csr(VSIE)[0], 0)
    write_csr(VSIE, 0)
    check("vsie-write-ignored-without-delegation", read_csr(HIE)[0], 0x444)
    write_csr(HVIP, 0)
    write_csr(MIE, 0)
    write_csr(HCOUNTEREN, reference.mask)
    check("hcounteren-warl", read_csr(HCOUNTEREN)[0], 0x7)
    write_csr(HGEIE, reference.mask, 1)
    check("hgeie-geilen-zero", read_csr(HGEIE, 1)[0], 0)
    check("hgeip-geilen-zero", read_csr(HGEIP, 1)[0], 0)
    pc = write_csr(HGEIP, 1, 1)
    check("hgeip-read-only", [state.mcause[0], state.mepc[0]], [2, pc])
    write_csr(MCAUSE, 0)
    write_csr(HTIMEDELTA, 5)
    check("htimedelta-write", read_csr(HTIMEDELTA)[0], 5)
    write_csr(VSTIMECMP, 105)
    check("vstimecmp-write", read_csr(VSTIMECMP)[0], 105)
    state.time[0] = 100
    write_csr(MENVCFG, 1 << 63)
    write_csr(HENVCFG, 1 << 63)
    check("vstip-comparator-assert", read_csr(HIP)[0] & 0x40, 0x40)
    write_csr(VSTIMECMP, 106)
    check("vstip-comparator-clear", read_csr(HIP)[0] & 0x40, 0)
    write_csr(HVIP, 0x40)
    check("vstip-hvip-or", read_csr(HIP)[0] & 0x40, 0x40)
    write_csr(HVIP, 0)
    write_csr(VSTIMECMP, 100)
    guest_pc = 0x80001000
    guest_handler = 0x80002000
    reference.write(guest_pc, (0x00000013).to_bytes(4, "little"))
    reference.write(guest_handler, (0x00000013).to_bytes(4, "little"))
    write_csr(HIDELEG, 0x40)
    write_csr(MIE, 0x40)
    write_csr(VSSTATUS, 0x2)
    write_csr(VSTVEC, guest_handler)
    state.mstatus[0] = ((state.mstatus[0] & ~((3 << 11) | (1 << 3))) |
                        (1 << 39) | (1 << 11))
    state.mepc[0] = guest_pc
    execute("mret-enter-vs-timer", 0x30200073)
    check("vstip-enter-vs", [state.pc[0], state.priv[0][0]], [guest_pc, 1])
    reference.lib.difftest_raise_intr.argtypes = [reference.word]
    reference.lib.difftest_raise_intr((1 << 63) | 6)
    reference.lib.difftest_exec(1)
    timer_pc = state.pc[0]
    reference.lib.difftest_raise_intr(11)
    timer_cause = read_csr(VSCAUSE)[0]
    timer_epc = read_csr(VSEPC)[0]
    check("vstip-delegated-vs", [timer_pc, timer_cause, timer_epc],
          [guest_handler + 4, (1 << 63) | 5, guest_pc])
    write_csr(MCAUSE, 0)
    write_csr(HIDELEG, 0)
    state.mstatus[0] = ((state.mstatus[0] & ~(3 << 11)) |
                        (1 << 39) | (1 << 11))
    state.mepc[0] = guest_pc
    execute("mret-enter-vs-timer-hs", 0x30200073)
    reference.lib.difftest_raise_intr((1 << 63) | 6)
    check("vstip-not-delegated-hs",
          [state.pc[0], state.scause[0], state.sepc[0]],
          [state.stvec[0], (1 << 63) | 6, guest_pc])
    reference.lib.difftest_raise_intr(11)
    write_csr(MCAUSE, 0)
    write_csr(MIE, 0)
    write_csr(HIDELEG, 0)
    write_csr(HENVCFG, 0)
    check("vstip-henvcfg-gated", read_csr(HIP)[0] & 0x40, 0)
    write_csr(MENVCFG, 0)
    write_csr(HENVCFG, 1 << 63)
    check("henvcfg-stce-machine-gated", read_csr(HENVCFG)[0] >> 63, 0)
    write_csr(VSTIMECMP, reference.mask)
    write_csr(HTIMEDELTA, 0)
    write_csr(HCOUNTEREN, 0)
    state.time[0] = 0


def run_trap_checks(ctx):
    """Verify VU/VS execution, trap delegation, virtual instructions and SRET."""
    reference = ctx.reference
    state = ctx.state
    check = ctx.check
    write_csr = ctx.write_csr
    read_csr = ctx.read_csr
    execute = ctx.execute
    write_pte = ctx.write_pte
    root, leaf = ROOT, LEAF
    guest, second, guest_virtual = GUEST, SECOND, GUEST_VIRTUAL
    vs_root_guest, vs_leaf_host = VS_ROOT_GUEST, VS_LEAF_HOST
    write_pte(vs_leaf_host, (guest >> 12) << 10 | 0xDF)
    write_pte(leaf, (second >> 12) << 10 | 0xDF)
    reference.write(second, (0x0080A183).to_bytes(4, "little") +
                    (0x00000073).to_bytes(4, "little") +
                    (0x24681357).to_bytes(4, "little"))
    write_csr(HGATP, (8 << 60) | (root >> 12))
    write_csr(VSATP, (8 << 60) | (vs_root_guest >> 12))
    state.medeleg[0] = 0
    state.mstatus[0] &= ~((3 << 11) | (1 << 20))
    state.mstatus[0] |= 1 << 39
    state.mepc[0] = guest_virtual
    state.gpr[1] = guest_virtual
    execute("mret-enter-vu", 0x30200073)
    check("mret-enter-vu", [state.pc[0], state.priv[0][0]],
          [guest_virtual, 0])
    reference.lib.difftest_exec(1)
    check("vu-two-stage-fetch-load", [state.pc[0], state.gpr[3]],
          [guest_virtual + 4, 0x24681357])
    reference.lib.difftest_exec(1)
    check("vu-ecall-to-m", [state.pc[0], state.mcause[0], state.mepc[0],
                            state.mstatus[0] & (1 << 39)],
          [0x80FF0000, 8, guest_virtual + 4, 1 << 39])

    state.mepc[0] = guest_virtual + 0x1000
    execute("mret-enter-vu-unmapped", 0x30200073)
    reference.lib.difftest_exec(1)
    check("vu-vs-fetch-page-fault", [state.pc[0], state.mcause[0],
                                      state.mtval[0],
                                      state.mstatus[0] & (3 << 38)],
          [0x80FF0000, 12, guest_virtual + 0x1000, 3 << 38])

    write_pte(leaf, 0)
    state.mepc[0] = guest_virtual
    execute("mret-enter-vu-gfault", 0x30200073)
    reference.lib.difftest_exec(1)
    check("vu-g-fetch-page-fault", [state.pc[0], state.mcause[0],
                                     state.mtval[0], read_csr(MTVAL2)[0]],
          [0x80FF0000, 20, guest_virtual, guest >> 2])

    write_pte(leaf, (second >> 12) << 10 | 0xDF)
    write_pte(vs_leaf_host, (guest >> 12) << 10 | 0xCF)
    vs_program = [
        (SSTATUS << 20) | (4 << 15) | (1 << 12) | (3 << 7) | 0x73,
        (SSTATUS << 20) | (2 << 12) | (5 << 7) | 0x73,
        0x10200073,
    ]
    reference.write(second, b"".join(opcode.to_bytes(4, "little")
                                       for opcode in vs_program))
    write_csr(VSSTATUS, 0)
    check("vsstatus-uxl", read_csr(VSSTATUS)[0] & (3 << 32), 2 << 32)
    write_csr(VSEPC, guest_virtual + 0x20)
    check("vsepc-write", read_csr(VSEPC)[0], guest_virtual + 0x20)
    host_sstatus = state.sstatus[0]
    state.gpr[4] = (1 << 18) | (1 << 1)
    state.mstatus[0] &= ~((3 << 11) | (1 << 20))
    state.mstatus[0] |= (1 << 39) | (1 << 11)
    state.mepc[0] = guest_virtual
    execute("mret-enter-vs", 0x30200073)
    reference.lib.difftest_exec(2)
    check("vs-sstatus-alias", [state.pc[0], state.gpr[3], state.gpr[5],
                               state.sstatus[0]],
          [guest_virtual + 8, 2 << 32,
           (2 << 32) | (1 << 18) | (1 << 1), host_sstatus])
    reference.lib.difftest_exec(1)
    check("vs-sret-to-vu", [state.pc[0], state.priv[0][0]],
          [guest_virtual + 0x20, 0])
    reference.lib.difftest_exec(1)
    check("vu-supervisor-page-fault", [state.pc[0], state.mcause[0],
                                        state.mtval[0]],
          [0x80FF0000, 12, guest_virtual + 0x20])

    hstatus_read = (HSTATUS << 20) | (2 << 12) | (6 << 7) | 0x73
    reference.write(second, hstatus_read.to_bytes(4, "little"))
    state.mstatus[0] &= ~(3 << 11)
    state.mstatus[0] |= (1 << 39) | (1 << 11)
    state.mepc[0] = guest_virtual
    execute("mret-enter-vs-hcsr", 0x30200073)
    reference.lib.difftest_exec(1)
    check("vs-hcsr-virtual-instruction", [state.pc[0], state.mcause[0],
                                           state.mtval[0]],
          [0x80FF0000, 22, hstatus_read])

    state.medeleg[0] = 1 << 12
    state.mstatus[0] &= ~(3 << 11)
    state.mstatus[0] |= (1 << 39) | (1 << 11)
    state.mepc[0] = guest_virtual + 0x1000
    execute("mret-enter-vs-delegated", 0x30200073)
    reference.lib.difftest_exec(1)
    hstatus, _ = read_csr(HSTATUS, 1)
    check("vs-fault-delegated-hs", [state.scause[0], state.stval[0],
                                    hstatus & (3 << 7)],
          [12, guest_virtual + 0x1000, 3 << 7])
    reference.write(second, (0x00700313).to_bytes(4, "little"))
    state.sepc[0] = guest_virtual
    execute("hs-sret-enter-vs", 0x10200073, 1)
    check("hs-sret-enter-vs", [state.pc[0], state.priv[0][0]],
          [guest_virtual, 1])
    reference.lib.difftest_exec(1)
    check("hs-sret-vs-fetch", [state.pc[0], state.gpr[6]],
          [guest_virtual + 4, 7])

    reference.write(second + 4, (0x00000073).to_bytes(4, "little"))
    reference.lib.difftest_exec(1)
    check("vs-ecall-to-m", [state.pc[0], state.mcause[0], state.mepc[0]],
          [0x80FF0000, 10, guest_virtual + 4])

    time_read = (TIME << 20) | (2 << 12) | (12 << 7) | 0x73
    reference.write(second, time_read.to_bytes(4, "little") +
                    (0x00000073).to_bytes(4, "little"))
    write_csr(MCOUNTEREN, 2)
    write_csr(HCOUNTEREN, 2)
    write_csr(HTIMEDELTA, 7)
    state.time[0] = 100
    state.mstatus[0] &= ~(3 << 11)
    state.mstatus[0] |= (1 << 39) | (1 << 11)
    state.mepc[0] = guest_virtual
    execute("mret-enter-vs-time", 0x30200073)
    reference.lib.difftest_exec(1)
    check("vs-time-offset", [state.pc[0], state.gpr[12]],
          [guest_virtual + 4, 107])
    reference.lib.difftest_exec(1)
    write_csr(HCOUNTEREN, 0)
    state.mstatus[0] &= ~(3 << 11)
    state.mstatus[0] |= (1 << 39) | (1 << 11)
    state.mepc[0] = guest_virtual
    execute("mret-enter-vs-time-gated", 0x30200073)
    reference.lib.difftest_exec(1)
    check("vs-time-virtual-instruction", [state.pc[0], state.mcause[0]],
          [0x80FF0000, 22])

    stimecmp_read = (0x14D << 20) | (2 << 12) | (12 << 7) | 0x73
    reference.write(second, stimecmp_read.to_bytes(4, "little") +
                    (0x00000073).to_bytes(4, "little"))
    write_csr(MENVCFG, 1 << 63)
    write_csr(HENVCFG, 1 << 63)
    write_csr(HCOUNTEREN, 2)
    write_csr(VSTIMECMP, 0x12345)
    state.mstatus[0] &= ~(3 << 11)
    state.mstatus[0] |= (1 << 39) | (1 << 11)
    state.mepc[0] = guest_virtual
    execute("mret-enter-vs-vstimecmp", 0x30200073)
    reference.lib.difftest_exec(1)
    check("vs-stimecmp-alias", [state.pc[0], state.gpr[12]],
          [guest_virtual + 4, 0x12345])
    reference.lib.difftest_exec(1)
    write_csr(HENVCFG, 0)
    state.mstatus[0] &= ~(3 << 11)
    state.mstatus[0] |= (1 << 39) | (1 << 11)
    state.mepc[0] = guest_virtual
    execute("mret-enter-vs-vstimecmp-gated", 0x30200073)
    reference.lib.difftest_exec(1)
    check("vs-stimecmp-virtual-instruction", [state.pc[0], state.mcause[0]],
          [0x80FF0000, 22])
    write_csr(MENVCFG, 0)
    write_csr(HCOUNTEREN, 0)
    write_csr(HTIMEDELTA, 0)
    write_csr(VSTIMECMP, reference.mask)
    state.time[0] = 0

    for name, control, opcode in (
        ("vtsr-sret", 1 << 22, 0x10200073),
        ("vtw-wfi", 1 << 21, 0x10500073),
        ("vtvm-sfence", 1 << 20, 0x12000073),
        ("vtvm-sinval", 1 << 20, 0x16000073),
        ("vtvm-satp-read", 1 << 20,
         (0x180 << 20) | (2 << 12) | (12 << 7) | 0x73),
        ("vtvm-satp-write", 1 << 20,
         (0x180 << 20) | (4 << 15) | (1 << 12) | 0x73),
    ):
        write_csr(HSTATUS, control)
        reference.write(second, opcode.to_bytes(4, "little"))
        state.mstatus[0] &= ~((3 << 11) | (7 << 20))
        state.mstatus[0] |= (1 << 39) | (1 << 11)
        state.mepc[0] = guest_virtual
        execute(f"mret-enter-vs-{name}", 0x30200073)
        reference.lib.difftest_exec(1)
        check(name, [state.pc[0], state.mcause[0], state.mtval[0],
                     state.mepc[0]],
              [0x80FF0000, 22, opcode, guest_virtual])

    write_csr(HSTATUS, 0)
    reference.write(second, (0x12000073).to_bytes(4, "little") +
                    (0x00000073).to_bytes(4, "little"))
    state.mstatus[0] &= ~((3 << 11) | (7 << 20))
    state.mstatus[0] |= (1 << 39) | (1 << 11) | (1 << 20)
    state.mepc[0] = guest_virtual
    execute("mret-enter-vs-ignore-mstatus-tvm", 0x30200073)
    reference.lib.difftest_exec(1)
    check("vs-ignore-mstatus-tvm", [state.pc[0], state.priv[0][0]],
          [guest_virtual + 4, 1])
    reference.lib.difftest_exec(1)
    state.mstatus[0] &= ~(1 << 20)

    write_pte(vs_leaf_host, (guest >> 12) << 10 | 0xDF)
    for name, opcode, cause in (
        ("vu-sstatus", (SSTATUS << 20) | (2 << 12) | (12 << 7) | 0x73, 22),
        ("vu-satp", (0x180 << 20) | (2 << 12) | (12 << 7) | 0x73, 22),
        ("vu-vsstatus-direct", (VSSTATUS << 20) | (2 << 12) | (12 << 7) | 0x73, 22),
        ("vu-hstatus-direct", (HSTATUS << 20) | (2 << 12) | (12 << 7) | 0x73, 22),
        ("vu-vs-csr-unimplemented", (0x206 << 20) | (2 << 12) | (12 << 7) | 0x73, 2),
        ("vu-sfence", 0x12000073, 22),
        ("vu-sret", 0x10200073, 22),
        ("vu-wfi", 0x10500073, 22),
    ):
        reference.write(second, opcode.to_bytes(4, "little"))
        state.mstatus[0] &= ~((3 << 11) | (7 << 20))
        state.mstatus[0] |= 1 << 39
        state.mepc[0] = guest_virtual
        execute(f"mret-enter-{name}", 0x30200073)
        reference.lib.difftest_exec(1)
        check(f"{name}-exception",
              [state.pc[0], state.mcause[0], state.mtval[0]],
              [0x80FF0000, cause, opcode])
    write_pte(vs_leaf_host, (guest >> 12) << 10 | 0xCF)
    for name, csr, cause in (
        ("vs-vsstatus-direct", VSSTATUS, 22),
        ("vs-hstatus-direct", HSTATUS, 22),
        ("vs-vs-csr-unimplemented", 0x206, 2),
    ):
        opcode = (csr << 20) | (2 << 12) | (12 << 7) | 0x73
        reference.write(second, opcode.to_bytes(4, "little"))
        state.mstatus[0] &= ~((3 << 11) | (7 << 20))
        state.mstatus[0] |= (1 << 39) | (1 << 11)
        state.mepc[0] = guest_virtual
        execute(f"mret-enter-{name}", 0x30200073)
        reference.lib.difftest_exec(1)
        check(f"{name}-exception",
              [state.pc[0], state.mcause[0], state.mtval[0]],
              [0x80FF0000, cause, opcode])
    opcode = (VSSTATUS << 20) | (2 << 12) | (12 << 7) | 0x73
    pc = execute("u-vsstatus-direct", opcode, 0)
    check("u-vsstatus-direct-illegal",
          [state.pc[0], state.mcause[0], state.mepc[0]],
          [0x80FF0000, 2, pc])

    write_csr(HEDELEG, reference.mask)
    check("hedeleg-warl", read_csr(HEDELEG)[0], 0xCB1FE)
    write_csr(HEDELEG, 1 << 2)
    state.medeleg[0] = 0
    handler_guest = guest + 0x1000
    handler_host = second + 0x1000
    handler_virtual = guest_virtual + 0x1000
    write_pte(vs_leaf_host, (guest >> 12) << 10 | 0xDF)
    write_pte(vs_leaf_host + 8, (handler_guest >> 12) << 10 | 0xCF)
    write_pte(leaf + 8, (handler_host >> 12) << 10 | 0xDF)
    write_csr(VSTVEC, handler_virtual)
    write_csr(VSSTATUS, 1 << 1)
    illegal_guest_instruction = 0xFFFFFFFF
    reference.write(second, illegal_guest_instruction.to_bytes(4, "little") +
                    (0x00B00593).to_bytes(4, "little") +
                    (0x00000073).to_bytes(4, "little"))
    handler = [
        (0x142 << 20) | (2 << 12) | (8 << 7) | 0x73,
        (0x141 << 20) | (2 << 12) | (9 << 7) | 0x73,
        (SSTATUS << 20) | (2 << 12) | (10 << 7) | 0x73,
        (0x143 << 20) | (2 << 12) | (13 << 7) | 0x73,
        0x00448493,
        (0x141 << 20) | (9 << 15) | (1 << 12) | 0x73,
        0x10200073,
    ]
    reference.write(handler_host, b"".join(opcode.to_bytes(4, "little")
                                           for opcode in handler))
    state.mstatus[0] &= ~(3 << 11)
    state.mstatus[0] |= 1 << 39
    state.mepc[0] = guest_virtual
    execute("mret-enter-vu-no-medeleg", 0x30200073)
    reference.lib.difftest_exec(1)
    check("hedeleg-needs-medeleg", [state.pc[0], state.mcause[0]],
          [0x80FF0000, 2])
    state.medeleg[0] = 1 << 2
    state.mstatus[0] &= ~(3 << 11)
    state.mstatus[0] |= 1 << 39
    state.mepc[0] = guest_virtual
    execute("mret-enter-vu-hedeleg", 0x30200073)
    reference.lib.difftest_exec(1)
    check("vu-illegal-delegated-vs", [state.pc[0], state.priv[0][0]],
          [handler_virtual, 1])
    reference.lib.difftest_exec(4)
    check("vs-trap-csrs", [state.pc[0], state.gpr[8], state.gpr[9],
                            state.gpr[10] & 0x122, state.gpr[13]],
          [handler_virtual + 16, 2, guest_virtual, 1 << 5,
           illegal_guest_instruction])
    reference.lib.difftest_exec(3)
    check("vs-handler-sret-to-vu", [state.pc[0], state.priv[0][0]],
          [guest_virtual + 4, 0])
    reference.lib.difftest_exec(2)
    check("vu-resumed-ecall-to-m", [state.pc[0], state.mcause[0],
                                     state.gpr[11]],
          [0x80FF0000, 8, 11])

    write_csr(HEDELEG, 1 << 3)
    state.medeleg[0] = 1 << 3
    reference.write(second, (0x00100073).to_bytes(4, "little"))
    state.mstatus[0] &= ~(3 << 11)
    state.mstatus[0] |= 1 << 39
    state.mepc[0] = guest_virtual
    execute("mret-enter-vu-breakpoint", 0x30200073)
    reference.lib.difftest_exec(1)
    check("vu-breakpoint-delegated-vs", [state.pc[0], state.priv[0][0]],
          [handler_virtual, 1])
    reference.lib.difftest_exec(4)
    check("vstval-breakpoint", [state.gpr[8], state.gpr[9], state.gpr[13]],
          [3, guest_virtual, guest_virtual])
    reference.lib.difftest_raise_intr(11)
    write_csr(MCAUSE, 0)

    saved_menvcfg = read_csr(MENVCFG)[0]
    saved_henvcfg = read_csr(HENVCFG)[0]
    write_csr(MENVCFG, saved_menvcfg | (1 << 62))
    write_csr(HENVCFG, saved_henvcfg | (1 << 62))
    write_pte(vs_leaf_host, (2 << 61) | (guest >> 12) << 10 | 0xDF)
    for name, opcode, cause in (("load", 0x00032383, 5),
                                ("store", 0x00732023, 7)):
        write_csr(HEDELEG, 1 << cause)
        state.medeleg[0] = 1 << cause
        reference.write(second, opcode.to_bytes(4, "little"))
        state.gpr[6] = guest_virtual + 1
        state.mstatus[0] &= ~(3 << 11)
        state.mstatus[0] |= 1 << 39
        state.mepc[0] = guest_virtual
        execute(f"mret-enter-vu-pbmt-io-misaligned-{name}", 0x30200073)
        reference.lib.difftest_exec(1)
        check(f"vu-pbmt-io-misaligned-{name}-delegated-vs",
              [state.pc[0], state.priv[0][0]], [handler_virtual, 1])
        reference.lib.difftest_exec(4)
        check(f"vstval-pbmt-io-misaligned-{name}",
              [state.gpr[8], state.gpr[9], state.gpr[13]],
              [cause, guest_virtual, guest_virtual + 1])
        reference.lib.difftest_raise_intr(11)
        write_csr(MCAUSE, 0)
    write_pte(vs_leaf_host, (guest >> 12) << 10 | 0xDF)
    write_csr(MENVCFG, saved_menvcfg)
    write_csr(HENVCFG, saved_henvcfg)

    fault_address = guest_virtual + 0x3000
    for name, opcode, cause in (("load", 0x00032383, 13),
                                ("store", 0x00732023, 15)):
        write_csr(HEDELEG, 1 << cause)
        state.medeleg[0] = 1 << cause
        reference.write(second, opcode.to_bytes(4, "little"))
        state.gpr[6] = fault_address
        state.mstatus[0] &= ~(3 << 11)
        state.mstatus[0] |= 1 << 39
        state.mepc[0] = guest_virtual
        execute(f"mret-enter-vu-{name}-page-fault", 0x30200073)
        reference.lib.difftest_exec(1)
        check(f"vu-{name}-page-fault-delegated-vs", [state.pc[0], state.priv[0][0]],
              [handler_virtual, 1])
        reference.lib.difftest_exec(4)
        check(f"vstval-{name}-page-fault", [state.gpr[8], state.gpr[9], state.gpr[13]],
              [cause, guest_virtual, fault_address])
        reference.lib.difftest_raise_intr(11)
        write_csr(MCAUSE, 0)

    write_pte(vs_leaf_host + 24, ((guest + 0x3000) >> 12) << 10 | 0xDF)
    write_pte(leaf + 24, (0x40000000 >> 12) << 10 | 0xDF)
    for name, opcode, cause in (("load", 0x00032383, 5),
                                ("store", 0x00732023, 7)):
        write_csr(HEDELEG, 1 << cause)
        state.medeleg[0] = 1 << cause
        reference.write(second, opcode.to_bytes(4, "little"))
        state.gpr[6] = fault_address
        state.mstatus[0] &= ~(3 << 11)
        state.mstatus[0] |= 1 << 39
        state.mepc[0] = guest_virtual
        execute(f"mret-enter-vu-{name}-access-fault", 0x30200073)
        reference.lib.difftest_exec(1)
        check(f"vu-{name}-access-fault-delegated-vs", [state.pc[0], state.priv[0][0]],
              [handler_virtual, 1])
        reference.lib.difftest_exec(4)
        check(f"vstval-{name}-access-fault", [state.gpr[8], state.gpr[9], state.gpr[13]],
              [cause, guest_virtual, fault_address])
        reference.lib.difftest_raise_intr(11)
        write_csr(MCAUSE, 0)
    write_pte(vs_leaf_host + 24, 0)
    write_pte(leaf + 24, 0)

    write_pte(leaf, (0x40000000 >> 12) << 10 | 0xDF)
    write_csr(HEDELEG, 1 << 1)
    state.medeleg[0] = 1 << 1
    state.mstatus[0] &= ~(3 << 11)
    state.mstatus[0] |= 1 << 39
    state.mepc[0] = guest_virtual
    execute("mret-enter-vu-fetch-access-fault", 0x30200073)
    reference.lib.difftest_exec(1)
    check("vu-fetch-access-fault-delegated-vs", [state.pc[0], state.priv[0][0]],
          [handler_virtual, 1])
    reference.lib.difftest_exec(4)
    check("vstval-fetch-access-fault", [state.gpr[8], state.gpr[9], state.gpr[13]],
          [1, guest_virtual, guest_virtual])
    reference.lib.difftest_raise_intr(11)
    write_csr(MCAUSE, 0)
    write_pte(leaf, (second >> 12) << 10 | 0xDF)

    write_csr(HEDELEG, 1 << 12)
    state.medeleg[0] = 1 << 12
    state.mstatus[0] &= ~(3 << 11)
    state.mstatus[0] |= 1 << 39
    state.mepc[0] = fault_address
    execute("mret-enter-vu-fetch-page-fault", 0x30200073)
    reference.lib.difftest_exec(1)
    check("vu-fetch-page-fault-delegated-vs", [state.pc[0], state.priv[0][0]],
          [handler_virtual, 1])
    reference.lib.difftest_exec(4)
    check("vstval-fetch-page-fault", [state.gpr[8], state.gpr[9], state.gpr[13]],
          [12, fault_address, fault_address])
    reference.lib.difftest_raise_intr(11)
    write_csr(MCAUSE, 0)

    reference.write(second, (0x00000073).to_bytes(4, "little"))
    write_csr(HSTATUS, (1 << 7) | (1 << 8))
    state.mstatus[0] &= ~(1 << 8)
    state.sepc[0] = guest_virtual
    execute("hs-sret-spp-over-spvp", 0x10200073, 1)
    check("hs-sret-spp-over-spvp", [state.pc[0], state.priv[0][0]],
          [guest_virtual, 0])
    reference.lib.difftest_exec(1)
    check("hs-sret-vu-ecall", [state.pc[0], state.mcause[0]],
          [0x80FF0000, 8])
    check("hs-sret-preserves-spvp-vu", read_csr(HSTATUS)[0] & (3 << 7),
          1 << 8)
    write_pte(vs_leaf_host, (guest >> 12) << 10 | 0xCF)
    write_csr(HSTATUS, 1 << 7)
    state.mstatus[0] |= 1 << 8
    state.sepc[0] = guest_virtual
    execute("hs-sret-spp-over-spvp-vs", 0x10200073, 1)
    check("hs-sret-spp-over-spvp-vs", [state.pc[0], state.priv[0][0]],
          [guest_virtual, 1])
    reference.lib.difftest_exec(1)
    check("hs-sret-vs-ecall", [state.pc[0], state.mcause[0]],
          [0x80FF0000, 10])
    check("hs-sret-preserves-spvp-vs", read_csr(HSTATUS)[0] & (3 << 7), 0)

    write_csr(HEDELEG, 1 << 8)
    state.medeleg[0] = 1 << 8
    write_pte(vs_leaf_host, (guest >> 12) << 10 | 0xDF)
    reference.write(second, (0x00000073).to_bytes(4, "little"))
    state.mstatus[0] &= ~(3 << 11)
    state.mstatus[0] |= 1 << 39
    state.mepc[0] = guest_virtual
    execute("mret-enter-vu-ecall-delegated", 0x30200073)
    reference.lib.difftest_exec(1)
    check("vu-ecall-delegated-vs", [state.pc[0], state.priv[0][0]],
          [handler_virtual, 1])
    reference.lib.difftest_exec(4)
    check("vu-ecall-vs-trap-csrs", [state.gpr[8], state.gpr[9], state.gpr[13]],
          [8, guest_virtual, 0])
    reference.lib.difftest_raise_intr(11)
    write_csr(MCAUSE, 0)

    write_csr(HEDELEG, 1 << 19)
    state.medeleg[0] = 1 << 19
    state.mstatus[0] &= ~(3 << 11)
    state.mstatus[0] |= 1 << 39
    state.mepc[0] = guest_virtual
    execute("mret-enter-vu-hardware-error", 0x30200073)
    reference.lib.difftest_raise_intr(19)
    check("vu-hardware-error-delegated-vs", [state.pc[0], state.priv[0][0]],
          [handler_virtual, 1])
    reference.lib.difftest_exec(4)
    check("vu-hardware-error-vs-trap-csrs",
          [state.gpr[8], state.gpr[9], state.gpr[13]],
          [19, guest_virtual, 0])
    reference.lib.difftest_raise_intr(11)
    write_csr(MCAUSE, 0)

    write_csr(HEDELEG, 0)
    state.medeleg[0] = 1 << 8
    state.mstatus[0] &= ~(3 << 11)
    state.mstatus[0] |= 1 << 39
    state.mepc[0] = guest_virtual
    execute("mret-enter-vu-ecall-host", 0x30200073)
    reference.lib.difftest_exec(1)
    hstatus, _ = read_csr(HSTATUS, 1)
    check("vu-ecall-hedeleg-disabled", [state.scause[0], state.sepc[0],
                                         hstatus & (3 << 7)],
          [8, guest_virtual, 1 << 7])

    execute("hs-ecall-to-m", 0x00000073, 1)
    state.medeleg[0] = 1 << 10
    write_pte(vs_leaf_host, (guest >> 12) << 10 | 0xCF)
    state.mstatus[0] &= ~(3 << 11)
    state.mstatus[0] |= (1 << 39) | (1 << 11)
    state.mepc[0] = guest_virtual
    execute("mret-enter-vs-ecall", 0x30200073)
    reference.lib.difftest_exec(1)
    check("vs-ecall-delegated-hs", [state.pc[0], state.scause[0],
                                    state.sepc[0]],
          [0x80FE0000, 10, guest_virtual])
