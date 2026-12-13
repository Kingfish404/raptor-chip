"""Kernel configuration, reproducible building, and board hardware resolution."""
import inspect
import json
from pathlib import Path
import re
import shutil
import struct
import subprocess
import sys
import tarfile


def kernel_nic(args):
    import distro

    if getattr(args, "virtio_net", 1) or getattr(args, "qemu_bridge", 0):
        return "virtio_net"
    return distro.network_profile({})["driver"]


def kernel_inputs(args):
    import distro

    driver = distro.kernel_nic(args)
    files = ["distro.config"]
    builder_fns = (kernel_nic, kernel_inputs, configure_kernel, install_kernel_driver, kernel)
    return {
        "kernel": json.loads((distro.COMMON / "linux/kernel-source.json").read_text()),
        "nic": driver,
        "driver": {name: distro.sha(distro.COMMON / "linux" / name) for name in files},
        "compiler": subprocess.check_output([args.cross + "gcc", "--version"], text=True),
        "opensbi": distro.opensbi_fingerprint(),
        "builder": distro.digest(
            [inspect.getsource(fn) for fn in builder_fns]
            + [distro.sha(distro.REPO / "linux/build_linux.py")]
        ),
        "base_config": "upstream riscv defconfig",
    }


def configure_kernel(tree, obj, args):
    import distro

    make = [
        "make", "-C", tree, "O=" + str(obj), "ARCH=riscv", "CROSS_COMPILE=" + args.cross,
        "KBUILD_BUILD_USER=raptor", "KBUILD_BUILD_HOST=raptor-fpga",
        "KBUILD_BUILD_TIMESTAMP=1970-01-01 00:00:00 +0000", "KBUILD_BUILD_VERSION=1",
    ]
    distro.run(make + ["defconfig"])
    command = [tree / "scripts/config", "--file", obj / ".config"]
    driver = distro.kernel_nic(args)
    private_nics = {"RAPTOR_ETH": "raptor", "LITEX_LITEETH": "liteeth"}
    for line in (distro.COMMON / "linux/distro.config").read_text().splitlines():
        setting = re.fullmatch(r"CONFIG_(\w+)=(.*)", line)
        disabled = re.fullmatch(r"# CONFIG_(\w+) is not set", line)
        if setting:
            name, value = setting.groups()
            if name in private_nics and driver != private_nics[name]:
                continue
            if value == "y":
                command += ["-e", name]
            elif value.startswith('"'):
                command += ["--set-str", name, json.loads(value)]
            else:
                command += ["--set-val", name, value]
        elif disabled:
            command += ["-d", disabled[1]]
    distro.run(command)
    distro.run(make + ["olddefconfig"])
    config = (obj / ".config").read_text()
    required_builtins = (
        "64BIT", "FPU", "RISCV_SBI", "RISCV_ISA_V", "RISCV_ISA_V_DEFAULT_ENABLE",
        "RISCV_ISA_SUPM", "RISCV_ISA_SVNAPOT", "RISCV_ISA_SVPBMT", "RISCV_ISA_ZAWRS",
        "RISCV_ISA_ZICBOM", "RISCV_ISA_ZICBOP", "RISCV_ISA_ZICBOZ", "KVM",
        "VIRTIO_MMIO", "VIRTIO_BLK", "VIRTIO_NET", "EXT4_FS",
        "PCI", "PCI_HOST_GENERIC", "NVME_CORE", "BLK_DEV_NVME",
        "MMC", "MMC_BLOCK", "MMC_SDHCI", "MMC_SDHCI_PLTFM",
        "MMC_SDHCI_OF_ARASAN", "MMC_SDHCI_PCI",
        "NFS_FS", "NFS_V3", "ROOT_NFS", "IP_PNP", "IP_PNP_DHCP", "SERIAL_8250",
        "SERIAL_8250_CONSOLE", "SERIAL_OF_PLATFORM", "DEVTMPFS", "CGROUPS", "FUTEX",
        "TMPFS", "BINFMT_ELF", "BINFMT_SCRIPT", "TTY", "UNIX98_PTYS",
        "OVERLAY_FS", "SQUASHFS", "SQUASHFS_LZ4", "MTD", "MTD_BLOCK", "MTD_PHRAM",
        "BLK_DEV_INITRD", "POWER_RESET_SYSCON_POWEROFF",
    )
    for name in required_builtins:
        distro.require(f"CONFIG_{name}=y\n" in config, "resolved kernel lacks built-in " + name)
    for name, nic in private_nics.items():
        if nic == driver:
            distro.require(
                f"CONFIG_{name}=y\n" in config,
                "resolved kernel lacks built-in " + name,
            )
    for name in ("VT", "BLK_DEV_LOOP"):
        distro.require(
            f"CONFIG_{name}=y\n" not in config,
            "serial/NFS kernel unexpectedly enables " + name,
        )
    distro.require(
        'CONFIG_INITRAMFS_SOURCE=""\n' in config and "CONFIG_CMDLINE_FORCE=y\n" not in config,
        "NFS boot requires empty initramfs and DT-provided command line",
    )
    return make


