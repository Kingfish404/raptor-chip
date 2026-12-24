"""Bootable initrd/SquashFS packaging, helper binaries, and bundle assembly."""
import ipaddress
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import zlib

from board_dtb import INITRD_ADDRESS, initrd_address

from .templates import (
    ALPINE_BOOT_ENV_INITD,
    FAST_APT_CONF,
    FAST_SSH_CONF,
    FAST_SSH_CONF_ALPINE,
    GAI_IPV4_CONF,
    PERF_SYSCTL_CONF,
    RAPTOR_APPS_PROFILE_SH,
    RAPTOR_BOOT_ENV_SERVICE,
    RAPTOR_BOOT_ENV_SH,
    RAPTOR_CONSOLE_SERVICE,
    RAPTOR_MINIMAL_KEYGEN_CONF,
    RAPTOR_MINIMAL_SSH_CONF,
    RAPTOR_MINIMAL_TARGET,
    RAPTOR_NO_SECCOMP_CONF,
    SWITCHROOT_INIT_C,
)

PHRAM_OFFSET = 0x200000


def is_openrc_rootfs(path):
    root = Path(path)
    return (
        (root / "sbin/openrc").is_file()
        and not (root / "usr/lib/systemd/systemd").is_file()
    )


def ramroot_fstab(server, host_export, *, openrc=False):
    import distro

    ip = str(ipaddress.IPv4Address(server))
    export = distro.validate_nfs_path(host_export)
    cache_opts = "vers=3,tcp,nocto,actimeo=3600,lookupcache=all,rsize=32768,wsize=32768"
    opts = (
        f"{cache_opts},noauto,nolock"
        if openrc
        else f"{cache_opts},_netdev,nofail,x-systemd.automount"
    )
    return (
        "# RAM-resident rootfs (loaded into DDR4); host NFS mounted only at /mnt/host.\n"
        "tmpfs /tmp tmpfs mode=1777,nosuid,nodev 0 0\n"
        f"{ip}:{export} /mnt/host nfs {opts} 0 0\n"
    )


def _build_c_helper(output_bin, src_rel, flags, cross="riscv64-linux-gnu-"):
    import distro

    cc = shutil.which(cross + "gcc") or shutil.which("riscv64-linux-gnu-gcc")
    src = distro.REPO / src_rel
    if cc is None or not src.is_file():
        return None
    output_bin.parent.mkdir(parents=True, exist_ok=True)
    distro.run([cc, *flags, str(src), "-o", str(output_bin)])
    output_bin.chmod(0o755)
    return output_bin


def build_smp_check(output_bin, cross="riscv64-linux-gnu-"):
    return _build_c_helper(
        output_bin,
        "linux/distro-boot/smp_check.c",
        ["-O2", "-static", "-pthread", "-march=rv64gc", "-mabi=lp64d"],
        cross=cross,
    )


def build_ramcache_daemon(output_bin, cross="riscv64-linux-gnu-"):
    return _build_c_helper(
        output_bin,
        "linux/distro-boot/raptor_ramcache.c",
        ["-O2", "-static", "-s", "-march=rv64gc", "-mabi=lp64d", "-Wall", "-Wextra", "-Werror"],
        cross=cross,
    )


def build_reset_reason_tool(output_bin, cross="riscv64-linux-gnu-"):
    return _build_c_helper(
        output_bin,
        "linux/distro-boot/raptor_reset_reason.c",
        ["-O2", "-static", "-s", "-march=rv64gc", "-mabi=lp64d", "-Wall", "-Wextra", "-Werror"],
        cross=cross,
    )


