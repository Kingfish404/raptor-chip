# RK-XCKU5P-F board build: SoC bitstream and Linux distributions.
# Run `make help` for every target and variable; see README.md for workflows.

WITH_ETHERNET ?= 1 ## Add the onboard RGMII gigabit Ethernet MAC with VirtIO-Net NIC (0|1)
WITH_JTAG_DEBUG ?= 0 ## Keep off by default on KU5P (217k LUTs); enable for small presets
SMP_RAPT_CONFIG ?= small-smp2 ## Dual-hart Alpine preset for KU5P (RV64GC)
# The distro test key is for the custom root only. Cloud guests use the user's key.
ifeq ($(origin UBUNTU_SSH_KEY),undefined)
ubuntu-ebbr-boot: UBUNTU_SSH_KEY :=
endif
UBUNTU_SSH_KEY ?= $(CURDIR)/keys/ubuntu-test.pub ## SSH public key installed for root
EBBR_TARGET := ku5p
EBBR_NIC_FLAGS := WITH_ETHERNET
RQIO_IFACE ?= ## Host NIC for the KU5P raw Ethernet RQIO link
EBBR_TRANSPORT = $(if $(RQIO_IFACE),--iface "$(RQIO_IFACE)")
ubuntu-ebbr-boot: QEMU_BRIDGE = 1
BOARD_VARIABLES := WITH_ETHERNET RQIO_IFACE
BOARD_OPTIONS = --ethernet $(WITH_ETHERNET)

include ../common/board.mk

# Distro builds use the onboard Ethernet MAC.
$(DISTRO_BITSTREAM_TARGETS): override WITH_ETHERNET := 1

# ============================================================================
# Board tests
# ============================================================================

ethernet-test: ## Run the Ethernet packet and MAC regressions
	$(PYTHON) scripts/test_ethernet.py

.PHONY: ethernet-test
