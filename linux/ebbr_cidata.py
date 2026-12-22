"""Render, build and validate standalone NoCloud seed disks for EBBR."""
import json
from pathlib import Path
import shutil
import struct
import subprocess
import tempfile

if __package__:
    from .ebbr_image import sha256_file
else:
    from ebbr_image import sha256_file


def _yaml_quote(value):
    return json.dumps(str(value))


def render_meta_data(instance_id='raptor-nocloud-01', hostname='raptor'):
    """Render Cloud-Init NoCloud meta-data YAML."""
    return (
        f'instance-id: {_yaml_quote(instance_id)}\n'
        f'local-hostname: {_yaml_quote(hostname)}\n'
    )


def network_definition(match_names=('en*', 'eth*'), dhcp4=True):
    """Use the same v2 definition for NoCloud and early Netplan setup."""
    return {
        'version': 2,
        'ethernets': {
            f'nic{idx}': {'match': {'name': pattern}, 'dhcp4': dhcp4, 'optional': True}
            for idx, pattern in enumerate(match_names)
        },
    }


def render_network_config(match_names=('en*', 'eth*'), dhcp4=True):
    """Render Cloud-Init v2 network-config YAML with DHCP on Ethernet interfaces."""
    definition = network_definition(match_names, dhcp4)
    lines = [f"version: {definition['version']}", 'ethernets:']
    for nic, spec in definition['ethernets'].items():
        lines.extend([
            f'  {nic}:',
            '    match:',
            f"      name: {_yaml_quote(spec['match']['name'])}",
            f"    dhcp4: {json.dumps(spec['dhcp4'])}",
            f"    optional: {json.dumps(spec['optional'])}",
        ])
    return '\n'.join(lines) + '\n'


