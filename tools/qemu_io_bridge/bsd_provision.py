"""Provision a separate NetBSD or FreeBSD copy with public keys and guest benchmarks."""
from __future__ import annotations

import os
from pathlib import Path
import re
import select
import shutil
import subprocess
import sys
import tarfile
import tempfile
import time

from ebbr_firmware import ensure_ebbr_upstream
import ebbr_qemu as qemu

REPO = Path(__file__).resolve().parents[2]
QEMU_CPU_FLAGS = (
    "rv64,zba=true,zbb=true,zbc=true,zbs=true,"
    "zicbom=true,zicboz=true,svpbmt=true,sstc=false,v=true"
)


def collect_host_authorized_keys() -> str:
    ssh_dir = Path.home() / ".ssh"
    keys: list[str] = []
    if ssh_dir.is_dir():
        for pub in sorted(ssh_dir.glob("*.pub")):
            line = pub.read_text().strip()
            if line and line not in keys:
                keys.append(line)
    if not keys:
        raise RuntimeError(f"no SSH public keys found in {ssh_dir}/*.pub")
    return "\n".join(keys) + "\n"


BSD_PROFILE_C = r"""#include "profile.h"
#include <stdio.h>
#include <time.h>

static const char *g_name;
static struct timespec g_t0, g_t1;
static uint64_t g_c0, g_c1, g_i0, g_i1;

static inline uint64_t rdcycle64(void) {
    uint64_t v;
    __asm__ volatile("rdcycle %0" : "=r"(v) :: "memory");
    return v;
}
static inline uint64_t rdinstret64(void) {
    uint64_t v;
    __asm__ volatile("rdinstret %0" : "=r"(v) :: "memory");
    return v;
}
void profile_init(const char *name) { g_name = name; }
void profile_begin(void) {
    clock_gettime(CLOCK_MONOTONIC, &g_t0);
    g_i0 = rdinstret64();
    g_c0 = rdcycle64();
}
void profile_end(void) {
    g_c1 = rdcycle64();
    g_i1 = rdinstret64();
    clock_gettime(CLOCK_MONOTONIC, &g_t1);
}
uint64_t profile_elapsed_ns(void) {
    int64_t s = (int64_t)g_t1.tv_sec - (int64_t)g_t0.tv_sec;
    int64_t ns = (int64_t)g_t1.tv_nsec - (int64_t)g_t0.tv_nsec;
    return (uint64_t)(s * 1000000000LL + ns);
}
void profile_report(void) {
    uint64_t w = profile_elapsed_ns();
    uint64_t c = g_c1 - g_c0;
    uint64_t ir = g_i1 - g_i0;
    double ipc = c ? ((double)ir / (double)c) : 0.0;
    printf("PROFILE_JSON {\"name\":\"%s\",\"wall_ns\":%llu,\"cycles\":%llu,"
           "\"instret\":%llu,\"ipc\":%.4f}\n",
           g_name ? g_name : "bench",
           (unsigned long long)w, (unsigned long long)c,
           (unsigned long long)ir, ipc);
}
"""

