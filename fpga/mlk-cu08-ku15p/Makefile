# MLK-CU08-KU15P board build: SoC bitstream and Linux distributions.
# Run `make help` for every target and variable; see README.md for workflows.

CM005_BRIDGE ?= 1 ## Keep CM005 A/B Ethernet forwarding in the bitstream (needs CLOCK_MHZ >= 50)
CM005_ETHERNET ?= 1 ## Attach the core to CM005 as a VirtIO-Net NIC (needs CM005_BRIDGE=1)
WITH_JTAG_PINS ?= $(if $(filter 1,$(WITH_JTAG_DEBUG)),0,1) ## Expose physical 4-wire JTAG pins on CEP J22 (0|1)
QEMU_BRIDGE ?= $(CM005_ETHERNET) ## Enable RQIO storage slots (0|1)
BRIDGE_PYTHON ?= ## Python with Migen/LiteEth for the CM005 generator (empty: fpga/litex/.venv)
BOARD_VARIABLES := CM005_BRIDGE CM005_ETHERNET BRIDGE_PYTHON
BOARD_OPTIONS = --cm005-bridge $(CM005_BRIDGE) --cm005-ethernet $(CM005_ETHERNET) \
	$(if $(BRIDGE_PYTHON),--bridge-python '$(BRIDGE_PYTHON)')

include ../common/board.mk

# Distro builds connect the CPU NIC to the CM005 switch.
$(DISTRO_BITSTREAM_TARGETS): override CM005_BRIDGE := 1
$(DISTRO_BITSTREAM_TARGETS): override CM005_ETHERNET := 1

# ============================================================================
# Stock Ubuntu EBBR (existing single-hart KU15P archive)
# ============================================================================

include ../../linux/ubuntu-ebbr.mk
UBUNTU_KERNEL_BAUD ?= 9600
GRUB_TIMEOUTS ?= 1
.PHONY: ubuntu-ebbr-boot
ubuntu-ebbr-boot: ## Boot a signed Ubuntu cloud disk on an already configured KU15P via RAPT UART
	@test "$(CM005_BRIDGE) $(CM005_ETHERNET) $(QEMU_BRIDGE)" = "1 1 1" || \
		{ echo "Need CM005_BRIDGE=1 CM005_ETHERNET=1 QEMU_BRIDGE=1"; exit 1; }
	@test -n "$(UBUNTU_ARCHIVE)" || { echo "Set UBUNTU_ARCHIVE to the loaded archive"; exit 1; }
	$(PYTHON) ../../tools/qemu_io_bridge/os_image_boot.py ubuntu-ebbr ku15p $(ubuntu_image_args) \
		--port "$(UART_PORT)" --hw-target "$(HW_TARGET)" --archive "$(UBUNTU_ARCHIVE)" \
		--server "$(UBUNTU_SERVER)" $(if $(filter 1,$(ROM_READY)),--rom-ready) \
		--kernel-baud "$(UBUNTU_KERNEL_BAUD)" $(if $(RQIO_PEER),--bridge-ip "$(RQIO_PEER)") \
		$(if $(filter 1,$(GRUB_TIMEOUTS)),--grub-timeouts,--no-grub-timeouts) \
		$(if $(UBUNTU_IDLE_CHECK),--idle-check "$(UBUNTU_IDLE_CHECK)") \
		$(if $(filter 1,$(TRACE_BLK)),--trace-blk)
