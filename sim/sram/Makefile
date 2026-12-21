# sim/sram/Makefile — drive OpenRAM to compile cache SRAM macros for the
# raptor-chip STA flow. Outputs land in build/<PLATFORM>/macro/<name>/ and
# are picked up by `make -C sim sta MEMORY=sram` (see ../Makefile).

ifneq ($(words $(CURDIR)),1)
  $(error Unsupported: GNU Make cannot build in directories containing spaces, build elsewhere: '$(CURDIR)')
endif

RAPTOR_HOME ?= $(abspath $(CURDIR)/../..)
SRAM_DIR    := $(abspath $(CURDIR))
OPENRAM_DIR ?= $(RAPTOR_HOME)/third_party/OpenRAM
CONFIG_SOURCE_DIR := $(SRAM_DIR)/configs

# ---------------------------------------------------------------------------
# Platform selection. `sky130` matches the sky130hd STA platform under
# third_party/yosys-opensta/platforms/sky130hd/.
# ---------------------------------------------------------------------------
PLATFORM    ?= sky130
BUILD_DIR   := $(SRAM_DIR)/build/$(PLATFORM)
MACRO_DIR   := $(BUILD_DIR)/macro
CONFIG_DIR  := $(BUILD_DIR)/configs

# SRAM configurations to compile for this platform. The naming convention is
# `<basename>_1rw_<PLATFORM>.py`; each must produce a macro under
# $(MACRO_DIR)/$(MACRO_NAME)/$(MACRO_NAME).{v,lib,lef,gds,sp}.
# All macros are single-port (1RW) — the port shape the RTL instantiates.
PORTS := 1rw
CONFIGS := \
	rapt_sram_2x32_1rw \
	rapt_sram_8x32_1rw \
  rapt_sram_32x32_1rw \
	rapt_sram_64x32_1rw \
  rapt_sram_16x32_1rw \
	rapt_sram_16x64_1rw \
	rapt_sram_2x64_1rw \
	rapt_sram_4x64_1rw \
	rapt_sram_8x64_1rw \
	rapt_sram_32x64_1rw \
	rapt_sram_64x64_1rw \
	rapt_sram_128x64_1rw \
	rapt_sram_256x64_1rw \
	rapt_sram_512x64_1rw \
	rapt_sram_512x32_1rw \
	rapt_sram_512x22_1rw \
	rapt_sram_1024x22_1rw \
	rapt_sram_1024x32_1rw \
	rapt_sram_1024x64_1rw \
	rapt_sram_2x128_1rw \
	rapt_sram_8x128_1rw \
	rapt_sram_16x128_1rw \
	rapt_sram_32x128_1rw \
	rapt_sram_64x128_1rw \
	rapt_sram_512x128_1rw \
	rapt_sram_1024x128_1rw \
	rapt_sram_2048x32_1rw \
	rapt_sram_2048x64_1rw \
	rapt_sram_4096x64_1rw

CONFIG_FILES := $(foreach c,$(CONFIGS),$(CONFIG_DIR)/$(c)_$(PLATFORM).py)
# rapt_sram_32x32_1rw -> rapt_openram_1rw_32x32
MACRO_NAMES  := $(foreach c,$(CONFIGS),rapt_openram_1rw_$(subst rapt_sram_,,$(subst _1rw,,$(c))))
STAMPS       := $(foreach m,$(MACRO_NAMES),$(BUILD_DIR)/$(m).ok)

# ---------------------------------------------------------------------------
# OpenRAM compiler entry point. Default to the in-tree clone; allow override.
# ---------------------------------------------------------------------------
SRAM_COMPILER ?= $(OPENRAM_DIR)/sram_compiler.py
PYTHON        ?= python3

# OpenRAM expects PDK_ROOT to be the *parent* of the per-PDK directory, so
# that $(PDK_ROOT)/sky130A is a valid install. Volare's default layout is
# $HOME/.volare/sky130A, so PDK_ROOT=$HOME/.volare is correct.
PDK_ROOT      ?= $(HOME)/.volare

# Docker fallback for users without a local PDK/Klayout/Ngspice install.
# Set USE_DOCKER=1 to route compilation through the vlsida/openram-ubuntu
# image (this mirrors third_party/OpenRAM/openram.mk).
USE_DOCKER    ?= 0

UID := $(shell id -u)
GID := $(shell id -g)
OPENRAM_IMAGE ?= vlsida/openram-ubuntu:latest

