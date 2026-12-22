PWD_DIR=$(abspath .)
RAPTOR_HOME ?= $(abspath ..)
KERNEL_VERSION = $(patsubst v%,%,$(LINUX_BUILD_VERSION))
.DEFAULT_GOAL := help
NPROC := $(shell nproc 2>/dev/null || getconf _NPROCESSORS_ONLN 2>/dev/null || sysctl -n hw.ncpu 2>/dev/null || echo 4)

# ==============================================================================
# Pre-built Linux kernel variables (single source of truth: linux/vars.mk)
# ==============================================================================
include $(PWD_DIR)/vars.mk

.PHONY: help download-rv32 download-rv64 download-rv32gc download-rv64gc
.PHONY: download-rv32gc-fpga download-gc download download-all all build_linux make_initramfs
.PHONY: build_init install_initramfs check-opensbi-llvm-deps opensbi opensbi-rv32 opensbi-rv64
.PHONY: opensbi-gnu opensbi-gnu-rv32 opensbi-gnu-rv64
.PHONY: opensbi-with-kernel opensbi-clean opensbi-rv32gc-payload opensbi-rv64gc-payload
.PHONY: print-rv32-payload print-rv64-payload
.PHONY: print-opensbi-payload print-rv64gc-release-payload clean force-opensbi-config-check

# Command-line ISA/image/FDT changes are tracked by .raptor-build-config, but
# make cannot see those values in ordinary prerequisite timestamps.  Always
# enter the GC payload recipes so prepare_opensbi_build can validate the stamp;
# the nested OpenSBI build remains incremental when the stamp is unchanged.
force-opensbi-config-check:

help: ## Show this help message
	@echo "Usage: make <target> [VAR=value ...]"
	@awk '\
		BEGIN { state=0; pending=""; first_target=1 } \
		/^# =+$$/ { \
			if (state==0) state=1; \
			else if (state==2) { pending=section; state=0 } \
			else state=0; next } \
		state==1 && /^# .+/ { section=substr($$0,3); state=2; next } \
		{ if (state==1) state=0 } \
		/^[a-zA-Z0-9_-]+:.*## / { \
			if (pending!="") { printf "\n%s:\n", pending; pending="" } \
			else if (first_target) printf "\nTargets:\n"; \
			first_target=0; \
			target=$$0; sub(/:.*/, "", target); \
			desc=$$0; sub(/.*## /, "", desc); \
			printf "  %-20s %s\n", target, desc }' $(MAKEFILE_LIST)

# ==============================================================================
# Pre-built download targets
# ==============================================================================

define download_release_asset
	@mkdir -p $(LINUX_BUILD_DIR)
	@set -eu; \
	archive="$(LINUX_BUILD_DIR)/$(1).tar.gz"; \
	if ! printf '%s  %s\n' "$(2)" "$$archive" | sha256sum --check --status 2>/dev/null; then \
		echo "Downloading $(1).tar.gz from $(LINUX_BUILD_RELEASE)"; \
		curl --fail --location --retry 3 \
			--output "$$archive.part" "$(LINUX_BUILD_URL)/$(1).tar.gz"; \
		printf '%s  %s\n' "$(2)" "$$archive.part" | sha256sum --check -; \
		mv -f "$$archive.part" "$$archive"; \
	else \
		echo "Using verified release archive $$archive"; \
	fi; \
	tar -xzf "$$archive" -C "$(LINUX_BUILD_DIR)"
endef

$(LINUX_RV32_DIR)/fw_payload.bin:
	$(call download_release_asset,$(LINUX_RV32_NAME),$(LINUX_RV32_SHA256))
	@test -f $@
	@echo "RV32 Linux build extracted to $(LINUX_RV32_DIR)"

$(LINUX_RV64_DIR)/fw_payload.bin:
	$(call download_release_asset,$(LINUX_RV64_NAME),$(LINUX_RV64_SHA256))
	@test -f $@
	@echo "RV64 Linux build extracted to $(LINUX_RV64_DIR)"

$(LINUX_RV32GC_IMAGE):
	$(call download_release_asset,$(LINUX_RV32GC_NAME),$(LINUX_RV32GC_SHA256))
	@test -f $@
	@echo "RV32GC Buildroot image extracted to $(LINUX_RV32GC_DIST_DIR)"

$(LINUX_RV64GC_IMAGE):
	$(call download_release_asset,$(LINUX_RV64GC_NAME),$(LINUX_RV64GC_SHA256))
	@test -f $@
	@echo "RV64GC Buildroot image extracted to $(LINUX_RV64GC_DIST_DIR)"

$(LINUX_RV32GC_FPGA_PAYLOAD):
	$(call download_release_asset,$(LINUX_RV32GC_FPGA_NAME),$(LINUX_RV32GC_FPGA_SHA256))
	@test -f $@
	@echo "Complete RV32GC FPGA payload extracted to $(LINUX_RV32GC_FPGA_DIST_DIR)"

