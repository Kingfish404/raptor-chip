#!/usr/bin/env python3
"""Cross-compile Chawan (https://github.com/sourcehut-mirrors/chawan) as a
relocatable static RV64 Linux (musl) package and optionally install it into a
Raptor Linux distro rootfs.
"""

from __future__ import annotations

import argparse
import io
import os
from pathlib import Path
import shutil
import stat
import subprocess
import sys
import tarfile
import urllib.request
import zlib


DEFAULT_REPO_URL = "https://github.com/sourcehut-mirrors/chawan.git"
DEFAULT_REF = "2ef852fcea460da0f94db1057d4306cbaa1ea877"
DEFAULT_NIM_VERSION = "2.2.4"
DEFAULT_NIM_URL = (
    "https://nim-lang.org/download/nim-{version}-linux_x64.tar.xz"
)
DEFAULT_TOOLCHAIN_URL = (
    "https://toolchains.bootlin.com/downloads/releases/toolchains/"
    "riscv64-lp64d/tarballs/riscv64-lp64d--musl--stable-2025.08-1.tar.xz"
)
DEFAULT_ALPINE_MIRROR = (
    "https://dl-cdn.alpinelinux.org/alpine/v3.22/main/riscv64"
)
ALPINE_STATIC_PACKAGES = (
    "openssl-dev",
    "openssl-libs-static",
    "brotli-dev",
    "brotli-static",
    "libssh2-dev",
    "libssh2-static",
    "zlib-dev",
    "zlib-static",
)


def run(argv: list[str], cwd: Path | None = None, env: dict[str, str] | None = None) -> None:
    print("+", " ".join(argv), flush=True)
    subprocess.run(argv, cwd=cwd, env=env, check=True)


def download_if_missing(url: str, dest: Path) -> Path:
    dest.parent.mkdir(parents=True, exist_ok=True)
    if dest.is_file() and dest.stat().st_size > 0:
        return dest
    tmp = dest.with_suffix(dest.suffix + ".part")
    print(f"[download] {url} -> {dest}", flush=True)
    req = urllib.request.Request(url, headers={"User-Agent": "raptor-chawan-builder/1.0"})
    with urllib.request.urlopen(req, timeout=180) as resp, tmp.open("wb") as out:
        shutil.copyfileobj(resp, out, length=1 << 20)
    tmp.replace(dest)
    return dest


def iter_gzip_streams(raw: bytes):
    """Yield each decompressed stream from a concatenated gzip buffer (.apk)."""
    data = raw
    while data:
        dec = zlib.decompressobj(16 + zlib.MAX_WBITS)
        chunk = dec.decompress(data) + dec.flush()
        if chunk:
            yield chunk
        data = dec.unused_data


def extract_apk_to_sysroot(apk_path: Path, sysroot: Path) -> None:
    """Safely extract non-metadata files from an Alpine .apk into sysroot."""
    root_real = sysroot.resolve()
    raw = apk_path.read_bytes()
    for tar_bytes in iter_gzip_streams(raw):
        with tarfile.open(fileobj=io.BytesIO(tar_bytes), mode="r:") as tf:
            for member in tf.getmembers():
                name = member.name.lstrip("./")
                if not name or name.startswith("."):
                    continue
                target = (sysroot / name).resolve()
                if not target.is_relative_to(root_real):
                    raise RuntimeError(f"path escapes sysroot: {member.name}")
                if member.isdir():
                    target.mkdir(parents=True, exist_ok=True)
                elif member.issym():
                    target.parent.mkdir(parents=True, exist_ok=True)
                    if target.exists() or target.is_symlink():
                        target.unlink()
                    target.symlink_to(member.linkname)
                elif member.isfile():
                    target.parent.mkdir(parents=True, exist_ok=True)
                    src = tf.extractfile(member)
                    if src is None:
                        continue
                    with src, target.open("wb") as out:
                        shutil.copyfileobj(src, out)
                    target.chmod(member.mode & 0o777)


