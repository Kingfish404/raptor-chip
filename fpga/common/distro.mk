# Shared RV64 DDR/NFS/DDR4-RAM Linux distribution targets (Ubuntu, Debian, Alpine).
# Included by board.mk. Each board selects its NIC by overriding the relevant
# options on DISTRO_BITSTREAM_TARGETS. Values left empty fall back to board.json.

CIDATA ?= ## Read-only RQIO NoCloud seed image for the second disk
BLK1 ?= ## Writable image for the second RQIO disk
UBUNTU_INITRD ?= ## Matching initramfs for a prebuilt distribution kernel
UBUNTU_OUTPUT ?= $(BOARD_DIR)/build/ubuntu ## Ubuntu kernel, bundle and server state directory
UBUNTU_ROOTFS ?= $(UBUNTU_OUTPUT)/rootfs ## Persistent Ubuntu NFS root filesystem
DEBIAN_OUTPUT ?= $(BOARD_DIR)/build/debian ## Debian kernel, bundle and server state directory
DEBIAN_ROOTFS ?= $(DEBIAN_OUTPUT)/rootfs ## Persistent Debian NFS root filesystem
ALPINE_OUTPUT ?= $(BOARD_DIR)/build/alpine ## Alpine kernel, bundle and server state directory
ALPINE_ROOTFS ?= $(ALPINE_OUTPUT)/rootfs ## Persistent Alpine NFS root filesystem
ALPINE_SMP_OUTPUT ?= $(BOARD_DIR)/build/alpine-smp ## Multi-hart Alpine SMP output directory
SMP_RAPT_CONFIG ?= default-smp2 ## Default multi-hart SMP preset for alpine-smp-* targets
SMP_ROOT_DEVICE ?= squashfs ## Default rootfs mode for alpine-smp-* (squashfs, ramroot, or nfs)
UBUNTU_SERVER ?= 192.168.50.1 ## Host IPv4 address serving NFS and TFTP
UBUNTU_CLIENT ?= 192.168.50.0/24 ## NFS client subnet or a single IPv4/32
UBUNTU_SSH_KEY ?= ## SSH public key installed for root (empty: no key)
DEBIAN_SSH_KEY ?= $(UBUNTU_SSH_KEY) ## SSH public key for Debian root (defaults to UBUNTU_SSH_KEY)
ALPINE_SSH_KEY ?= $(UBUNTU_SSH_KEY) ## SSH public key for Alpine root (defaults to UBUNTU_SSH_KEY)
UBUNTU_CROSS ?= riscv64-linux-gnu- ## Linux toolchain prefix for the kernel
UBUNTU_KERNEL_DIR ?= ## Reuse a verified kernel artifact directory
UBUNTU_BOARD_BUILD ?= $(UBUNTU_NATIVE_BUILD) ## Board build directory to boot (empty: auto)
UBUNTU_TRANSPORT ?= ## Boot transport, tftp or uart (empty: board.json)
UBUNTU_BOOT_IP ?= ## Loader IPv4 address on the server LAN (empty: board.json)
UBUNTU_MAC ?= ## Unicast MAC override for multi-board LAN setups (empty: board.json)
UBUNTU_TFTP_PORT ?= 6969 ## Host TFTP port
UBUNTU_UPLOAD_BAUD ?= 312500 ## RAM loader baud; 115200 uploads directly through the ROM
UBUNTU_ROOT_DEVICE ?= nfs ## Rootfs mode: nfs, ramroot, squashfs, or /dev/vda...
UBUNTU_SYSTEMD_TARGET ?= default ## Systemd target: default or minimal
UBUNTU_HTTP_PROXY ?= ## Optional HTTP/HTTPS proxy URL injected at boot
UBUNTU_APT_MIRROR ?= ## Optional package mirror URL injected at boot
DISTRO_HTTP_PROXY ?= $(UBUNTU_HTTP_PROXY) ## Alias for UBUNTU_HTTP_PROXY
DISTRO_APT_MIRROR ?= $(UBUNTU_APT_MIRROR) ## Alias for UBUNTU_APT_MIRROR
UART_PORT ?= ## Board UART for *-boot, preferably /dev/serial/by-id/...
SUDO ?= sudo ## Command that gives *-rootfs root access
$(foreach v,CIDATA BLK1 UBUNTU_OUTPUT UBUNTU_ROOTFS DEBIAN_OUTPUT DEBIAN_ROOTFS ALPINE_OUTPUT ALPINE_ROOTFS \
	ALPINE_SMP_OUTPUT SMP_RAPT_CONFIG SMP_ROOT_DEVICE \
	UBUNTU_SERVER UBUNTU_CLIENT UBUNTU_SSH_KEY DEBIAN_SSH_KEY ALPINE_SSH_KEY UBUNTU_CROSS \
	UBUNTU_KERNEL_DIR UBUNTU_INITRD UBUNTU_BOARD_BUILD UBUNTU_TRANSPORT UBUNTU_BOOT_IP UBUNTU_MAC \
	UBUNTU_TFTP_PORT UBUNTU_UPLOAD_BAUD UBUNTU_ROOT_DEVICE UBUNTU_SYSTEMD_TARGET \
	UBUNTU_HTTP_PROXY UBUNTU_APT_MIRROR DISTRO_HTTP_PROXY DISTRO_APT_MIRROR UART_PORT SUDO,\
	$(eval $(v) := $(strip ${$(v)})))

