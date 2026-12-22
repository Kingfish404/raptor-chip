"""Fixed-profile command expansion only; never invoke Vivado or the real submake."""
import pathlib
import shlex
import subprocess
import sys
import tempfile
import unittest


LITEX = pathlib.Path(__file__).resolve().parents[1]
sys.path.insert(0, str(LITEX / 'scripts'))
from netboot_flow import lock, matches_uart


class NetbootProfileTest(unittest.TestCase):
    def test_console_channel_is_board_specific(self):
        adapters = {
            "arty_a7_t100": ("Digilent_Digilent_USB_Device",),
            "mlk_cu08_ku15p": ("Xilinx_MiLianKe",),
            "rk_xcku5p_f": ("FTDI_FT2232H", "Xilinx_FT2232H"),
        }
        for board, products in adapters.items():
            for product in products:
                uart = f"usb-{product}_EXAMPLE-if01-port0"
                with self.subTest(board=board, product=product):
                    self.assertFalse(matches_uart(board, uart.replace("if01", "if00")))
                    self.assertEqual([b for b in adapters if matches_uart(b, uart)], [board])

    def test_onboard_ethernet_profiles(self):
        for board, mhz, speed in (("arty_a7_t100", 20, 100), ("rk_xcku5p_f", 50, 1000)):
            for bits in (32, 64):
                with self.subTest(board=board, bits=bits):
                    target = f"fpga-netboot-rv{bits}-info"
                    settings = self.expand(target, f"FPGA_BOARD={board}")[0][1]
                    self.assertEqual(settings["RAPT_CONFIG"], "small")
                    self.assertEqual(settings["SYS_CLK"], str(mhz * 1_000_000))
                    self.assertEqual(settings["ETH_SPEED"], str(speed))
                    self.assertEqual(settings["WITH_MIG"], str(int(board == "rk_xcku5p_f")))
                    self.assertEqual(settings["WITH_LITEDRAM"], str(int(board == "arty_a7_t100")))
                    self.assertEqual(settings["WITH_CM005_BRIDGE"], "0")

    def test_help_declarations(self):
        text = (LITEX / "Makefile").read_text()
        for xlen in (32, 64):
            for operation in ("build", "load", "info", "reports", "check", "bundle", "serve", "test", "console"):
                self.assertIn(f"fpga-netboot-rv{xlen}-{operation}: ## ", text)

    def test_removed_run_is_rejected_for_both_architectures(self):
        for bits in (32, 64):
            result = subprocess.run(['make', '-n', f'fpga-netboot-rv{bits}-run'],
                                    cwd=LITEX, text=True, capture_output=True)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn('Use only fpga-netboot targets', result.stderr)
            result = subprocess.run([sys.executable, str(LITEX / 'scripts/netboot_flow.py'),
                                     'run', '--xlen', str(bits), '--root', '/tmp/unused', '--'],
                                    text=True, capture_output=True)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn('invalid choice', result.stderr)

    def expand(self, target, *overrides, with_root=False):
        result = subprocess.run(
            ["make", "--no-print-directory", "-n", "MAKE=echo", target, *overrides],
            cwd=LITEX, text=True, capture_output=True, check=True,
        )
        calls = []
        for line in result.stdout.replace("\\\n", " ").splitlines():
            words = shlex.split(line)
            if len(words) > 2 and words[1].endswith("/scripts/netboot_flow.py"):
                split = words.index("--")
                settings = dict(w.split("=", 1) for w in words[split + 1:])
                if with_root:
                    settings['root'] = words[words.index('--root') + 1]
                    settings['state_root'] = words[words.index('--state-root') + 1]
                calls.append((words[2], settings))
        return calls

    def test_config_isolation(self):
        with tempfile.TemporaryDirectory(prefix='raptor-chip-netboot-', dir='/tmp') as tmp:
            for xlen in (32, 64):
                locks = []
                for config in ('default', 'small', 'middle', 'default-w3'):
                    overrides = (f'RAPT_CONFIG={config}', f'VARIANT=linux{xlen}',
                                 'FPGA_BOARD=mlk_cu08_ku15p')
                    settings = self.expand(f'fpga-netboot-rv{xlen}-build', *overrides,
                                           with_root=True)[0][1]
                    root = LITEX / 'build' / f'netboot-{config}'
                    self.assertEqual(settings['root'], str(root))
                    self.assertEqual(settings['RAPT_CONFIG'], config)
                    self.assertEqual(settings['FPGA_FLAVOR_SUFFIX'], f'{config}-no-ila')
                    self.assertEqual(settings['BUILD_DIR'], str(root / f'rv{xlen}/build'))
                    self.assertEqual(settings['FPGA_DIR'], str(root / f'rv{xlen}/soc'))
                    for operation in ('load', 'info', 'reports', 'check', 'bundle', 'serve', 'test', 'console'):
                        self.assertEqual(self.expand(f'fpga-netboot-rv{xlen}-{operation}',
                                                     *overrides, with_root=True)[0][1], settings)
                    locks.append(pathlib.Path(tmp) / root.name / f'rv{xlen}/netboot/workflow.lock')
                with lock(locks[0]), lock(locks[1]), lock(locks[2]):
                    with self.assertRaisesRegex(RuntimeError, 'Busy:'):
                        with lock(locks[0]):
                            pass

    def test_invalid_config(self):
        for config in ('', 'missing-preset', 'default small', '../default'):
            with self.subTest(config=config), self.assertRaises(subprocess.CalledProcessError):
                self.expand('fpga-netboot-rv64-build', f'RAPT_CONFIG={config}')

    def test_netboot_build_cannot_enable_autoboot(self):
        for bits in (32, 64):
            target = f'fpga-netboot-rv{bits}-build'
            for config in ('small', 'middle', 'default'):
                with self.subTest(bits=bits, config=config):
                    calls = self.expand(target, f'RAPT_CONFIG={config}')
                    self.assertEqual(len(calls), 1)
                    operation, settings = calls[0]
                    self.assertEqual(operation, 'build')
                    self.assertEqual(settings['BOOT_MODE'], 'bios')
                    self.assertEqual(settings['EXTRA_FLAGS'], '')
                    with self.assertRaises(subprocess.CalledProcessError) as error:
                        self.expand(target, f'RAPT_CONFIG={config}',
                                    'EXTRA_FLAGS=--sdcard-autoboot')
                    self.assertIn('conflicts with netboot', error.exception.stderr)

    def test_conflicting_fixed_settings_fail(self):
        for setting in ('FPGA_BOARD=xilinx_vcu118', 'BOARD=mlk_cu07_ku15p',
                        'VARIANT=linux32', 'VARIANT=', 'SYS_CLK=30000000',
                        'WITH_ETHERNET=0', 'BOOT_MODE=custom',
                        'VIVADO_SYNTH_DIRECTIVE=default',
                        'VIVADO_NO_TIMING_DRIVEN=1',
                        'VIVADO_SYS_SETUP_MARGIN_NS=1.0',
                        'VIVADO_SYS_FINAL_WNS_NS=0.3',
                        'RAPT_PACK_VFLAGS=-DRAPT_ROB_SIZE=8',
                        'RAPT_PACK_VFLAGS='):
            with self.subTest(setting=setting), self.assertRaises(subprocess.CalledProcessError) as error:
                self.expand('fpga-netboot-rv64-build', setting)
            self.assertIn('conflicts with netboot', error.exception.stderr)

    def test_cpu_forwarding_profile_is_explicit_and_fixed(self):
        for board, expected in (('mlk_cu08_ku15p', '1'), ('rk_xcku5p_f', '0')):
            settings = self.expand('fpga-netboot-rv64-info', f'FPGA_BOARD={board}')[0][1]
            self.assertEqual(settings['WITH_CM005_BRIDGE'], expected)
            wrong = '0' if expected == '1' else '1'
            with self.assertRaises(subprocess.CalledProcessError) as error:
                self.expand('fpga-netboot-rv64-info', f'FPGA_BOARD={board}',
                            f'WITH_CM005_BRIDGE={wrong}')
            self.assertIn('conflicts with netboot', error.exception.stderr)

    def test_custom_roots_isolate_presets_and_share_host_state(self):
        for config in ('default', 'small'):
            settings = self.expand('fpga-netboot-rv64-info', f'RAPT_CONFIG={config}',
                                   'NETBOOT_BUILD_ROOT=/tmp/netboot-custom',
                                   'CROSS=/opt/riscv/bin/riscv64-linux-gnu-',
                                   'VIVADO_JOBS=4', with_root=True)[0][1]
            self.assertEqual(settings['root'], f'/tmp/netboot-custom/{config}')
            self.assertEqual(settings['state_root'], str(LITEX / 'build/netboot-default'))
            self.assertEqual(settings['CROSS'], '/opt/riscv/bin/riscv64-linux-gnu-')
            self.assertEqual(settings['VIVADO_JOBS'], '4')

    def test_host_restore_independent_of_hardware_profile(self):
        self.assertEqual(self.expand('fpga-netboot-host-restore', 'RAPT_CONFIG=removed-preset',
                                     'VARIANT=linux32', 'FPGA_BOARD=removed-board'), [('host-restore', {})])

    def test_build_load_info_same_profile(self):
        for xlen in (32, 64):
            with self.subTest(xlen=xlen):
                prefix = f"fpga-netboot-rv{xlen}-"
                build = self.expand(prefix + "build")
                load = self.expand(prefix + "load")
                info = self.expand(prefix + "info")
                self.assertEqual([c[0] for c in load], ["load"])
                settings = build[0][1]
                self.assertEqual(build[0][0], "build")
                for _, args in load + info:
                    self.assertEqual(args, settings)
                for operation in ("check", "bundle", "serve", "test", "console"):
                    self.assertEqual(self.expand(prefix + operation)[0][1], settings)
                self.assertEqual(settings["VARIANT"], f"linux{xlen}")
                self.assertEqual(settings["WITH_ETHERNET"], "1")
                self.assertEqual(settings["EXTRA_FLAGS"], "")
                self.assertEqual(settings["VIVADO_ROUTE_DIRECTIVE"], "Explore")
                self.assertEqual(settings["VIVADO_SYS_SETUP_MARGIN_NS"], "0")
                self.assertEqual(settings["VIVADO_SYS_FINAL_WNS_NS"], "")
                self.assertEqual(settings["VIVADO_SYNTH_DIRECTIVE"],
                                 "RuntimeOptimized" if xlen == 64 else "default")
                self.assertEqual(settings["VIVADO_NO_TIMING_DRIVEN"], "0")
                self.assertEqual(settings["SYS_CLK"], "50000000")
                self.assertEqual(settings["RAPT_CONFIG"], "default")
                self.assertEqual(settings["RAPT_PACK_VFLAGS"],
                                 "-DRAPT_FETCH_RESPONSE_STAGE=0" if xlen == 64 else "")
                self.assertIn(f"/rv{xlen}/soc", settings["FPGA_DIR"])

    def test_paths_and_fixed_settings(self):
        calls = self.expand("fpga-netboot-rv32-build",
                            "NETBOOT_BUILD_ROOT=/tmp/netboot path",
                            "NETBOOT_PAYLOAD_RV32=/tmp/payload path/fw.bin",
                            "WITH_ETHERNET=1", "VIVADO=/opt/tool path/vivado")
        settings = calls[0][1]
        self.assertEqual(settings["WITH_ETHERNET"], "1")
        self.assertEqual(settings["FPGA_DIR"], "/tmp/netboot path/default/rv32/soc")
        self.assertEqual(settings["LINUX_IMG"], "/tmp/payload path/fw.bin")
        self.assertEqual(settings["VIVADO"], "/opt/tool path/vivado")

    def test_w4_l2_uses_the_same_rv64_timing_settings(self):
        settings = self.expand("fpga-netboot-rv64-info", "RAPT_CONFIG=default-w4-l2")[0][1]
        self.assertEqual(settings["VIVADO_SYNTH_DIRECTIVE"], "default")
        self.assertEqual(settings["VIVADO_NO_TIMING_DRIVEN"], "1")
        self.assertEqual(settings["VIVADO_SYS_SETUP_MARGIN_NS"], "1.0")
        self.assertEqual(settings["VIVADO_SYS_FINAL_WNS_NS"], "0.3")

    def test_w4_performance_profile_is_shared_by_all_operations(self):
        for xlen in (32, 64):
            with self.subTest(xlen=xlen):
                prefix = f"fpga-netboot-rv{xlen}-"
                settings = self.expand(prefix + "build", "RAPT_CONFIG=default-w4")[0][1]
                self.assertEqual(settings["RAPT_PACK_VFLAGS"],
                                 "-DRAPT_FETCH_RESPONSE_STAGE=0" if xlen == 64 else "")
                self.assertEqual(settings["VIVADO_SYNTH_DIRECTIVE"], "default")
                self.assertEqual(settings["VIVADO_NO_TIMING_DRIVEN"],
                                 "1" if xlen == 64 else "0")
                self.assertEqual(settings["VIVADO_SYS_SETUP_MARGIN_NS"],
                                 "1.0" if xlen == 64 else "0")
                self.assertEqual(settings["VIVADO_SYS_FINAL_WNS_NS"],
                                 "0.3" if xlen == 64 else "")
                self.assertEqual(settings["SYS_CLK"], "50000000")
                self.assertEqual(settings["RAPT_CONFIG"], "default-w4")
                for operation in ("load", "info", "check", "bundle", "serve", "test", "console"):
                    self.assertEqual(self.expand(prefix + operation,
                                                 "RAPT_CONFIG=default-w4")[0][1], settings)


if __name__ == "__main__":
    unittest.main()
