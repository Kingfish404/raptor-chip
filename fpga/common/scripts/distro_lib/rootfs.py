"""Rootfs extraction, safe overlay primitives, and distro service customization."""
import hashlib
import inspect
import ipaddress
import json
import os
from pathlib import Path
import re
import sys
import tarfile
import tempfile

from .templates import (
    ALPINE_BOOT_ENV_INITD,
    ALPINE_RAMCACHE_INITD,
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
    RAPTOR_RAMCACHE_SERVICE,
)


def overlay_file(tree, name, content, mode=0o644):
    import distro

    path = tree / name
    distro.require(
        not Path(name).is_absolute() and ".." not in Path(name).parts,
        "invalid overlay path",
    )
    # Resolve each parent before creating anything through it. Cloud images
    # can contain absolute symlinks; never follow those into the host filesystem.
    current = tree
    for part in Path(name).parts[:-1]:
        current /= part
        distro.require(
            current.resolve().is_relative_to(tree.resolve()),
            "overlay escapes rootfs: " + name,
        )
        current.mkdir(exist_ok=True)
    if path.is_symlink():
        path.unlink()
    path.write_text(content)
    path.chmod(mode)


def overlay_link(tree, name, target):
    import distro

    distro.overlay_file(tree, name, "")
    path = tree / name
    path.unlink()
    path.symlink_to(target)


