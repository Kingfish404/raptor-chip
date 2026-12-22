"""QEMU virt devices, EBBR reset handoff and serial boot checks."""
from contextlib import contextmanager, nullcontext
import fcntl
import os
from pathlib import Path
import re
import selectors
import shutil
import subprocess
import sys
import tempfile
import time

if __package__:
    from . import ebbr_firmware as fw
    from .ebbr_image import checked_digest, detect_image_format, verify_image
else:
    import ebbr_firmware as fw
    from ebbr_image import checked_digest, detect_image_format, verify_image


def virt_command(cpu, memory, smp, *, interactive=False, bios='none',
                 modern=True, no_reboot=True, qemu_bin='qemu-system-riscv64'):
    cmd = [qemu_bin, '-machine', 'virt', '-cpu', cpu, '-m', str(memory), '-smp', str(smp)]
    if interactive:
        cmd += ['-nographic']
    else:
        cmd += ['-display', 'none', '-serial', 'stdio', '-monitor', 'none']
    if modern:
        cmd += ['-global', 'virtio-mmio.force-legacy=false']
    if no_reboot:
        cmd.append('-no-reboot')
    return cmd + ['-bios', str(bios)]


def user_network(ssh_port=0, *, mac=None, bus=None, tftp_root=None):
    netdev = 'user,id=net0'
    if tftp_root:
        root = str(tftp_root).replace(',', ',,')
        netdev += f',tftp={root},bootfile=boot.scr.uimg'
    if ssh_port:
        netdev += f',hostfwd=tcp:127.0.0.1:{ssh_port}-:22'
    device = 'virtio-net-device,netdev=net0'
    if mac:
        device += f',mac={mac}'
    if bus is not None:
        device += f',bus=virtio-mmio-bus.{bus}'
    return ['-netdev', netdev, '-device', device]


def block_device(path, fmt, name, *, readonly=False, bus=None):
    file = str(path).replace(',', ',,')
    drive = f'file={file},format={fmt},if=none'
    if readonly:
        drive += ',readonly=on'
    device = f'virtio-blk-device,drive={name}'
    if bus is not None:
        device += f',bus=virtio-mmio-bus.{bus}'
    return ['-drive', f'{drive},id={name}', '-device', device]


def build_qemu_smoke_command(
    *,
    bios,
    disk,
    kernel=None,
    dtb=None,
    disk_format='raw',
    cidata=None,
    cpu='rva23s64',
    memory='2G',
    smp=1,
    snapshot=True,
    ssh_port=0,
    qemu_bin='qemu-system-riscv64',
):
    """Pin the four MMIO slots so NoCloud evidence distinguishes root and seed."""
    cmd = virt_command(cpu, memory, smp, interactive=True, bios=bios, qemu_bin=qemu_bin)
    if kernel is not None:
        cmd += ['-kernel', str(kernel)]
    if dtb is not None:
        cmd += ['-dtb', str(dtb)]
    if snapshot:
        cmd.append('-snapshot')
    cmd += block_device(disk, disk_format, 'osdisk', bus=0)
    if cidata is not None:
        cmd += block_device(cidata, 'raw', 'cidata', readonly=True, bus=3)
    cmd += user_network(ssh_port, bus=1)
    cmd += [
        '-object', 'rng-random,filename=/dev/urandom,id=rng0',
        '-device', 'virtio-rng-device,rng=rng0,bus=virtio-mmio-bus.2',
    ]
    return cmd


def run_qemu_smoke(command, timeout=60):
    """Execute a QEMU smoke command with a timeout and return status/output."""
    try:
        proc = subprocess.run(
            command,
            stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            timeout=timeout,
            check=False,
        )
        return {
            'returncode': proc.returncode,
            'timed_out': False,
            'output': proc.stdout.decode('utf-8', errors='replace'),
        }
    except subprocess.TimeoutExpired as exc:
        out = exc.stdout or b''
        if isinstance(out, bytes):
            out = out.decode('utf-8', errors='replace')
        return {
            'returncode': None,
            'timed_out': True,
            'output': out,
        }


