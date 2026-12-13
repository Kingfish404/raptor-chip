# ============================================================================
# Coverage, Formal Proofs, FPU Units, JTAG, UVM and Logic Checks
# ============================================================================
# Included by verification/Makefile.

# ============================================================================
# Verilator Coverage
# ============================================================================
NPC_ARCH_COV := riscv32-npc
ifeq ($(ISA),rv64)
  NPC_ARCH_COV := riscv64-npc
endif

COV_FUZZ_SEED       ?= 123## Fuzz seed used by coverage-run
COV_FUZZ_NUM        ?= 40## Fuzz test count used by coverage-run
COV_FUZZ_LEN        ?= 200## Fuzz test length used by coverage-run
COV_MICROBENCH_ARGS ?= test## Microbench mainargs used by coverage-run
COV_PK_TIMEOUT      ?= 600## Wall-clock timeout for each pk coverage workload
COV_COREMARK_ITERATIONS ?= 1## Coverage needs one CoreMark control-flow pass
COV_MEMTEST_WORDS   ?= 512## Run all memtest algorithms on a coverage-sized buffer
COV_IRQ_REPEATS     ?= 12## Repeat short directed IRQ tests past coverage hit threshold
COV_LINE_MIN        ?= 80.0## Minimum accepted aggregate HDL line coverage
COV_BUILD_PROFILE   ?= $(RAPT_CONFIG)-coverage## Isolate instrumented NPC artifacts
COV_NPC_BIN         := $(NSIM_HOME)/build/$(COV_BUILD_PROFILE)/$(if $(filter rv64,$(ISA)),riscv64,riscv32)-npc-sim

