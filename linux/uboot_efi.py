#!/usr/bin/env python3
"""Standard EBBR/UEFI boot chain and zero-modification Ubuntu .img tooling.

Supports booting unmodified upstream Ubuntu RISC-V .img images (GPT + ESP +
GRUB BOOTRISCV64.EFI + upstream vmlinuz/initrd.img + ext4 rootfs) via OpenSBI
+ U-Boot (EFI_LOADER) and Cloud-Init NoCloud (cidata) seed disks.
"""
import argparse
import json
from pathlib import Path
import shlex
import shutil
import subprocess
import sys

if __package__:
    from . import ebbr_cidata as cidata_tools
    from . import ebbr_firmware as firmware
    from . import ebbr_image as images
    from . import ebbr_netboot as netboot
    from . import ebbr_qemu as qemu
else:
    import ebbr_cidata as cidata_tools
    import ebbr_firmware as firmware
    import ebbr_image as images
    import ebbr_netboot as netboot
    import ebbr_qemu as qemu

# Preserve the original Python API for callers that also use this CLI.
create_cidata_image = cidata_tools.create_cidata_image
render_user_data = cidata_tools.render_user_data
render_meta_data = cidata_tools.render_meta_data
render_network_config = cidata_tools.render_network_config
verify_cidata = cidata_tools.verify_cidata
HOME = firmware.HOME
DEFAULT_DTS = firmware.DEFAULT_DTS
ROM_BASE = firmware.ROM_BASE
SLOTS = firmware.SLOTS
HEADER_ADDR = firmware.HEADER_ADDR
HEADER = firmware.HEADER
FW_SOURCE = firmware.FW_SOURCE
PACKAGE_MIRROR = firmware.PACKAGE_MIRROR
UPSTREAM = firmware.UPSTREAM
compile_dtb = firmware.compile_dtb
inject_rng_seed = firmware.inject_rng_seed
bundle_lock = firmware.bundle_lock
fetch_upstream = firmware.fetch_upstream
build_bootrom = firmware.build_bootrom
boot_header = firmware.boot_header
prepare_ebbr = firmware.prepare_ebbr
verify_bundle = firmware.verify_bundle
jtag_load_script = firmware.jtag_load_script
EFI_FALLBACK = images.EFI_FALLBACK
SECTOR_SIZE = images.SECTOR_SIZE
GPT_SIGNATURE = images.GPT_SIGNATURE
EXT4_SUPERBLOCK_OFFSET = images.EXT4_SUPERBLOCK_OFFSET
EXT4_MAGIC_OFFSET = images.EXT4_MAGIC_OFFSET
EXT4_MAGIC = images.EXT4_MAGIC
QCOW2_MAGIC = images.QCOW2_MAGIC
ESP_GUID = images.ESP_GUID
LINUX_FS_GUID = images.LINUX_FS_GUID
LINUX_ROOT_RISCV64_GUID = images.LINUX_ROOT_RISCV64_GUID
XBOOTLDR_GUID = images.XBOOTLDR_GUID
BIOS_BOOT_GUID = images.BIOS_BOOT_GUID
KNOWN_TYPE_GUIDS = images.KNOWN_TYPE_GUIDS
sha256_file = images.sha256_file
checked_digest = images.checked_digest
parse_gpt_guid = images.parse_gpt_guid
encode_gpt_guid = images.encode_gpt_guid
detect_image_format = images.detect_image_format
probe_filesystem = images.probe_filesystem
inspect_image = images.inspect_image
inspect_esp = images.inspect_esp
verify_image = images.verify_image
build_qemu_smoke_command = qemu.build_qemu_smoke_command
run_qemu_smoke = qemu.run_qemu_smoke
qemu_loader = qemu.qemu_loader
BOOT_EVIDENCE = qemu.BOOT_EVIDENCE
monitor_boot = qemu.monitor_boot
qemu_ebbr_command = qemu.qemu_ebbr_command
boot_qemu_ebbr = qemu.boot_qemu_ebbr
boot_qemu_netboot = qemu.boot_qemu_netboot
UBOOT_IMG_MAGIC = netboot.UBOOT_IMG_MAGIC
UBOOT_IMG_HEADER = netboot.UBOOT_IMG_HEADER
IH_OS_LINUX = netboot.IH_OS_LINUX
IH_ARCH_RISCV = netboot.IH_ARCH_RISCV
IH_TYPE_SCRIPT = netboot.IH_TYPE_SCRIPT
IH_COMP_NONE = netboot.IH_COMP_NONE
make_uboot_script_image = netboot.make_uboot_script_image
build_netboot_bootargs = netboot.build_netboot_bootargs
render_netboot_script = netboot.render_netboot_script
render_pxe_config = netboot.render_pxe_config
prepare_netboot = netboot.prepare_netboot
serve_tftp = netboot.serve_tftp