def qemu_loader(path, addr, *, reset_pc=False):
    file = str(path).replace(',', ',,')
    device = f'loader,file={file},addr={addr:#x},force-raw=on'
    return ['-device', device + (',cpu-num=0' if reset_pc else '')]


BOOT_EVIDENCE = {
    'OpenSBI': rb'OpenSBI v[0-9]',
    'U-Boot': rb'U-Boot 20[0-9]{2}\.',
    'UEFI': rb'efi: EFI v[^\r\n]+by Das U-Boot',
    'GRUB': rb'GNU GRUB|Welcome to GRUB',
    'generic kernel': rb'Linux version [^ ]+-generic ',
    'initrd': rb'Booting initrd of Ubuntu|efi: [^\r\n]*INITRD=0x',
    'NoCloud': (rb'EBBR NoCloud root=ext4 os=/[^ ]*10001000[^ ]*/block/vd[a-z]+/vd[a-z]+[0-9]+ '
                rb'seed=/[^\r\n ]*10004000[^\r\n ]*/block/vd[a-z]+\r*\n'),
}


def watch_boot(command, seconds, patterns, *, console=None, log_path=None, stop_at=None):
    """Record first matches across read boundaries and stop at one marker or all of them."""
    if console is None:
        console = sys.stdout.buffer
    if log_path:
        log_path = Path(log_path)
        log_path.parent.mkdir(parents=True, exist_ok=True)
    started = time.monotonic()
    deadline = started + seconds
    seen = {}
    total = 0
    tail = b''
    with (log_path.open('wb') if log_path else nullcontext()) as log, \
            selectors.DefaultSelector() as poll, \
            subprocess.Popen(command, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                             stderr=subprocess.STDOUT) as proc:
        poll.register(proc.stdout, selectors.EVENT_READ)
        try:
            while len(seen) < len(patterns) and stop_at not in seen:
                left = deadline - time.monotonic()
                if left <= 0 or not poll.select(left):
                    break
                chunk = os.read(proc.stdout.fileno(), 16384)
                if not chunk:
                    break
                console.write(chunk)
                console.flush()
                if log:
                    log.write(chunk)
                total += len(chunk)
                text = tail + chunk
                now = round(time.monotonic() - started, 2)
                for name, pattern in patterns.items():
                    if name not in seen and re.search(pattern, text):
                        seen[name] = now
                tail = text[-1024:]
        finally:
            proc.terminate()
            try:
                proc.wait(timeout=5)
            except subprocess.TimeoutExpired:
                proc.kill()
    return seen, total


def monitor_boot(command, seconds, console, grub_identified):
    patterns = dict(BOOT_EVIDENCE)
    if grub_identified:
        del patterns['GRUB']
    seen, _ = watch_boot(command, seconds, patterns, console=console)
    pending = [key for key in patterns if key not in seen]
    if pending:
        raise RuntimeError('QEMU boot missing serial evidence for ' + ', '.join(pending))