download-rv32: $(LINUX_RV32_DIR)/fw_payload.bin ## Download pre-built Linux (RV32)
download-rv64: $(LINUX_RV64_DIR)/fw_payload.bin ## Download pre-built Linux (RV64)
download-rv32gc: $(LINUX_RV32GC_IMAGE) ## Download fast RV32GC Buildroot image for simulation
download-rv64gc: $(LINUX_RV64GC_IMAGE) ## Download fast RV64GC Buildroot image for simulation
download-rv32gc-fpga: $(LINUX_RV32GC_FPGA_PAYLOAD) ## Download complete RV32GC Buildroot payload for FPGA
download-gc: download-rv32gc download-rv64gc ## Download RV32GC + RV64GC simulation images
download: download-rv32 download-rv64 ## Download pre-built Linux (RV32 + RV64)
	@echo "Downloaded Linux $(LINUX_BUILD_VERSION) from $(LINUX_BUILD_RELEASE) for RV32 and RV64"
	@echo "  RV32: $(LINUX_RV32_DIR)/"
	@echo "  RV64: $(LINUX_RV64_DIR)/"
	@cat $(LINUX_RV32_DIR)/README.md

download-all: download download-gc download-rv32gc-fpga download-rv64-alpine download-rv64-debian ## Download all assets
	@echo "All Linux assets are available under $(LINUX_BUILD_DIR)"

# Helper targets for querying paths from other Makefiles (e.g. fpga/litex/Makefile).
print-rv32-payload: ## Print RV32 fw_payload.bin path
	@echo $(LINUX_RV32_PAYLOAD)
print-rv64-payload: ## Print RV64 fw_payload.bin path
	@echo $(LINUX_RV64_PAYLOAD)

print-rv64gc-release-payload: ## Print the shipped RV64GC Buildroot fw_payload.bin path
	@echo $(LINUX_RV64GC_DIST_DIR)/fw_payload.bin

# ==============================================================================
# Build from source
# ==============================================================================

all: ## Show usage information
	echo "PWD: $(PWD_DIR)"
	echo "Kernel Version: $(KERNEL_VERSION)"
	echo "Help: you should make one of the targets to build linux kernel and related files."
	echo "Example: make build_linux make_initramfs build_init install_initramfs opensbi-with-kernel"
	echo "Targets:"
	echo "  - build_linux: Build Linux kernel for RISC-V 32-bit architecture"
	echo "  - make_initramfs: Create a simple initramfs image"
	echo "  - build_init: Build the init process payload"
	echo "  - install_initramfs: Configure Linux kernel to use the created initramfs"
	echo "  - opensbi-with-kernel: Build OpenSBI with the Linux kernel as payload"

linux: ## Download Linux kernel source
	curl -L -o linux-$(KERNEL_VERSION).tar.xz https://cdn.kernel.org/pub/linux/kernel/v6.x/linux-$(KERNEL_VERSION).tar.xz
	tar -xf linux-$(KERNEL_VERSION).tar.xz
	mv linux-$(KERNEL_VERSION) linux
	rm linux-$(KERNEL_VERSION).tar.xz

build_linux: linux ## Build Linux kernel for RISC-V 32-bit
	make -C linux ARCH=riscv -j$(NPROC) defconfig

	cd linux && \
		./scripts/config --enable CONFIG_NONPORTABLE && \
		./scripts/config --disable CONFIG_ARCH_RV64I && \
		./scripts/config --enable CONFIG_ARCH_RV32I && \
		./scripts/config --disable CONFIG_FPU && \
		./scripts/config --disable CONFIG_RISCV_ISA_ZAWRS && \
		./scripts/config --disable CONFIG_RISCV_ISA_ZICBOM && \
		./scripts/config --disable CONFIG_RISCV_ISA_ZICBOZ

	make -C linux ARCH=riscv -j$(NPROC) olddefconfig

	make -C linux ARCH=riscv -j$(NPROC)

make_initramfs: ## Create initramfs image
	mkdir -p initramfs/bin initramfs/dev initramfs/etc initramfs/lib initramfs/lib64 \
		initramfs/mnt/root initramfs/proc initramfs/root/init-linux initramfs/run \
		initramfs/sbin initramfs/sys
	(cd initramfs && \
		[ -e dev/console ] || sudo mknod dev/console c 5 1; \
		[ -e dev/null ] || sudo mknod dev/null c 1 3; \
		[ -e dev/sda ] || sudo mknod dev/sda b 8 0)
	(cd initramfs && find . | cpio -o -H newc | gzip > ../initramfs.cpio.gz)

build_init: ## Build init process payload
	make -C payload init_loop install

