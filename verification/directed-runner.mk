# ============================================================================
# Directed Module Test Runners (XSim & Portable Verilator)
# ============================================================================
# Included by verification/Makefile.

# ============================================================================
# Vivado xsim Directed Checks
# ============================================================================
XSIM_DIR := $(VERIFY_HOME)/xsim
XSIM_BUILD_DIR := $(BUILD_DIR)/xsim
XSIM_RAPT_CONFIG ?= default
DIRECTED_SIMULATOR ?= verilator## Directed execution backend: verilator or xsim
ifeq ($(filter $(DIRECTED_SIMULATOR),verilator xsim),)
$(error DIRECTED_SIMULATOR must be verilator or xsim)
endif
VIVADO_SETTINGS ?= /opt/Xilinx/2025.2/Vivado/settings64.sh

# RTL is resolved by module name, so adding, splitting or renaming files under
# rtl/ never edits test rules. rapt_pkg.sv compiles first; Verilator reads every
# other RTL file as a library and elaborates only modules the testbench
# reaches. Testbench stubs take precedence over library modules. Rules list
# only non-RTL helpers (testbench models, sim/ wrappers).
XSIM_RTL_PKG := $(RAPTOR_HOME)/rtl/rapt_pkg.sv
# The pin-limited integration joins the library for link and chip tests.
XSIM_RTL_FILES := $(sort $(filter-out $(XSIM_RTL_PKG),$(shell find "$(RAPTOR_HOME)/rtl" \
	"$(RAPTOR_HOME)/synth/configs/pin-limited/rtl" -name '*.sv' -print)))
XSIM_RTL_LIBRARY := "$(XSIM_RTL_PKG)" $(addprefix -v ,$(XSIM_RTL_FILES)) -Wno-MODDUP
# xvlog has no library search: compile all RTL; xelab keeps the top's hierarchy.
XSIM_RTL_ALL := "$(XSIM_RTL_PKG)" $(XSIM_RTL_FILES)

XSIM_COMMON_INCLUDES := \
	-i "$(RAPTOR_HOME)/rtl/configs/$(XSIM_RAPT_CONFIG)" \
	-i "$(RAPTOR_HOME)/rtl/include" \
	-i "$(RAPTOR_HOME)/rtl/include/dpic_mock" \
	-i "$(RAPTOR_HOME)/rtl/include/npc" \
	-i "$(XSIM_DIR)"

# Every top resolves to its actual declaration, including shared scenario files.
SHARED_TB_SOURCES := $(shell $(PYTHON) "$(VERIFY_HOME)/scripts/directed_registry.py" sources \
	|| echo SOURCE_DISCOVERY_FAILED)
ifneq ($(filter SOURCE_DISCOVERY_FAILED,$(SHARED_TB_SOURCES)),)
$(error Cannot discover directed testbench sources)
endif
shared_tb_matches = $(filter $(1):%,$(SHARED_TB_SOURCES))
shared_tb_file = $(patsubst $(1):%,%,$(call shared_tb_matches,$(1)))
SHARED_TB_SOURCE = $(or $(call shared_tb_file,$(1)),$(error No testbench declares $(1)))

