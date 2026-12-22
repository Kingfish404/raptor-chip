"""Unit and integration tests for EBBR/UEFI DTB and zero-mod Ubuntu tooling."""
import hashlib
import io
import os
import json
from pathlib import Path
import shutil
import socket
import struct
import subprocess
import sys
import tempfile
import threading
import zlib
import unittest
from unittest import mock
from contextlib import redirect_stdout

sys.path.insert(0, str(Path(__file__).resolve().parent))
import uboot_efi
import ubuntu_cloud
import ebbr_upki
from uboot_efi import (
    DEFAULT_DTS,
    ESP_GUID,
    EXT4_MAGIC,
    EXT4_MAGIC_OFFSET,
    LINUX_FS_GUID,
    SECTOR_SIZE,
    build_qemu_smoke_command,
    compile_dtb,
    create_bundle,
    create_cidata_image,
    encode_gpt_guid,
    inject_rng_seed,
    inspect_image,
    parse_gpt_guid,
    render_uboot_config,
    render_user_data,
    sha256_file,
    write_uboot_config,
)


def make_synthetic_gpt_image(path, *, include_esp=True, include_ext4=True):
    """Create a small synthetic GPT raw disk with optional ESP and ext4 parts."""
    total_sectors = 2048  # 1 MiB
    data = bytearray(total_sectors * SECTOR_SIZE)

    # Protective MBR partition and signature
    data[450] = 0xee
    struct.pack_into('<II', data, 454, 1, total_sectors - 1)
    data[510:512] = b'\x55\xaa'

    # GPT Header at LBA 1
    parts = []
    if include_esp:
        parts.append((ESP_GUID, 'EFI System', 64, 511, 'vfat'))
    if include_ext4:
        parts.append((LINUX_FS_GUID, 'cloudimg-rootfs', 512, 1999, 'ext4'))

    header_off = SECTOR_SIZE
    data[header_off:header_off + 8] = b'EFI PART'
    struct.pack_into('<I', data, header_off + 8, 0x00010000)
    struct.pack_into('<I', data, header_off + 12, 92)
    struct.pack_into('<4Q', data, header_off + 24, 1, total_sectors - 1, 34, total_sectors - 34)
    struct.pack_into('<QII', data, header_off + 72, 2, 128, 128)

    table_off = 2 * SECTOR_SIZE
    for idx, (guid, name, first_lba, last_lba, fs_kind) in enumerate(parts):
        entry_off = table_off + idx * 128
        data[entry_off:entry_off + 16] = encode_gpt_guid(guid)
        data[entry_off + 16:entry_off + 32] = bytes([idx + 1]) * 16
        struct.pack_into('<QQQ', data, entry_off + 32, first_lba, last_lba, 0)
        encoded_name = name.encode('utf-16le')[:72]
        data[entry_off + 56:entry_off + 56 + len(encoded_name)] = encoded_name

        part_off = first_lba * SECTOR_SIZE
        if fs_kind == 'vfat':
            data[part_off + 54:part_off + 62] = b'FAT16   '
            data[part_off + 510:part_off + 512] = b'\x55\xaa'
        elif fs_kind == 'ext4':
            magic_pos = part_off + EXT4_MAGIC_OFFSET
            data[magic_pos:magic_pos + 2] = EXT4_MAGIC
            struct.pack_into('<I', data, part_off + 1024 + 96, 0x40)
    struct.pack_into('<I', data, header_off + 88, zlib.crc32(data[table_off:table_off + 16384]))
    struct.pack_into('<I', data, header_off + 16, zlib.crc32(data[header_off:header_off + 92]))

    Path(path).write_bytes(data)
    return Path(path)


class UefiDeviceTreeTest(unittest.TestCase):
    def test_all_sources_compile_without_warnings(self):
        for source in sorted(DEFAULT_DTS.parent.glob('*.dts')):
            with self.subTest(source=source):
                proc = subprocess.run(['dtc', '-I', 'dts', '-O', 'dtb', '-W',
                                       'no-unit_address_vs_reg', '-o', os.devnull, source],
                                      capture_output=True, check=True)
                self.assertEqual(proc.stderr, b'')

    def test_static_hardware_contract(self):
        boards = {'raptor-rva23-uefi': '0 80000000', 'raptor-ku15p-ebbr': '1 0',
                  'raptor-ku5p-ebbr': '0 80000000'}
        with tempfile.TemporaryDirectory() as tmp:
            for board, size in boards.items():
                with self.subTest(board=board):
                    dtb = compile_dtb(DEFAULT_DTS.with_name(board + '.dts'), Path(tmp) / 'out.dtb')

                    def get(node, prop, kind='s'):
                        return subprocess.check_output(
                            ['fdtget', '-t', kind, dtb, node, prop], text=True).strip()

                    self.assertEqual(get('/aliases', 'serial0'), '/soc/serial@10000000')
                    self.assertEqual(get('/chosen', 'stdout-path'), 'serial0:115200n8')
                    self.assertEqual(get('/memory@80000000', 'reg', 'x'), '0 80000000 ' + size)
                    self.assertEqual(get('/cpus', 'timebase-frequency', 'u'), '1000000')
                    cpu = '/cpus/cpu@0'
                    letters, *suffixes = get(cpu, 'riscv,isa').split('_')
                    exts = set(get(cpu, 'riscv,isa-extensions').split())
                    self.assertEqual(set(letters[4:]) | set(suffixes), exts)
                    self.assertEqual(letters, 'rv64imafdcbvh')
                    rows = DEFAULT_DTS.with_name('raptor-rva23.isa').read_text().splitlines()
                    self.assertEqual(get(cpu, 'riscv,isa'), ''.join(rows))
                    for ext in ('zicbom', 'zicbop', 'zicboz', 'svinval', 'svnapot', 'svpbmt',
                                'sstc', 'sscofpmf', 'supm', 'ssnpm', 'smnpm', 'smstateen',
                                'zihintntl', 'ss1p13', 'zvfhmin', 'zic64b', 'svvptc'):
                        self.assertIn(ext, exts)
                    plic = '/soc/interrupt-controller@c000000'
                    self.assertEqual(get(plic, 'riscv,ndev', 'u'), '31')
                    self.assertEqual(get('/soc/serial@10000000', 'interrupts', 'u'), '1')
                    rtc = '101000' if board == 'raptor-rva23-uefi' else '10009000'
                    node = '/soc/rtc@' + rtc
                    self.assertEqual(get(node, 'compatible'), 'google,goldfish-rtc')
                    self.assertEqual(get(node, 'reg', 'x'), f'0 {rtc} 0 1000')
                    self.assertEqual(get(node, 'interrupts', 'u'), '6')
                    for bus, irq in [('virtio_blk0@10001000', 3), ('virtio_net@10002000', 2),
                                     ('virtio_rng@10003000', 5), ('virtio_blk1@10004000', 7),
                                     ('sdhci@42000000', 4)]:
                        node = '/soc/' + bus
                        self.assertEqual(get(node, 'interrupts', 'u'), str(irq))
                        self.assertEqual(get(node, 'dma-coherent', 'x'), '')
                        if bus.startswith('virtio'):
                            self.assertEqual(get(node, 'compatible'), 'virtio,mmio')
                    pci = '/soc/pcie@41000000'
                    self.assertEqual(get(pci, 'compatible'), 'pci-host-ecam-generic')
                    self.assertEqual(get(pci, 'dma-coherent', 'x'), '')
                    irqmap = get(pci, 'interrupt-map', 'u').split()
                    self.assertEqual(irqmap[4::6], [get(plic, 'phandle', 'u')] * 4)
                    self.assertEqual(irqmap[5::6], ['11', '12', '13', '14'])
                    for reset, value in [('reboot', '7777'), ('poweroff', '5555')]:
                        self.assertEqual(get('/' + reset, 'compatible'), 'syscon-' + reset)
                        self.assertEqual(get('/' + reset, 'value', 'x'), value)


