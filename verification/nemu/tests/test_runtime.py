"""Consolidated unit tests for verification/nemu/tests/test_runtime.py."""


from pathlib import Path
import copy
import importlib.util
import json
import os
import shutil
import signal
import subprocess
import sys
import tempfile
import time
import unittest
from lib.journal import END, HEADER, STATE, STATE_WORDS, VECTOR_FLAG, VECTOR_WORDS, read_events, write_events
from multihart.rva23 import corrupt_state
import struct
import hashlib
from multihart.distro import accepted, read_output
from distro_boot import SOURCES
from lib.journal import (ACCESS, ACCESS_KIND, BEGIN, COMPLETE, END, HEADER,
                          JournalError, LOCK, MEMORY, RECORD, STATE, STATE_WORDS,
                          UNLOCK, INTERRUPT, CLOCK, IO_REQUEST, PLIC_SOURCE, PLIC_BASE,
                          UART_RX, UART_IRQ, UART_TX, UART_BASE, check_journal)
from lib.net import NET_RX, NET_RX_RESULT
from lib.block import BLOCK_IMAGE, BLOCK_PAGE, BLOCK_MAX_IMAGE


# --- test_application.py ---
ROOT = Path(__file__).resolve().parents[3]


class CheckDispatcherTest(unittest.TestCase):
    def test_vector_aliases_keep_independent_command_lines(self):
        from isa.vector_units_rtl import UNITS
        spec = importlib.util.spec_from_file_location('nemu_checks', ROOT / 'verification/nemu/check.py')
        dispatcher = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(dispatcher)
        aliases = dispatcher.SUITES['isa.vector_units_rtl']
        self.assertEqual(set(aliases.values()), set(UNITS))
        for name in aliases:
            self.assertEqual(dispatcher.modules()[name], 'isa.vector_units_rtl')
            result = subprocess.run([sys.executable, str(ROOT / 'verification/nemu/check.py'), name, '--help'],
                                    capture_output=True, text=True, timeout=10, check=True)
            self.assertIn(name, result.stdout)
            self.assertIn('--reference', result.stdout)
            self.assertIn('--xlen', result.stdout)


class StandaloneBuildTest(unittest.TestCase):
    def test_detached_private_configuration_and_headless_dependencies(self):
        with tempfile.TemporaryDirectory() as temporary:
            directory = Path(temporary)
            source = directory / 'nemu'
            output = directory / 'output'
            source.mkdir()
            shutil.copy(ROOT / 'nemu/Makefile', source)
            shutil.copytree(ROOT / 'nemu/scripts', source / 'scripts')
            for name in ('src', 'include', 'configs', 'tools', 'Kconfig'):
                (source / name).symlink_to(ROOT / 'nemu' / name)
            (directory / 'Makefile').write_text('$(error parent Makefile was loaded)\n')
            sentinel = directory / 'sdl-invoked'
            sdl = directory / 'sdl-config'
            sdl.write_text(f'#!/bin/sh\ntouch "{sentinel}"\nexit 1\n')
            sdl.chmod(0o755)
            environment = dict(os.environ)
            environment.pop('NEMU_HOME', None)
            original_config = (ROOT / 'nemu/.config').read_bytes() if (ROOT / 'nemu/.config').exists() else None
            command = ['make', '-C', str(source), 'O=' + str(output), 'SDL_CONFIG=' + str(sdl)]

            def run(*arguments, success=True):
                result = subprocess.run([*command, *arguments], env=environment,
                                        text=True, capture_output=True, timeout=120)
                if success:
                    self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                else:
                    self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
                return result

            run('riscv64_ref_defconfig')
            self.assertIn('CONFIG_RV64=y', (output / '.config').read_text())
            self.assertTrue((output / 'include/generated/autoconf.h').is_file())
            self.assertTrue((output / 'tools/fixdep/build/fixdep').is_file())
            # Reconfigure a pre-Sv48 checkout without changing the active build.
            config = (output / '.config').read_text()
            self.assertIn('CONFIG_RV_PC_BITS=49', config)
            legacy = directory / 'legacy.config'
            legacy.write_text(config.replace('CONFIG_RV_PC_BITS=49', 'CONFIG_RV_PC_BITS=40'))
            subprocess.run([output / 'tools/kconfig/build/conf', '--olddefconfig', 'Kconfig'],
                           cwd=source, env=dict(environment, KCONFIG_CONFIG=str(legacy)),
                           check=True, capture_output=True, timeout=30)
            self.assertIn('CONFIG_RV_PC_BITS=64', legacy.read_text())
            result = run('-n', 'app')
            self.assertNotIn('-lSDL', result.stdout)
            self.assertFalse(sentinel.exists())
            run('riscv64_defconfig')
            self.assertIn('O=DIR', run('help').stdout)
            run('riscv32_ref_defconfig')
            self.assertFalse(sentinel.exists())
            self.assertIn('# CONFIG_RV64 is not set', (output / '.config').read_text())
            self.assertIn('O=DIR', run('help').stdout)
            run('O=' + str(source), 'help', success=False)
            run('reference', success=False)
            run('distclean')
            self.assertFalse((output / '.config').exists())
            self.assertFalse((output / 'include/generated').exists())
            current_config = (ROOT / 'nemu/.config').read_bytes() if (ROOT / 'nemu/.config').exists() else None
            self.assertEqual(original_config, current_config)
            self.assertFalse((source / '.config').exists())
            self.assertTrue((source / 'src/nemu-main.c').is_file())

    def test_output_refuses_existing_unrelated_source_directory(self):
        with tempfile.TemporaryDirectory() as temporary:
            directory = Path(temporary)
            (directory / 'src').mkdir()
            sentinel = directory / 'src/keep'
            sentinel.write_text('keep')
            environment = dict(os.environ)
            environment.pop('NEMU_HOME', None)
            result = subprocess.run(['make', '-C', str(ROOT / 'nemu'), 'O=' + str(directory), 'help'],
                                    env=environment, text=True, capture_output=True, timeout=30)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn('Refusing to replace', result.stderr)
            self.assertEqual(sentinel.read_text(), 'keep')


