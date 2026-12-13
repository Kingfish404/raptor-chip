"""Embedded initramfs, systemd, OpenRC, and runtime configuration templates."""

SWITCHROOT_INIT_C = """\
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/mount.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

static void sync_dt_epoch(void)
{
    if (mount("proc", "/proc", "proc", 0, NULL) < 0 && errno != EBUSY)
        return;
    if (mount("sysfs", "/sys", "sysfs", 0, NULL) < 0 && errno != EBUSY) {
        umount("/proc");
        return;
    }
    int fd = open("/proc/device-tree/chosen/raptor,host-epoch", O_RDONLY);
    if (fd >= 0) {
        uint8_t buf[8];
        if (read(fd, buf, 8) == 8) {
            uint64_t sec = 0;
            for (int i = 0; i < 8; i++)
                sec = (sec << 8) | buf[i];
            if (sec > 1700000000ULL) {
                struct timespec ts = { .tv_sec = (time_t)sec, .tv_nsec = 0 };
                clock_settime(CLOCK_REALTIME, &ts);
            }
        }
        close(fd);
    }
    umount("/sys");
    umount("/proc");
}

static void die(const char *msg)
{
    perror(msg);
    for (;;) sleep(60);
}

int main(int argc, char **argv)
{
    (void)argc;
    mkdir("/dev", 0755);
    mkdir("/proc", 0755);
    mkdir("/sys", 0755);
    mkdir("/lower", 0755);
    mkdir("/rw", 0755);
    mkdir("/merged", 0755);
    if (mount("devtmpfs", "/dev", "devtmpfs", 0, NULL) < 0 && errno != EBUSY)
        die("mount devtmpfs");
    for (int i = 0; i < 50; i++) {
        if (access("/dev/mtdblock0", F_OK) == 0)
            break;
        usleep(100000);
    }
    if (mount("/dev/mtdblock0", "/lower", "squashfs", MS_RDONLY, NULL) < 0)
        die("mount squashfs /dev/mtdblock0");
    if (mount("tmpfs", "/rw", "tmpfs", 0, "mode=0755") < 0)
        die("mount tmpfs /rw");
    mkdir("/rw/upper", 0755);
    mkdir("/rw/work", 0755);
    if (mount("overlay", "/merged", "overlay", 0,
              "lowerdir=/lower,upperdir=/rw/upper,workdir=/rw/work") < 0)
        die("mount overlay /merged");
    mkdir("/merged/dev", 0755);
    mount("/dev", "/merged/dev", NULL, MS_MOVE, NULL);
    if (chdir("/merged") < 0)
        die("chdir /merged");
    if (mount(".", "/", NULL, MS_MOVE, NULL) < 0)
        die("mount MS_MOVE /");
    if (chroot(".") < 0)
        die("chroot");
    if (chdir("/") < 0)
        die("chdir /");
    sync_dt_epoch();
    int fd = open("/dev/console", O_RDWR);
    if (fd >= 0) {
        dup2(fd, 0);
        dup2(fd, 1);
        dup2(fd, 2);
        if (fd > 2) close(fd);
    }
    argv[0] = "/sbin/init";
    execv("/sbin/init", argv);
    die("execv /sbin/init");
    return 1;
}
"""

RAPTOR_MINIMAL_TARGET = (
    "[Unit]\n"
    "Description=Raptor Minimal Fast-Boot Target (SSH + Serial + Network + APT)\n"
    "DefaultDependencies=no\n"
    "Requires=local-fs.target systemd-tmpfiles-setup.service raptor-boot-env.service\n"
    "Wants=systemd-journald.service ssh.service raptor-console.service "
    "raptor-ramcache.service remote-fs.target\n"
    "After=local-fs.target systemd-tmpfiles-setup.service raptor-boot-env.service "
    "ssh.service raptor-console.service\n"
    "AllowIsolate=yes\n"
)