class UbuntuCloudTest(unittest.TestCase):
    def test_release_point_and_daily(self):
        for series, build, stem, suffix in [
            ('26.04', 'release', 'ubuntu-26.04.1', 'releases/resolute/release'),
            ('26.10', 'release-20261201.1', 'ubuntu-26.10', 'releases/stonking/release-20261201.1'),
            ('26.10', 'current', 'stonking', 'stonking/current'),
            ('26.04', '20260701', 'resolute', 'resolute/20260701'),
        ]:
            self.assertTrue(ubuntu_cloud.directory(series, build).endswith('/' + suffix))
            name = stem + '-server-cloudimg-riscv64.img'
            line = 'f' * 64 + ' *' + name
            sums = line.replace('riscv64', 'amd64') + '\n' + line + '\n' + line + '.manifest'
            self.assertEqual(ubuntu_cloud.manifest_entry(sums, series, build), ('f' * 64, name))
            with self.assertRaises(ValueError):
                ubuntu_cloud.manifest_entry(sums + '\n' + line, series, build)
            with self.assertRaises(ValueError):
                ubuntu_cloud.manifest_entry(line + '.xz', series, build)
        with self.assertRaises(ValueError):
            ubuntu_cloud.directory('26.10', 'release/../current')

    def test_bad_signature_prevents_image_download(self):
        with tempfile.TemporaryDirectory() as tmp:
            cache = Path(tmp)
            keyring = cache / 'keyring'
            keyring.touch()
            failure = subprocess.CalledProcessError(1, 'gpgv')
            with mock.patch.object(ubuntu_cloud, 'download') as fetch, \
                    mock.patch.object(subprocess, 'run', side_effect=failure) as check:
                with self.assertRaises(subprocess.CalledProcessError):
                    ubuntu_cloud.fetch_verified(cache, '26.10', 'release', keyring)
                self.assertEqual(check.call_args.args[0][:3], ['gpgv', '--keyring', keyring.resolve()])
                self.assertEqual(fetch.call_count, 2)
            self.assertEqual(list(cache.iterdir()), [keyring])

    @unittest.skipUnless(shutil.which('qemu-img'), 'qemu-img required')
    def test_guest_writes_persist_only_in_separate_copy(self):
        with tempfile.TemporaryDirectory() as tmp:
            work = Path(tmp)
            src = work / 'ubuntu.img'
            make_synthetic_gpt_image(src)
            digest = sha256_file(src)
            report = dict(image=str(src), format='raw', sha256_before=digest,
                          disk_size_bytes=src.stat().st_size)
            raw = ubuntu_cloud.working_disk(work, report, 'ku15p')
            self.assertEqual(raw.read_bytes(), src.read_bytes())
            with raw.open('r+b') as f:
                f.seek(8192)
                f.write(b'update')
            self.assertEqual(ubuntu_cloud.working_disk(work, report, 'ku15p'), raw)
            self.assertEqual(raw.read_bytes()[8192:8198], b'update')
            overlay = ubuntu_cloud.working_disk(work, report, 'qemu')
            self.assertEqual(ubuntu_cloud.working_disk(work, report, 'qemu'), overlay)
            self.assertEqual(sha256_file(src), digest)
            for target in ('qemu', 'ku15p'):
                with self.assertRaisesRegex(ValueError, 'different base'):
                    ubuntu_cloud.working_disk(work, dict(report, sha256_before='1' * 64), target)
            raw.unlink()
            raw.hardlink_to(src)
            with self.assertRaisesRegex(ValueError, 'alias'):
                ubuntu_cloud.working_disk(work, report, 'ku15p')

    def test_slow_board_keeps_cloud_user_and_disables_auto_login(self):
        key = 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAITest'
        user_data = render_user_data(ssh_authorized_keys=[key], slow_board=True,
                                     serial_autologin=False, report_boot=True)
        self.assertEqual(user_data.count(key), 1)
        self.assertIn('  - default', user_data)
        self.assertNotIn('  - name: "ubuntu"', user_data)
        self.assertNotIn('autologin', user_data)
        self.assertIn('ssh_genkeytypes: [ed25519]', user_data)
        self.assertIn('/etc/systemd/system/user@.service.d/zz-raptor.conf', user_data)
        self.assertIn('TimeoutStopSec=900s', user_data)
        self.assertNotIn('GSSAPIAuthentication', user_data)
        self.assertIn('modprobe kvm', user_data)
        self.assertIn('modprobe dw_wdt', user_data)
        self.assertIn('setpriv --reuid=upki --regid=upki', user_data)
        self.assertNotIn('EBBR_UPKI', render_user_data())
        self.assertIn('/run/cloud-init/instance-data.json', user_data)
        self.assertNotIn('cloud-init query', user_data)
        self.assertNotIn('runcmd:', user_data)
        self.assertNotIn('systemctl daemon-reload', user_data)

    def test_initial_revocation_filter_checks_digest_and_keeps_existing_cache(self):
        data = b'filter'
        name = '20261202-0-default.filter'
        manifest = json.dumps({'files': [
            {'filename': '../' + name},
            {'filename': name + '.delta'},
            {'filename': name, 'size': len(data), 'hash': hashlib.sha256(data).hexdigest()},
        ]})
        with tempfile.TemporaryDirectory() as td, mock.patch.object(ebbr_upki, 'download') as get:
            cache = Path(td)
            get.side_effect = [manifest, b'broken', manifest, data, manifest]
            with self.assertRaisesRegex(ValueError, 'manifest mismatch'):
                ebbr_upki.prime(cache)
            self.assertEqual(list(cache.iterdir()), [])
            ebbr_upki.prime(cache)
            self.assertEqual((cache / name).read_bytes(), data)
            (cache / name).write_bytes(b'existing')
            ebbr_upki.prime(cache)
            self.assertEqual((cache / name).read_bytes(), b'existing')
            self.assertEqual(get.call_count, 5)