class InstallLayoutTest(unittest.TestCase):
    def test_native_reference_staging_and_configuration_guards(self):
        with tempfile.TemporaryDirectory() as temporary:
            directory = Path(temporary)
            source = directory / 'build'
            source.mkdir()
            (source / '.config').write_text('test build configuration\n')
            (source / 'include/generated').mkdir(parents=True)
            (source / 'include/generated/autoconf.h').write_text('#define CONFIG_RV64 1\n')
            binary = source / 'binary'
            binary.write_text('test binary\n')
            staging = directory / 'staged files'
            prefix = staging / 'opt/nemu'
            command = ['make', '-f', str(ROOT / 'nemu/scripts/install.mk'), 'install',
                       'NEMU_HOME=' + str(ROOT / 'nemu'), 'BINARY=' + str(binary),
                       'NAME=riscv64-nemu-interpreter', 'PREFIX=/opt/nemu', 'DESTDIR=' + str(staging)]

            def install(*options, success=True):
                result = subprocess.run([*command, *options], cwd=source, capture_output=True,
                                        text=True, timeout=30)
                self.assertEqual(result.returncode == 0, success, result.stdout + result.stderr)
                return result

            install('CONFIG_TARGET_NATIVE_ELF=y')
            executable = prefix / 'libexec/nemu/riscv64-nemu-interpreter'
            self.assertEqual(executable.read_text(), binary.read_text())
            self.assertEqual((prefix / 'bin/nemu').stat().st_mode & 0o777, 0o755)
            install('CONFIG_TARGET_SHARE=y', 'SO=-so')
            reference = prefix / 'lib/nemu/riscv64-nemu-interpreter-so'
            include = prefix / 'include/nemu/riscv64-nemu-interpreter-so'
            self.assertEqual(reference.read_text(), binary.read_text())
            self.assertTrue((include / 'difftest-multi.h').is_file())
            self.assertEqual((include / 'generated/autoconf.h').read_text(), '#define CONFIG_RV64 1\n')
            self.assertEqual((prefix / 'share/nemu/configs/riscv64-nemu-interpreter-so.config').read_text(),
                             (source / '.config').read_text())
            self.assertTrue((prefix / 'share/doc/nemu/README.md').is_file())
            empty = directory / 'rejected'
            for options in (['CONFIG_TARGET_NATIVE_ELF=y', 'CONFIG_ITRACE=y'],
                            ['CONFIG_TARGET_AM=y'], ['CONFIG_TARGET_NATIVE_ELF=y', 'PREFIX=relative']):
                install('DESTDIR=' + str(empty), *options, success=False)
                self.assertFalse(empty.exists())
            self.assertEqual(executable.read_text(), binary.read_text())
            self.assertEqual(reference.read_text(), binary.read_text())


SPEC = importlib.util.spec_from_file_location('nemu_launcher', ROOT / 'nemu/tools/nemu.py')
LAUNCHER = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(LAUNCHER)
MACHINE = {
    'schema': 1, 'isa': 'riscv', 'xlen': 64, 'max_harts': 4,
    'vm_boot': True, 'threaded': True, 'cycle_timer': True, 'profiles': ['none', 'rva23'],
    'memory': {'base': 0x80000000, 'size': 0x40000000},
    'rom': {'base': 0x1000, 'dtb_max_size': 61407},
    'devices': {'timebase_hz': 10000000,
                'uart': {'base': 0x10000000, 'size': 0x100, 'irq': 10},
                'clint': {'base': 0x2000000, 'size': 0xc0000},
                'plic': {'base': 0xc000000, 'size': 0x1000000, 'sources': 32},
                'finisher': {'base': 0x100000, 'size': 0x1000},
                'block': {'base': 0x10001000, 'size': 0x1000, 'irq': 1},
                'net': {'base': 0x10002000, 'size': 0x1000, 'irq': 2, 'hostfwd_max': 16},
                'rng': {'base': 0x10003000, 'size': 0x1000, 'irq': 3}},
}