install_initramfs: ## Configure kernel to use initramfs
# -> General setup -> Initial RAM filesystem and RAM disk (initramfs/initrd) support
# -> [*] Initramfs source file(s) -> [PATH of initramfs] (e.g. `/home/[username]/initramfs`)
	cd linux && ./scripts/config --set-str CONFIG_INITRAMFS_SOURCE $(PWD_DIR)/initramfs
	make -C linux ARCH=riscv -j$(NPROC) olddefconfig

OPENSBI_SRC_DIR := $(RAPTOR_HOME)/third_party/riscv-software-src/opensbi
OPENSBI_OUT_DIR := $(PWD_DIR)/opensbi
OPENSBI_RV32_BUILD_DIR := $(OPENSBI_OUT_DIR)/build-rv32
OPENSBI_RV64_BUILD_DIR := $(OPENSBI_OUT_DIR)/build-rv64
OPENSBI_RV32GC_BUILD_DIR := $(OPENSBI_OUT_DIR)/build-rv32gc
OPENSBI_RV64GC_BUILD_DIR := $(OPENSBI_OUT_DIR)/build-rv64gc
OPENSBI_RV32_PAYLOAD := $(OPENSBI_RV32_BUILD_DIR)/platform/generic/firmware/fw_payload.bin
OPENSBI_RV64_PAYLOAD := $(OPENSBI_RV64_BUILD_DIR)/platform/generic/firmware/fw_payload.bin
OPENSBI_GC_FDT_ADDR ?= 0x8fff0000
OPENSBI_PAYLOAD := $(OPENSBI_RV32_PAYLOAD)
export OPENSBI_PAYLOAD

# OpenSBI does not track PLATFORM_RISCV_ISA or compiler-mode changes in its
# generated dependencies. Invalidate only the affected output directory when
# either changes, otherwise an old RV32/RV64 capability set can survive.
define prepare_opensbi_build
	@config='$(1)'; stamp='$(2)/.raptor-build-config'; \
	old=$$(cat "$$stamp" 2>/dev/null || true); \
	if [ "$$old" != "$$config" ]; then \
		echo "[opensbi] build config changed; resetting $(2)"; \
		rm -rf "$(2)"; mkdir -p "$(2)"; \
		printf '%s\n' "$$config" > "$$stamp"; \
	fi
endef

$(OPENSBI_SRC_DIR)/Makefile:
	@echo "error: OpenSBI source not found at $(OPENSBI_SRC_DIR); run make setup"; exit 1

OPENSBI_RV32_FLAGS = \
	PLATFORM_RISCV_ISA=$(RAPTOR_RV32_ISA) \
	PLATFORM_RISCV_XLEN=32 PLATFORM=generic O=$(OPENSBI_RV32_BUILD_DIR) -j$(NPROC)

OPENSBI_RV64_FLAGS = \
	PLATFORM_RISCV_ISA=$(RAPTOR_RV64_ISA) \
	PLATFORM_RISCV_XLEN=64 PLATFORM=generic O=$(OPENSBI_RV64_BUILD_DIR) -j$(NPROC)

check-opensbi-llvm-deps: ## Check LLVM tools required by OpenSBI
	@for tool in clang ld.lld llvm-ar llvm-objcopy; do \
		command -v "$$tool" >/dev/null || { \
			echo "error: $$tool not found. See linux/README.md for distro package commands."; \
			exit 1; \
		}; \
	done

opensbi: opensbi-rv32 ## Compatibility alias: build RV32 OpenSBI

opensbi-rv32: check-opensbi-llvm-deps $(OPENSBI_SRC_DIR)/Makefile ## Build RV32 OpenSBI (standalone, Clang/LLVM)
	$(call prepare_opensbi_build,compiler=llvm mode=standalone xlen=32 isa=$(RAPTOR_RV32_ISA),$(OPENSBI_RV32_BUILD_DIR))
	make -C $(OPENSBI_SRC_DIR) LLVM=1 \
		platform-cflags-y="-Wno-gnu-designator -Wno-sometimes-uninitialized" \
		$(OPENSBI_RV32_FLAGS)

opensbi-rv64: check-opensbi-llvm-deps $(OPENSBI_SRC_DIR)/Makefile ## Build RV64 OpenSBI (standalone, Clang/LLVM)
	$(call prepare_opensbi_build,compiler=llvm mode=standalone xlen=64 isa=$(RAPTOR_RV64_ISA),$(OPENSBI_RV64_BUILD_DIR))
	make -C $(OPENSBI_SRC_DIR) LLVM=1 \
		platform-cflags-y="-Wno-gnu-designator -Wno-sometimes-uninitialized" \
		$(OPENSBI_RV64_FLAGS)

opensbi-gnu: opensbi-gnu-rv32 ## Compatibility alias: build RV32 OpenSBI with GNU