DEFAULT_BOOTCMD = (
    'for devtype in virtio nvme mmc; do '
    'if ${devtype} scan; then '
    'for devnum in 0 1 2 3; do '
    'if load ${devtype} ${devnum}:1 ${kernel_addr_r} EFI/BOOT/BOOTRISCV64.EFI; then '
    'bootefi ${kernel_addr_r} ${fdtcontroladdr}; '
    'fi; '
    'done; '
    'fi; '
    'done'
)


def _load_ssh_keys(key_paths, extra=None):
    keys = list(extra or [])
    for key_path in key_paths or []:
        keys.append(Path(key_path).read_text(encoding='utf-8').strip())
    return keys


def render_uboot_config(target='qemu-riscv64_smode_defconfig', bootcmd=None):
    """Render a U-Boot defconfig fragment for Raptor RVA23 EBBR/UEFI boot."""
    cmd = bootcmd or DEFAULT_BOOTCMD
    escaped_cmd = cmd.replace('\\', '\\\\').replace('"', '\\"')
    lines = [
        '# U-Boot defconfig fragment for Raptor RVA23 EBBR/UEFI boot',
        f'# Base defconfig: {target}',
        '#',
        '# Usage:',
        f'#   make ARCH=riscv CROSS_COMPILE=riscv64-linux-gnu- {target}',
        '#   scripts/kconfig/merge_config.sh -m .config raptor_rva23_efi.config',
        '#   make ARCH=riscv CROSS_COMPILE=riscv64-linux-gnu- olddefconfig',
        '#',
        '# Cache maintenance note (CONFIG_SYS_RISCV_ZICBOM):',
        '#   Legacy simulation profiles can require non-coherent DMA maintenance.',
        '#   Enable Zicbom cache maintenance in U-Boot when available in your',
        '#   U-Boot tree (CONFIG_SYS_RISCV_ZICBOM=y) so DMA buffers are flushed',
        '#   and invalidated across block/network transfers before ExitBootServices.',
        '',
        '# UEFI / EBBR loader and RNG protocol',
        'CONFIG_EFI_LOADER=y',
        'CONFIG_CMD_BOOTEFI=y',
        'CONFIG_EFI_RNG_PROTOCOL=y',
        'CONFIG_EFI_PARTITION=y',
        'CONFIG_DOS_PARTITION=y',
        'CONFIG_FS_FAT=y',
        'CONFIG_FS_EXT4=y',
        '',
        '# VirtIO MMIO devices (block, net, RNG)',
        'CONFIG_VIRTIO=y',
        'CONFIG_VIRTIO_MMIO=y',
        'CONFIG_VIRTIO_BLK=y',
        'CONFIG_VIRTIO_NET=y',
        'CONFIG_DM_RNG=y',
        'CONFIG_VIRTIO_RNG=y',
        '',
        '# PCIe ECAM + NVMe storage',
        'CONFIG_PCI=y',
        'CONFIG_PCI_HOST_GENERIC=y',
        'CONFIG_PCIE_ECAM_GENERIC=y',
        'CONFIG_NVME=y',
        'CONFIG_NVME_PCI=y',
        '',
        '# SDHCI storage',
        'CONFIG_MMC=y',
        'CONFIG_MMC_SDHCI=y',
        'CONFIG_MMC_SDHCI_SDMA=y',
        '',
        '# Zicbom non-coherent DMA cache maintenance (when supported by U-Boot)',
        'CONFIG_SYS_RISCV_ZICBOM=y',
        '',
        '# Boot EFI/BOOT/BOOTRISCV64.EFI with DTB pass-through',
        'CONFIG_USE_BOOTCOMMAND=y',
        f'CONFIG_BOOTCOMMAND="{escaped_cmd}"',
    ]
    return '\n'.join(lines) + '\n'