RAPTOR_RAMCACHE_SERVICE = (
    "[Unit]\n"
    "Description=Raptor 512 MiB DDR4 Hot Working-Set Cache and Pin Daemon\n"
    "DefaultDependencies=no\n"
    "After=local-fs.target raptor-boot-env.service ssh.service\n"
    "Conflicts=shutdown.target\n"
    "Before=shutdown.target\n"
    "ConditionPathExists=/usr/local/sbin/raptor-ramcache\n\n"
    "[Service]\n"
    "Type=simple\n"
    "LimitMEMLOCK=infinity\n"
    "OOMScoreAdjust=-500\n"
    "ExecStart=/usr/local/sbin/raptor-ramcache\n"
    "Restart=on-failure\n"
    "RestartSec=5\n"
)

RAPTOR_CONSOLE_SERVICE = (
    "[Unit]\n"
    "Description=Raptor Fast Serial Root Console on ttyS0\n"
    "DefaultDependencies=no\n"
    "After=local-fs.target systemd-tmpfiles-setup.service raptor-boot-env.service\n"
    "Conflicts=shutdown.target\n"
    "Before=shutdown.target\n\n"
    "[Service]\n"
    "ExecStartPre=-/usr/bin/rm -f /run/nologin\n"
    "ExecStart=-/usr/sbin/agetty --autologin root --noclear "
    "--keep-baud 115200,38400,9600 ttyS0 vt220\n"
    "Type=idle\n"
    "Restart=always\n"
    "RestartSec=1\n"
)

RAPTOR_BOOT_ENV_SERVICE = (
    "[Unit]\n"
    "Description=Raptor Device-Tree Clock, Proxy, and APT Mirror Sync\n"
    "DefaultDependencies=no\n"
    "After=local-fs.target\n"
    "Before=sysinit.target ssh.service raptor-console.service\n"
    "Conflicts=shutdown.target\n\n"
    "[Service]\n"
    "Type=oneshot\n"
    "RemainAfterExit=yes\n"
    "ExecStart=/bin/sh /usr/local/sbin/raptor-boot-env\n"
)