opensbi-gnu-rv32: $(OPENSBI_SRC_DIR)/Makefile ## Build RV32 OpenSBI (GNU toolchain)
	$(call prepare_opensbi_build,compiler=gnu mode=standalone xlen=32 isa=$(RAPTOR_RV32_ISA),$(OPENSBI_RV32_BUILD_DIR))
	make -C $(OPENSBI_SRC_DIR) CROSS_COMPILE=riscv64-linux-gnu- \
		$(OPENSBI_RV32_FLAGS)

opensbi-gnu-rv64: $(OPENSBI_SRC_DIR)/Makefile ## Build RV64 OpenSBI (GNU toolchain)
	$(call prepare_opensbi_build,compiler=gnu mode=standalone xlen=64 isa=$(RAPTOR_RV64_ISA),$(OPENSBI_RV64_BUILD_DIR))
	make -C $(OPENSBI_SRC_DIR) CROSS_COMPILE=riscv64-linux-gnu- \
		$(OPENSBI_RV64_FLAGS)

opensbi-with-kernel: $(OPENSBI_SRC_DIR)/Makefile ## Build OpenSBI with Linux kernel as payload
	$(call prepare_opensbi_build,compiler=gnu mode=payload xlen=32 isa=$(RAPTOR_RV32_ISA),$(OPENSBI_RV32_BUILD_DIR))
	make -C $(OPENSBI_SRC_DIR) CROSS_COMPILE=riscv64-linux-gnu- \
		FW_PAYLOAD_PATH=$(PWD_DIR)/linux/arch/riscv/boot/Image \
		$(OPENSBI_RV32_FLAGS)

# Keep the simulator-specific FDT layout when re-wrapping the release Image.
# v6.18.50 already fixes the old release overlap with a +63 MiB offset;
# these payloads retain the FDT at the top of the simulated 256 MiB DRAM.
_gc_payloads := $(LINUX_RV32GC_SIM_PAYLOAD) $(LINUX_RV64GC_SIM_PAYLOAD)
_gc_config = force-opensbi-config-check $(OPENSBI_SRC_DIR)/Makefile $(PWD_DIR)/Makefile $(PWD_DIR)/vars.mk
$(LINUX_RV32GC_SIM_PAYLOAD): private _gc_bits := 32
$(LINUX_RV64GC_SIM_PAYLOAD): private _gc_bits := 64
$(LINUX_RV32GC_SIM_PAYLOAD): $(LINUX_RV32GC_IMAGE)
$(LINUX_RV64GC_SIM_PAYLOAD): $(LINUX_RV64GC_IMAGE)
_gc_isa = rv$(_gc_bits)imafdc_zicntr_zicsr_zifencei
_gc_dir = $(OPENSBI_RV$(_gc_bits)GC_BUILD_DIR)
_gc_image = $(LINUX_RV$(_gc_bits)GC_IMAGE)
_gc_stamp = compiler=gnu mode=gc-payload xlen=$(_gc_bits) isa=$(_gc_isa) \
	fdt=$(OPENSBI_GC_FDT_ADDR) image=$(_gc_image)
$(_gc_payloads): $(_gc_config)
	$(call prepare_opensbi_build,$(_gc_stamp),$(_gc_dir))
	make -C $(OPENSBI_SRC_DIR) CROSS_COMPILE=riscv64-linux-gnu- \
		PLATFORM_RISCV_ISA=$(_gc_isa) \
		PLATFORM_RISCV_XLEN=$(_gc_bits) PLATFORM=generic O=$(_gc_dir) \
		FW_PAYLOAD_PATH=$(_gc_image) FW_PAYLOAD_FDT_ADDR=$(OPENSBI_GC_FDT_ADDR) -j$(NPROC)

opensbi-rv32gc-payload: $(LINUX_RV32GC_SIM_PAYLOAD) ## Re-wrap RV32GC Linux with a non-overlapping FDT address

opensbi-rv64gc-payload: $(LINUX_RV64GC_SIM_PAYLOAD) ## Re-wrap RV64GC Linux with a non-overlapping FDT address

opensbi-clean: ## Clean OpenSBI build artifacts
	rm -rf $(OPENSBI_RV32_BUILD_DIR) $(OPENSBI_RV64_BUILD_DIR) \
		$(OPENSBI_RV32GC_BUILD_DIR) $(OPENSBI_RV64GC_BUILD_DIR)

print-opensbi-payload: ## Print OpenSBI fw_payload.bin path
	@echo $(OPENSBI_PAYLOAD)

clean: ## Clean all build artifacts
	rm -rf linux initramfs initramfs.cpio.gz opensbi payload/build

.PHONY: download-rv64-alpine
download-rv64-alpine: $(LINUX_RV64_ALPINE_DIR)/manifest.json ## Download RV64 alpine disk package for netboot
$(LINUX_RV64_ALPINE_DIR)/manifest.json:
	$(call download_release_asset,$(LINUX_RV64_ALPINE_NAME),$(LINUX_RV64_ALPINE_SHA256))
	@test -f $@