class VmLauncherTest(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)
        self.directory = Path(self.temporary.name)
        self.prefix = self.directory / 'installed prefix'
        self.binary = self.prefix / 'libexec/nemu/riscv64-nemu-interpreter'
        self.binary.parent.mkdir(parents=True)
        self.launcher = self.prefix / 'bin/nemu'
        self.launcher.parent.mkdir()
        shutil.copyfile(SPEC.origin, self.launcher)
        self.machine = copy.deepcopy(MACHINE)
        self.write_binary()
        self.firmware = self.directory / 'fw payload.bin'
        self.firmware.write_bytes(bytes(16))
        self.disk = self.directory / 'disk.img'
        self.disk.write_bytes(bytes(1024))
        self.state = self.directory / 'state'
        self.command = [sys.executable, str(self.launcher), 'run', '--firmware', str(self.firmware),
                        '--state-dir', str(self.state)]

    def write_binary(self, body='sys.exit(7)'):
        self.binary.write_text('#!' + sys.executable + '\nimport json, os, sys, time\n'
                               'from pathlib import Path\n'
                               'if sys.argv[1:] == ["--describe"]:\n'
                               f'    print({json.dumps(json.dumps(self.machine))})\n    sys.exit(0)\n'
                               'Path("child.json").write_text(json.dumps({"argv":sys.argv,"pid":os.getpid()}))\n'
                               + body + '\n')
        self.binary.chmod(0o755)

    def invoke(self, *options, success=True):
        result = subprocess.run([*self.command, *options], cwd=self.directory,
                                capture_output=True, text=True, timeout=30)
        self.assertEqual(result.returncode, 0 if success else 2, result.stdout + result.stderr)
        return result

    def test_info_is_relocatable_and_has_no_guest_side_effects(self):
        renamed = self.directory / 'relocated'
        self.prefix.rename(renamed)
        result = subprocess.run([sys.executable, str(renamed / 'bin/nemu'), 'info'],
                                cwd='/', capture_output=True, text=True, timeout=10, check=True)
        self.assertEqual(json.loads(result.stdout), self.machine)
        self.assertFalse(self.state.exists())

    def test_rejects_incompatible_capabilities_and_inputs_before_creating_state(self):
        for options in (('--harts', '0'), ('--harts', '5'), ('--xlen', '32'),
                        ('--backend', 'threaded', '--isa-profile', 'rva23'),
                        ('--disk-mode', 'persistent'), ('--append', 'bad\ncommand')):
            with self.subTest(options=options):
                self.invoke(*options, success=False)
                self.assertFalse(self.state.exists())
        for field, value in (('vm_boot', False), ('profiles', ['none']), ('threaded', False)):
            self.machine = copy.deepcopy(MACHINE)
            self.machine[field] = value
            self.write_binary()
            options = ['--isa-profile', 'rva23'] if field == 'profiles' else ['--backend', 'threaded']
            self.invoke(*options, success=False)
            self.assertFalse(self.state.exists())

    def test_requires_devices_and_rejects_unsupported_image_formats(self):
        del self.machine['devices']['block']
        self.write_binary()
        self.invoke('--disk', str(self.disk), success=False)
        del self.machine['devices']['uart']
        self.write_binary()
        self.invoke(success=False)
        self.machine = copy.deepcopy(MACHINE)
        self.write_binary()
        for data in (b'\x7fELF' + bytes(12), b''):
            self.firmware.write_bytes(data)
            self.invoke(success=False)
        self.firmware.write_bytes(bytes(16))
        for data in (b'QFI\xfb' + bytes(508), bytes(513)):
            self.disk.write_bytes(data)
            self.invoke('--disk', str(self.disk), success=False)
        self.firmware.write_bytes(bytes(512))
        self.disk.unlink()
        os.link(self.firmware, self.disk)
        self.invoke('--disk', str(self.disk), success=False)
        self.assertFalse(self.state.exists())

    def test_rejects_fifo_without_waiting_and_oversize_firmware(self):
        self.firmware.unlink()
        os.mkfifo(self.firmware)
        self.invoke(success=False)
        self.firmware.unlink()
        with self.firmware.open('wb') as stream:
            stream.truncate(self.machine['memory']['size'] + 1)
        self.invoke(success=False)

    def test_host_forwarding_validation(self):
        for rule in ('tcp:0:22', 'udp:1:65536', 'tcp:000001:22', 'tcp:1:+22', 'tcp:1:22x',
                     'tcp:0.0.0.0:2222:22', 'TCP:2222:22', 'tcp: 1:22', 'udp:2222:22'):
            self.invoke('--hostfwd', rule, success=False)
        self.invoke('--hostfwd=tcp:02222:22', '--hostfwd=tcp:2222:80', success=False)
        self.invoke(*[f'--hostfwd=tcp:{2000 + index}:22' for index in range(17)], success=False)
        del self.machine['devices']['net']['hostfwd_max']
        self.write_binary()
        self.invoke('--hostfwd=tcp:2222:22', success=False)
        self.assertFalse(self.state.exists())

    @unittest.skipUnless(shutil.which('dtc'), 'requires device-tree-compiler')
    def test_forwarding_dry_run_passes_canonical_rules_without_starting_guest(self):
        result = self.invoke('--dry-run', '--hostfwd=tcp:02222:00022', '--hostfwd=tcp:2223:80')
        command = json.loads(result.stdout)['command']
        self.assertIn('--hostfwd=tcp:2222:22', command)
        self.assertIn('--hostfwd=tcp:2223:80', command)
        self.assertFalse((self.state / 'child.json').exists())

    @unittest.skipUnless(shutil.which('dtc') and shutil.which('fdtget'), 'requires device-tree-compiler')
    def test_dry_run_generated_tree_matches_machine_and_does_not_launch(self):
        append = 'console=ttyS0 root=/dev/vda ro init="/init" test=\\path'
        result = self.invoke('--dry-run', '--harts', '4', '--isa-profile', 'rva23',
                             '--disk', str(self.disk), '--disk-mode', 'readonly', '--append', append)
        plan = json.loads(result.stdout)
        self.assertTrue(plan['dry_run'])
        self.assertFalse((self.state / 'child.json').exists())
        self.assertEqual(self.disk.read_bytes(), bytes(1024))
        self.assertEqual(stat_mode(self.state), 0o700)

        def prop(node, name, kind='s'):
            return subprocess.check_output(['fdtget', '-t', kind, str(self.state / 'machine.dtb'),
                                            node, name], text=True).strip()

        self.assertEqual(prop('/chosen', 'bootargs'), append)
        self.assertEqual(prop('/memory@80000000', 'reg', 'x'), '0 80000000 0 40000000')
        self.assertEqual(prop('/cpus/cpu@3', 'reg', 'i'), '3')
        self.assertEqual(prop('/cpus/cpu@3', 'mmu-type'), 'riscv,sv48')
        self.assertEqual(len(prop('/soc/clint@2000000', 'interrupts-extended', 'i').split()), 16)
        self.assertIn('zvbb', prop('/cpus/cpu@3', 'riscv,isa-extensions'))
        self.assertEqual(prop('/soc/virtio@10001000', 'interrupts', 'i'), '1')
        self.assertEqual(prop('/poweroff', 'compatible'), 'syscon-poweroff')

    @unittest.skipUnless(shutil.which('dtc') and shutil.which('fdtget'), 'requires device-tree-compiler')
    def test_rv32_generated_tree_uses_sv32(self):
        self.machine['xlen'] = 32
        self.write_binary()
        self.invoke('--dry-run', '--xlen', '32', '--emulator', str(self.binary))
        mmu = subprocess.check_output(['fdtget', str(self.state / 'machine.dtb'),
                                       '/cpus/cpu@0', 'mmu-type'], text=True)
        self.assertEqual(mmu.strip(), 'riscv,sv32')

    @unittest.skipUnless(shutil.which('dtc'), 'requires device-tree-compiler')
    def test_child_return_code_private_cwd_and_no_overwrite(self):
        result = subprocess.run(self.command, cwd=self.directory, capture_output=True, timeout=30)
        self.assertEqual(result.returncode, 7, result.stderr)
        self.assertEqual(json.loads((self.state / 'result.json').read_text()), {'returncode': 7})
        child = json.loads((self.state / 'child.json').read_text())
        self.assertEqual(child['argv'][-1], str(self.firmware))
        self.assertNotIn('virtio@10001000', (self.state / 'machine.dts').read_text())
        original = (self.state / 'run.json').read_bytes()
        self.invoke('--dry-run', success=False)
        self.assertEqual((self.state / 'run.json').read_bytes(), original)

    @unittest.skipUnless(shutil.which('dtc'), 'requires device-tree-compiler')
    def test_termination_is_forwarded_to_child(self):
        self.write_binary('time.sleep(60)')
        process = subprocess.Popen(self.command, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        try:
            deadline = time.monotonic() + 10
            while not (self.state / 'child.json').exists() and process.poll() is None and time.monotonic() < deadline:
                time.sleep(0.02)
            self.assertTrue((self.state / 'child.json').exists())
            child = json.loads((self.state / 'child.json').read_text())
            process.send_signal(signal.SIGTERM)
            process.communicate(timeout=10)
            self.assertEqual(process.returncode, 143)
            with self.assertRaises(ProcessLookupError):
                os.kill(child['pid'], 0)
            self.assertEqual(json.loads((self.state / 'result.json').read_text()), {'returncode': 143})
        finally:
            if process.poll() is None:
                process.kill()
            process.communicate()

    def test_profile_extensions_track_the_existing_rva23_platform(self):
        import re
        source = (ROOT / 'linux/dts/spike-rva23-nemu.dts').read_text()
        extensions = re.search(r'riscv,isa-extensions\s*=([^;]+);', source).group(1)
        self.assertEqual(re.findall(r'"([^"]+)"', extensions), LAUNCHER.RVA23_EXTENSIONS)


def stat_mode(path):
    return path.stat().st_mode & 0o777


# --- test_difftest.py ---
ROOT = Path(__file__).resolve().parents[3]


class StateDeltaTest(unittest.TestCase):
    def test_complete_state(self):
        with tempfile.TemporaryDirectory(prefix='nemu-diff-state-') as temporary:
            binary = Path(temporary) / 'check'
            for sanitizer in (False, True):
                with self.subTest(sanitizer=sanitizer):
                    subprocess.run(['cc', '-std=c11', '-O2', '-Wall', '-Wextra', '-Werror',
                                    *(['-fsanitize=undefined', '-fno-sanitize-recover=all'] if sanitizer else []),
                                    '-I' + str(ROOT / 'nemu/include'),
                                    str(ROOT / 'app/tests/host/nemu_diff_state.c'), '-o', str(binary)],
                                   check=True, capture_output=True, timeout=30)
                    result = subprocess.run([binary], check=True, capture_output=True, timeout=30,
                                            env=dict(os.environ, UBSAN_OPTIONS='halt_on_error=1'))
                    self.assertEqual(result.stdout, b'NEMU_DIFF_STATE_PASS\n')
                    self.assertEqual(result.stderr, b'')


class StateCaptureTest(unittest.TestCase):
    def test_full_state_capture(self):
        with tempfile.TemporaryDirectory(prefix='nemu-diff-capture-') as temporary:
            directory = Path(temporary)
            (directory / 'generated').mkdir()
            binary = directory / 'check'
            for xlen in (32, 64):
                for reduced in (False, True):
                    for target in ('NATIVE_ELF', 'SHARE'):
                        for sanitize in (False, True):
                            with self.subTest(xlen=xlen, reduced=reduced, target=target, sanitize=sanitize):
                                config = ['CONFIG_ISA_riscv', 'CONFIG_MODE_SYSTEM', 'CONFIG_DEVICE',
                                          'CONFIG_HAS_TIMER', 'CONFIG_TARGET_' + target]
                                if xlen == 64:
                                    config += ['CONFIG_RV64', 'CONFIG_ISA64']
                                if reduced:
                                    config += ['CONFIG_RVE']
                                (directory / 'generated/autoconf.h').write_text(
                                    ''.join('#define ' + name + ' 1\n' for name in config)
                                    + '#define CONFIG_MBASE 0x80000000ul\n#define CONFIG_MSIZE 0x10000000ul\n'
                                    + '#define CONFIG_RV_ASID_BITS 16\n#define CONFIG_RV_PMPADDR_BITS 54\n')
                                command = ['cc', '-std=gnu11', '-O2', '-Wall', '-Werror',
                                           '-ffunction-sections', '-fdata-sections', '-Wl,--gc-sections',
                                           '-D__GUEST_ISA__=riscv', '-I' + str(directory),
                                           '-I' + str(ROOT / 'nemu/include'),
                                           '-I' + str(ROOT / 'nemu/src/isa/riscv/include'),
                                           str(ROOT / 'nemu/src/cpu/difftest/multihart-state.c'),
                                           str(ROOT / 'app/tests/host/nemu_diff_capture.c'), '-o', str(binary)]
                                if sanitize:
                                    command += ['-fsanitize=undefined', '-fno-sanitize-recover=all']
                                built = subprocess.run(command, capture_output=True, timeout=30)
                                self.assertEqual(built.returncode, 0, built.stderr.decode())
                                result = subprocess.run([binary], capture_output=True, timeout=30)
                                self.assertEqual(result.returncode, 0, result.stderr.decode())
                                self.assertEqual(result.stdout, b'NEMU_DIFF_CAPTURE_PASS\n')
                                self.assertEqual(result.stderr, b'')


class RVA23MultihartTest(unittest.TestCase):
    def test_corrupts_one_hart_after_the_selected_state_changes(self):
        slots = {'vector': STATE_WORDS + 16, 'fcsr': 65 + 0x003,
                 'hstatus': 65 + 0x600, 'senvcfg': 65 + 0x10a, 'vstart': 65 + 0x008}
        for fault, slot in slots.items():
            for present in (False, True):
                with self.subTest(fault=fault, present=present), tempfile.TemporaryDirectory() as temporary:
                    directory = Path(temporary)
                    source, destination = directory / 'source.njr', directory / 'bad.njr'
                    state = [0] * (STATE_WORDS + VECTOR_WORDS)
                    state[slot] = 0x10
                    packed = struct.pack('<' + 'Q' * len(state), *state)
                    header = HEADER.pack(b'NMUJNL01', 1 | VECTOR_FLAG, 64, 2, 0x80000000, 4096, 1 << 14, 0)
                    events = [[STATE, hart, 0, packed] for hart in (0, 1)]
                    events += [[END, hart, 0, struct.pack('<6Q', 0x13, 0, 0, 1, 0, 0x80000004)]
                               for hart in (0, 1)]
                    if present:
                        events.append([END, 1, 1, struct.pack('<6Q', 0x13, 0, 0, 1, slot, 0x20)])
                    write_events(source, header, events)
                    original = source.read_bytes()
                    corrupt_state(source, destination, fault)
                    actual_header, actual = read_events(destination)
                    self.assertEqual(source.read_bytes(), original)
                    self.assertEqual(actual_header, header)
                    changed = len(events) - 1
                    for index, event in enumerate(actual):
                        self.assertEqual(event[:3], events[index][:3])
                        if index != changed:
                            self.assertEqual(event[3], events[index][3])
                    fields = struct.unpack('<' + 'Q' * (len(actual[changed][3]) // 8), actual[changed][3])
                    self.assertEqual(dict(zip(fields[4::2], fields[5::2]))[slot], 0x21 if present else 0x11)


# --- test_distro.py ---
class DistroDiffTestAcceptance(unittest.TestCase):
    def test_console_on_either_stream(self):
        result, output = self.fixture()
        with tempfile.TemporaryDirectory(prefix='nemu-distro-output-') as temporary:
            directory = Path(temporary)
            (directory / 'dut.log').write_bytes(output)
            self.assertTrue(accepted('debian', 2, result, read_output(directory)))
            (directory / 'dut.log').write_bytes(b'NEMU_THREADED harts=2 wall_us=100\n')
            (directory / 'dut.stderr').write_bytes(output.replace(b'NEMU_THREADED', b'legacy-console'))
            self.assertTrue(accepted('debian', 2, result, read_output(directory)))
            (directory / 'dut.stderr').write_bytes(output + b'Kernel panic\n')
            self.assertFalse(accepted('debian', 2, result, read_output(directory)))

    def test_invalid_runtime_options_fail_before_preparation(self):
        script = [Path(__file__).resolve().parents[1] / 'check.py', 'distro']
        for name, value in (('timeout', 'nan'), ('timeout', '0'), ('pipe-bytes', '1024'),
                            ('pipe-bytes', '1048577'), ('progress', '-1'), ('progress', '1099511627777'),
                            ('clock-div', '0'), ('clock-div', '1001')):
            result = subprocess.run([sys.executable, *script, '--prepared=/nonexistent', '--' + name, value],
                                    capture_output=True, timeout=10)
            self.assertEqual(result.returncode, 2)
            self.assertIn(('--' + name).encode(), result.stderr)
            self.assertNotIn(b'Traceback', result.stderr)

    def test_incomplete_endpoint_evidence_keeps_failure_receipt(self):
        script = [Path(__file__).resolve().parents[1] / 'check.py', 'distro']
        cases = (
            (dict(status='FAIL', error='[Errno 1] Operation not permitted', commands={}), {}),
            (dict(status='FAIL', error='native launch failed', commands=dict(ref=['driver', 'reference', '--fd=3'])),
             {'ref.log': b'reference started\n'}),
            (dict(status='OK', commands=dict(dut=['native', '-b'], ref=['driver', 'reference', '--fd=3'])),
             {'dut.log': b'RAPTOR_DISTRO_CHECK_PASS\n'}),
            (dict(status='OK', stderr_separate=True,
                  commands=dict(dut=['native', '-b'], ref=['driver', 'reference', '--fd=3'])),
             {'dut.log': b'RAPTOR_DISTRO_CHECK_PASS\n', 'ref.log': b'NEMU_REPLAY status=OK\n'}),
        )
        for result, logs in cases:
            with self.subTest(result=result), tempfile.TemporaryDirectory(prefix='nemu-distro-failure-') as temporary:
                directory = Path(temporary)
                (directory / 'manifest.json').write_text(json.dumps(dict(distro='debian', harts=2, files={})))
                result_path = directory / 'result.json'
                result_path.write_text(json.dumps(result))
                for name, data in logs.items():
                    (directory / name).write_bytes(data)
                process = subprocess.run([sys.executable, *script, '--prepared', directory, '--inspect', result_path],
                                         capture_output=True, timeout=10)
                self.assertEqual(process.returncode, 1)
                self.assertNotIn(b'Traceback', process.stderr)
                self.assertIn(b'NEMU_DISTRO_DIFFTEST FAIL', process.stdout)
                receipt = json.loads((directory / 'distro-difftest-result.json').read_text())
                self.assertFalse(receipt['passed'])
                self.assertEqual(receipt['error'], result.get('error', 'incomplete endpoint evidence'))
                self.assertEqual(receipt['result_sha256'], hashlib.sha256(result_path.read_bytes()).hexdigest())
                self.assertEqual(receipt['available_logs_sha256'],
                                 {name: hashlib.sha256(data).hexdigest() for name, data in logs.items()})

    def fixture(self, distro='debian', harts=2):
        counters = dict.fromkeys(('events', 'bytes', 'interrupts', 'clocks', 'io_requests', 'plic_sources',
                                  'uart_rx', 'uart_irqs', 'uart_tx', 'dma_reads', 'dma_writes', 'dma_bytes',
                                  'rng_inputs', 'rng_irqs', 'net_rx', 'net_tx', 'net_irqs', 'net_rx_bytes',
                                  'net_tx_bytes', 'net_rx_drops', 'block_reads', 'block_writes', 'block_bytes',
                                  'block_irqs', 'block_image_size', 'block_pages'), 1)
        counters.update(harts=harts, status='OK')
        result = dict(status='OK', returncodes=dict(dut=0, ref=0),
                      summaries=dict(dut=counters, ref=dict(counters, checked=100, maximum_active=harts)))
        output = (f'RAPTOR_DISTRO_ID={distro} VERSION_ID={SOURCES[distro]["release"]}\n'
                  f'RAPTOR_DISTRO_CHECK_PASS\nRAPTOR_FP_PASS\nRAPTOR_SMP_PASS harts={harts} workers=ok\n'
                  f'reboot: Power down\nNEMU_THREADED harts={harts} wall_us=100\n').encode()
        return result, output

    def test_inspect_complete_fixture_and_changed_binary(self):
        result, output = self.fixture()
        script = [Path(__file__).resolve().parents[1] / 'check.py', 'distro']
        with tempfile.TemporaryDirectory(prefix='nemu-distro-inspect-') as temporary:
            root = Path(temporary)
            directory = root / 'stream'
            directory.mkdir()
            files = ('rootfs.ext4', 'nemu.dtb', 'fw_payload.bin', 'native', 'driver', 'reference')
            for name in files:
                (root / name).write_bytes(('synthetic inspection fixture ' + name).encode())
            hashes = {name: hashlib.sha256((root / name).read_bytes()).hexdigest() for name in files}
            artifacts = {name: hashes[name] for name in files[:3]}
            manifest = root / 'manifest.json'
            manifest.write_text(json.dumps(dict(distro='debian', harts=2, files=artifacts)))
            launch = dict(prepared=str(root), manifest_sha256=hashlib.sha256(manifest.read_bytes()).hexdigest(),
                          artifacts_sha256=artifacts, binaries_sha256={name: hashes[name] for name in files[3:]})
            (root / 'launch.json').write_text(json.dumps(launch))
            result['commands'] = dict(dut=[str(root / 'native'), '-b', '--diff-block', '--diff-tlb=retain',
                                           '--smp-backend=threaded', '--smp=2', '--disk=' + str(root / 'rootfs.ext4'),
                                           '-t', str(root / 'nemu.dtb'), str(root / 'fw_payload.bin')],
                                      ref=[str(root / 'driver'), str(root / 'reference'), '--fd=3'])
            result_path = directory / 'result.json'
            result_path.write_text(json.dumps(result))
            (directory / 'dut.log').write_bytes(output)
            (directory / 'ref.log').write_bytes(b'synthetic reference log\n')
            for changed in (False, True):
                if changed:
                    (root / 'reference').write_bytes(b'changed after launch')
                process = subprocess.run([sys.executable, *script, '--prepared', root, '--inspect', result_path],
                                         capture_output=True, timeout=10)
                self.assertEqual(process.returncode, int(changed), process.stderr)
                receipt = json.loads((directory / 'distro-difftest-result.json').read_text())
                self.assertEqual(receipt['passed'], not changed)
                self.assertEqual(receipt['artifacts_sha256'], artifacts)
                self.assertIn('launch_sha256', receipt)

    def test_successful_distribution_and_reference_required(self):
        for distro in ('debian', 'ubuntu'):
            for harts in (1, 2, 4):
                result, output = self.fixture(distro, harts)
                self.assertTrue(accepted(distro, harts, result, output))

    def test_missing_guest_milestones(self):
        result, output = self.fixture()
        for marker in (b'RAPTOR_DISTRO_CHECK_PASS', b'RAPTOR_FP_PASS', b'RAPTOR_SMP_PASS', b'reboot: Power down', b'NEMU_THREADED'):
            self.assertFalse(accepted('debian', 2, result, output.replace(marker, b'absent')))
        self.assertFalse(accepted('ubuntu', 2, result, output))
        self.assertFalse(accepted('debian', 4, result, output))
        self.assertFalse(accepted('debian', 2, result, output + b'Kernel panic'))

    def test_missing_or_failed_reference(self):
        result, output = self.fixture()
        for change in (dict(status='FAIL'), dict(returncodes=dict(dut=0, ref=1)), dict(summaries=None),
                       dict(summaries=dict(dut=result['summaries']['dut'], ref=None))):
            modified = dict(result, **change)
            self.assertFalse(accepted('debian', 2, modified, output))

    def test_counters_checked_on_both_sides(self):
        result, output = self.fixture()
        for field in ('block_reads', 'block_writes', 'block_irqs', 'block_image_size', 'events', 'bytes', 'harts', 'net_tx', 'dma_bytes'):
            modified = copy.deepcopy(result)
            modified['summaries']['ref'][field] += 1
            self.assertFalse(accepted('debian', 2, modified, output))
            modified = copy.deepcopy(result)
            del modified['summaries']['dut'][field]
            self.assertFalse(accepted('debian', 2, modified, output))

    def test_no_disk_work_is_not_userspace_acceptance(self):
        result, output = self.fixture()
        for role in ('dut', 'ref'):
            result['summaries'][role]['block_writes'] = 0
        self.assertFalse(accepted('debian', 2, result, output))


# --- test_journal.py ---
class JournalTest(unittest.TestCase):
    def fixture(self, threaded=False):
        state = [0] * STATE_WORDS
        state[0] = 0x80000000
        events = [
            [MEMORY, 0, 0, struct.pack('<Q', 0x80000000) + b'\x13'],
            [STATE, 0, 0, struct.pack(f'<{STATE_WORDS}Q', *state)],
            [BEGIN, 0, 0, struct.pack('<Q', state[0])],
            [ACCESS_KIND, 0, 0, ACCESS.pack(state[0], 0x13, 4, 0)],
            [ACCESS_KIND, 0, 0, ACCESS.pack(0x100000, 0x5555, 4, 1)],
            [END, 0, 0, struct.pack('<6Q', 0x13, 0, 0, 1, 0, state[0] + 4)],
            [COMPLETE, 0, 1, struct.pack('<6Q', 2, 0, 1, 0, 0, 0)],
        ]
        if threaded:
            events.insert(2, [LOCK, 0, 0, b''])
            events.insert(-1, [UNLOCK, 0, 1, b''])
        return events

    def encoded(self, events, threaded=False, version=1, features=0):
        data = HEADER.pack(b'NMUJNL01', version, 64, 1, 0x80000000, 4096, features, threaded)
        for sequence, (kind, hart, instruction, payload) in enumerate(events):
            data += RECORD.pack(kind, sequence, hart, instruction, len(payload)) + payload
        return data

    def check(self, data):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / 'test.njr'
            path.write_bytes(data)
            return check_journal(path)

    def test_round_trip(self):
        for threaded in (False, True):
            with self.subTest(threaded=threaded):
                result = self.check(self.encoded(self.fixture(threaded), threaded))
                self.assertEqual(result['instructions'], [1])
                self.assertEqual(result['status'], 'memory-consistent')

    def test_finisher_read(self):
        for threaded in (False, True):
            events = self.fixture(threaded)
            position = next(index for index, event in enumerate(events) if event[0] == END)
            events.insert(position - 1, [ACCESS_KIND, 0, 0, ACCESS.pack(0x100000, 0, 4, 0)])
            self.assertEqual(self.check(self.encoded(events, threaded))['status'], 'memory-consistent')
            for address, value, width, write in ((0x100000, 1, 4, 0), (0x100004, 0, 4, 0),
                                                (0x100000, 0, 1, 0), (0x100000, 0, 8, 0),
                                                (0x100000, 1, 4, 1)):
                events[position - 1][3] = ACCESS.pack(address, value, width, write)
                with self.assertRaises(JournalError):
                    self.check(self.encoded(events, threaded))

    def test_rng_policy_version(self):
        events = self.fixture(True)
        state = list(struct.unpack(f'<{STATE_WORDS}Q', events[1][3]))
        state[4162] = (1 << 64) - 1
        events[1][3] = struct.pack(f'<{STATE_WORDS}Q', *state)
        result = self.check(self.encoded(events, True, version=7))
        self.assertTrue(result['tlb_retain'])
        self.assertEqual(result['version'], 7)
        self.assertEqual(result['dma_reads'], 0)
        with self.assertRaisesRegex(JournalError, 'retained TLB requires threaded'):
            self.check(self.encoded(events, False, version=7))

    def test_tlb_policy_version(self):
        for threaded in (False, True):
            events = self.fixture(threaded)
            state = list(struct.unpack(f'<{STATE_WORDS}Q', events[1][3]))
            state[4162] = (1 << 64) - 1
            events[1][3] = struct.pack(f'<{STATE_WORDS}Q', *state)
            if threaded:
                result = self.check(self.encoded(events, threaded, version=6))
                self.assertTrue(result['tlb_retain'])
                self.assertEqual(result['version'], 6)
            else:
                with self.assertRaisesRegex(JournalError, 'retained TLB requires threaded'):
                    self.check(self.encoded(events, threaded, version=6))

    def net_poll_fixture(self):
        events = self.fixture(True)
        state = list(struct.unpack(f'<{STATE_WORDS}Q', events[1][3]))
        state[4162] = (1 << 64) - 1
        events[1][3] = struct.pack(f'<{STATE_WORDS}Q', *state)
        events[3:3] = [[CLOCK, 0, 0, struct.pack('<3Q', 10, 1, 0)],
                       [NET_RX, 0, 0, struct.pack('<2Q', 0, 0)],
                       [NET_RX_RESULT, 0, 0, struct.pack('<3Q', 0, 0, 0)]]
        end = next(event for event in events if event[0] == END)
        end[3] += struct.pack('<2Q', 65 + 0xc01, 10)
        return events

    def test_net_idle_poll_and_policy(self):
        events = self.net_poll_fixture()
        result = self.check(self.encoded(events, True, 8))
        self.assertEqual(result['net_rx'], 1)
        self.assertEqual(result['net_rx_drops'], 1)
        self.assertTrue(result['tlb_retain'])
        for version, threaded in ((7, True), (8, False)):
            with self.assertRaises(JournalError):
                self.check(self.encoded(events, threaded, version))

    def test_net_poll_context_and_result(self):
        for index in (4, 5):
            events = self.net_poll_fixture()
            payload = bytearray(events[index][3])
            payload[-8] ^= 1
            events[index][3] = bytes(payload)
            with self.assertRaises(JournalError):
                self.check(self.encoded(events, True, 8))
        events = self.net_poll_fixture()
        del events[5]
        with self.assertRaises(JournalError):
            self.check(self.encoded(events, True, 8))

    def test_net_poll_phase_order(self):
        for kind, value in ((PLIC_SOURCE, 1), (UART_RX, 65)):
            events = self.net_poll_fixture()
            events.insert(6, [kind, 0, 0, struct.pack('<2Q', value, 0)])
            with self.assertRaises(JournalError):
                self.check(self.encoded(events, True, 8))
        events = self.net_poll_fixture()
        events[6:6] = events[4:6]
        self.assertEqual(self.check(self.encoded(events, True, 8))['net_rx'], 2)

    def block_fixture(self):
        return [[BLOCK_IMAGE, 0, 0, struct.pack('<2Q', 8195, 2)],
                [BLOCK_PAGE, 0, 0, struct.pack('<Q', 0) + b'a' * 4096],
                [BLOCK_PAGE, 0, 0, struct.pack('<Q', 8192) + b'xyz']] + self.net_poll_fixture()

    def test_block_snapshot_and_policy(self):
        events = self.block_fixture()
        result = self.check(self.encoded(events, True, 9))
        self.assertEqual(result['block_image_size'], 8195)
        self.assertEqual(result['block_pages'], 2)
        self.assertEqual(result['block_reads'], 0)
        with self.assertRaises(JournalError):
            self.check(self.encoded(events, True, 8))

    def test_block_snapshot_rejects_bad_geometry(self):
        for size, count in ((BLOCK_MAX_IMAGE + 1, 2), (8195, 4), (8195, 1), (8195, 0), (0, 2)):
            events = self.block_fixture()
            events[0][3] = struct.pack('<2Q', size, count)
            with self.assertRaises(JournalError):
                self.check(self.encoded(events, True, 9))

    def test_block_snapshot_page_order_and_extent(self):
        for fault in ('missing', 'duplicate', 'reorder', 'short', 'offset'):
            events = self.block_fixture()
            if fault == 'missing':
                del events[1]
            elif fault == 'duplicate':
                events.insert(1, events[1])
            elif fault == 'reorder':
                events[1], events[2] = events[2], events[1]
            elif fault == 'short':
                events[2][3] = events[2][3][:-1]
            else:
                events[2][3] = struct.pack('<Q', 8193) + b'xyz'
            with self.assertRaises(JournalError):
                self.check(self.encoded(events, True, 9))

    def test_interrupt_version(self):
        for threaded in (False, True):
            events = self.fixture(threaded)
            index = next(index for index, event in enumerate(events) if event[0] == ACCESS_KIND)
            events.insert(index, [INTERRUPT, 0, 0, struct.pack('<2Q', (1 << 63) | 9, 0x80000000)])
            result = self.check(self.encoded(events, threaded, version=2))
            self.assertEqual(result['interrupts'], [1])
            self.assertEqual(result['version'], 2)
            with self.assertRaises(JournalError):
                self.check(self.encoded(events, threaded))

    def test_interrupt_order(self):
        for position in (2, 4, 5, 6, 7):
            events = self.fixture()
            events.insert(position, [INTERRUPT, 0, 0, struct.pack('<2Q', (1 << 63) | 1, 0x80000000)])
            with self.subTest(position=position), self.assertRaises(JournalError):
                self.check(self.encoded(events, version=2))
        events = self.fixture()
        entry = [INTERRUPT, 0, 0, struct.pack('<2Q', (1 << 63) | 1, 0x80000000)]
        events[3:3] = [entry, entry]
        with self.assertRaises(JournalError):
            self.check(self.encoded(events, version=2))

    def test_interrupt_payload(self):
        for payload in (b'', struct.pack('<2Q', 9, 0x80000000),
                        struct.pack('<2Q', (1 << 63) | 12, 0x80000000),
                        struct.pack('<2Q', (1 << 63) | 1, 0x80000004)):
            events = self.fixture()
            events.insert(3, [INTERRUPT, 0, 0, payload])
            with self.assertRaises(JournalError):
                self.check(self.encoded(events, version=2))

    def test_virtual_interrupt_requires_h_feature(self):
        for cause in (2, 6, 10):
            with self.subTest(cause=cause):
                events = self.fixture()
                events.insert(3, [INTERRUPT, 0, 0,
                                  struct.pack('<2Q', (1 << 63) | cause, 0x80000000)])
                with self.assertRaisesRegex(JournalError, 'invalid interrupt cause'):
                    self.check(self.encoded(events, version=2))
                result = self.check(self.encoded(events, version=2, features=1 << 50))
                self.assertEqual(result['interrupts'], [1])
                rv32 = bytearray(self.encoded(events, version=2, features=1 << 50))
                struct.pack_into('<Q', rv32, 16, 32)
                with self.assertRaisesRegex(JournalError, 'H preview requires RV64'):
                    self.check(rv32)

    def clint_fixture(self):
        events = self.fixture()
        state = list(struct.unpack(f'<{STATE_WORDS}Q', events[1][3]))
        state[4162] = (1 << 64) - 1
        state[65 + 0x14d] = (1 << 64) - 1
        events[1][3] = struct.pack(f'<{STATE_WORDS}Q', *state)
        events[2:2] = [[CLOCK, 0, 0, struct.pack('<3Q', 10, 1, 0)]]
        events[5:5] = [
            [IO_REQUEST, 0, 0, ACCESS.pack(0x02000000, 1, 4, 1)],
            [CLOCK, 0, 0, struct.pack('<3Q', 20, 1, 1)],
            [ACCESS_KIND, 0, 0, ACCESS.pack(0x02000000, 1, 4, 1)],
            [IO_REQUEST, 0, 0, ACCESS.pack(0x02000000, 0, 4, 0)],
            [CLOCK, 0, 0, struct.pack('<3Q', 30, 2, 1)],
            [ACCESS_KIND, 0, 0, ACCESS.pack(0x02000000, 1, 4, 0)],
        ]
        events[-2][3] += struct.pack('<4Q', 65 + 0x344, 8, 65 + 0xc01, 20)
        return events

    def test_clint_register_replay(self):
        result = self.check(self.encoded(self.clint_fixture(), version=3))
        self.assertEqual(result['clocks'], 3)
        self.assertEqual(result['idle_clocks'], 1)
        self.assertEqual(result['io_requests'], 2)
        for version in (1, 2):
            with self.assertRaises(JournalError):
                self.check(self.encoded(self.clint_fixture(), version=version))

    def test_clint_clock_contract(self):
        for replacement in ((9, 1, 1), (20, 2, 1), (20, 1, 0), (20, 3, 1)):
            events = self.clint_fixture()
            events[6][3] = struct.pack('<3Q', *replacement)
            with self.subTest(replacement=replacement), self.assertRaises(JournalError):
                self.check(self.encoded(events, version=3))
        events = self.clint_fixture()
        events.insert(7, events[6])
        with self.assertRaises(JournalError):
            self.check(self.encoded(events, version=3))

    def test_clint_request_contract(self):
        for index in (5, 6, 7, 8, 9, 10):
            events = self.clint_fixture()
            del events[index]
            with self.subTest(index=index), self.assertRaises(JournalError):
                self.check(self.encoded(events, version=3))
        for address, width in ((0x1fffffc, 4), (0x02000004, 4), (0x02000000, 8), (0x02004004, 8), (0x02000000, 2)):
            events = self.clint_fixture()
            events[5][3] = ACCESS.pack(address, 1, width, 1)
            with self.assertRaises(JournalError):
                self.check(self.encoded(events, version=3))

    def test_clint_values_and_time(self):
        events = self.clint_fixture()
        events[10][3] = ACCESS.pack(0x02000000, 0, 4, 0)
        with self.assertRaisesRegex(JournalError, 'independent CLINT value mismatch'):
            self.check(self.encoded(events, version=3))
        for slot, value in ((4162, 0), (65 + 0x344, 0), (65 + 0xc01, 30)):
            events = self.clint_fixture()
            fields = list(struct.unpack('<' + 'Q' * (len(events[-2][3]) // 8), events[-2][3]))
            delta = dict(zip(fields[4::2], fields[5::2]))
            delta[slot] = value
            fields = fields[:4] + [item for pair in sorted(delta.items()) for item in pair]
            events[-2][3] = struct.pack('<' + 'Q' * len(fields), *fields)
            with self.assertRaises(JournalError):
                self.check(self.encoded(events, version=3))

    def test_truncation(self):
        data = self.encoded(self.fixture())
        for length in (0, 63, 65, len(data) - 1, len(data) - 48):
            with self.subTest(length=length), self.assertRaises(JournalError):
                self.check(data[:length])

    def plic_fixture(self):
        events = self.clint_fixture()
        events[3:3] = [[PLIC_SOURCE, 0, 0, struct.pack('<2Q', source, 0)] for source in (10, 32)]
        operations = []
        for offset, value, write in ((12, 2, 1), (40, 1, 1), (128, 1, 1),
                                     (0x2000, 0x408, 1), (0x2004, 1, 1), (0x1000, 9, 1),
                                     (0x200004, 3, 0), (0x200004, 10, 0),
                                     (0x200004, 32, 0), (0x200004, 0, 0)):
            operations.extend([
                [IO_REQUEST, 0, 0, ACCESS.pack(PLIC_BASE + offset, value if write else 0, 4, write)],
                [ACCESS_KIND, 0, 0, ACCESS.pack(PLIC_BASE + offset, value, 4, write)],
            ])
        events[-3:-3] = operations
        return events

    def test_plic_register_replay(self):
        for threaded in (False, True):
            events = self.plic_fixture()
            if threaded:
                events.insert(2, [LOCK, 0, 0, b''])
                events.insert(-1, [UNLOCK, 0, 1, b''])
            result = self.check(self.encoded(events, threaded, version=4))
            self.assertEqual(result['plic_sources'], 2)
            self.assertEqual(result['io_requests'], 12)
        with self.assertRaises(JournalError):
            self.check(self.encoded(self.plic_fixture(), version=3))
        events = self.plic_fixture()
        events.insert(3, events[3])
        result = self.check(self.encoded(events, version=4))
        self.assertEqual(result['plic_sources'], 3)

    def test_plic_source_contract(self):
        for source, executing in ((0, 0), (33, 0), (10, 1)):
            events = self.plic_fixture()
            events[3][3] = struct.pack('<2Q', source, executing)
            with self.subTest(source=source, executing=executing), self.assertRaises(JournalError):
                self.check(self.encoded(events, version=4))
        events = self.plic_fixture()
        events.insert(-3, events.pop(3))
        with self.assertRaises(JournalError):
            self.check(self.encoded(events, version=4))

    def test_plic_io_contract(self):
        for address, width in ((PLIC_BASE - 4, 4), (PLIC_BASE, 8), (PLIC_BASE + 0x200008, 4),
                               (PLIC_BASE + 0x202000, 4), (PLIC_BASE + 0x2100, 4)):
            events = self.plic_fixture()
            event = next(event for event in events if event[0] == IO_REQUEST and ACCESS.unpack(event[3])[0] >= PLIC_BASE)
            event[3] = ACCESS.pack(address, 2, width, 1)
            with self.subTest(address=address, width=width), self.assertRaises(JournalError):
                self.check(self.encoded(events, version=4))
        events = self.plic_fixture()
        index = next(index for index, event in enumerate(events)
                     if event[0] == IO_REQUEST and ACCESS.unpack(event[3])[0] >= PLIC_BASE)
        events.insert(index + 1, [CLOCK, 0, 0, struct.pack('<3Q', 40, 1, 1)])
        with self.assertRaises(JournalError):
            self.check(self.encoded(events, version=4))

    def test_plic_claim_side_effects(self):
        events = self.plic_fixture()
        event = next(event for event in events if event[0] == ACCESS_KIND and ACCESS.unpack(event[3]) == (PLIC_BASE + 0x200004, 10, 4, 0))
        event[3] = ACCESS.pack(PLIC_BASE + 0x200004, 3, 4, 0)
        with self.assertRaisesRegex(JournalError, 'independent PLIC value mismatch'):
            self.check(self.encoded(events, version=4))

    def uart_fixture(self, overflow=False):
        events = self.clint_fixture()
        values = list(range(256)) if overflow else [65, 66]
        events[3:3] = [[UART_RX, 0, 0, struct.pack('<2Q', value, 0)] for value in values]
        operations = []

        def operation(offset, value, write, effects=()):
            operations.append([IO_REQUEST, 0, 0, ACCESS.pack(UART_BASE + offset, value if write else 0, 1, write)])
            operations.extend([kind, 0, 0, struct.pack('<2Q', data, 1)] for kind, data in effects)
            operations.append([ACCESS_KIND, 0, 0, ACCESS.pack(UART_BASE + offset, value, 1, write)])

        operation(1, 3, 1, [(UART_IRQ, 10)])
        operation(0, 65, 1, [(UART_TX, 65), (UART_IRQ, 10), (UART_IRQ, 10)])
        operation(2, 4, 0)
        for value in values[:255]:
            operation(0, value, 0)
        operation(2, 2, 0)
        operation(2, 1, 0)
        operation(0, 0, 0)
        operation(5, 0x60, 0)
        events[-3:-3] = operations
        return events

    def test_uart_state_and_fifo(self):
        for overflow in (False, True):
            result = self.check(self.encoded(self.uart_fixture(overflow), version=5))
            self.assertEqual(result['uart_rx'], 256 if overflow else 2)
            self.assertEqual(result['uart_tx'], 1)
            self.assertEqual(result['uart_irqs'], 3)
        with self.assertRaises(JournalError):
            self.check(self.encoded(self.uart_fixture(), version=4))

    def test_uart_effect_contract(self):
        for kind in (UART_TX, UART_IRQ):
            for mutation in ('drop', 'duplicate', 'value', 'context'):
                events = self.uart_fixture()
                index = next(index for index, event in enumerate(events) if event[0] == kind)
                if mutation == 'drop':
                    del events[index]
                elif mutation == 'duplicate':
                    events.insert(index, events[index])
                else:
                    value, executing = struct.unpack('<2Q', events[index][3])
                    events[index][3] = struct.pack('<2Q', value ^ (mutation == 'value'), executing ^ (mutation == 'context'))
                with self.subTest(kind=kind, mutation=mutation), self.assertRaises(JournalError):
                    self.check(self.encoded(events, version=5))

    def test_uart_input_contract(self):
        for value, executing in ((256, 0), (65, 1)):
            events = self.uart_fixture()
            events[3][3] = struct.pack('<2Q', value, executing)
            with self.assertRaises(JournalError):
                self.check(self.encoded(events, version=5))
        events = self.uart_fixture()
        index = next(index for index, event in enumerate(events) if event[0] == BEGIN)
        events.insert(index + 1, events.pop(3))
        with self.assertRaises(JournalError):
            self.check(self.encoded(events, version=5))

    def test_uart_mmio_contract(self):
        for address, width in ((UART_BASE, 4), (UART_BASE + 8, 1), (UART_BASE - 1, 1)):
            events = self.uart_fixture()
            event = next(event for event in events if event[0] == IO_REQUEST and ACCESS.unpack(event[3])[0] >= UART_BASE)
            event[3] = ACCESS.pack(address, 3, width, 1)
            with self.assertRaises(JournalError):
                self.check(self.encoded(events, version=5))

    def test_invalid_headers(self):
        original = bytearray(self.encoded(self.fixture()))
        for offset, value in ((8, 99), (16, 16), (24, 0), (24, 5), (40, 0), (56, 2), (72, 10), (96, 1 << 40)):
            data = bytearray(original)
            struct.pack_into('<Q', data, offset, value)
            with self.subTest(offset=offset, value=value), self.assertRaises(JournalError):
                self.check(data)

    def test_invalid_accesses(self):
        for access in ((0x80000000, 0x12, 4, 0), (0x80001000, 0, 4, 0),
                       (0x1000, 1, 4, 1), (0x80000000, 0, 3, 0),
                       (0x80000000, 0, 4, 2), (0x80000000, 256, 1, 0)):
            events = self.fixture()
            events[3][3] = ACCESS.pack(*access)
            with self.subTest(access=access), self.assertRaises(JournalError):
                self.check(self.encoded(events))

    def test_store_then_load(self):
        events = self.fixture()
        events.insert(4, [ACCESS_KIND, 0, 0, ACCESS.pack(0x80000001, 0xabcd, 2, 1)])
        events.insert(5, [ACCESS_KIND, 0, 0, ACCESS.pack(0x80000000, 0xabcd13, 4, 0)])
        self.check(self.encoded(events))
        events[4][3] = ACCESS.pack(0x80000001, 0xabce, 2, 1)
        with self.assertRaisesRegex(JournalError, 'load mismatch'):
            self.check(self.encoded(events))

    def test_bad_state_delta(self):
        for suffix in (struct.pack('<2Q', STATE_WORDS, 0), struct.pack('<2Q', 0, 0), b'!'):
            events = self.fixture()
            events[-2][3] += suffix
            with self.subTest(suffix=suffix), self.assertRaises(JournalError):
                self.check(self.encoded(events))

    def test_rejects_structure_faults(self):
        for index in range(len(self.fixture())):
            events = self.fixture()
            events[index][1] = 1
            with self.subTest(index=index), self.assertRaises(JournalError):
                self.check(self.encoded(events))
        for index in (2, 3, 5, 6):
            events = self.fixture()
            events[index][2] += 1
            with self.subTest(sequence=index), self.assertRaises(JournalError):
                self.check(self.encoded(events))

    def test_bus_boundaries(self):
        events = self.fixture(True)
        for index in (2, len(events) - 2):
            broken = [event for number, event in enumerate(events) if number != index]
            with self.subTest(index=index), self.assertRaises(JournalError):
                self.check(self.encoded(broken, True))
        events.insert(3, [LOCK, 0, 0, b''])
        with self.assertRaises(JournalError):
            self.check(self.encoded(events, True))

    def test_missing_footer_or_trailing_records(self):
        events = self.fixture()
        for broken in (events[:-1], events + [events[-1]]):
            with self.assertRaises(JournalError):
                self.check(self.encoded(broken))

    def test_failed_guest_or_unsupported_event(self):
        events = self.fixture()
        events[-1][3] = struct.pack('<6Q', 3, 1, 1, 0, 0, 0)
        with self.assertRaises(JournalError):
            self.check(self.encoded(events))
        events = self.fixture()
        events[-2][3] = struct.pack('<4Q', 0x13, 0, 1, 0)
        with self.assertRaises(JournalError):
            self.check(self.encoded(events))


if __name__ == "__main__":
    unittest.main()
