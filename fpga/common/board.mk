# Shared targets for a board directory (fpga/<board>/Makefile).
#
# The board Makefile sets its own variables and BOARD_OPTIONS, then includes
# this file. The build and distribution tools read board.json from the
# directory supplied through --board.

.DEFAULT_GOAL := help
COMMON_MAKEFILE := $(lastword $(MAKEFILE_LIST))
COMMON_DIR := $(abspath $(dir $(COMMON_MAKEFILE)))
BOARD_DIR := $(CURDIR)
BOARD_MAKEFILE := $(abspath $(firstword $(MAKEFILE_LIST)))

PYTHON ?= python3 ## Python interpreter for the board tools
XLEN ?= 64 ## Core XLEN (32|64)
NHARTS ?= auto ## Number of coherent harts in the cluster (auto follows preset; 1-16)
RAPT_CONFIG ?= small ## Microarchitecture preset from rtl/configs/
MEMORY ?= ddr ## Main memory (ddr|bram)
CLOCK_MHZ ?= 50 ## Core clock in MHz (choices depend on board)
RAM_BYTES ?= 131072 ## Main memory bytes when MEMORY=bram (power of two, 16 KiB-1 MiB)
WITH_JTAG_DEBUG ?= 1 ## Enable the USER4 RISC-V debug tunnel (0|1)
WITH_JTAG_PINS ?= 0 ## Expose physical 4-wire JTAG pins on supported boards (0|1)
USE_RESET_BUTTON ?= 0 ## Drive core reset from the board button (0|1)
DDR_PART ?= ## DDR4 part for the MIG (empty: board.json)
CROSS ?= riscv64-unknown-elf- ## Bare-metal toolchain prefix for the boot ROM
VIVADO ?= vivado ## Vivado executable
JOBS ?= 4 ## Vivado and Verilator jobs (1-32)
BUILD_ROOT ?= $(BOARD_DIR)/build ## Output root; each configuration gets its own subdirectory
HW_TARGET ?= ## JTAG target for load or EBBR UART matching (*/<adapter-id>A)
TRACE ?= 0 ## Set to 1 to dump the focused boot AXI waveform in sim
VECTOR ?= auto ## V extension (auto follows the preset; 0 disables; 1 enables)
VIRTIO_NET ?= ## Local RTL virtio-mmio NIC (default for enabled Ethernet, 0 for legacy)
WITH_2D_BLITTER ?= 0 ## Enable the 2D blitter (0|1)
WITH_LOCAL_VBLK ?= 0 ## Enable the local RAM-backed VirtIO disk (0|1)
QEMU_BRIDGE ?= 0 ## Enable RQIO storage slots (0|1)
COHERENT_DMA ?= ## DMA coherency advertised for VirtIO and RQIO (0|1, default 1)
VECTOR_DEVICE_TEST ?= 0 ## Include the MMIO fault-test peripheral (requires V)
# A trailing `## doc` leaves a space in the value; strip it before quoting.
$(foreach v,PYTHON XLEN NHARTS RAPT_CONFIG MEMORY CLOCK_MHZ RAM_BYTES USE_RESET_BUTTON \
	WITH_JTAG_DEBUG WITH_JTAG_PINS DDR_PART CROSS VIVADO JOBS BUILD_ROOT HW_TARGET TRACE \
	VECTOR VIRTIO_NET WITH_2D_BLITTER WITH_LOCAL_VBLK QEMU_BRIDGE COHERENT_DMA VECTOR_DEVICE_TEST \
	$(BOARD_VARIABLES),\
	$(eval $(v) := $(strip ${$(v)})))

IO_OPTIONS = $(if $(VIRTIO_NET),--virtio-net $(VIRTIO_NET)) \
    --blitter $(WITH_2D_BLITTER) --virtio-blk $(WITH_LOCAL_VBLK) \
    $(if $(filter 1,$(QEMU_BRIDGE)),--qemu-bridge 1) \
    $(if $(COHERENT_DMA),--coherent-dma $(COHERENT_DMA))

FPGA_BUILD = $(PYTHON) $(COMMON_DIR)/scripts/fpga_build.py --board '$(BOARD_DIR)' \
	--xlen $(XLEN) --nharts $(NHARTS) --preset $(RAPT_CONFIG) --memory $(MEMORY) \
	--clock-mhz $(CLOCK_MHZ) --with-jtag-debug $(WITH_JTAG_DEBUG) \
	--with-jtag-pins $(WITH_JTAG_PINS) \
	--ram-bytes $(RAM_BYTES) --reset-button $(USE_RESET_BUTTON) --vector $(VECTOR) \
	--cross '$(CROSS)' --vivado '$(VIVADO)' --jobs $(JOBS) --build-root '$(BUILD_ROOT)' \
	$(if $(DDR_PART),--ddr-part '$(DDR_PART)') \
	$(if $(HW_TARGET),--hw-target '$(HW_TARGET)') \
	$(if $(filter 1,$(VECTOR_DEVICE_TEST)),--vector-device-test) \
	$(if $(filter 1,$(TRACE)),--trace) $(BOARD_OPTIONS) $(IO_OPTIONS)