@contextmanager
def virt_handoff(bundle, base, *, smp=1, require_isa=False, disk=None, snapshot=True, cidata=None):
    """Use virt's own FDT. Keep the verified slots, header and overlays live until exit."""
    bundle = Path(bundle)
    command = base.copy()
    with fw.bundle_lock(bundle, fcntl.LOCK_SH), tempfile.TemporaryDirectory() as tmp:
        manifest = fw.verify_bundle(bundle)
        if smp > 1 and not manifest.get('smp'):
            raise ValueError(f'bundle {bundle} needs EBBR_SMP=1 for smp={smp}')
        if disk is not None:
            disk = Path(disk).resolve()
            fmt = detect_image_format(disk)
            if snapshot and shutil.which('qemu-img'):
                overlay = Path(tmp) / 'disk-overlay.qcow2'
                subprocess.run(['qemu-img', 'create', '-q', '-f', 'qcow2',
                                '-b', disk, '-F', fmt, overlay], check=True)
                disk, fmt = overlay, 'qcow2'
            elif snapshot:
                command.append('-snapshot')
            command += block_device(disk, fmt, 'hd0')
        if cidata is not None:
            command += block_device(Path(cidata).resolve(), 'raw', 'hd1', readonly=True)

        dtb = Path(tmp) / 'virt.dtb'
        dump = command.copy()
        dump[dump.index('virt')] += f',dumpdtb={dtb}'
        subprocess.run(dump, stdin=subprocess.DEVNULL, check=True, timeout=30)
        if require_isa and subprocess.run(
            ['fdtget', dtb, '/cpus/cpu@0', 'riscv,isa-extensions'], capture_output=True
        ).returncode:
            raise RuntimeError('QEMU virt needs riscv,isa-extensions for Ubuntu 26. '
                               'Use a recent QEMU with -cpu rva23s64')
        paths, data = fw.firmware_slots(bundle, dtb)
        header = Path(tmp) / 'ebbr.header'
        header.write_bytes(data)
        command += qemu_loader(bundle / 'ebbr_bootrom.bin', fw.ROM_BASE, reset_pc=True)
        for hart in range(1, smp):
            command += ['-device', f'loader,addr={fw.ROM_BASE:#x},cpu-num={hart}']
        for name, addr in fw.SLOTS.items():
            command += qemu_loader(paths[name], addr)
        command += qemu_loader(header, fw.HEADER_ADDR)
        yield command


@contextmanager
def qemu_ebbr_command(bundle, disk, *, cpu='rva23s64', memory='4G', snapshot=True,
                      ssh_port=0):
    base = build_qemu_smoke_command(
        bios='none', disk=disk, disk_format=detect_image_format(disk),
        cidata=Path(bundle) / 'cidata.img', cpu=cpu, memory=memory,
        snapshot=snapshot, ssh_port=ssh_port,
    )
    with virt_handoff(bundle, base, require_isa=True) as command:
        yield command


def boot_qemu_ebbr(bundle, disk, *, cpu='rva23s64', timeout=600):
    report = verify_image(disk)
    try:
        with qemu_ebbr_command(bundle, disk, cpu=cpu) as command:
            monitor_boot(command, timeout, sys.stdout.buffer, report['efi']['matches_ubuntu_grub'])
    finally:
        checked_digest(Path(disk), report['sha256_before'])
    return {'booted': list(BOOT_EVIDENCE),
            'efi': report['efi'],
            'sha256_after_boot': report['sha256_before']}


def boot_qemu_netboot(bundle, tftp_root, *, cpu='rv64', smp=2, memory='2G',
                      disk=None, ssh_port=0, log_path=None, timeout=180,
                      ready_pattern=rb'(?i)(login:|~ #|/ #)'):
    """Boot ebbr_bootrom -> stock OpenSBI -> stock U-Boot -> TFTP netboot in QEMU."""
    bundle = Path(bundle)
    tftp_root = Path(tftp_root).resolve()
    if not (tftp_root / 'boot.scr.uimg').is_file():
        raise ValueError(f'missing boot.scr.uimg in {tftp_root}; run pxe-prepare first')
    base = virt_command(cpu, memory, smp, modern=False)
    base += user_network(ssh_port, tftp_root=tftp_root)
    base += ['-device', 'virtio-rng-device']
    with virt_handoff(bundle, base, smp=smp, disk=disk) as command:
        milestones = {
            'opensbi': rb'OpenSBI v\d',
            'uboot': rb'U-Boot \d{4}\.\d{2}',
            'dhcp': rb'DHCP client bound to address',
            'tftp_script': rb"Filename 'boot\.scr\.uimg'",
            'linux': rb'Linux version \d+\.\d+',
            'ready': ready_pattern,
        }
        seen, total = watch_boot(command, timeout, milestones, log_path=log_path)
        missing = [k for k in milestones if k not in seen]
        if missing:
            raise RuntimeError('QEMU netboot missing milestones: ' + ', '.join(missing))
        return {'milestones_s': seen, 'bytes_logged': total,
                'smp': smp, 'tftp_root': str(tftp_root)}
