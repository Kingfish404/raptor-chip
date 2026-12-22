"""Read-only raw and qcow2 inspection for GPT, Linux roots and RV64 EFI boot."""
import hashlib
import json
from pathlib import Path
import shutil
import struct
import subprocess
import tempfile
import zlib

EFI_FALLBACK = 'EFI/BOOT/BOOTRISCV64.EFI'
SECTOR_SIZE = 512
GPT_SIGNATURE = b'EFI PART'
EXT4_SUPERBLOCK_OFFSET = 1024
EXT4_MAGIC_OFFSET = EXT4_SUPERBLOCK_OFFSET + 56
EXT4_MAGIC = b'\x53\xef'
QCOW2_MAGIC = b'QFI\xfb'

ESP_GUID = 'C12A7328-F81F-11D2-BA4B-00A0C93EC93B'
LINUX_FS_GUID = '0FC63DAF-8483-4772-8E79-3D69D8477DE4'
LINUX_ROOT_RISCV64_GUID = '72EC70A6-CF74-40E6-BD49-4BDA08E8F224'
XBOOTLDR_GUID = 'BC13C2FF-59E6-4262-A352-B275FD6F7172'
BIOS_BOOT_GUID = '21686148-6449-6E6F-744E-656564454649'

KNOWN_TYPE_GUIDS = {
    ESP_GUID: 'EFI System Partition',
    LINUX_FS_GUID: 'Linux filesystem',
    LINUX_ROOT_RISCV64_GUID: 'Linux root (RISC-V 64)',
    XBOOTLDR_GUID: 'Extended Boot Loader Partition',
    BIOS_BOOT_GUID: 'BIOS boot',
}


def sha256_file(path):
    """Return the hex SHA-256 digest of a file."""
    with Path(path).open('rb') as stream:
        return hashlib.file_digest(stream, 'sha256').hexdigest()


def checked_digest(path, expected):
    digest = sha256_file(path)
    if digest != expected.lower():
        raise ValueError(f'SHA-256 mismatch for {path.name}: {digest} (expected {expected})')
    return digest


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


def _read_image_sectors(path, fmt, lba, count):
    if fmt == 'qcow2':
        return _qcow2_read_sectors(path, lba, count)
    with Path(path).open('rb') as stream:
        stream.seek(lba * SECTOR_SIZE)
        return stream.read(count * SECTOR_SIZE)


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
        if strict and ('backing-filename' in info or 'data-file' in info.get(
                'format-specific', {}).get('data', {})):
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