def _pack_cpio_gz(root_dir, out_path, gzip_flag, *, root_owner=False, error_msg):
    import distro

    find_proc = subprocess.Popen(
        ["find", ".", "-print0"], cwd=root_dir, stdout=subprocess.PIPE
    )
    cpio_cmd = ["cpio", "--null", "-o", "--format=newc", "--quiet"]
    if root_owner:
        cpio_cmd += ["-R", "0:0"]
    cpio_proc = subprocess.Popen(
        cpio_cmd, cwd=root_dir, stdin=find_proc.stdout, stdout=subprocess.PIPE
    )
    find_proc.stdout.close()
    with out_path.open("wb") as out_f:
        gzip_proc = subprocess.Popen(["gzip", gzip_flag], stdin=cpio_proc.stdout, stdout=out_f)
        cpio_proc.stdout.close()
        distro.require(
            gzip_proc.wait() == 0 and cpio_proc.wait() == 0 and find_proc.wait() == 0,
            error_msg,
        )


def build_ramroot(rootfs_dir, output_initrd, server, host_export, *, use_sudo=False):
    """Package a prepared Ubuntu/Debian/Alpine rootfs into a gzip-compressed cpio initrd.img.

    Leaves the source rootfs untouched; strips docs/manpages/package caches in a staging
    copy and installs /mnt/host NFS mount config in /etc/fstab so / runs purely in DDR4.
    """
    import distro

    src = Path(rootfs_dir).resolve()
    distro.require(distro.has_rootfs_marker(src), "prepare the rootfs first")
    openrc = distro.is_openrc_rootfs(src)
    fstab_text = distro.ramroot_fstab(server, host_export, openrc=openrc)
    sudo = ["sudo", "-n"] if (use_sudo and os.geteuid() != 0) else []
    with tempfile.TemporaryDirectory(prefix=".ramroot-stage-", dir=output_initrd.parent) as temp:
        stage = Path(temp) / "root"
        try:
            distro.run(sudo + ["cp", "-a", "--reflink=auto", str(src), str(stage)])
            if sudo:
                distro.run(sudo + ["chown", "-R", f"{os.getuid()}:{os.getgid()}", str(stage)])
                distro.run(["chmod", "-R", "u+rwX", str(stage)])
            prune_dirs = (
                "var/cache/apt/archives", "var/lib/apt/lists", "var/cache/apk",
                "usr/share/doc", "usr/share/man", "usr/share/info",
                "usr/share/locale", "usr/share/i18n",
                "usr/share/python-babel-localedata", "usr/share/vim",
                "usr/share/fwupd", "usr/share/perl",
                "usr/lib/snapd", "usr/lib/python3",
            )
            for prune in prune_dirs:
                target = stage / prune
                if target.is_dir():
                    shutil.rmtree(target)
                    target.mkdir(parents=True, exist_ok=True)
            for pydir in (stage / "usr/lib").glob("python3.*"):
                if pydir.is_dir():
                    shutil.rmtree(pydir)
            (stage / "mnt/host").mkdir(parents=True, exist_ok=True)
            (stage / "var/lib/man-db/auto-update").unlink(missing_ok=True)
            distro.overlay_file(stage, "etc/fstab", fstab_text)
            distro.overlay_file(stage, "usr/local/sbin/raptor-boot-env", RAPTOR_BOOT_ENV_SH, 0o755)
            distro.build_reset_reason_tool(stage / "usr/local/sbin/raptor-reset-reason")
            distro.overlay_file(stage, "etc/sysctl.d/90-raptor-perf.conf", PERF_SYSCTL_CONF)
            distro.overlay_file(stage, "etc/profile.d/raptor-apps.sh", RAPTOR_APPS_PROFILE_SH)
            distro.build_smp_check(stage / "usr/local/bin/raptor-smp-check")
            if openrc:
                distro.overlay_file(
                    stage, "etc/ssh/sshd_config.d/01-raptor-timeout.conf", FAST_SSH_CONF_ALPINE
                )
                distro.overlay_file(
                    stage, "etc/init.d/raptor-boot-env", ALPINE_BOOT_ENV_INITD, 0o755
                )
                distro.overlay_link(
                    stage, "etc/runlevels/boot/raptor-boot-env", "/etc/init.d/raptor-boot-env"
                )
            else:
                distro.overlay_file(stage, "etc/apt/apt.conf.d/95-raptor-fast.conf", FAST_APT_CONF)
                distro.overlay_file(
                    stage,
                    "etc/apt/apt.conf.d/99needrestart",
                    "// Disabled by the Raptor FPGA profile.\n",
                )
                gai_src = stage / "etc/gai.conf"
                gai_text = gai_src.read_text() if gai_src.is_file() else ""
                if GAI_IPV4_CONF.strip() not in gai_text:
                    gai_text = gai_text.rstrip("\n") + ("\n" if gai_text else "") + GAI_IPV4_CONF
                distro.overlay_file(stage, "etc/gai.conf", gai_text)
                distro.overlay_file(
                    stage, "etc/systemd/system/raptor-boot-env.service", RAPTOR_BOOT_ENV_SERVICE
                )
                distro.overlay_link(
                    stage,
                    "etc/systemd/system/sysinit.target.wants/raptor-boot-env.service",
                    "/etc/systemd/system/raptor-boot-env.service",
                )
            tmp_img = output_initrd.with_suffix(".img.tmp")
            _pack_cpio_gz(
                stage, tmp_img, "-1",
                root_owner=bool(sudo), error_msg="failed to build ramroot initrd.img",
            )
            tmp_img.replace(output_initrd)
        finally:
            if sudo and stage.exists():
                subprocess.run(sudo + ["rm", "-rf", str(stage)], check=False)
    return output_initrd