GUEST_BUILD_SH = r"""#!/bin/sh
set -eu
SRC=/tmp/raptor-payload
OUT=/opt/raptor/bin
mkdir -p "$OUT" /usr/local/bin

OS_NAME="$(uname -s)"
echo "[raptor-build] building microbenchmarks on $OS_NAME ($(cc --version | head -n 1))"

# 1. CoreMark (FPGA 1 MHz mtime & QEMU 10 MHz mtime binaries)
CM_SRCS="
  $SRC/coremark/upstream/core_list_join.c
  $SRC/coremark/upstream/core_main.c
  $SRC/coremark/upstream/core_matrix.c
  $SRC/coremark/upstream/core_state.c
  $SRC/coremark/upstream/core_util.c
  $SRC/coremark/portme/core_portme.c
"
CM_INC="-I$SRC/coremark/upstream -I$SRC/coremark/portme"
cc -O3 -DPERFORMANCE_RUN=1 -DITERATIONS=2000 -DCOREMARK_TIMEBASE_HZ=1000000ULL \
  $CM_INC $CM_SRCS -o "$OUT/coremark.elf"
cc -O3 -DPERFORMANCE_RUN=1 -DITERATIONS=400 -DCOREMARK_TIMEBASE_HZ=1000000ULL \
  $CM_INC $CM_SRCS -o "$OUT/coremark-quick.elf"
cc -O3 -DPERFORMANCE_RUN=1 -DITERATIONS=400 -DCOREMARK_TIMEBASE_HZ=10000000ULL \
  $CM_INC $CM_SRCS -o "$OUT/coremark-qemu.elf"

# 2. Hello, sysinfo, portable memprobe (pointer-chase + streaming bandwidth)
cc -O3 "$SRC/hello/hello.c" -o "$OUT/hello.elf"
for d in "$SRC/demos"/*.c; do
  [ -f "$d" ] || continue
  base="$(basename "$d" .c)"
  cc -O3 "$d" -lm -o "$OUT/$base.elf" 2>/dev/null || true
done
cc -O3 -I"$SRC/memprobe_portable" \
  "$SRC/memprobe_portable/memory_probe.c" \
  "$SRC/memprobe_portable/bsd_profile.c" \
  -o "$OUT/memprobe.elf"

# 3. ISA, memory, algo suites (with RVA23 extension flags where supported)
for dir in isa memory algo; do
  for f in "$SRC/$dir"/*.c; do
    [ -f "$f" ] || continue
    base="$(basename "$f" .c)"
    case "$base" in
      rv_bitmanip)
        cc -O3 -march=rv64gc_zba_zbb_zbc_zbs "$f" -lm -o "$OUT/$base.elf" 2>/dev/null || true ;;
      rv_zcb)
        cc -O3 -march=rv64gc_zcb "$f" -lm -o "$OUT/$base.elf" 2>/dev/null || true ;;
      rv_zicond)
        cc -O3 -march=rv64gc_zicond "$f" -lm -o "$OUT/$base.elf" 2>/dev/null || true ;;
      *)
        cc -O3 "$f" -lm -o "$OUT/$base.elf" 2>/dev/null || true ;;
    esac
  done
done

# 4. Microarchitectural cache/branch/fence timing suite
for f in "$SRC/uarch"/*.c; do
  [ -f "$f" ] || continue
  base="$(basename "$f" .c)"
  cc -O3 -I"$SRC/uarch" "$f" -lm -o "$OUT/$base.elf" 2>/dev/null || true
  if [ "$OS_NAME" = "NetBSD" ] && command -v paxctl >/dev/null 2>&1 && [ -f "$OUT/$base.elf" ]; then
    paxctl +m "$OUT/$base.elf" || true
  fi
done

for bin in "$OUT"/*.elf; do
  [ -f "$bin" ] || continue
  stem="$(basename "$bin" .elf)"
  ln -sf "$bin" "/usr/local/bin/$stem.elf"
  ln -sf "$bin" "/usr/local/bin/$stem"
done

echo "[raptor-build] installed $(ls -1 "$OUT"/*.elf | wc -l) binaries into $OUT"
"$OUT/hello.elf"
"$OUT/rv_zicsr.elf"
"$OUT/coremark-qemu.elf" | grep -E "CoreMark|Total ticks|Cycles|IPC" || true
if [ -x "$OUT/sca-cache-timing.elf" ]; then
  "$OUT/sca-cache-timing.elf" | head -n 10 || true
fi
"""


def build_payload_tar(tar_path: Path, os_kind: str) -> None:
    """Bundle SSH authorized_keys, setup.sh, and portable app/ C sources into a USTAR tar."""
    auth_keys = collect_host_authorized_keys()
    setup_body = NETBSD_SETUP_SCRIPT if os_kind == "netbsd" else FREEBSD_SETUP_SCRIPT
    with tempfile.TemporaryDirectory() as td:
        stage = Path(td) / "raptor-payload"
        stage.mkdir(parents=True)
        (stage / "authorized_keys").write_text(auth_keys)
        (stage / "build_bsd_apps.sh").write_text(GUEST_BUILD_SH)
        (stage / "build_bsd_apps.sh").chmod(0o755)
        (stage / "setup.sh").write_text(setup_body)
        (stage / "setup.sh").chmod(0o755)

        shutil.copytree(REPO / "app/benchmarks/coremark", stage / "coremark")
        cm_upstream = REPO / "abstract-machine/app/am-kernels/benchmarks/coremark_eembc/src"
        shutil.copytree(cm_upstream, stage / "coremark/upstream")
        mp_dir = stage / "memprobe_portable"
        mp_dir.mkdir(parents=True)
        shutil.copy2(REPO / "fpga/common/tests/ubuntu_bench/memory_probe.c", mp_dir / "memory_probe.c")
        shutil.copy2(REPO / "fpga/common/tests/ubuntu_bench/profile.h", mp_dir / "profile.h")
        (mp_dir / "bsd_profile.c").write_text(BSD_PROFILE_C)
        shutil.copytree(REPO / "app/tests/hello", stage / "hello")
        shutil.copytree(REPO / "app/tests/isa", stage / "isa")
        shutil.copytree(REPO / "app/tests/memory", stage / "memory")
        shutil.copytree(REPO / "app/tests/algo", stage / "algo")
        if (REPO / "app/demos").is_dir():
            shutil.copytree(REPO / "app/demos", stage / "demos")
        if (REPO / "app/security").is_dir():
            shutil.copytree(REPO / "app/security", stage / "uarch")

        with tarfile.open(tar_path, "w", format=tarfile.USTAR_FORMAT) as tf:
            tf.add(stage, arcname="raptor-payload")
    raw = tar_path.read_bytes()
    rem = len(raw) % 65536
    if rem:
        with tar_path.open("ab") as fh:
            fh.write(b"\x00" * (65536 - rem))