class CidataTest(unittest.TestCase):
    def test_render_user_data_contains_expected_yaml_keys(self):
        yaml_text = render_user_data(
            username='ubuntu',
            ssh_authorized_keys=['ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAITest test@raptor'],
            password='raptor-test-password',
            serial_autologin=True,
            ntp_servers=['ntp.ubuntu.com', 'pool.ntp.org'],
        )
        self.assertTrue(yaml_text.startswith('#cloud-config\n'))
        for expected in (
            'ssh_authorized_keys:',
            'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAITest test@raptor',
            'chpasswd:',
            'write_files:',
            'DefaultTimeoutStartSec=600s',
            'DefaultDeviceTimeoutSec=1800s',
            'serial-getty@ttyS0.service.d/autologin.conf',
            'timesyncd.conf.d/90-raptor-ntp.conf',
            'NTP=ntp.ubuntu.com pool.ntp.org',
            'bootcmd:',
            'systemctl daemon-reload',
        ):
            self.assertIn(expected, yaml_text)

    def test_create_cidata_iso_image(self):
        with tempfile.TemporaryDirectory() as tmp:
            out = Path(tmp) / 'cidata.iso'
            info = create_cidata_image(
                out,
                fmt='iso',
                hostname='raptor-uefi-test',
                ssh_authorized_keys=['ssh-ed25519 AAAAC3Test key@host'],
            )
            self.assertEqual(info['format'], 'iso')
            self.assertEqual(info['files'], ['meta-data', 'network-config', 'user-data'])
            self.assertEqual(info['sha256'], sha256_file(out))

            raw = out.read_bytes()
            # ISO9660 Primary Volume Descriptor at sector 16 (offset 32768)
            self.assertEqual(raw[32768:32774], b'\x01CD001')
            vol_id = raw[32768 + 40:32768 + 72].decode('ascii', errors='ignore').strip()
            self.assertEqual(vol_id.lower(), 'cidata')
            self.assertIn(b'#cloud-config', raw)
            self.assertIn(b'local-hostname: "raptor-uefi-test"', raw)
            self.assertIn(b'ssh-ed25519 AAAAC3Test key@host', raw)

    def test_create_cidata_vfat_image(self):
        with tempfile.TemporaryDirectory() as tmp:
            out = Path(tmp) / 'cidata.vfat'
            info = create_cidata_image(
                out,
                fmt='vfat',
                hostname='raptor-fat-test',
                include_network_config=False,
            )
            self.assertEqual(info['format'], 'vfat')
            self.assertEqual(info['files'], ['meta-data', 'user-data'])
            raw = out.read_bytes()
            self.assertEqual(raw[510:512], b'\x55\xaa')
            label = raw[43:54].decode('ascii', errors='ignore').strip().lower()
            self.assertEqual(label, 'cidata')
            self.assertIn(b'#cloud-config', raw)
            self.assertIn(b'local-hostname: "raptor-fat-test"', raw)