define _distro_runner
$(PYTHON) $(COMMON_DIR)/scripts/distro.py --board '$(BOARD_DIR)' --distro '$(1)' \
	--output '$(2)' --rootfs '$(3)' \
	--server '$(UBUNTU_SERVER)' --client '$(UBUNTU_CLIENT)' --cross '$(UBUNTU_CROSS)' \
	--jobs $(JOBS) --preset '$(RAPT_CONFIG)' --nharts '$(NHARTS)' --vector '$(VECTOR)' \
	--clock-mhz $(CLOCK_MHZ) \
	--root-device '$(UBUNTU_ROOT_DEVICE)' --systemd-target '$(UBUNTU_SYSTEMD_TARGET)' \
	--board-build-root '$(BUILD_ROOT)' $(IO_OPTIONS) \
	$(if $(CIDATA),--cidata '$(CIDATA)') $(if $(BLK1),--blk1 '$(BLK1)') \
	$(if $(UBUNTU_KERNEL_DIR),--kernel-dir '$(UBUNTU_KERNEL_DIR)') \
	$(if $(UBUNTU_INITRD),--initrd '$(UBUNTU_INITRD)') \
	$(if $(UBUNTU_BOARD_BUILD),--board-build '$(UBUNTU_BOARD_BUILD)') \
	$(if $(4),--ssh-key '$(4)')
endef

UBUNTU = $(call _distro_runner,ubuntu,$(UBUNTU_OUTPUT),$(UBUNTU_ROOTFS),$(UBUNTU_SSH_KEY))
DEBIAN = $(call _distro_runner,debian,$(DEBIAN_OUTPUT),$(DEBIAN_ROOTFS),$(DEBIAN_SSH_KEY))
ALPINE = $(call _distro_runner,alpine,$(ALPINE_OUTPUT),$(ALPINE_ROOTFS),$(ALPINE_SSH_KEY))
ALPINE_SMP = $(call _distro_runner,alpine,$(ALPINE_SMP_OUTPUT),$(ALPINE_ROOTFS),$(ALPINE_SSH_KEY))

UBUNTU_BOOT_OPTIONS = --port '$(UART_PORT)' --upload-baud $(UBUNTU_UPLOAD_BAUD) \
	--tftp-port $(UBUNTU_TFTP_PORT) \
	$(if $(UBUNTU_TRANSPORT),--transport $(UBUNTU_TRANSPORT)) \
	$(if $(UBUNTU_BOOT_IP),--boot-ip $(UBUNTU_BOOT_IP)) \
	$(if $(UBUNTU_MAC),--mac '$(UBUNTU_MAC)') \
	$(if $(DISTRO_HTTP_PROXY),--http-proxy '$(DISTRO_HTTP_PROXY)') \
	$(if $(DISTRO_APT_MIRROR),--apt-mirror '$(DISTRO_APT_MIRROR)')