NETBSD_SETUP_SCRIPT = r"""#!/bin/sh
set -eu
mkdir -p /root/.ssh
chmod 700 /root/.ssh
cp /tmp/raptor-payload/authorized_keys /root/.ssh/authorized_keys
chmod 600 /root/.ssh/authorized_keys

cat >> /etc/ssh/sshd_config <<'EOF'

# Raptor 50 MHz FPGA fast SSH tuning
PermitRootLogin prohibit-password
PubkeyAuthentication yes
UseDNS no
LoginGraceTime 600
KexAlgorithms curve25519-sha256,curve25519-sha256@libssh.org
Ciphers chacha20-poly1305@openssh.com,aes128-ctr
EOF
ssh-keygen -A

# Trim unnecessary background services for fast FPGA boot & clean microbenchmarks
printf '127.0.0.1\traptor-netbsd\n::1\traptor-netbsd\n' >> /etc/hosts
cat >> /etc/rc.conf <<'EOF'
hostname="raptor-netbsd"
sshd=YES
dhcpcd=YES
dhcpcd_flags="-q -b"
ntpd=NO
postfix=NO
mdnsd=NO
makemandb=NO
savecore=NO
virecover=NO
inetd=NO
sysdb=NO
cron=NO
EOF

sh /tmp/raptor-payload/build_bsd_apps.sh
rm -rf /tmp/raptor-payload
sync
printf "RAPTOR_PROV_%s\n" "DONE"
"""


FREEBSD_SETUP_SCRIPT = r"""#!/bin/sh
set -eu
service growfs onestart || true
mkdir -p /root/.ssh
chmod 700 /root/.ssh
cp /tmp/raptor-payload/authorized_keys /root/.ssh/authorized_keys
chmod 600 /root/.ssh/authorized_keys

cat >> /etc/ssh/sshd_config <<'EOF'

# Raptor 50 MHz FPGA fast SSH tuning
PermitRootLogin prohibit-password
PubkeyAuthentication yes
UseDNS no
GSSAPIAuthentication no
LoginGraceTime 600
KexAlgorithms curve25519-sha256,curve25519-sha256@libssh.org
Ciphers chacha20-poly1305@openssh.com,aes128-gcm@openssh.com,aes128-ctr
EOF
cat > /boot/loader.conf <<'EOF'
autoboot_delay="0"
beastie_disable="YES"
EOF

printf '127.0.0.1\traptor-freebsd\n::1\traptor-freebsd\n' >> /etc/hosts
sysrc hostname="raptor-freebsd"
sysrc ifconfig_vtnet0="DHCP"
sysrc background_dhclient="YES"
sysrc sshd_enable="YES"
sysrc sendmail_enable="NONE"
sysrc cron_enable="NO"
sysrc growfs_enable="NO"
sysrc syslogd_flags="-ss"
service sshd onekeygen

sh /tmp/raptor-payload/build_bsd_apps.sh
rm -rf /tmp/raptor-payload
sync
printf "RAPTOR_PROV_%s\n" "DONE"
"""


def _send_paced(stdin_fd: int, text: str, delay_s: float = 0.008) -> None:
    for ch in text.encode("ascii"):
        os.write(stdin_fd, bytes([ch]))
        time.sleep(delay_s)


