# ============================================================================
# Unified Verification Makefile
# ============================================================================
# Orchestrates: random fuzz, ACT4 compliance, coverage, assertion checks.
# Reuses the existing sim Verilator simulator and NEMU difftest reference.
#
# Usage:
#   make help                        Show all targets
# ============================================================================

SHELL := /bin/bash
.DEFAULT_GOAL := help

.PHONY: make-targets-test
make-targets-test: ## Check consolidated Make entry points, formatting scopes and benchmark rebuilds
	python3 scripts/test_make_targets.py

.PHONY: sta-flow-check
sta-flow-check: ## Check isolated SRAM/DFF STA runner contracts (no PDK/tool installation)
	python3 scripts/test_sta.py DffFlowTest

.PHONY: sim-build-isolation-check
sim-build-isolation-check: ## Check build-local Kconfig and non-destructive model cache selection
	python3 "$(VERIFY_HOME)/scripts/test_sim_build_isolation.py"

# Tool-free unit tests for helper scripts that have no dedicated check target.
SCRIPT_UNITTESTS := \
	test_sim_build_flags.ConfigMacroCheckTest \
	test_sim_build_flags.PaddrConfigTest \
	test_sim_build_flags.FpMakefileTest \
	test_sim_build_flags.LinuxBiosOverrideTests \
	test_sim_build_flags.SimulationCompileTests \
	test_sta.FpgaSynthOptionsTests \
	test_sta.SummaryStatusTest \
	test_sta.SubsystemBuildCacheTest \
	test_external_drivers.TraceChecks \
	test_external_drivers.ResultClassification \
	test_external_drivers.UpstreamRunnerTest \
	test_external_drivers.HtifMemoryTest \
	test_external_drivers.PonoOutcomes \
	test_external_drivers.CascadeChecks \
	test_external_drivers.ExtendedCampaignChecks \
	test_run_act4 \
	test_width_evaluate \
	test_logic_check \
	$(addprefix test_formal_drivers.,SnapshotOutputTests \
	AbcCompatibilityTest StateAbstractionAudit QualificationEvidenceTests WitnessTests \
	PrimaryReplayTests)

.PHONY: script-unittests
script-unittests: config-macro-check ## Run helper-script unit tests that need no EDA tools
	cd scripts && PYTHONDONTWRITEBYTECODE=1 python3 -m unittest $(SCRIPT_UNITTESTS)
	$(MAKE) -C "$(RAPTOR_HOME)/sim/gsim" test

.PHONY: config-macro-check
config-macro-check: ## Check preset macro uses, declarations and direction-predictor selection
	$(PYTHON) "$(VERIFY_HOME)/scripts/config_macro_check.py"

.PHONY: native-sv-equivalence
NATIVE_SV_PRESETS ?= chip32-middle-16k chip32-small chip32-dff small default
NATIVE_SV_RTL ?= $(RAPTOR_HOME)/rtl
native-sv-equivalence: ## Prove whole-top native RTL against BASELINE_RTL (required)
	@test -n "$(BASELINE_RTL)" || { echo "Set BASELINE_RTL to a pristine rtl/ directory"; exit 1; }
	$(PYTHON) "$(VERIFY_HOME)/scripts/native_sv_equivalence.py" \
		--baseline-rtl "$(BASELINE_RTL)" --output "$(BUILD_DIR)/native-sv-equivalence" \
		--candidate-rtl "$(NATIVE_SV_RTL)" \
		--presets $(NATIVE_SV_PRESETS) $(if $(NATIVE_SV_TOP),--top $(NATIVE_SV_TOP))

.PHONY: native-sv-check
native-sv-check: ## Check portable native ports, arguments, scopes and procedural writers
	$(PYTHON) "$(VERIFY_HOME)/scripts/native_sv_check.py"

.PHONY: rtl-structure-check
rtl-structure-check: ## Check processor RTL zone dependencies and L2 macro use
	$(PYTHON) "$(VERIFY_HOME)/scripts/rtl_structure_check.py"
	$(PYTHON) -m unittest -q "$(VERIFY_HOME)/scripts/test_rtl_structure_check.py"

.PHONY: bpu-config-check
bpu-config-check: ## Check all BPU selections and reject missing selections in RV32/RV64
	$(PYTHON) "$(VERIFY_HOME)/scripts/bpu_config_check.py" --output "$(BUILD_DIR)/bpu-config-check"

.PHONY: pma-span-check
pma-span-check: ## Prove RV32/RV64 scalar PMA first-fault offsets against bytewise decoding
	$(PYTHON) scripts/formal_contract.py pma-span --output "$(BUILD_DIR)/pma-span"