class InspectImgTest(unittest.TestCase):
    def test_guid_roundtrip(self):
        raw = encode_gpt_guid(ESP_GUID)
        self.assertEqual(len(raw), 16)
        self.assertEqual(parse_gpt_guid(raw), ESP_GUID)
        self.assertEqual(parse_gpt_guid(encode_gpt_guid(LINUX_FS_GUID)), LINUX_FS_GUID)

    def test_inspect_raw_gpt_with_esp_and_ext4_is_read_only(self):
        with tempfile.TemporaryDirectory() as tmp:
            img = make_synthetic_gpt_image(Path(tmp) / 'ubuntu.img')
            before_sha = sha256_file(img)
            report = inspect_image(img)
            after_sha = sha256_file(img)

            self.assertEqual(before_sha, after_sha)
            self.assertEqual(report['format'], 'raw')
            self.assertTrue(report['has_esp'])
            self.assertEqual(report['esp_partitions'], [1])
            self.assertTrue(report['has_ext4_root'])
            self.assertEqual(report['ext4_partitions'], [2])
            self.assertTrue(report['uefi_bootable'])
            self.assertEqual(len(report['partitions']), 2)
            self.assertEqual(report['partitions'][0]['type_guid'], ESP_GUID)
            self.assertEqual(report['partitions'][0]['filesystem'], 'vfat')
            self.assertEqual(report['partitions'][1]['filesystem'], 'ext4')

    def test_inspect_qcow2_gpt_image(self):
        if not shutil.which('qemu-img'):
            self.skipTest('qemu-img not installed')
        with tempfile.TemporaryDirectory() as tmp:
            raw_img = make_synthetic_gpt_image(Path(tmp) / 'ubuntu.raw')
            qcow2_img = Path(tmp) / 'ubuntu.qcow2'
            subprocess.run(
                ['qemu-img', 'convert', '-f', 'raw', '-O', 'qcow2',
                 str(raw_img), str(qcow2_img)],
                check=True,
            )
            before_sha = sha256_file(qcow2_img)
            report = inspect_image(qcow2_img)
            self.assertEqual(before_sha, sha256_file(qcow2_img))
            self.assertEqual(report['format'], 'qcow2')
            self.assertTrue(report['has_esp'])
            self.assertTrue(report['has_ext4_root'])
            self.assertTrue(report['uefi_bootable'])

    def test_inspect_missing_esp_and_non_gpt(self):
        with tempfile.TemporaryDirectory() as tmp:
            no_esp = make_synthetic_gpt_image(
                Path(tmp) / 'no-esp.img', include_esp=False, include_ext4=True
            )
            report = inspect_image(no_esp)
            self.assertFalse(report['has_esp'])
            self.assertTrue(report['has_ext4_root'])
            self.assertFalse(report['uefi_bootable'])

            bad = Path(tmp) / 'not-gpt.img'
            bad.write_bytes(b'\x00' * 4096)
            with self.assertRaisesRegex(ValueError, 'EFI PART'):
                inspect_image(bad)


class UbootConfigAndBundleTest(unittest.TestCase):
    def test_uboot_config_fragment_contains_required_options(self):
        cfg = render_uboot_config()
        for symbol in (
            'qemu-riscv64_smode_defconfig',
            'CONFIG_EFI_LOADER=y',
            'CONFIG_CMD_BOOTEFI=y',
            'CONFIG_VIRTIO_MMIO=y',
            'CONFIG_VIRTIO_BLK=y',
            'CONFIG_VIRTIO_NET=y',
            'CONFIG_NVME_PCI=y',
            'CONFIG_PCI_HOST_GENERIC=y',
            'CONFIG_MMC_SDHCI=y',
            'CONFIG_EFI_RNG_PROTOCOL=y',
            'CONFIG_SYS_RISCV_ZICBOM',
            'CONFIG_USE_BOOTCOMMAND=y',
            'CONFIG_BOOTCOMMAND=',
            'EFI/BOOT/BOOTRISCV64.EFI',
            'bootefi',
            'fdtcontroladdr',
        ):
            self.assertIn(symbol, cfg)

        with tempfile.TemporaryDirectory() as tmp:
            out = Path(tmp) / 'raptor_rva23_efi.config'
            write_uboot_config(out)
            self.assertEqual(out.read_text(encoding='utf-8'), cfg)

    def test_bundle_creates_manifest_and_injects_fresh_rng_seed(self):
        with tempfile.TemporaryDirectory() as tmp:
            work = Path(tmp)
            fw = work / 'fw_dynamic.bin'
            fw.write_bytes(b'OPENSBI-DYNAMIC-PLACEHOLDER')
            uboot = work / 'u-boot.bin'
            uboot.write_bytes(b'UBOOT-EFI-PLACEHOLDER')

            bundle_a = work / 'bundle-a'
            manifest_a = create_bundle(
                bundle_a,
                firmware=fw,
                firmware_mode='fw_dynamic',
                uboot=uboot,
                dts=DEFAULT_DTS,
            )
            self.assertEqual(manifest_a['schema'], 'raptor-uboot-efi-bundle-v1')
            self.assertTrue(manifest_a['rng_seed_injected'])
            self.assertEqual(manifest_a['rng_seed_bytes'], 32)
            for name, digest in manifest_a['files'].items():
                self.assertEqual(sha256_file(bundle_a / name), digest)
            self.assertEqual(
                set(manifest_a['files'].keys()),
                {'fw_dynamic.bin', 'u-boot.bin', 'raptor-rva23-uefi.dtb', 'cidata.img'},
            )

            seed_a = subprocess.check_output(
                ['fdtget', '-t', 'bx', str(bundle_a / 'raptor-rva23-uefi.dtb'),
                 '/chosen', 'rng-seed'],
                text=True,
            ).split()
            self.assertEqual(len(seed_a), 32)

            # A second bundle must get a distinct fresh 256-bit rng-seed
            bundle_b = work / 'bundle-b'
            create_bundle(bundle_b, firmware=fw, firmware_mode='fw_payload', dts=DEFAULT_DTS)
            seed_b = subprocess.check_output(
                ['fdtget', '-t', 'bx', str(bundle_b / 'raptor-rva23-uefi.dtb'),
                 '/chosen', 'rng-seed'],
                text=True,
            ).split()
            self.assertEqual(len(seed_b), 32)
            self.assertNotEqual(seed_a, seed_b)

    def test_inject_rng_seed_validates_length(self):
        with tempfile.TemporaryDirectory() as tmp:
            dtb = compile_dtb(DEFAULT_DTS, Path(tmp) / 'test.dtb')
            with self.assertRaisesRegex(ValueError, '32 bytes'):
                inject_rng_seed(dtb, seed=b'short')

    def test_qemu_smoke_command_and_cli_smoke(self):
        with tempfile.TemporaryDirectory() as tmp:
            work = Path(tmp)
            img = make_synthetic_gpt_image(work / 'ubuntu.img')
            bios = work / 'fw_dynamic.bin'
            bios.write_bytes(b'fw')
            uboot = work / 'u-boot.bin'
            uboot.write_bytes(b'ub')
            cidata = work / 'cidata.img'
            create_cidata_image(cidata, fmt='iso')

            cmd = build_qemu_smoke_command(
                bios=bios, kernel=uboot, disk=img, cidata=cidata
            )
            self.assertEqual(cmd[0], 'qemu-system-riscv64')
            self.assertIn('virt', cmd)
            self.assertIn('rva23s64', cmd)
            self.assertIn('-snapshot', cmd)
            self.assertTrue(any('id=osdisk' in arg for arg in cmd))
            self.assertTrue(any('id=cidata' in arg for arg in cmd))
            self.assertTrue(any('virtio-rng-device' in arg for arg in cmd))

            buf = io.StringIO()
            with redirect_stdout(buf):
                uboot_efi.main([
                    'qemu-smoke', '--bios', str(bios), '--kernel', str(uboot),
                    '--disk', str(img), '--cidata', str(cidata), '--json',
                ])
            parsed = json.loads(buf.getvalue())
            self.assertEqual(parsed['command'], cmd)