# Both backends consume the same top, helpers, defines and plusargs.
define XSIM_RUN
$(if $(strip $(6)),$(error XSim does not support this test's Verilator follow-up))
	@set -e; \
	if ! command -v xvlog >/dev/null 2>&1; then \
		if [ -f "$(VIVADO_SETTINGS)" ]; then source "$(VIVADO_SETTINGS)"; fi; \
	fi; \
	command -v xvlog >/dev/null 2>&1 || { \
		echo "[xsim] ERROR: xvlog not found; source Vivado settings or set VIVADO_SETTINGS=/path/to/settings64.sh"; \
		exit 1; \
	}; \
	rm -rf "$(XSIM_BUILD_DIR)/$(1)"; \
	mkdir -p "$(XSIM_BUILD_DIR)/$(1)"; \
	cd "$(XSIM_BUILD_DIR)/$(1)"; \
	xvlog -sv $(4) \
		$(XSIM_COMMON_INCLUDES) \
		$(XSIM_RTL_ALL) $(3) \
		"$(XSIM_DIR)/$(call SHARED_TB_SOURCE,$(2))"; \
	xelab -debug typical --timescale 1ns/1ps --override_timeunit \
		--override_timeprecision $(2) -s $(2)_sim; \
	xsim $(2)_sim $(addprefix -testplusarg ,$(patsubst +%,%,$(5))) -runall; \
	$(call XSIM_CHECK_LOG,xsim.log,PASS:)
endef

# Legacy XSim names select canonical directed cases instead of duplicating
# their top names, source lists and compilation options.
XSIM_CASES := l2:l2 l1d-byte-rom:l1d-byte-rom l1d-store-coherence:l1d-store-coherence \
	l1d-flush-ordered:l1d-flush-ordered l1d-cmo-permissions:l1d-cmo-permissions \
	l1i-sret-priv-epoch:l1i-sret-priv-epoch ptw-kill-drain:ptw-kill-drain \
	ptw-profile-negative:ptw-profile-negative idu-illegal-stval:idu-illegal-stval \
	idu-zfhmin:idu-zfhmin idu-cmo:idu-cmo tlb-flush-asid:tlb-flush-asid \
	bus-axi:bus-axi bus-read-ownership:bus-read-ownership \
	csr-sret-roundtrip:csr-sret-roundtrip-$(ISA) addr-classification:addr-classification \
	pmp-endpoint:pmp-endpoint lsu-lr-sq-forward:lsu-lr-sq-forward lsu-cbo-zero:lsu-cbo-zero \
	lsu-sq-random:lsu-sq-random ioq:ioq clint:clint plic-gateway:plic-gateway \
	alu-zbb-strlen:alu-zbb-strlen muldiv-flush-reuse:muldiv-flush-reuse \
	rou-dual-commit:rou-dual-commit
xsim_alias_name = $(firstword $(subst :, ,$(1)))
xsim_alias_target = $(lastword $(subst :, ,$(1)))
XSIM_NAMES := $(foreach entry,$(XSIM_CASES),$(call xsim_alias_name,$(entry)))
XSIM_TARGETS := $(addprefix xsim-,$(XSIM_NAMES))
define XSIM_ALIAS_RULE
.PHONY: xsim-$(call xsim_alias_name,$(1))
xsim-$(call xsim_alias_name,$(1)):
	+$$(MAKE) --no-print-directory verilator-$(call xsim_alias_target,$(1)) \
		DIRECTED_SIMULATOR=xsim VERILATOR_DIRECTED_DELAY=$$(VERILATOR_DIRECTED_DELAY) \
		VERILATOR_DIRECTED_SEED=$$(VERILATOR_DIRECTED_SEED)
endef
xsim_alias_rule = $(eval $(call XSIM_ALIAS_RULE,$(1)))
$(foreach entry,$(XSIM_CASES),$(call xsim_alias_rule,$(entry)))

# Preserve the legacy SQ seed; command-line overrides win.
LSU_SQ_RANDOM_SEED ?= 1370169382
xsim-lsu-sq-random: VERILATOR_DIRECTED_SEED = $(LSU_SQ_RANDOM_SEED)

.PHONY: xsim xsim-clean xsim-l2-ordered-mmio xsim-l2-write-stream \
	xsim-bus-l1d-rlast xsim-bus-write-aw-before-w xsim-ioq-lrsc-reservation xsim-ioq-pending-lock
xsim: $(XSIM_TARGETS) ## Run the shared directed cases with XSim
xsim-l2-ordered-mmio xsim-l2-write-stream: xsim-l2
xsim-bus-l1d-rlast xsim-bus-write-aw-before-w: xsim-bus-axi
xsim-ioq-lrsc-reservation xsim-ioq-pending-lock: xsim-ioq

xsim-clean: ## Clean xsim directed-check artifacts
	rm -rf $(XSIM_BUILD_DIR)

# ============================================================================
# Portable Verilator Directed Checks
# ============================================================================
# The directed benches above are simulator-neutral SystemVerilog.  Reuse the
# same DUT source lists and testbench files with Verilator so the main server
# regression does not require Vivado/XSim.  Invoke this target with `-jN`; each
# test owns a separate Mdir and can compile/run independently.
VERILATOR ?= verilator
VERILATOR_DIRECTED_BUILD_DIR := $(BUILD_DIR)/verilator-directed
INTEGER_PORT_BUILD_DIR := $(BUILD_DIR)/integer-issue-ports
VERILATOR_DIRECTED_FLAGS ?= --binary --timing --assert -Wno-fatal -j 1
VERILATOR_DIRECTED_DELAY ?= 63## Random response-delay maximum for module checks
VERILATOR_DIRECTED_SEED ?= 1## Reproducible seed for randomized module checks

VERILATOR_DIRECTED_TARGETS := \
	verilator-zfhmin-decode-slot-rv32 \
	verilator-zfhmin-decode-slot-rv64 \
	verilator-l1i-response-error-rv32 \
	verilator-l1i-response-error-rv64 \
	verilator-compressed-expansion-rv32 \
	verilator-compressed-expansion-rv64 \
	verilator-l1i-width-window-4way \
	verilator-l1i-width-window-8way \
	verilator-sq-forward-ports \
	verilator-sq-forward-ports-rv64 \
	verilator-sq-forward-ring-rv32 \
	verilator-sq-forward-ring-rv64 \
	verilator-l1d-writeback \
	verilator-l1d-config-slices \
	verilator-alu-zbb-strlen \
	verilator-l2 \
	verilator-axi-r-buffer-rv32 \
	verilator-axi-r-buffer-rv64 \
	verilator-l1d-byte-rom \
	verilator-l1d-store-coherence \
	verilator-memory-coherence-progress-rv32 \
	verilator-memory-coherence-progress-rv64 \
	verilator-l1d-writeback-rv32 \
	verilator-l1d-writeback-rv64 \
	verilator-l1d-writeback-line-rv32 \
	verilator-l1d-writeback-line-rv64 \
	verilator-l1d-merge-stress-rv32 \
	verilator-l1d-merge-stress-rv64 \
	verilator-l1d-writeback-bscan-rv64 \
	verilator-l1d-flush-ordered \
	verilator-l1d-cmo-permissions \
	verilator-l1d-pmp-shared-rv32 \
	verilator-l1d-pmp-shared-rv64 \
	verilator-l1i-sret-priv-epoch \
	verilator-l1i-access-sizes-rv32 \
	verilator-l1i-access-sizes-rv64 \
	verilator-ptw-kill-drain \
	verilator-ptw-profile-negative \
	verilator-ptw-global-rv32 \
	verilator-ptw-global-rv64 \
	verilator-idu-illegal-stval \
	verilator-idu-zfhmin \
	verilator-idu-cmo \
	verilator-idu-privileged-rv32 \
	verilator-idu-privileged-rv64 \
	verilator-tlb-flush-asid \
	verilator-l2tlb-rv32 \
	verilator-l2tlb-rv64 \
	verilator-cached-ptw-rv32 \
	verilator-cached-ptw-rv64 \
	verilator-l2tlb-l1i-epoch-rv32 \
	verilator-l2tlb-l1i-epoch-rv64 \
	verilator-l2tlb-l1i-sret-rv32 \
	verilator-l2tlb-l1i-sret-rv64 \
	verilator-l2tlb-cbo-rv32 \
	verilator-l2tlb-cbo-rv64 \
	verilator-bus-axi \
	verilator-axi-write-lanes-rv32 \
	verilator-axi-write-lanes-rv64 \
	verilator-bus-read-ownership \
	verilator-csr-sret-roundtrip-rv32 \
	verilator-csr-sret-roundtrip-rv64 \
	verilator-csr-architectural-rv32 \
	verilator-csr-architectural-rv64 \
	verilator-addr-classification \
	verilator-pmp-endpoint \
	verilator-pmp-reset-napot-rv32 \
	verilator-pmp-reset-napot-rv64 \
	verilator-pmp-window-uniform-rv32 \
	verilator-pmp-window-uniform-rv64 \
	verilator-lsu-lr-sq-forward \
	verilator-lsu-cbo-zero \
	verilator-lsu-sq-random \
	verilator-ioq \
	verilator-ioq-forward-nonalias-rv32 \
	verilator-ioq-forward-nonalias-rv64 \
	verilator-ioq-dispatch-stable-rv32 \
	verilator-ioq-dispatch-stable-rv64 \
	verilator-ioq-completion-kill-rv32 \
	verilator-ioq-completion-kill-rv64 \
	verilator-mshr-fill-selection-rv32 \
	verilator-mshr-fill-selection-rv64 \
	verilator-mshr-cache-rv32 \
	verilator-mshr-cache-rv64 \
	verilator-mshr-ioq-rv32 \
	verilator-mshr-ioq-rv64 \
	verilator-clint \
	verilator-plic-gateway \
	verilator-muldiv-flush-reuse \
	verilator-muldiv-word-rv64 \
	verilator-rou-dual-commit \
	verilator-backend-extensibility \
	verilator-iq-type-family \
	verilator-superscalar-widths \
	verilator-stream-queue \
	verilator-l1i-width-window \
	verilator-frontend-recovery \
	verilator-rename-random \
	verilator-issue-select \
	verilator-port-priority \
	verilator-iq-cdb-wake-rv32 \
	verilator-iq-cdb-wake-rv64 \
	verilator-iq-port-priority-rv32 \
	verilator-iq-port-priority-rv64 \
	verilator-dispatch-admit \
	verilator-rob-dispatch-select \
	verilator-dispatch-compact \
	verilator-recovery-pending \
	verilator-completion-guard \
	verilator-completion-stage-rv32 \
	verilator-completion-stage-rv64 \
	verilator-cdb-streaming-rv32 \
	verilator-cdb-streaming-rv64 \
	verilator-iq-reclaim-random \
	verilator-ras-pipeline \
	verilator-btb-storage-rv32 \
	verilator-btb-storage-rv64 \
	verilator-predict-history \
	verilator-predict-history-pipeline \
	verilator-cache-stream-wb-rv32 \
	verilator-cache-stream-wb-rv64 \
	verilator-cache-stream-wb-l2-rv32 \
	verilator-cache-stream-wb-l2-rv64 \
	verilator-cache-default-rv32 \
	verilator-cache-default-rv64 \
	verilator-wb-ptw-rv32 \
	verilator-wb-ptw-rv64

# $(1)=build/log stem, $(2)=top/testbench, $(3)=DUT sources,
# $(4)=XSim-style defines (`-d NAME`, translated to `-DNAME`),
# $(5)=runtime plusargs; $(6)=optional follow-up commands using $$model_dir.
_verify_quote = '$(subst ','"'"',$(1))'
define VERILATOR_ONLY_RUN
	+@set -e -o pipefail; \
	command -v $(VERILATOR) >/dev/null 2>&1 || { \
		echo "[verilator-directed] ERROR: $(VERILATOR) not found"; exit 1; }; \
	mkdir -p "$(VERILATOR_DIRECTED_BUILD_DIR)/$(1)"; \
	build_key=$$(python3 "$(VERIFY_HOME)/../sim/scripts/build_cache.py" fingerprint --config /dev/null -- \
		$(call _verify_quote,$(VERILATOR) $(VERILATOR_DIRECTED_FLAGS)) \
		$(call _verify_quote,$(2) $(XSIM_RTL_LIBRARY) $(3) $(4) $(XSIM_COMMON_INCLUDES))); \
	model_dir="$(VERILATOR_DIRECTED_BUILD_DIR)/$(1)/obj-$$build_key"; \
	$(VERILATOR) $(VERILATOR_DIRECTED_FLAGS) \
		--timescale 1ns/1ps --top-module $(2) \
		$(subst -d ,-D,$(4)) \
		$(addprefix -I,$(patsubst -i%,%,$(XSIM_COMMON_INCLUDES))) \
		$(XSIM_RTL_LIBRARY) $(3) "$(XSIM_DIR)/$(call SHARED_TB_SOURCE,$(2))" \
		--Mdir "$$model_dir" -o $(2) \
		>"$(VERILATOR_DIRECTED_BUILD_DIR)/$(1)/build.log" 2>&1; \
	"$$model_dir/$(2)" $(5) \
		2>&1 | tee "$(VERILATOR_DIRECTED_BUILD_DIR)/$(1)/run.log"; \
	grep -q "PASS:" "$(VERILATOR_DIRECTED_BUILD_DIR)/$(1)/run.log" || { \
		echo "[verilator-directed] ERROR: $(2) did not report PASS"; exit 1; }; \
	echo "[verilator-directed] PASS $(1)"$(if $(strip $(6)),; $(6))
endef

define VERILATOR_DIRECTED_RUN
$(if $(filter xsim,$(DIRECTED_SIMULATOR)),\
$(call XSIM_RUN,$(1),$(2),$(3),$(4),$(5),$(6)),\
$(call VERILATOR_ONLY_RUN,$(1),$(2),$(3),$(4),$(5),$(6)))
endef

# Paired -rv32/-rv64 form: the target name selects XLEN and the build stem
# (verilator-foo-rv64 -> foo_rv64, with -d RAPT_RV64 prepended to the defines).
# $(1)=top/testbench, $(2)=DUT sources, $(3)=defines, $(4)=plusargs, $(5)=follow-up.
_verilator_xlen_stem = $(subst -,_,$(patsubst verilator-%,%,$@))
_verilator_xlen_def = $(if $(filter %-rv64,$@),-d RAPT_RV64)
VERILATOR_DIRECTED_XLEN_RUN = $(call VERILATOR_DIRECTED_RUN,$(_verilator_xlen_stem),$(1),$(2),\
	$(strip $(_verilator_xlen_def) $(3)),$(4),$(5))

.PHONY: verilator-directed verilator-directed-clean $(VERILATOR_DIRECTED_TARGETS)

verilator-directed: verilator-directed-registry-check $(VERILATOR_DIRECTED_TARGETS) ## Run selected module checks
	@echo "[verilator-directed] all $(words $(VERILATOR_DIRECTED_TARGETS)) checks passed"

# verilator-* rules that are aggregates or helpers rather than checks. Every
# other verilator-* rule is a directed check and runs in verilator-directed-all.
VERILATOR_DIRECTED_NONTEST := verilator-directed verilator-directed-all \
	verilator-directed-clean verilator-directed-registry-check verilator-execution-port-matrix

.PHONY: verilator-directed-all verilator-directed-registry-check _directed-registry-db
verilator-directed-all: verilator-directed-registry-check ## Run every defined directed module check
	+@checks="$$($(PYTHON) "$(VERIFY_HOME)/scripts/directed_registry.py" list)"; \
	$(MAKE) --no-print-directory $$checks && \
	echo "[verilator-directed-all] all $$(echo $$checks | wc -w) checks passed"

verilator-directed-registry-check: ## Reject gate entries without a rule; count ungated checks
	@$(PYTHON) "$(VERIFY_HOME)/scripts/directed_registry.py" check
	@$(PYTHON) "$(VERIFY_HOME)/scripts/test_directed_registry.py"

_directed-registry-db:
	@:


.PHONY: verilator-dpifree-middle-smoke
verilator-dpifree-middle-smoke: ## Exercise the parameterized commit monitor in the DPI-free whole-chip harness
	$(MAKE) -C "$(RAPTOR_HOME)/sim/tb" verilator-middle-smoke

# Whole-core elaboration checks keep physical execution resources independent
# from the ordered Decode/Rename/Dispatch/Commit widths.  Use separate build
# profiles so parallel invocations cannot invalidate one another's signatures.
.PHONY: verilator-execution-port-matrix verilator-execution-port-1 \
	verilator-execution-port-2 verilator-execution-port-3 \
	verilator-execution-port-relocated-system
verilator-execution-port-matrix: verilator-execution-port-1 verilator-execution-port-2 \
	verilator-execution-port-3 verilator-execution-port-relocated-system
verilator-execution-port-matrix: ## Lint whole core with 1/2/3 integer ports and relocated system capability
	$(PYTHON) "$(VERIFY_HOME)/scripts/integer_issue_ports_check.py" \
		--output "$(INTEGER_PORT_BUILD_DIR)" --ports 1 2 3 3 --system-ports 0 0 0 1
	@echo "[verilator-port-matrix] 1/2/3-port and relocated-system whole-core elaboration passed"

verilator-execution-port-1 verilator-execution-port-2 verilator-execution-port-3:
	+@set -e; port=$(lastword $(subst -, ,$@)); \
		mkdir -p "$(INTEGER_PORT_BUILD_DIR)"; \
		log="$(INTEGER_PORT_BUILD_DIR)/lint-port-$$port.log"; \
		if ! $(MAKE) -C $(NSIM_HOME) lint RAPT_CONFIG=default \
			BUILD_PROFILE=integer-ports-lint-$$port LINT_EXTRA=-Wno-fatal \
			VFLAGS="-DRAPT_INTEGER_ISSUE_PORTS=$$port" >"$$log" 2>&1; then \
			tail -80 "$$log"; exit 1; \
		fi; \
		warnings=$$(grep -c '^%Warning-' "$$log" || true); \
		report=$$(grep 'Built from' "$$log" | tail -1); \
		echo "[verilator-port-matrix] port=$$port warnings=$$warnings $${report#*- Verilator: }"

verilator-execution-port-relocated-system:
	+@set -e; \
		mkdir -p "$(INTEGER_PORT_BUILD_DIR)"; \
		log="$(INTEGER_PORT_BUILD_DIR)/lint-port-3-system-1.log"; \
		if ! $(MAKE) -C $(NSIM_HOME) lint RAPT_CONFIG=default \
			BUILD_PROFILE=integer-ports-lint-3-system-1 LINT_EXTRA=-Wno-fatal \
			VFLAGS="-DRAPT_INTEGER_ISSUE_PORTS=3 -DRAPT_INTEGER_SYSTEM_PORT=1" >"$$log" 2>&1; then \
			tail -80 "$$log"; exit 1; \
		fi; \
		warnings=$$(grep -c '^%Warning-' "$$log" || true); \
		report=$$(grep 'Built from' "$$log" | tail -1); \
		echo "[verilator-port-matrix] port=3 system=1 warnings=$$warnings $${report#*- Verilator: }"


verilator-l1i-width-window-4way: VERILATOR_DIRECTED_FLAGS += -GWays=4
verilator-l1i-width-window-8way: VERILATOR_DIRECTED_FLAGS += -GWays=8

WB_LINE_REFILL ?= 0
verilator-l1d-writeback-rv32 verilator-l1d-writeback-rv64: \
	VERILATOR_DIRECTED_FLAGS += -GWriteBack=1 -GLineRefill=$(WB_LINE_REFILL)
verilator-l1d-writeback-line-rv32 verilator-l1d-writeback-line-rv64 \
	verilator-l1d-merge-stress-rv32 verilator-l1d-merge-stress-rv64 verilator-l1d-refill-store-rv32 \
	verilator-l1d-refill-store-rv64: VERILATOR_DIRECTED_FLAGS += -GWriteBack=1 -GLineRefill=1
L1D_BSCAN_TRACE ?= 0
verilator-l1d-writeback-bscan-rv64: VERILATOR_DIRECTED_FLAGS += -GWriteBack=1 -GLineRefill=1 --trace

.PHONY: verilator-l1d-config-slices
verilator-l1d-config-slices: ## Lint all L1D geometries and full w4/w8 core slices in RV32/RV64
	python3 "$(VERIFY_HOME)/scripts/check_l1d_config_slices.py"

.PHONY: verilator-idu-zkt-rv32 verilator-idu-zkt-rv64
verilator-idu-zkt-rv32 verilator-idu-zkt-rv64:
	$(PYTHON) "$(VERIFY_HOME)/scripts/zkt_decode_vectors.py" \
		--xlen $(if $(findstring rv64,$@),64,32) --output "$(BUILD_DIR)/$@-vectors"
	$(call VERILATOR_DIRECTED_RUN,$(subst -,_,$@),tb_idu_zkt,,\
		$(if $(findstring rv64,$@),-d RAPT_RV64),\
		+vectors=$(abspath $(BUILD_DIR)/$@-vectors/vectors.txt))


define VERILATOR_PLIC_CONTRACT_RUN
	$(call VERILATOR_DIRECTED_RUN,router_plic_contract_rv$(1),tb_router_plic_contract,,\
		$(if $(filter 64,$(1)),-d RAPT_RV64,),,for case_id in 1 2 3 4 5 6; do \
		"$$model_dir/tb_router_plic_contract" +CASE=$$case_id \
		> "$(VERILATOR_DIRECTED_BUILD_DIR)/router_plic_contract_rv$(1)/case$$case_id.log" 2>&1; \
		grep 'PASS:' "$(VERILATOR_DIRECTED_BUILD_DIR)/router_plic_contract_rv$(1)/case$$case_id.log"; \
	done)
endef
.PHONY: verilator-router-plic-contract-rv32 verilator-router-plic-contract-rv64
verilator-router-plic-contract-rv32:
	$(call VERILATOR_PLIC_CONTRACT_RUN,32)
verilator-router-plic-contract-rv64:
	$(call VERILATOR_PLIC_CONTRACT_RUN,64)

.PHONY: verilator-plic-network-rv32 verilator-plic-network-rv64
verilator-plic-network-rv32 verilator-plic-network-rv64:
	$(call VERILATOR_DIRECTED_XLEN_RUN,tb_plic_network,,-d RAPT_ASSERT_EN,,for case_id in 1 2 3 4 5; do \
		"$$model_dir/tb_plic_network" +CASE=$$case_id \
		> "$(VERILATOR_DIRECTED_BUILD_DIR)/$(subst -,_,$(patsubst verilator-%,%,$@))/case$$case_id.log" 2>&1; \
		grep 'PASS:' "$(VERILATOR_DIRECTED_BUILD_DIR)/$(subst -,_,$(patsubst verilator-%,%,$@))/case$$case_id.log"; \
	done)
verilator-mdq-zkt-rv32 verilator-mdq-zkt-rv64: VERILATOR_DIRECTED_FLAGS += -CFLAGS -O0

verilator-rou-zkt-rv32 verilator-rou-zkt-rv64: VERILATOR_DIRECTED_FLAGS += -CFLAGS -O0

verilator-backend-recovery: VERILATOR_DIRECTED_FLAGS += -GRecoveryExercise=1
verilator-backend-recovery-rv64: VERILATOR_DIRECTED_FLAGS += -GRecoveryExercise=1 -DRAPT_RV64

verilator-superscalar-widths: verilator-width-1 verilator-width-2 verilator-width-3 \
	verilator-width-4 verilator-width-mixed verilator-width-contract verilator-width-odd

IQ_RECOVERY_MATRIX_TARGETS := verilator-iq-recovery-width3 verilator-iq-recovery-width3-rv64 \
                              verilator-iq-recovery-width4 verilator-iq-recovery-width4-rv64
.PHONY: $(IQ_RECOVERY_MATRIX_TARGETS)
$(IQ_RECOVERY_MATRIX_TARGETS): VERILATOR_DIRECTED_FLAGS += -CFLAGS -O0
$(IQ_RECOVERY_MATRIX_TARGETS):
	$(call VERILATOR_DIRECTED_RUN,$(subst -,_,$@),tb_iq_recovery_window,,\
		-d RAPT_ASSERT_EN -d RAPT_DISPATCH_WIDTH=$(if $(findstring width3,$@),3,4) \
		$(if $(findstring rv64,$@),-d RAPT_RV64),)
verilator-iq-recovery-window verilator-iq-recovery-window-rv64: VERILATOR_DIRECTED_FLAGS += -CFLAGS -O0
.PHONY: iq-reclaim-width-matrix
IQ_RECLAIM_WIDTH_TARGETS := verilator-iq-reclaim-single verilator-iq-reclaim-three verilator-iq-reclaim-six-rv64
verilator-iq-zkt-dependencies-rv32 verilator-iq-zkt-dependencies-rv64: VERILATOR_DIRECTED_FLAGS += -CFLAGS -O0

iq-reclaim-width-matrix: verilator-iq-reclaim-random verilator-iq-reclaim-random-rv64 $(IQ_RECLAIM_WIDTH_TARGETS)

.PHONY: iq-repair-lifecycle-matrix
iq-repair-lifecycle-matrix: verilator-iq-repair-three verilator-iq-repair-six-rv64

verilator-ras-pipeline:
	$(call VERILATOR_DIRECTED_RUN,ras_pipeline,tb_ras_pipeline,\
		$(wildcard $(RAPTOR_HOME)/rtl/core/frontend/branch_predictor/*.sv),-d RAPT_ASSERT_EN,)
	$(call VERILATOR_DIRECTED_RUN,ras_pipeline4,tb_ras_pipeline,\
		$(wildcard $(RAPTOR_HOME)/rtl/core/frontend/branch_predictor/*.sv),\
		-d RAPT_ASSERT_EN -d RAPT_DECODE_WIDTH=4 -d RAPT_COMMIT_WIDTH=4,)
	$(call VERILATOR_DIRECTED_RUN,ras_nested,tb_ras_pipeline, \
		$(wildcard $(RAPTOR_HOME)/rtl/core/frontend/branch_predictor/*.sv), \
		-d RAPT_ASSERT_EN -GRasDepth=16,)

verilator-predict-history-pipeline:
	$(call VERILATOR_DIRECTED_RUN,predict_history_pipeline,tb_predict_history_pipeline,\
		$(wildcard $(RAPTOR_HOME)/rtl/core/frontend/branch_predictor/*.sv),\
		-d RAPT_ASSERT_EN -d RAPT_DECODE_WIDTH=4 -d RAPT_COMMIT_WIDTH=4,)
	$(call VERILATOR_DIRECTED_RUN,predict_history_pipeline_rv64,tb_predict_history_pipeline,\
		$(wildcard $(RAPTOR_HOME)/rtl/core/frontend/branch_predictor/*.sv),\
		-d RAPT_ASSERT_EN -d RAPT_RV64 -d RAPT_DECODE_WIDTH=4 -d RAPT_COMMIT_WIDTH=2,)

verilator-directed-clean: ## Clean portable Verilator directed-check artifacts
	rm -rf $(VERILATOR_DIRECTED_BUILD_DIR)


.PHONY: verilator-ptw-kill-drain-rv32
verilator-ptw-kill-drain-rv32: verilator-ptw-kill-drain


.PHONY: pmp-capacity-check
pmp-capacity-check: nemu-pmp-capacity-check \
	verilator-csr-pmp-warl-rv32 verilator-csr-pmp-warl-rv64 \
	verilator-csr-pmp-lock-rv32 verilator-csr-pmp-lock-rv64 \
	verilator-pmp-permissions-rv32 verilator-pmp-permissions-rv64 \
	verilator-pmp-reset-napot-rv32 verilator-pmp-reset-napot-rv64 \
	verilator-idu-csr-addresses-rv32 verilator-idu-csr-addresses-rv64 \
	verilator-l1d-pmp-shared-rv32 verilator-l1d-pmp-shared-rv64


.PHONY: verilator-bit-decode-alu-rv32 verilator-bit-decode-alu-rv64
verilator-bit-decode-alu-rv32 verilator-bit-decode-alu-rv64:
	$(PYTHON) "$(VERIFY_HOME)/scripts/bit_alu_vectors.py" \
		--xlen $(if $(findstring rv64,$@),64,32) --output "$(BUILD_DIR)/$@-vectors"
	$(call VERILATOR_DIRECTED_RUN,$(subst -,_,$@),tb_bit_decode_alu,,\
		$(if $(findstring rv64,$@),-d RAPT_RV64),\
		+vectors=$(abspath $(BUILD_DIR)/$@-vectors/vectors.txt))


# One decoder build per XLEN covers both exhaustive legality matrices.
.PHONY: verilator-compressed-register-legality-rv32 verilator-compressed-register-legality-rv64 \
	verilator-compressed-zero-immediate-rv32 verilator-compressed-zero-immediate-rv64
verilator-compressed-register-legality-rv32 verilator-compressed-zero-immediate-rv32: verilator-compressed-legality-rv32
verilator-compressed-register-legality-rv64 verilator-compressed-zero-immediate-rv64: verilator-compressed-legality-rv64

.PHONY: compressed-assembler-rv32 compressed-assembler-rv64
compressed-assembler-rv32 compressed-assembler-rv64:
	$(PYTHON) "$(VERIFY_HOME)/scripts/compressed_assembler_check.py" \
		--xlen $(if $(filter %-rv64,$@),64,32) --output "$(BUILD_DIR)/$@"

.PHONY: compressed-breakpoint-rv32 compressed-breakpoint-rv64
compressed-breakpoint-rv32: $(NPC_BIN_32) $(BUILD_DIR)/mrom-rv32/mrom-data.bin
compressed-breakpoint-rv64: $(NPC_BIN_64) $(BUILD_DIR)/mrom-rv64/mrom-data.bin
compressed-breakpoint-rv32 compressed-breakpoint-rv64:
	$(PYTHON) "$(VERIFY_HOME)/scripts/compressed_breakpoint_check.py" \
		--xlen $(if $(filter %-rv64,$@),64,32) \
		--npc "$(if $(filter %-rv64,$@),$(NPC_BIN_64),$(NPC_BIN_32))" \
		--mrom "$(BUILD_DIR)/mrom-rv$(if $(filter %-rv64,$@),64,32)/mrom-data.bin" \
		--gcc "$(CC)" --objcopy "$(CROSS_COMPILE)objcopy" --output "$(BUILD_DIR)/$@"

.PHONY: verilator-compressed-expansion-rv32 verilator-compressed-expansion-rv64
verilator-compressed-expansion-rv32 verilator-compressed-expansion-rv64:
	$(PYTHON) "$(VERIFY_HOME)/scripts/compressed_vectors.py" \
		--xlen $(if $(findstring rv64,$@),64,32) --output "$(BUILD_DIR)/$@-vectors"
	$(call VERILATOR_DIRECTED_RUN,$(subst -,_,$@),tb_compressed_expansion,,\
		$(if $(findstring rv64,$@),-d RAPT_RV64),\
		+vectors=$(abspath $(BUILD_DIR)/$@-vectors/vectors.txt))

L1I_DATA_SEED ?= 1

# Follow the preset policy without a WriteBack parameter override.
verilator-wb-ptw-rv32 verilator-wb-ptw-rv64: VERILATOR_DIRECTED_FLAGS += -GWriteBack=1

# Full-capacity checks follow the configured default L1 geometry (sets/ways/line).

verilator-cache-stream-wb-rv32 verilator-cache-stream-wb-rv64 verilator-cache-stream-wb-l2-rv32 \
	verilator-cache-stream-wb-l2-rv64: VERILATOR_DIRECTED_FLAGS += -GWriteBack=1
verilator-cache-stream-rv32 verilator-cache-stream-rv64 verilator-cache-stream-l2-rv32 \
	verilator-cache-stream-l2-rv64 verilator-cache-stream-rnp-rv32: VERILATOR_DIRECTED_FLAGS += -GWriteBack=0

# Both XLEN modes use the production default-w4 preset and independent directed benches.
.PHONY: w4-scaling
w4-scaling:
	+$(MAKE) --no-print-directory XSIM_RAPT_CONFIG=default-w4 \
		verilator-iq-cdb-wake-rv32 verilator-iq-cdb-wake-rv64 \
		verilator-sq-forward-ring-rv32 verilator-sq-forward-ring-rv64 \
		verilator-muldiv-flush-reuse \
		verilator-frontend-recovery-stage-rv32 verilator-frontend-recovery-stage-rv64

verilator-l2tlb-l1i-epoch-rv32 verilator-l2tlb-l1i-epoch-rv64: override VERILATOR_DIRECTED_FLAGS += -GL2Tlb=1
verilator-l2tlb-l1i-sret-rv32 verilator-l2tlb-l1i-sret-rv64: override VERILATOR_DIRECTED_FLAGS += -GL2Tlb=1
verilator-l2tlb-cbo-rv32 verilator-l2tlb-cbo-rv64: override VERILATOR_DIRECTED_FLAGS += -GL2Tlb=1

verilator-wb-mshr-l2-rv32 verilator-wb-mshr-l2-rv64: override XSIM_COMMON_INCLUDES := \
	$(subst /configs/$(XSIM_RAPT_CONFIG),/configs/default-l2,$(XSIM_COMMON_INCLUDES))
