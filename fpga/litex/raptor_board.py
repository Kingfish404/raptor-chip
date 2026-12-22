"""Raptor CPU registration, board defaults and LiteX build options."""

from pathlib import Path
import sys

from litex.gen import LiteXModule
from litex.soc.cores.cpu import CPUS
from litex.soc.integration.export import get_csr_json
from litex.soc.interconnect import stream

sys.path.insert(0, str(Path(__file__).resolve().parent / "cores"))
from cpu.raptor.core import Raptor  # noqa: E402

CPUS[Raptor.name] = Raptor


def board_defaults(kwargs, ident, *, rom_size=0x8000, ram_size=0, uart_fifo_depth=None):
    """Apply common board defaults while preserving explicit LiteX settings."""
    kwargs["cpu_type"] = Raptor.name
    kwargs["bus_data_width"] = 64
    kwargs.setdefault("cpu_variant", "linux32")
    kwargs.setdefault("ident", ident)
    kwargs.setdefault("ident_version", True)
    kwargs.setdefault("uart_name", "serial")
    kwargs.setdefault("uart_baudrate", 115200)
    if uart_fifo_depth is not None:
        kwargs.setdefault("uart_fifo_depth", uart_fifo_depth)
    kwargs.setdefault("integrated_rom_size", rom_size)
    kwargs.setdefault("integrated_sram_size", 0x2000)
    kwargs.setdefault("integrated_main_ram_size", ram_size)
    # Report unmapped accesses as bus errors soon enough for BIOS recovery.
    kwargs.setdefault("bus_timeout", 4096)


def parse_board_args(parser):
    """Validate ROM selection before constructing the board or opening build outputs."""
    parser.add_target_argument("--boot-mode", choices=("bios", "custom"), default="bios",
                               help="Boot image source for the integrated ROM.")
    parser.set_defaults(cpu_type=Raptor.name, cpu_variant="linux32")
    args = parser.parse_args()
    soc = dict(parser.soc_argdict)
    builder = dict(parser.builder_argdict)
    initialized = bool(soc.get("integrated_rom_init"))
    if getattr(args, "export_ethernet_csr", None):
        if not args.with_ethernet:
            parser.error("--export-ethernet-csr requires --with-ethernet")
    elif args.boot_mode == "custom":
        if not initialized:
            parser.error("--boot-mode=custom requires --integrated-rom-init=<path>")
        builder["compile_software"] = False
    elif initialized:
        parser.error("--boot-mode=bios cannot be combined with --integrated-rom-init")
    elif not builder.get("compile_software", True):
        parser.error("--boot-mode=bios requires software compilation")
    return args, soc, builder


def export_ethernet_csr(soc, destination):
    """Export the finalized CSR layout used by the Linux DTB without building gateware."""
    soc.finalize()
    output = Path(destination)
    output.parent.mkdir(parents=True, exist_ok=True)
    output.write_text(get_csr_json(soc=soc, csr_regions=soc.csr_regions,
                                   constants=soc.constants, mem_regions=soc.mem_regions))


class AXIClockDomainCrossing(LiteXModule):
    def __init__(self, master, slave, cd_from="sys", cd_to="sys", depth=16):
        if cd_from == cd_to:
            self.comb += master.connect(slave)
            return

        aw_cdc = stream.ClockDomainCrossing(
            master.aw.description, cd_from, cd_to, depth=depth, buffered=True, with_common_rst=True
        )
        w_cdc = stream.ClockDomainCrossing(
            master.w.description, cd_from, cd_to, depth=depth, buffered=True, with_common_rst=True
        )
        b_cdc = stream.ClockDomainCrossing(
            master.b.description, cd_to, cd_from, depth=depth, buffered=True, with_common_rst=True
        )
        ar_cdc = stream.ClockDomainCrossing(
            master.ar.description, cd_from, cd_to, depth=depth, buffered=True, with_common_rst=True
        )
        r_cdc = stream.ClockDomainCrossing(
            master.r.description, cd_to, cd_from, depth=depth, buffered=True, with_common_rst=True
        )
        self.submodules += aw_cdc, w_cdc, b_cdc, ar_cdc, r_cdc
        self.comb += [
            master.aw.connect(aw_cdc.sink),
            aw_cdc.source.connect(slave.aw),
            master.w.connect(w_cdc.sink),
            w_cdc.source.connect(slave.w),
            slave.b.connect(b_cdc.sink),
            b_cdc.source.connect(master.b),
            master.ar.connect(ar_cdc.sink),
            ar_cdc.source.connect(slave.ar),
            slave.r.connect(r_cdc.sink),
            r_cdc.source.connect(master.r),
        ]


class AXIInitGate(LiteXModule):
    def __init__(self, master, slave, enable):
        self.comb += [
            master.aw.connect(slave.aw, omit={"valid", "ready"}),
            master.w.connect(slave.w, omit={"valid", "ready"}),
            master.ar.connect(slave.ar, omit={"valid", "ready"}),
            slave.b.connect(master.b),
            slave.r.connect(master.r),

            slave.aw.valid.eq(master.aw.valid & enable),
            master.aw.ready.eq(slave.aw.ready & enable),
            slave.w.valid.eq(master.w.valid & enable),
            master.w.ready.eq(slave.w.ready & enable),
            slave.ar.valid.eq(master.ar.valid & enable),
            master.ar.ready.eq(slave.ar.ready & enable),
        ]
