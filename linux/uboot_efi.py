#!/usr/bin/env python3
"""Standard EBBR/UEFI boot chain and zero-modification Ubuntu .img tooling.

Supports booting unmodified upstream Ubuntu RISC-V .img images (GPT + ESP +
GRUB BOOTRISCV64.EFI + upstream vmlinuz/initrd.img + ext4 rootfs) via OpenSBI
+ U-Boot (EFI_LOADER) and Cloud-Init NoCloud (cidata) seed disks.
"""
import argparse
from contextlib import contextmanager
import fcntl
import hashlib
import json
import os
import re
import selectors
from pathlib import Path
import shlex
import shutil
import socket
import struct
import subprocess
import sys
import tempfile
import time
import zlib

HOME = Path(__file__).resolve().parent
DEFAULT_DTS = HOME / 'dts' / 'raptor-rva23-uefi.dts'

ROM_BASE = 0x20000000
SLOTS = {'fw_dynamic.bin': 0x80000000, 'u-boot.bin': 0x80200000, 'ebbr.dtb': 0x82000000}
HEADER_ADDR = 0x82200000
HEADER = struct.Struct('<4sIIIQQ')
EFI_FALLBACK = 'EFI/BOOT/BOOTRISCV64.EFI'
FW_SOURCE = HOME.parent / 'fpga/common/firmware'
PACKAGE_MIRROR = 'https://archive.ubuntu.com/ubuntu'
# Latest Ubuntu archive Packages SHA256, member path and SHA256 of the unpacked binary.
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

SECTOR_SIZE = 512
GPT_SIGNATURE = b'EFI PART'
EXT4_SUPERBLOCK_OFFSET = 1024
EXT4_MAGIC_OFFSET = EXT4_SUPERBLOCK_OFFSET + 56
EXT4_MAGIC = b'\x53\xef'
QCOW2_MAGIC = b'QFI\xfb'

ESP_GUID = 'C12A7328-F81F-11D2-BA4B-00A0C93EC93B'
LINUX_FS_GUID = '0FC63DAF-8483-4772-8E79-3D69D8477DE4'
LINUX_ROOT_RISCV64_GUID = '72EC70A6-CF74-40E6-BD49-4BDA08E8F224'
BIOS_BOOT_GUID = '21686148-6449-6E6F-744E-656564454649'

KNOWN_TYPE_GUIDS = {
    ESP_GUID: 'EFI System Partition',
    LINUX_FS_GUID: 'Linux filesystem',
    LINUX_ROOT_RISCV64_GUID: 'Linux root (RISC-V 64)',
    BIOS_BOOT_GUID: 'BIOS boot',
}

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


def sha256_file(path):
    """Return the hex SHA-256 digest of a file."""
    with Path(path).open('rb') as stream:
        return hashlib.file_digest(stream, 'sha256').hexdigest()


def parse_gpt_guid(raw):
    """Decode a 16-byte mixed-endian UEFI/GPT GUID into canonical string form."""
    if len(raw) != 16:
        raise ValueError(f'expected 16-byte GUID, got {len(raw)} bytes')
    d1, d2, d3 = struct.unpack_from('<IHH', raw, 0)
    d4 = raw[8:10].hex().upper()
    d5 = raw[10:16].hex().upper()
    return f'{d1:08X}-{d2:04X}-{d3:04X}-{d4}-{d5}'


def encode_gpt_guid(guid):
    """Encode a canonical GUID string into 16-byte mixed-endian UEFI/GPT bytes."""
    parts = guid.strip().upper().split('-')
    if len(parts) != 5 or [len(p) for p in parts] != [8, 4, 4, 4, 12]:
        raise ValueError(f'invalid GUID string: {guid}')
    d1, d2, d3 = int(parts[0], 16), int(parts[1], 16), int(parts[2], 16)
    tail = bytes.fromhex(parts[3] + parts[4])
    return struct.pack('<IHH', d1, d2, d3) + tail


def _yaml_quote(value):
    return json.dumps(str(value))


def render_meta_data(instance_id='raptor-nocloud-01', hostname='raptor-ubuntu'):
    """Render Cloud-Init NoCloud meta-data YAML."""
    return (
        f'instance-id: {_yaml_quote(instance_id)}\n'
        f'local-hostname: {_yaml_quote(hostname)}\n'
    )