ifeq ($(USE_DOCKER),1)
# Non-interactive docker run. Mounts OpenRAM + PDK + this directory; invokes
# sram_compiler.py directly. The vlsida/openram-ubuntu image bundles the
# python deps but NOT the PDK — user must still supply $(PDK_ROOT) pointing
# at a sky130A install.
RUN_OPENRAM = docker run --rm               	\
    -v $(OPENRAM_DIR):/openram              	\
    -v $(SRAM_DIR):/sram                    	\
    -v $(BUILD_DIR):/sram-build             	\
    -v $(PDK_ROOT):/pdk                     	\
    -e PDK_ROOT=/pdk -e PDKPATH=/pdk/sky130A	\
    -e OPENRAM_HOME=/openram/compiler       	\
    -e OPENRAM_TECH=/openram/technology     	\
    -e PYTHONPATH=/openram/compiler         	\
    --user $(UID):$(GID)                    	\
    $(OPENRAM_IMAGE)                        	\
    python3 -u /openram/sram_compiler.py    	\
      -o /sram-build/macro                 	\
      -v /sram-build/configs/$(notdir $<)
else
RUN_OPENRAM = OPENRAM_HOME=$(OPENRAM_DIR)/compiler  	\
              OPENRAM_TECH=$(OPENRAM_DIR)/technology	\
              PDK_ROOT=$(PDK_ROOT)                  	\
              PYTHONPATH=$(OPENRAM_DIR)/compiler    	\
              $(PYTHON) $(SRAM_COMPILER)            	\
              -o $(MACRO_DIR) -v $<
endif

# ---------------------------------------------------------------------------
# Top-level targets
# ---------------------------------------------------------------------------
.PHONY: all setup clean print configs stubs doctor test test-sta

all: $(STAMPS) ## Compile all SRAM macros for $(PLATFORM) via OpenRAM

# ---------------------------------------------------------------------------
# `stubs` — behavioural Liberty + Verilog placeholders so the
# STA flow can close the loop *without* a working OpenRAM/PDK install. The
# numbers are conservative single-cycle estimates, NOT silicon-grade. Swap
# in real OpenRAM output (`make all`) before quoting final timing.
# ---------------------------------------------------------------------------
STUB_SCRIPT := $(SRAM_DIR)/scripts/gen_stub_lib.py

# (name, depth, width, write_size); the FPR uses a full-word dual-port contract.
STUB_SHAPES := \
	rapt_openram_1rw_2x32,2,32,8 \
	rapt_openram_1rw_8x32,8,32,8 \
  rapt_openram_1rw_32x32,32,32,8 \
	rapt_openram_1rw_64x32,64,32,8 \
  rapt_openram_1rw_16x32,16,32,8 \
	rapt_openram_1rw_16x64,16,64,8 \
	rapt_openram_1rw_2x64,2,64,8 \
	rapt_openram_1rw_4x64,4,64,8 \
	rapt_openram_1rw_8x64,8,64,8 \
	rapt_openram_1rw_32x64,32,64,8 \
	rapt_openram_1rw_64x64,64,64,8 \
	rapt_openram_1rw_128x64,128,64,8 \
	rapt_openram_1rw_256x64,256,64,8 \
	rapt_openram_1rw_512x64,512,64,8 \
	rapt_openram_1rw_512x32,512,32,8 \
	rapt_openram_1rw_512x22,512,22,22 \
	rapt_openram_1rw_1024x22,1024,22,22 \
	rapt_openram_1rw_1024x32,1024,32,8 \
	rapt_openram_1rw_1024x64,1024,64,8 \
	rapt_openram_1rw_2x128,2,128,8 \
	rapt_openram_1rw_8x128,8,128,8 \
	rapt_openram_1rw_16x128,16,128,8 \
	rapt_openram_1rw_32x128,32,128,8 \
	rapt_openram_1rw_64x128,64,128,8 \
	rapt_openram_1rw_512x128,512,128,8 \
	rapt_openram_1rw_1024x128,1024,128,8 \
	rapt_openram_1rw_2048x32,2048,32,8 \
	rapt_openram_1rw_2048x64,2048,64,8 \
	rapt_openram_1rw_4096x64,4096,64,8 \
	rapt_openram_2rw_32x64,32,64,64 \
	rapt_openram_2rw_512x18,512,18,18 \
	rapt_openram_2rw_1024x18,1024,18,18 \
	rapt_openram_1r1w_32x64,32,64,8 \
	rapt_openram_1r1w_64x64,64,64,8 \
	rapt_openram_1r1w_512x42,512,42,42 \
	rapt_openram_1r1w_1024x42,1024,42,42 \
	rapt_openram_1r1w_2048x42,2048,42,42 \
	rapt_openram_1r1w_8x64,8,64,8 \
	rapt_openram_1r1w_32x80,32,80,8 \
	rapt_openram_1r1w_128x32,128,32,8 \
	rapt_openram_1r1w_128x48,128,48,8 \
	rapt_openram_1r1w_128x64,128,64,8 \
	rapt_openram_1r1w_256x64,256,64,8