def build_switchroot_initramfs(output_cpio_gz, cross="riscv64-linux-gnu-"):
    """Build a minimal static /init cpio.gz that mounts phram SquashFS + OverlayFS."""
    import distro

    cc = shutil.which(cross + "gcc")
    distro.require(cc is not None, f"missing {cross}gcc needed for switch_root initramfs")
    with tempfile.TemporaryDirectory(prefix=".switchroot-", dir=output_cpio_gz.parent) as temp:
        tmp_dir = Path(temp)
        src_c = tmp_dir / "init.c"
        root_dir = tmp_dir / "root"
        root_dir.mkdir(parents=True, exist_ok=True)
        src_c.write_text(SWITCHROOT_INIT_C)
        init_bin = root_dir / "init"
        distro.run([
            cc, "-static", "-Os", "-s", "-Wall", "-Wextra", "-Werror",
            str(src_c), "-o", str(init_bin),
        ])
        init_bin.chmod(0o755)
        tmp_img = output_cpio_gz.with_suffix(".cpio.gz.tmp")
        _pack_cpio_gz(
            root_dir, tmp_img, "-9", error_msg="failed to build switch_root initramfs"
        )
        size = tmp_img.stat().st_size
        distro.require(0 < size < PHRAM_OFFSET, "switch_root initramfs exceeds PHRAM_OFFSET")
        tmp_img.replace(output_cpio_gz)
    return size


