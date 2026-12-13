"""Shared constants and execution helpers for NEMU H/G-stage ISA checks."""

EXTENSION = 1 << 10
SVNAPOT = 1 << 0
SSNPM = 1 << 3
VECTOR = 1 << 6
HGATP = 0x680
HSTATUS = 0x600
HEDELEG = 0x602
HIDELEG = 0x603
HIE = 0x604
HTIMEDELTA = 0x605
HCOUNTEREN = 0x606
HGEIE = 0x607
HENVCFG = 0x60A
HGEIP = 0xE12
HIP = 0x644
HVIP = 0x645
MENVCFG = 0x30A
MIDELEG = 0x303
MIE = 0x304
MCOUNTEREN = 0x306
SCOUNTEREN = 0x106
MCAUSE = 0x342
MIP = 0x344
TIME = 0xC01
SENVCFG = 0x10A
HTVAL = 0x643
HTINST = 0x64A
MTVAL2 = 0x34B
MTINST = 0x34A
VSSTATUS = 0x200
VSIE = 0x204
VSTVEC = 0x205
SSTATUS = 0x100
VSEPC = 0x241
VSCAUSE = 0x242
VSIP = 0x244
VSTIMECMP = 0x24D
VSATP = 0x280
HLV_W = 0x68004073 | (1 << 15) | (3 << 7)
HLVX_HU = 0x64304073 | (1 << 15) | (3 << 7)
HLVX_WU = 0x68304073 | (1 << 15) | (3 << 7)
HSV_W = 0x6A004073 | (2 << 20) | (1 << 15)
HFENCE_GVMA = 0x62000073
HINVAL_GVMA = 0x66000073
HFENCE_VVMA = 0x22000073
HINVAL_VVMA = 0x26000073
CBO_CLEAN = 0x0010A00F
CBO_ZERO = 0x0040A00F

ROOT = 0x82000000
MIDDLE = 0x82004000
LEAF = 0x82005000
GUEST = 0x41000000
FIRST = 0x81000000
SECOND = 0x81001000
THIRD = 0x81002000
GUEST_VIRTUAL = 0x40000000
VS_ROOT_GUEST = 0x43000000
VS_MIDDLE_GUEST = 0x43001000
VS_LEAF_GUEST = 0x43002000
VS_ROOT_HOST = 0x84000000
VS_MIDDLE_HOST = 0x84001000
VS_LEAF_HOST = 0x84002000
TIME_READ = (TIME << 20) | (2 << 12) | (12 << 7) | 0x73


class HGStageContext:
    """Shared state and helper operations for H/G-stage check modules."""

    def __init__(self, library, reference, args, rows):
        self.library = library
        self.reference = reference
        self.state = reference.state
        self.args = args
        self.rows = rows

    def check(self, name, actual, expected):
        self.rows.append(dict(name=name, actual=actual, expected=expected,
                              passed=actual == expected))

    def write_csr(self, csr, value, privilege=3):
        self.state.priv[0] = bytes([privilege])
        self.state.gpr[4] = value & self.reference.mask
        return self.reference.run([(csr << 20) | (4 << 15) | (1 << 12) | 0x73])

    def read_csr(self, csr, privilege=3):
        self.state.priv[0] = bytes([privilege])
        pc = self.reference.run([(csr << 20) | (2 << 12) | (3 << 7) | 0x73])
        return self.state.gpr[3], pc

    def execute(self, name, opcode, privilege=3):
        self.state.priv[0] = bytes([privilege])
        return self.reference.run([opcode])

    def write_pte(self, address, value):
        self.reference.write(address, value.to_bytes(8, "little"))

    def run_guest_cmo(self, name, supervisor=False):
        self.state.mstatus[0] &= ~(3 << 11)
        self.state.mstatus[0] |= (1 << 39) | ((1 << 11) if supervisor else 0)
        self.state.mepc[0] = GUEST_VIRTUAL
        self.execute(f"{name}-enter", 0x30200073)
        self.reference.lib.difftest_exec(1)