RAPTOR_BOOT_ENV_SH = """\
#!/bin/sh
set -eu
CHOSEN=/proc/device-tree/chosen
APT_PROXY=/etc/apt/apt.conf.d/98-raptor-proxy.conf
PROF_PROXY=/etc/profile.d/raptor-proxy.sh
SSHD_PROXY=/etc/ssh/sshd_config.d/98-raptor-proxy.conf
UBUNTU_SOURCES=/etc/apt/sources.list.d/ubuntu.sources
DEBIAN_MIRROR_LIST=/etc/apt/mirrors/debian.list
DEBIAN_SOURCES=/etc/apt/sources.list.d/debian.sources
ALPINE_REPOS=/etc/apk/repositories

if [ -f "$CHOSEN/raptor,host-epoch" ]; then
    hex=$(od -An -tx1 "$CHOSEN/raptor,host-epoch" 2>/dev/null | tr -d ' \\n\\t' || true)
    now=$(date +%s 2>/dev/null || echo 0)
    case "$hex" in
        [0-9a-fA-F][0-9a-fA-F]*)
            sec=$((0x$hex))
            if [ "$sec" -gt "$now" ]; then
                date -u -s "@$sec" >/dev/null 2>&1 \\
                    || date -u -D '%s' -s "$sec" >/dev/null 2>&1 || true
            fi
            ;;
    esac
fi

read_url() {
    [ -f "$1" ] || return 0
    val=$(tr -d '\\000\\r\\n' < "$1" 2>/dev/null || true)
    case "$val" in
        http://*[!A-Za-z0-9._:/-]*|https://*[!A-Za-z0-9._:/-]*) ;;
        http://*|https://*) printf '%s' "$val" ;;
    esac
}

proxy=$(read_url "$CHOSEN/raptor,http-proxy")
if [ -n "$proxy" ]; then
    mkdir -p /etc/profile.d
    if [ -d /etc/apt ]; then
        mkdir -p /etc/apt/apt.conf.d
        {
            printf 'Acquire::http::Proxy "%s";\\n' "$proxy"
            printf 'Acquire::https::Proxy "%s";\\n' "$proxy"
        } > "$APT_PROXY"
    fi
    cat > "$PROF_PROXY" <<EOF
export http_proxy="$proxy" https_proxy="$proxy"
export HTTP_PROXY="$proxy" HTTPS_PROXY="$proxy"
export no_proxy="localhost,127.0.0.1,192.168.50.0/24"
export NO_PROXY="localhost,127.0.0.1,192.168.50.0/24"
EOF
    if [ -d /etc/ssh/sshd_config.d ]; then
        noproxy="localhost,127.0.0.1,192.168.50.0/24"
        rpath="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:/opt/raptor/bin"
        printf 'SetEnv http_proxy=%s https_proxy=%s HTTP_PROXY=%s HTTPS_PROXY=%s ' \\
            "$proxy" "$proxy" "$proxy" "$proxy" > "$SSHD_PROXY"
        printf 'no_proxy=%s NO_PROXY=%s PATH=%s\\n' "$noproxy" "$noproxy" "$rpath" >> "$SSHD_PROXY"
    fi
else
    rm -f "$APT_PROXY" "$PROF_PROXY" "$SSHD_PROXY"
fi

mirror=$(read_url "$CHOSEN/raptor,apt-mirror")
if [ -n "$mirror" ]; then
    mirror="${mirror%/}/"
    if [ -f "$UBUNTU_SOURCES" ]; then
        sed -i "s|^URIs:[[:space:]].*|URIs: $mirror|" "$UBUNTU_SOURCES"
    elif [ -f "$DEBIAN_MIRROR_LIST" ]; then
        printf '%s\\n' "$mirror" > "$DEBIAN_MIRROR_LIST"
    elif [ -f "$DEBIAN_SOURCES" ]; then
        sed -i "1,/^$/s|^URIs:[[:space:]].*|URIs: $mirror|" "$DEBIAN_SOURCES"
    elif [ -f "$ALPINE_REPOS" ]; then
        sed -i "s|^https\\?://[^/]*/alpine/|$mirror|" "$ALPINE_REPOS"
    fi
fi

if [ -x /sbin/openrc ] && [ -d /sys/class/net/eth0 ]; then
    ip link set lo up 2>/dev/null || true
    if ! ip -4 addr show dev eth0 2>/dev/null | grep -q 'inet '; then
        ip link set eth0 up 2>/dev/null || true
        udhcpc -i eth0 -n -q >/dev/null 2>&1 || true
    fi
fi

if [ -w /proc/sys/kernel/perf_user_access ]; then
    echo 2 > /proc/sys/kernel/perf_user_access || true
fi

for kv in vfs_cache_pressure=10 swappiness=0 dirty_background_ratio=15 \\
          dirty_ratio=30 dirty_expire_centisecs=6000 dirty_writeback_centisecs=1500; do
    key="${kv%=*}"
    val="${kv#*=}"
    [ -w "/proc/sys/vm/$key" ] && echo "$val" > "/proc/sys/vm/$key" || true
done

if grep -q ' / nfs' /proc/mounts 2>/dev/null; then
    mount_tmpfs_once() {
        dir="$1"
        opts="$2"
        mkdir -p "$dir"
        if ! awk -v d="$dir" '$2 == d && $3 == "tmpfs" {found=1} END {exit !found}' /proc/mounts; then
            mount -t tmpfs -o "$opts" tmpfs "$dir" 2>/dev/null || true
        fi
    }
    mount_tmpfs_once /var/tmp "size=128M,mode=1777,nosuid,nodev"
    mount_tmpfs_once /var/log "size=64M,mode=0755,nosuid,nodev"
    mkdir -p /var/log/apt /var/log/journal /var/log/private
    chmod 0700 /var/log/private 2>/dev/null || true
    touch /var/log/wtmp /var/log/btmp /var/log/lastlog 2>/dev/null || true
    chmod 0600 /var/log/btmp 2>/dev/null || true
    if [ -d /etc/apt ]; then
        mount_tmpfs_once /var/cache/apt/archives "size=256M,mode=0755,nosuid,nodev"
        mkdir -p /var/cache/apt/archives/partial
    fi
fi

if [ -x /usr/local/sbin/raptor-reset-reason ]; then
    /usr/local/sbin/raptor-reset-reason --boot || true
fi

if [ -f /etc/os-release ]; then
    mkdir -p /run
    pretty=$(sed -n 's/^PRETTY_NAME="\\(.*\\)"$/\\1/p' /etc/os-release | head -n 1)
    [ -n "$pretty" ] || pretty="Linux"
    {
        printf 'Welcome to %s (%s %s %s)\\n' \\
            "$pretty" "$(uname -o 2>/dev/null || uname -s)" "$(uname -r)" "$(uname -m)"
        if [ -f /run/raptor-reset-reason ]; then
            printf '  %s\\n' "$(cat /run/raptor-reset-reason)"
        fi
        printf '\\n'
    } > /run/motd.dynamic 2>/dev/null || true
fi
"""