def write_uboot_config(output, target='qemu-riscv64_smode_defconfig', bootcmd=None):
    """Write the U-Boot defconfig fragment to output."""
    content = render_uboot_config(target=target, bootcmd=bootcmd)
    output = Path(output).resolve()
    output.parent.mkdir(parents=True, exist_ok=True)
    output.write_text(content, encoding='utf-8')
    return output


def create_bundle(
    output_dir,
    *,
    firmware,
    firmware_mode='fw_dynamic',
    uboot=None,
    dts=DEFAULT_DTS,
    cidata=None,
    cidata_options=None,
    rng_seed=None,
):
    """Package OpenSBI, optional U-Boot, DTB with rng-seed, cidata, and manifest."""
    if firmware_mode not in ('fw_dynamic', 'fw_payload'):
        raise ValueError(f'invalid firmware_mode: {firmware_mode}')
    firmware = Path(firmware).resolve()
    if not firmware.is_file():
        raise FileNotFoundError(f'firmware binary not found: {firmware}')

    output_dir = Path(output_dir).resolve()
    output_dir.mkdir(parents=True, exist_ok=True)

    fw_name = 'fw_dynamic.bin' if firmware_mode == 'fw_dynamic' else 'fw_payload.bin'
    fw_dest = output_dir / fw_name
    shutil.copyfile(firmware, fw_dest)
    bundled_files = [fw_name]

    if uboot is not None:
        uboot_src = Path(uboot).resolve()
        if not uboot_src.is_file():
            raise FileNotFoundError(f'U-Boot binary not found: {uboot_src}')
        shutil.copyfile(uboot_src, output_dir / 'u-boot.bin')
        bundled_files.append('u-boot.bin')

    dtb_name = 'raptor-rva23-uefi.dtb'
    dtb_dest = output_dir / dtb_name
    compile_dtb(dts, dtb_dest)
    seed_bytes = inject_rng_seed(dtb_dest, seed=rng_seed)
    bundled_files.append(dtb_name)

    cidata_name = 'cidata.img'
    cidata_dest = output_dir / cidata_name
    if cidata is not None:
        cidata_src = Path(cidata).resolve()
        if not cidata_src.is_file():
            raise FileNotFoundError(f'cidata image not found: {cidata_src}')
        shutil.copyfile(cidata_src, cidata_dest)
        cidata_info = {'source': str(cidata_src)}
    else:
        opts = dict(cidata_options or {})
        cidata_info = create_cidata_image(cidata_dest, **opts)
    bundled_files.append(cidata_name)

    manifest = {
        'schema': 'raptor-uboot-efi-bundle-v1',
        'firmware_mode': firmware_mode,
        'dts_source': Path(dts).name,
        'rng_seed_injected': True,
        'rng_seed_bytes': len(seed_bytes),
        'cidata': cidata_info,
        'files': {name: sha256_file(output_dir / name) for name in bundled_files},
    }
    manifest_path = output_dir / 'manifest.json'
    manifest_path.write_text(json.dumps(manifest, indent=2) + '\n', encoding='utf-8')
    return manifest


def _cmd_cidata(args):
    keys = _load_ssh_keys(args.ssh_key, args.ssh_key_text)
    net_cfg = None
    if args.network_config:
        net_cfg = Path(args.network_config).read_text(encoding='utf-8')
    info = create_cidata_image(
        args.output,
        fmt=args.format,
        instance_id=args.instance_id,
        hostname=args.hostname,
        username=args.user,
        report_boot=args.report_boot,
        ssh_authorized_keys=keys,
        password=args.password,
        serial_autologin=not args.no_serial_autologin,
        autologin_user=args.autologin_user,
        systemd_start_timeout=args.systemd_start_timeout,
        systemd_device_timeout=args.systemd_device_timeout,
        ntp_servers=args.ntp_server,
        network_config=net_cfg,
        include_network_config=not args.no_network_config,
    )
    print(json.dumps(info, indent=2))


def _cmd_inspect_img(args):
    report = inspect_image(args.image)
    print(json.dumps(report, indent=2))
    if args.require_uefi and not report['uefi_bootable']:
        sys.exit(1)


def _cmd_uboot_config(args):
    content = render_uboot_config(target=args.target, bootcmd=args.bootcmd)
    if str(args.output) == '-':
        sys.stdout.write(content)
    else:
        path = write_uboot_config(args.output, target=args.target, bootcmd=args.bootcmd)
        print(f'Wrote U-Boot config fragment: {path}')