def render_user_data(
    *,
    username='ubuntu',
    ssh_authorized_keys=None,
    password=None,
    serial_autologin=True,
    autologin_user='root',
    systemd_start_timeout=600,
    systemd_device_timeout=1800,
    ntp_servers=None,
    report_boot=False,
    slow_board=False,
):
    """Render Cloud-Init NoCloud user-data YAML without touching the OS image."""
    keys = [k.strip() for k in (ssh_authorized_keys or []) if k.strip()]
    ntp = [s.strip() for s in (ntp_servers or []) if s.strip()]

    lines = ['#cloud-config']
    lines.append('users:')
    if username != 'ubuntu' or password is None:
        lines.append('  - default')
    if username != 'ubuntu' or password is not None:
        lines.append(f'  - name: {_yaml_quote(username)}')
        lines.append('    sudo: "ALL=(ALL) NOPASSWD:ALL"')
        lines.append('    groups: [adm, sudo]')
        lines.append('    shell: /bin/bash')
        if password is not None:
            lines.append('    lock_passwd: false')
            lines.append(f'    plain_text_passwd: {_yaml_quote(password)}')
        if keys:
            lines.append('    ssh_authorized_keys:')
            for key in keys:
                lines.append(f'      - {_yaml_quote(key)}')

    if keys and username == 'ubuntu' and password is None:
        lines.append('ssh_authorized_keys:')
        for key in keys:
            lines.append(f'  - {_yaml_quote(key)}')

    if password is not None:
        lines.append('ssh_pwauth: true')
        lines.append('chpasswd:')
        lines.append('  expire: false')
        lines.append('  users:')
        lines.append(f'    - name: {_yaml_quote(username)}')
        lines.append(f'      password: {_yaml_quote(password)}')
        lines.append('      type: text')

    write_files = []
    if slow_board:
        lines.append('ssh_genkeytypes: [ed25519]')
        write_files.append((
            '/etc/ssh/sshd_config.d/10-raptor.conf', '0644',
            'LoginGraceTime 600\nUseDNS no\n',
        ))
        # Ubuntu's user@.service.d/timeout.conf shortens logout to five
        # seconds. Sort after that file so the user manager can exit cleanly.
        write_files.append((
            '/etc/systemd/system/user@.service.d/zz-raptor.conf', '0644',
            '[Service]\nTimeoutStopSec=900s\n',
        ))
    timeout_conf = (
        '[Manager]\n'
        f'DefaultTimeoutStartSec={int(systemd_start_timeout)}s\n'
        f'DefaultDeviceTimeoutSec={int(systemd_device_timeout)}s\n'
    )
    write_files.append((
        '/etc/systemd/system.conf.d/90-raptor-timeout.conf',
        '0644',
        timeout_conf,
    ))

    if serial_autologin:
        getty_conf = (
            '[Service]\n'
            'ExecStart=\n'
            f'ExecStart=-/sbin/agetty --autologin {autologin_user} '
            '--noclear --keep-baud 115200,57600,38400,9600 - $TERM\n'
        )
        write_files.append((
            '/etc/systemd/system/serial-getty@ttyS0.service.d/autologin.conf',
            '0644',
            getty_conf,
        ))

    if ntp:
        timesync_conf = '[Time]\nNTP=' + ' '.join(ntp) + '\n'
        write_files.append((
            '/etc/systemd/timesyncd.conf.d/90-raptor-ntp.conf',
            '0644',
            timesync_conf,
        ))

    lines.append('write_files:')
    for path, perms, content in write_files:
        lines.append(f'  - path: {_yaml_quote(path)}')
        lines.append(f'    permissions: {_yaml_quote(perms)}')
        lines.append('    owner: "root:root"')
        lines.append('    content: |')
        for content_line in content.splitlines():
            lines.append('      ' + content_line)

    bootcmd = []
    if report_boot:
        # Read the same public instance data as 'cloud-init query' once.
        # Importing the full cloud-init CLI twice takes minutes on a slow hart.
        read_seed = (
            'import json; '
            'v=json.load(open("/run/cloud-init/instance-data.json"))["v1"]; '
            'print(v["subplatform"] if v["platform"] == "nocloud" else "")'
        )
        bootcmd.append(
            f"seed=$(python3 -S -c '{read_seed}') && "
            'seed=${seed%)} && '
            'test -b "/dev/${seed##*/}" && '
            'rootdev=$(findmnt -n -o MAJ:MIN /) && test -d /sys/firmware/efi && '
            'echo "EBBR NoCloud root=$(findmnt -n -o FSTYPE /) '
            'os=$(readlink -f /sys/dev/block/$rootdev) '
            'seed=$(readlink -f /sys/class/block/${seed##*/})" > /dev/ttyS0'
        )
    if slow_board:
        bootcmd.append('modprobe kvm || echo "EBBR KVM unavailable" > /dev/ttyS0')
        # Register the board watchdog without opening or arming it.
        bootcmd.append('modprobe dw_wdt || echo "EBBR watchdog unavailable" > /dev/ttyS0')
        # No dependency on the network for boot. On Ubuntu images with upki,
        # help the first periodic fetch without changing its service or config.
        prime = Path(__file__).with_name('ebbr_upki.py').read_text()
        bootcmd.append(
            'if test -x /usr/bin/upki && test -d /var/cache/upki/revocation && '
            'test ! -e /var/cache/upki/revocation/manifest.json; then\n'
            '  setpriv --reuid=upki --regid=upki --clear-groups --no-new-privs '
            "python3 -I -S - <<'EBBR_UPKI' || echo 'EBBR leaving initial fetch to upki'\n"
            f'{prime}\nEBBR_UPKI\nfi'
        )
    lines.append('bootcmd:' if bootcmd else 'bootcmd: []')
    for cmd in bootcmd:
        lines.append(f'  - {_yaml_quote(cmd)}')
    # The manager deadlines are already set by GRUB on KU15P. A redundant
    # daemon-reload can exceed systemctl's fixed timeout during first boot.
    commands = [] if slow_board and not (serial_autologin or ntp) else ['systemctl daemon-reload']
    if serial_autologin:
        commands.append('systemctl restart --no-block serial-getty@ttyS0.service || true')
    if ntp:
        commands.append('systemctl restart --no-block systemd-timesyncd.service || true')
    if commands:
        lines.append('runcmd:')
    for cmd in commands:
        lines.append(f'  - {_yaml_quote(cmd)}')

    return '\n'.join(lines) + '\n'