def build_squashfs(rootfs_dir, output_sqsh, server, host_export, *, use_sudo=False):
    """Package a full, unmodified Ubuntu/Debian/Alpine rootfs into an LZ4-HC SquashFS image."""
    import distro

    src = Path(rootfs_dir).resolve()
    distro.require(distro.has_rootfs_marker(src), "prepare the rootfs first")
    mksq = shutil.which("mksquashfs")
    distro.require(
        mksq is not None,
        "install squashfs-tools (mksquashfs) for --root-device squashfs",
    )
    openrc = distro.is_openrc_rootfs(src)
    fstab_text = distro.ramroot_fstab(server, host_export, openrc=openrc)
    with tempfile.TemporaryDirectory(prefix=".sqsh-stage-", dir=output_sqsh.parent) as temp:
        tmp_dir = Path(temp)
        boot_env_py = tmp_dir / "raptor-boot-env"
        reset_reason_bin = distro.build_reset_reason_tool(tmp_dir / "raptor-reset-reason")
        reset_reason_exclude = "usr/local/sbin/raptor-reset-reason\n" if reset_reason_bin else ""
        reset_reason_pseudo = (
            f"/usr/local/sbin/raptor-reset-reason f 755 0 0 cat {reset_reason_bin}\n"
        ) if reset_reason_bin else ""
        fstab_file = tmp_dir / "fstab"
        ssh_file = tmp_dir / "02-raptor-fast-ssh.conf"
        perf_sysctl = tmp_dir / "90-raptor-perf.conf"
        apps_profile = tmp_dir / "raptor-apps.sh"
        exclude_file = tmp_dir / "exclude.txt"
        pseudo_file = tmp_dir / "pseudo.txt"
        boot_env_py.write_text(RAPTOR_BOOT_ENV_SH)
        fstab_file.write_text(fstab_text)
        ssh_file.write_text(FAST_SSH_CONF_ALPINE if openrc else FAST_SSH_CONF)
        perf_sysctl.write_text(PERF_SYSCTL_CONF)
        apps_profile.write_text(RAPTOR_APPS_PROFILE_SH)
        if openrc:
            openrc_initd = tmp_dir / "raptor-boot-env.initd"
            openrc_initd.write_text(ALPINE_BOOT_ENV_INITD)
            smp_bin = distro.build_smp_check(tmp_dir / "raptor-smp-check")
            smp_exclude = "usr/local/bin/raptor-smp-check\n" if smp_bin else ""
            smp_pseudo = (
                "/usr/local/bin d 755 0 0\n"
                f"/usr/local/bin/raptor-smp-check f 755 0 0 cat {smp_bin}\n"
            ) if smp_bin else ""
            exclude_file.write_text(
                "etc/fstab\n"
                "etc/sysctl.d/90-raptor-perf.conf\n"
                "etc/profile.d/raptor-apps.sh\n"
                "etc/ssh/sshd_config.d/01-raptor-timeout.conf\n"
                "etc/ssh/sshd_config.d/02-raptor-fast-ssh.conf\n"
                "etc/init.d/raptor-boot-env\n"
                "etc/runlevels/boot/raptor-boot-env\n"
                "usr/local/sbin/raptor-boot-env\n" + reset_reason_exclude + smp_exclude
            )
            pseudo_file.write_text(
                "/etc/sysctl.d d 755 0 0\n"
                "/etc/profile.d d 755 0 0\n"
                "/etc/init.d d 755 0 0\n"
                "/etc/runlevels d 755 0 0\n"
                "/etc/runlevels/boot d 755 0 0\n"
                "/etc/ssh d 755 0 0\n"
                "/etc/ssh/sshd_config.d d 755 0 0\n"
                "/usr/local d 755 0 0\n"
                "/usr/local/sbin d 755 0 0\n" + smp_pseudo +
                f"/etc/init.d/raptor-boot-env f 755 0 0 cat {openrc_initd}\n"
                "/etc/runlevels/boot/raptor-boot-env s 777 0 0 /etc/init.d/raptor-boot-env\n"
                f"/usr/local/sbin/raptor-boot-env f 755 0 0 cat {boot_env_py}\n"
                + reset_reason_pseudo +
                f"/etc/fstab f 644 0 0 cat {fstab_file}\n"
                f"/etc/sysctl.d/90-raptor-perf.conf f 644 0 0 cat {perf_sysctl}\n"
                f"/etc/profile.d/raptor-apps.sh f 644 0 0 cat {apps_profile}\n"
                f"/etc/ssh/sshd_config.d/02-raptor-fast-ssh.conf f 644 0 0 cat {ssh_file}\n"
                "/mnt/host d 755 0 0\n"
            )
        else:
            target_file = tmp_dir / "raptor-minimal.target"
            console_file = tmp_dir / "raptor-console.service"
            boot_env_svc = tmp_dir / "raptor-boot-env.service"
            apt_file = tmp_dir / "95-raptor-fast.conf"
            needrestart_file = tmp_dir / "99needrestart"
            gai_file = tmp_dir / "gai.conf"
            ssh_dropin = tmp_dir / "02-raptor-fast-ssh-unit.conf"
            keygen_dropin = tmp_dir / "02-raptor-fast-keygen.conf"
            noseccomp_dropin = tmp_dir / "02-raptor-no-seccomp.conf"
            target_file.write_text(RAPTOR_MINIMAL_TARGET)
            console_file.write_text(RAPTOR_CONSOLE_SERVICE)
            boot_env_svc.write_text(RAPTOR_BOOT_ENV_SERVICE)
            apt_file.write_text(FAST_APT_CONF)
            needrestart_file.write_text("// Disabled by the Raptor FPGA profile.\n")
            gai_src = src / "etc/gai.conf"
            existing_gai = gai_src.read_text() if gai_src.is_file() else ""
            if GAI_IPV4_CONF.strip() not in existing_gai:
                sep = "\n" if existing_gai else ""
                existing_gai = existing_gai.rstrip("\n") + sep + GAI_IPV4_CONF
            gai_file.write_text(existing_gai)
            ssh_dropin.write_text(RAPTOR_MINIMAL_SSH_CONF)
            keygen_dropin.write_text(RAPTOR_MINIMAL_KEYGEN_CONF)
            noseccomp_dropin.write_text(RAPTOR_NO_SECCOMP_CONF)
            exclude_file.write_text(
                "etc/fstab\n"
                "etc/gai.conf\n"
                "etc/apt/apt.conf.d/95-raptor-fast.conf\n"
                "etc/apt/apt.conf.d/99needrestart\n"
                "etc/sysctl.d/90-raptor-perf.conf\n"
                "etc/profile.d/raptor-apps.sh\n"
                "etc/systemd/system/raptor-minimal.target\n"
                "etc/systemd/system/raptor-console.service\n"
                "etc/systemd/system/raptor-boot-env.service\n"
                "usr/local/sbin/raptor-boot-env\n" + reset_reason_exclude +
                "var/lib/man-db/auto-update\n"
            )
            pseudo_file.write_text(
                "/etc/apt d 755 0 0\n"
                "/etc/apt/apt.conf.d d 755 0 0\n"
                "/etc/sysctl.d d 755 0 0\n"
                "/etc/profile.d d 755 0 0\n"
                "/etc/systemd d 755 0 0\n"
                "/etc/systemd/system d 755 0 0\n"
                "/etc/systemd/system/sysinit.target.wants d 755 0 0\n"
                "/etc/systemd/system/ssh.service.d d 755 0 0\n"
                "/etc/systemd/system/sshd-keygen.service.d d 755 0 0\n"
                "/etc/systemd/system/systemd-journald.service.d d 755 0 0\n"
                "/etc/systemd/system/systemd-udevd.service.d d 755 0 0\n"
                "/etc/systemd/system/systemd-networkd.service.d d 755 0 0\n"
                "/usr/local d 755 0 0\n"
                "/usr/local/sbin d 755 0 0\n"
                f"/etc/systemd/system/raptor-minimal.target f 644 0 0 cat {target_file}\n"
                f"/etc/systemd/system/raptor-console.service f 644 0 0 cat {console_file}\n"
                f"/etc/systemd/system/raptor-boot-env.service f 644 0 0 cat {boot_env_svc}\n"
                "/etc/systemd/system/sysinit.target.wants/raptor-boot-env.service "
                "s 777 0 0 /etc/systemd/system/raptor-boot-env.service\n"
                f"/usr/local/sbin/raptor-boot-env f 755 0 0 cat {boot_env_py}\n"
                + reset_reason_pseudo +
                "/etc/systemd/system/ssh.service.d/02-raptor-fast.conf "
                f"f 644 0 0 cat {ssh_dropin}\n"
                "/etc/systemd/system/sshd-keygen.service.d/02-raptor-fast.conf "
                f"f 644 0 0 cat {keygen_dropin}\n"
                "/etc/systemd/system/systemd-journald.service.d/02-raptor-fast.conf "
                f"f 644 0 0 cat {noseccomp_dropin}\n"
                "/etc/systemd/system/systemd-udevd.service.d/02-raptor-fast.conf "
                f"f 644 0 0 cat {noseccomp_dropin}\n"
                "/etc/systemd/system/systemd-networkd.service.d/02-raptor-fast.conf "
                f"f 644 0 0 cat {noseccomp_dropin}\n"
                f"/etc/fstab f 644 0 0 cat {fstab_file}\n"
                f"/etc/gai.conf f 644 0 0 cat {gai_file}\n"
                f"/etc/apt/apt.conf.d/95-raptor-fast.conf f 644 0 0 cat {apt_file}\n"
                f"/etc/apt/apt.conf.d/99needrestart f 644 0 0 cat {needrestart_file}\n"
                f"/etc/sysctl.d/90-raptor-perf.conf f 644 0 0 cat {perf_sysctl}\n"
                f"/etc/profile.d/raptor-apps.sh f 644 0 0 cat {apps_profile}\n"
                f"/etc/ssh/sshd_config.d/02-raptor-fast-ssh.conf f 644 0 0 cat {ssh_file}\n"
                "/mnt/host d 755 0 0\n"
            )
        tmp_img = output_sqsh.with_suffix(".sqsh.tmp")
        if tmp_img.exists():
            tmp_img.unlink()
        prefix = ["sudo", "-n"] if (use_sudo and os.geteuid() != 0) else []
        distro.run(prefix + [
            mksq, str(src), str(tmp_img), "-comp", "lz4", "-Xhc",
            "-b", "131072", "-ef", str(exclude_file), "-pf", str(pseudo_file),
            "-noappend", "-quiet",
        ])
        tmp_img.replace(output_sqsh)
    return output_sqsh


