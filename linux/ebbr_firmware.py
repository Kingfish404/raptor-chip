"""Pinned OpenSBI and U-Boot, RV64 reset ROM and verified EBBR bundles."""
from contextlib import contextmanager
import fcntl
import json
import os
from pathlib import Path
import re
import shutil
import struct
import subprocess
import tempfile

if __package__:
    from .ebbr_cidata import create_cidata_image, verify_cidata
    from .ebbr_image import checked_digest, sha256_file
else:
    from ebbr_cidata import create_cidata_image, verify_cidata
    from ebbr_image import checked_digest, sha256_file

HOME = Path(__file__).resolve().parent
DEFAULT_DTS = HOME / 'dts' / 'raptor-rva23-uefi.dts'

UPSTREAM_DIR = HOME / 'build/ebbr-upstream'
KU5P_DTS = HOME / 'dts/raptor-ku5p-ebbr.dts'
KU15P_DTS = HOME / 'dts/raptor-ku15p-ebbr.dts'
KU15P_SMP2_DTS = HOME / 'dts/raptor-ku15p-ebbr-smp2.dts'

ROM_BASE = 0x20000000
SLOTS = {'fw_dynamic.bin': 0x80000000, 'u-boot.bin': 0x80200000, 'ebbr.dtb': 0x82000000}
HEADER_ADDR = 0x82200000
HEADER = struct.Struct('<4sIIIQQ')
FW_SOURCE = HOME.parent / 'fpga/common/firmware'
PACKAGE_MIRROR = 'https://archive.ubuntu.com/ubuntu'
# Pinned Ubuntu archive Packages SHA256, member path and SHA256 of the unpacked binary.
UPSTREAM = {
    'fw_dynamic.bin': (
        'pool/main/o/opensbi/opensbi_1.9-1_all.deb',
        'e2fceb4dd4ce04047b2920777c29416216e76d407137d07c38ce621421ea791e',
        'usr/lib/riscv64-linux-gnu/opensbi/generic/fw_dynamic.bin',
        '1f86f0e54245801ef3774e162202dfb8ff2da36bfd7fe5be4aecff944c6361c9',
    ),
    'u-boot.bin': (
        'pool/main/u/u-boot/u-boot-qemu_2025.10-0ubuntu6_all.deb',
        '4ec0fe846a6eb0a25328c9dec6ce2a0471d6791780ff2054fea7484680a4e69f',
        'usr/lib/u-boot/qemu-riscv64_smode/u-boot.bin',
        'aeac338f9c2b7dff1d81efdb8f2d4995cdf8ea069149bc754ce890859259832a',
    ),
}


def compile_dtb(dts_path, dtb_path, include_dir=None):
    """Compile a DTS file to DTB using dtc."""
    dts_path = Path(dts_path).resolve()
    dtb_path = Path(dtb_path).resolve()
    dtb_path.parent.mkdir(parents=True, exist_ok=True)
    inc = Path(include_dir).resolve() if include_dir else dts_path.parent
    dtc = shutil.which('dtc') or '/usr/bin/dtc'
    subprocess.run(
        [dtc, '-I', 'dts', '-O', 'dtb', '-i', str(inc), '-o', str(dtb_path), str(dts_path)],
        check=True,
    )
    return dtb_path


def inject_rng_seed(dtb_path, seed=None, *, size=32):
    """Inject fresh /chosen/rng-seed bytes (32 for UEFI, 64 for board payloads)."""
    if size not in (32, 64):
        raise ValueError('rng-seed size must be 32 or 64 bytes')
    seed_bytes = os.urandom(size) if seed is None else bytes(seed)
    if len(seed_bytes) != size:
        raise ValueError(f'rng-seed must be {size} bytes, got {len(seed_bytes)}')
    fdtput = shutil.which('fdtput') or '/usr/bin/fdtput'
    hex_bytes = [f'{b:02x}' for b in seed_bytes]
    subprocess.run(
        [fdtput, '-t', 'bx', str(dtb_path), '/chosen', 'rng-seed', *hex_bytes],
        check=True,
    )
    return seed_bytes


@contextmanager
def bundle_lock(directory, mode):
    fd = os.open(directory, os.O_RDONLY)
    try:
        fcntl.flock(fd, mode)
        yield
    finally:
        os.close(fd)