def _short_83_name(filename, index):
    """Build a valid FAT 8.3 short name (11 ASCII bytes) for a VFAT LFN entry."""
    clean = ''.join(
        ch for ch in filename.upper()
        if ch.isalnum() or ch in '_$'
    )
    stem = (clean[:6] or 'FILE') + f'~{index}'
    return stem[:8].ljust(8).encode('ascii') + b'   '


def _lfn_checksum(short_name):
    chk = 0
    for byte in short_name:
        chk = (((chk & 1) << 7) + (chk >> 1) + byte) & 0xFF
    return chk


def _vfat_lfn_entries(filename, short_name):
    """Build 32-byte VFAT Long File Name directory entries for filename."""
    checksum = _lfn_checksum(short_name)
    encoded = filename.encode('utf-16le') + b'\x00\x00'
    while len(encoded) % 26 != 0:
        encoded += b'\xff\xff'
    chunks = [encoded[i:i + 26] for i in range(0, len(encoded), 26)]
    entries = bytearray()
    for rev_idx, chunk in enumerate(reversed(chunks)):
        seq = len(chunks) - rev_idx
        if rev_idx == 0:
            seq |= 0x40
        entry = bytearray(32)
        entry[0] = seq
        entry[1:11] = chunk[0:10]
        entry[11] = 0x0F
        entry[12] = 0x00
        entry[13] = checksum
        entry[14:26] = chunk[10:22]
        entry[26:28] = b'\x00\x00'
        entry[28:32] = chunk[22:26]
        entries.extend(entry)
    return bytes(entries)