def pack_combined_squashfs_initrd(initramfs_path, sqsh_path, output_img):
    """Combine initramfs.cpio.gz at offset 0 and SquashFS at PHRAM_OFFSET."""
    import distro

    initramfs_bytes = Path(initramfs_path).read_bytes()
    initramfs_size = len(initramfs_bytes)
    distro.require(0 < initramfs_size < PHRAM_OFFSET, "initramfs exceeds PHRAM_OFFSET")
    sqsh_size = Path(sqsh_path).stat().st_size
    distro.require(sqsh_size >= 4, "invalid SquashFS size")
    tmp_img = output_img.with_suffix(".img.tmp")
    with tmp_img.open("wb") as out_f, Path(sqsh_path).open("rb") as sqsh_f:
        out_f.write(initramfs_bytes)
        out_f.write(b"\x00" * (PHRAM_OFFSET - initramfs_size))
        shutil.copyfileobj(sqsh_f, out_f, length=1024 * 1024)
    tmp_img.replace(output_img)
    return initramfs_size, sqsh_size


def inspect_combined_squashfs_initrd(image_path):
    """Extract (initramfs_size, sqsh_size) from a combined initrd.img."""
    import distro

    total = Path(image_path).stat().st_size
    distro.require(
        total > PHRAM_OFFSET + 4,
        "combined squashfs initrd is smaller than PHRAM_OFFSET",
    )
    with Path(image_path).open("rb") as stream:
        head = stream.read(PHRAM_OFFSET)
        sqsh_magic = stream.read(4)
    distro.require(
        head[:2] == b"\x1f\x8b" and sqsh_magic == b"hsqs",
        "expected gzipped initramfs at 0 and SquashFS at PHRAM_OFFSET",
    )
    dec = zlib.decompressobj(16 + zlib.MAX_WBITS)
    dec.decompress(head)
    distro.require(dec.eof, "truncated gzipped initramfs header before PHRAM_OFFSET")
    initramfs_size = len(head) - len(dec.unused_data)
    return initramfs_size, total - PHRAM_OFFSET