def fetch_upstream(output, mirror=PACKAGE_MIRROR):
    """Extract the two stock binaries from authenticated-by-digest archive packages."""
    output = Path(output)
    output.mkdir(parents=True, exist_ok=True)
    for name, (package, digest, member, binary_digest) in UPSTREAM.items():
        if (output / name).is_file() and sha256_file(output / name) == binary_digest:
            continue
        with tempfile.TemporaryDirectory(dir=output) as tmp:
            stage = Path(tmp)
            url = f'{mirror.rstrip("/")}/{package}'
            deb = stage / Path(package).name
            subprocess.run(['curl', '-fsSL', '--connect-timeout', '10', '--max-time', '120',
                            '--retry', '3', '-o', deb, url], check=True)
            checked_digest(deb, digest)
            subprocess.run(['dpkg-deb', '-x', deb, stage], check=True)
            binary = stage / member
            checked_digest(binary, binary_digest)
            binary.replace(output / name)


def ensure_ebbr_upstream(upstream_dir=UPSTREAM_DIR):
    """Reuse the verified pair or fetch only missing or mismatched binaries."""
    upstream_dir = Path(upstream_dir)
    fetch_upstream(upstream_dir)
    return upstream_dir / 'fw_dynamic.bin', upstream_dir / 'u-boot.bin'


def build_bootrom(output, cross='riscv64-unknown-elf-', flash_header=0, smp=False):
    if not 0 <= flash_header < 2**64 - HEADER.size or flash_header % 8:
        raise ValueError('flash header must be an aligned physical address')
    output = Path(output)
    output.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=output) as tmp:
        stage = Path(tmp)
        elf = stage / 'ebbr_bootrom.elf'
        subprocess.run([
            cross + 'gcc', '-march=rv64i_zicsr_zifencei', '-mabi=lp64', '-nostdlib',
            '-static', '-no-pie', '-Wl,--no-relax,--build-id=none',
            f'-DEBBR_FLASH_HEADER={flash_header:#x}',
            f'-DEBBR_SMP={1 if smp else 0}',
            '-T', FW_SOURCE / 'ebbr_bootrom.ld',
            FW_SOURCE / 'ebbr_bootrom.S', '-o', elf,
        ], check=True)
        rom = stage / 'ebbr_bootrom.bin'
        info = stage / 'fw_dynamic_info.bin'
        objcopy = [cross + 'objcopy', '-O', 'binary']
        subprocess.run([*objcopy, elf, rom], check=True)
        subprocess.run([*objcopy, '-j', '.dynamic_info', elf, info], check=True)
        data = rom.read_bytes()
        expected = struct.pack('<6Q', 0x4942534f, 2, 0x80200000, 1, 0, 0)
        if len(data) >= 512 or info.read_bytes() != expected:
            raise ValueError('unexpected BootROM size or fw_dynamic_info')
        words = struct.iter_unpack('<Q', data + bytes(-len(data) % 8))
        hexfile = stage / 'ebbr_bootrom.hex'
        hexfile.write_text(''.join(f'{word:016x}\n' for word, in words))
        with bundle_lock(output, fcntl.LOCK_EX):
            for file in (rom, hexfile, info):
                file.replace(output / file.name)


def boot_header(sizes, source=0):
    sizes = tuple(sizes)
    limits = list(SLOTS.values())[1:] + [HEADER_ADDR]
    for (name, start), end, size in zip(SLOTS.items(), limits, sizes, strict=True):
        if not 0 < size <= end - start:
            raise ValueError(f'{name} size {size} outside its DDR slot')
    if not 0 <= source <= 2**64 - sum(sizes):
        raise ValueError('packed source exceeds the physical address space')
    return HEADER.pack(b'EBBR', *sizes, source, 0)


def firmware_slots(bundle, dtb, *, source=0):
    """Bind the runtime DTB and compute its exact handoff header in ROM slot order."""
    paths = {name: dtb if name == 'ebbr.dtb' else bundle / name for name in SLOTS}
    sizes = [path.stat().st_size for path in paths.values()]
    return paths, boot_header(sizes, source)