.PHONY: fpu-normalize-check
fpu-normalize-check: ## Prove FPU mantissa normalization and exponent adjustment
	$(PYTHON) scripts/fpu_normalize_check.py --output "$(BUILD_DIR)/fpu-normalize"

# --- Environment (inherited from root Makefile or set manually) ---
RAPTOR_HOME   ?= $(abspath ..)
NSIM_HOME   := $(RAPTOR_HOME)/sim
NEMU_HOME   := $(RAPTOR_HOME)/nemu
AM_HOME     := $(RAPTOR_HOME)/abstract-machine
VERIFY_HOME := $(abspath .)

# Export vars that sub-Makefiles (sim/, nemu/) expect.
export RAPTOR_HOME
export NSIM_HOME
export NEMU_HOME
export AM_HOME
export CROSS_COMPILE

ifeq ($(strip $(CROSS_COMPILE)),)
CROSS_COMPILE := riscv64-elf-
endif
CC  := $(CROSS_COMPILE)gcc
# Guest programs take platform addresses from the generated contract header.
GUEST_INCLUDE := $(RAPTOR_HOME)/app/lib
GUEST_CPPFLAGS := -I"$(GUEST_INCLUDE)"
# Script runners compile guests themselves; CPATH reaches their gcc subprocesses.
export CPATH := $(GUEST_INCLUDE)$(if $(CPATH),:$(CPATH))
AS  := $(CROSS_COMPILE)as
LD  := $(CROSS_COMPILE)ld
OBJCOPY := $(CROSS_COMPILE)objcopy
OBJDUMP := $(CROSS_COMPILE)objdump

NPROC := $(shell nproc 2>/dev/null || sysctl -n hw.ncpu 2>/dev/null || echo 4)
JOBS ?= $(shell awk 'BEGIN { n=$(NPROC); j=int(n / 2); print (j > 0 ? j : 1) }')
SUBMAKE_JOBS = $(if $(filter --jobserver-auth=% --jobserver-fds=%,$(MAKEFLAGS)),,-j$(NPROC))
TIMEOUT_BIN := $(shell command -v timeout 2>/dev/null || command -v gtimeout 2>/dev/null)
PYTHON := $(shell command -v python3 2>/dev/null || command -v python 2>/dev/null)

ifeq ($(strip $(TIMEOUT_BIN)),)
	ifeq ($(strip $(PYTHON)),)
		$(error Neither timeout/gtimeout nor python3/python is available)
	endif
	TIMEOUT_RUN := $(PYTHON) $(VERIFY_HOME)/scripts/run_with_timeout.py
else
	TIMEOUT_RUN := $(TIMEOUT_BIN)
endif

# --- Paths to existing build artifacts ---
# sim scopes outputs per RAPT_CONFIG (rtl/configs/<name>/). Keep this in
# sync with sim/Makefile; classic RISCOF is validated against the small profile.
RAPT_CONFIG ?= small
SIM_BUILD_PROFILE ?= $(if $(strip $(BUILD_PROFILE)),$(strip $(BUILD_PROFILE)),$(RAPT_CONFIG))
NPC_BIN_32  := $(NSIM_HOME)/build/$(SIM_BUILD_PROFILE)/riscv32-npc-sim
NPC_BIN_64  := $(NSIM_HOME)/build/$(SIM_BUILD_PROFILE)/riscv64-npc-sim
# RISCOF needs a simulator built without difftest.  Keep it in an isolated
# profile so a concurrent coverage/difftest config change cannot remove the
# binary while the compliance runner is using it.
RISCOF_BUILD_PROFILE ?= $(RAPT_CONFIG)-riscof
RISCOF_NPC_BIN_32 := $(NSIM_HOME)/build/$(RISCOF_BUILD_PROFILE)/riscv32-npc-sim
NEMU_SO_32  := $(NEMU_HOME)/build/ref/riscv32_ref_defconfig/riscv32-nemu-interpreter-so
NEMU_REF_PMPADDR_BITS ?= $(shell $(PYTHON) "$(RAPTOR_HOME)/sim/scripts/paddr_config.py" \
  --pmp-only --config "$(RAPTOR_HOME)/rtl/configs/$(or $(strip $(RAPT_CONFIG)),default)" \
  --hdl "$(RAPTOR_HOME)/rtl" -- -DRAPT_RV64 $(VFLAGS))