def inject_phram_dtb(dtb_path, sqsh_size, phram_addr=INITRD_ADDRESS + PHRAM_OFFSET):
    """Add cached DT phram (MEMREMAP_WB) + reserved-memory nodes for SquashFS."""
    import distro

    # Add the region in place. Recompiling a decompiled DTS loses symbolic
    # phandle references and can duplicate the disk and warm reboot reservations.
    children = subprocess.check_output(["fdtget", "-l", dtb_path, "/"], text=True).split()
    if "reserved-memory" not in children:
        for prop in ("#address-cells", "#size-cells"):
            distro.run(["fdtput", "-p", "-t", "x", dtb_path, "/reserved-memory", prop, "2"])
        distro.run(["fdtput", dtb_path, "/reserved-memory", "ranges"])
    res_size = ((sqsh_size + 0x1000000 - 1) // 0x1000000) * 0x1000000
    addr = [f"{phram_addr >> 32:x}", f"{phram_addr & 0xffffffff:x}"]
    reserved = f"/reserved-memory/phram_rootfs@{phram_addr:x}"
    node = f"/phram@{phram_addr:x}"
    for path, size in ((reserved, res_size), (node, sqsh_size)):
        distro.run(["fdtput", "-p", "-t", "x", dtb_path, path, "reg", *addr,
                    f"{size >> 32:x}", f"{size & 0xffffffff:x}"])
    distro.run(["fdtput", "-t", "s", dtb_path, node, "compatible", "phram"])
    distro.run(["fdtput", "-t", "s", dtb_path, node, "label", "rootfs"])


def _stamp_initrd_dtb(dtb_path, start, size):
    import distro

    initrd_end = start + size
    distro.run([
        "fdtput", "-t", "x", dtb_path, "/chosen", "linux,initrd-start",
        f"{(start >> 32) & 0xffffffff:x}",
        f"{start & 0xffffffff:x}",
    ])
    distro.run([
        "fdtput", "-t", "x", dtb_path, "/chosen", "linux,initrd-end",
        f"{(initrd_end >> 32) & 0xffffffff:x}",
        f"{initrd_end & 0xffffffff:x}",
    ])


def bundle(args):
    import distro

    built = distro.kernel(args)
    board_dir, manifest = distro.board_directory(args)
    initrd_start = initrd_address(manifest["configuration"])
    output = args.output / "bundle"
    root_dev = getattr(args, "root_device", "nfs") or "nfs"
    with distro.locked(output):
        for name in ("Image", "fw_payload.bin", "kernel.config"):
            shutil.copyfile(built / name, output / name)
        dtb_src = "board.dtb" if (board_dir / "board.dtb").is_file() else "native.dtb"
        shutil.copyfile(board_dir / dtb_src, output / "ubuntu.dtb")
        bridge = bool(manifest["configuration"].get("qemu_bridge"))
        has_rqio_disk = bool(getattr(args, "blk1", None) or getattr(args, "cidata", None))
        rqio_active = bridge and (
            root_dev not in ("nfs", "ramroot", "squashfs") or has_rqio_disk
        )
        distro.prune_unused_io_dtb(output / "ubuntu.dtb", root_dev, rqio_active)
        distro.run([
            "fdtput", "-t", "s", output / "ubuntu.dtb", "/chosen", "bootargs",
            distro.bootargs(args),
        ])
        bundle_files = ["Image", "fw_payload.bin", "kernel.config", "ubuntu.dtb"]
        extra = {}
        if getattr(args, "blk1", None) or getattr(args, "cidata", None):
            # The image stays on the RQIO host. The DT describes only the slot.
            extra["rqio_blk1_args"] = (
                ["--cidata", str(args.cidata)] if args.cidata else ["--blk1", str(args.blk1)]
            )
        if root_dev == "squashfs":
            initrd_out = output / "initrd.img"
            if getattr(args, "initrd", None):
                src_img = Path(args.initrd).resolve()
                with src_img.open("rb") as stream:
                    magic = stream.read(4)
                if magic == b"hsqs":
                    with tempfile.TemporaryDirectory(prefix=".sqsh-wrap-", dir=output) as temp:
                        cpio_gz = Path(temp) / "initramfs.cpio.gz"
                        distro.build_switchroot_initramfs(cpio_gz, args.cross)
                        initramfs_size, sqsh_size = distro.pack_combined_squashfs_initrd(
                            cpio_gz, src_img, initrd_out
                        )
                else:
                    shutil.copyfile(src_img, initrd_out)
                    initramfs_size, sqsh_size = distro.inspect_combined_squashfs_initrd(initrd_out)
            else:
                host_export = getattr(args, "host_nfs", None) or args.rootfs
                with tempfile.TemporaryDirectory(prefix=".sqsh-build-", dir=output) as temp:
                    cpio_gz = Path(temp) / "initramfs.cpio.gz"
                    sqsh_img = Path(temp) / "ubuntu.sqsh"
                    distro.build_switchroot_initramfs(cpio_gz, args.cross)
                    distro.build_squashfs(
                        args.rootfs, sqsh_img, args.server, host_export, use_sudo=True
                    )
                    initramfs_size, sqsh_size = distro.pack_combined_squashfs_initrd(
                        cpio_gz, sqsh_img, initrd_out
                    )
            initrd_size = initrd_out.stat().st_size
            phram_addr = initrd_start + PHRAM_OFFSET
            distro.inject_phram_dtb(output / "ubuntu.dtb", sqsh_size, phram_addr)
            _stamp_initrd_dtb(output / "ubuntu.dtb", initrd_start, initramfs_size)
            distro.run([
                "fdtput", "-t", "s", output / "ubuntu.dtb", "/chosen", "bootargs",
                distro.bootargs(args),
            ])
            bundle_files.append("initrd.img")
            extra["initrd_address"] = hex(initrd_start)
            extra["initrd_size"] = initrd_size
            extra["phram_address"] = hex(phram_addr)
            extra["squashfs_size"] = sqsh_size
        elif root_dev == "ramroot" or getattr(args, "initrd", None):
            initrd_out = output / "initrd.img"
            if getattr(args, "initrd", None):
                shutil.copyfile(args.initrd, initrd_out)
            else:
                host_export = getattr(args, "host_nfs", None) or args.rootfs
                distro.build_ramroot(
                    args.rootfs, initrd_out, args.server, host_export, use_sudo=True
                )
            initrd_size = initrd_out.stat().st_size
            _stamp_initrd_dtb(output / "ubuntu.dtb", initrd_start, initrd_size)
            bundle_files.append("initrd.img")
            extra["initrd_address"] = hex(initrd_start)
            extra["initrd_size"] = initrd_size
        distro_name = getattr(args, "distro", "ubuntu") or "ubuntu"
        distro.save(output / "manifest.json", {
            "schema": "raptor-ubuntu-bundle-v1",
            "distro": distro_name,
            "kernel": distro.verify(built),
            "board_manifest": str(board_dir / "manifest.json"),
            "board_identity": manifest["sha256"],
            "board_configuration": manifest["configuration"],
            "rootfs": str(args.rootfs),
            "board": distro.BOARD.name,
            "network": distro.network_profile(manifest["configuration"]),
            "rootfs_source": distro.SOURCES[distro_name],
            "bootargs": distro.bootargs(args),
            "board_validated": False,
            "payload_address": "0x80000000",
            "dtb_address": "0x8fff0000",
            **extra,
            "files": {name: distro.sha(output / name) for name in bundle_files},
        })
    print("UBUNTU_BUNDLE=" + str(output), flush=True)
    return output