.PHONY: download-rv64-debian
download-rv64-debian: $(LINUX_RV64_DEBIAN_DIR)/manifest.json ## Download RV64 debian disk package for netboot
$(LINUX_RV64_DEBIAN_DIR)/manifest.json:
	$(call download_release_asset,$(LINUX_RV64_DEBIAN_NAME),$(LINUX_RV64_DEBIAN_SHA256))
	@test -f $@

# Project-owned builds. sim and NEMU share a 256 MiB, embedded-rootfs payload;
# FPGA uses an external rootfs and an exact board DTB supplied by netboot.
LINUX_PYTHON ?= python3
LINUX_CROSS ?= riscv64-linux-gnu-
LINUX_DISTRO ?= $(if $(filter 32,$(_linux_bits)),buildroot,alpine)
LINUX_OUTPUT ?= $(LINUX_BUILD_DIR)/raptor/$(LINUX_BUILD_VERSION)/rv$(_linux_bits)-$(LINUX_DISTRO)-$(_linux_profile)
_linux_dist_dir = $(LINUX_BUILD_DIR)/linux-riscv-qemu-rv64-$(LINUX_DISTRO)-$(LINUX_BUILD_VERSION)
_linux_buildroot = $(filter buildroot,$(LINUX_DISTRO))
LINUX_PACKAGE ?= $(if $(_linux_buildroot),$(LINUX_RV$(_linux_bits)GC_DIST_DIR),$(_linux_dist_dir))
_linux_download = $(if $(_linux_buildroot),download-rv$(_linux_bits)gc,download-rv64-$(LINUX_DISTRO))
_linux_package_override = $(filter command line environment,$(origin LINUX_PACKAGE))
_linux_build_targets := build-rv32-sim build-rv64-sim build-rv32-fpga build-rv64-fpga
.PHONY: $(_linux_build_targets) run-rv32-sim run-rv64-sim run-rv32-nemu run-rv64-nemu
build-rv32-sim build-rv32-fpga run-rv32-sim run-rv32-nemu: _linux_bits := 32
build-rv64-sim build-rv64-fpga run-rv64-sim run-rv64-nemu: _linux_bits := 64
build-rv32-sim build-rv64-sim run-rv32-sim run-rv64-sim run-rv32-nemu run-rv64-nemu: _linux_profile := sim
build-rv32-fpga build-rv64-fpga: _linux_profile := fpga
build-rv32-sim: ## Build RV32 Buildroot payload for sim and NEMU (256 MiB)
build-rv64-sim: ## Build RV64 Alpine payload for sim and NEMU (LINUX_DISTRO=debian/buildroot optional)
build-rv32-fpga: ## Build RV32 kernel and RAM rootfs with LiteX Ethernet/SD drivers
build-rv64-fpga: ## Build RV64 Alpine kernel and RAM rootfs for LiteX netboot
$(_linux_build_targets):
	@test "$(_linux_bits)" = 64 -o "$(LINUX_DISTRO)" = buildroot || { echo 'Alpine/Debian require RV64'; exit 1; }
	$(if $(_linux_package_override),@test -f "$(LINUX_PACKAGE)/manifest.json",$(MAKE) $(_linux_download))
	$(LINUX_PYTHON) $(LINUX_HOME)/build_linux.py --package "$(LINUX_PACKAGE)" \
		--xlen $(_linux_bits) --distro $(LINUX_DISTRO) --profile $(_linux_profile) \
		--output "$(LINUX_OUTPUT)" --cross "$(LINUX_CROSS)"

run-rv32-sim run-rv32-nemu: build-rv32-sim
run-rv64-sim run-rv64-nemu: build-rv64-sim
run-rv32-sim run-rv64-sim: ## Build and boot on RTL sim using existing GC configuration targets
	$(MAKE) -C $(RAPTOR_HOME) linux-boot-rv$(_linux_bits)gc \
		LINUX_RV$(_linux_bits)GC_PAYLOAD="$(LINUX_OUTPUT)/fw_payload.bin"
run-rv32-nemu run-rv64-nemu: ## Build and boot on NEMU using existing GC configuration targets
	$(MAKE) -C $(RAPTOR_HOME) linux-boot-nemu$(_linux_bits)gc \
		LINUX_RV$(_linux_bits)GC_PAYLOAD="$(LINUX_OUTPUT)/fw_payload.bin"