class EbbrEvidenceTest(unittest.TestCase):
    def test_rejects_seed_on_the_os_transport_and_incomplete_boot(self):
        output = (
            b'OpenSBI v1.8\nU-Boot 2025.10\nLinux version 7.0.0-generic Ubuntu\n'
            b'efi: EFI v2.11 by Das U-Boot\nefi: INITRD=0xfde54040\n'
            b'EBBR NoCloud root=ext4 os=/sys/10001000.virtio/block/vdb/vdb1 '
            b'seed=/sys/10004000.virtio/block/vda\r\n'
        )

        def monitor(serial, grub=True):
            emit = 'import sys; sys.stdout.buffer.write(' + repr(serial) + ')'
            uboot_efi.monitor_boot([sys.executable, '-c', emit], 3, io.BytesIO(), grub)

        monitor(output)
        with self.assertRaisesRegex(RuntimeError, 'NoCloud'):
            monitor(output.replace(b'10004000', b'10001000'))
        with self.assertRaisesRegex(RuntimeError, 'GRUB'):
            monitor(output, grub=False)
        with self.assertRaisesRegex(RuntimeError, 'generic kernel'):
            monitor(b'OpenSBI v1.8')

    @unittest.skipUnless(shutil.which('mdir'), 'mtools is required to check a FAT seed')
    def test_custom_cidata_requires_real_nocloud_files(self):
        with tempfile.TemporaryDirectory() as tmp:
            seed = Path(tmp) / 'seed.img'
            create_cidata_image(seed, fmt='fat16')
            uboot_efi.verify_cidata(seed)
            subprocess.run(['mdel', '-i', seed, '::/meta-data'], check=True)
            with self.assertRaisesRegex(ValueError, 'meta-data'):
                uboot_efi.verify_cidata(seed)
            create_cidata_image(seed, fmt='iso')
            uboot_efi.verify_cidata(seed)


class VerifiedImageTest(unittest.TestCase):
    @unittest.skipUnless(shutil.which('mcopy'), 'mtools is required for ESP verification')
    def test_real_fat_fallback_and_unchanged_raw_and_qcow2(self):
        with tempfile.TemporaryDirectory() as tmp:
            work = Path(tmp)
            disk = make_synthetic_gpt_image(work / 'ubuntu.img')
            esp = work / 'esp.img'
            esp.write_bytes(bytes(448 * SECTOR_SIZE))
            subprocess.run(['mformat', '-i', esp, '-T', '448', '::'], check=True)
            subprocess.run(['mmd', '-i', esp, '::/EFI', '::/EFI/BOOT'], check=True)

            def install_esp():
                with disk.open('r+b') as stream:
                    stream.seek(64 * SECTOR_SIZE)
                    stream.write(esp.read_bytes())

            install_esp()
            before = sha256_file(disk)
            with self.assertRaisesRegex(ValueError, 'BOOTRISCV64.EFI'):
                uboot_efi.verify_image(disk)
            self.assertEqual(sha256_file(disk), before)
            binary = bytearray(512)
            binary[:2] = b'MZ'
            struct.pack_into('<I', binary, 60, 128)
            binary[128:132] = b'PE\0\0'
            struct.pack_into('<H', binary, 128 + 20, 240)
            struct.pack_into('<H', binary, 128 + 24, 0x20b)
            struct.pack_into('<H', binary, 128 + 24 + 68, 10)
            for machine in (0xaa64, 0x5064):
                struct.pack_into('<H', binary, 132, machine)
                app = work / 'app.efi'
                app.write_bytes(binary)
                subprocess.run(['mcopy', '-o', '-i', esp, app, '::/' + uboot_efi.EFI_FALLBACK],
                               check=True)
                install_esp()
                if machine == 0xaa64:
                    with self.assertRaisesRegex(ValueError, 'RV64 EFI'):
                        uboot_efi.verify_image(disk)
            disks = [disk]
            if shutil.which('qemu-img'):
                qcow = work / 'cloud.img'
                subprocess.run(['qemu-img', 'convert', '-f', 'raw', '-O', 'qcow2', disk, qcow],
                               check=True)
                disks.append(qcow)
            for image in disks:
                digest = sha256_file(image)
                report = uboot_efi.verify_image(image, digest)
                self.assertEqual(report['efi']['sha256'], sha256_file(app))
                self.assertEqual(report['sha256_before'], digest)
                self.assertEqual(report['sha256_after'], digest)
                self.assertEqual(report['ext4_partitions'], [2])

            with disk.open('r+b') as stream:
                stream.seek(SECTOR_SIZE + 16)
                stream.write(bytes(4))
            with self.assertRaisesRegex(ValueError, 'checksum'):
                uboot_efi.verify_image(disk)