def board_services(tree):
    import distro

    # Even PAM/module loading can exceed login's default 60s on this core.
    login = tree / "etc/login.defs"
    settings, count = re.subn(
        r"(?m)^LOGIN_TIMEOUT[ \t]+[^\n]+$", "LOGIN_TIMEOUT 600", login.read_text()
    )
    distro.require(count == 1, "expected one LOGIN_TIMEOUT setting in Ubuntu login.defs")
    distro.overlay_file(tree, "etc/login.defs", settings)
    # Preserve the basic banner and reboot notices without running Python,
    # firmware/cloud status probes or news downloads on every serial/SSH login.
    motd_scripts = (
        "50-landscape-sysinfo", "50-motd-news", "85-fwupd",
        "90-updates-available", "91-contract-ua-esm-status", "91-release-upgrade",
        "92-unattended-upgrades", "95-hwe-eol",
    )
    for script in motd_scripts:
        distro.overlay_file(
            tree,
            "etc/update-motd.d/" + script,
            "# Disabled by the Raptor serial/NFS profile.\n",
            0o644,
        )
    # raptor-boot-env pre-renders /run/motd.dynamic at boot so PAM displays the
    # native Ubuntu MOTD banner without spawning run-parts on every SSH login.
    for pam_name in ("etc/pam.d/sshd", "etc/pam.d/login"):
        pam_file = tree / pam_name
        if pam_file.is_file():
            pam_txt = re.sub(
                r"(?m)^(\s*session\s+optional\s+pam_motd\.so\s+motd=/run/motd\.dynamic)\s*$",
                r"\1 noupdate",
                pam_file.read_text(),
            )
            distro.overlay_file(tree, pam_name, pam_txt)
    # Explicit apt operations need package indexes and verification, but not
    # desktop catalogs, command suggestions, Pro news/caches or MOTD refreshes.
    # Keep debconf, needrestart and package-maintainer hooks intact.
    apt_disabled = (
        "20apt-esm-hook.conf", "20packagekit", "50appstream",
        "50command-not-found", "99needrestart", "99update-notifier",
    )
    for config in apt_disabled:
        distro.overlay_file(
            tree,
            "etc/apt/apt.conf.d/" + config,
            "// Disabled by the Raptor serial/NFS profile.\n",
        )
    distro.overlay_file(tree, "etc/apt/apt.conf.d/95-raptor-fast.conf", FAST_APT_CONF)
    (tree / "var/lib/man-db/auto-update").unlink(missing_ok=True)
    gai_path = tree / "etc/gai.conf"
    gai_text = gai_path.read_text() if gai_path.is_file() else ""
    if GAI_IPV4_CONF.strip() not in gai_text:
        gai_text = gai_text.rstrip("\n") + ("\n" if gai_text else "") + GAI_IPV4_CONF
    distro.overlay_file(tree, "etc/gai.conf", gai_text)
    # This fixed NFS board needs fstab and serial-console discovery. Starting
    # every cloud-image generator together exceeds systemd's fixed 90s batch
    # deadline on the 50 MHz core. Keep distro binaries intact and use masks.
    for generator in (tree / "usr/lib/systemd/system-generators").iterdir():
        if generator.name not in ("systemd-fstab-generator", "systemd-getty-generator"):
            distro.overlay_link(
                tree, "etc/systemd/system-generators/" + generator.name, "/dev/null"
            )
    distro.overlay_link(
        tree, "etc/systemd/system-environment-generators/snapd-env-generator", "/dev/null"
    )
    # Use the normal SSH daemon without the socket-address generator.
    # The cloud image enables the socket with both WantedBy and RequiredBy;
    # leaving the latter link makes ssh.service depend on the masked socket.
    for link in ("sockets.target.wants/ssh.socket", "ssh.service.requires/ssh.socket"):
        name = "etc/systemd/system/" + link
        distro.overlay_file(tree, name, "")
        (tree / name).unlink()
    distro.overlay_link(tree, "etc/systemd/system/ssh.socket", "/dev/null")
    distro.overlay_link(
        tree,
        "etc/systemd/system/multi-user.target.wants/ssh.service",
        "/usr/lib/systemd/system/ssh.service",
    )
    distro.overlay_file(tree, "etc/systemd/system/raptor-minimal.target", RAPTOR_MINIMAL_TARGET)
    distro.overlay_file(tree, "etc/systemd/system/raptor-console.service", RAPTOR_CONSOLE_SERVICE)
    distro.overlay_file(tree, "etc/systemd/system/raptor-boot-env.service", RAPTOR_BOOT_ENV_SERVICE)
    distro.overlay_file(tree, "etc/systemd/system/raptor-ramcache.service", RAPTOR_RAMCACHE_SERVICE)
    distro.overlay_link(
        tree,
        "etc/systemd/system/sysinit.target.wants/raptor-boot-env.service",
        "/etc/systemd/system/raptor-boot-env.service",
    )
    distro.overlay_link(
        tree,
        "etc/systemd/system/multi-user.target.wants/raptor-ramcache.service",
        "/etc/systemd/system/raptor-ramcache.service",
    )
    distro.overlay_file(tree, "usr/local/sbin/raptor-boot-env", RAPTOR_BOOT_ENV_SH, 0o755)
    distro.build_reset_reason_tool(tree / "usr/local/sbin/raptor-reset-reason")
    distro.build_ramcache_daemon(tree / "usr/local/sbin/raptor-ramcache")
    distro.overlay_file(tree, "etc/sysctl.d/90-raptor-perf.conf", PERF_SYSCTL_CONF)
    distro.overlay_file(tree, "etc/profile.d/raptor-apps.sh", RAPTOR_APPS_PROFILE_SH)
    distro.overlay_file(
        tree, "etc/systemd/system/ssh.service.d/02-raptor-fast.conf", RAPTOR_MINIMAL_SSH_CONF
    )
    distro.overlay_file(
        tree,
        "etc/systemd/system/sshd-keygen.service.d/02-raptor-fast.conf",
        RAPTOR_MINIMAL_KEYGEN_CONF,
    )
    # Keep SSH handshakes fast on 50-100 MHz FPGA cores: avoid post-quantum KEX,
    # reverse DNS lookups, and GSSAPI while preserving PAM / Ubuntu MOTD.
    distro.overlay_file(tree, "etc/ssh/sshd_config.d/01-raptor-timeout.conf", FAST_SSH_CONF)
    distro.overlay_file(
        tree,
        "etc/systemd/system.conf.d/50-raptor.conf",
        "[Manager]\nDefaultTimeoutStartSec=10min\nDefaultDeviceTimeoutSec=30min\n"
        "DefaultEnvironment=SYSTEMD_BUS_TIMEOUT=600\n",
    )
    # The user manager has independent defaults. Its D-Bus socket runs a
    # systemctl helper; the 90s default expired during a normal serial login.
    distro.overlay_file(
        tree,
        "etc/systemd/user.conf.d/50-raptor.conf",
        "[Manager]\nDefaultTimeoutStartSec=10min\n"
        "DefaultEnvironment=SYSTEMD_BUS_TIMEOUT=600\n",
    )
    environment = tree / "etc/environment"
    lines = environment.read_text().splitlines() if environment.is_file() else []
    values = [line for line in lines if not line.startswith("SYSTEMD_BUS_TIMEOUT=")]
    distro.overlay_file(
        tree, "etc/environment", "\n".join(values + ["SYSTEMD_BUS_TIMEOUT=600"]) + "\n"
    )
    # This profile uses OpenSSH directly and has no desktop or snap session.
    for unit in ("gpg-agent-ssh.socket", "snapd.session-agent.socket",
                 "launchpadlib-cache-clean.timer"):
        distro.overlay_link(tree, "etc/systemd/user/" + unit, "/dev/null")
    # The distro prioritizes module/block coldplug before the console. This
    # fixed NFS board needs tty/net first; still trigger every other device.
    distro.overlay_file(
        tree,
        "etc/systemd/system/systemd-udev-trigger.service.d/raptor.conf",
        "[Service]\nExecStart=\nExecStart=-/usr/bin/udevadm trigger --type=all "
        "--action=add --prioritized-subsystem=tty,net\n",
    )
    # Concurrent coldplug helpers exceeded the default 180s event deadline on
    # the single 50 MHz core, including eth0's per-interface sysctl helper.
    distro.overlay_file(
        tree,
        "etc/udev/udev.conf",
        "# Raptor single-core serial/NFS profile.\nchildren_max=2\nevent_timeout=600\n",
    )
    # These boot units set shorter limits instead of inheriting the default.
    timeout_units = (
        "systemd-sysctl", "systemd-sysusers", "systemd-journal-flush",
        "systemd-journal-catalog-update", "systemd-hwdb-update",
        "systemd-machine-id-commit", "systemd-binfmt", "systemd-udev-settle",
    )
    for unit in timeout_units:
        distro.overlay_file(
            tree,
            "etc/systemd/system/" + unit + ".service.d/raptor.conf",
            "[Service]\nTimeoutStartSec=10min\n",
        )
    for unit in ("systemd-journald", "systemd-udevd", "systemd-networkd"):
        distro.overlay_file(
            tree,
            "etc/systemd/system/" + unit + ".service.d/raptor.conf",
            RAPTOR_NO_SECCOMP_CONF,
        )
    # The cloud tarball already contains a cache newer than /usr, but lacks
    # /etc/.updated. Avoid an unnecessary scan of every library over NFS on
    # first boot. A missing cache or newer /usr still runs the vendor command;
    # package-maintainer ldconfig invocations are unaffected.
    distro.overlay_file(
        tree,
        "etc/systemd/system/ldconfig.service.d/raptor.conf",
        "[Service]\nExecCondition=/bin/sh -c 'test ! -s /etc/ld.so.cache || "
        "test /usr -nt /etc/ld.so.cache'\n",
    )
    # All board drivers are built in. Avoid launching modprobe processes when
    # the kernel has no module support; this also works with a modular kernel.
    for unit in ("modprobe@.service", "systemd-modules-load.service"):
        distro.overlay_file(
            tree,
            "etc/systemd/system/" + unit + ".d/raptor.conf",
            "[Unit]\nConditionPathExists=/proc/modules\n",
        )
    # No splash daemon is started by this serial-console boot. The vendor quit
    # command has a 20s deadline, shorter than a cold executable load here.
    for unit in ("plymouth-read-write", "plymouth-quit", "plymouth-quit-wait"):
        distro.overlay_file(
            tree,
            "etc/systemd/system/" + unit + ".service.d/raptor.conf",
            "[Unit]\nConditionPathExists=/run/plymouth/pid\n",
        )
    # Cloud provisioning, snaps, disk management and local display services do
    # not participate in this serial-console/NFS profile. Background apt timers
    # stay disabled; explicit apt commands remain available.
    unused = {
        "ModemManager.service", "apport.service", "apport-forward.socket",
        "keyboard-setup.service", "console-setup.service", "getty@tty1.service",
        "lvm2-monitor.service", "dm-event.service", "dm-event.socket",
        "lvm2-lvmpolld.service", "lvm2-lvmpolld.socket", "multipathd.service",
        "multipathd.socket", "iscsid.service", "iscsid.socket", "open-iscsi.service",
        "iscsiuio.service", "iscsiuio.socket", "pollinate.service",
        "networkd-dispatcher.service", "unattended-upgrades.service",
        "apt-daily.service", "apt-daily.timer", "apt-daily-upgrade.service",
        "apt-daily-upgrade.timer", "rsyslog.service",
        "apt-news.service", "esm-cache.service", "packagekit.service",
        "e2scrub_all.service", "e2scrub_all.timer", "e2scrub_reap.service",
        "motd-news.service", "motd-news.timer",
        "update-notifier-download.service", "update-notifier-download.timer",
        "update-notifier-motd.service", "update-notifier-motd.timer",
        # FPGA bitstreams are loaded through JTAG, not fwupd devices.
        "fwupd.service", "fwupd-refresh.service", "fwupd-refresh.timer",
        # resolv.conf points directly to the configured server; NSS uses dns.
        "systemd-resolved.service", "grub-common.service", "networking.service",
    }
    prefixes = ("cloud-", "snapd", "lxd-", "ua-", "ubuntu-advantage", "sysstat")
    for unit in (tree / "usr/lib/systemd/system").iterdir():
        if unit.suffix in (".service", ".socket", ".timer") and unit.name.startswith(prefixes):
            unused.add(unit.name)
    for unit in sorted(unused):
        distro.overlay_link(tree, "etc/systemd/system/" + unit, "/dev/null")


