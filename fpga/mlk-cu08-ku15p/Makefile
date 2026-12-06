# MLK-CU08-KU15P board build: SoC bitstream and Linux distributions.
# Run `make help` for every target and variable; see README.md for workflows.
.DEFAULT_GOAL := help

CM005_BRIDGE ?= 1 ## Keep CM005 A/B Ethernet forwarding in the bitstream (needs CLOCK_MHZ >= 50)
CM005_ETHERNET ?= 1 ## Attach the core to CM005 as a VirtIO-Net NIC (needs CM005_BRIDGE=1)
WITH_JTAG_PINS ?= $(if $(filter 1,$(WITH_JTAG_DEBUG)),0,1) ## Expose physical 4-wire JTAG pins on CEP J22 (0|1)
QEMU_BRIDGE ?= $(if $(filter 1,$(ETH_DMA)),0,$(CM005_ETHERNET)) ## Enable RQIO storage slots (0|1)
BRIDGE_PYTHON ?= ## Python with Migen/LiteEth for the CM005 generator (empty: fpga/litex/.venv)
BOARD_VARIABLES := CM005_BRIDGE CM005_ETHERNET BRIDGE_PYTHON
BOARD_OPTIONS = --cm005-bridge $(CM005_BRIDGE) --cm005-ethernet $(CM005_ETHERNET) \
	$(if $(BRIDGE_PYTHON),--bridge-python '$(BRIDGE_PYTHON)')

include ../common/board.mk
include ../common/distro.mk

# Ubuntu uses the CM005 LiteEth NIC.
$(UBUNTU_BITSTREAM_TARGETS): override CM005_BRIDGE := 1
$(UBUNTU_BITSTREAM_TARGETS): override CM005_ETHERNET := 1