stubs: ## Generate behavioural Liberty/Verilog stubs (no OpenRAM/PDK needed)
	@mkdir -p $(MACRO_DIR)
	@for s in $(STUB_SHAPES); do                                  	\
	  name=$$(echo $$s | cut -d, -f1);                            	\
	  d=$$(echo $$s | cut -d, -f2);                               	\
	  w=$$(echo $$s | cut -d, -f3);                               	\
	  m=$$(echo $$s | cut -d, -f4);                               	\
	  echo ">>> stub: $$name ($$d x $$w, write_size=$$m)";        	\
	  out=$(MACRO_DIR)/$$name;                                    	\
	  $(PYTHON) $(STUB_SCRIPT) $$name $$d $$w $$m $$out || exit 1;\
	  touch $(BUILD_DIR)/$$name.ok;                               	\
	done
	@echo ">>> stubs ready under $(MACRO_DIR) (placeholder timing!)"

doctor: ## Diagnose OpenRAM / PDK / docker prerequisites
	@echo ">>> OpenRAM compiler:"; \
	  if [ -f $(SRAM_COMPILER) ]; then echo "    OK: $(SRAM_COMPILER)"; \
	  else echo "    MISSING: $(SRAM_COMPILER) (git clone https://github.com/VLSIDA/OpenRAM)"; fi
	@echo ">>> PDK_ROOT:"; \
	  if [ -d $(PDK_ROOT)/sky130A ]; then echo "    OK: $(PDK_ROOT)/sky130A"; \
	  else echo "    MISSING: $(PDK_ROOT)/sky130A (install via volare or pdk fetch)"; fi
	@echo ">>> docker (for USE_DOCKER=1):"; \
	  if command -v docker >/dev/null 2>&1 && docker info >/dev/null 2>&1; then \
	    echo "    OK: docker daemon reachable"; \
	  else echo "    UNAVAILABLE (start colima / Docker Desktop)"; fi
	@echo ">>> python3 native deps (klayout/ngspice for non-docker path):"; \
	  command -v klayout >/dev/null && echo "    klayout: OK" || echo "    klayout: MISSING"; \
	  command -v ngspice >/dev/null && echo "    ngspice: OK" || echo "    ngspice: MISSING"

configs: $(CONFIG_FILES) ## Generate configs and list configured SRAM shapes
	@echo "PLATFORM     = $(PLATFORM)"
	@echo "BUILD_DIR    = $(BUILD_DIR)"
	@echo "CONFIGS:"
	@for c in $(CONFIGS); do echo "  - $$c"; done
	@echo "MACROS:"
	@for m in $(MACRO_NAMES); do echo "  - $$m"; done

setup: ## Show OpenRAM dependency setup hints
	@echo ">>> OpenRAM requires:"
	@echo "    - python3 + numpy + scipy"
	@echo "    - klayout (LVS/DRC)"
	@echo "    - ngspice (timing characterisation)"
	@echo "    - sky130A PDK at PDK_ROOT (current: $(PDK_ROOT))"
	@echo ">>> Quickest path: USE_DOCKER=1 (uses vlsida/openram-ubuntu)"
	@if [ ! -f $(SRAM_COMPILER) ]; then \
	  echo ">>> sram_compiler.py not found at $(SRAM_COMPILER)"; \
	  echo ">>>   git clone https://github.com/VLSIDA/OpenRAM $(OPENRAM_DIR)"; \
	fi

# Keep generated configs and their common settings together for native and
# Docker OpenRAM invocations. CONFIGS is the only stored list of config shapes.
$(CONFIG_DIR)/sky130_common.py: $(CONFIG_SOURCE_DIR)/sky130_common.py
	@mkdir -p $(@D)
	cp $< $@