def extract_debian_rootfs(archive, stage):
    """Extract official Debian GPT raw-disk tar.xz into stage directory."""
    import distro

    with tempfile.TemporaryDirectory(prefix=".debian-disk-", dir=stage.parent) as temp:
        tmp_dir = Path(temp)
        fmt = distro.SOURCES["debian"]["format"]
        if fmt == "qcow2":
            raw = tmp_dir / "disk.raw"
            distro.run(["qemu-img", "convert", "-O", "raw", archive, raw])
        else:
            distro.run([
                "tar", "--sparse", "--extract", "--file", archive,
                "--directory", tmp_dir, "disk.raw",
            ])
            raw = tmp_dir / "disk.raw"
        ext4 = tmp_dir / "rootfs.ext4"
        distro.extract_partition(raw, ext4)
        raw.unlink()
        mnt = tmp_dir / "mnt"
        mnt.mkdir()
        distro.run(["mount", "-o", "loop,ro", str(ext4), str(mnt)])
        try:
            distro.run(["cp", "-a", str(mnt) + "/.", str(stage) + "/"])
        finally:
            distro.run(["umount", str(mnt)])


def alpine_board_services(stage, args):
    import distro

    hostname = distro.PROFILE["ubuntu"]["hostname"]
    distro.overlay_file(
        stage,
        "etc/fstab",
        "# The kernel mounts the rootfs.\n"
        "tmpfs /tmp tmpfs mode=1777,nosuid,nodev 0 0\n",
    )
    distro.overlay_file(stage, "etc/hostname", hostname + "\n")
    distro.overlay_file(
        stage, "etc/hosts", f"127.0.0.1 localhost\n127.0.1.1 {hostname}\n::1 localhost\n"
    )
    distro.overlay_file(stage, "etc/resolv.conf", "nameserver " + args.server + "\n")
    distro.overlay_file(stage, "etc/apk/repositories", distro.ALPINE_REPOSITORIES)
    distro.overlay_file(
        stage, "usr/local/sbin/raptor-autologin", "#!/bin/sh\nexec /bin/login -f root\n", 0o755
    )
    distro.overlay_file(
        stage,
        "etc/inittab",
        "::sysinit:/sbin/openrc sysinit\n"
        "::sysinit:/sbin/openrc boot\n"
        "::wait:/sbin/openrc default\n"
        "ttyS0::respawn:/sbin/getty -n -l /usr/local/sbin/raptor-autologin "
        "115200 ttyS0 vt100\n"
        "::ctrlaltdel:/sbin/reboot\n"
        "::shutdown:/sbin/openrc shutdown\n",
    )
    distro.overlay_file(stage, "usr/local/sbin/raptor-boot-env", RAPTOR_BOOT_ENV_SH, 0o755)
    distro.build_reset_reason_tool(stage / "usr/local/sbin/raptor-reset-reason", args.cross)
    distro.overlay_file(stage, "etc/init.d/raptor-boot-env", ALPINE_BOOT_ENV_INITD, 0o755)
    distro.overlay_file(stage, "etc/init.d/raptor-ramcache", ALPINE_RAMCACHE_INITD, 0o755)
    distro.overlay_file(stage, "etc/sysctl.d/90-raptor-perf.conf", PERF_SYSCTL_CONF)
    distro.overlay_file(stage, "etc/profile.d/raptor-apps.sh", RAPTOR_APPS_PROFILE_SH)
    distro.overlay_file(
        stage, "etc/ssh/sshd_config.d/01-raptor-timeout.conf", FAST_SSH_CONF_ALPINE
    )
    distro.build_smp_check(stage / "usr/local/bin/raptor-smp-check", args.cross)
    ramcache_bin = distro.build_ramcache_daemon(
        stage / "usr/local/sbin/raptor-ramcache", args.cross
    )
    default_svcs = ("sshd", "raptor-ramcache", "local") if ramcache_bin else ("sshd", "local")
    runlevels = {
        "sysinit": ("devfs", "dmesg", "mdev"),
        "boot": ("bootmisc", "hostname", "sysctl", "urandom", "raptor-boot-env"),
        "default": default_svcs,
        "shutdown": ("killprocs", "mount-ro", "savecache"),
    }
    for lvl, svcs in runlevels.items():
        for svc in svcs:
            distro.overlay_link(stage, f"etc/runlevels/{lvl}/{svc}", f"/etc/init.d/{svc}")