def parse_apkindex(index_tar_gz: Path) -> dict[str, str]:
    """Return mapping {package_name: 'name-version.apk'} from APKINDEX.tar.gz."""
    index_text = ""
    for tar_bytes in iter_gzip_streams(index_tar_gz.read_bytes()):
        with tarfile.open(fileobj=io.BytesIO(tar_bytes), mode="r:") as tf:
            for member in tf.getmembers():
                if member.name == "APKINDEX":
                    f = tf.extractfile(member)
                    if f is not None:
                        index_text = f.read().decode("utf-8", errors="replace")
                        break
    mapping: dict[str, str] = {}
    pkg = ver = ""
    for line in index_text.splitlines() + [""]:
        if not line:
            if pkg and ver:
                mapping[pkg] = f"{pkg}-{ver}.apk"
            pkg = ver = ""
        elif line.startswith("P:"):
            pkg = line[2:]
        elif line.startswith("V:"):
            ver = line[2:]
    return mapping


def ensure_nim(cache_dir: Path, tools_dir: Path, version: str) -> Path:
    nim_bin = tools_dir / f"nim-{version}" / "bin" / "nim"
    if nim_bin.is_file():
        return nim_bin
    archive = cache_dir / f"nim-{version}-linux_x64.tar.xz"
    download_if_missing(DEFAULT_NIM_URL.format(version=version), archive)
    tools_dir.mkdir(parents=True, exist_ok=True)
    run(["tar", "-xf", str(archive), "-C", str(tools_dir)])
    if not nim_bin.is_file():
        raise RuntimeError(f"missing nim binary after extract: {nim_bin}")
    return nim_bin


def ensure_musl_toolchain(cache_dir: Path, tools_dir: Path, url: str) -> Path:
    name = Path(url).name.removesuffix(".tar.xz")
    tc_dir = tools_dir / name
    gcc_bin = tc_dir / "bin" / "riscv64-buildroot-linux-musl-gcc"
    if gcc_bin.is_file():
        return gcc_bin
    archive = cache_dir / Path(url).name
    download_if_missing(url, archive)
    tools_dir.mkdir(parents=True, exist_ok=True)
    run(["tar", "-xf", str(archive), "-C", str(tools_dir)])
    if not gcc_bin.is_file():
        matches = list(tc_dir.glob("bin/riscv64-*-musl-gcc"))
        if not matches:
            raise RuntimeError(f"missing riscv64 musl gcc in {tc_dir}")
        gcc_bin = matches[0]
    return gcc_bin


def ensure_alpine_sysroot(cache_dir: Path, sysroot: Path, mirror: str) -> Path:
    stamp = sysroot / ".raptor-chawan-sysroot.ok"
    if stamp.is_file():
        return sysroot
    index_path = download_if_missing(f"{mirror}/APKINDEX.tar.gz", cache_dir / "APKINDEX.tar.gz")
    apk_map = parse_apkindex(index_path)
    sysroot.mkdir(parents=True, exist_ok=True)
    for pkg in ALPINE_STATIC_PACKAGES:
        apk_name = apk_map.get(pkg)
        if not apk_name:
            raise RuntimeError(f"package {pkg} not found in {mirror}/APKINDEX.tar.gz")
        apk_file = download_if_missing(f"{mirror}/{apk_name}", cache_dir / "apks" / apk_name)
        extract_apk_to_sysroot(apk_file, sysroot)
    stamp.write_text("\n".join(ALPINE_STATIC_PACKAGES) + "\n")
    return sysroot


def ensure_chawan_source(src_dir: Path, repo_url: str, ref: str) -> Path:
    if not (src_dir / ".git").is_dir():
        src_dir.parent.mkdir(parents=True, exist_ok=True)
        run(["git", "clone", "--depth", "1", repo_url, str(src_dir)])
    head = subprocess.check_output(
        ["git", "-C", str(src_dir), "rev-parse", "HEAD"], text=True
    ).strip()
    if ref and head != ref:
        run(["git", "-C", str(src_dir), "fetch", "--depth", "1", "origin", ref])
        run(["git", "-C", str(src_dir), "checkout", "--force", "FETCH_HEAD"])
    return src_dir


def write_pkg_config_wrapper(wrapper: Path, sysroot: Path) -> Path:
    wrapper.parent.mkdir(parents=True, exist_ok=True)
    wrapper.write_text(
        "#!/bin/sh\n"
        f'export PKG_CONFIG_SYSROOT_DIR="{sysroot}"\n'
        f'export PKG_CONFIG_LIBDIR="{sysroot}/usr/lib/pkgconfig:{sysroot}/usr/share/pkgconfig"\n'
        "unset PKG_CONFIG_PATH\n"
        'exec pkg-config --static "$@"\n'
    )
    wrapper.chmod(0o755)
    return wrapper


