"""Stage U-Boot scripts and PXE menus and serve a read-only TFTP root."""
import json
from pathlib import Path
import shutil
import socket
import struct
import time
import zlib

if __package__:
    from .ebbr_firmware import compile_dtb
    from .ebbr_image import sha256_file
else:
    from ebbr_firmware import compile_dtb
    from ebbr_image import sha256_file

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