def _cmd_bundle(args):
    cidata_opts = None
    if args.cidata is None:
        cidata_opts = {
            'fmt': args.cidata_format,
            'hostname': args.hostname,
            'username': args.user,
            'ssh_authorized_keys': _load_ssh_keys(args.ssh_key),
            'password': args.password,
        }
    manifest = create_bundle(
        args.output,
        firmware=args.firmware,
        firmware_mode=args.firmware_mode,
        uboot=args.uboot,
        dts=args.dts,
        cidata=args.cidata,
        cidata_options=cidata_opts,
    )
    print(json.dumps(manifest, indent=2))


def _cmd_qemu_smoke(args):
    disk_fmt = args.disk_format or detect_image_format(args.disk)
    cmd = build_qemu_smoke_command(
        bios=args.bios,
        kernel=args.kernel,
        dtb=args.dtb,
        disk=args.disk,
        disk_format=disk_fmt,
        cidata=args.cidata,
        cpu=args.cpu,
        memory=args.memory,
        smp=args.smp,
        snapshot=not args.no_snapshot,
    )
    if args.run:
        result = run_qemu_smoke(cmd, timeout=args.timeout)
        print(json.dumps({'command': cmd, **result}, indent=2))
        if result['timed_out'] or result['returncode'] != 0:
            sys.exit(1)
    elif args.json:
        print(json.dumps({'command': cmd}, indent=2))
    else:
        print(shlex.join(cmd))