def provision_image(os_kind: str, src_img: Path, dst_img: Path, work_dir: Path,
                    kernel_path: Path | None = None, timeout_s: int = 420) -> None:
    """Clone src_img -> dst_img and provision SSH + Raptor microbenchmarks in QEMU."""
    if not src_img.is_file():
        raise FileNotFoundError(f"missing source image: {src_img}")
    dst_img.parent.mkdir(parents=True, exist_ok=True)
    work_dir.mkdir(parents=True, exist_ok=True)
    fw_dyn, uboot_bin = ensure_ebbr_upstream()

    tmp_img = dst_img.with_suffix(dst_img.suffix + ".provisioning")
    tmp_img.unlink(missing_ok=True)
    subprocess.run(["cp", "--sparse=always", "--reflink=auto", src_img, tmp_img], check=True)

    tar_path = work_dir / f"payload-{os_kind}.tar"
    build_payload_tar(tar_path, os_kind)

    qemu_cmd = qemu.virt_command(QEMU_CPU_FLAGS, "4G", 4, bios=fw_dyn, no_reboot=False)
    if os_kind == "netbsd" and kernel_path and kernel_path.is_file():
        qemu_cmd += ["-kernel", str(kernel_path), "-append", "root=dk1"]
    else:
        qemu_cmd += ["-kernel", str(uboot_bin)]
    qemu_cmd += qemu.block_device(tmp_img, "raw", "hd0")
    qemu_cmd += qemu.block_device(tar_path, "raw", "hd1", readonly=True)
    qemu_cmd += ["-device", "virtio-rng-device"]
    qemu_cmd += qemu.user_network(mac="02:52:41:50:15:01")

    print("+", " ".join(qemu_cmd), flush=True)
    proc = subprocess.Popen(
        qemu_cmd, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.STDOUT
    )
    assert proc.stdin is not None and proc.stdout is not None
    in_fd = proc.stdin.fileno()
    out_fd = proc.stdout.fileno()

    buf = b""
    logged_in = False
    sent_setup = False
    provision_ok = False
    sent_poweroff = False
    fbsd_loader_nudged = False
    deadline = time.monotonic() + timeout_s

    if os_kind == "netbsd":
        boot_cmd = (
            "for d in /dev/rld5c /dev/rld1c /dev/rld5d /dev/rld1d; do "
            "[ -e $d ] && tar -tf $d >/dev/null 2>&1 && tar -xf $d -C /tmp && break; "
            "done && sh /tmp/raptor-payload/setup.sh\n"
        )
    else:
        boot_cmd = (
            "service growfs onestart || true; "
            "for d in /dev/vtbd1 /dev/vtbd0; do "
            "[ -e $d ] && tar -tf $d >/dev/null 2>&1 && tar -xf $d -C /tmp && break; "
            "done && sh /tmp/raptor-payload/setup.sh\n"
        )

    try:
        while time.monotonic() < deadline:
            if proc.poll() is not None:
                break
            rlist, _, _ = select.select([out_fd], [], [], 0.25)
            if not rlist:
                continue
            chunk = os.read(out_fd, 4096)
            if not chunk:
                break
            sys.stdout.buffer.write(chunk)
            sys.stdout.buffer.flush()
            buf = (buf + chunk)[-8192:]

            if (os_kind == "freebsd" and not fbsd_loader_nudged
                    and b"Autoboot in " in buf):
                os.write(in_fd, b"\r")
                fbsd_loader_nudged = True

            if not logged_in and re.search(rb"login:\s*$", buf):
                _send_paced(in_fd, "root\n")
                logged_in = True
                buf = b""
            elif logged_in and not sent_setup and re.search(rb"[#?]\s*$", buf):
                if b"Terminal type?" in buf:
                    _send_paced(in_fd, "\n")
                    buf = b""
                    continue
                time.sleep(0.2)
                _send_paced(in_fd, boot_cmd, delay_s=0.01)
                sent_setup = True
                buf = b""
            elif sent_setup and not sent_poweroff and b"RAPTOR_PROV_DONE" in buf:
                provision_ok = True
                _send_paced(in_fd, "poweroff\n", delay_s=0.01)
                sent_poweroff = True
                buf = b""
    finally:
        if proc.poll() is None:
            try:
                proc.wait(timeout=25)
            except subprocess.TimeoutExpired:
                proc.terminate()
                try:
                    proc.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    proc.kill()

    if not provision_ok:
        raise RuntimeError(f"{os_kind} QEMU provisioning did not reach RAPTOR_PROV_DONE")

    tmp_img.replace(dst_img)
    print(f"[provision] READY: {dst_img} ({dst_img.stat().st_size} bytes)", flush=True)
