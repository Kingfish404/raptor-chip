# Chawan TUI Web Browser Demo (RV64 Linux)

Reproducible static RV64 (`lp64d`, musl) cross-build of
[Chawan](https://github.com/sourcehut-mirrors/chawan), a modern terminal web
browser and document pager with HTML5, CSS, Markdown, inline Sixel/Kitty image,
and JavaScript support.

Because every binary (`cha` and all `libexec/chawan/*` protocol/format helpers)
is statically linked against musl + OpenSSL + Brotli + libssh2 + zlib, the same
relocatable staging tree runs unchanged across Alpine, Debian, and Ubuntu RV64
Linux root filesystems on Raptor FPGA boards and QEMU.

## Build

```sh
make -C app/demos/chawan build
make -C app/demos/chawan verify
```

Staged output: `app/build/linux-rv64/demos/chawan/` (`bin/cha`, `bin/mancha`,
`libexec/chawan/...`).

## Install into Distro Rootfs

Install directly into any prepared rootfs:

```sh
make -C app/demos/chawan install ROOTFS=fpga/mlk-cu08-ku15p/build/ubuntu/rootfs
```

When `app/build/linux-rv64/demos/chawan/bin/cha` is present,
`app/lib/install_distro_apps.py` (invoked by `make -C app fpga-ubuntu-install`,
`fpga-debian-install`, and `fpga-alpine-install`) also installs it automatically
into `/opt/raptor/app/demos/chawan` with `cha` and `mancha` symlinked into
`/opt/raptor/bin` and `/usr/local/bin`.

## On-Board Usage

```sh
cha --version
cha -T text/markdown /opt/raptor/app/README.md
cha https://example.org
cha -V
```