def install_kernel_driver(tree, driver):
    # Mainline VirtIO-Net (CONFIG_VIRTIO_NET) and LiteEth (CONFIG_LITEX_LITEETH)
    # require no out-of-tree kernel drivers or patches.
    _ = (tree, driver)


def kernel(args):
    import distro

    if args.kernel_dir:
        directory = args.kernel_dir.resolve()
        record = distro.verify(directory)
        distro.require(
            record["schema"] in ("raptor-ubuntu-kernel-v1", "raptor-native-ubuntu-kernel-v1"),
            "unknown kernel manifest",
        )
        config = (directory / "kernel.config").read_text()
        driver = distro.kernel_nic(args)
        if driver == "virtio_net":
            # The manifest can wrap a distribution Image and its matching initrd.
            modes = ("y", "m") if getattr(args, "initrd", None) else ("y",)
            required = ["VIRTIO_MMIO", "VIRTIO_NET"]
            if getattr(args, "qemu_bridge", 0):
                required.append("VIRTIO_BLK")
            for option in required:
                distro.require(
                    any(f"CONFIG_{option}={mode}\n" in config for mode in modes),
                    f"prebuilt kernel needs {option} built in or a matching --initrd for modules",
                )
        elif driver == "liteeth":
            distro.require(
                "CONFIG_LITEX_LITEETH=y\n" in config,
                "prebuilt kernel lacks LITEX_LITEETH",
            )
        if getattr(args, "root_device", "nfs") == "squashfs":
            for sqsh_req in ("OVERLAY_FS", "SQUASHFS", "SQUASHFS_LZ4",
                             "MTD", "MTD_BLOCK", "MTD_PHRAM"):
                distro.require(
                    f"CONFIG_{sqsh_req}=y\n" in config,
                    "prebuilt kernel lacks " + sqsh_req,
                )
        return directory
    inputs = distro.kernel_inputs(args)
    key = distro.digest(inputs)[:20]
    directory = args.output / "kernels" / key
    dist_dirs = ("ubuntu", "alpine", "debian")
    candidates = [distro.BOARD / "build" / d / "kernels" / key for d in dist_dirs]
    candidates += [
        p / "build" / d / "kernels" / key
        for p in sorted(distro.COMMON.parent.iterdir()) if p.is_dir()
        for d in dist_dirs
    ]
    for shared in candidates:
        if shared != directory and (shared / "manifest.json").exists():
            if distro.verify(shared)["inputs"] == inputs:
                return shared
    with distro.locked(directory):
        if (directory / "manifest.json").exists():
            distro.require(distro.verify(directory)["inputs"] == inputs, "kernel inputs changed")
            return directory
        source = inputs["kernel"]
        distro.require(
            re.fullmatch(r"\d+\.\d+\.\d+", source["version"]),
            "invalid kernel version",
        )
        archive = args.kernel_cache / ("linux-" + source["version"] + ".tar.xz")
        if not archive.exists():
            archive.parent.mkdir(parents=True, exist_ok=True)
            partial = archive.with_suffix(".part")
            distro.run([
                "curl", "--fail", "--location", "--retry", "3",
                source["archive_url"], "-o", partial,
            ])
            distro.require(
                distro.sha(partial) == source["sha256"],
                "kernel archive checksum mismatch",
            )
            partial.replace(archive)
        distro.require(
            distro.sha(archive) == source["sha256"],
            "kernel archive checksum mismatch",
        )
        # Interrupted builds reuse only this input-keyed directory.
        tree, obj = directory / ("linux-" + source["version"]), directory / "obj"
        if not (tree / "Makefile").exists():
            with tarfile.open(archive) as bundle:
                bundle.extractall(directory, filter="data")
        distro.install_kernel_driver(tree, inputs["nic"])
        obj.mkdir(exist_ok=True)
        make = distro.configure_kernel(tree, obj, args)
        distro.run(make + ["-j" + str(args.jobs), "Image"])
        shutil.copyfile(obj / "arch/riscv/boot/Image", directory / "Image")
        shutil.copyfile(obj / ".config", directory / "kernel.config")
        header = (directory / "Image").read_bytes()[:64]
        distro.require(
            header[56:60] == b"RSC\x05" and struct.unpack_from("<Q", header, 8)[0] == 0x200000,
            "not an RV64 Linux Image",
        )
        distro.require(
            struct.unpack_from("<Q", header, 16)[0] + 0x200000 < 0x0fff0000,
            "kernel runtime overlaps FDT",
        )
        distro.opensbi(directory / "Image", 64, directory / "fw_payload.bin", args.cross)
        distro.require(
            distro.kernel_inputs(args) == inputs,
            "kernel sources changed during build; retry",
        )
        distro.save(directory / "manifest.json", {
            "schema": "raptor-ubuntu-kernel-v1",
            "inputs": inputs,
            "board_validated": False,
            "files": {
                name: distro.sha(directory / name)
                for name in ("Image", "kernel.config", "fw_payload.bin")
            },
        })
    return directory