def build_chawan(
    src_dir: Path,
    out_dir: Path,
    nim_bin: Path,
    cross_gcc: Path,
    sysroot: Path,
    target: str,
    jobs: int,
    disable_sandbox: bool,
) -> Path:
    pkg_cfg = write_pkg_config_wrapper(out_dir.parent / "pkg-config-rv64", sysroot)
    host_gcc = shutil.which("gcc") or shutil.which("cc") or "gcc"

    cross_flags = " ".join([
        "--cpu:riscv64",
        "--os:linux",
        f"--riscv64.linux.gcc.exe:{cross_gcc}",
        f"--riscv64.linux.gcc.linkerexe:{cross_gcc}",
        f"--gcc.exe:{cross_gcc}",
        f"--gcc.linkerexe:{cross_gcc}",
    ])
    host_flags = " ".join([
        "--cpu:amd64",
        "--os:linux",
        f"--amd64.linux.gcc.exe:{host_gcc}",
        f"--amd64.linux.gcc.linkerexe:{host_gcc}",
        f"--gcc.exe:{host_gcc}",
        f"--gcc.linkerexe:{host_gcc}",
    ])
    cflags = f"-I{sysroot}/usr/include -O2"
    ldflags = f"-L{sysroot}/usr/lib -lz"

    env = os.environ.copy()
    env["PATH"] = f"{nim_bin.parent}:{cross_gcc.parent}:{env.get('PATH', '')}"
    env["CFLAGS"] = cflags
    env["LDFLAGS"] = ldflags
    env["FLAGS"] = cross_flags
    env["FLAGS_FOR_BUILD"] = host_flags

    run(["make", f"TARGET={target}", f"PKG_CONFIG={pkg_cfg}", "distclean"], cwd=src_dir, env=env)
    run(
        [
            "make",
            f"-j{jobs}",
            f"TARGET={target}",
            "STATIC_LINK=1",
            f"DANGER_DISABLE_SANDBOX={1 if disable_sandbox else 0}",
            f"NIM={nim_bin}",
            f"CC={cross_gcc}",
            f"PKG_CONFIG={pkg_cfg}",
            "all",
        ],
        cwd=src_dir,
        env=env,
    )

    stage_tmp = out_dir.with_name(f".{out_dir.name}.{os.getpid()}.stage")
    if stage_tmp.exists():
        shutil.rmtree(stage_tmp)
    stage_tmp.mkdir(parents=True, exist_ok=True)

    run(
        [
            "make",
            f"TARGET={target}",
            f"PKG_CONFIG={pkg_cfg}",
            f"DESTDIR={stage_tmp}",
            "PREFIX=",
            "install",
        ],
        cwd=src_dir,
        env=env,
    )

    # Copy documentation and license into staging tree for offline reference.
    doc_dst = stage_tmp / "share" / "doc" / "chawan"
    doc_dst.mkdir(parents=True, exist_ok=True)
    for doc_name in ("README.md", "UNLICENSE", "NEWS"):
        src_doc = src_dir / doc_name
        if src_doc.is_file():
            shutil.copy2(src_doc, doc_dst / doc_name)

    if out_dir.exists():
        shutil.rmtree(out_dir)
    out_dir.parent.mkdir(parents=True, exist_ok=True)
    stage_tmp.replace(out_dir)
    print(f"[built] Chawan static RV64 staged at {out_dir}", flush=True)
    return out_dir


def copy_tree_preserve(src: Path, dst: Path) -> None:
    if dst.exists() or dst.is_symlink():
        if dst.is_dir() and not dst.is_symlink():
            shutil.rmtree(dst)
        else:
            dst.unlink()
    dst.parent.mkdir(parents=True, exist_ok=True)
    shutil.copytree(src, dst, symlinks=True)
    for item in dst.rglob("*"):
        if item.is_symlink():
            continue
        mode = item.stat().st_mode
        if item.is_dir():
            item.chmod(0o755)
        elif mode & stat.S_IXUSR:
            item.chmod(0o755)
        else:
            item.chmod(0o644)


def atomic_symlink(target: str, link_path: Path) -> None:
    link_path.parent.mkdir(parents=True, exist_ok=True)
    tmp = link_path.with_name(f".{link_path.name}.{os.getpid()}.lnk")
    if tmp.exists() or tmp.is_symlink():
        tmp.unlink()
    tmp.symlink_to(target)
    tmp.replace(link_path)


