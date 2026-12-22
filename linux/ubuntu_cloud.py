"""Fetch signed Ubuntu RISC-V cloud images and maintain per-target guest storage."""

import json
import os
from pathlib import Path
import re
import subprocess
import tempfile

if __package__:
    from . import ebbr_image
else:
    import ebbr_image

SERIES = {"26.04": "resolute", "26.10": "stonking"}
KEYRING = Path("/usr/share/keyrings/ubuntu-cloudimage-keyring.gpg")
ORIGIN = "https://cloud-images.ubuntu.com"


def directory(series, build):
    """Use the codename even for releases. Numeric redirects aren't always published."""
    codename = SERIES[series]
    if re.fullmatch(r"release(?:-[0-9]{8}(?:\.[0-9]+)?)?", build):
        return f"{ORIGIN}/releases/{codename}/{build}"
    if re.fullmatch(r"current|[0-9]{8}(?:\.[0-9]+)?", build):
        return f"{ORIGIN}/{codename}/{build}"
    raise ValueError("expected release, release-YYYYMMDD[.N], current or YYYYMMDD[.N]")


def manifest_entry(sums, series, build):
    prefix = (rf"ubuntu-{re.escape(series)}(?:\.[0-9]+)?"
              if build.startswith("release") else SERIES[series])
    pattern = rf"([a-fA-F0-9]{{64}}) [ *]({prefix}-server-cloudimg-riscv64\.img)"
    matches = [m.groups() for line in sums.splitlines() if (m := re.fullmatch(pattern, line))]
    if len(matches) != 1:
        raise ValueError(f"expected one Ubuntu {series} riscv64 cloud disk in signed SHA256SUMS")
    digest, filename = matches[0]
    return digest.lower(), filename


def download(url, dest):
    print(f"Fetching {url}", flush=True)
    subprocess.run(["curl", "--fail", "--silent", "--show-error", "--location",
                    "--proto", "=https", "--retry", "3", "--connect-timeout", "20",
                    "--speed-limit", "1024", "--speed-time", "90", "-o", dest, url], check=True)


def fetch_verified(cache, series, build, keyring=KEYRING, image=None):
    """Verify the signed manifest before downloading or opening an image with qemu-img."""
    url = directory(series, build)
    if not keyring.is_file():
        raise FileNotFoundError(f"install ubuntu-keyring or supply --keyring (missing {keyring})")
    cache.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=cache) as tmp:
        stage = Path(tmp)
        sums = stage / "SHA256SUMS"
        sig = stage / "SHA256SUMS.gpg"
        for item in (sums, sig):
            download(f"{url}/{item.name}", item)
        subprocess.run(["gpgv", "--keyring", keyring.resolve(), sig, sums], check=True)
        digest, filename = manifest_entry(sums.read_text(), series, build)
        dest = cache / digest
        disk = image.resolve() if image else dest / filename
        if not image and not disk.exists():
            download(f"{url}/{filename}", stage / filename)
            ebbr_image.checked_digest(stage / filename, digest)
            (stage / filename).chmod(0o444)
            dest.mkdir(exist_ok=True)
            # Never replace a base that could be in use by an existing overlay.
            try:
                os.link(stage / filename, disk)
            except FileExistsError:
                pass
        report = ebbr_image.verify_image(disk, digest)
        dest.mkdir(exist_ok=True)
        for item in (sums, sig):
            item.replace(dest / f"{filename}.{item.name}")
        return report


def working_disk(state, report, target):
    """Publish the copy and its source identity together, only once per instance."""
    src = Path(report["image"]).resolve()
    fmt = report["format"]
    digest = report["sha256_before"]
    size = report["disk_size_bytes"]
    if target not in ("ku15p", "qemu"):
        raise ValueError("unknown disk target")
    raw = target == "ku15p"
    name = "disk.raw" if raw else "disk.qcow2"
    instance = state / target
    work = instance / name
    if instance.is_symlink() or src.is_relative_to(instance.resolve()):
        raise ValueError("keep the pristine image outside the writable guest directory")
    info = {"sha256": digest, "bytes": size}
    if not raw:
        info["backing"] = str(src)
    if instance.exists():
        if json.loads((instance / "source.json").read_text()) != info:
            raise ValueError("existing disk uses a different base. Select a new work directory")
        if work.is_symlink() or not work.is_file() or work.samefile(src):
            raise ValueError("invalid working disk or alias of pristine image")
        if raw:
            if work.stat().st_size != size or ebbr_image.detect_image_format(work) != "raw":
                raise ValueError("persistent raw disk size or format changed")
        else:
            data = subprocess.check_output(["qemu-img", "info", "-f", "qcow2", "--output=json",
                                            work], text=True)
            meta = json.loads(data)
            if meta.get("backing-filename") != str(src) or meta["virtual-size"] != size:
                raise ValueError("persistent overlay has a different backing file or size")
        return work
    state.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=state) as tmp:
        new = Path(tmp) / "new"
        new.mkdir()
        disk = new / name
        if raw:
            subprocess.run(["qemu-img", "convert", "-f", fmt, "-O", "raw", src, disk], check=True)
            subprocess.run(["qemu-img", "compare", "-f", fmt, "-F", "raw", src, disk], check=True)
        else:
            subprocess.run(["qemu-img", "create", "-q", "-f", "qcow2", "-F", fmt, "-b", src,
                            disk], check=True)
        ebbr_image.checked_digest(src, digest)
        (new / "source.json").write_text(json.dumps(info, indent=2) + "\n")
        new.rename(instance)
    return work