help: ## Show targets and variables
	@awk -f $(COMMON_DIR)/scripts/make_help.awk \
		$(COMMON_DIR)/board.mk $(COMMON_DIR)/distro.mk $(BOARD_MAKEFILE)

# ============================================================================
# SoC (build steps regenerate their sources first)
# ============================================================================

info: ## Print the configuration and its output directory as JSON
	$(FPGA_BUILD) info

prepare: ## Generate the boot ROM, device tree, packed RTL and Vivado inputs
	$(FPGA_BUILD) prepare

lint: ## Verilator-lint the SoC
	$(FPGA_BUILD) lint

test: ## Run the host unit tests and the bus/UART testbenches
	$(FPGA_BUILD) test

sim: ## Simulate the boot ROM loading a payload (TRACE=1 for a waveform)
	$(FPGA_BUILD) sim

ip-check: ## Elaborate the SoC with the generated Vivado IP
	$(FPGA_BUILD) ip-check

peripheral-synth: ## Synthesize the bus and peripherals without the core
	$(FPGA_BUILD) peripheral-synth

synth: ## Synthesize the whole SoC and write reports
	$(FPGA_BUILD) synth

build: ## Synthesize, route and timing-check the bitstream
	$(FPGA_BUILD) build

load: ## Program the board from a matching timing-clean build
	$(FPGA_BUILD) load

refresh-software: ## Rebuild the ROM and DTB of a built bitstream if its hardware is unchanged
	$(FPGA_BUILD) refresh-software

.PHONY: help info prepare lint test sim ip-check peripheral-synth synth build load \
	refresh-software

include $(COMMON_DIR)/distro.mk

# ============================================================================
# Stock Ubuntu EBBR (already configured single-hart RV64 board)
# ============================================================================

include $(COMMON_DIR)/../../linux/ubuntu-ebbr.mk
UBUNTU_ARCHIVE ?= ## Archive of the running bitstream with board.dtb and SHA256SUMS
UBUNTU_IDLE_CHECK ?= ## Optional executable to check that the shared link is idle
UBUNTU_KERNEL_BAUD ?= 9600 ## Stock kernel console speed (9600|115200)
GRUB_TIMEOUTS ?= 1 ## Extend guest timeouts on the GRUB command line (0|1)
ROM_READY ?= 0 ## Set to 1 only when already stopped at the RAPT ready prompt
TRACE_BLK ?= 0 ## Trace RQIO disk 0 requests (0|1)
$(foreach v,UBUNTU_ARCHIVE UBUNTU_IDLE_CHECK UBUNTU_KERNEL_BAUD GRUB_TIMEOUTS ROM_READY TRACE_BLK,\
	$(eval $(v) := $(strip ${$(v)})))

.PHONY: ubuntu-ebbr-boot
ubuntu-ebbr-boot: ## Boot a signed Ubuntu cloud disk via RAPT UART and RQIO (no programming)
	@$(foreach v,$(EBBR_NIC_FLAGS) QEMU_BRIDGE,\
		test "$($(v))" = 1 || { echo "Need $(v)=1"; exit 1; };)
	@test -n "$(UBUNTU_ARCHIVE)" || { echo "Set UBUNTU_ARCHIVE to the loaded archive"; exit 1; }
	$(PYTHON) ../../tools/qemu_io_bridge/os_image_boot.py ubuntu-ebbr $(EBBR_TARGET) \
		$(ubuntu_image_args) --port "$(UART_PORT)" --hw-target "$(HW_TARGET)" \
		--archive "$(UBUNTU_ARCHIVE)" $(if $(filter 1,$(ROM_READY)),--rom-ready) \
		$(EBBR_TRANSPORT) --kernel-baud "$(UBUNTU_KERNEL_BAUD)" \
		$(if $(filter 1,$(GRUB_TIMEOUTS)),--grub-timeouts,--no-grub-timeouts) \
		$(if $(UBUNTU_IDLE_CHECK),--idle-check "$(UBUNTU_IDLE_CHECK)") \
		$(if $(filter 1,$(TRACE_BLK)),--trace-blk)