def prepare_ebbr(output, firmware, uboot, *, dts=DEFAULT_DTS, cidata=None,
                 opensbi_sha256=None, uboot_sha256=None, cross='riscv64-unknown-elf-',
                 flash_header=0, smp=False, dtb=None):
    """Stage a complete bundle from a DTS or an already customized runtime DTB."""
    output = Path(output)
    output.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=output) as tmp:
        stage = Path(tmp)
        for name, src, digest in [('fw_dynamic.bin', firmware, opensbi_sha256),
                                  ('u-boot.bin', uboot, uboot_sha256)]:
            shutil.copyfile(src, stage / name)
            checked_digest(stage / name, digest or UPSTREAM[name][3])
        if dtb is None:
            compile_dtb(dts, stage / 'ebbr.dtb')
        else:
            shutil.copyfile(dtb, stage / 'ebbr.dtb')
        paths, header = firmware_slots(stage, stage / 'ebbr.dtb')
        (stage / 'ebbr.header').write_bytes(header)
        build_bootrom(stage, cross, flash_header, smp=smp)
        if flash_header:
            with (stage / 'ebbr.flash').open('wb') as stream:
                _, flash = firmware_slots(stage, stage / 'ebbr.dtb', source=flash_header + HEADER.size)
                stream.write(flash)
                for path in paths.values():
                    with path.open('rb') as payload:
                        shutil.copyfileobj(payload, stream)
        if cidata is None:
            create_cidata_image(stage / 'cidata.img', fmt='fat16', serial_autologin=False,
                                report_boot=True)
        else:
            shutil.copyfile(cidata, stage / 'cidata.img')
            verify_cidata(stage / 'cidata.img')
        files = {p.name: sha256_file(p) for p in sorted(stage.iterdir())}
        manifest = {'schema': 'raptor-ebbr-v1', 'dts': Path(dtb or dts).name, 'files': files,
                    'flash_header': flash_header, 'smp': bool(smp)}
        (stage / 'manifest.json').write_text(json.dumps(manifest, indent=2) + '\n')
        # Publish one writer's files and commit its manifest last.
        with bundle_lock(output, fcntl.LOCK_EX):
            flash = output / 'ebbr.flash'
            previous = output / 'manifest.json'
            if not flash_header and flash.is_file() and previous.is_file():
                old_files = json.loads(previous.read_text()).get('files', {})
                if old_files.get(flash.name) == sha256_file(flash):
                    flash.unlink()
            for name in (*files, 'manifest.json'):
                (stage / name).replace(output / name)
        return manifest


def verify_bundle(bundle):
    bundle = Path(bundle)
    manifest = json.loads((bundle / 'manifest.json').read_text())
    files = {*SLOTS, 'ebbr.header', 'ebbr_bootrom.bin', 'ebbr_bootrom.hex',
             'fw_dynamic_info.bin', 'cidata.img'}
    if manifest.get('flash_header'):
        files.add('ebbr.flash')
    if manifest.get('schema') != 'raptor-ebbr-v1' or set(manifest.get('files', {})) != files:
        raise ValueError('incomplete EBBR bundle')
    for name in files:
        checked_digest(bundle / name, manifest['files'][name])
    return manifest


def jtag_load_script(bundle, output):
    bundle, output = Path(bundle), Path(output)
    with bundle_lock(bundle, fcntl.LOCK_SH):
        verify_bundle(bundle)
    directory = os.path.relpath(bundle, output.parent)
    # Double-quoted Jim Tcl word, relative to the script, also works with spaces.
    directory = re.sub(r'([\\$"\[])', r'\\\1', directory)
    lines = ['# Source after selecting the board adapter and RISC-V hart 0 target.',
             f'set dir [file join [file dirname [info script]] "{directory}"]',
             'riscv set_mem_access sysbus', 'init', 'reset halt',
             f'mww {HEADER_ADDR:#x} 0']
    for name, addr in {**SLOTS, 'ebbr.header': HEADER_ADDR}.items():
        lines.append(f'load_image [file join $dir {name}] {addr:#x} bin')
        lines.append(f'verify_image [file join $dir {name}] {addr:#x} bin')
    lines.extend([f'resume {ROM_BASE:#x}', 'shutdown'])
    output.parent.mkdir(parents=True, exist_ok=True)
    output.write_text('\n'.join(lines) + '\n')