DISTRO_ACTIONS := kernel rootfs apps bundle check serve boot unserve
DISTRO_HW_ACTIONS := info bitstream load
DISTRO_TARGETS := $(addprefix ubuntu-,$(DISTRO_ACTIONS)) $(addprefix debian-,$(DISTRO_ACTIONS)) \
	$(addprefix alpine-,$(DISTRO_ACTIONS))
DISTRO_BITSTREAM_TARGETS := $(addprefix ubuntu-,$(DISTRO_HW_ACTIONS)) \
	$(addprefix debian-,$(DISTRO_HW_ACTIONS)) $(addprefix alpine-,$(DISTRO_HW_ACTIONS))
ALPINE_SMP_TARGETS := $(addprefix alpine-smp-,$(DISTRO_ACTIONS))
ALPINE_SMP_BITSTREAM_TARGETS := $(addprefix alpine-smp-,$(DISTRO_HW_ACTIONS))

$(DISTRO_TARGETS) $(DISTRO_BITSTREAM_TARGETS): RAPT_CONFIG = default
$(ALPINE_SMP_TARGETS) $(ALPINE_SMP_BITSTREAM_TARGETS): RAPT_CONFIG = $(SMP_RAPT_CONFIG)
$(ALPINE_SMP_TARGETS): UBUNTU_ROOT_DEVICE = $(SMP_ROOT_DEVICE)
DISTRO_BITSTREAM_TARGETS += $(ALPINE_SMP_BITSTREAM_TARGETS)
$(DISTRO_BITSTREAM_TARGETS): override XLEN := 64
$(DISTRO_BITSTREAM_TARGETS): override MEMORY := ddr

# Bind after the target-specific preset and root device have been selected.
$(addprefix ubuntu-,$(DISTRO_ACTIONS)): distro_command = $(UBUNTU)
$(addprefix debian-,$(DISTRO_ACTIONS)): distro_command = $(DEBIAN)
$(addprefix alpine-,$(DISTRO_ACTIONS)): distro_command = $(ALPINE)
$(ALPINE_SMP_TARGETS): distro_command = $(ALPINE_SMP)

# ============================================================================
# Board kernel and rootfs (Ubuntu, Debian, Alpine and multi-hart Alpine)
# ============================================================================

ubuntu-info debian-info alpine-info alpine-smp-info: ## Print RV64 DDR configuration and build directory
	$(FPGA_BUILD) info

ubuntu-bitstream debian-bitstream alpine-bitstream alpine-smp-bitstream: ## Build and timing-check the bitstream
	$(FPGA_BUILD) build

ubuntu-load debian-load alpine-load alpine-smp-load: ## Program the selected bitstream
	$(FPGA_BUILD) load

ubuntu-kernel debian-kernel alpine-kernel alpine-smp-kernel: ## Build or reuse the kernel and OpenSBI payload
	$(distro_command) kernel

ubuntu-rootfs debian-rootfs alpine-rootfs alpine-smp-rootfs: ## Prepare the persistent root filesystem (sudo)
	$(SUDO) $(distro_command) rootfs

ubuntu-apps debian-apps alpine-apps alpine-smp-apps: ## Install static RV64 apps into the root filesystem
	$(distro_command) apps

ubuntu-bundle debian-bundle alpine-bundle alpine-smp-bundle: ## Package the kernel, OpenSBI and DTB
	$(distro_command) bundle

ubuntu-check debian-check alpine-check alpine-smp-check: ## Check the bundle against the board and rootfs
	$(distro_command) check

ubuntu-serve debian-serve alpine-serve alpine-smp-serve: ## Export the root filesystem over NFS (sudo -n)
	$(distro_command) serve

ubuntu-boot debian-boot alpine-boot alpine-smp-boot: ## Boot via TFTP or UART and attach the console
	$(distro_command) boot $(UBUNTU_BOOT_OPTIONS) --console

ubuntu-unserve debian-unserve alpine-unserve alpine-smp-unserve: ## Remove the NFS export
	$(distro_command) unserve

distro-test ubuntu-test: ## Run the shared board and Linux distribution host unit tests
	$(PYTHON) -m unittest discover -s $(COMMON_DIR)/tests -p 'test_*.py' -v

.PHONY: $(DISTRO_BITSTREAM_TARGETS) $(DISTRO_TARGETS) $(ALPINE_SMP_TARGETS) distro-test ubuntu-test