def maybe_reexec_sudo(rootfs: Path) -> None:
    if os.geteuid() == 0:
        return
    probe = rootfs / "opt"
    check_dir = probe if probe.exists() else rootfs
    if os.access(check_dir, os.W_OK):
        return
    os.execvp("sudo", ["sudo", "-n", sys.executable, *sys.argv])


def install_into_rootfs(stage_dir: Path, rootfs: Path) -> None:
    rootfs = rootfs.resolve()
    if not (rootfs / "etc").is_dir() or not (rootfs / "usr").is_dir():
        raise RuntimeError(f"{rootfs} does not look like a Linux rootfs")
    cha_bin = stage_dir / "bin" / "cha"
    if not cha_bin.is_file():
        raise RuntimeError(f"missing built Chawan binary: {cha_bin}")

    maybe_reexec_sudo(rootfs)

    dst_base = rootfs / "opt" / "raptor" / "app" / "demos" / "chawan"
    copy_tree_preserve(stage_dir, dst_base)

    for name in ("cha", "mancha"):
        if not (dst_base / "bin" / name).exists():
            continue
        target_abs = f"/opt/raptor/app/demos/chawan/bin/{name}"
        atomic_symlink(target_abs, rootfs / "opt" / "raptor" / "bin" / name)
        atomic_symlink(target_abs, rootfs / "usr" / "local" / "bin" / name)

    # Also expose manpages under /usr/local/share/man when present.
    man_src = dst_base / "share" / "man"
    if man_src.is_dir():
        for sec in ("man1", "man5", "man7"):
            sec_dir = man_src / sec
            if not sec_dir.is_dir():
                continue
            for page in sec_dir.iterdir():
                if page.is_file():
                    rel_target = f"/opt/raptor/app/demos/chawan/share/man/{sec}/{page.name}"
                    atomic_symlink(rel_target, rootfs / "usr" / "local" / "share" / "man" / sec / page.name)

    print(f"[installed] Chawan -> {dst_base} (symlinks in {rootfs / 'usr/local/bin'})", flush=True)


def main() -> int:
    repo_root = Path(__file__).resolve().parents[3]
    default_work = repo_root / "app" / "build" / "chawan-work"
    default_out = repo_root / "app" / "build" / "linux-rv64" / "demos" / "chawan"

    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--repo-url", default=DEFAULT_REPO_URL)
    parser.add_argument("--ref", default=DEFAULT_REF)
    parser.add_argument("--nim-version", default=DEFAULT_NIM_VERSION)
    parser.add_argument("--toolchain-url", default=DEFAULT_TOOLCHAIN_URL)
    parser.add_argument("--alpine-mirror", default=DEFAULT_ALPINE_MIRROR)
    parser.add_argument("--work-dir", type=Path, default=default_work)
    parser.add_argument("--output", type=Path, default=default_out)
    parser.add_argument("--target", default="release-nolto")
    parser.add_argument("--jobs", type=int, default=os.cpu_count() or 4)
    parser.add_argument(
        "--enable-sandbox",
        action="store_true",
        help="Enable seccomp-bpf sandboxing (requires CONFIG_SECCOMP_FILTER=y in target kernel)",
    )
    parser.add_argument("--skip-build", action="store_true")
    parser.add_argument("--install-rootfs", type=Path, action="append", default=[])
    args = parser.parse_args()

    work_dir = args.work_dir.resolve()
    out_dir = args.output.resolve()

    if not args.skip_build:
        cache_dir = work_dir / "cache"
        tools_dir = work_dir / "tools"
        sysroot = work_dir / "sysroot"
        src_dir = work_dir / "src"

        nim_bin = ensure_nim(cache_dir, tools_dir, args.nim_version)
        cross_gcc = ensure_musl_toolchain(cache_dir, tools_dir, args.toolchain_url)
        ensure_alpine_sysroot(cache_dir, sysroot, args.alpine_mirror)
        ensure_chawan_source(src_dir, args.repo_url, args.ref)
        build_chawan(
            src_dir,
            out_dir,
            nim_bin,
            cross_gcc,
            sysroot,
            args.target,
            args.jobs,
            disable_sandbox=not args.enable_sandbox,
        )

    for rootfs in args.install_rootfs:
        install_into_rootfs(out_dir, rootfs)

    return 0


if __name__ == "__main__":
    raise SystemExit(main())