DISTRO_HARTS ?= 1
DISTRO_BOOT ?= $(if $(filter 1,$(DISTRO_HARTS)),debian,alpine)
DISTRO_NEMU_BACKEND ?= rr
DISTRO_NEMU_CLOCK_DIV ?= 16
_distro_smp_tag = $(if $(filter 1,$(DISTRO_HARTS)),,-smp$(DISTRO_HARTS))
_distro_thr_tag = $(if $(filter threaded,$(DISTRO_NEMU_BACKEND)),-threaded,)
DISTRO_WORK ?= $(LINUX_BUILD_DIR)/distro-boot$(_distro_smp_tag)$(_distro_thr_tag)
DISTRO_KERNEL ?=
_distro_kernel_arg = $(if $(strip $(DISTRO_KERNEL)),--kernel-artifacts "$(DISTRO_KERNEL)",)
DISTRO_ENGINE ?= nemu
DISTRO_SIM_PRESET ?= auto
DISTRO_SIM_MILESTONE ?= Run /sbin/init as init process
DISTRO_TIMEOUT ?= 3600
SIM_DISTRO_TIMEOUT ?= $(if $(filter command line,$(origin DISTRO_TIMEOUT)),$(DISTRO_TIMEOUT),10800)
SMP_HARTS ?= 2
.PHONY: nemu-distro-download nemu-distro-prepare nemu-distro-check nemu-distro-run \
	distro-download distro-prepare distro-check distro-run \
	sim-distro-smoke sim-distro-check sim-distro-run \
	smp-prepare smp-check smp-run sim-smp-smoke sim-smp-check sim-smp-run
nemu-distro-download: ## Download/check pinned Debian, Alpine, or Ubuntu image
	$(LINUX_PYTHON) $(LINUX_HOME)/distro_boot.py download --distro $(DISTRO_BOOT)
nemu-distro-prepare: ## Prepare official root disk, firmware, and private NEMU build
	$(LINUX_PYTHON) $(LINUX_HOME)/distro_boot.py prepare --distro $(DISTRO_BOOT) \
		--work "$(DISTRO_WORK)" $(_distro_kernel_arg) --harts $(DISTRO_HARTS) \
		--nemu-backend $(DISTRO_NEMU_BACKEND) --nemu-clock-div $(DISTRO_NEMU_CLOCK_DIV)
nemu-distro-check: ## Verify multi-user boot on NEMU, RTL sim, or QEMU (DISTRO_ENGINE=nemu/sim/qemu)
	$(LINUX_PYTHON) $(LINUX_HOME)/distro_boot.py check --distro $(DISTRO_BOOT) \
		--work "$(DISTRO_WORK)" --engine $(DISTRO_ENGINE) --sim-preset $(DISTRO_SIM_PRESET) \
		--timeout $(DISTRO_TIMEOUT) --nemu-backend $(DISTRO_NEMU_BACKEND) \
		--nemu-clock-div $(DISTRO_NEMU_CLOCK_DIV)
nemu-distro-run: ## Interactive official distro serial console on NEMU, RTL sim, or QEMU
	$(LINUX_PYTHON) $(LINUX_HOME)/distro_boot.py run --distro $(DISTRO_BOOT) \
		--work "$(DISTRO_WORK)" --engine $(DISTRO_ENGINE) --sim-preset $(DISTRO_SIM_PRESET) \
		--nemu-backend $(DISTRO_NEMU_BACKEND) --nemu-clock-div $(DISTRO_NEMU_CLOCK_DIV)
distro-download: nemu-distro-download
distro-prepare: nemu-distro-prepare
distro-check: nemu-distro-check
distro-run: nemu-distro-run
sim-distro-smoke: ## Boot official Debian/Alpine/Ubuntu on RTL sim to /sbin/init rootfs handoff
	$(LINUX_PYTHON) $(LINUX_HOME)/distro_boot.py check --distro $(DISTRO_BOOT) \
		--work "$(DISTRO_WORK)" --engine sim --sim-preset $(DISTRO_SIM_PRESET) \
		--sim-milestone "$(DISTRO_SIM_MILESTONE)" --timeout $(SIM_DISTRO_TIMEOUT)
sim-distro-check: ## Verify official Debian/Alpine/Ubuntu full boot on Verilator RTL sim
	$(MAKE) nemu-distro-check DISTRO_ENGINE=sim
sim-distro-run: ## Interactive official Debian/Alpine/Ubuntu serial console on Verilator RTL sim
	$(MAKE) nemu-distro-run DISTRO_ENGINE=sim
smp-prepare: ## Prepare multi-hart Alpine Linux SMP disk, DTB, and NEMU (SMP_HARTS=2..16)
	$(MAKE) distro-prepare DISTRO_BOOT=alpine DISTRO_HARTS=$(SMP_HARTS)
smp-check: ## Verify multi-hart Alpine Linux SMP boot and raptor-smp-check (nemu/sim/qemu)
	$(MAKE) distro-check DISTRO_BOOT=alpine DISTRO_HARTS=$(SMP_HARTS)
smp-run: ## Interactive multi-hart Alpine Linux SMP console (DISTRO_ENGINE=nemu/sim/qemu)
	$(MAKE) distro-run DISTRO_BOOT=alpine DISTRO_HARTS=$(SMP_HARTS)