def build_parser():
    """Build the CLI argument parser."""
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest='command', required=True)

    p_ci = sub.add_parser('cidata', help='Generate a Cloud-Init NoCloud cidata seed disk')
    p_ci.add_argument('-o', '--output', type=Path, required=True, help='Output image path')
    p_ci.add_argument('--format', choices=('auto', 'iso', 'vfat', 'fat16'), default='auto')
    p_ci.add_argument('--instance-id', default='raptor-nocloud-01')
    p_ci.add_argument('--hostname', default='raptor')
    p_ci.add_argument('--user', default='ubuntu')
    p_ci.add_argument('--ssh-key', type=Path, action='append', help='SSH public key file')
    p_ci.add_argument('--ssh-key-text', action='append', help='Inline SSH public key')
    p_ci.add_argument('--password', help='Optional login password')
    p_ci.add_argument('--autologin-user', default='root')
    p_ci.add_argument('--no-serial-autologin', action='store_true')
    p_ci.add_argument('--systemd-start-timeout', type=int, default=600)
    p_ci.add_argument('--systemd-device-timeout', type=int, default=1800)
    p_ci.add_argument('--ntp-server', action='append', help='NTP server hostname/IP')
    p_ci.add_argument('--network-config', type=Path, help='Custom network-config YAML')
    p_ci.add_argument('--no-network-config', action='store_true')
    p_ci.add_argument('--report-boot', action='store_true',
                      help='Report the EFI root and seed devices on ttyS0')
    p_ci.set_defaults(func=_cmd_cidata)

    p_ins = sub.add_parser('inspect-img', help='Inspect GPT/ESP/ext4 layout of an Ubuntu .img')
    p_ins.add_argument('image', type=Path, help='Path to raw or qcow2 disk image')
    p_ins.add_argument('--require-uefi', action='store_true',
                       help='Exit non-zero if ESP or ext4 root is missing')
    p_ins.set_defaults(func=_cmd_inspect_img)

    p_ub = sub.add_parser('uboot-config', help='Generate U-Boot EFI defconfig fragment')
    p_ub.add_argument('-o', '--output', default='raptor_rva23_efi.config',
                      help='Output path (or - for stdout)')
    p_ub.add_argument('--target', default='qemu-riscv64_smode_defconfig')
    p_ub.add_argument('--bootcmd', help='Override CONFIG_BOOTCOMMAND')
    p_ub.set_defaults(func=_cmd_uboot_config)

    p_bun = sub.add_parser('bundle', help='Package OpenSBI, DTB (with rng-seed), and cidata')
    p_bun.add_argument('-o', '--output', type=Path, required=True, help='Bundle directory')
    p_bun.add_argument('--firmware', type=Path, required=True,
                       help='OpenSBI fw_dynamic.bin or fw_payload.bin')
    p_bun.add_argument('--firmware-mode', choices=('fw_dynamic', 'fw_payload'),
                       default='fw_dynamic')
    p_bun.add_argument('--uboot', type=Path, help='Optional U-Boot binary (for fw_dynamic)')
    p_bun.add_argument('--dts', type=Path, default=DEFAULT_DTS)
    p_bun.add_argument('--cidata', type=Path, help='Existing cidata image (generated if omitted)')
    p_bun.add_argument('--cidata-format', choices=('auto', 'iso', 'vfat', 'fat16'), default='auto')
    p_bun.add_argument('--hostname', default='raptor')
    p_bun.add_argument('--user', default='ubuntu')
    p_bun.add_argument('--ssh-key', type=Path, action='append')
    p_bun.add_argument('--password')
    p_bun.set_defaults(func=_cmd_bundle)

    p_qs = sub.add_parser('qemu-smoke', help='Construct or run QEMU virt UEFI smoke command')
    p_qs.add_argument('--bios', type=Path, required=True, help='OpenSBI firmware path')
    p_qs.add_argument('--kernel', type=Path, help='Optional U-Boot binary (with fw_dynamic)')
    p_qs.add_argument('--dtb', type=Path, help='Optional DTB path')
    p_qs.add_argument('--disk', type=Path, required=True, help='Ubuntu .img or synthetic GPT disk')
    p_qs.add_argument('--disk-format', choices=('raw', 'qcow2'))
    p_qs.add_argument('--cidata', type=Path, help='Optional cidata seed image')
    p_qs.add_argument('--cpu', default='rva23s64')
    p_qs.add_argument('--memory', default='2G')
    p_qs.add_argument('--smp', type=int, default=1)
    p_qs.add_argument('--no-snapshot', action='store_true')
    p_qs.add_argument('--run', action='store_true', help='Execute QEMU instead of printing')
    p_qs.add_argument('--timeout', type=int, default=60)
    p_qs.add_argument('--json', action='store_true')
    p_qs.set_defaults(func=_cmd_qemu_smoke)

    fetch = sub.add_parser('fetch-upstream', help='Fetch and verify pinned stock Ubuntu packages')
    fetch.add_argument('-o', '--output', type=Path, required=True)
    fetch.add_argument('--mirror', default=PACKAGE_MIRROR)
    fetch.set_defaults(func=lambda a: fetch_upstream(a.output, a.mirror))

    rom = sub.add_parser('ebbr-bootrom', help='Build the RV64 reset ROM and dynamic info')
    prep = sub.add_parser('prepare-ebbr', help='Stage verified stock firmware and hardware DTB')
    for p in (rom, prep):
        p.add_argument('-o', '--output', type=Path, required=True)
        p.add_argument('--cross', default='riscv64-unknown-elf-')
        p.add_argument('--flash-header', type=lambda s: int(s, 0), default=0)
        p.add_argument('--smp', action='store_true',
                       help='Release secondary harts into OpenSBI HSM after hart 0 loads slots')
    rom.set_defaults(func=lambda a: build_bootrom(a.output, a.cross, a.flash_header, smp=a.smp))

    upstream = sub.add_parser('verify-upstream', help='Check both stock firmware binaries')
    for p in (prep, upstream):
        p.add_argument('--firmware', type=Path, default=Path('/') / UPSTREAM['fw_dynamic.bin'][2])
        p.add_argument('--uboot', type=Path, default=Path('/') / UPSTREAM['u-boot.bin'][2])
        p.add_argument('--opensbi-sha256', default=UPSTREAM['fw_dynamic.bin'][3])
        p.add_argument('--uboot-sha256', default=UPSTREAM['u-boot.bin'][3])
    upstream.set_defaults(func=lambda a: {
        'fw_dynamic.bin': checked_digest(a.firmware, a.opensbi_sha256),
        'u-boot.bin': checked_digest(a.uboot, a.uboot_sha256),
    })
    prep.add_argument('--dts', type=Path, default=DEFAULT_DTS)
    prep.add_argument('--cidata', type=Path)
    prep.set_defaults(func=lambda a: prepare_ebbr(
        a.output, a.firmware, a.uboot, dts=a.dts, cidata=a.cidata, cross=a.cross,
        flash_header=a.flash_header, opensbi_sha256=a.opensbi_sha256,
        uboot_sha256=a.uboot_sha256, smp=a.smp))

    verify = sub.add_parser('verify-image', help='Check GPT, ext4, fallback RV64 EFI and SHA-256')
    verify.add_argument('image', type=Path)
    verify.add_argument('--sha256', help='Expected published digest of the input file')
    verify.set_defaults(func=lambda a: verify_image(a.image, a.sha256))

    jtag = sub.add_parser('jtag-load-script', help='Generate a hart 0 OpenOCD SBA load script')
    jtag.add_argument('--bundle', type=Path, required=True)
    jtag.add_argument('-o', '--output', type=Path)
    jtag.set_defaults(func=lambda a: jtag_load_script(a.bundle, a.output or a.bundle / 'load.tcl'))

    boot = sub.add_parser('boot-qemu-ebbr', help='Run the reset ROM through Ubuntu NoCloud')
    boot.add_argument('--bundle', type=Path, required=True)
    boot.add_argument('--disk', type=Path, required=True)
    boot.add_argument('--cpu', default='rva23s64')
    boot.add_argument('--timeout', type=int, default=600)
    boot.set_defaults(func=lambda a: boot_qemu_ebbr(a.bundle, a.disk, cpu=a.cpu, timeout=a.timeout))

    pxe = sub.add_parser('pxe-prepare',
                         help='Stage stock U-Boot TFTP/PXE netboot root (boot.scr.uimg)')
    pxe.add_argument('-o', '--output', type=Path, required=True, help='TFTP root directory')
    pxe.add_argument('--kernel', type=Path, required=True, help='Linux Image path')
    pxe.add_argument('--initrd', type=Path, help='Optional initrd.img path')
    pxe.add_argument('--dtb', type=Path, help='Optional override DTB path')
    pxe.add_argument('--dts', type=Path, help='Optional override DTS path to compile')
    pxe.add_argument('--root-mode', choices=('initrd', 'nfs', 'disk'), default='initrd')
    pxe.add_argument('--nfs-server', default='192.168.50.1')
    pxe.add_argument('--nfs-root', default='/srv/nfs/raptor')
    pxe.add_argument('--root-device', default='/dev/vda1')
    pxe.add_argument('--bootargs', default='', help='Extra kernel command-line parameters')
    pxe.set_defaults(func=lambda a: prepare_netboot(
        a.output, a.kernel, initrd=a.initrd, dtb=a.dtb, dts=a.dts,
        root_mode=a.root_mode, nfs_server=a.nfs_server, nfs_root=a.nfs_root,
        root_device=a.root_device, extra_bootargs=a.bootargs))

    tftp = sub.add_parser('tftp-serve',
                          help='Serve a prepared U-Boot netboot root over RFC 2348 TFTP')
    tftp.add_argument('--root', type=Path, required=True, help='TFTP root directory')
    tftp.add_argument('--host', default='0.0.0.0')
    tftp.add_argument('--port', type=int, default=69)
    tftp.set_defaults(func=lambda a: serve_tftp(a.root, host=a.host, port=a.port))

    qnet = sub.add_parser('boot-qemu-netboot',
                          help='Boot ebbr_bootrom -> OpenSBI -> U-Boot TFTP netboot in QEMU')
    qnet.add_argument('--bundle', type=Path, required=True)
    qnet.add_argument('--tftp-root', type=Path, required=True)
    qnet.add_argument('--disk', type=Path, help='Optional snapshot VirtIO-Blk root disk')
    qnet.add_argument('--cpu', default='rv64')
    qnet.add_argument('--smp', type=int, default=2)
    qnet.add_argument('--memory', default='2G')
    qnet.add_argument('--ssh-port', type=int, default=0)
    qnet.add_argument('--log', type=Path, help='Save verbatim serial output to this file')
    qnet.add_argument('--timeout', type=int, default=180)
    qnet.set_defaults(func=lambda a: boot_qemu_netboot(
        a.bundle, a.tftp_root, cpu=a.cpu, smp=a.smp, memory=a.memory,
        disk=a.disk, ssh_port=a.ssh_port, log_path=a.log, timeout=a.timeout))

    return parser


def main(argv=None):
    parser = build_parser()
    args = parser.parse_args(argv)
    try:
        result = args.func(args)
    except (OSError, ValueError, RuntimeError, subprocess.SubprocessError) as exc:
        parser.exit(1, f'{parser.prog}: {exc}\n')
    if result is not None:
        print(json.dumps(result, indent=2))


if __name__ == '__main__':
    main()