NEMU_SO_64_CFG := riscv64_ref_defconfig$(if $(filter 30,$(NEMU_REF_PMPADDR_BITS)),,-pmp$(NEMU_REF_PMPADDR_BITS))
NEMU_SO_64  := $(NEMU_HOME)/build/ref/$(NEMU_SO_64_CFG)/riscv64-nemu-interpreter-so
MROM_IMG    = $(BUILD_DIR)/mrom-rv$(ISA_XLEN)/mrom-data.bin
# RVA22S64 and SQ checkpoint flows follow their own XLEN variable, independent of ISA.
RVA22S64_XLEN ?= 64
RVA22S64_MROM = $(BUILD_DIR)/mrom-rv$(RVA22S64_XLEN)/mrom-data.bin
rva22s64-%: MROM_IMG = $(RVA22S64_MROM)
sq-checkpoint-rv%: MROM_IMG = $(BUILD_DIR)/mrom-rv$(SQ_CHECKPOINT_XLEN)/mrom-data.bin

# --- Configuration ---
SEED     ?= $(shell date +%s)	## Random seed for fuzz
FUZZ_NUM ?= 20	## Number of fuzz test programs to generate
FUZZ_LEN ?= 200	## Instructions per fuzz program
TIMEOUT  ?= 10	## Per-test timeout in seconds
# ACT4 FP/Vector/Hypervisor self-checking ELFs exceed the 10s unit-test budget.
ACT4_TIMEOUT ?= $(if $(filter command line environment override,$(origin TIMEOUT)),$(TIMEOUT),1800)
ISA      ?= rv32## rv32 or rv64
MEM_RANDOM_DELAY ?= 0## Maximum randomized AXI wait cycles for NPC workloads
MEM_RANDOM_SEED  ?= 1## Reproducible randomized AXI timing seed
NPC_MEM_ARGS = --mem-random-delay=$(MEM_RANDOM_DELAY) --mem-random-seed=$(MEM_RANDOM_SEED)

BUILD_DIR := $(VERIFY_HOME)/build
FUZZ_DIR  := $(BUILD_DIR)/fuzz
COV_DIR   := $(BUILD_DIR)/coverage
AM_KERNELS := $(RAPTOR_HOME)/abstract-machine/app/am-kernels

# This pinned riscv-dv revision still imports Python's removed `imp` module,
# so it requires Python 3.10 or 3.11.  If neither is installed, setup uses
# uv to provision a local 3.11 interpreter inside the verification venv.
RISCV_DV_REV        ?= b7a0b4b0b51346a3c64f159f81ea262d867c14a9## Pinned upstream revision
RISCV_DV_DIR        := $(VERIFY_HOME)/riscv-dv
RISCV_DV_TARGET     := $(VERIFY_HOME)/riscv-dv-target
RISCV_DV_VENV       := $(BUILD_DIR)/riscv-dv-venv
_RISCV_DV_PY := $(shell command -v python3.11 2>/dev/null || command -v python3.10 2>/dev/null)
RISCV_DV_PYTHON     ?= $(_RISCV_DV_PY)## Optional installed Python 3.10/3.11 interpreter
RISCV_DV_OUT        ?= $(BUILD_DIR)/riscv-dv/$(ISA)## XLEN-isolated generated programs and logs
RISCV_DV_TEST       ?= raptor_privileged_smoke## Test name from riscv-dv-target/testlist.yaml
RISCV_DV_ITERATIONS ?= 1## Override generated program count
RISCV_DV_SEED       ?= 1## Reproducible first random seed
RISCV_DV_TIMEOUT    ?= 120## NPC timeout per delay/seed case
RISCV_DV_MEM_DELAYS ?= 0 7 31 63 233## AXI random-delay maxima (0..N cycles per beat)
RISCV_DV_MEM_SEEDS  ?= 1## Reproducible AXI delay seeds

RISCV_DV_ENV = PATH="$(RISCV_DV_VENV)/bin:$$PATH" \
	PYTHONPATH="$(RISCV_DV_TARGET):$$PYTHONPATH" \
	RISCV_GCC="$(CC)" RISCV_OBJCOPY="$(OBJCOPY)"
RISCV_DV_TARGET_NAME = raptor_rv$(ISA_XLEN)imac
RISCV_DV_ABI = $(if $(filter rv64,$(ISA)),lp64,ilp32)
RISCV_DV_RUN = cd $(RISCV_DV_DIR) && $(RISCV_DV_ENV) \
	$(RISCV_DV_VENV)/bin/python ./run.py --simulator pyflow \
	--target $(RISCV_DV_TARGET_NAME) --custom_target $(RISCV_DV_TARGET) \
	--isa $(ISA)imac_zicsr_zifencei --mabi $(RISCV_DV_ABI)

define RISCV_DV_TIMEOUT_CMD
$(if $(TIMEOUT_BIN),$(TIMEOUT_RUN) --kill-after=2 $(1),$(TIMEOUT_RUN) $(1))
endef

