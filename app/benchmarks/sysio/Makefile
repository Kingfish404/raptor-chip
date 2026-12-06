# ============================================================================
# app/benchmarks/sysio/Makefile: Rich-OS Memory/IO/Network/IPC benchmark
# ============================================================================

_THIS_DIR := $(abspath $(dir $(lastword $(MAKEFILE_LIST))))
APP_HOME  := $(abspath $(_THIS_DIR)/../..)
.DEFAULT_GOAL := build
SHELL := /bin/bash

LINUX_CROSS_COMPILE ?= riscv64-linux-gnu-
LINUX_ARCH ?= rv64imafdc_zicntr_zicond_zicsr_zifencei_zcb_zba_zbb_zbc_zbs
LINUX_OUT_ROOT ?= $(APP_HOME)/build/linux-rv64
BUILD_DIR ?= $(LINUX_OUT_ROOT)/sysio
NATIVE_BUILD_DIR ?= $(APP_HOME)/build/native/sysio

HOST_CC ?= gcc
COMMON_WARN := -Wall -Wextra -Werror -std=gnu11
RV64_CFLAGS := -march=$(LINUX_ARCH) -mabi=lp64d -mcmodel=medany \
	-O3 $(COMMON_WARN) -static
NATIVE_CFLAGS := -O3 $(COMMON_WARN)

SRC := $(_THIS_DIR)/sysio_bench.c
RV64_ELF := $(BUILD_DIR)/sysio.elf
NATIVE_BIN := $(NATIVE_BUILD_DIR)/sysio

.PHONY: build native-build native-smoke clean help

help:
	@echo "Targets: build native-build native-smoke clean"
	@echo "  build        Build static RV64 Linux sysio.elf"
	@echo "  native-build Build native host sysio binary (also used as --server)"
	@echo "  native-smoke Run fast native host sysio smoke across mem/io/net/os"

$(RV64_ELF): $(SRC) $(MAKEFILE_LIST)
	@mkdir -p "$(dir $@)"
	$(LINUX_CROSS_COMPILE)gcc $(RV64_CFLAGS) $< -o $@ -pthread -lm
	@$(LINUX_CROSS_COMPILE)size $@

build: $(RV64_ELF)

$(NATIVE_BIN): $(SRC) $(MAKEFILE_LIST)
	@mkdir -p "$(dir $@)"
	$(HOST_CC) $(NATIVE_CFLAGS) $< -o $@ -pthread -lm

native-build: $(NATIVE_BIN)

native-smoke: native-build
	@$(NATIVE_BIN) --clock-mhz 3000 --suite all --mem-mb 8 --io-mb 8 \
		--net-mb 8 --rr-iters 200 --udp-pkts 1000

clean:
	rm -rf "$(BUILD_DIR)" "$(NATIVE_BUILD_DIR)"