def board_directory(args):
    import distro

    req_nharts = getattr(args, "nharts", "auto") or "auto"
    req_vector = getattr(args, "vector", "auto") or "auto"
    if args.board_build:
        directory = args.board_build
    else:
        fpga_build_script = Path(distro.__file__).with_name("fpga_build.py")
        command = [
            sys.executable, fpga_build_script, "--board", distro.BOARD,
            "--xlen", "64", "--memory", "ddr", "--nharts", str(req_nharts),
            "--preset", args.preset, "--clock-mhz", str(args.clock_mhz),
            "--vector", str(req_vector), "--build-root", args.board_build_root,
        ]
        if distro.PROFILE["ubuntu"]["network_driver"] == "liteeth":
            command += ["--cm005-bridge", "1", "--cm005-ethernet", "1"]
        else:
            command += ["--ethernet", "1"]
        command += ["--virtio-net", str(args.virtio_net)]
        if getattr(args, "coherent_dma", None) is not None:
            command += ["--coherent-dma", str(args.coherent_dma)]
        if getattr(args, "qemu_bridge", 0):
            command += ["--qemu-bridge", "1"]
        info = json.loads(
            subprocess.check_output(list(map(str, command + ["info"])), text=True)
        )
        directory = Path(info["output"])
        if not (directory / "manifest.json").exists():
            distro.run(command + ["prepare"])
    manifest = json.loads((directory / "manifest.json").read_text())
    config = manifest["configuration"]
    distro_name = getattr(args, "distro", "ubuntu") or "ubuntu"
    distro.require(
        (config["xlen"], config["memory"]) == (64, "ddr"),
        f"{distro_name} requires RV64 DDR",
    )
    if distro.SOURCES[distro_name].get("isa_profile") == "rva23":
        distro.require(
            config.get("vector") == 1,
            f"{distro_name} RVA23 requires an RVA23/V-enabled preset (for example default)",
        )
    if str(req_vector) != "auto":
        distro.require(
            int(config.get("vector", 0)) == int(req_vector),
            f"board build vector={config.get('vector')} differs from requested {req_vector}",
        )
    if str(req_nharts) != "auto":
        distro.require(
            int(config.get("nharts", 1)) == int(req_nharts),
            f"board build nharts={config.get('nharts', 1)} differs from requested {req_nharts}",
        )
    distro.require(
        (config["preset"], config["clock_mhz"]) == (args.preset, args.clock_mhz),
        f"board build preset/clock differs from the {distro_name} request",
    )
    for name in ("virtio_net", "qemu_bridge", "coherent_dma"):
        requested = getattr(args, name, None)
        if requested is not None:
            distro.require(
                config.get(name, 0) == requested,
                f"board build {name} differs from requested {requested}",
            )
    if distro.PROFILE["ubuntu"]["network_driver"] == "liteeth":
        distro.require(
            config.get("cm005_bridge") == 1 and config.get("cm005_ethernet") == 1,
            "Ubuntu requires the CM005 CPU NIC and A/B forwarding",
        )
    else:
        distro.require(config.get("ethernet") == 1, "Ubuntu requires onboard Ethernet enabled")
    dtb_name = "board.dtb" if "board.dtb" in manifest["artifacts"] else "native.dtb"
    distro.require(
        distro.sha(directory / dtb_name) == manifest["artifacts"][dtb_name],
        "board device tree changed",
    )
    compatible = subprocess.check_output(
        ["fdtget", "-t", "s", str(directory / dtb_name), "/", "compatible"],
        text=True,
    ).strip()
    allowed_compat = {distro.PROFILE["compatible"], distro.PROFILE["compatible"] + "-native"}
    distro.require(compatible in allowed_compat, "board build belongs to another board")
    return directory, manifest
