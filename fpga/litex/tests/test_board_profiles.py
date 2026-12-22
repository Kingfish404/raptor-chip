"""Check Make options against all board CLIs without building or probing hardware."""
from pathlib import Path
import shlex
import subprocess
import sys
import tempfile
import unittest


LITEX = Path(__file__).resolve().parents[1]
BOARDS = ("arty_a7_t100", "tang_mega_138k_pro", "mlk_cu07_ku15p", "mlk_cu08_ku15p",
          "rk_xcku5p_f", "alinx_axau15", "xilinx_vcu118")


class BoardProfileTest(unittest.TestCase):
    def profile(self, board, bits, *overrides):
        with tempfile.TemporaryDirectory() as build:
            result = subprocess.run(
                ["make", "-s", "--no-print-directory", "-f", "Makefile", "-f", "-",
                 "fpga-profile-test", "FPGA_AUTO_DETECT=0", f"FPGA_BOARD={board}",
                 f"VARIANT=linux{bits}", f"BUILD_DIR={build}", *overrides],
                cwd=LITEX, capture_output=True, text=True,
                input="fpga-profile-test:\n\t@echo '$(LINUX_MMU) $(_FPGA_FLAGS)'\n",
            )
        self.assertEqual(result.returncode, 0, result.stderr)
        mmu, *flags = shlex.split(result.stdout.splitlines()[-1])
        self.assertEqual(mmu, "sv48" if bits == 64 else "sv32")
        return flags

    def test_make_options_match_board_parsers(self):
        for board in BOARDS:
            help_text = subprocess.check_output([sys.executable, f"{board}.py", "--help"],
                                                cwd=LITEX, text=True)
            for bits in (32, 64):
                with self.subTest(board=board, bits=bits):
                    flags = self.profile(board, bits)
                    self.assertIn(f"--cpu-variant=linux{bits}", flags)
                    self.assertEqual(any(f.startswith("--vivado-") for f in flags),
                                     board != "tang_mega_138k_pro")
                    for flag in flags:
                        self.assertIn(flag.partition("=")[0], help_text)

    def test_pma_requires_power_of_two_hardware(self):
        result = subprocess.run(
            [sys.executable, "scripts/check_ram_profile.py", "--hardware=0x18000000",
             "--linux=0x10000000", "--xlen=64"], cwd=LITEX, capture_output=True, text=True,
        )
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("power of two", result.stderr)

    def test_onboard_ethernet(self):
        for board, speed in (("rk_xcku5p_f", 1000), ("arty_a7_t100", 100)):
            with self.subTest(board=board):
                flags = self.profile(board, 64, "WITH_ETHERNET=1")
                self.assertIn("--with-ethernet", flags)
                self.assertIn(f"--eth-speed={speed}", flags)
                self.assertFalse(any(f.startswith("--fmc-slot") for f in flags))
