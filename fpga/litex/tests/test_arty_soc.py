"""Elaborate the Arty board without a toolchain, bitstream or hardware."""
import os
from pathlib import Path
import sys
import unittest
from unittest.mock import patch

from migen.fhdl.tools import list_targets

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from arty_a7_t100 import RaptorArtySoC
from raptor_board import Raptor


class ArtySoCTest(unittest.TestCase):
    @patch.dict(os.environ, RAPT_CONFIG="small", RAPT_PACK_VFLAGS="")
    @patch.object(Raptor, "add_sources")
    def test_ddr_and_bram(self, _add_sources):
        for bits in (32, 64):
            for ddr in (True, False):
                with self.subTest(bits=bits, ddr=ddr):
                    size = 0x10000000 if ddr else 0x20000
                    soc = RaptorArtySoC(cpu_variant=f"linux{bits}", with_litedram=ddr,
                                        with_ethernet=True, sys_clk_freq=20_000_000)
                    soc.finalize()
                    self.assertEqual(soc.cpu.data_width, bits)
                    self.assertEqual(soc.cpu.pmem_size, size)
                    self.assertEqual(soc.bus.regions["main_ram"].size, size)
                    self.assertEqual(soc.bus.regions["ethmac"].origin, 0x18000000)
                    self.assertEqual(soc.constants["CONFIG_CPU_CLOCK_FREQUENCY"], 20_000_000)
                    flags = os.environ["RAPT_PACK_VFLAGS"].split()
                    self.assertIn("-DRAPT_CORE_CLOCK_MHZ=20", flags)
                    self.assertIn("-DRAPT_MTIME_FREQ_MHZ=20", flags)
                    self.assertEqual(soc.sys_clk_freq, 80_000_000)
                    self.assertIn("o_jtag_tdo", soc.cpu.cpu_params)
                    # Undriven, it makes the CRC checker accept every frame.
                    self.assertIn(soc.ethphy.source.last_be,
                                  list_targets(soc.get_fragment().comb))

    def test_reject_invalid_clock_and_memory(self):
        for kwargs in (dict(sys_clk_freq=80_000_000), dict(litedram_size=0x40000000),
                       dict(integrated_main_ram_size=0x20000),
                       dict(with_litedram=False, integrated_main_ram_size=0x30000)):
            with self.subTest(kwargs=kwargs), self.assertRaises(ValueError):
                RaptorArtySoC(**kwargs)


if __name__ == "__main__":
    unittest.main()