def _write_pure_fat16(output, files, volume_label='CIDATA'):
    """Write a minimal FAT16+VFAT LFN image without external mtools."""
    bytes_per_sector = 512
    sectors_per_cluster = 1
    reserved_sectors = 1
    num_fats = 2
    root_entry_count = 512
    root_dir_sectors = (root_entry_count * 32) // bytes_per_sector
    total_sectors = 8192  # 4 MiB (> 4085 clusters for valid FAT16)
    sectors_per_fat = 32
    label11 = volume_label.upper()[:11].ljust(11).encode('ascii')

    image = bytearray(total_sectors * bytes_per_sector)

    # Boot sector / BPB
    image[0:3] = b'\xeb\x3c\x90'
    image[3:11] = b'RAPTORFS'
    struct.pack_into('<HBHBHHBHHHII', image, 11,
                     bytes_per_sector, sectors_per_cluster, reserved_sectors,
                     num_fats, root_entry_count, total_sectors, 0xF8,
                     sectors_per_fat, 32, 64, 0, 0)
    image[36] = 0x80
    image[38] = 0x29
    struct.pack_into('<I', image, 39, 0x52415054)
    image[43:54] = label11
    image[54:62] = b'FAT16   '
    image[510:512] = b'\x55\xaa'

    fat_offset = reserved_sectors * bytes_per_sector
    root_offset = (reserved_sectors + num_fats * sectors_per_fat) * bytes_per_sector
    data_offset = root_offset + root_dir_sectors * bytes_per_sector

    fat = [0] * (sectors_per_fat * bytes_per_sector // 2)
    fat[0] = 0xFFF8
    fat[1] = 0xFFFF

    root_entries = bytearray()
    # Volume label entry
    vol_entry = bytearray(32)
    vol_entry[0:11] = label11
    vol_entry[11] = 0x08
    root_entries.extend(vol_entry)

    next_cluster = 2
    for file_idx, (name, payload) in enumerate(files.items(), 1):
        short_name = _short_83_name(name, file_idx)
        root_entries.extend(_vfat_lfn_entries(name, short_name))

        first_cluster = next_cluster if payload else 0
        if payload:
            cluster_bytes = sectors_per_cluster * bytes_per_sector
            num_clusters = (len(payload) + cluster_bytes - 1) // cluster_bytes
            capacity = (len(image) - data_offset) // cluster_bytes
            if next_cluster - 2 + num_clusters > capacity:
                raise ValueError('NoCloud files exceed the FAT16 seed capacity')
            for c_idx in range(num_clusters):
                cluster = next_cluster + c_idx
                fat[cluster] = (
                    0xFFFF if c_idx == num_clusters - 1 else cluster + 1
                )
                chunk = payload[c_idx * cluster_bytes:(c_idx + 1) * cluster_bytes]
                dest = data_offset + (cluster - 2) * cluster_bytes
                image[dest:dest + len(chunk)] = chunk
            next_cluster += num_clusters

        entry = bytearray(32)
        entry[0:11] = short_name
        entry[11] = 0x20
        struct.pack_into('<HI', entry, 26, first_cluster, len(payload))
        root_entries.extend(entry)

    fat_bytes = struct.pack(f'<{len(fat)}H', *fat)
    for fat_idx in range(num_fats):
        pos = fat_offset + fat_idx * sectors_per_fat * bytes_per_sector
        image[pos:pos + len(fat_bytes)] = fat_bytes

    image[root_offset:root_offset + len(root_entries)] = root_entries
    Path(output).write_bytes(image)


def create_cidata_image(
    output,
    *,
    fmt='auto',
    instance_id='raptor-nocloud-01',
    hostname='raptor',
    username='ubuntu',
    ssh_authorized_keys=None,
    password=None,
    serial_autologin=True,
    autologin_user='root',
    systemd_start_timeout=600,
    systemd_device_timeout=1800,
    ntp_servers=None,
    network_config=None,
    include_network_config=True,
    report_boot=False,
    slow_board=False,
):
    """Create a Cloud-Init NoCloud cidata seed disk (ISO9660 or VFAT)."""
    output = Path(output).resolve()
    output.parent.mkdir(parents=True, exist_ok=True)

    user_data = render_user_data(
        username=username,
        ssh_authorized_keys=ssh_authorized_keys,
        password=password,
        serial_autologin=serial_autologin,
        autologin_user=autologin_user,
        systemd_start_timeout=systemd_start_timeout,
        systemd_device_timeout=systemd_device_timeout,
        ntp_servers=ntp_servers,
        report_boot=report_boot,
        slow_board=slow_board,
    )
    meta_data = render_meta_data(instance_id=instance_id, hostname=hostname)
    files = {
        'user-data': user_data.encode('utf-8'),
        'meta-data': meta_data.encode('utf-8'),
    }
    if network_config is not None:
        files['network-config'] = network_config.encode('utf-8')
    elif include_network_config:
        files['network-config'] = render_network_config().encode('utf-8')

    iso_tool = (
        shutil.which('genisoimage')
        or shutil.which('mkisofs')
        or shutil.which('xorrisofs')
    )
    mkfs_vfat = shutil.which('mkfs.vfat') or (
        '/usr/sbin/mkfs.vfat' if Path('/usr/sbin/mkfs.vfat').is_file() else None
    )
    mcopy = shutil.which('mcopy')

    chosen_fmt = fmt
    if chosen_fmt == 'auto':
        chosen_fmt = 'iso' if iso_tool else 'vfat'

    if chosen_fmt == 'iso':
        if not iso_tool:
            raise RuntimeError(
                'ISO format requested, but genisoimage/mkisofs/xorrisofs not found'
            )
        with tempfile.TemporaryDirectory(prefix='raptor-cidata-') as tmp:
            stage = _stage_files(tmp, files)
            subprocess.run(
                [iso_tool, '-quiet', '-output', str(output),
                 '-volid', 'cidata', '-joliet', '-rock', str(stage)],
                check=True,
            )
        backend = Path(iso_tool).name
    elif chosen_fmt == 'fat16':
        _write_pure_fat16(output, files)
        backend = 'pure-python-fat16'
    elif chosen_fmt == 'vfat':
        if mkfs_vfat and mcopy:
            with tempfile.TemporaryDirectory(prefix='raptor-cidata-') as tmp:
                stage = _stage_files(tmp, files)
                with output.open('wb') as stream:
                    stream.truncate(2 * 1024 * 1024)
                subprocess.run(
                    [mkfs_vfat, '-n', 'cidata', str(output)],
                    check=True,
                    stdout=subprocess.DEVNULL,
                )
                for name in files:
                    subprocess.run(
                        [mcopy, '-i', str(output), str(stage / name), '::' + name],
                        check=True,
                    )
            backend = 'mkfs.vfat+mcopy'
        else:
            _write_pure_fat16(output, files, volume_label='cidata')
            backend = 'pure-python-fat16'
    else:
        raise ValueError(f'unsupported cidata format: {fmt}')

    return {
        'path': str(output),
        'format': chosen_fmt,
        'backend': backend,
        'volume_label': 'cidata',
        'files': sorted(files.keys()),
        'size_bytes': output.stat().st_size,
        'sha256': sha256_file(output),
    }


def _stage_files(directory, files):
    stage = Path(directory)
    for name, data in files.items():
        (stage / name).write_bytes(data)
    return stage


def _fat_root_names(seed):
    """Return lowercase filenames from a FAT12/16 root directory (8.3 + VFAT LFN)."""
    raw = Path(seed).read_bytes()
    if len(raw) < 512:
        return set()
    bps, spc, rsvd, nfats, root_ents = struct.unpack_from('<HBHBH', raw, 11)
    spf = struct.unpack_from('<H', raw, 22)[0]
    if bps < 512 or root_ents == 0 or spf == 0:
        return set()
    root_off = (rsvd + nfats * spf) * bps
    root_end = min(len(raw), root_off + root_ents * 32)
    names = set()
    lfn_parts = []
    for off in range(root_off, root_end, 32):
        ent = raw[off:off + 32]
        if len(ent) < 32 or ent[0] == 0x00:
            break
        if ent[0] == 0xe5:
            lfn_parts.clear()
            continue
        attr = ent[11]
        if attr == 0x0f:
            chars = ent[1:11] + ent[14:26] + ent[28:32]
            text = chars.decode('utf-16-le', 'ignore').split('\x00', 1)[0]
            lfn_parts.insert(0, text)
            continue
        if attr & 0x08:
            lfn_parts.clear()
            continue
        if lfn_parts:
            names.add(''.join(lfn_parts).lower())
            lfn_parts.clear()
        stem = ent[0:8].decode('ascii', 'ignore').rstrip(' ')
        ext = ent[8:11].decode('ascii', 'ignore').rstrip(' ')
        short_name = f'{stem}.{ext}' if ext else stem
        names.add(short_name.lower())
    return names


def verify_cidata(seed):
    probe = subprocess.run(['blkid', '-p', '-o', 'export', seed], capture_output=True, text=True)
    fields = dict(line.split('=', 1) for line in probe.stdout.splitlines() if '=' in line)
    if fields.get('LABEL', '').upper() != 'CIDATA':
        raise ValueError('NoCloud seed must have the CIDATA volume label')
    if fields.get('TYPE') == 'vfat':
        if shutil.which('mdir'):
            for name in ('user-data', 'meta-data'):
                if subprocess.run(['mdir', '-i', seed, '::/' + name],
                                  capture_output=True).returncode:
                    raise ValueError(f'NoCloud seed lacks {name}')
        else:
            names = _fat_root_names(seed)
            for name in ('user-data', 'meta-data'):
                if name not in names:
                    raise ValueError(f'NoCloud seed lacks {name}')
    elif fields.get('TYPE') == 'iso9660':
        for extension in ('-R', '-J'):
            listing = subprocess.run(['isoinfo', extension, '-f', '-i', seed],
                                     capture_output=True, text=True)
            if {'/user-data', '/meta-data'} <= set(listing.stdout.splitlines()):
                return
        raise ValueError('NoCloud ISO lacks user-data or meta-data')
    else:
        raise ValueError('expected a NoCloud FAT or ISO9660 disk')