define RUN_AND_SAVE_COVERAGE
	@echo "[coverage] Running $(1) workload..."
	@set -o pipefail; \
		mkdir -p "$(COV_DIR)/raw"; \
		raw_dir=$$(mktemp -d "$(COV_DIR)/raw/$(1).XXXXXX") || exit 1; status=0; \
		RAPT_COVERAGE_DIR="$$raw_dir" $(2) 2>&1 \
			| tee "$(COV_DIR)/$(1).log" || status=$$?; \
		shopt -s nullglob; coverage_files=("$$raw_dir"/*.dat); \
		if [ $${#coverage_files[@]} -gt 0 ]; then \
			if verilator_coverage --write "$(COV_DIR)/coverage_$(1).dat" \
				"$${coverage_files[@]}"; then \
				echo "[coverage] Merged $${#coverage_files[@]} run(s): $(COV_DIR)/coverage_$(1).dat"; \
			else \
				echo "[coverage] ERROR: failed to merge $(1) data"; status=1; \
			fi; \
		else \
			echo "[coverage] ERROR: $(1) did not produce coverage data"; status=1; \
		fi; \
		exit $$status
endef

.PHONY: coverage coverage-build coverage-run coverage-run-coremark \
	coverage-run-coremark-pk coverage-run-hello-pk coverage-run-isa-tests-pk \
	coverage-run-memory-pk coverage-run-algo-pk coverage-run-security-pk \
	coverage-run-microbench coverage-run-fp coverage-run-fp-directed \
	coverage-run-irq coverage-run-jtag coverage-run-fuzz coverage-run-sigtest \
	coverage-report coverage-clean check-coverage-bin

coverage: coverage-build ## Full coverage flow
	@status=0; \
		$(MAKE) --no-print-directory coverage-run || status=$$?; \
		$(MAKE) --no-print-directory coverage-report || status=$$?; \
		exit $$status

COV_VERILATOR_EXTRA := --coverage-line -Wno-UNOPTFLAT

coverage-build: ## Build NPC with coverage instrumentation
	@echo "[coverage] Building NPC with --coverage-line..."
	$(MAKE) -C $(NSIM_HOME) o2_difftest_defconfig RAPT_CONFIG=$(RAPT_CONFIG) \
		BUILD_PROFILE=$(COV_BUILD_PROFILE) VFLAGS="$(VFLAGS)"
	# Coverage build: disable RTL SVA (RAPT_SIM_ASSERT=0) and use line-only
	# coverage. `--coverage-toggle` was observed to crash the simulator on CI
	# during microbench (queen) due to combined memory pressure with toggle
	# counters on a design that has UNOPTFLAT loops. Line coverage is enough
	# to track structural coverage of RTL.
	+$(MAKE) -C $(NSIM_HOME) $(SUBMAKE_JOBS) RAPT_CONFIG=$(RAPT_CONFIG) BUILD_PROFILE=$(COV_BUILD_PROFILE) \
		VFLAGS="$(VFLAGS)" RAPT_SIM_ASSERT=0 \
		VERILATOR_EXTRA="$(COV_VERILATOR_EXTRA)"

coverage-run: ## Run test suite to collect coverage
	@mkdir -p $(COV_DIR)
	@rm -rf $(COV_DIR)/raw
	@rm -f $(COV_DIR)/coverage_*.dat $(COV_DIR)/coverage.dat \
		$(NSIM_HOME)/coverage*.dat $(VERIFY_HOME)/coverage*.dat
	@echo "================================================================"
	@echo "[coverage] Running tests to collect coverage"
	@echo "  ISA:    $(ISA)"
	@echo "  Output: $(COV_DIR)"
	@echo "================================================================"
	@status=0; failed=""; \
		for target in coverage-run-coremark coverage-run-coremark-pk \
			coverage-run-hello-pk coverage-run-isa-tests-pk \
			coverage-run-memory-pk coverage-run-algo-pk coverage-run-security-pk \
			coverage-run-microbench coverage-run-fp coverage-run-fp-directed \
			coverage-run-irq coverage-run-jtag \
			coverage-run-fuzz coverage-run-sigtest; do \
			if ! $(MAKE) --no-print-directory "$$target"; then \
				status=1; failed="$$failed $${target#coverage-run-}"; \
			fi; \
		done; \
		if [ $$status -eq 0 ]; then \
			echo "[coverage] All workloads completed successfully."; \
		else \
			echo "[coverage] Workloads with failures:$$failed"; \
		fi; \
		exit $$status
	@ls -la "$(COV_DIR)/"coverage_*.dat 2>/dev/null || \
		echo "[coverage] No coverage_*.dat files found (coverage build may be needed)"

# app/ (pk mode) ISA64 flag: rv64 -> 1, rv32 -> empty (unset)
APP_ISA64 := $(if $(filter rv64,$(ISA)),1,)

# All coverage-run-* targets must propagate the same simulation and Verilator
# flags that `coverage-build` used. Recursive workload Makefiles can otherwise
# rebuild the simulator without coverage instrumentation.
COV_PASS_ENV := RAPT_CONFIG=$(RAPT_CONFIG) BUILD_PROFILE=$(COV_BUILD_PROFILE) \
	NPC_BIN=$(COV_NPC_BIN) PK_BUILD_PROFILE=coverage \
	RAPT_SIM_ASSERT=0 SKIP_CONFIG_INVALIDATION=1 \
	VERILATOR_EXTRA="$(COV_VERILATOR_EXTRA)"

# Require the expected profile/XLEN binary before running a coverage workload.
# BUILD_PROFILE must match coverage-build so the run retains instrumentation.
.PHONY: check-coverage-bin
check-coverage-bin:
	@if [ ! -x "$(COV_NPC_BIN)" ]; then \
		echo "[coverage] ERROR: simulator $(COV_NPC_BIN) not found."; \
		echo "[coverage]        Run 'make -C verification coverage-build' first"; \
		echo "[coverage]        (check BUILD_PROFILE, XLEN, and the coverage-build configuration)."; \
		exit 1; \
	fi

coverage-run-coremark: check-coverage-bin ## Run only coremark coverage workload
	$(MAKE) -C $(AM_KERNELS)/benchmarks/coremark_eembc ARCH=$(NPC_ARCH_COV) clean
	$(call RUN_AND_SAVE_COVERAGE,coremark,\
		$(MAKE) -C $(AM_KERNELS)/benchmarks/coremark_eembc ARCH=$(NPC_ARCH_COV) run \
		ITERATIONS=$(COV_COREMARK_ITERATIONS) ARGS="-b -n -t $(COV_PK_TIMEOUT)" \
		VFLAGS="$(VFLAGS)" $(COV_PASS_ENV))

coverage-run-coremark-pk: check-coverage-bin ## Run coremark under pk (app/) for coverage
	$(MAKE) -C $(RAPTOR_HOME)/app/benchmarks/coremark ISA64=$(APP_ISA64) clean
	$(call RUN_AND_SAVE_COVERAGE,coremark-pk,\
		$(MAKE) -C $(RAPTOR_HOME)/app coremark-sim ISA64=$(APP_ISA64) \
		ITERATIONS=$(COV_COREMARK_ITERATIONS) ARGS="-b -n -t $(COV_PK_TIMEOUT)" \
		VFLAGS="$(VFLAGS)" $(COV_PASS_ENV) DIFF_REF_SO=)

coverage-run-hello-pk: check-coverage-bin ## Run hello under pk (app/) for coverage
	$(call RUN_AND_SAVE_COVERAGE,hello-pk,\
		$(MAKE) -C $(RAPTOR_HOME)/app hello-sim ISA64=$(APP_ISA64) \
		ARGS="-b -n -t $(COV_PK_TIMEOUT)" VFLAGS="$(VFLAGS)" $(COV_PASS_ENV) DIFF_REF_SO=)

coverage-run-isa-tests-pk: check-coverage-bin ## Run ISA tests under pk (app/) for coverage
	$(call RUN_AND_SAVE_COVERAGE,isa-tests-pk,\
		$(MAKE) -C $(RAPTOR_HOME)/app isa-tests-sim ISA64=$(APP_ISA64) \
		ARGS="-b -n -t $(COV_PK_TIMEOUT)" VFLAGS="$(VFLAGS)" $(COV_PASS_ENV) DIFF_REF_SO=)

coverage-run-memory-pk: check-coverage-bin ## Run memory subsystem tests under pk
	$(MAKE) -C $(RAPTOR_HOME)/app/tests/memory clean
	$(call RUN_AND_SAVE_COVERAGE,memory-pk,\
		$(MAKE) -C $(RAPTOR_HOME)/app memory-tests-sim ISA64=$(APP_ISA64) \
		MEMTEST_WORDS=$(COV_MEMTEST_WORDS) ARGS="-b -n -t $(COV_PK_TIMEOUT)" \
		VFLAGS="$(VFLAGS)" $(COV_PASS_ENV) DIFF_REF_SO=)

coverage-run-algo-pk: check-coverage-bin ## Run algorithm tests under pk
	$(call RUN_AND_SAVE_COVERAGE,algo-pk,\
		$(MAKE) -C $(RAPTOR_HOME)/app algo-tests-sim ISA64=$(APP_ISA64) \
		ARGS="-b -n -t $(COV_PK_TIMEOUT)" VFLAGS="$(VFLAGS)" $(COV_PASS_ENV) DIFF_REF_SO=)

coverage-run-security-pk: check-coverage-bin ## Run cache and speculation tests under pk
	$(call RUN_AND_SAVE_COVERAGE,security-pk,\
		$(MAKE) -C $(RAPTOR_HOME)/app security-tests-sim ISA64=$(APP_ISA64) \
		SECURITY_SIM_FAST=1 ARGS="-b -n -t $(COV_PK_TIMEOUT)" \
		VFLAGS="$(VFLAGS)" $(COV_PASS_ENV) DIFF_REF_SO=)

coverage-run-microbench: check-coverage-bin ## Run only microbench coverage workload
	$(call RUN_AND_SAVE_COVERAGE,microbench,\
		$(MAKE) -C $(AM_KERNELS)/benchmarks/microbench ARCH=$(NPC_ARCH_COV) run \
		ARGS="-b -n -t $(COV_PK_TIMEOUT)" mainargs=$(COV_MICROBENCH_ARGS) \
		VFLAGS="$(VFLAGS)" $(COV_PASS_ENV))

FP_COVERAGE_TARGETS := npc-arith npc-d-arith npc-minmax npc-compare \
	npc-convert npc-fma npc-divsqrt npc-fcsr npc-rm-illegal npc-fs \
	npc-fs-mem npc-compressed-mem

coverage-run-fp: check-coverage-bin ## Run RV32 F/D architectural tests for FEU coverage
	$(call RUN_AND_SAVE_COVERAGE,fp,$(MAKE) -C $(RAPTOR_HOME)/app/tests/fp \
		ISA=rv32 NPC_VFLAGS= NPC_ARGS="-b -n -t 60 --no-lightsss" \
		$(COV_PASS_ENV) $(FP_COVERAGE_TARGETS))

coverage-run-fp-directed: check-coverage-bin ## Run directed S/D/H floating-point coverage
	$(call RUN_AND_SAVE_COVERAGE,fp-directed,$(MAKE) -C $(RAPTOR_HOME)/app/tests/fp \
		ISA=rv32 NPC_VFLAGS= NPC_ARGS="-b -n -t 60 --no-lightsss" \
		$(COV_PASS_ENV) npc-coverage)

coverage-run-irq: check-coverage-bin ## Run directed PLIC/CLINT/PMP/interrupt paths
	$(call RUN_AND_SAVE_COVERAGE,irq,$(MAKE) -C $(RAPTOR_HOME)/app/tests/irq \
		ISA64=0 IRQ_REPEATS=$(COV_IRQ_REPEATS) \
		NPC_ARGS="-b -n -t 30 --no-lightsss --trap-on-ebreak" \
		$(COV_PASS_ENV) npc-coverage)

coverage-run-jtag: check-coverage-bin ## Run DTM/DM compliance probe for debug coverage
	$(call RUN_AND_SAVE_COVERAGE,jtag,$(COV_NPC_BIN) --jtag-selftest \
		+verilator+coverage+file+$(COV_DIR)/raw/jtag/coverage-jtag.dat)

coverage-run-fuzz: check-coverage-bin ## Run only fuzz coverage workload
	$(call RUN_AND_SAVE_COVERAGE,fuzz,\
		$(MAKE) --no-print-directory fuzz SEED=$(COV_FUZZ_SEED) FUZZ_NUM=$(COV_FUZZ_NUM) \
		FUZZ_LEN=$(COV_FUZZ_LEN) TIMEOUT=$(TIMEOUT) $(COV_PASS_ENV))

coverage-run-sigtest: check-coverage-bin ## Run only sigtest coverage workload
	$(call RUN_AND_SAVE_COVERAGE,sigtest,$(MAKE) --no-print-directory sigtest TIMEOUT=$(TIMEOUT) $(COV_PASS_ENV))

coverage-report: ## Generate coverage report
	@echo "[coverage] Generating report..."
	@if ls $(COV_DIR)/coverage_*.dat 1>/dev/null 2>&1; then \
		verilator_coverage --write $(COV_DIR)/merged.dat \
			$(COV_DIR)/coverage_*.dat; \
		verilator_coverage --report summary $(COV_DIR)/merged.dat \
			| tee $(COV_DIR)/summary.log; \
		verilator_coverage --annotate $(COV_DIR)/annotated \
			$(COV_DIR)/merged.dat 2>/dev/null; \
		echo "[coverage] Report at $(COV_DIR)/annotated/"; \
		line_pct=$$(awk '/^[[:space:]]*line[[:space:]]*:/ { gsub(/%/, "", $$3); print $$3 }' $(COV_DIR)/summary.log); \
		awk -v actual="$$line_pct" -v minimum="$(COV_LINE_MIN)" \
			'BEGIN { if (actual + 0 < minimum + 0) { \
				printf "[coverage] ERROR: HDL line coverage %.1f%% is below %.1f%%\n", \
					actual, minimum; exit 1 } \
				printf "[coverage] HDL line coverage %.1f%% meets %.1f%% minimum\n", \
					actual, minimum }'; \
	else \
		echo "[coverage] No coverage_*.dat files found. Run coverage-run first."; \
		exit 1; \
	fi

coverage-clean: ## Clean coverage artifacts
	rm -rf $(COV_DIR)


# ============================================================================
# Formal Verification (delegates to formal/Makefile)
# ============================================================================
FORMAL_DIR := $(VERIFY_HOME)/formal

.PHONY: formal formal-setup formal-bus formal-ieu-alu formal-ieu-mul \
	formal-pmp formal-pmp-monolithic formal-zkt formal-plru formal-clint \
	formal-plic formal-dtm formal-divsqrt formal-rvfi formal-rvfi-gen formal-rvfi-check formal-rvfi-clean formal-clean

formal-setup: ## Install oss-cad-suite (yosys, sby, solvers)
	$(MAKE) -C $(FORMAL_DIR) setup

formal-bus: ## Formal: verify AXI bus properties
	$(MAKE) -C $(FORMAL_DIR) formal_bus

FORMAL_MEMORY_PROGRESS_TIMEOUT ?= 600
.PHONY: formal-memory-progress formal-memory-progress-negative
formal-memory-progress: ## Formal: bounded L1D/bus progress and collision/escape witnesses
	$(PYTHON) scripts/memory_progress_formal.py \
		--output "$(BUILD_DIR)/memory-progress/bounded" \
		--timeout $(FORMAL_MEMORY_PROGRESS_TIMEOUT)
	$(PYTHON) scripts/memory_progress_formal.py --mode cover \
		--output "$(BUILD_DIR)/memory-progress/cover" \
		--timeout $(FORMAL_MEMORY_PROGRESS_TIMEOUT)

.PHONY: formal-memory-progress-merge-l2 formal-cache-overlap
formal-memory-progress: formal-memory-progress-merge-l2
formal-memory-progress-merge-l2:
	$(PYTHON) scripts/memory_progress_formal.py --merge-l2 \
	    --output "$(BUILD_DIR)/merge-l2/bounded" --timeout $(FORMAL_MEMORY_PROGRESS_TIMEOUT)
	$(PYTHON) scripts/memory_progress_formal.py --merge-l2 --mode cover \
	    --output "$(BUILD_DIR)/merge-l2/cover" --timeout $(FORMAL_MEMORY_PROGRESS_TIMEOUT)

formal-cache-overlap: ## Prove victim FIFO line ownership and L2 read/write port interlocks
	mkdir -p "$(BUILD_DIR)/cache-overlap"
	cd formal && ./sby -f --prefix "$(abspath $(BUILD_DIR))/cache-overlap/wb" l1d_wb_lines.sby
	cd formal && ./sby -f -j 1 --prefix "$(abspath $(BUILD_DIR))/cache-overlap/l2" l2_rw_order.sby

formal-memory-progress-negative: ## Require the isolated old refill gate to fail a progress assertion
	$(PYTHON) scripts/memory_progress_formal.py --mode bmc --negative-control \
		--output "$(BUILD_DIR)/memory-progress/negative" \
		--timeout $(FORMAL_MEMORY_PROGRESS_TIMEOUT)

formal-ieu-mul: ## Formal: verify IEU multiplier
	$(MAKE) -C $(FORMAL_DIR) formal_ieu_mul

.PHONY: formal-ieu-div formal-ieu-muldiv
formal-ieu-div: ## Prove RV32/RV64 DIV/REM values, W forms, ownership and completion
	$(MAKE) -C $(FORMAL_DIR) formal_ieu_div

formal-ieu-muldiv: ## Prove mixed RV32/RV64 MUL/DIV values, arbitration and cancellation
	$(MAKE) -C $(FORMAL_DIR) formal_ieu_muldiv

.PHONY: formal-rvfi-metadata formal-rvfi-platform formal-rou-rvfi formal-rou-rvfi-composed
.PHONY: formal-cache-nru
formal-cache-nru: ## Prove NRU replacement priority, epoch renewal and invalidation
	$(MAKE) -C $(FORMAL_DIR) formal_cache_nru

.PHONY: formal-recovery-pending formal-stream-queue
formal-recovery-pending: ## Prove masked recovery selection and stale-owner cancellation
	$(MAKE) -C $(FORMAL_DIR) formal_recovery_pending

formal-stream-queue: ## Prove banked/BRAM stream queue transport against flop reference
	$(MAKE) -C $(FORMAL_DIR) formal_stream_queue

.PHONY: formal-rou-retire
formal-rou-retire: ## Prove actual retirement banks and serialized immediate transport
	$(MAKE) -C $(FORMAL_DIR) formal_rou_retire

.PHONY: formal-l1d-bop
formal-l1d-bop: ## Prove RV32/RV64 prefetch address, leaf and epoch ownership
	mkdir -p "$(BUILD_DIR)/l1d-bop"
	cd formal && ./sby -f --prefix "$(abspath $(BUILD_DIR))/l1d-bop/bop" l1d_bop.sby

.PHONY: formal-l1d-data
formal-l1d-data: ## Prove diagonal L1D data mapping for every production geometry
	$(MAKE) -C $(FORMAL_DIR) formal_l1d_data

.PHONY: formal-prf formal-prf-zero
formal-prf: ## Check PRF x0, physical data/state history and late-read forwarding
	$(MAKE) -C $(FORMAL_DIR) formal_prf

formal-prf-zero: ## Prove the PRF architectural/debug x0 reset contract
	$(MAKE) -C $(FORMAL_DIR) formal_prf_zero

formal-rvfi-metadata: ## Prove RVFI fault effects, order numbering and compressed HINT metadata
	$(MAKE) -C $(FORMAL_DIR) formal_rvfi_metadata

formal-rvfi-platform: ## Qualify the default/formal Bare physical PMA reference
	$(MAKE) -C $(FORMAL_DIR) formal_rvfi_platform

formal-rou-rvfi: ## Prove actual ROU/RVFI memory transport and retirement prefix
	$(MAKE) -C $(FORMAL_DIR) formal_rou_rvfi

formal-rou-rvfi-composed: ## Prove ROU/RVFI transport with audited cuts and uncut activation
	$(MAKE) -C $(FORMAL_DIR) formal_rou_rvfi_composed

FORMAL_SCOPE_OUTPUT ?= $(or $(TMPDIR),/tmp)/raptor-formal/scope
FORMAL_RECEIPTS ?=
FORMAL_RECEIPT_INDEXES ?=
FORMAL_CONTRACT_REVIEW ?=
.PHONY: formal-scope formal-signoff formal-vpu-memory-response formal-sram
formal-scope: ## Inventory all RTL units, interfaces and supported configuration profiles

formal-signoff: ## Fail unless reviewed contracts and current whole-RTL proof evidence close
formal-scope formal-signoff:
	$(PYTHON) scripts/formal_scope.py scope --output "$(FORMAL_SCOPE_OUTPUT)" \
	  $(if $(filter formal-signoff,$@),--signoff) \
	  $(if $(FORMAL_CONTRACT_REVIEW),--contract-review "$(FORMAL_CONTRACT_REVIEW)",) \
	  $(if $(FORMAL_RECEIPT_INDEXES),--receipt-index \
	    $(foreach index,$(FORMAL_RECEIPT_INDEXES),"$(index)")) \
	  --receipts $(foreach receipt,$(FORMAL_RECEIPTS),"$(receipt)")

formal-vpu-memory-response: ## Prove RV32/RV64 stale vector-memory response payload isolation
	$(MAKE) -C vpu memory-response-formal

formal-sram: ## Prove all registered 1RW SRAM shapes, masks, read latency and output hold
	$(MAKE) -C $(FORMAL_DIR) formal_sram

formal-ieu-alu: ## Formal: verify RV32/RV64 IEU ALU and bit-manipulation operations
	$(MAKE) -C $(FORMAL_DIR) formal_ieu_alu

.PHONY: formal-ioq-owner
formal-ioq-owner: ## Formal: prove IOQ dispatch/response provenance and single completion
	$(MAKE) -C $(FORMAL_DIR) formal_ioq_owner

.PHONY: formal-ioq-store formal-axi-r-buffer
formal-ioq-store: ## Formal: prove owned store operands, AMO bytes and sampled SC decisions
	$(MAKE) -C $(FORMAL_DIR) formal_ioq_store

formal-axi-r-buffer: ## Prove AXI R buffering, bypass, reset and request/B passthrough
	$(MAKE) -C $(FORMAL_DIR) formal_axi_r_buffer

formal-pmp: ## Formal: prove RV32/RV64 PMP per entry, then compose priority/permissions
	$(MAKE) -C $(FORMAL_DIR) formal_pmp_composed

formal-pmp-monolithic: ## Formal: single-model PMP proof (RV32 ~12 min, RV64 much longer)
	$(MAKE) -C $(FORMAL_DIR) formal_pmp

formal-zkt: ## Formal: Zkt operand-independent MUL, MUL/DIV port, ALU and CDB timing
	$(MAKE) -C $(FORMAL_DIR) zkt-mul zkt-muldiv zkt-alu-ports zkt-cdb

formal-plru: ## Formal: verify 2/4/8-way PLRU replacement
	$(MAKE) -C $(FORMAL_DIR) formal_plru

formal-clint: ## Formal: verify CLINT timer and software-interrupt semantics
	$(MAKE) -C $(FORMAL_DIR) formal_clint

formal-plic: ## Formal: verify PLIC arbitration and gateway lifecycle
	$(MAKE) -C $(FORMAL_DIR) formal_plic

formal-dtm: ## Formal: verify the single-clock JTAG TAP and DMI transport
	$(MAKE) -C $(FORMAL_DIR) formal_dtm

.PHONY: formal-debug
formal-debug: ## Formal: debug/SBA faults, AXI drain and precise ROU admission
	$(MAKE) -C $(FORMAL_DIR) formal_debug

formal-divsqrt: ## Formal: verify FPU divide/square-root control contract
	$(MAKE) -C $(FORMAL_DIR) formal_divsqrt

formal: formal-ieu-alu formal-ieu-muldiv formal-pmp formal-zkt formal-plru \
	formal-memory-progress \
	formal-clint formal-plic formal-dtm formal-bus formal-divsqrt formal-sram \
	formal-vpu-memory-response formal-rvfi-metadata formal-rvfi-platform formal-cache-nru \
	formal-recovery-pending formal-stream-queue formal-rou-retire \
	formal-l1d-bop formal-l1d-data formal-prf formal-axi-r-buffer formal-debug ## Run standalone checks

formal-rvfi-gen: ## Formal: generate riscv-formal checks (auto-clones repo)
	$(MAKE) -C $(FORMAL_DIR) formal_rvfi_gen

formal-rvfi: ## Formal: run all 150 riscv-formal RVFI checks
	$(MAKE) -C $(FORMAL_DIR) formal_rvfi

formal-rvfi-check: ## Formal: run single RVFI check (CHECK=insn_add_ch0)
	$(MAKE) -C $(FORMAL_DIR) formal_rvfi_check CHECK=$(CHECK)

formal-rvfi-clean: ## Formal: clean generated RVFI checks
	$(MAKE) -C $(FORMAL_DIR) formal_rvfi_clean

formal-clean: ## Formal: clean all formal artifacts
	$(MAKE) -C $(FORMAL_DIR) formal_rvfi_clean

# ============================================================================
# FPU Component Verification (Verilator)
# ============================================================================
FPU_TB_DIR := $(VERIFY_HOME)/xsim/fpu

.PHONY: unit-fpu unit-fpu-addsub unit-fpu-mul unit-fpu-fma \
	unit-fpu-convert unit-fpu-int-to-fp unit-fpu-half unit-fpu-divsqrt unit-clean

unit-fpu: ## Unit: run all FPU RTL component tests
	$(MAKE) -C $(FPU_TB_DIR) all

unit-fpu-addsub: ## Unit: run FPU add/sub differential test
	$(MAKE) -C $(FPU_TB_DIR) addsub

unit-fpu-mul: ## Unit: run FPU multiply differential test
	$(MAKE) -C $(FPU_TB_DIR) mul

unit-fpu-fma: ## Unit: run FPU FMA directed regression
	$(MAKE) -C $(FPU_TB_DIR) fma

unit-fpu-convert: ## Unit: run FPU format-conversion differential test
	$(MAKE) -C $(FPU_TB_DIR) convert

unit-fpu-int-to-fp: ## Unit: run integer-to-FP differential test
	$(MAKE) -C $(FPU_TB_DIR) int_to_fp

unit-fpu-divsqrt: ## Unit: run FPU divide/sqrt differential test
	$(MAKE) -C $(FPU_TB_DIR) divsqrt

unit-fpu-half: ## Unit: verify Zfhmin binary16 conversions and NaN boxing
	$(MAKE) -C $(FPU_TB_DIR) half

unit-clean: ## Unit: clean RTL unit-test artifacts
	$(MAKE) -C $(FPU_TB_DIR) clean

# ============================================================================
# JTAG / RISC-V Debug verification
# ============================================================================
# Layer 1 (selftest)  - 23-point in-tree DTM/DM compliance probe (runs today).
# Layer 2 (debug-tests) - upstream riscv-tests/debug GDB suite (P1-blocked;
#                          target prints a checklist and exits 1 until the
#                          OpenOCD bridge + halt/resume infra exists).
# See verification/jtag/README.md for the full coverage matrix and gap list.
JTAG_DIR := $(VERIFY_HOME)/jtag

.PHONY: jtag jtag-selftest jtag-debug-tests-setup jtag-debug-tests jtag-clean

jtag: jtag-selftest ## Run the JTAG default verification (= jtag-selftest)

jtag-selftest: ## JTAG: 23-point DTM/DM compliance probe (no NEMU needed)
	$(MAKE) -C $(JTAG_DIR) selftest

jtag-debug-tests-setup: ## JTAG: clone upstream riscv-tests/debug suite
	$(MAKE) -C $(JTAG_DIR) debug-tests-setup

jtag-debug-tests: ## JTAG: run upstream debug suite (BLOCKED, see verification/jtag/README.md)
	$(MAKE) -C $(JTAG_DIR) debug-tests

jtag-clean: ## JTAG: clean cloned riscv-tests + scratch artifacts
	$(MAKE) -C $(JTAG_DIR) clean

# ============================================================================
# UVM Module Verification
# ============================================================================
UVM_DIR := $(VERIFY_HOME)/uvm
UVM_BUILD_DIR := $(BUILD_DIR)/uvm
UVM_RAPT_CONFIG ?= default
UVM_CYCLES ?= 500## Random issue-queue cycles (for a class-capable simulator)

XSIM_ERROR_PATTERN := ^ERROR:|FATAL_ERROR|FAIL:
XSIM_UVM_PATTERN := ^UVM_(ERROR|FATAL)[[:space:]]+[^:[:space:]]|UVM_(ERROR|FATAL) *: *[1-9]
XSIM_FAILURE_PATTERN = $(XSIM_ERROR_PATTERN)|$(XSIM_UVM_PATTERN)
define XSIM_CHECK_LOG
if grep -Eiq "$(XSIM_FAILURE_PATTERN)" "$(1)"; then exit 1; fi; \
grep -q "$(2)" "$(1)"
endef

UVM_COMMON_INCLUDES := \
	-i "$(RAPTOR_HOME)/rtl/configs/$(UVM_RAPT_CONFIG)" \
	-i "$(RAPTOR_HOME)/rtl/include" \
	-i "$(RAPTOR_HOME)/rtl/include/dpic_mock" \
	-i "$(RAPTOR_HOME)/rtl/include/npc"

UVM_IQ_SOURCES := \
	"$(RAPTOR_HOME)/rtl/rapt_pkg.sv" \
	"$(RAPTOR_HOME)/rtl/common/rapt_issue_select.sv" \
	"$(RAPTOR_HOME)/rtl/core/backend/issue/rapt_iq.sv" \
	"$(UVM_DIR)/iq/rapt_iq_uvm.sv"

UVM_CSR_SOURCES := \
	"$(RAPTOR_HOME)/rtl/rapt_pkg.sv" \
	"$(RAPTOR_HOME)/rtl/core/backend/commit/rapt_csr_pmp.sv" \
	"$(RAPTOR_HOME)/rtl/core/backend/commit/rapt_csr_irq_trap.sv" \
	"$(RAPTOR_HOME)/rtl/core/backend/commit/rapt_csr_aux.sv" \
	"$(RAPTOR_HOME)/rtl/core/backend/commit/rapt_csr.sv" \
	"$(UVM_DIR)/csr/rapt_csr_uvm.sv"

.PHONY: uvm uvm-smoke uvm-iq-compile uvm-csr-sret uvm-clean

uvm: uvm-smoke uvm-iq-compile uvm-csr-sret ## UVM: run module-level UVM verification

uvm-smoke: ## UVM: run a minimal UVM 1.2 test on XSim
	@set -e; \
	if ! command -v xvlog >/dev/null 2>&1 && [ -f "$(VIVADO_SETTINGS)" ]; then source "$(VIVADO_SETTINGS)"; fi; \
	command -v xvlog >/dev/null 2>&1 || { echo "[uvm] ERROR: xvlog not found"; exit 1; }; \
	rm -rf "$(UVM_BUILD_DIR)/smoke"; mkdir -p "$(UVM_BUILD_DIR)/smoke"; \
	cd "$(UVM_BUILD_DIR)/smoke"; \
	xvlog -sv --uvm_version 1.2 -L uvm "$(UVM_DIR)/xsim_uvm_smoke.sv"; \
	xelab -mt off -L uvm xsim_uvm_smoke -s xsim_uvm_smoke_sim; \
	xsim xsim_uvm_smoke_sim -testplusarg UVM_NO_RELNOTES -runall; \
	$(call XSIM_CHECK_LOG,xsim.log,XSim UVM elaboration works)

uvm-iq-compile: ## UVM: compile the IQ agent, sequences, scoreboard, coverage, and DUT
	@set -e; \
	if ! command -v xvlog >/dev/null 2>&1 && [ -f "$(VIVADO_SETTINGS)" ]; then source "$(VIVADO_SETTINGS)"; fi; \
	command -v xvlog >/dev/null 2>&1 || { echo "[uvm] ERROR: xvlog not found"; exit 1; }; \
	rm -rf "$(UVM_BUILD_DIR)/iq"; mkdir -p "$(UVM_BUILD_DIR)/iq"; \
	cd "$(UVM_BUILD_DIR)/iq"; \
	xvlog -sv --uvm_version 1.2 -L uvm -d RAPT_ASSERT_EN \
		$(UVM_COMMON_INCLUDES) $(UVM_IQ_SOURCES); \
	echo "[uvm] IQ environment compiled. See uvm/README.md for simulator support."

uvm-csr-sret: ## UVM: stress Linux-shaped U-ecall/SRET and mtvec contamination
	@set -e; \
	if ! command -v xvlog >/dev/null 2>&1 && [ -f "$(VIVADO_SETTINGS)" ]; then source "$(VIVADO_SETTINGS)"; fi; \
	command -v xvlog >/dev/null 2>&1 || { echo "[uvm] ERROR: xvlog not found"; exit 1; }; \
	rm -rf "$(UVM_BUILD_DIR)/csr"; mkdir -p "$(UVM_BUILD_DIR)/csr"; \
	cd "$(UVM_BUILD_DIR)/csr"; \
	xvlog -sv --uvm_version 1.2 -L uvm -d RAPT_ASSERT_EN \
		$(UVM_COMMON_INCLUDES) $(UVM_CSR_SOURCES); \
	xelab -mt off -L uvm tb_rapt_csr_uvm -s tb_rapt_csr_uvm_sim; \
	xsim tb_rapt_csr_uvm_sim -testplusarg UVM_NO_RELNOTES -testplusarg ntb_random_seed=1 -runall; \
	$(call XSIM_CHECK_LOG,xsim.log,SRET operations without mtvec contamination)

.PHONY: uvm-chip uvm-chip-rv32 uvm-chip-rv64 uvm-chip-rnp uvm-chip-regress
uvm-chip: ## UVM: run complete-chip scenarios (AXI, CLINT/PLIC, debug, faults)
	$(MAKE) -C "$(UVM_DIR)" chip RAPT_CONFIG=$(UVM_RAPT_CONFIG)
uvm-chip-rv32: ## UVM: run complete-chip RV32 scenarios
	$(MAKE) -C "$(UVM_DIR)" chip-rv32 RAPT_CONFIG=$(UVM_RAPT_CONFIG)
uvm-chip-rv64: ## UVM: run complete-chip RV64 scenarios
	$(MAKE) -C "$(UVM_DIR)" chip-rv64 RAPT_CONFIG=$(UVM_RAPT_CONFIG)
uvm-chip-rnp: ## UVM: run RV32 RNP package-pin verification
	$(MAKE) -C "$(UVM_DIR)" chip-rnp RAPT_CONFIG=$(UVM_RAPT_CONFIG)
uvm-chip-regress: ## UVM: run preset/XLEN/RNP matrix and checker negative tests
	$(MAKE) -C "$(UVM_DIR)" chip-regress

uvm-clean: ## UVM: clean module-level UVM artifacts
	rm -rf $(UVM_BUILD_DIR)


# ============================================================================
# Standalone Formal, Synthesis and Logic Checks
# ============================================================================
.PHONY: rtl-synthesis-check
.PHONY: rtl-synthesis-audit-test
rtl-synthesis-audit-test: ## Test fail-closed synthesis evidence handling
	$(PYTHON) "$(VERIFY_HOME)/scripts/test_rtl_synthesis_check.py"
	$(PYTHON) "$(VERIFY_HOME)/scripts/test_native_synthesis_policy.py"

rtl-synthesis-check: ## Elaborate core/config matrix at native limits; reject invalid RTL contracts
	$(PYTHON) "$(VERIFY_HOME)/scripts/rtl_synthesis_check.py"


.PHONY: yosys-sq-span-equivalence
yosys-sq-span-equivalence:
	python3 "$(VERIFY_HOME)/scripts/check_sq_span_equivalence.py" \
		--rtl "$(RAPTOR_HOME)/rtl/core/backend/lsu/rapt_sq_forward.sv" \
		--build-dir "$(BUILD_DIR)/sq-span-equivalence"

.PHONY: ioq-overlap-check
ioq-overlap-check:
	$(PYTHON) scripts/formal_contract.py ioq-overlap --output "$(BUILD_DIR)/ioq-overlap"

.PHONY: formal-ioq-rewind
formal-ioq-rewind: ## Prove parked miss, rewind and synchronous younger-busy priority
	@mkdir -p "$(BUILD_DIR)/ioq-rewind"
	@set -e; for xlen in 32 64; do \
		preset=default; flags=; \
		if test $$xlen = 64; then preset=default-w4; flags=-DRAPT_RV64; fi; \
		yosys -Q -T -m slang -p "read_slang --single-unit --allow-toplevel-iface-ports \
			-DSYNTHESIS $$flags -I../rtl/configs/$$preset -I../rtl/include -I../rtl/include/npc \
			-I../rtl/include/dpic_mock --top rapt_lsu_ioq -GLateOperands=1 $(XSIM_RTL_PKG) \
			$(filter $(RAPTOR_HOME)/rtl/%,$(XSIM_RTL_FILES)) formal/formal_ioq_rewind.sv; \
			chformal -assert -lower; prep -top rapt_lsu_ioq -flatten; delete -output o:*; \
			async2sync; memory_map; opt; opt_clean -purge; \
			select -assert-count 2 t:\$$assert; sat -verify -tempinduct -seq 2 -maxsteps 4 \
			-set-at 1 reset 1 -prove-asserts" >"$(BUILD_DIR)/ioq-rewind/rv$$xlen.log" 2>&1; \
		echo "PASS: RV$$xlen $$preset IOQ rewind"; \
	done


.PHONY: rename-admit-prove
.PHONY: rename-admit-native
.PHONY: rename-admit-lint
rename-admit-lint:
	@mkdir -p "$(BUILD_DIR)/rename-admit"
	@set -e; for width in 1 3 16 128; do \
		verilator --lint-only --top-module rapt_rename_admit -GWidth=$$width \
			"$(RAPTOR_HOME)/rtl/core/backend/rename/rapt_rename_admit.sv" \
			> "$(BUILD_DIR)/rename-admit/lint-$$width.log" 2>&1; \
	done

rename-admit-native:
	@mkdir -p "$(BUILD_DIR)/rename-admit"
	@set -e; for width in 1 3 16 64 128; do \
		timeout 60s yosys -Q -T -m slang -p "read_slang --single-unit -DSYNTHESIS \
			--top rapt_rename_admit -GWidth=$$width \
			$(RAPTOR_HOME)/rtl/core/backend/rename/rapt_rename_admit.sv; \
			select -assert-none t:\$$check t:\$$assert t:\$$assume t:\$$cover; \
			prep -top rapt_rename_admit -flatten; check -assert; \
			select -assert-none t:\$$*latch* t:\$$*ff*" \
			> "$(BUILD_DIR)/rename-admit/native-$$width.log" 2>&1; \
	done
	@if yosys -Q -T -m slang -p 'read_slang --single-unit --top rapt_rename_admit -GWidth=0 \
		$(RAPTOR_HOME)/rtl/core/backend/rename/rapt_rename_admit.sv' \
		> "$(BUILD_DIR)/rename-admit/native-invalid.log" 2>&1; then exit 1; fi
	@rg -qi 'error: \$$error encountered: Invalid rapt_rename_admit configuration' \
		"$(BUILD_DIR)/rename-admit/native-invalid.log"

rename-admit-prove:
	@mkdir -p "$(BUILD_DIR)/rename-admit"
	@set -e; for width in 1 3 4 8 16; do \
		timeout 60s yosys -Q -T -m slang -p "read_slang --single-unit \
			--top formal_rename_admit -GWidth=$$width \
			$(RAPTOR_HOME)/rtl/core/backend/rename/rapt_rename_admit.sv \
			$(RAPTOR_HOME)/verification/formal/formal_rename_admit.sv; \
			select -assert-none t:\$$check t:\$$assert t:\$$assume t:\$$cover; \
			prep -top formal_rename_admit -flatten; opt; \
			sat -verify -prove correct 1 -set-def-inputs" \
			> "$(BUILD_DIR)/rename-admit/prove-$$width.log" 2>&1; \
	done
.PHONY: rank-select-prove rank-select-evaluate
rank-select-prove:
	python3 "$(RAPTOR_HOME)/verification/scripts/logic_check.py" rank-select --mode prove
rank-select-evaluate:
	python3 "$(RAPTOR_HOME)/verification/scripts/logic_check.py" rank-select --mode all

# These standalone selectors must compile with warnings fatal, including
# scheduling cycles; do not inherit the broad directed-suite warning policy.
.PHONY: issue-select-prove issue-select-evaluate issue-select-scaling issue-select-audit-test
.PHONY: issue-select-uniform-prove
issue-select-prove:
	python3 "$(RAPTOR_HOME)/verification/scripts/logic_check.py" issue-select --mode prove
issue-select-uniform-prove:
	python3 "$(RAPTOR_HOME)/verification/scripts/logic_check.py" issue-select \
		--mode prove --matrix uniform --output "$(BUILD_DIR)/issue-select-uniform"
issue-select-evaluate:
	python3 "$(RAPTOR_HOME)/verification/scripts/logic_check.py" issue-select --mode all
issue-select-scaling:
	python3 "$(RAPTOR_HOME)/verification/scripts/logic_check.py" issue-select \
		--mode synth --matrix port-scaling --output "$(BUILD_DIR)/issue-port-scaling"
issue-select-audit-test:
	python3 "$(RAPTOR_HOME)/verification/scripts/test_logic_check.py"

.PHONY: rob-dispatch-select-prove rob-dispatch-select-evaluate dispatch-compact-evaluate
rob-dispatch-select-prove:
	python3 "$(RAPTOR_HOME)/verification/scripts/logic_check.py" rob-dispatch-select --mode prove \
		--output "$(BUILD_DIR)/rob-dispatch-select-proof"
rob-dispatch-select-evaluate:
	python3 "$(RAPTOR_HOME)/verification/scripts/logic_check.py" rob-dispatch-select --mode all
dispatch-compact-evaluate:
	python3 "$(RAPTOR_HOME)/verification/scripts/dispatch_compact_evaluate.py"
.PHONY: dispatch-admit-prove
dispatch-admit-prove:
	python3 "$(RAPTOR_HOME)/verification/scripts/logic_check.py" dispatch-admit

.PHONY: recovery-pending-check
recovery-pending-check:
	python3 "$(RAPTOR_HOME)/verification/scripts/recovery_pending_check.py"

.PHONY: rob-age-mask-check
rob-age-mask-check: ## Prove the circular recovery mask and compare generic mapped cones
	python3 "$(RAPTOR_HOME)/verification/scripts/logic_check.py" rob-age-mask

.PHONY: synthesis-driver-check
synthesis-driver-check: ## Exercise valid/missing-driver tops through the actual synthesis flow
	python3 "$(RAPTOR_HOME)/verification/scripts/synthesis_driver_check.py" --output "$(BUILD_DIR)/synthesis-driver-check"

.PHONY: sta-constraint-check
sta-constraint-check: ## Reject unconstrained clocks and invalidate stale STA success
	python3 "$(RAPTOR_HOME)/verification/scripts/sta_constraint_check.py" --output "$(BUILD_DIR)/sta-constraint-check"

.PHONY: rename-checkpoint-check rename-checkpoint-prove
rename-checkpoint-check:
	python3 "$(RAPTOR_HOME)/verification/scripts/rename_checkpoint_check.py"
rename-checkpoint-prove:
	python3 "$(RAPTOR_HOME)/verification/scripts/rename_checkpoint_check.py" --mode prove

.PHONY: fp-checkpoint-prove
fp-checkpoint-prove: ## Prove symbolic branch-prefix restore and concurrent FP retirement
	@mkdir -p "$(BUILD_DIR)/fp-checkpoint"
	@set -e; rtl="$(RAPTOR_HOME)/rtl"; for width in 1 2 3 4; do \
	  for ram in 0 1; do \
	    log="$(BUILD_DIR)/fp-checkpoint/width$$width-ram$$ram.log"; \
	    yosys -Q -T -m slang -p "read_slang --single-unit -DSYNTHESIS \
	      -DRAPT_FPGA_LUTRAM=$$ram -I$$rtl/configs/default -I$$rtl/include -I$$rtl/include/npc \
	      --top formal_fp_checkpoint -GWidth=$$width $$rtl/rapt_pkg.sv \
	      $$rtl/core/backend/regfile/rapt_fp_registers.sv formal/formal_fp_checkpoint.sv; \
	      prep -top formal_fp_checkpoint -flatten; memory_map; opt; check -assert; \
	      sat -verify -seq 7 -set reset 0 -set-at 1 reset 1 \
	      -prove-skip 1 -prove correct 1; \
	      sat -verify -seq 7 -set reset 0 -set-at 1 reset 1 -prove-skip 6 -prove observed 1" \
	      >"$$log" 2>&1 || { tail -20 "$$log"; exit 1; }; \
	    echo "PASS: FP checkpoint width=$$width LUTRAM=$$ram"; \
	  done; \
	done

.PHONY: completion-guard-check
completion-guard-check:
	python3 "$(RAPTOR_HOME)/verification/scripts/completion_guard_check.py"


.PHONY: sim-build-flags-test

.PHONY: prf-contract-check
prf-contract-check:
	python3 "$(RAPTOR_HOME)/verification/scripts/prf_contract_check.py"

sim-build-flags-test: ## Check assertion compiler flags in an isolated simulator fixture
	python3 "$(RAPTOR_HOME)/verification/scripts/test_sim_build_flags.py"

.PHONY: sta-entrypoints-test
sta-entrypoints-test: ## Check offline STA preflight and dependency failure diagnostics
	python3 "$(RAPTOR_HOME)/verification/scripts/test_sta.py" StaEntrypointsTest


.PHONY: ras-check
ras-check:
	python3 "$(RAPTOR_HOME)/verification/scripts/logic_check.py" ras

.PHONY: tage-storage-check
tage-storage-check: ## Check positional TAGE reads and overlapping retirement writes
	cd "$(RAPTOR_HOME)" && yosys -Q -T -m slang -c verification/scripts/tage_storage.tcl

.PHONY: predict-history-prove
predict-history-prove:
	python3 "$(RAPTOR_HOME)/verification/scripts/logic_check.py" predict-history
.PHONY: recovery-metrics-test
recovery-metrics-test:
	@mkdir -p "$(BUILD_DIR)/recovery-metrics"
	$(CXX) -std=c++17 -Wall -Wextra -Werror -I"$(RAPTOR_HOME)/sim/include" \
		"$(RAPTOR_HOME)/app/tests/host/recovery_metrics_test.cc" -o "$(BUILD_DIR)/recovery-metrics/test"
	"$(BUILD_DIR)/recovery-metrics/test"