sim-smp-smoke: ## Fast multi-hart Alpine Linux SMP boot on Verilator RTL sim to OpenRC/init
	$(MAKE) sim-distro-smoke DISTRO_BOOT=alpine DISTRO_HARTS=$(SMP_HARTS)
sim-smp-check: ## Full multi-hart Alpine Linux SMP acceptance on Verilator RTL sim
	$(MAKE) sim-distro-check DISTRO_BOOT=alpine DISTRO_HARTS=$(SMP_HARTS)
sim-smp-run: ## Interactive multi-hart Alpine Linux SMP console on Verilator RTL sim
	$(MAKE) sim-distro-run DISTRO_BOOT=alpine DISTRO_HARTS=$(SMP_HARTS)

# ==============================================================================
# Stock RV64 EBBR firmware and Ubuntu disks
# ==============================================================================
EBBR_TOOL := $(LINUX_PYTHON) $(LINUX_HOME)/uboot_efi.py
EBBR_DIR ?= $(PWD_DIR)/build/ebbr
EBBR_UPSTREAM ?= $(PWD_DIR)/build/ebbr-upstream
EBBR_FW ?= $(EBBR_UPSTREAM)/fw_dynamic.bin
EBBR_UBOOT ?= $(EBBR_UPSTREAM)/u-boot.bin
EBBR_MIRROR ?= https://archive.ubuntu.com/ubuntu
EBBR_DTS ?= $(LINUX_HOME)/dts/raptor-rva23-uefi.dts
EBBR_CIDATA ?= $(PWD_DIR)/build/ebbr-seed/cidata.img
EBBR_CROSS ?= riscv64-unknown-elf-
EBBR_FLASH_HEADER ?= 0
EBBR_SMP ?= 0
EBBR_CPU ?= rva23s64
EBBR_TIMEOUT ?= 600
EBBR_NETBOOT_DIR ?= $(PWD_DIR)/build/ebbr-tftp
EBBR_NETBOOT_MODE ?= initrd
EBBR_NFS_SERVER ?= 192.168.50.1
EBBR_NFS_ROOT ?= /srv/nfs/raptor
EBBR_TFTP_HOST ?= 0.0.0.0
EBBR_TFTP_PORT ?= 69
_ebbr_fw_args = --firmware "$(EBBR_FW)" --uboot "$(EBBR_UBOOT)" \
	$(if $(EBBR_OPENSBI_SHA256),--opensbi-sha256 "$(EBBR_OPENSBI_SHA256)") \
	$(if $(EBBR_UBOOT_SHA256),--uboot-sha256 "$(EBBR_UBOOT_SHA256)")
_ebbr_rom_args = --cross "$(EBBR_CROSS)" --flash-header "$(EBBR_FLASH_HEADER)" \
	$(if $(filter 1 true yes,$(EBBR_SMP)),--smp)

.PHONY: ebbr-bootrom ebbr-dtb ebbr-cidata ebbr-fetch ebbr-verify-upstream prepare-ebbr \
	verify-image jtag-load-script boot-qemu-ebbr boot-fpga-ebbr ebbr-test \
	ebbr-netboot-prepare ebbr-tftp-serve boot-qemu-netboot

ebbr-bootrom: ## Build the reset ROM, RV64 readmemh file and OpenSBI dynamic info
	$(EBBR_TOOL) ebbr-bootrom -o "$(EBBR_DIR)" $(_ebbr_rom_args)

ebbr-dtb: ## Compile all static EBBR hardware trees (single-hart and SMP2)
	@mkdir -p "$(EBBR_DIR)"
	@set -e; for board in raptor-rva23-uefi raptor-ku15p-ebbr raptor-ku15p-ebbr-smp2 \
			raptor-ku5p-ebbr; do \
		dtc -I dts -O dtb -o "$(EBBR_DIR)/$$board.dtb" "$(LINUX_HOME)/dts/$$board.dts"; done

ebbr-cidata: $(EBBR_CIDATA) ## Build the reproducible FAT NoCloud seed
$(PWD_DIR)/build/ebbr-seed/cidata.img: $(LINUX_HOME)/uboot_efi.py \
		$(LINUX_HOME)/ebbr_cidata.py $(LINUX_HOME)/ebbr_image.py
	$(EBBR_TOOL) cidata --format fat16 --report-boot --no-serial-autologin -o "$@"

ebbr-fetch: ## Fetch pinned OpenSBI and S-mode U-Boot binaries and check SHA-256
	$(EBBR_TOOL) fetch-upstream --mirror "$(EBBR_MIRROR)" -o "$(EBBR_UPSTREAM)"
$(EBBR_UPSTREAM)/fw_dynamic.bin $(EBBR_UPSTREAM)/u-boot.bin &:
	$(EBBR_TOOL) fetch-upstream --mirror "$(EBBR_MIRROR)" -o "$(EBBR_UPSTREAM)"