$(CONFIG_DIR)/rapt_sram_%_1rw_$(PLATFORM).py: $(CONFIG_SOURCE_DIR)/sram_config.py.in \
		$(CONFIG_DIR)/$(PLATFORM)_common.py
	@mkdir -p $(@D)
	@shape='$*'; depth=$${shape%x*}; width=$${shape#*x}; \
		write_size=8; if [ $$((width % 8)) -ne 0 ]; then write_size=$$width; fi; \
		sed -e "s/@NUM_WORDS@/$$depth/g" -e "s/@WORD_SIZE@/$$width/g" \
			-e "s/@WRITE_SIZE@/$$write_size/g" -e 's/@PLATFORM@/$(PLATFORM)/g' $< > $@

$(STAMPS): $(BUILD_DIR)/rapt_openram_1rw_%.ok: $(CONFIG_DIR)/rapt_sram_%_1rw_$(PLATFORM).py
	@if [ ! -f $(SRAM_COMPILER) ]; then \
	  echo "ERROR: OpenRAM compiler missing at $(SRAM_COMPILER)"; \
	  echo "       Run: make -C $(SRAM_DIR) setup"; exit 1; \
	fi
	@mkdir -p $(MACRO_DIR)
	@echo ">>> OpenRAM: compiling $* from $<"
	$(RUN_OPENRAM)
	touch $@

print: ## Print resolved variables (debugging)
	@echo "RAPTOR_HOME   = $(RAPTOR_HOME)"
	@echo "OPENRAM_DIR   = $(OPENRAM_DIR)"
	@echo "SRAM_COMPILER = $(SRAM_COMPILER)"
	@echo "PDK_ROOT      = $(PDK_ROOT)"
	@echo "PLATFORM      = $(PLATFORM)"
	@echo "BUILD_DIR     = $(BUILD_DIR)"
	@echo "MACRO_DIR     = $(MACRO_DIR)"
	@echo "CONFIG_FILES  = $(CONFIG_FILES)"
	@echo "MACRO_NAMES   = $(MACRO_NAMES)"

clean: ## Remove generated macros for $(PLATFORM)
	rm -rf $(BUILD_DIR)
	@$(MAKE) -C $(SRAM_DIR)/test clean

# ---------------------------------------------------------------------------
# Test hooks (delegate to sram/test).
# ---------------------------------------------------------------------------
test: ## Run SRAM integration consistency tests (no external deps)
	@$(MAKE) -C $(SRAM_DIR)/test check

test-sta: ## Opt-in: yosys+OpenSTA smoke against the stub macros (needs slang)
	@$(MAKE) -C $(SRAM_DIR)/test sta-smoke

# ---------------------------------------------------------------------------
# Aggregate liberty / verilog lists for the STA flow to ingest.
# ---------------------------------------------------------------------------
STUB_ONLY_MACROS := rapt_openram_2rw_32x64 rapt_openram_1r1w_32x64 rapt_openram_1r1w_64x64
STUB_ONLY_MACROS += rapt_openram_2rw_512x18 rapt_openram_2rw_1024x18
STUB_ONLY_MACROS += rapt_openram_1r1w_512x42 rapt_openram_1r1w_1024x42 rapt_openram_1r1w_2048x42
STUB_ONLY_MACROS += rapt_openram_1r1w_8x64 rapt_openram_1r1w_32x80 rapt_openram_1r1w_128x32
STUB_ONLY_MACROS += rapt_openram_1r1w_128x48 rapt_openram_1r1w_128x64 rapt_openram_1r1w_256x64
LIB_FILES := $(foreach m,$(MACRO_NAMES) $(STUB_ONLY_MACROS),$(MACRO_DIR)/$(m)/$(m).lib)
V_FILES   := $(foreach m,$(MACRO_NAMES) $(STUB_ONLY_MACROS),$(MACRO_DIR)/$(m)/$(m).v)

print-libs: ## Print space-separated list of Liberty files (for sta MEMORY=sram)
	@echo "$(LIB_FILES)"

print-vs: ## Print space-separated list of macro Verilog files
	@echo "$(V_FILES)"

print-blackbox: ## Print the path of the consolidated blackbox stub
	@echo "$(SRAM_DIR)/wrappers/rapt_sram_blackbox.v"

help: ## Show this help
	@awk 'BEGIN{FS=":.*##"} /^[a-zA-Z0-9_-]+:.*##/ {printf "  %-15s %s\n", $$1, $$2}' $(MAKEFILE_LIST)