ALPINE_BOOT_ENV_INITD = """\
#!/sbin/openrc-run
description="Raptor Device-Tree Clock, Proxy, Network, and Perf CSR Sync"

depend() {
    need localmount
    before sshd
}

start() {
    ebegin "Applying Raptor DTB boot environment"
    /bin/sh /usr/local/sbin/raptor-boot-env
    eend $?
}
"""

ALPINE_RAMCACHE_INITD = """\
#!/sbin/openrc-run
description="Raptor 512 MiB DDR4 Hot Working-Set Cache and Pin Daemon"
command="/usr/local/sbin/raptor-ramcache"
command_background="yes"
pidfile="/run/raptor-ramcache.pid"

depend() {
    after sshd raptor-boot-env
}
"""

PERF_SYSCTL_CONF = (
    "kernel.perf_user_access = 2\n"
    "vm.vfs_cache_pressure = 10\n"
    "vm.swappiness = 0\n"
    "vm.dirty_background_ratio = 15\n"
    "vm.dirty_ratio = 30\n"
    "vm.dirty_expire_centisecs = 6000\n"
    "vm.dirty_writeback_centisecs = 1500\n"
)

RAPTOR_APPS_PROFILE_SH = (
    'case ":$PATH:" in\n'
    '    *:/opt/raptor/bin:*) ;;\n'
    '    *) [ -d /opt/raptor/bin ] && export PATH="$PATH:/opt/raptor/bin" ;;\n'
    'esac\n'
)

RAPTOR_MINIMAL_SSH_CONF = (
    "[Unit]\n"
    "DefaultDependencies=no\n"
    "After=local-fs.target systemd-tmpfiles-setup.service raptor-boot-env.service\n"
    "Conflicts=shutdown.target\n"
    "Before=shutdown.target\n"
)

RAPTOR_MINIMAL_KEYGEN_CONF = (
    "[Unit]\n"
    "DefaultDependencies=no\n"
    "After=local-fs.target\n"
    "Conflicts=shutdown.target\n"
    "Before=shutdown.target\n"
)

RAPTOR_NO_SECCOMP_CONF = (
    "[Service]\n"
    "SystemCallFilter=\n"
    "WatchdogSec=0\n"
    "TimeoutStartSec=10min\n"
)

FAST_SSH_CONF = (
    "LoginGraceTime 600\n"
    "MaxStartups 64:30:128\n"
    "UseDNS no\n"
    "KexAlgorithms curve25519-sha256\n"
    "Ciphers chacha20-poly1305@openssh.com,aes128-ctr,aes128-gcm@openssh.com\n"
)

FAST_SSH_CONF_ALPINE = FAST_SSH_CONF

FAST_APT_CONF = (
    'Acquire::ForceIPv4 "true";\n'
    'Acquire::Languages "none";\n'
    'Acquire::GzipIndexes "false";\n'
    'Acquire::CompressionTypes::Order { "gz"; "xz"; };\n'
    'DPkg::Options { "--force-unsafe-io"; };\n'
)

GAI_IPV4_CONF = "precedence ::ffff:0:0/96  100\n"