@unittest.skipUnless(shutil.which('riscv64-unknown-elf-gcc'), 'bare-metal RV64 GCC is required')
class BootromTest(unittest.TestCase):
    def test_prepare_verified_slots_and_jtag(self):
        with tempfile.TemporaryDirectory() as tmp:
            work = Path(tmp)
            bundle = work / 'firmware $[0]'
            fw = work / 'fw'
            fw.write_bytes(b'firmware')
            ub = work / 'uboot'
            ub.write_bytes(b'stock S-mode U-Boot')
            pins = dict(opensbi_sha256=sha256_file(fw), uboot_sha256=sha256_file(ub))
            with self.assertRaisesRegex(ValueError, 'SHA-256 mismatch'):
                uboot_efi.prepare_ebbr(bundle, fw, ub)
            self.assertFalse((bundle / 'manifest.json').exists())
            manifest = uboot_efi.prepare_ebbr(bundle, fw, ub, flash_header=0x30000000, **pins)
            uboot_efi.verify_bundle(bundle)
            self.assertEqual((bundle / 'fw_dynamic.bin').read_bytes(), fw.read_bytes())
            self.assertEqual((bundle / 'u-boot.bin').read_bytes(), ub.read_bytes())
            self.assertEqual((bundle / 'ebbr.dtb').read_bytes(),
                             compile_dtb(DEFAULT_DTS, work / 'static.dtb').read_bytes())
            blobs = [(bundle / name).read_bytes() for name in uboot_efi.SLOTS]
            hdr = struct.pack('<4sIIIQQ', b'EBBR', *map(len, blobs), 0, 0)
            self.assertEqual(hdr, (bundle / 'ebbr.header').read_bytes())
            flash = struct.pack('<4sIIIQQ', b'EBBR', *map(len, blobs), 0x30000020, 0)
            self.assertEqual((bundle / 'ebbr.flash').read_bytes(), flash + b''.join(blobs))
            self.assertEqual(manifest, uboot_efi.prepare_ebbr(
                bundle, fw, ub, flash_header=0x30000000, **pins))
            with self.assertRaisesRegex(ValueError, 'DDR slot'):
                uboot_efi.boot_header([0x200001, 1, 1])
            script = work / 'scripts/load.tcl'
            uboot_efi.jtag_load_script(bundle, script)
            lines = script.read_text().splitlines()
            loads = [line.split()[-2] for line in lines if line.startswith('load_image')]
            self.assertEqual(loads, ['0x80000000', '0x80200000', '0x82000000', '0x82200000'])
            self.assertIn('riscv set_mem_access sysbus', lines)
            self.assertLess(lines.index('reset halt'), lines.index('mww 0x82200000 0'))
            self.assertEqual(lines[-2:], ['resume 0x20000000', 'shutdown'])
            if shutil.which('tclsh'):
                harness = ('proc unknown {args} {}\n'
                           'proc load_image {path args} {if {![file isfile $path]} {exit 1}}\n'
                           'source [lindex $argv 0]\n')
                runner = work / 'mock.tcl'
                runner.write_text(harness)
                subprocess.run(['tclsh', runner, script], check=True)
            uboot_efi.prepare_ebbr(bundle, fw, ub, **pins)
            self.assertFalse((bundle / 'ebbr.flash').exists())
            (bundle / 'u-boot.bin').write_bytes(b'changed')
            with self.assertRaisesRegex(ValueError, 'SHA-256'):
                uboot_efi.jtag_load_script(bundle, script)

    @unittest.skipUnless(shutil.which('qemu-system-riscv64'), 'QEMU virt is required')
    def test_qemu_registers_and_all_three_loaders(self):
        # This replaces OpenSBI at its entry PC. Compare live a0/a1/a2 and the pointed-to
        # ROM words, then check the last byte of each odd-sized copied payload.
        probe = """
            .global _start
        _start:
            bnez a0, fail
            li t0, 0x82000000
            bne a1, t0, fail
            lbu t0, 4(a1)
            li t1, 0x99
            bne t0, t1, fail
            li t0, 0x80200000
            lbu t0, 2(t0)
            li t1, 0xff
            bne t0, t1, fail
            andi t0, a2, 7
            bnez t0, fail
            li t0, 0x20000000
            sub t0, a2, t0
            li t1, 512-48
            bgtu t0, t1, fail
            lla t0, expected
            li t1, 6
        next:
            ld t2, 0(t0)
            ld t3, 0(a2)
            bne t2, t3, fail
            addi t0, t0, 8
            addi a2, a2, 8
            addi t1, t1, -1
            bnez t1, next
            li t0, 0x10000000
            li t1, 75
            sb t1, 0(t0)
            li t1, 0x5555
            j finish
        fail:
            li t1, 0x13333
        finish:
            li t0, 0x100000
            sw t1, 0(t0)
            j finish
            .balign 8
        expected: .dword 0x4942534f, 2, 0x80200000, 1, 0, 0
            .section .handoff,"ax"
            li a1, 0x82000000
            lla a2, expected
            li t0, 0x20000000
            jr t0
        """
        with tempfile.TemporaryDirectory() as tmp:
            work = Path(tmp)
            source = work / 'probe.S'
            source.write_text(probe)
            elf = work / 'probe.elf'
            subprocess.run(['riscv64-unknown-elf-gcc', '-march=rv64i', '-mabi=lp64', '-nostdlib',
                            '-Wl,--build-id=none,--no-relax,-Ttext=0x80000000',
                            '-Wl,--section-start=.handoff=0x82300000', source, '-o', elf],
                           check=True)
            fw = work / 'fw_dynamic.bin'
            objcopy = ['riscv64-unknown-elf-objcopy', '-O', 'binary', '-j']
            subprocess.run([*objcopy, '.text', elf, fw], check=True)
            subprocess.run([*objcopy, '.handoff', elf, work / 'handoff'], check=True)
            (work / 'u-boot.bin').write_bytes(b'UB\xff')
            (work / 'ebbr.dtb').write_bytes(bytes.fromhex('d00dfeed99'))
            blobs = [(work / name).read_bytes() for name in uboot_efi.SLOTS]
            flash = 0x83000000
            uboot_efi.build_bootrom(work, flash_header=flash)
            rom = (work / 'ebbr_bootrom.bin').read_bytes()
            words = (work / 'ebbr_bootrom.hex').read_text().splitlines()
            self.assertLess(len(rom), 512)
            self.assertEqual(b''.join(struct.pack('<Q', int(w, 16)) for w in words), rom)
            for mode in ('preloaded', 'registers', 'flash', 'uart'):
                with self.subTest(mode=mode):
                    cmd = ['qemu-system-riscv64', '-M', 'virt', '-m', '64M', '-smp', '2',
                           '-display', 'none', '-serial', 'stdio', '-monitor', 'none',
                           '-bios', 'none', '-no-reboot']
                    cmd += uboot_efi.qemu_loader(work / 'ebbr_bootrom.bin', 0x20000000,
                                                 reset_pc=mode != 'registers')
                    cmd += ['-device', 'loader,addr=0x20000000,cpu-num=1']
                    sizes = list(map(len, blobs))
                    header = uboot_efi.boot_header(sizes)
                    stdin = b''
                    if mode in ('preloaded', 'registers'):
                        for name, addr in uboot_efi.SLOTS.items():
                            cmd += uboot_efi.qemu_loader(work / name, addr)
                        if mode == 'registers':
                            cmd += uboot_efi.qemu_loader(
                                work / 'handoff', 0x82300000, reset_pc=True)
                        else:
                            (work / 'header').write_bytes(header)
                            cmd += uboot_efi.qemu_loader(work / 'header', 0x82200000)
                    elif mode == 'flash':
                        # A stale DDR header points at blank slots. Try the valid mapped image.
                        (work / 'header').write_bytes(header)
                        cmd += uboot_efi.qemu_loader(work / 'header', 0x82200000)
                        header = uboot_efi.boot_header(sizes, flash + 32)
                        (work / 'flash').write_bytes(header + b''.join(blobs))
                        cmd += uboot_efi.qemu_loader(work / 'flash', flash)
                    else:
                        bad = struct.pack('<4sIIIQQ', b'EBBR', 0x200001, 1, 1, 0, 0)
                        stdin = bad + header + b''.join(blobs)
                    run = subprocess.run(cmd, input=stdin, capture_output=True, timeout=10)
                    self.assertEqual(run.returncode, 0, run.stderr)
                    banner = b'EBBR\r\n' * 2 if mode == 'uart' else b''
                    self.assertEqual(run.stdout, banner + b'K')


