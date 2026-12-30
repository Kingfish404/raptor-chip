"""G-stage and two-stage VS+G address translation checks."""

from isa._h_gstage import (
    HENVCFG, HFENCE_GVMA, HFENCE_VVMA, HGATP, HINVAL_GVMA, HINVAL_VVMA,
    HLV_W, HLVX_HU, HLVX_WU, HSTATUS, HSV_W, HTINST, HTVAL, MENVCFG,
    MTINST, MTVAL2, SENVCFG, VSATP, VSSTATUS,
)


def run_translation_checks(ctx):
    """Verify single-stage G-stage and two-stage VS+G translation and HLV/HSV."""
    args = ctx.args
    reference = ctx.reference
    state = ctx.state
    check = ctx.check
    write_csr = ctx.write_csr
    read_csr = ctx.read_csr
    execute = ctx.execute
    root, middle, leaf = 0x82000000, 0x82004000, 0x82005000
    guest, first, second = 0x41000000, 0x81000000, 0x81001000

    def write_pte(address, value):
        reference.write(address, value.to_bytes(8, "little"))

    for table in (root, middle, leaf):
        reference.write(table, bytes(0x4000 if table == root else 0x1000))
    write_pte(root + ((guest >> 30) & 0x7FF) * 8, (middle >> 12) << 10 | 1)
    write_pte(middle + ((guest >> 21) & 0x1FF) * 8, (leaf >> 12) << 10 | 1)
    write_pte(leaf, (first >> 12) << 10 | 0xDF)
    reference.write(first, (0x12345678).to_bytes(8, "little"))
    reference.write(second, (0x55667788).to_bytes(8, "little"))

    write_csr(HGATP, reference.mask)
    check("unsupported-mode-to-bare", read_csr(HGATP)[0], 0)
    write_csr(HGATP, (8 << 60) | (0x3FFF << 44) | (root >> 12) | 3)
    check("sv39x4-vmid0-alignment", read_csr(HGATP)[0],
          (8 << 60) | (root >> 12))
    check("supervisor-hgatp", read_csr(HGATP, 1)[0], (8 << 60) | (root >> 12))

    state.gpr[1] = guest
    state.gpr[2] = 0xAABBCCDD
    pc = execute("hlv-w", HLV_W)
    check("hlv-w", [state.pc[0], state.gpr[3], state.mcause[0]],
          [pc + 4, 0x12345678, 0])
    pc = execute("hsv-w", HSV_W)
    check("hsv-w", [state.pc[0], int.from_bytes(reference.read(first, 4), "little")],
          [pc + 4, 0xAABBCCDD])
    reference.write(first, b"\x00\x11\x22\x33\x44\x00\x00\x00")
    state.gpr[1] = guest + 1
    pc = execute("hlv-w-misaligned-dram", HLV_W)
    check("hlv-w-misaligned-dram", [state.pc[0], state.gpr[3]],
          [pc + 4, 0x44332211])
    pc = execute("hlvx-wu-misaligned-dram", HLVX_WU)
    check("hlvx-wu-misaligned-dram", [state.pc[0], state.gpr[3]],
          [pc + 4, 0x44332211])
    pc = execute("hsv-w-misaligned-dram", HSV_W)
    check("hsv-w-misaligned-dram", [state.pc[0], reference.read(first + 1, 4).hex()],
          [pc + 4, "ddccbbaa"])

    third = 0x81002000
    write_pte(leaf + 8, (third >> 12) << 10 | 0xDF)
    reference.write(first + 0xFFE, b"\x11\x22")
    reference.write(third, b"\x33\x44")
    state.gpr[1] = guest + 0xFFE
    pc = execute("hlv-w-cross-page", HLV_W)
    check("hlv-w-cross-page", [state.pc[0], state.gpr[3]],
          [pc + 4, 0x44332211])
    pc = execute("hsv-w-cross-page", HSV_W)
    check("hsv-w-cross-page", [state.pc[0], reference.read(first + 0xFFE, 2).hex(),
                                reference.read(third, 2).hex()],
          [pc + 4, "ddcc", "bbaa"])
    write_pte(leaf + 8, 0)
    reference.write(first + 0xFFE, b"\x11\x22")
    pc = execute("hsv-w-cross-page-fault", HSV_W)
    check("hsv-w-cross-page-fault",
          [state.pc[0], state.mcause[0], state.mtval[0],
           read_csr(MTVAL2)[0], reference.read(first + 0xFFE, 2).hex()],
          [0x80FF0000, 23, guest + 0x1000, (guest + 0x1000) >> 2, "1122"])
    state.gpr[1] = guest
    payload = 0xFEDCBA98F654F2D0
    reference.write(first, payload.to_bytes(8, "little"))
    for name, opcode, width, signed in (
        ("b", 0x60004073, 1, True),
        ("bu", 0x60104073, 1, False),
        ("h", 0x64004073, 2, True),
        ("hu", 0x64104073, 2, False),
        ("w", 0x68004073, 4, True),
        ("wu", 0x68104073, 4, False),
        ("d", 0x6C004073, 8, False),
    ):
        pc = execute(f"hlv-{name}", opcode | (1 << 15) | (3 << 7))
        value = payload & ((1 << (width * 8)) - 1)
        if signed and value & (1 << (width * 8 - 1)):
            value |= reference.mask ^ ((1 << (width * 8)) - 1)
        check(f"hlv-{name}", [state.pc[0], state.gpr[3]], [pc + 4, value])
    state.gpr[2] = 0x0123456789ABCDEF
    for name, opcode, width in (
        ("b", 0x62004073, 1),
        ("h", 0x66004073, 2),
        ("w", 0x6A004073, 4),
        ("d", 0x6E004073, 8),
    ):
        reference.write(first, payload.to_bytes(8, "little"))
        pc = execute(f"hsv-{name}", opcode | (2 << 20) | (1 << 15))
        value = int.from_bytes(reference.read(first, width), "little")
        check(f"hsv-{name}", [state.pc[0], value],
              [pc + 4, state.gpr[2] & ((1 << (width * 8)) - 1)])
    reference.write(first, (0xAABBCCDD).to_bytes(8, "little"))
    state.gpr[2] = 0xAABBCCDD
    state.mstatus[0] |= (1 << 17)
    state.mstatus[0] &= ~(3 << 11)
    pc = execute("mpriv-ignored", HLV_W)
    check("mpriv-ignored", [state.pc[0], state.gpr[3]],
          [pc + 4, 0xFFFFFFFFAABBCCDD])
    state.mstatus[0] &= ~(1 << 17)
    write_pte(leaf, (second >> 12) << 10 | 0xDF)
    execute("hfence-gvma", HFENCE_GVMA)
    execute("hinval-gvma", HINVAL_GVMA)
    execute("hfence-vvma", HFENCE_VVMA)
    execute("hinval-vvma", HINVAL_VVMA)
    pc = execute("hlv-remap", HLV_W)
    check("hlv-remap", [state.pc[0], state.gpr[3]], [pc + 4, 0x55667788])

    write_pte(leaf, (second >> 12) << 10 | 0x5F)
    pc = execute("dirty-bit-fault", HSV_W)
    check("dirty-bit-fault", [state.pc[0], state.mcause[0], state.mtval[0],
                              int.from_bytes(reference.read(second, 4), "little")],
          [0x80FF0000, 23, guest, 0x55667788])
    write_pte(leaf, (second >> 12) << 10 | 0x9F)
    pc = execute("accessed-bit-fault", HLV_W)
    check("accessed-bit-fault", [state.pc[0], state.mcause[0], state.mtval[0]],
          [0x80FF0000, 21, guest])
    write_pte(leaf, (second >> 12) << 10 | 0xD9)
    pc = execute("execute-only-fault", HLV_W)
    check("execute-only-fault", [state.pc[0], state.mcause[0]],
          [0x80FF0000, 21])
    pc = execute("hlvx-hu-execute-only", HLVX_HU)
    check("hlvx-hu-execute-only", [state.pc[0], state.gpr[3]],
          [pc + 4, 0x7788])
    pc = execute("hlvx-wu-execute-only", HLVX_WU)
    check("hlvx-wu-execute-only", [state.pc[0], state.gpr[3]],
          [pc + 4, 0x55667788])
    write_csr(0x3B0, (second >> 2) | 0x1FF)
    write_csr(0x3B1, reference.mask)
    write_csr(0x3A0, 0x1F00 | 0x19)
    pc = execute("hlvx-pmp-read-only", HLVX_WU)
    check("hlvx-pmp-read-only", [state.pc[0], state.mcause[0], state.mtval[0]],
          [0x80FF0000, 5, guest])
    write_csr(0x3A0, 0x1F00 | 0x1C)
    pc = execute("hlvx-pmp-execute-only", HLVX_WU)
    check("hlvx-pmp-execute-only", [state.pc[0], state.mcause[0], state.mtval[0]],
          [0x80FF0000, 5, guest])
    write_csr(0x3A0, 0x1F00 | 0x1D)
    pc = execute("hlvx-pmp-read-execute", HLVX_WU)
    check("hlvx-pmp-read-execute", [state.pc[0], state.gpr[3]],
          [pc + 4, 0x55667788])
    write_csr(0x3A0, 0x0F)
    write_csr(0x3B0, reference.mask)
    write_csr(0x3B1, 0)
    write_pte(leaf, (second >> 12) << 10 | 0xD3)
    pc = execute("hlvx-read-only-fault", HLVX_WU)
    check("hlvx-read-only-fault", [state.pc[0], state.mcause[0], state.mtval[0]],
          [0x80FF0000, 21, guest])
    write_pte(leaf, (second >> 12) << 10 | 0xD9)
    state.mstatus[0] |= 1 << 19
    pc = execute("execute-only-mxr", HLV_W)
    check("execute-only-mxr", [state.pc[0], state.gpr[3]],
          [pc + 4, 0x55667788])
    state.mstatus[0] &= ~(1 << 19)

    superpage = 0x83000000
    reference.write(superpage, (0xDEADBEEF).to_bytes(4, "little"))
    write_pte(middle + ((guest >> 21) & 0x1FF) * 8,
              (superpage >> 12) << 10 | 0xDF)
    pc = execute("middle-superpage", HLV_W)
    check("middle-superpage", [state.pc[0], state.gpr[3]],
          [pc + 4, 0xFFFFFFFFDEADBEEF])
    write_pte(middle + ((guest >> 21) & 0x1FF) * 8,
              ((superpage + 0x1000) >> 12) << 10 | 0x1F)
    pc = execute("misaligned-superpage", HLV_W)
    check("misaligned-superpage", [state.pc[0], state.mcause[0]],
          [0x80FF0000, 21])
    write_pte(middle + ((guest >> 21) & 0x1FF) * 8, (leaf >> 12) << 10 | 1)

    state.gpr[1] = (1 << 41) | guest
    pc = execute("gpa-width-fault", HLV_W)
    actual = [state.pc[0], state.mcause[0], state.mtval[0]]
    actual.append(read_csr(MTVAL2)[0])
    check("gpa-width-fault", actual,
          [0x80FF0000, 21, state.gpr[1], state.gpr[1] >> 2])
    state.gpr[1] = guest

    write_pte(leaf, (second >> 12) << 10 | 0xCF)
    pc = execute("user-bit-fault", HLV_W)
    check("user-bit-fault", [state.pc[0], state.mcause[0], state.mtval[0],
                             read_csr(MTVAL2)[0]],
          [0x80FF0000, 21, guest, guest >> 2])

    state.medeleg[0] = 1 << 21
    pc = execute("delegated-fault", HLV_W, 1)
    check("delegated-fault", [state.pc[0], state.scause[0], state.stval[0],
                             read_csr(HTVAL)[0]],
          [0x80FE0000, 21, guest, guest >> 2])

    write_pte(middle + ((guest >> 21) & 0x1FF) * 8,
              (0x40000000 >> 12) << 10 | 1)
    pc = execute("page-table-access-fault", HLV_W)
    check("page-table-access-fault", [state.pc[0], state.mcause[0],
                                      state.mtval[0], read_csr(MTVAL2)[0]],
          [0x80FF0000, 5, guest, 0])
    write_pte(middle + ((guest >> 21) & 0x1FF) * 8, (leaf >> 12) << 10 | 1)

    state.medeleg[0] = 0
    guest_virtual = 0x40000000
    vs_root_guest, vs_middle_guest, vs_leaf_guest = (
        0x43000000, 0x43001000, 0x43002000)
    vs_root_host, vs_middle_host, vs_leaf_host = (
        0x84000000, 0x84001000, 0x84002000)
    for table in (vs_root_host, vs_middle_host, vs_leaf_host):
        reference.write(table, bytes(0x1000))
    write_pte(middle + ((vs_root_guest >> 21) & 0x1FF) * 8,
              (vs_root_host >> 12) << 10 | 0xDF)
    write_pte(vs_root_host + 8, (vs_middle_guest >> 12) << 10 | 1)
    write_pte(vs_middle_host, (vs_leaf_guest >> 12) << 10 | 1)
    write_pte(vs_leaf_host, (guest >> 12) << 10 | 0xD7)
    write_pte(leaf, (second >> 12) << 10 | 0xDF)
    write_csr(VSATP, reference.mask)
    check("vsatp-unsupported-mode", read_csr(VSATP)[0], 0)
    write_csr(VSATP, (8 << 60) | (vs_root_guest >> 12))
    check("vsatp-sv39", read_csr(VSATP)[0],
          (8 << 60) | (vs_root_guest >> 12))
    check("hstatus-vsxl", read_csr(HSTATUS)[0] & (3 << 32), 2 << 32)
    write_csr(HSTATUS, 7 << 20)
    check("hstatus-virtual-control-warl", read_csr(HSTATUS)[0] & (7 << 20),
          7 << 20)
    write_csr(HSTATUS, 0x3f << 12)
    check("hstatus-vgein-geilen-zero", read_csr(HSTATUS)[0] & (0x3f << 12), 0)
    write_csr(HSTATUS, 0)
    for pmm in (1, 2, 3):
        write_csr(HENVCFG, pmm << 32)
        expected = pmm if args.pointer_mask and pmm != 1 else 0
        check(f"henvcfg-pmm-{pmm}", read_csr(HENVCFG)[0], expected << 32)
        write_csr(HSTATUS, pmm << 48)
        check(f"hupmm-{pmm}", read_csr(HSTATUS)[0] & (3 << 48), expected << 48)
    write_csr(HENVCFG, 0)
    write_csr(HSTATUS, 0)
    state.gpr[1] = guest_virtual
    pc = execute("two-stage-hlv", HLV_W)
    check("two-stage-hlv", [state.pc[0], state.gpr[3]], [pc + 4, 0x55667788])
    state.gpr[2] = 0x13572468
    pc = execute("two-stage-hsv", HSV_W)
    check("two-stage-hsv", [state.pc[0],
                            int.from_bytes(reference.read(second, 4), "little")],
          [pc + 4, 0x13572468])
    napot_host = 0x85000000
    vs_napot_pte = (1 << 63) | (((guest >> 12) | 8) << 10) | 0xD7
    g_napot_pte = (1 << 63) | (((napot_host >> 12) | 8) << 10) | 0xDF
    for page in range(16):
        write_pte(vs_leaf_host + page * 8, vs_napot_pte)
        write_pte(leaf + page * 8, g_napot_pte)
        reference.write(napot_host + page * 0x1000,
                        (0x100 + page).to_bytes(4, "little"))
    for page in ((0, 8, 15) if args.svnapot else (0,)):
        state.gpr[1] = guest_virtual + page * 0x1000
        pc = execute(f"two-stage-svnapot-{page}", HLV_W)
        if args.svnapot:
            check(f"two-stage-svnapot-{page}", [state.pc[0], state.gpr[3]],
                  [pc + 4, 0x100 + page])
        else:
            check("two-stage-svnapot-disabled",
                  [state.pc[0], state.mcause[0], state.mtval[0]],
                  [0x80FF0000, 13, guest_virtual])
    if not args.svnapot:
        write_pte(vs_leaf_host, (guest >> 12) << 10 | 0xD7)
        state.gpr[1] = guest_virtual
        pc = execute("g-napot-disabled", HLV_W)
        check("g-napot-disabled",
              [state.pc[0], state.mcause[0], state.mtval[0], read_csr(MTVAL2)[0]],
              [0x80FF0000, 21, guest_virtual, guest >> 2])
    if args.svnapot:
        write_pte(vs_leaf_host, vs_napot_pte ^ (1 << 10))
        state.gpr[1] = guest_virtual
        pc = execute("vs-napot-invalid-encoding", HLV_W)
        check("vs-napot-invalid-encoding",
              [state.pc[0], state.mcause[0], state.mtval[0]],
              [0x80FF0000, 13, guest_virtual])
        write_pte(vs_leaf_host, vs_napot_pte)
        write_pte(leaf, g_napot_pte ^ (1 << 10))
        pc = execute("g-napot-invalid-encoding", HLV_W)
        check("g-napot-invalid-encoding",
              [state.pc[0], state.mcause[0], state.mtval[0], read_csr(MTVAL2)[0]],
              [0x80FF0000, 21, guest_virtual, guest >> 2])
    for page in range(16):
        write_pte(vs_leaf_host + page * 8, 0)
        write_pte(leaf + page * 8, 0)
    write_pte(vs_leaf_host, (guest >> 12) << 10 | 0xD7)
    write_pte(leaf, (second >> 12) << 10 | 0xDF)
    state.gpr[1] = guest_virtual
    saved_mstatus = state.mstatus[0]
    state.mstatus[0] = ((saved_mstatus & ~((3 << 11) | (1 << 17) | (1 << 39))) |
                        (1 << 17) | (1 << 39))
    pc = execute("mprv-mpv-vu-load", 0x0000A183)
    check("mprv-mpv-vu-load", [state.pc[0], state.gpr[3]],
          [pc + 4, 0x13572468])
    state.gpr[2] = 0x24681357
    pc = execute("mprv-mpv-vu-store", 0x0020A023)
    check("mprv-mpv-vu-store", [state.pc[0],
                                int.from_bytes(reference.read(second, 4), "little")],
          [pc + 4, 0x24681357])
    write_csr(VSSTATUS, 1 << 18)
    state.mstatus[0] = ((saved_mstatus & ~((3 << 11) | (1 << 17) | (1 << 39))) |
                        (1 << 17) | (1 << 39) | (1 << 11))
    pc = execute("mprv-mpv-vs-load", 0x0000A183)
    check("mprv-mpv-vs-load", [state.pc[0], state.gpr[3]],
          [pc + 4, 0x24681357])
    write_csr(VSSTATUS, 0)
    pc = execute("mprv-hlv-overrides-mpp", HLV_W)
    check("mprv-hlv-overrides-mpp", [state.pc[0], state.gpr[3]],
          [pc + 4, 0x24681357])
    state.mstatus[0] = ((saved_mstatus & ~((3 << 11) | (1 << 17) | (1 << 39))) |
                        (1 << 17) | (1 << 39))
    pc = execute("mprv-mpv-machine-breakpoint", 0x00100073)
    check("mprv-mpv-machine-breakpoint",
          [state.pc[0], state.mcause[0], state.mtval[0],
           state.mstatus[0] & (1 << 38)],
          [0x80FF0000, 3, pc, 0])
    state.mstatus[0] = ((saved_mstatus & ~((3 << 11) | (1 << 17) | (1 << 39))) |
                        (1 << 17) | (1 << 39))
    state.gpr[1] = guest_virtual + 0x2000
    pc = execute("mprv-mpv-guest-fault", 0x0000A183)
    check("mprv-mpv-guest-fault", [state.pc[0], state.mcause[0], state.mtval[0],
                                   state.mstatus[0] & (1 << 38)],
          [0x80FF0000, 13, guest_virtual + 0x2000, 1 << 38])
    write_pte(leaf, 0)
    state.mstatus[0] = ((saved_mstatus & ~((3 << 11) | (1 << 17) | (1 << 39))) |
                        (1 << 17) | (1 << 39))
    state.gpr[1] = guest_virtual
    execute("mprv-mpv-gstage-fault", 0x0000A183)
    fault = [state.pc[0], state.mcause[0], state.mtval[0],
             state.mstatus[0] & (1 << 38)]
    check("mprv-mpv-gstage-fault", fault + [read_csr(MTVAL2)[0]],
          [0x80FF0000, 21, guest_virtual, 1 << 38, guest >> 2])
    write_pte(leaf, (second >> 12) << 10 | 0xDF)
    state.mstatus[0] = ((saved_mstatus & ~((3 << 11) | (1 << 17) | (1 << 39))) |
                        (1 << 17))
    state.gpr[1] = guest_virtual
    pc = execute("mprv-without-mpv-host-fault", 0x0000A183)
    check("mprv-without-mpv-host-fault",
          [state.pc[0], state.mcause[0], state.mtval[0],
           state.mstatus[0] & (1 << 38)],
          [0x80FF0000, 5, guest_virtual, 0])
    state.mstatus[0] = saved_mstatus
    write_csr(VSSTATUS, 0)
    reference.write(second, (0x13572468).to_bytes(4, "little"))
    state.gpr[1] = guest_virtual
    state.gpr[2] = 0x13572468
    write_pte(vs_leaf_host + 8, ((guest + 0x1000) >> 12) << 10 | 0xD7)
    write_pte(leaf + 8, (third >> 12) << 10 | 0xDF)
    reference.write(second + 0xFFE, b"\x11\x22")
    reference.write(third, b"\x33\x44")
    state.gpr[1] = guest_virtual + 0xFFE
    pc = execute("two-stage-hlv-cross-page", HLV_W)
    check("two-stage-hlv-cross-page", [state.pc[0], state.gpr[3]],
          [pc + 4, 0x44332211])
    pc = execute("two-stage-hsv-cross-page", HSV_W)
    check("two-stage-hsv-cross-page",
          [state.pc[0], reference.read(second + 0xFFE, 2).hex(),
           reference.read(third, 2).hex()], [pc + 4, "6824", "5713"])
    write_pte(vs_leaf_host + 8, 0)
    reference.write(second + 0xFFE, b"\x11\x22")
    pc = execute("two-stage-hsv-cross-page-vs-fault", HSV_W)
    check("two-stage-hsv-cross-page-vs-fault",
          [state.pc[0], state.mcause[0], state.mtval[0],
           reference.read(second + 0xFFE, 2).hex()],
          [0x80FF0000, 15, guest_virtual + 0x1000, "1122"])
    write_pte(leaf + 8, 0)
    state.gpr[1] = guest_virtual
    pbmte = 1 << 62
    write_csr(HENVCFG, pbmte)
    check("henvcfg-pbmte-machine-disabled", read_csr(HENVCFG)[0] & pbmte, 0)
    write_csr(MENVCFG, pbmte)
    write_csr(HENVCFG, pbmte)
    check("henvcfg-pbmte-enabled", read_csr(HENVCFG)[0] & pbmte, pbmte)
    for pbmt in (1, 2):
        write_pte(vs_leaf_host, (pbmt << 61) | (guest >> 12) << 10 | 0xD7)
        pc = execute(f"vs-pbmt-{pbmt}", HLV_W)
        check(f"vs-pbmt-{pbmt}", [state.pc[0], state.gpr[3]],
              [pc + 4, 0x13572468])
    write_csr(HENVCFG, 0)
    pc = execute("vs-pbmt-guest-disabled", HLV_W)
    check("vs-pbmt-guest-disabled", [state.pc[0], state.mcause[0], state.mtval[0]],
          [0x80FF0000, 13, guest_virtual])
    write_csr(HENVCFG, pbmte)
    write_pte(vs_leaf_host, (3 << 61) | (guest >> 12) << 10 | 0xD7)
    pc = execute("vs-pbmt-reserved", HLV_W)
    check("vs-pbmt-reserved", [state.pc[0], state.mcause[0]], [0x80FF0000, 13])
    write_pte(vs_leaf_host, (guest >> 12) << 10 | 0xD7)
    root_entry = (vs_middle_guest >> 12) << 10 | 1
    write_pte(vs_root_host + 8, (1 << 61) | root_entry)
    pc = execute("vs-pbmt-nonleaf", HLV_W)
    check("vs-pbmt-nonleaf", [state.pc[0], state.mcause[0]], [0x80FF0000, 13])
    write_pte(vs_root_host + 8, root_entry)
    write_csr(MENVCFG, 0)
    check("henvcfg-pbmte-machine-revoked", read_csr(HENVCFG)[0] & pbmte, 0)
    write_pte(vs_leaf_host, (1 << 61) | (guest >> 12) << 10 | 0xD7)
    pc = execute("vs-pbmt-machine-disabled", HLV_W)
    check("vs-pbmt-machine-disabled", [state.pc[0], state.mcause[0]],
          [0x80FF0000, 13])
    write_pte(vs_leaf_host, (guest >> 12) << 10 | 0xD7)
    write_csr(MENVCFG, pbmte)
    write_csr(HENVCFG, pbmte)
    state.gpr[1] = guest_virtual + 1
    for vs_type, g_type, cause in ((0, 2, 5), (1, 2, 4), (2, 1, 5)):
        write_pte(vs_leaf_host, (vs_type << 61) | (guest >> 12) << 10 | 0xD7)
        write_pte(leaf, (g_type << 61) | (second >> 12) << 10 | 0xDF)
        pc = execute(f"pbmt-combine-vs{vs_type}-g{g_type}", HLV_W)
        check(f"pbmt-combine-vs{vs_type}-g{g_type}",
              [state.pc[0], state.mcause[0], state.mtval[0]],
              [0x80FF0000, cause, guest_virtual + 1])
    # Faults report the second page, misaligned exceptions the access address.
    write_pte(vs_leaf_host, (guest >> 12) << 10 | 0xD7)
    write_pte(leaf, (second >> 12) << 10 | 0xDF)
    write_pte(leaf + 8, (third >> 12) << 10 | 0xDF)
    state.gpr[1] = guest_virtual + 0xFFE
    for pbmt, cause, offset in ((1, 4, 0xFFE), (2, 5, 0x1000)):
        write_pte(vs_leaf_host + 8,
                  (pbmt << 61) | ((guest + 0x1000) >> 12) << 10 | 0xD7)
        for name, opcode, store in (("hlv", HLV_W, 0), ("hsv", HSV_W, 2)):
            pc = execute(f"pbmt-{pbmt}-{name}-cross-page", opcode)
            check(f"pbmt-{pbmt}-{name}-cross-page",
                  [state.pc[0], state.mcause[0], state.mtval[0]],
                  [0x80FF0000, cause + store, guest_virtual + offset])
    write_pte(vs_leaf_host + 8, 0)
    write_pte(leaf + 8, 0)
    state.gpr[1] = guest_virtual
    write_pte(leaf, (0x02000000 >> 12) << 10 | 0xDF)
    pc = execute("two-stage-mmio-hlv", HLV_W)
    check("two-stage-mmio-hlv", [state.pc[0], state.gpr[3]], [pc + 4, 0])
    write_pte(vs_leaf_host, (guest >> 12) << 10 | 0xDF)
    pc = execute("two-stage-mmio-hlvx", HLVX_WU)
    check("two-stage-mmio-hlvx", [state.pc[0], state.mcause[0]],
          [0x80FF0000, 5])
    write_pte(vs_leaf_host, (guest >> 12) << 10 | 0xD7)
    write_pte(leaf, (second >> 12) << 10 | 0xDF)
    write_csr(HENVCFG, 0)
    write_csr(MENVCFG, 0)
    if args.pointer_mask:
        tagged = (0x55 << 57) | guest_virtual
        state.gpr[1] = tagged
        write_csr(SENVCFG, 2 << 32)
        pc = execute("pmm-vu-hlv-s", HLV_W, 1)
        check("pmm-vu-hlv-s", [state.pc[0], state.gpr[3]],
              [pc + 4, 0x13572468])
        state.gpr[2] = 0x24681357
        pc = execute("pmm-vu-hsv-s", HSV_W, 1)
        check("pmm-vu-hsv-s", [state.pc[0],
                                int.from_bytes(reference.read(second, 4), "little")],
              [pc + 4, 0x24681357])
        reference.write(second, (0x13572468).to_bytes(4, "little"))
        saved_mstatus = state.mstatus[0]
        state.mstatus[0] = ((saved_mstatus & ~((3 << 11) | (1 << 17) | (1 << 39))) |
                            (1 << 17) | (1 << 39))
        pc = execute("pmm-mprv-vu-load", 0x0000A183)
        check("pmm-mprv-vu-load", [state.pc[0], state.gpr[3]],
              [pc + 4, 0x13572468])
        state.mstatus[0] = saved_mstatus
        write_csr(SENVCFG, 0)
        write_csr(HSTATUS, (1 << 8))
        write_csr(VSSTATUS, 1 << 18)
        write_csr(HENVCFG, 2 << 32)
        saved_mstatus = state.mstatus[0]
        state.mstatus[0] = ((saved_mstatus & ~((3 << 11) | (1 << 17) | (1 << 39))) |
                            (1 << 17) | (1 << 39) | (1 << 11))
        pc = execute("pmm-mprv-vs-load", 0x0000A183)
        check("pmm-mprv-vs-load", [state.pc[0], state.gpr[3]],
              [pc + 4, 0x13572468])
        state.mstatus[0] = saved_mstatus
        pc = execute("pmm-vs-hlv", HLV_W, 1)
        check("pmm-vs-hlv", [state.pc[0], state.gpr[3]], [pc + 4, 0x13572468])
        state.gpr[1] = tagged + 0x1000
        pc = execute("pmm-vs-fault-address", HLV_W, 1)
        check("pmm-vs-fault-address",
              [state.pc[0], state.mcause[0], state.mtval[0]],
              [0x80FF0000, 13, guest_virtual + 0x1000])
        state.gpr[1] = tagged
        write_csr(HENVCFG, 0)
        write_csr(SENVCFG, 2 << 32)
        pc = execute("pmm-vs-ignores-senvcfg", HLV_W, 1)
        check("pmm-vs-ignores-senvcfg", [state.pc[0], state.mcause[0], state.mtval[0]],
              [0x80FF0000, 13, tagged])
        write_csr(HENVCFG, 3 << 32)
        state.gpr[1] = (0xABCD << 48) | guest_virtual
        pc = execute("pmm-vs-pmlen16", HLV_W, 1)
        check("pmm-vs-pmlen16", [state.pc[0], state.gpr[3]],
              [pc + 4, 0x13572468])
        state.gpr[1] = tagged
        pc = execute("pmm-hlvx-exempt", HLVX_WU, 1)
        check("pmm-hlvx-exempt", [state.pc[0], state.mcause[0], state.mtval[0]],
              [0x80FF0000, 13, tagged])
        state.mstatus[0] |= 1 << 19
        pc = execute("pmm-mxr-exempt", HLV_W, 1)
        check("pmm-mxr-exempt", [state.pc[0], state.mcause[0], state.mtval[0]],
              [0x80FF0000, 13, tagged])
        state.mstatus[0] &= ~(1 << 19)
        write_csr(HSTATUS, (2 << 48) | (1 << 9))
        write_csr(SENVCFG, 0)
        pc = execute("pmm-vu-hupmm-u", HLV_W, 0)
        check("pmm-vu-hupmm-u", [state.pc[0], state.gpr[3]],
              [pc + 4, 0x13572468])
        write_csr(HSTATUS, 1 << 9)
        write_csr(SENVCFG, 2 << 32)
        pc = execute("pmm-vu-ignores-senvcfg-u", HLV_W, 0)
        check("pmm-vu-ignores-senvcfg-u",
              [state.pc[0], state.mcause[0], state.mtval[0]],
              [0x80FF0000, 13, tagged])
        write_csr(SENVCFG, 0)
        write_csr(HENVCFG, 0)
        write_csr(HSTATUS, 0)
        write_csr(VSSTATUS, 0)
        state.gpr[1] = guest_virtual
    write_pte(vs_leaf_host, (guest >> 12) << 10 | 0xD9)
    pc = execute("two-stage-hlvx", HLVX_WU)
    check("two-stage-hlvx", [state.pc[0], state.gpr[3]], [pc + 4, 0x13572468])
    write_pte(leaf, (second >> 12) << 10 | 0xD7)
    pc = execute("two-stage-hlvx-g-stage-no-execute", HLVX_WU)
    check("two-stage-hlvx-g-stage-no-execute",
          [state.pc[0], state.mcause[0], state.mtval[0], read_csr(MTVAL2)[0]],
          [0x80FF0000, 21, guest_virtual, guest >> 2])
    write_pte(leaf, (second >> 12) << 10 | 0xD9)
    pc = execute("two-stage-hlvx-both-execute-only", HLVX_WU)
    check("two-stage-hlvx-both-execute-only", [state.pc[0], state.gpr[3]],
          [pc + 4, 0x13572468])
    write_pte(leaf, (second >> 12) << 10 | 0xDF)
    pc = execute("vs-execute-only-fault", HLV_W)
    check("vs-execute-only-fault", [state.pc[0], state.mcause[0],
                                    state.mtval[0], read_csr(MTVAL2)[0]],
          [0x80FF0000, 13, guest_virtual, 0])
    write_pte(vs_leaf_host, (guest >> 12) << 10 | 0xD7)

    write_csr(HSTATUS, 1 << 8)
    pc = execute("spvp-supervisor-user-page", HLV_W)
    check("spvp-supervisor-user-page", [state.pc[0], state.mcause[0]],
          [0x80FF0000, 13])
    write_csr(VSSTATUS, 1 << 18)
    pc = execute("spvp-sum-load", HLV_W)
    check("spvp-sum-load", [state.pc[0], state.gpr[3]], [pc + 4, 0x13572468])
    write_pte(vs_leaf_host, (guest >> 12) << 10 | 0xC7)
    write_csr(VSSTATUS, 0)
    pc = execute("spvp-supervisor-page", HLV_W)
    check("spvp-supervisor-page", [state.pc[0], state.gpr[3]],
          [pc + 4, 0x13572468])
    write_pte(vs_leaf_host, (guest >> 12) << 10 | 0xD9)
    write_csr(HSTATUS, 0)
    write_csr(VSSTATUS, 1 << 19)
    pc = execute("vs-mxr-execute-only", HLV_W)
    check("vs-mxr-execute-only", [state.pc[0], state.gpr[3]],
          [pc + 4, 0x13572468])
    write_csr(VSSTATUS, 0)
    write_pte(vs_leaf_host, (guest >> 12) << 10 | 0xD7)

    write_pte(leaf, (second >> 12) << 10 | 0xD9)
    write_csr(VSSTATUS, 1 << 19)
    pc = execute("vs-mxr-does-not-override-g-stage", HLV_W)
    check("vs-mxr-does-not-override-g-stage",
          [state.pc[0], state.mcause[0], state.mtval[0], read_csr(MTVAL2)[0]],
          [0x80FF0000, 21, guest_virtual, guest >> 2])
    state.mstatus[0] |= 1 << 19
    pc = execute("hs-mxr-overrides-g-stage", HLV_W)
    check("hs-mxr-overrides-g-stage", [state.pc[0], state.gpr[3]],
          [pc + 4, 0x13572468])
    write_pte(middle + ((vs_root_guest >> 21) & 0x1FF) * 8,
              (vs_root_host >> 12) << 10 | 0xD9)
    pc = execute("hs-mxr-does-not-override-implicit-ptw", HLV_W)
    check("hs-mxr-does-not-override-implicit-ptw",
          [state.pc[0], state.mcause[0], state.mtval[0],
           read_csr(MTVAL2)[0], read_csr(MTINST)[0]],
          [0x80FF0000, 21, guest_virtual, (vs_root_guest + 8) >> 2, 0x3000])
    state.mstatus[0] &= ~(1 << 19)
    write_csr(VSSTATUS, 0)
    write_pte(middle + ((vs_root_guest >> 21) & 0x1FF) * 8,
              (vs_root_host >> 12) << 10 | 0xDF)
    write_pte(leaf, (second >> 12) << 10 | 0xDF)

    write_pte(vs_leaf_host, 0)
    pc = execute("vs-page-fault", HLV_W)
    check("vs-page-fault", [state.pc[0], state.mcause[0], state.mtval[0]],
          [0x80FF0000, 13, guest_virtual])
    write_pte(vs_leaf_host, (guest >> 12) << 10 | 0xD7)
    write_pte(middle + ((vs_root_guest >> 21) & 0x1FF) * 8, 0)
    pc = execute("vs-ptw-guest-fault", HLV_W)
    check("vs-ptw-guest-fault", [state.pc[0], state.mcause[0], state.mtval[0],
                                 read_csr(MTVAL2)[0], read_csr(MTINST)[0]],
          [0x80FF0000, 21, guest_virtual, (vs_root_guest + 8) >> 2, 0x3000])
    state.medeleg[0] = 1 << 21
    pc = execute("vs-ptw-delegated-fault", HLV_W, 1)
    check("vs-ptw-delegated-fault",
          [state.pc[0], state.scause[0], state.stval[0], read_csr(HTVAL)[0],
           read_csr(HTINST)[0], read_csr(HSTATUS)[0] & (1 << 6)],
          [0x80FE0000, 21, guest_virtual, (vs_root_guest + 8) >> 2,
           0x3000, 1 << 6])
    state.medeleg[0] = 0
    write_pte(middle + ((vs_root_guest >> 21) & 0x1FF) * 8,
              (vs_root_host >> 12) << 10 | 0xDF)
    write_pte(leaf, 0)
    pc = execute("two-stage-data-guest-fault", HLV_W)
    check("two-stage-data-guest-fault", [state.pc[0], state.mcause[0],
                                          read_csr(MTVAL2)[0], read_csr(MTINST)[0]],
          [0x80FF0000, 21, guest >> 2, 0])
    write_pte(leaf, (second >> 12) << 10 | 0xDF)

    write_csr(HSTATUS, 1 << 9)
    pc = execute("hu-u-mode-load", HLV_W, 0)
    check("hu-u-mode-load", [state.pc[0], state.gpr[3]], [pc + 4, 0x13572468])
    write_csr(HSTATUS, 0)
    pc = execute("hu-disabled-illegal", HLV_W, 0)
    check("hu-disabled-illegal", [state.pc[0], state.mcause[0]],
          [0x80FF0000, 2])
    write_csr(VSATP, 0)
    state.gpr[1] = guest

    state.mstatus[0] |= 1 << 20
    pc = write_csr(HGATP, 0, 1)
    check("tvm-hgatp", [state.mcause[0], state.mepc[0]], [2, pc])
    pc = execute("tvm-hfence", HFENCE_GVMA, 1)
    check("tvm-hfence", [state.mcause[0], state.mepc[0]], [2, pc])
    for name, opcode in (("hfence", HFENCE_VVMA), ("hinval", HINVAL_VVMA)):
        pc = execute(f"tvm-{name}-vvma", opcode, 1)
        check(f"tvm-{name}-vvma", state.pc[0], pc + 4)
    pc = execute("u-hlv", HLV_W, 0)
    check("u-hlv", [state.mcause[0], state.mepc[0]], [2, pc])