def rootfs(args):
    import distro

    distro_name = getattr(args, "distro", "ubuntu") or "ubuntu"
    distro.require(
        os.geteuid() == 0,
        f"rootfs extraction requires sudo to preserve {distro_name} ownership and modes",
    )
    distro.require(not args.rootfs.is_symlink(), "rootfs destination cannot be a symlink")
    root = args.rootfs.resolve()
    key = args.ssh_key.read_text().strip() if args.ssh_key else ""
    if key:
        distro.require(
            "\n" not in key
            and len(key.split()) >= 2
            and key.split()[0] in ("ssh-ed25519", "ssh-rsa", "ecdsa-sha2-nistp256"),
            "expected one SSH public key",
        )
    core_inputs = {
        "source": distro.SOURCES[distro_name],
        "server": str(ipaddress.IPv4Address(args.server)),
        "board": distro.BOARD.name,
        "hostname": distro.PROFILE["ubuntu"]["hostname"],
        "ssh_public_key_sha256": hashlib.sha256(key.encode()).hexdigest() if key else None,
    }
    overlay_fns = (rootfs, overlay_file, overlay_link, board_services, alpine_board_services)
    inputs = {
        **core_inputs,
        "overlay": distro.digest([inspect.getsource(f) for f in overlay_fns]),
    }
    marker = root / ".raptor-rootfs.json"
    legacy_marker = root / ".raptor-native-rootfs.json"
    if root.exists():
        active_marker = marker if marker.is_file() else legacy_marker
        distro.require(
            active_marker.is_file(),
            "existing directory is not a Raptor rootfs; select a new --rootfs directory",
        )
        saved_inputs = json.loads(active_marker.read_text()).get("inputs", {})
        distro.require(
            all(saved_inputs.get(k) == v for k, v in core_inputs.items()),
            "existing rootfs has different inputs; select a new --rootfs directory",
        )
        print(f"{distro_name.upper().replace('-', '_')}_ROOTFS=" + str(root), flush=True)
        return root
    archive = distro.download(distro_name, args.downloads)
    parent_existed = root.parent.exists()
    root.parent.mkdir(parents=True, exist_ok=True)
    if not parent_existed and "SUDO_UID" in os.environ and "SUDO_GID" in os.environ:
        os.chown(root.parent, int(os.environ["SUDO_UID"]), int(os.environ["SUDO_GID"]))
    fmt = distro.SOURCES[distro_name]["format"]
    if fmt == "tar":
        with tarfile.open(archive) as content:
            for member in content:
                distro.require(
                    not Path(member.name).is_absolute() and ".." not in Path(member.name).parts,
                    "unsafe archive member: " + member.name,
                )
    stage = Path(tempfile.mkdtemp(prefix=f".{distro_name}-rootfs-", dir=root.parent))
    try:
        os_id = distro.SOURCES[distro_name].get("os_id", distro_name)
        expected_ver = distro.SOURCES[distro_name]["release"]
        if distro_name == "alpine":
            packages = distro.download_packages(distro_name, args.downloads)
            distro.populate_alpine_tree(archive, packages, stage, preserve_owner=True)
            release = (stage / "etc/os-release").read_text()
            distro.require(
                f"ID={os_id}\n" in release and f"VERSION_ID={expected_ver}\n" in release,
                "unexpected Alpine root filesystem release",
            )
            distro.require(
                (stage / "sbin/openrc").is_file() and (stage / "usr/sbin/sshd").is_file(),
                "Alpine OpenRC or sshd is missing",
            )
            distro.alpine_board_services(stage, args)
            distro.run(["ssh-keygen", "-q", "-A", "-f", stage])
        else:
            if fmt in ("raw-tar", "qcow2"):
                distro.extract_debian_rootfs(archive, stage)
            else:
                distro.run([
                    "tar", "--extract", "--file", archive, "--directory", stage,
                    "--numeric-owner", "--same-owner", "--xattrs", "--xattrs-include=*",
                    "--acls", "--delay-directory-restore",
                ])
            release = (stage / "usr/lib/os-release").read_text()
            expected = f'VERSION_ID="{expected_ver}"\n'
            distro.require(
                f"ID={os_id}\n" in release and expected in release,
                f"unexpected {distro_name} root filesystem release",
            )
            distro.require(
                (stage / "usr/lib/systemd/systemd").is_file(),
                f"{distro_name} systemd is missing",
            )
            distro.require(
                (stage / "usr/sbin/sshd").is_file(),
                f"{distro_name} openssh-server is missing",
            )
            hostname = distro.PROFILE["ubuntu"]["hostname"]
            distro.overlay_file(
                stage,
                "etc/fstab",
                "# The kernel mounts the NFS root.\n"
                "tmpfs /tmp tmpfs mode=1777,nosuid,nodev 0 0\n",
            )
            distro.overlay_file(stage, "etc/hostname", hostname + "\n")
            distro.overlay_file(
                stage, "etc/hosts", f"127.0.0.1 localhost\n127.0.1.1 {hostname}\n::1 localhost\n"
            )
            distro.overlay_file(stage, "etc/resolv.conf", "nameserver " + args.server + "\n")
            distro.overlay_file(
                stage, "etc/cloud/cloud-init.disabled", "NFS root provisioned by distro.py\n"
            )
            distro.overlay_file(stage, "etc/machine-id", "")
            distro.overlay_file(
                stage,
                "etc/systemd/network/10-raptor.network",
                "[Match]\nName=eth0\n\n[Network]\nDHCP=ipv4\nKeepConfiguration=yes\n"
                "LinkLocalAddressing=no\nIPv6AcceptRA=no\n\n[DHCPv4]\nUseMTU=no\n",
            )
            distro.overlay_link(
                stage,
                "etc/systemd/system/multi-user.target.wants/systemd-networkd.service",
                "/usr/lib/systemd/system/systemd-networkd.service",
            )
            distro.overlay_link(
                stage,
                "etc/systemd/system/default.target",
                "/usr/lib/systemd/system/multi-user.target",
            )
            distro.overlay_file(
                stage,
                "etc/systemd/system/serial-getty@ttyS0.service.d/raptor.conf",
                "[Service]\nExecStart=\nExecStart=-/usr/sbin/agetty --autologin root "
                "--noclear --keep-baud 115200,38400,9600 - $TERM\n",
            )
            distro.overlay_file(
                stage,
                "etc/systemd/journald.conf.d/raptor.conf",
                "[Journal]\nStorage=volatile\nRuntimeMaxUse=16M\n",
            )
            distro.board_services(stage)
            distro.run(["ssh-keygen", "-q", "-A", "-f", stage])
            distro.overlay_file(
                stage,
                "etc/systemd/system/ssh.service.d/raptor.conf",
                "[Service]\nExecStartPre=\n"
                "ExecStartPre=/bin/sh -c 'test -s /etc/ssh/ssh_host_ed25519_key || "
                "/usr/bin/ssh-keygen -A'\n",
            )
        if key:
            distro.overlay_file(stage, "root/.ssh/authorized_keys", key + "\n", 0o600)
            (stage / "root/.ssh").chmod(0o700)
            distro.overlay_file(
                stage,
                "etc/ssh/sshd_config.d/00-raptor.conf",
                "PermitRootLogin prohibit-password\nPasswordAuthentication no\n",
            )
        distro.save(stage / marker.name, {
            "schema": "raptor-ubuntu-rootfs-v1",
            "distro": distro_name,
            "inputs": inputs,
            "persistent": True,
            "serial_root_autologin": True,
        })
        stage.chmod(0o755)
        stage.rename(root)
    except BaseException:
        print("Incomplete rootfs retained at " + str(stage), file=sys.stderr)
        raise
    print(f"{distro_name.upper().replace('-', '_')}_ROOTFS=" + str(root), flush=True)
    return root


def apps(args):
    import distro

    root = args.rootfs.resolve()
    distro.require(distro.has_rootfs_marker(root), "prepare the rootfs first")
    distro.run(["make", "-C", distro.REPO / "app", "fpga-ubuntu-install", f"UBUNTU_ROOTFS={root}"])
