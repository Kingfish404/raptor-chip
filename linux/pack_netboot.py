#!/usr/bin/env python3
"""Package project-built Linux artifacts for the matching LiteX DTB and CSR map."""
import argparse
import json
from pathlib import Path
import shutil
import sys
import tempfile

from build_linux import verify
from raptor_linux import HOME, kernel_offset, require, run, sha

LITEX = HOME.parent / 'fpga/litex'
sys.path.insert(0, str(LITEX / 'scripts'))
from add_linux_sdcard_dts import ensure_sdcard_dtb
from netboot_distro import ADDRESSES, persistence_bootargs, require_linux_ram, require_ram_root
from netboot_distro_publish import verify as verify_bundle
from netboot_names import name_bundle


def pack(artifacts, soc, csr, output, cross='riscv64-linux-gnu-', selector='LABEL=RAPTOR_DATA',
         persist_logs=False, compression='none'):
    source = verify(artifacts)
    require(source['profile'] == 'fpga', 'netboot requires the external-rootfs FPGA kernel profile')
    require(source['bits'] in (32, 64), 'unsupported XLEN')
    require(compression in ('none', 'gzip'), 'invalid compression')
    require(not output.exists(), 'netboot output must be a new directory')
    bits = source['bits']
    isa = run('fdtget', '-t', 's', soc, '/cpus/cpu@0', 'riscv,isa-base').strip()
    require(isa == f'rv{bits}i'.encode(), 'DTB XLEN mismatch')
    ram_size = require_linux_ram(soc, bits)
    config = (artifacts / 'kernel.config').read_text()
    for option in ('MMC_LITEX', 'MMC_BLOCK', 'EXT4_FS', 'REGULATOR_FIXED_VOLTAGE',
                   'SERIAL_LITEUART_CONSOLE', 'LITEX_LITEETH', 'BLK_DEV_INITRD',
                   'RISCV_ISA_ZICBOM', 'RISCV_DMA_NONCOHERENT'):
        require(f'CONFIG_{option}=y\n' in config, 'kernel lacks ' + option)
    require('CONFIG_INITRAMFS_SOURCE=""\n' in config, 'FPGA kernel must use external rootfs')
    rootfs = 'rootfs.cpio' if compression == 'none' else 'rootfs.cpio.gz'
    base = ADDRESSES['fw_dynamic.bin']
    offset = kernel_offset(artifacts / 'Image', bits, ADDRESSES['soc.dtb'] - base)
    addresses = dict(ADDRESSES, Image=base + offset)
    addresses[rootfs] = addresses.pop('rootfs.cpio.gz')
    extensions = run('fdtget', '-t', 's', soc, '/cpus/cpu@0', 'riscv,isa-extensions').decode().split()
    require({'f', 'd'} <= set(extensions), 'hard-float userspace requires F/D in the DTB')
    require('zicbom' in extensions, 'noncoherent SD DMA requires Zicbom in the DTB')
    block_size = int(run('fdtget', '-t', 'u', soc, '/cpus/cpu@0', 'riscv,cbom-block-size').strip())
    require(block_size > 0 and block_size & (block_size - 1) == 0, 'invalid DTB cache block size')
    require((artifacts / 'Image').stat().st_size < addresses['soc.dtb'] - addresses['Image'] and
            (artifacts / 'fw_dynamic.bin').stat().st_size < offset, 'download ranges overlap')
    size = (artifacts / rootfs).stat().st_size
    unpacked_size = (artifacts / 'rootfs.cpio').stat().st_size
    require_ram_root(ram_size, size, unpacked_size)
    bootargs = ('console=liteuart0,115200 earlycon=sbi rdinit=/sbin/raptor-init '
                'pty.legacy_count=0 random.trust_bootloader=on') + persistence_bootargs(selector, persist_logs)
    output.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix='.netboot-', dir=output.parent) as tmp:
        work = Path(tmp) / 'result'
        work.mkdir()
        for name in ('Image', 'fw_dynamic.bin', 'kernel.config', rootfs):
            shutil.copyfile(artifacts / name, work / name)
        csr_map = json.loads(csr.read_text())
        if 'sdcard_phy_card_detect' in csr_map.get('csr_registers', {}):
            ensure_sdcard_dtb(soc, csr_map, work / 'soc.dtb')
        else:
            # Some LiteX boards (including RK-XCKU5P-F) have no SD controller.
            # Their CSR-matched base DTB is already complete and must not be
            # rewritten with a nonexistent LiteSDCard device.
            shutil.copyfile(soc, work / 'soc.dtb')
        start = addresses[rootfs]
        for name, value in [('linux,initrd-start', start), ('linux,initrd-end', start + size)]:
            run('fdtput', '-t', 'x', work / 'soc.dtb', '/chosen', name, f'{value:x}')
        run('fdtput', '-t', 's', work / 'soc.dtb', '/chosen', 'bootargs', bootargs)
        elf = Path(tmp) / 'stage0.elf'
        abi = 'ilp32' if bits == 32 else 'lp64'
        run(cross + 'gcc', f'-march=rv{bits}imac_zicsr_zifencei', f'-mabi={abi}',
            '-nostdlib', '-nostartfiles', '-static', '-fno-pic', '-no-pie',
            f'-Wl,--build-id=none,-Ttext={addresses["stage0.bin"]:#x}', '-o', elf,
            LITEX / 'firmware/linux-fpga/netboot_dynamic.S')
        run(cross + 'objcopy', '-O', 'binary', elf, work / 'stage0.bin')
        require((work / 'stage0.bin').stat().st_size < 4096, 'stage0 is too large')
        record = {'schema': 'raptor-distro-netboot-v1', 'xlen': bits, 'distro': source['distro'],
                  'ram_size': ram_size, 'rootfs_unpacked_size': unpacked_size,
                  'startup_cmo_policy': 'menvcfg-cbie3-cbcfe1', 'board_validated': False,
                  'kernel_version': source['kernel_version'], 'rootfs_persistent': False,
                  'source_manifest_sha256': sha(artifacts / 'manifest.json'),
                  'source_dtb_sha256': sha(soc), 'sd_csr_sha256': sha(csr),
                  'kernel_config_sha256': sha(artifacts / 'kernel.config'),
                  'data_selector': selector, 'initramfs_file': rootfs, 'bootargs': bootargs,
                  'persistent_directories': ['/data', '/home', '/root'] + (['/var/log'] if persist_logs else []),
                  'files': {name: sha(work / name) for name in addresses}}
        relative = name_bundle(record)
        boot = {relative + '/' + name: hex(addr) for name, addr in addresses.items()}
        boot['addr'] = hex(addresses['stage0.bin'])
        (work / 'boot.json').write_text(json.dumps(boot, indent=2) + '\n')
        record['files']['boot.json'] = sha(work / 'boot.json')
        (work / 'bundle.json').write_text(json.dumps(record, indent=2) + '\n')
        for name in [*record['files'], 'bundle.json', 'kernel.config']:
            (work / name).chmod(0o444)
        verify_bundle(work)
        work.rename(output)
    print('BUNDLE=' + str(output) + '\nnetboot ' + relative + '/boot.json', flush=True)
    return output


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ('artifacts', 'soc', 'csr', 'output'):
        parser.add_argument('--' + name, type=Path, required=True)
    parser.add_argument('--cross', default='riscv64-linux-gnu-')
    parser.add_argument('--data-selector', default='LABEL=RAPTOR_DATA')
    parser.add_argument('--persist-logs', action='store_true')
    parser.add_argument('--compression', choices=('none', 'gzip'), default='none')
    args = parser.parse_args()
    pack(args.artifacts.resolve(), args.soc.resolve(), args.csr.resolve(), args.output.resolve(),
         args.cross, args.data_selector, args.persist_logs, args.compression)
