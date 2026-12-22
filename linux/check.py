#!/usr/bin/env python3
"""QEMU smoke/persistence test; all disks are newly created regular files in /tmp."""
import argparse
import json
from pathlib import Path
import selectors
import subprocess
import tempfile
import time
import sys

from build_linux import verify

BOOTARGS = 'console=ttyS0 earlycon=sbi rdinit=/sbin/raptor-init'


def record_for(artifacts):
    if (artifacts / 'bundle.json').exists():
        sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'fpga/litex/scripts'))
        from netboot_distro_publish import verify as verify_bundle
        record = dict(verify_bundle(artifacts))
        record.update(bits=record['xlen'], profile='netboot', ram_mib=1024)
    else:
        record = verify(artifacts)
    return record


def guest_command(bits, phase, owner, peers):
    checks = [f'test "$(uname -m)" = riscv{bits}']
    saved = ('/root/raptor-check', '/home/raptor-check')
    if phase == 'first':
        checks.append('test -s /run/raptor-persist/ready')
        checks.extend(f'echo {owner} > {path}' for path in saved)
        checks += [f'echo shared > /data/shared/{owner}', 'echo ram > /etc/raptor-check', 'sync']
    elif phase == 'second':
        checks.extend(f'test "$(cat {path})" = {owner}' for path in saved)
        checks.append('test ! -e /etc/raptor-check')
        checks.extend(f'test -s /data/shared/{peer}' for peer in peers)
    else:
        checks += ['test -f /run/raptor-persist/status',
                   'test ! -e /run/raptor-persist/ready',
                   'grep -q " /data tmpfs ro" /proc/mounts', '! touch /data/must-fail']
    checks += ['ip link show eth0', 'cat /etc/os-release']
    return ('( set -eu; ' + '; '.join(checks) + '; ); rc=$?; '
            'printf "\\nRAPTOR_CHECK=%s\\n" "$rc"; sync; /bin/busybox poweroff -f\n')


def boot(artifacts, work, phase, disk=None, peers=()):
    record = record_for(artifacts)
    bits, profile = record['bits'], record['profile']
    owner = f'rv{bits}-{record["distro"]}'
    argv = [f'qemu-system-riscv{bits}', '-M', 'virt', '-cpu', f'rv{bits},h=false,sstc=false,svadu=false,zicbom=true',
            '-m', str(record['ram_mib']) + 'M', '-smp', '1', '-nographic',
            '-netdev', 'user,id=net0,restrict=on', '-device', 'virtio-net-device,netdev=net0']
    if profile == 'sim':
        argv += ['-bios', str(artifacts / 'fw_payload.bin')]
    elif profile == 'fpga':
        argv += ['-bios', str(artifacts / 'fw_dynamic.bin'), '-kernel', str(artifacts / 'Image'),
                 '-initrd', str(artifacts / 'rootfs.cpio.gz'), '-append', BOOTARGS]
    if disk:
        argv += ['-drive', f'file={disk},format=raw,if=none,id=data', '-device', 'virtio-blk-device,drive=data']
    if phase == 'duplicate':
        argv += ['-drive', f'file={work / "duplicate.ext4"},format=raw,if=none,id=duplicate',
                 '-device', 'virtio-blk-device,drive=duplicate']
    if profile == 'netboot':
        # Exercise the actual stage0/OpenSBI/kernel/rootfs bytes and addresses;
        # only the physical hardware description is substituted for QEMU virt.
        dtb = work / ('virt-' + phase + '.dtb')
        dump = list(argv)
        dump[dump.index('virt')] = 'virt,dumpdtb=' + str(dtb)
        subprocess.run(dump + ['-bios', 'none'], check=True, capture_output=True)
        layout = json.loads((artifacts / 'boot.json').read_text())
        rootfs = record.get('initramfs_file', 'rootfs.cpio.gz')
        start = int(layout[record['tftp_path'] + '/' + rootfs], 0)
        for name, value in [('linux,initrd-start', start),
                            ('linux,initrd-end', start + (artifacts / rootfs).stat().st_size)]:
            subprocess.run(['fdtput', '-t', 'x', str(dtb), '/chosen', name, '0', f'{value:x}'], check=True)
        subprocess.run(['fdtput', '-t', 's', dtb, '/chosen', 'bootargs', BOOTARGS], check=True)
        argv += ['-bios', 'none']
        for name, address in layout.items():
            if name == 'addr':
                continue
            leaf = Path(name).name
            file = dtb if leaf == 'soc.dtb' else artifacts / leaf
            argv += ['-device', f'loader,file={file},addr={address},force-raw=on' +
                     (',cpu-num=0' if leaf == 'stage0.bin' else '')]
    process = subprocess.Popen(argv, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    poll = selectors.DefaultSelector()
    poll.register(process.stdout, selectors.EVENT_READ)
    data, sent, deadline = b'', False, time.monotonic() + 180
    logpath = work / (owner + '-' + profile + '-' + phase + '.log')
    try:
        with logpath.open('wb') as log:
            while time.monotonic() < deadline:
                for key, _ in poll.select(.2):
                    chunk = key.fileobj.read1(65536)
                    data += chunk
                    log.write(chunk)
                    log.flush()
                if not sent and (b'Please press Enter to activate this console' in data or b'buildroot login:' in data):
                    process.stdin.write(b'root\n' if b'buildroot login:' in data else b'\n')
                    process.stdin.flush()
                    time.sleep(.2)
                    process.stdin.write(guest_command(bits, phase, owner, peers).encode())
                    process.stdin.flush()
                    sent = True
                if b'Kernel panic' in data or process.poll() is not None:
                    break
            if b'\r\nRAPTOR_CHECK=0\r\n' not in data or b'Kernel panic' in data:
                raise RuntimeError('QEMU check failed; see ' + str(logpath))
        print('PASS:', record['distro'], bits, profile, phase, logpath, flush=True)
    finally:
        poll.close()
        if process.poll() is None:
            process.terminate()
            process.wait(timeout=5)


def make_data_disk(path):
    with path.open('xb') as stream:
        stream.truncate(128 * 1024 * 1024)
    subprocess.run(['mke2fs', '-q', '-t', 'ext4', '-L', 'RAPTOR_DATA', str(path)], check=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('artifacts', type=Path, nargs='+')
    args = parser.parse_args()
    work = Path(tempfile.mkdtemp(prefix='raptor-chip-linux-check-', dir='/tmp'))
    print('VALIDATION=' + str(work), flush=True)
    disk = work / 'data.ext4'
    make_data_disk(disk)
    artifacts = [p.resolve() for p in args.artifacts]
    peers = [f'rv{r["bits"]}-{r["distro"]}' for r in map(record_for, artifacts)]
    for phase in ('first', 'second'):
        for path in artifacts:
            boot(path, work, phase, disk, peers)
    make_data_disk(work / 'duplicate.ext4')
    for path in artifacts:
        boot(path, work, 'no-card')
        boot(path, work, 'duplicate', disk)
    (work / 'result.json').write_text(json.dumps({'artifacts': list(map(str, artifacts)),
                                                'passed': ['first', 'second', 'no-card', 'duplicate'],
                                                'physical_sd_tested': False}, indent=2))


if __name__ == '__main__':
    main()