def render_network_config(match_names=('en*', 'eth*'), dhcp4=True):
    """Render Cloud-Init v2 network-config YAML with DHCP on Ethernet interfaces."""
    lines = ['version: 2', 'ethernets:']
    for idx, pattern in enumerate(match_names):
        lines.extend([
            f'  nic{idx}:',
            '    match:',
            f'      name: {_yaml_quote(pattern)}',
            f'    dhcp4: {"true" if dhcp4 else "false"}',
            '    optional: true',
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
):
    """Render Cloud-Init NoCloud user-data YAML without touching the OS image."""
    keys = [k.strip() for k in (ssh_authorized_keys or []) if k.strip()]
    ntp = [s.strip() for s in (ntp_servers or []) if s.strip()]

    lines = ['#cloud-config']
    lines.append('users:')
    lines.append('  - default')
    if username != 'ubuntu' or keys or password:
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

    if keys:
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
        bootcmd.append(
            'test "$(cloud-init query v1.platform)" = nocloud && '
            'seed=$(cloud-init query v1.subplatform) && seed=${seed%)} && '
            'test -b "/dev/${seed##*/}" && '
            'rootdev=$(findmnt -n -o MAJ:MIN /) && test -d /sys/firmware/efi && '
            'echo "EBBR NoCloud root=$(findmnt -n -o FSTYPE /) '
            'os=$(readlink -f /sys/dev/block/$rootdev) '
            'seed=$(readlink -f /sys/class/block/${seed##*/})" > /dev/ttyS0'
        )
    bootcmd.append('systemctl daemon-reload')
    if serial_autologin:
        bootcmd.append('systemctl restart serial-getty@ttyS0.service || true')
    if ntp:
        bootcmd.append('systemctl restart systemd-timesyncd.service || true')
    lines.append('bootcmd:')
    for cmd in bootcmd:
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
    hostname='raptor-ubuntu',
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


def _read_image_sectors(path, fmt, lba, count):
    if fmt == 'qcow2':
        return _qcow2_read_sectors(path, lba, count)
    with Path(path).open('rb') as stream:
        stream.seek(lba * SECTOR_SIZE)
        return stream.read(count * SECTOR_SIZE)


def _load_ssh_keys(key_paths, extra=None):
    keys = list(extra or [])
    for key_path in key_paths or []:
        keys.append(Path(key_path).read_text(encoding='utf-8').strip())
    return keys


def detect_image_format(path):
    """Detect whether a disk image is qcow2 or raw (read-only)."""
    with Path(path).open('rb') as stream:
        magic = stream.read(4)
    return 'qcow2' if magic == QCOW2_MAGIC else 'raw'


def probe_filesystem(first_2k):
    """Identify ext4 or FAT filesystem from the first 2 KiB of a partition."""
    if len(first_2k) >= EXT4_MAGIC_OFFSET + 2:
        if first_2k[EXT4_MAGIC_OFFSET:EXT4_MAGIC_OFFSET + 2] == EXT4_MAGIC:
            return 'ext4'
    if len(first_2k) >= 512 and first_2k[510:512] == b'\x55\xaa':
        if (b'FAT32' in first_2k[82:90]
                or b'FAT16' in first_2k[54:62]
                or b'FAT12' in first_2k[54:62]):
            return 'vfat'
    return 'unknown'


def _qcow2_read_sectors(path, skip_lba, count_sectors):
    """Read sectors from a qcow2 image read-only via QEMU raw slice driver."""
    with tempfile.TemporaryDirectory(prefix='raptor-qcow2-probe-') as tmp:
        out = Path(tmp) / 'slice.raw'
        _qcow2_slice(path, skip_lba * SECTOR_SIZE, count_sectors * SECTOR_SIZE, out)
        return out.read_bytes()


def _qcow2_slice(path, offset, size, out):
    escaped = str(path).replace(',', ',,')
    image_opts = (
        f'driver=raw,offset={offset},size={size},'
        'file.driver=qcow2,file.read-only=on,'
        f'file.file.driver=file,file.file.filename={escaped}'
    )
    subprocess.run(['qemu-img', 'convert', '--image-opts', image_opts, '-O', 'raw', str(out)],
                   check=True)


def inspect_image(path, *, strict=False):
    """Inspect a raw or qcow2 Ubuntu .img GPT layout without modifying it."""
    path = Path(path).resolve()
    fmt = detect_image_format(path)
    if fmt == 'qcow2':
        qemu_img = shutil.which('qemu-img')
        if not qemu_img:
            raise RuntimeError('qemu-img is required to inspect qcow2 images')
        info = json.loads(subprocess.check_output(
            [qemu_img, 'info', '--output=json', str(path)], text=True
        ))
        if strict and 'backing-filename' in info:
            raise ValueError('expected a standalone Ubuntu image')
        disk_size = int(info['virtual-size'])
    else:
        disk_size = path.stat().st_size
    blocks = _read_image_sectors(path, fmt, 0, 2)

    header_block = blocks[SECTOR_SIZE:]
    if len(header_block) < 92 or header_block[:8] != GPT_SIGNATURE:
        raise ValueError(f'not a GPT disk image (missing EFI PART header): {path}')

    table_lba, part_count, entry_size = struct.unpack_from('<QII', header_block, 72)
    if not (0 < part_count <= 4096 and 128 <= entry_size <= 4096):
        raise ValueError(f'invalid GPT geometry: count={part_count}, entry_size={entry_size}')

    table_bytes_len = part_count * entry_size
    if table_lba < 2 or table_lba * SECTOR_SIZE + table_bytes_len > disk_size:
        raise ValueError('GPT partition table outside the disk')
    table_sectors = (table_bytes_len + SECTOR_SIZE - 1) // SECTOR_SIZE
    table_bytes = _read_image_sectors(path, fmt, table_lba, table_sectors)[:table_bytes_len]

    if strict:
        if (blocks[510:512] != b'\x55\xaa' or
                0xee not in (blocks[450 + i * 16] for i in range(4))):
            raise ValueError('missing protective GPT MBR')
        header_size, header_crc = struct.unpack_from('<II', header_block, 12)
        current, backup, first, last = struct.unpack_from('<4Q', header_block, 24)
        if not (92 <= header_size <= SECTOR_SIZE and current == 1 and
                table_lba * SECTOR_SIZE + table_bytes_len <= first * SECTOR_SIZE and
                first <= last < backup < disk_size // SECTOR_SIZE):
            raise ValueError('invalid primary GPT header geometry')
        header = bytearray(header_block[:header_size])
        header[16:20] = bytes(4)
        table_crc, = struct.unpack_from('<I', header, 88)
        actual_crc = zlib.crc32(table_bytes[:table_bytes_len])
        if zlib.crc32(header) != header_crc or actual_crc != table_crc:
            raise ValueError('GPT header or partition table checksum mismatch')

    partitions = []
    for idx in range(part_count):
        entry = table_bytes[idx * entry_size:(idx + 1) * entry_size]
        if len(entry) < 128 or entry[:16] == bytes(16):
            continue
        type_guid = parse_gpt_guid(entry[0:16])
        unique_guid = parse_gpt_guid(entry[16:32])
        first_lba, last_lba, attrs = struct.unpack_from('<QQQ', entry, 32)
        if first_lba > last_lba or (last_lba + 1) * SECTOR_SIZE > disk_size:
            raise ValueError(
                f'partition {idx + 1} out of bounds: LBA {first_lba}..{last_lba}'
            )
        if strict and not first <= first_lba <= last_lba <= last:
            raise ValueError(f'partition {idx + 1} outside usable LBAs')
        raw_name = entry[56:128].decode('utf-16le', errors='ignore').rstrip('\x00')
        size_bytes = (last_lba - first_lba + 1) * SECTOR_SIZE

        probe_sectors = min(4, last_lba - first_lba + 1)
        probe_bytes = _read_image_sectors(path, fmt, first_lba, probe_sectors)

        fs_type = probe_filesystem(probe_bytes)
        if strict and fs_type == 'ext4':
            incompat, = struct.unpack_from('<I', probe_bytes, EXT4_SUPERBLOCK_OFFSET + 96)
            if not incompat & 0x40:  # Official ext4 roots use extents; ext2/3 share the magic.
                fs_type = 'ext2/3'
        partitions.append({
            'index': idx + 1,
            'name': raw_name,
            'type_guid': type_guid,
            'type_name': KNOWN_TYPE_GUIDS.get(type_guid, 'Unknown'),
            'unique_guid': unique_guid,
            'first_lba': first_lba,
            'last_lba': last_lba,
            'size_bytes': size_bytes,
            'size_mib': round(size_bytes / (1024 * 1024), 2),
            'attributes': f'0x{attrs:016x}',
            'filesystem': fs_type,
        })

    if strict:
        ordered = sorted(partitions, key=lambda p: p['first_lba'])
        if any(a['last_lba'] >= b['first_lba'] for a, b in zip(ordered, ordered[1:])):
            raise ValueError('overlapping GPT partitions')
    esp_parts = [p for p in partitions if p['type_guid'] == ESP_GUID]
    ext4_parts = [p for p in partitions if p['filesystem'] == 'ext4']

    return {
        'image': str(path),
        'format': fmt,
        'disk_size_bytes': disk_size,
        'disk_size_mib': round(disk_size / (1024 * 1024), 2),
        'partitions': partitions,
        'has_esp': bool(esp_parts),
        'esp_partitions': [p['index'] for p in esp_parts],
        'has_ext4_root': bool(ext4_parts),
        'ext4_partitions': [p['index'] for p in ext4_parts],
        'uefi_bootable': bool(esp_parts and ext4_parts),
    }


def render_uboot_config(target='qemu-riscv64_smode_defconfig', bootcmd=None):
    """Render a U-Boot defconfig fragment for Raptor RVA23 EBBR/UEFI boot."""
    cmd = bootcmd or DEFAULT_BOOTCMD
    escaped_cmd = cmd.replace('\\', '\\\\').replace('"', '\\"')
    lines = [
        f'# U-Boot defconfig fragment for Raptor RVA23 EBBR/UEFI boot',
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


def inject_rng_seed(dtb_path, seed=None):
    """Inject a 256-bit (32-byte) /chosen/rng-seed property into a DTB."""
    seed_bytes = os.urandom(32) if seed is None else bytes(seed)
    if len(seed_bytes) != 32:
        raise ValueError(f'rng-seed must be 32 bytes (256-bit), got {len(seed_bytes)}')
    fdtput = shutil.which('fdtput') or '/usr/bin/fdtput'
    hex_bytes = [f'{b:02x}' for b in seed_bytes]
    subprocess.run(
        [fdtput, '-t', 'bx', str(dtb_path), '/chosen', 'rng-seed', *hex_bytes],
        check=True,
    )
    return seed_bytes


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
    qemu_bin='qemu-system-riscv64',
):
    """Build a qemu-system-riscv64 -machine virt verification command."""
    cmd = [
        qemu_bin,
        '-machine', 'virt',
        '-cpu', cpu,
        '-m', str(memory),
        '-smp', str(smp),
        '-nographic',
        '-no-reboot',
        '-bios', str(bios),
    ]
    if kernel is not None:
        cmd.extend(['-kernel', str(kernel)])
    if dtb is not None:
        cmd.extend(['-dtb', str(dtb)])
    if snapshot:
        cmd.append('-snapshot')

    cmd.extend([
        '-drive', f'file={str(disk).replace(",", ",,")},format={disk_format},if=none,id=osdisk',
        '-device', 'virtio-blk-device,drive=osdisk,bus=virtio-mmio-bus.0',
    ])
    if cidata is not None:
        cmd.extend([
            '-drive', f'file={str(cidata).replace(",", ",,")},format=raw,if=none,id=cidata',
            '-device', 'virtio-blk-device,drive=cidata,bus=virtio-mmio-bus.3',
        ])
    cmd.extend([
        '-netdev', 'user,id=net0',
        '-device', 'virtio-net-device,netdev=net0,bus=virtio-mmio-bus.1',
        '-object', 'rng-random,filename=/dev/urandom,id=rng0',
        '-device', 'virtio-rng-device,rng=rng0,bus=virtio-mmio-bus.2',
    ])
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


def checked_digest(path, expected):
    digest = sha256_file(path)
    if digest != expected.lower():
        raise ValueError(f'SHA-256 mismatch for {path.name}: {digest} (expected {expected})')
    return digest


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
    with tempfile.TemporaryDirectory(dir=output) as tmp:
        stage = Path(tmp)
        for name, (package, digest, member, binary_digest) in UPSTREAM.items():
            if (output / name).is_file() and sha256_file(output / name) == binary_digest:
                continue
            url = f'{mirror.rstrip("/")}/{package}'
            deb = stage / Path(package).name
            subprocess.run(['curl', '-fsSL', '--connect-timeout', '10', '--max-time', '120',
                            '--retry', '3', '-o', deb, url], check=True)
            checked_digest(deb, digest)
            subprocess.run(['dpkg-deb', '-x', deb, stage], check=True)
            binary = stage / member
            checked_digest(binary, binary_digest)
            binary.replace(output / name)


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


def prepare_ebbr(output, firmware, uboot, *, dts=DEFAULT_DTS, cidata=None,
                 opensbi_sha256=None, uboot_sha256=None, cross='riscv64-unknown-elf-',
                 flash_header=0, smp=False):
    output = Path(output)
    output.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=output) as tmp:
        stage = Path(tmp)
        for name, src, digest in [('fw_dynamic.bin', firmware, opensbi_sha256),
                                  ('u-boot.bin', uboot, uboot_sha256)]:
            shutil.copyfile(src, stage / name)
            checked_digest(stage / name, digest or UPSTREAM[name][3])
        compile_dtb(dts, stage / 'ebbr.dtb')
        sizes = [(stage / name).stat().st_size for name in SLOTS]
        (stage / 'ebbr.header').write_bytes(boot_header(sizes))
        build_bootrom(stage, cross, flash_header, smp=smp)
        if flash_header:
            with (stage / 'ebbr.flash').open('wb') as stream:
                stream.write(boot_header(sizes, flash_header + HEADER.size))
                for name in SLOTS:
                    with (stage / name).open('rb') as payload:
                        shutil.copyfileobj(payload, stream)
        if cidata is None:
            create_cidata_image(stage / 'cidata.img', fmt='fat16', serial_autologin=False,
                                report_boot=True)
        else:
            shutil.copyfile(cidata, stage / 'cidata.img')
            verify_cidata(stage / 'cidata.img')
        files = {p.name: sha256_file(p) for p in sorted(stage.iterdir())}
        manifest = {'schema': 'raptor-ebbr-v1', 'dts': Path(dts).name, 'files': files,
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


def inspect_esp(image, fmt, part, stage):
    """Use mtools to traverse the real FAT directory (including VFAT long names)."""
    offset = part['first_lba'] * SECTOR_SIZE
    if fmt == 'qcow2':
        device = stage / 'esp.raw'
        _qcow2_slice(image, offset, part['size_bytes'], device)
    else:
        device = f'{image}@@{offset}'
    boot = stage / 'fallback.efi'
    mcopy = ['mcopy', '-o', '-i', device]
    if subprocess.run([*mcopy, '::/' + EFI_FALLBACK, boot], capture_output=True).returncode:
        return None
    with boot.open('rb') as stream:
        dos = stream.read(64)
        if len(dos) != 64 or dos[:2] != b'MZ':
            return None
        stream.seek(struct.unpack_from('<I', dos, 60)[0])
        pe = stream.read(24 + 70)
        if (len(pe) < 94 or pe[:6] != b'PE\0\0\x64\x50' or pe[24:26] != b'\x0b\x02'
                or struct.unpack_from('<H', pe, 20)[0] < 70
                or struct.unpack_from('<H', pe, 24 + 68)[0] != 10):
            return None
    digest = sha256_file(boot)
    grub = stage / 'ubuntu-grub.efi'
    found = subprocess.run([*mcopy, '::/EFI/ubuntu/grubriscv64.efi', grub], capture_output=True)
    return {'path': EFI_FALLBACK, 'partition': part['index'], 'sha256': digest,
            'matches_ubuntu_grub': found.returncode == 0 and sha256_file(grub) == digest}


def verify_image(image, expected=None):
    image = Path(image).resolve()
    before = sha256_file(image)
    try:
        if expected and before != expected.lower():
            raise ValueError('Ubuntu image SHA-256 differs from the supplied digest')
        report = inspect_image(image, strict=True)
        roots = [p['index'] for p in report['partitions'] if p['filesystem'] == 'ext4'
                 and p['type_guid'] in (LINUX_FS_GUID, LINUX_ROOT_RISCV64_GUID)]
        if not roots:
            raise ValueError('no ext4 Linux root partition')
        with tempfile.TemporaryDirectory(prefix='ebbr-esp-') as tmp:
            for part in report['partitions']:
                if part['type_guid'] == ESP_GUID and part['filesystem'] == 'vfat':
                    efi = inspect_esp(image, report['format'], part, Path(tmp))
                    if efi:
                        break
            else:
                raise ValueError(f'no FAT ESP containing RV64 EFI application {EFI_FALLBACK}')
    finally:
        after = sha256_file(image)
        if after != before:
            raise ValueError('disk image changed during verification')
    return {**report, 'ext4_partitions': roots, 'efi': efi,
            'sha256_before': before, 'sha256_after': after}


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


def monitor_boot(command, seconds, console, grub_identified):
    pending = dict(BOOT_EVIDENCE)
    if grub_identified:
        del pending['GRUB']
    deadline = time.monotonic() + seconds
    tail = b''
    with subprocess.Popen(command, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                          stderr=subprocess.STDOUT) as proc, selectors.DefaultSelector() as poll:
        poll.register(proc.stdout, selectors.EVENT_READ)
        try:
            while pending and time.monotonic() < deadline:
                if not poll.select(max(0, deadline - time.monotonic())):
                    break
                chunk = os.read(proc.stdout.fileno(), 16384)
                if not chunk:
                    break
                console.write(chunk)
                console.flush()
                text = tail + chunk
                pending = {k: v for k, v in pending.items() if not re.search(v, text)}
                tail = text[-1024:]
        finally:
            proc.terminate()
            try:
                proc.wait(timeout=5)
            except subprocess.TimeoutExpired:
                proc.kill()
    if pending:
        raise RuntimeError('QEMU boot missing serial evidence for ' + ', '.join(pending))


def boot_qemu_ebbr(bundle, disk, *, cpu='rva23s64', timeout=600):
    bundle = Path(bundle)
    report = verify_image(disk)
    command = build_qemu_smoke_command(bios='none', disk=disk, disk_format=report['format'],
                                       cidata=bundle / 'cidata.img', cpu=cpu)
    try:
        with bundle_lock(bundle, fcntl.LOCK_SH), tempfile.TemporaryDirectory() as tmp:
            verify_bundle(bundle)
            dtb = Path(tmp) / 'virt.dtb'
            dump = command.copy()
            dump[dump.index('virt')] += f',dumpdtb={dtb}'
            subprocess.run(dump, stdin=subprocess.DEVNULL, check=True, timeout=30)
            paths = {name: dtb if name == 'ebbr.dtb' else bundle / name for name in SLOTS}
            header = Path(tmp) / 'ebbr.header'
            header.write_bytes(boot_header([p.stat().st_size for p in paths.values()]))
            command += qemu_loader(bundle / 'ebbr_bootrom.bin', ROM_BASE, reset_pc=True)
            for name, addr in SLOTS.items():
                command += qemu_loader(paths[name], addr)
            command += qemu_loader(header, HEADER_ADDR)
            monitor_boot(command, timeout, sys.stdout.buffer, report['efi']['matches_ubuntu_grub'])
    finally:
        checked_digest(Path(disk), report['sha256_before'])
    return {'booted': list(BOOT_EVIDENCE),
            'efi': report['efi'],
            'sha256_after_boot': report['sha256_before']}


UBOOT_IMG_MAGIC = 0x27051956
UBOOT_IMG_HEADER = struct.Struct('>7I4B32s')
IH_OS_LINUX = 5
IH_ARCH_RISCV = 26
IH_TYPE_SCRIPT = 6
IH_COMP_NONE = 0


def make_uboot_script_image(script_text, name='raptor-netboot'):
    """Build a standard U-Boot legacy IH_TYPE_SCRIPT image (boot.scr.uimg)."""
    body = script_text.encode('utf-8')
    if not body.endswith(b'\n'):
        body += b'\n'
    payload = struct.pack('>II', len(body), 0) + body
    dcrc = zlib.crc32(payload) & 0xffffffff
    raw_name = name.encode('ascii', 'ignore')[:32].ljust(32, b'\x00')
    blank = UBOOT_IMG_HEADER.pack(
        UBOOT_IMG_MAGIC, 0, 0, len(payload), 0, 0, dcrc,
        IH_OS_LINUX, IH_ARCH_RISCV, IH_TYPE_SCRIPT, IH_COMP_NONE, raw_name,
    )
    hcrc = zlib.crc32(blank) & 0xffffffff
    header = UBOOT_IMG_HEADER.pack(
        UBOOT_IMG_MAGIC, hcrc, 0, len(payload), 0, 0, dcrc,
        IH_OS_LINUX, IH_ARCH_RISCV, IH_TYPE_SCRIPT, IH_COMP_NONE, raw_name,
    )
    return header + payload


def build_netboot_bootargs(root_mode='initrd', *, nfs_server='192.168.50.1',
                           nfs_root='/srv/nfs/raptor', root_device='/dev/vda1',
                           extra_bootargs=''):
    """Construct standard Linux kernel bootargs for U-Boot netboot."""
    parts = ['console=ttyS0,115200n8', 'earlycon=sbi']
    if root_mode == 'nfs':
        nfs_opt = f'{nfs_server}:{nfs_root},vers=3,tcp,nolock,rsize=32768,wsize=32768'
        parts += ['root=/dev/nfs', f'nfsroot={nfs_opt}', 'ip=dhcp', 'rw']
    elif root_mode == 'disk':
        parts += [f'root={root_device}', 'rw', 'rootwait']
    elif root_mode == 'initrd':
        parts += ['root=/dev/ram0', 'rw']
    else:
        raise ValueError(f'unsupported root_mode: {root_mode}')
    if extra_bootargs:
        parts.append(extra_bootargs.strip())
    return ' '.join(parts)


def render_netboot_script(root_mode='initrd', *, initrd=False, dtb=False,
                          nfs_server='192.168.50.1', nfs_root='/srv/nfs/raptor',
                          root_device='/dev/vda1', extra_bootargs=''):
    """Render a stock U-Boot boot.cmd script loaded automatically via TFTP."""
    bootargs = build_netboot_bootargs(
        root_mode, nfs_server=nfs_server, nfs_root=nfs_root,
        root_device=root_device, extra_bootargs=extra_bootargs,
    )
    lines = [
        'echo "Raptor mainline U-Boot netboot (boot.scr.uimg)"',
        'tftpboot ${kernel_addr_r} Image',
    ]
    ramdisk_arg = '-'
    if initrd:
        lines.append('tftpboot ${ramdisk_addr_r} initrd.img')
        ramdisk_arg = '${ramdisk_addr_r}:${filesize}'
    fdt_arg = '${fdtcontroladdr}'
    if dtb:
        lines.append('tftpboot ${fdt_addr_r} raptor.dtb')
        fdt_arg = '${fdt_addr_r}'
    lines.append(f'setenv bootargs "{bootargs}"')
    lines.append(f'booti ${{kernel_addr_r}} {ramdisk_arg} {fdt_arg}')
    return '\n'.join(lines) + '\n'


def render_pxe_config(root_mode='initrd', *, initrd=False, dtb=False,
                      nfs_server='192.168.50.1', nfs_root='/srv/nfs/raptor',
                      root_device='/dev/vda1', extra_bootargs=''):
    """Render a standard pxelinux.cfg/default entry for U-Boot PXE / extlinux."""
    bootargs = build_netboot_bootargs(
        root_mode, nfs_server=nfs_server, nfs_root=nfs_root,
        root_device=root_device, extra_bootargs=extra_bootargs,
    )
    lines = [
        'DEFAULT raptor',
        'TIMEOUT 10',
        'PROMPT 0',
        '',
        'LABEL raptor',
        '    MENU LABEL Raptor Mainline Linux (U-Boot Netboot)',
        '    LINUX /Image',
    ]
    if initrd:
        lines.append('    INITRD /initrd.img')
    if dtb:
        lines.append('    FDT /raptor.dtb')
    lines.append(f'    APPEND {bootargs}')
    return '\n'.join(lines) + '\n'


def prepare_netboot(output, kernel, *, initrd=None, dtb=None, dts=None,
                    root_mode='initrd', nfs_server='192.168.50.1',
                    nfs_root='/srv/nfs/raptor', root_device='/dev/vda1',
                    extra_bootargs=''):
    """Stage a standard U-Boot TFTP/PXE netboot root directory."""
    output = Path(output)
    output.mkdir(parents=True, exist_ok=True)
    kernel = Path(kernel)
    if not kernel.is_file():
        raise ValueError(f'kernel Image not found: {kernel}')
    if dtb is not None and dts is not None:
        raise ValueError('specify at most one of --dtb and --dts')
    pxe_dir = output / 'pxelinux.cfg'
    pxe_dir.mkdir(parents=True, exist_ok=True)

    shutil.copyfile(kernel, output / 'Image')
    has_initrd = initrd is not None
    if has_initrd:
        shutil.copyfile(initrd, output / 'initrd.img')
    elif (output / 'initrd.img').exists():
        (output / 'initrd.img').unlink()

    has_dtb = dtb is not None or dts is not None
    if dts is not None:
        compile_dtb(dts, output / 'raptor.dtb')
    elif dtb is not None:
        shutil.copyfile(dtb, output / 'raptor.dtb')
    elif (output / 'raptor.dtb').exists():
        (output / 'raptor.dtb').unlink()

    script = render_netboot_script(
        root_mode, initrd=has_initrd, dtb=has_dtb, nfs_server=nfs_server,
        nfs_root=nfs_root, root_device=root_device, extra_bootargs=extra_bootargs,
    )
    (output / 'boot.cmd').write_text(script, encoding='utf-8')
    (output / 'boot.scr.uimg').write_bytes(make_uboot_script_image(script))

    pxe = render_pxe_config(
        root_mode, initrd=has_initrd, dtb=has_dtb, nfs_server=nfs_server,
        nfs_root=nfs_root, root_device=root_device, extra_bootargs=extra_bootargs,
    )
    (pxe_dir / 'default').write_text(pxe, encoding='utf-8')

    files = {}
    for rel in ('Image', 'initrd.img', 'raptor.dtb', 'boot.cmd',
                'boot.scr.uimg', 'pxelinux.cfg/default'):
        path = output / rel
        if path.is_file():
            files[rel] = sha256_file(path)
    manifest = {
        'schema': 'raptor-uboot-netboot-v1',
        'root_mode': root_mode,
        'files': files,
    }
    (output / 'manifest.json').write_text(json.dumps(manifest, indent=2) + '\n', encoding='utf-8')
    return manifest


def _tftp_error(code, message):
    return struct.pack('>HH', 5, code) + message.encode('ascii', 'ignore') + b'\x00'


def _tftp_resolve(root, filename):
    rel = filename.lstrip('/')
    if not rel or '\x00' in rel:
        return None
    target = (root / rel).resolve()
    try:
        target.relative_to(root.resolve())
    except ValueError:
        return None
    return target if target.is_file() else None


def _tftp_serve_file(target, client, options, timeout=5.0):
    data = target.read_bytes()
    blksize = 512
    oack_opts = []
    if 'blksize' in options:
        try:
            req = int(options['blksize'])
            blksize = max(8, min(1468, req))
            oack_opts += [b'blksize', str(blksize).encode('ascii')]
        except ValueError:
            pass
    if 'tsize' in options:
        oack_opts += [b'tsize', str(len(data)).encode('ascii')]

    with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as xfer:
        xfer.settimeout(timeout)
        if oack_opts:
            pkt = struct.pack('>H', 6) + b'\x00'.join(oack_opts) + b'\x00'
            for _ in range(5):
                xfer.sendto(pkt, client)
                try:
                    reply, peer = xfer.recvfrom(512)
                except socket.timeout:
                    continue
                if peer == client and len(reply) >= 4 and struct.unpack('>HH', reply[:4]) == (4, 0):
                    break
            else:
                return False

        total_blocks = (len(data) // blksize) + 1
        t0 = time.monotonic()
        for idx in range(total_blocks):
            block_num = (idx + 1) & 0xffff
            chunk = data[idx * blksize:(idx + 1) * blksize]
            pkt = struct.pack('>HH', 3, block_num) + chunk
            for _ in range(6):
                xfer.sendto(pkt, client)
                deadline = time.monotonic() + timeout
                acked = False
                while True:
                    rem = deadline - time.monotonic()
                    if rem <= 0:
                        break
                    xfer.settimeout(rem)
                    try:
                        reply, peer = xfer.recvfrom(512)
                    except socket.timeout:
                        break
                    if peer != client or len(reply) < 4:
                        continue
                    op, ack = struct.unpack('>HH', reply[:4])
                    if op == 5:
                        return False
                    if op == 4 and ack == block_num:
                        acked = True
                        break
                    # Ignore stale/duplicate ACKs per RFC 1123 (avoid Sorcerer's Apprentice).
                if acked:
                    break
            else:
                return False
        elapsed = max(time.monotonic() - t0, 1e-6)
        print(f'TFTP sent {target.name}: {len(data)} bytes in {elapsed:.2f}s '
              f'({len(data) / elapsed / 1024:.1f} KiB/s)', flush=True)
        return True


def serve_tftp(root, host='0.0.0.0', port=69, max_requests=0):
    """Run a minimal read-only RFC 1350/2348 TFTP server for stock U-Boot."""
    root = Path(root).resolve()
    if not root.is_dir():
        raise ValueError(f'TFTP root directory does not exist: {root}')
    served = 0
    with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as sock:
        sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        sock.bind((host, port))
        print(f'TFTP serving {root} on {host}:{port}', flush=True)
        while max_requests <= 0 or served < max_requests:
            pkt, client = sock.recvfrom(2048)
            if len(pkt) < 4:
                continue
            opcode = struct.unpack('>H', pkt[:2])[0]
            if opcode != 1:
                sock.sendto(_tftp_error(4, 'read-only TFTP server'), client)
                continue
            fields = pkt[2:].split(b'\x00')
            filename = fields[0].decode('ascii', 'ignore') if fields else ''
            options = {}
            opt_fields = [f.decode('ascii', 'ignore').lower() for f in fields[2:] if f]
            for i in range(0, len(opt_fields) - 1, 2):
                options[opt_fields[i]] = opt_fields[i + 1]
            target = _tftp_resolve(root, filename)
            if target is None:
                sock.sendto(_tftp_error(1, 'File not found'), client)
                continue
            _tftp_serve_file(target, client, options)
            served += 1
    return {'served': served}


def boot_qemu_netboot(bundle, tftp_root, *, cpu='rv64', smp=2, memory='2G',
                      disk=None, ssh_port=0, log_path=None, timeout=180,
                      ready_pattern=rb'(?i)(login:|~ #|/ #)'):
    """Boot ebbr_bootrom -> stock OpenSBI -> stock U-Boot -> TFTP netboot in QEMU."""
    bundle = Path(bundle)
    tftp_root = Path(tftp_root).resolve()
    if not (tftp_root / 'boot.scr.uimg').is_file():
        raise ValueError(f'missing boot.scr.uimg in {tftp_root}; run pxe-prepare first')
    netdev = f'user,id=net0,tftp={tftp_root},bootfile=boot.scr.uimg'
    if ssh_port:
        netdev += f',hostfwd=tcp:127.0.0.1:{ssh_port}-:22'
    base = [
        'qemu-system-riscv64', '-M', 'virt', '-cpu', cpu, '-m', str(memory),
        '-smp', str(smp), '-display', 'none', '-serial', 'stdio',
        '-monitor', 'none', '-bios', 'none', '-no-reboot',
        '-netdev', netdev, '-device', 'virtio-net-device,netdev=net0',
        '-device', 'virtio-rng-device',
    ]
    with bundle_lock(bundle, fcntl.LOCK_SH), tempfile.TemporaryDirectory() as tmp:
        verify_bundle(bundle)
        manifest = json.loads((bundle / 'manifest.json').read_text(encoding='utf-8'))
        if smp > 1 and not manifest.get('smp'):
            raise ValueError(
                f'bundle {bundle} was built without --smp; rebuild with EBBR_SMP=1 for smp={smp}'
            )
        tmp_dir = Path(tmp)
        if disk is not None:
            disk_path = Path(disk).resolve()
            disk_fmt = detect_image_format(disk_path)
            if shutil.which('qemu-img'):
                overlay = tmp_dir / 'disk-overlay.qcow2'
                subprocess.run([
                    'qemu-img', 'create', '-q', '-f', 'qcow2',
                    '-b', str(disk_path), '-F', disk_fmt, str(overlay),
                ], check=True)
                base += [
                    '-drive', f'file={overlay},format=qcow2,if=none,id=hd0',
                    '-device', 'virtio-blk-device,drive=hd0',
                ]
            else:
                base += [
                    '-snapshot',
                    '-drive', f'file={disk_path},format={disk_fmt},if=none,id=hd0',
                    '-device', 'virtio-blk-device,drive=hd0',
                ]
        dtb = tmp_dir / 'virt.dtb'
        dump = base.copy()
        dump[dump.index('virt')] += f',dumpdtb={dtb}'
        subprocess.run(dump, stdin=subprocess.DEVNULL, check=True, timeout=30)
        paths = {name: dtb if name == 'ebbr.dtb' else bundle / name for name in SLOTS}
        header = tmp_dir / 'ebbr.header'
        header.write_bytes(boot_header([p.stat().st_size for p in paths.values()]))
        cmd = base.copy()
        cmd += qemu_loader(bundle / 'ebbr_bootrom.bin', ROM_BASE, reset_pc=True)
        for hart in range(1, smp):
            cmd += ['-device', f'loader,addr={ROM_BASE:#x},cpu-num={hart}']
        for name, addr in SLOTS.items():
            cmd += qemu_loader(paths[name], addr)
        cmd += qemu_loader(header, HEADER_ADDR)

        milestones = {
            'opensbi': rb'OpenSBI v\d',
            'uboot': rb'U-Boot \d{4}\.\d{2}',
            'dhcp': rb'DHCP client bound to address',
            'tftp_script': rb"Filename 'boot\.scr\.uimg'",
            'linux': rb'Linux version \d+\.\d+',
            'ready': ready_pattern,
        }
        seen = {}
        captured = bytearray()
        t0 = time.monotonic()
        deadline = t0 + timeout
        with subprocess.Popen(cmd, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                              stderr=subprocess.STDOUT) as proc:
            try:
                sel = selectors.DefaultSelector()
                sel.register(proc.stdout, selectors.EVENT_READ)
                while len(seen) < len(milestones):
                    left = deadline - time.monotonic()
                    if left <= 0:
                        break
                    if not sel.select(min(left, 1.0)):
                        if proc.poll() is not None:
                            break
                        continue
                    chunk = os.read(proc.stdout.fileno(), 4096)
                    if not chunk:
                        break
                    captured.extend(chunk)
                    sys.stdout.buffer.write(chunk)
                    sys.stdout.buffer.flush()
                    now = round(time.monotonic() - t0, 2)
                    for key, pat in milestones.items():
                        if key not in seen and re.search(pat, captured):
                            seen[key] = now
            finally:
                proc.terminate()
                try:
                    proc.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    proc.kill()
        if log_path is not None:
            Path(log_path).parent.mkdir(parents=True, exist_ok=True)
            Path(log_path).write_bytes(captured)
        missing = [k for k in milestones if k not in seen]
        if missing:
            raise RuntimeError('QEMU netboot missing milestones: ' + ', '.join(missing))
        return {'milestones_s': seen, 'bytes_logged': len(captured),
                'smp': smp, 'tftp_root': str(tftp_root)}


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
    p_ci.add_argument('--hostname', default='raptor-ubuntu')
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
    p_bun.add_argument('--hostname', default='raptor-ubuntu')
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