class NetbootAndSmpTest(unittest.TestCase):
    def test_smp2_ebbr_dts_compiles_with_two_harts(self):
        dts = DEFAULT_DTS.parent / 'raptor-ku15p-ebbr-smp2.dts'
        with tempfile.TemporaryDirectory() as tmp:
            dtb = Path(tmp) / 'smp2.dtb'
            compile_dtb(dts, dtb)
            for cpu in ('/cpus/cpu@0', '/cpus/cpu@1'):
                res = subprocess.run(['fdtget', str(dtb), cpu, 'mmu-type'],
                                     capture_output=True, text=True, check=True)
                self.assertEqual(res.stdout.strip(), 'riscv,sv48')

    @unittest.skipUnless(shutil.which('qemu-system-riscv64'), 'QEMU virt is required')
    def test_qemu_smp_handoff(self):
        # Both hart 0 and hart 1 must reach OpenSBI (0x80000000) with their own
        # mhartid, DTB=0x82000000, and valid fw_dynamic_info in ROM.
        probe = """
            .global _start
        _start:
            li t0, 0x82000000
            bne a1, t0, fail
            li t0, 0x20000000
            sub t0, a2, t0
            li t1, 512-48
            bgtu t0, t1, fail
            li t0, 1
            sll t0, t0, a0
            li t1, 0x82400000
            amoor.w.aqrl zero, t0, (t1)
            bnez a0, wait_done
        wait_both:
            fence r, r
            lw t2, 0(t1)
            li t3, 3
            bne t2, t3, wait_both
            li t0, 0x10000000
            li t1, 83           /* 'S' */
            sb t1, 0(t0)
            li t1, 0x5555
            j finish
        wait_done:
            wfi
            j wait_done
        fail:
            li t1, 0x13333
        finish:
            li t0, 0x100000
            sw t1, 0(t0)
            j finish
        """
        with tempfile.TemporaryDirectory() as tmp:
            work = Path(tmp)
            src = work / 'smp_probe.S'
            src.write_text(probe)
            elf = work / 'smp_probe.elf'
            subprocess.run(['riscv64-unknown-elf-gcc', '-march=rv64ia', '-mabi=lp64', '-nostdlib',
                            '-Wl,--build-id=none,--no-relax,-Ttext=0x80000000', src, '-o', elf],
                           check=True)
            fw = work / 'fw_dynamic.bin'
            subprocess.run(['riscv64-unknown-elf-objcopy', '-O', 'binary', '-j', '.text', elf, fw],
                           check=True)
            (work / 'u-boot.bin').write_bytes(b'UB\xff')
            (work / 'ebbr.dtb').write_bytes(bytes.fromhex('d00dfeed99'))
            uboot_efi.build_bootrom(work, smp=True)
            rom = (work / 'ebbr_bootrom.bin').read_bytes()
            self.assertLess(len(rom), 512)
            sizes = [(work / name).stat().st_size for name in uboot_efi.SLOTS]
            (work / 'header').write_bytes(uboot_efi.boot_header(sizes))
            cmd = ['qemu-system-riscv64', '-M', 'virt', '-m', '64M', '-smp', '2',
                   '-display', 'none', '-serial', 'stdio', '-monitor', 'none',
                   '-bios', 'none', '-no-reboot']
            cmd += uboot_efi.qemu_loader(work / 'ebbr_bootrom.bin', 0x20000000, reset_pc=True)
            cmd += ['-device', 'loader,addr=0x20000000,cpu-num=1']
            for name, addr in uboot_efi.SLOTS.items():
                cmd += uboot_efi.qemu_loader(work / name, addr)
            cmd += uboot_efi.qemu_loader(work / 'header', 0x82200000)
            run = subprocess.run(cmd, capture_output=True, timeout=10)
            self.assertEqual(run.returncode, 0, run.stderr)
            self.assertEqual(run.stdout, b'S')

    def test_uboot_script_image_and_netboot_prepare(self):
        with tempfile.TemporaryDirectory() as tmp:
            work = Path(tmp)
            kernel = work / 'Image.src'
            initrd = work / 'initrd.src'
            kernel.write_bytes(b'KERNEL_BYTES' * 16)
            initrd.write_bytes(b'INITRD_BYTES' * 8)

            out_nfs = work / 'tftp-nfs'
            manifest = uboot_efi.prepare_netboot(
                out_nfs, kernel, root_mode='nfs',
                nfs_server='192.168.50.1', nfs_root='/srv/nfs/ubuntu',
            )
            self.assertEqual(manifest['schema'], 'raptor-uboot-netboot-v1')
            self.assertEqual(manifest['root_mode'], 'nfs')
            script = (out_nfs / 'boot.cmd').read_text()
            self.assertIn('tftpboot ${kernel_addr_r} Image', script)
            self.assertIn('vers=3,tcp,nolock,rsize=32768,wsize=32768', script)
            self.assertNotIn('noatime', script)
            self.assertIn('booti ${kernel_addr_r} - ${fdtcontroladdr}', script)

            img = (out_nfs / 'boot.scr.uimg').read_bytes()
            hdr = uboot_efi.UBOOT_IMG_HEADER.unpack(img[:64])
            self.assertEqual(hdr[0], uboot_efi.UBOOT_IMG_MAGIC)
            self.assertEqual(hdr[7:11], (5, 26, 6, 0))
            blank = uboot_efi.UBOOT_IMG_HEADER.pack(hdr[0], 0, *hdr[2:])
            self.assertEqual(hdr[1], zlib.crc32(blank) & 0xffffffff)
            self.assertEqual(hdr[6], zlib.crc32(img[64:]) & 0xffffffff)

            out_rd = work / 'tftp-initrd'
            uboot_efi.prepare_netboot(out_rd, kernel, initrd=initrd, root_mode='initrd')
            rd_script = (out_rd / 'boot.cmd').read_text()
            self.assertIn('tftpboot ${ramdisk_addr_r} initrd.img', rd_script)
            self.assertIn('booti ${kernel_addr_r} ${ramdisk_addr_r}:${filesize}', rd_script)
            pxe = (out_rd / 'pxelinux.cfg/default').read_text()
            self.assertIn('INITRD /initrd.img', pxe)

    def test_tftp_server_roundtrip_and_traversal_block(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            payload = bytes((i * 37) & 0xff for i in range(3200))
            (root / 'sample.bin').write_bytes(payload)

            probe_sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
            probe_sock.bind(('127.0.0.1', 0))
            port = probe_sock.getsockname()[1]
            probe_sock.close()

            server = threading.Thread(
                target=uboot_efi.serve_tftp,
                args=(root, '127.0.0.1', port, 1),
                daemon=True,
            )
            server.start()
            # Give server thread a brief moment to bind
            with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as cli:
                cli.settimeout(3.0)
                # 1. Path traversal must be rejected with TFTP ERROR 1
                bad_rrq = struct.pack('>H', 1) + b'../etc/passwd\x00octet\x00'
                for _ in range(10):
                    cli.sendto(bad_rrq, ('127.0.0.1', port))
                    try:
                        pkt, _ = cli.recvfrom(512)
                        break
                    except socket.timeout:
                        continue
                self.assertEqual(struct.unpack('>HH', pkt[:4]), (5, 1))

                # 2. Valid RFC 2348 blksize=1468 + tsize download
                rrq = (struct.pack('>H', 1)
                       + b'sample.bin\x00octet\x00blksize\x001468\x00tsize\x000\x00')
                cli.sendto(rrq, ('127.0.0.1', port))
                oack, peer = cli.recvfrom(512)
                self.assertEqual(struct.unpack('>H', oack[:2])[0], 6)
                self.assertIn(b'blksize\x001468\x00', oack[2:])
                self.assertIn(f'tsize\x00{len(payload)}\x00'.encode(), oack[2:])
                cli.sendto(struct.pack('>HH', 4, 0), peer)
                received = bytearray()
                seen_blocks = []
                while True:
                    pkt, data_peer = cli.recvfrom(2048)
                    op, blk = struct.unpack('>HH', pkt[:4])
                    self.assertEqual(op, 3)
                    seen_blocks.append(blk)
                    chunk = pkt[4:]
                    received.extend(chunk)
                    # Inject a duplicate ACK for block 1 to verify RFC 1123 handling.
                    if blk == 1:
                        cli.sendto(struct.pack('>HH', 4, blk), data_peer)
                    cli.sendto(struct.pack('>HH', 4, blk), data_peer)
                    if len(chunk) < 1468:
                        break
                self.assertEqual(seen_blocks, [1, 2, 3])
                self.assertEqual(bytes(received), payload)
            server.join(timeout=3.0)

    def test_fpga_ebbr_dts_includes_default_dw_wdt(self):
        with tempfile.TemporaryDirectory() as tmp:
            for name in ('raptor-ku15p-ebbr.dts', 'raptor-ku15p-ebbr-smp2.dts',
                         'raptor-ku5p-ebbr.dts'):
                dtb = Path(tmp) / (name + '.dtb')
                compile_dtb(DEFAULT_DTS.with_name(name), dtb)
                compat = subprocess.check_output(
                    ['fdtget', '-t', 's', dtb, '/soc/watchdog@1000a000', 'compatible'],
                    text=True,
                ).strip()
                irq = subprocess.check_output(
                    ['fdtget', '-t', 'u', dtb, '/soc/watchdog@1000a000', 'interrupts'],
                    text=True,
                ).strip()
                self.assertEqual(compat, 'snps,dw-wdt')
                self.assertEqual(irq, '8')


if __name__ == '__main__':
    unittest.main()
