# MLK-CU08-KU15P board build: SoC bitstream and Linux distributions.
# Run `make help` for every target and variable; see README.md for workflows.

CM005_BRIDGE ?= 1 ## Keep CM005 A/B Ethernet forwarding in the bitstream (needs CLOCK_MHZ >= 50)
CM005_ETHERNET ?= 1 ## Attach the core to CM005 as a VirtIO-Net NIC (needs CM005_BRIDGE=1)
WITH_JTAG_PINS ?= $(if $(filter 1,$(WITH_JTAG_DEBUG)),0,1) ## Expose physical 4-wire JTAG pins on CEP J22 (0|1)
QEMU_BRIDGE ?= $(CM005_ETHERNET) ## Enable RQIO storage slots (0|1)
BRIDGE_PYTHON ?= ## Python with Migen/LiteEth for the CM005 generator (empty: fpga/litex/.venv)
EBBR_TARGET := ku15p
EBBR_NIC_FLAGS := CM005_BRIDGE CM005_ETHERNET
RQIO_PEER ?= 192.168.50.93 ## FPGA UDP peer for stock Ubuntu EBBR
EBBR_TRANSPORT = --server "$(UBUNTU_SERVER)" --bridge-ip "$(RQIO_PEER)"
BOARD_VARIABLES := CM005_BRIDGE CM005_ETHERNET BRIDGE_PYTHON RQIO_PEER
BOARD_OPTIONS = --cm005-bridge $(CM005_BRIDGE) --cm005-ethernet $(CM005_ETHERNET) \
	$(if $(BRIDGE_PYTHON),--bridge-python '$(BRIDGE_PYTHON)')

include ../common/board.mk

# Distro builds connect the CPU NIC to the CM005 switch.
$(DISTRO_BITSTREAM_TARGETS): override CM005_BRIDGE := 1
$(DISTRO_BITSTREAM_TARGETS): override CM005_ETHERNET := 1