ifeq ($(ISA),rv64)
  NPC_BIN  := $(NPC_BIN_64)
  NEMU_SO  := $(NEMU_SO_64)
  MARCH    := rv64imac_zicntr_zicond_zicsr_zifencei_zcb_zba_zbb_zbc_zbs
  MABI     := lp64
  VFLAGS   := -DRAPT_RV64
  ISA_XLEN := 64
else
  NPC_BIN  := $(NPC_BIN_32)
  NEMU_SO  := $(NEMU_SO_32)
  MARCH    := rv32imac_zicntr_zicond_zicsr_zifencei_zcb_zba_zbb_zbc_zbs
  MABI     := ilp32
  VFLAGS   :=
  ISA_XLEN := 32
endif

# ============================================================================
# Default / Help
# ============================================================================
help: ## Show this help message
	@echo "Raptor Chip Verification Suite"
	@echo "=============================="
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
			printf "  %-24s %s\n", target, desc }' $(MAKEFILE_LIST)
	@echo ""
	@echo "Variables (override with VAR=value):"
	@grep -hE '^[A-Z_]+\s*\?=' $(MAKEFILE_LIST) | \
		awk '{ \
			if (match($$0, /## /)) { \
				name=$$0; sub(/\s*\?=.*/, "", name); \
				desc=substr($$0, RSTART+3); \
				printf "  %-24s %s\n", name, desc } \
			else { \
				split($$0, a, "\\?="); \
				gsub(/^[ \t]+|[ \t]+$$/, "", a[1]); gsub(/^[ \t]+|[ \t]+$$/, "", a[2]); \
				printf "  %-24s %s\n", a[1], a[2] } }'
	@echo ""

# ============================================================================
# Prerequisites: ensure simulator and NEMU are built
# ============================================================================
.PHONY: verify-npc-build
verify-npc-build:
	@echo "[verify] Checking the current NPC simulator build..."
	+$(MAKE) -C $(RAPTOR_HOME) configure-rv$(ISA_XLEN) \
		RAPT_CONFIG=$(RAPT_CONFIG) BUILD_PROFILE=$(SIM_BUILD_PROFILE)
	+$(MAKE) -C $(NSIM_HOME) $(SUBMAKE_JOBS) all RAPT_CONFIG=$(RAPT_CONFIG) \
		BUILD_PROFILE=$(SIM_BUILD_PROFILE) VFLAGS="$(VFLAGS)"

$(NEMU_SO):
	@echo "[verify] Building NEMU reference SO..."
ifeq ($(ISA),rv64)
	$(MAKE) -C $(RAPTOR_HOME) build-nemu64-ref
else
	$(MAKE) -C $(RAPTOR_HOME) build-nemu32-ref
endif

# NEMU ISS checks: nemu-*-check targets.
include $(VERIFY_HOME)/nemu/nemu.mk

# One MROM per XLEN; the directory name selects it, so XLEN-specific flows
# (e.g. RVA22S64_XLEN) cannot pick up the other XLEN's boot ROM.
$(BUILD_DIR)/mrom-rv%/mrom-data.bin:
	$(MAKE) -C $(NSIM_HOME)/csrc/mem/mrom-data \
		BUILD_DIR=$(abspath $(dir $@)) ISA64=$(if $(filter 64,$*),1,0)

.PHONY: check-prereqs
check-prereqs: verify-npc-build $(NEMU_SO) $(MROM_IMG) ## Verify all prerequisites are current
	@echo "[verify] Checking prerequisites..."
	@test -f "$(NPC_BIN)" || { echo "ERROR: NPC binary not found: $(NPC_BIN)"; exit 1; }
	@test -f "$(NEMU_SO)" || { echo "ERROR: NEMU SO not found: $(NEMU_SO)"; exit 1; }
	@echo "[verify] All prerequisites OK."

# ============================================================================
include $(VERIFY_HOME)/external-verification.mk

include $(VERIFY_HOME)/compliance.mk
include $(VERIFY_HOME)/coverage-formal.mk
include $(VERIFY_HOME)/directed-runner.mk
include $(VERIFY_HOME)/rva-suites.mk

# ============================================================================
# All-in-one
# ============================================================================
.PHONY: light clean

light: fuzz sigtest ## Run all lightweight verification

clean: fuzz-clean riscof-clean coverage-clean sigtest-clean formal-clean \
	jtag-clean uvm-clean xsim-clean verilator-directed-clean
clean: ## Clean all verify artifacts
	rm -rf $(BUILD_DIR)


include $(VERIFY_HOME)/directed-tests.mk
include $(VERIFY_HOME)/spi-flash.mk
include $(VERIFY_HOME)/io25.mk