ebbr-verify-upstream: $(EBBR_FW) $(EBBR_UBOOT) ## Verify the selected firmware binaries
	$(EBBR_TOOL) verify-upstream $(_ebbr_fw_args)

prepare-ebbr: $(EBBR_FW) $(EBBR_UBOOT) $(EBBR_CIDATA) ## Assemble the FPGA boot bundle
	$(EBBR_TOOL) prepare-ebbr -o "$(EBBR_DIR)" $(_ebbr_fw_args) $(_ebbr_rom_args) \
		--dts "$(EBBR_DTS)" --cidata "$(EBBR_CIDATA)"

verify-image: ## Verify an official EBBR_IMAGE without writing it
	@test -f "$(EBBR_IMAGE)" || { echo 'Set EBBR_IMAGE to the Ubuntu disk image'; exit 1; }
	$(EBBR_TOOL) verify-image "$(EBBR_IMAGE)" \
		$(if $(EBBR_IMAGE_SHA256),--sha256 "$(EBBR_IMAGE_SHA256)")

jtag-load-script: prepare-ebbr ## Generate load.tcl for the board OpenOCD target
	$(EBBR_TOOL) jtag-load-script --bundle "$(EBBR_DIR)"

boot-fpga-ebbr: jtag-load-script ## Boot the prepared firmware over JTAG SBA
	@test -f "$(OPENOCD_CFG)" || { echo 'Set OPENOCD_CFG to the board target config'; exit 1; }
	openocd -f "$(OPENOCD_CFG)" -f "$(EBBR_DIR)/load.tcl"

boot-qemu-ebbr: prepare-ebbr ## Boot the stock disk in a QEMU snapshot and test NoCloud
	@test -f "$(EBBR_IMAGE)" || { echo 'Set EBBR_IMAGE to the Ubuntu disk image'; exit 1; }
	$(EBBR_TOOL) boot-qemu-ebbr --bundle "$(EBBR_DIR)" --disk "$(EBBR_IMAGE)" \
		--cpu "$(EBBR_CPU)" --timeout "$(EBBR_TIMEOUT)"

ebbr-netboot-prepare: ## Stage stock U-Boot TFTP/PXE netboot root (boot.scr.uimg + Image)
	@test -f "$(EBBR_KERNEL)" || { echo 'Set EBBR_KERNEL to the Linux Image path'; exit 1; }
	$(EBBR_TOOL) pxe-prepare -o "$(EBBR_NETBOOT_DIR)" --kernel "$(EBBR_KERNEL)" \
		$(if $(EBBR_INITRD),--initrd "$(EBBR_INITRD)") \
		--root-mode "$(EBBR_NETBOOT_MODE)" \
		--nfs-server "$(EBBR_NFS_SERVER)" --nfs-root "$(EBBR_NFS_ROOT)" \
		$(if $(EBBR_BOOTARGS),--bootargs "$(EBBR_BOOTARGS)")

ebbr-tftp-serve: ## Serve the prepared U-Boot netboot root over RFC 2348 TFTP
	$(EBBR_TOOL) tftp-serve --root "$(EBBR_NETBOOT_DIR)" \
		--host "$(EBBR_TFTP_HOST)" --port "$(EBBR_TFTP_PORT)"

boot-qemu-netboot: prepare-ebbr ## Run ebbr_bootrom -> OpenSBI -> U-Boot TFTP netboot in QEMU
	$(EBBR_TOOL) boot-qemu-netboot --bundle "$(EBBR_DIR)" --tftp-root "$(EBBR_NETBOOT_DIR)" \
		--smp "$(if $(filter 1 true yes,$(EBBR_SMP)),2,1)" \
		$(if $(EBBR_DISK),--disk "$(EBBR_DISK)") \
		$(if $(EBBR_LOG),--log "$(EBBR_LOG)") --timeout "$(EBBR_TIMEOUT)"

ebbr-test: ## Run the EBBR unit tests, including RV64 handoff tests when QEMU is installed
	cd "$(LINUX_HOME)/.." && $(LINUX_PYTHON) -m unittest linux/test_uboot_efi.py

include $(PWD_DIR)/ubuntu-ebbr.mk
ubuntu_image_tool = $(LINUX_PYTHON) "$(RAPTOR_HOME)/tools/qemu_io_bridge/os_image_boot.py" ubuntu-ebbr
.PHONY: ubuntu-ebbr-fetch ubuntu-ebbr-boot
ubuntu-ebbr-fetch: ## Fetch and verify a signed Ubuntu RISC-V cloud disk
	$(ubuntu_image_tool) fetch $(ubuntu_image_args)

ubuntu-ebbr-boot: ## Boot stock Ubuntu in QEMU with persistent CoW storage and localhost SSH
	$(ubuntu_image_tool) qemu $(ubuntu_image_args) --ssh-port "$(UBUNTU_SSH_PORT)" --cpu "$(EBBR_CPU)"
