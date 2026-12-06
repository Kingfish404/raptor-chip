# ============================================================================
# app/benchmarks/unixbench/Makefile: Pinned upstream kdlucas/byte-unixbench
# ============================================================================

_THIS_DIR := $(abspath $(dir $(lastword $(MAKEFILE_LIST))))
APP_HOME  := $(abspath $(_THIS_DIR)/../..)
.DEFAULT_GOAL := build
SHELL := /bin/bash

UNIXBENCH_REPO ?= https://github.com/kdlucas/byte-unixbench.git
UNIXBENCH_REV  := 357c27188a54d3963bc4372dc7bf5c545e89e0fd
UNIXBENCH_SRC  := $(APP_HOME)/build/src/byte-unixbench

LINUX_CROSS_COMPILE ?= riscv64-linux-gnu-
LINUX_ARCH ?= rv64imafdc_zicntr_zicond_zicsr_zifencei_zcb_zba_zbb_zbc_zbs
LINUX_OUT_ROOT ?= $(APP_HOME)/build/linux-rv64
BUILD_DIR ?= $(LINUX_OUT_ROOT)/unixbench
NATIVE_BUILD_DIR ?= $(APP_HOME)/build/native/unixbench

HOST_CC ?= gcc
UB_OPT_FLAGS ?= -O3 -ffast-math
RV64_UB_CFLAGS := $(UB_OPT_FLAGS) -march=$(LINUX_ARCH) -mabi=lp64d \
	-mcmodel=medany -static
NATIVE_UB_CFLAGS := $(UB_OPT_FLAGS)

UB_BINS := arithoh register short int long float double hanoi syscall \
	context1 pipe spawn execl dhry2 dhry2reg looper fstime whetstone-double
UB_SCRIPTS := unixbench.logo multi.sh tst.sh index.base
UB_TESTDATA := sort.src cctest.c dc.dat large.txt

.PHONY: fetch build native-build native-smoke clean help

help:
	@echo "Targets: fetch build native-build native-smoke clean"
	@echo "  build        Cross-compile static RV64 Linux UnixBench bundle"
	@echo "  native-build Build native host UnixBench bundle for A/B comparison"
	@echo "  native-smoke Run fast native host UnixBench smoke (1 iter, dhry2reg+syscall)"

fetch:
	@if [ ! -d "$(UNIXBENCH_SRC)/.git" ]; then \
		mkdir -p "$(dir $(UNIXBENCH_SRC))"; \
		git clone --depth 1 "$(UNIXBENCH_REPO)" "$(UNIXBENCH_SRC)"; \
	fi
	@cur=$$(git -C "$(UNIXBENCH_SRC)" rev-parse HEAD); \
	if [ "$$cur" != "$(UNIXBENCH_REV)" ]; then \
		git -C "$(UNIXBENCH_SRC)" fetch --depth 1 origin "$(UNIXBENCH_REV)"; \
		git -C "$(UNIXBENCH_SRC)" checkout --detach "$(UNIXBENCH_REV)"; \
	fi

$(BUILD_DIR)/.built: fetch $(_THIS_DIR)/raptor-unixbench $(MAKEFILE_LIST)
	@rm -rf "$(BUILD_DIR)"
	@mkdir -p "$(BUILD_DIR)"
	@cp -a "$(UNIXBENCH_SRC)/UnixBench/." "$(BUILD_DIR)/"
	@$(MAKE) -C "$(BUILD_DIR)" clean >/dev/null
	@$(MAKE) -C "$(BUILD_DIR)" -j"$$(nproc)" \
		CC="$(LINUX_CROSS_COMPILE)gcc" \
		ARCH="riscv64" \
		UB_GCC_OPTIONS="$(RV64_UB_CFLAGS)" \
		programs
	@install -m 0755 "$(_THIS_DIR)/raptor-unixbench" "$(BUILD_DIR)/raptor-unixbench"
	@rm -rf "$(BUILD_DIR)/src" "$(BUILD_DIR)/results" "$(BUILD_DIR)/tmp"
	@touch "$@"
	@echo "[unixbench] built static RV64 bundle in $(BUILD_DIR)"

build: $(BUILD_DIR)/.built

$(NATIVE_BUILD_DIR)/.built: fetch $(_THIS_DIR)/raptor-unixbench $(MAKEFILE_LIST)
	@rm -rf "$(NATIVE_BUILD_DIR)"
	@mkdir -p "$(NATIVE_BUILD_DIR)"
	@cp -a "$(UNIXBENCH_SRC)/UnixBench/." "$(NATIVE_BUILD_DIR)/"
	@$(MAKE) -C "$(NATIVE_BUILD_DIR)" clean >/dev/null
	@$(MAKE) -C "$(NATIVE_BUILD_DIR)" -j"$$(nproc)" \
		CC="$(HOST_CC)" \
		UB_GCC_OPTIONS="$(NATIVE_UB_CFLAGS)" \
		programs
	@install -m 0755 "$(_THIS_DIR)/raptor-unixbench" "$(NATIVE_BUILD_DIR)/raptor-unixbench"
	@touch "$@"
	@echo "[unixbench] built native bundle in $(NATIVE_BUILD_DIR)"

native-build: $(NATIVE_BUILD_DIR)/.built

native-smoke: native-build
	@"$(NATIVE_BUILD_DIR)/raptor-unixbench" \
		--bundle-dir "$(NATIVE_BUILD_DIR)" \
		--iterations 1 --copies 1 --tests "dhry2reg syscall" \
		--result-dir "$(NATIVE_BUILD_DIR)/smoke-results"

clean:
	rm -rf "$(BUILD_DIR)" "$(NATIVE_BUILD_DIR)"
