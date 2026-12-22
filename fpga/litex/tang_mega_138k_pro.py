#!/usr/bin/env python3

from raptor_board import board_defaults, parse_board_args

from migen import *
from migen.genlib.resetsync import AsyncResetSynchronizer

from litex.gen import *
from litex.build.parser import LiteXArgumentParser
from litex.soc.cores.clock.gowin_gw5a import GW5APLL
from litex.soc.cores.led import LedChaser
from litex.soc.integration.builder import Builder
from litex.soc.integration.soc_core import SoCCore

from litex_boards.platforms import sipeed_tang_mega_138k_pro


DEFAULT_FPGA_SYS_CLK = int(10e6)
DEFAULT_FPGA_SYNTH_MAXFAN = 24
DEFAULT_FPGA_ROUTE_MAXFAN = 8


class Platform(sipeed_tang_mega_138k_pro.Platform):
    def __init__(
        self,
        toolchain="gowin",
        synth_maxfan=DEFAULT_FPGA_SYNTH_MAXFAN,
        route_maxfan=DEFAULT_FPGA_ROUTE_MAXFAN,
    ):
        super().__init__(toolchain=toolchain)
        self.name = "sipeed_tang_mega_138k_pro"
        # NOTE: Tang Mega 138K Pro uses the GW5AST-LV138FPG676AES package; the
        # 138C variant override that works on the non-Pro PBGA484 part is
        # rejected by gw_sh `set_device` here. Keep the platform default
        # (GW5AST-138B). PnR density on the Pro must be addressed via
        # design-side levers (see docs/uarch.md).
        # Gowin's Tcl frontend accepts `verilog_std=sysv2017`; without it, the
        # default LiteX flow falls back to Verilog 2001 and rejects the
        # SystemVerilog packages/packed structs in rapt_pack.sv.
        self.toolchain.options["verilog_std"] = "sysv2017"
        # Gowin was auto-promoting several ordinary high-fanout control/data
        # nets onto PRIMARY/LW clock resources, which exhausted clock routing
        # and produced PR0004 unrouted nets during PnR. Tighten the fanout
        # guidance so replication happens earlier and these nets stay off the
        # scarce global clock network.
        # NOTE: Gowin V1.9.x exposes no `globalclkmaxnum`-style cap (verified
        # against the IDE option catalog under data/options); the only fanout
        # knobs are -maxfan and -route_maxfan. Address PRIMARY exhaustion via
        # design-side levers (e.g. with_led_chaser=False, smaller ROB/RS/BTB)
        # rather than synthesis options.
        self.toolchain.options["maxfan"] = int(synth_maxfan)
        self.toolchain.options["route_maxfan"] = int(route_maxfan)
        self.toolchain.options["print_all_synthesis_warning"] = 1
        self.toolchain.options["show_all_warn"] = 1


class _CRG(LiteXModule):
    def __init__(self, platform, sys_clk_freq):
        self.rst = Signal()
        self.cd_sys = ClockDomain()
        self.cd_por = ClockDomain()

        clk50 = platform.request("clk50")

        por_count = Signal(16, reset=2**16 - 1)
        por_done = Signal()
        self.comb += [
            self.cd_por.clk.eq(clk50),
            por_done.eq(por_count == 0),
        ]
        self.sync.por += If(~por_done, por_count.eq(por_count - 1))

        self.pll = pll = GW5APLL(devicename=platform.devicename, device=platform.device)
        self.comb += pll.reset.eq(~por_done | self.rst)
        pll.register_clkin(clk50, 50e6)
        pll.create_clkout(self.cd_sys, sys_clk_freq, with_reset=False)

        self.specials += AsyncResetSynchronizer(self.cd_sys, ~pll.locked)

        platform.toolchain.additional_cst_commands.append('INS_LOC "PLL" PLL_R[0]')


class RaptorTangMega138KSoC(SoCCore):
    def __init__(
        self,
        sys_clk_freq=DEFAULT_FPGA_SYS_CLK,
        synth_maxfan=DEFAULT_FPGA_SYNTH_MAXFAN,
        route_maxfan=DEFAULT_FPGA_ROUTE_MAXFAN,
        with_led_chaser=False,
        **kwargs,
    ):
        platform = Platform(
            toolchain="gowin",
            synth_maxfan=synth_maxfan,
            route_maxfan=route_maxfan,
        )

        board_defaults(kwargs, "Raptor LiteX SoC on Tang Mega 138K Pro", uart_fifo_depth=64)
        SoCCore.__init__(self, platform, sys_clk_freq, **kwargs)
        self.cpu.pmem_size = kwargs["integrated_main_ram_size"] or None
        self.add_config("BIOS_NO_BOOT")

        self.crg = _CRG(platform, sys_clk_freq)

        if with_led_chaser:
            # Pro platform exposes active-low LEDs as `led_n`. Off by default
            # because the chaser eats CLS and adds clock-fanout pressure on
            # an already-dense Pro PnR (PRIMARY 100%). Enable explicitly via
            # `--with-led-chaser` (Make: `WITH_LED_CHASER=1`).
            self.leds = LedChaser(
                pads=platform.request_all("led_n"),
                sys_clk_freq=sys_clk_freq,
            )


def main():
    parser = LiteXArgumentParser(
        platform=Platform,
        description="Raptor LiteX SoC on Tang Mega 138K Pro.",
    )
    parser.add_target_argument(
        "--sys-clk-freq",
        default=DEFAULT_FPGA_SYS_CLK,
        type=float,
        help="System clock frequency.",
    )
    parser.add_target_argument(
        "--synth-maxfan",
        default=DEFAULT_FPGA_SYNTH_MAXFAN,
        type=int,
        help="Gowin synthesis maxfan guideline for Tang Mega routing relief.",
    )
    parser.add_target_argument(
        "--route-maxfan",
        default=DEFAULT_FPGA_ROUTE_MAXFAN,
        type=int,
        help="Gowin PnR route maxfan guideline for Tang Mega routing relief.",
    )
    parser.add_target_argument(
        "--with-led-chaser",
        action="store_true",
        help="Enable LedChaser (off by default on the Pro to relieve PnR density).",
    )
    args, soc_kwargs, builder_kwargs = parse_board_args(parser)
    soc = RaptorTangMega138KSoC(
        sys_clk_freq=int(args.sys_clk_freq),
        synth_maxfan=args.synth_maxfan,
        route_maxfan=args.route_maxfan,
        with_led_chaser=args.with_led_chaser,
        **soc_kwargs,
    )

    builder = Builder(soc, **builder_kwargs)

    if args.build:
        builder.build(build_name="sipeed_tang_mega_138k_pro", **parser.toolchain_argdict)


if __name__ == "__main__":
    main()
