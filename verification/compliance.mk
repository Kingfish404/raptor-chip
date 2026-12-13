# ============================================================================
# Compliance, RISCV-DV, Fuzzing, ACT4/RISCOF and Signature ISA Tests
# ============================================================================
# Included by verification/Makefile.

# ============================================================================
# riscv-dv privileged random verification
# ============================================================================
.PHONY: riscv-dv riscv-dv-setup riscv-dv-gen riscv-dv-run riscv-dv-smoke \
	riscv-dv-stress riscv-dv-mmu riscv-dv-clean

riscv-dv: riscv-dv-smoke ## Generate and run the M-mode privileged smoke test

riscv-dv-setup: $(RISCV_DV_VENV)/.ready ## Clone riscv-dv and install pyflow dependencies

$(RISCV_DV_DIR)/.git:
	git clone https://github.com/chipsalliance/riscv-dv.git $(RISCV_DV_DIR)
	git -C $(RISCV_DV_DIR) checkout $(RISCV_DV_REV)

$(RISCV_DV_DIR)/requirements.txt: $(RISCV_DV_DIR)/.git
	@test -f $@ || { echo "[riscv-dv] ERROR: upstream requirements.txt is missing"; exit 1; }

$(RISCV_DV_VENV)/.ready: $(RISCV_DV_DIR)/requirements.txt
	@rm -rf "$(RISCV_DV_VENV)"
	@if [ -n "$(RISCV_DV_PYTHON)" ]; then \
		"$(RISCV_DV_PYTHON)" -m venv "$(RISCV_DV_VENV)"; \
	elif command -v uv >/dev/null 2>&1; then \
		uv venv --python 3.11 --seed "$(RISCV_DV_VENV)"; \
	else \
		echo "[riscv-dv] ERROR: Python 3.10/3.11 or uv is required."; exit 1; \
	fi
	$(RISCV_DV_VENV)/bin/python -m pip install -r $(RISCV_DV_DIR)/requirements.txt
	@touch $@

riscv-dv-gen: riscv-dv-setup ## Generate and compile RISCV_DV_TEST programs
	@rm -rf "$(RISCV_DV_OUT)/$(RISCV_DV_TEST)"
	$(RISCV_DV_RUN) --steps gen \
		--test $(RISCV_DV_TEST) --iterations $(RISCV_DV_ITERATIONS) \
		--start_seed $(RISCV_DV_SEED) \
		--output "$(RISCV_DV_OUT)/$(RISCV_DV_TEST)"
	$(PYTHON) $(VERIFY_HOME)/scripts/patch_riscv_dv_npc.py \
		$(if $(filter raptor_exception_stress,$(RISCV_DV_TEST)),--illegal-burst-count 256) \
		"$(RISCV_DV_OUT)/$(RISCV_DV_TEST)/asm_test"
	$(RISCV_DV_RUN) --steps gcc_compile --noclean \
		--test $(RISCV_DV_TEST) --iterations $(RISCV_DV_ITERATIONS) \
		--start_seed $(RISCV_DV_SEED) \
		--output "$(RISCV_DV_OUT)/$(RISCV_DV_TEST)"

riscv-dv-run: check-prereqs ## Run generated RISCV_DV_TEST binaries with NEMU difftest
	@set -e; found=0; total=0; pass=0; fail=0; fail_list=""; \
	for bin in "$(RISCV_DV_OUT)/$(RISCV_DV_TEST)"/asm_test/*.bin; do \
		[ -f "$$bin" ] || continue; found=$$((found + 1)); \
		name=$$(basename "$$bin" .bin); \
		for delay in $(RISCV_DV_MEM_DELAYS); do \
			for mem_seed in $(RISCV_DV_MEM_SEEDS); do \
				total=$$((total + 1)); case_id="$${name}.delay$${delay}-seed$${mem_seed}"; \
				log="$${bin%.bin}.delay$${delay}-seed$${mem_seed}.run.log"; \
				printf "  [RUN ] %s\n" "$$case_id"; \
				set +e; cd "$(NSIM_HOME)" && $(call RISCV_DV_TIMEOUT_CMD,$(RISCV_DV_TIMEOUT)) \
					"$(NPC_BIN)" -b -n --trap-on-ebreak \
					--mem-random-delay="$$delay" --mem-random-seed="$$mem_seed" \
					-d "$(NEMU_SO)" -r "$(MROM_IMG)" "$$bin" \
					</dev/null >"$$log" 2>&1; rc=$$?; set -e; \
				cd "$(VERIFY_HOME)"; \
				if [ $$rc -ne 0 ] || grep -qiE "BAD TRAP|ABORT|mismatch" "$$log" || \
					! grep -q "HIT GOOD TRAP" "$$log"; then \
					echo "  [FAIL] $$case_id (exit $$rc)"; tail -20 "$$log"; \
					fail=$$((fail + 1)); fail_list="$$fail_list $$case_id"; \
				else \
					echo "  [PASS] $$case_id"; pass=$$((pass + 1)); \
				fi; \
			done; \
		done; \
	done; \
	[ $$found -gt 0 ] || { echo "[riscv-dv] No binaries found; run riscv-dv-gen first."; exit 1; }; \
	echo "[riscv-dv] $$pass/$$total matrix cases passed with NPC + NEMU difftest"; \
	[ $$fail -eq 0 ] || { echo "[riscv-dv] Failed:$$fail_list"; exit 1; }

riscv-dv-smoke: ## Generate and run one short M-mode privileged test
	$(MAKE) --no-print-directory riscv-dv-gen \
		RISCV_DV_TEST=raptor_privileged_smoke RISCV_DV_ITERATIONS=1
	$(MAKE) --no-print-directory riscv-dv-run \
		RISCV_DV_TEST=raptor_privileged_smoke RISCV_DV_ITERATIONS=1

riscv-dv-stress: ## Run privileged exception stress with riscv-dv pyflow
	$(MAKE) --no-print-directory riscv-dv-gen \
		RISCV_DV_TEST=raptor_exception_stress RISCV_DV_MEM_SEEDS="1 42 31337"
	$(MAKE) --no-print-directory riscv-dv-run \
		RISCV_DV_TEST=raptor_exception_stress RISCV_DV_MEM_SEEDS="1 42 31337"

riscv-dv-mmu: ## Report the upstream simulator needed for riscv-dv Sv32/MMU tests
	@echo "[riscv-dv] Sv32/MMU generation is unavailable in the pyflow backend:"
	@echo "[riscv-dv] create_page_table(), page-table sections, and fault handlers are TODO upstream."
	@echo "[riscv-dv] Use the SV/UVM generator with VCS, Questa, Xcelium, or Riviera-PRO."
	@exit 2

riscv-dv-clean: ## Clean riscv-dv generated programs (keep clone and venv)
	rm -rf $(RISCV_DV_OUT)

# ============================================================================
# Random Instruction Fuzz
# ============================================================================
FUZZ_INF_BATCH    ?= 20## Programs per batch in fuzz-inf mode
FUZZ_STALE_LIMIT  ?= 10## Stop after N batches with no new coverage (0=disable)
FUZZ_SRC_DIR   ?= $(FUZZ_DIR)## Directory containing .S + manifest.txt to run
FUZZ_LINKER    := $(VERIFY_HOME)/scripts/fuzz_link.ld
FUZZ_LAST_FAIL := $(FUZZ_DIR)/last_fail

.PHONY: fuzz fuzz-gen fuzz-run fuzz-replay fuzz-run-one fuzz-inf fuzz-clean

fuzz: fuzz-gen ## Generate and run random instruction fuzz tests
	$(MAKE) --no-print-directory fuzz-run

fuzz-gen: ## Generate random instruction test programs
	@mkdir -p $(FUZZ_DIR)
	python3 $(VERIFY_HOME)/scripts/riscv_fuzz_gen.py \
		--seed $(SEED) \
		--num $(FUZZ_NUM) \
		--length $(FUZZ_LEN) \
		--xlen $(ISA_XLEN) \
		--outdir $(FUZZ_DIR)
	@echo "[fuzz] Generated $(FUZZ_NUM) programs (seed=$(SEED)) in $(FUZZ_DIR)/"

# ---------------------------------------------------------------------------
# fuzz-run: run all .S tests in FUZZ_SRC_DIR (default: build/fuzz/)
#   Override FUZZ_SRC_DIR to replay a specific batch:
#     make fuzz-run FUZZ_SRC_DIR=build/fuzz/batch_42
# ---------------------------------------------------------------------------
fuzz-run: check-prereqs ## Run fuzz tests in FUZZ_SRC_DIR with difftest
	@test -f "$(FUZZ_SRC_DIR)/manifest.txt" || \
		{ echo "[fuzz-run] ERROR: $(FUZZ_SRC_DIR)/manifest.txt not found."; \
		  echo "  Generate tests first:  make fuzz-gen"; \
		  echo "  Or specify directory:  make fuzz-run FUZZ_SRC_DIR=build/fuzz/batch_N"; exit 1; }
	@echo "================================================================"
	@echo "[fuzz-run] Running tests from $(FUZZ_SRC_DIR)"
	@echo "  NPC:     $(NPC_BIN)"
	@echo "  NEMU:    $(NEMU_SO)"
	@echo "  Timeout: $(TIMEOUT)s per test"
	@echo "================================================================"
	@PASS=0; FAIL=0; ERR=0; TOTAL=0; FAIL_LIST=""; \
	while IFS= read -r name; do \
		TOTAL=$$((TOTAL + 1)); \
		src="$(FUZZ_SRC_DIR)/$${name}.S"; \
		elf="$(FUZZ_SRC_DIR)/$${name}.elf"; \
		bin="$(FUZZ_SRC_DIR)/$${name}.bin"; \
		log="$(FUZZ_SRC_DIR)/$${name}.run.log"; \
		if [ ! -f "$$src" ]; then echo "  [SKIP] $$name"; ERR=$$((ERR+1)); continue; fi; \
		if ! $(CC) $(GUEST_CPPFLAGS) -march=$(MARCH) -mabi=$(MABI) -nostdlib -nostartfiles \
			-T $(FUZZ_LINKER) -o "$$elf" "$$src" 2>"$(FUZZ_SRC_DIR)/$${name}.compile.log"; then \
			echo "  [CERR] $$name"; ERR=$$((ERR+1)); continue; fi; \
		$(OBJCOPY) -O binary "$$elf" "$$bin"; \
		set +e; $(TIMEOUT_RUN) $(TIMEOUT) $(NPC_BIN) -b -n $(NPC_MEM_ARGS) \
			-d $(NEMU_SO) -r $(MROM_IMG) "$$bin" </dev/null >"$$log" 2>&1; \
		rc=$$?; set -e; \
		if [ $$rc -eq 0 ]; then \
			if grep -qiE "BAD TRAP|ABORT" "$$log"; then \
				echo "  [FAIL] $$name: BAD TRAP"; FAIL=$$((FAIL+1)); FAIL_LIST="$$FAIL_LIST $$name"; \
				tail -3 "$$log" | sed 's/^/         /'; \
			else echo "  [PASS] $$name"; PASS=$$((PASS+1)); fi; \
		elif [ $$rc -eq 124 ]; then \
			echo "  [TIME] $$name"; FAIL=$$((FAIL+1)); FAIL_LIST="$$FAIL_LIST $$name(timeout)"; \
		else \
			echo "  [FAIL] $$name: exit $$rc"; FAIL=$$((FAIL+1)); FAIL_LIST="$$FAIL_LIST $$name"; \
			tail -5 "$$log" | sed 's/^/         /'; \
		fi; \
	done < "$(FUZZ_SRC_DIR)/manifest.txt"; \
	echo ""; \
	echo "================================================================"; \
	echo "[fuzz-run] Results: $$PASS passed, $$FAIL failed, $$ERR errors (total $$TOTAL)"; \
	if [ -n "$$FAIL_LIST" ]; then echo "[fuzz-run] Failed:$$FAIL_LIST"; fi; \
	echo "================================================================"; \
	[ $$FAIL -eq 0 ] && [ $$ERR -eq 0 ]

# ---------------------------------------------------------------------------
# fuzz-replay: re-run the last failing batch from fuzz-inf
# ---------------------------------------------------------------------------
fuzz-replay: ## Replay the last failing fuzz-inf batch
	@if [ -L "$(FUZZ_LAST_FAIL)" ] && [ -d "$(FUZZ_LAST_FAIL)" ]; then \
		echo "[fuzz-replay] Replaying: $$(readlink $(FUZZ_LAST_FAIL))"; \
		$(MAKE) --no-print-directory fuzz-run FUZZ_SRC_DIR="$(FUZZ_LAST_FAIL)"; \
	elif ls -d $(FUZZ_DIR)/batch_* 1>/dev/null 2>&1; then \
		LAST=$$(ls -dt $(FUZZ_DIR)/batch_* | head -1); \
		echo "[fuzz-replay] No last_fail link; using most recent batch: $$LAST"; \
		$(MAKE) --no-print-directory fuzz-run FUZZ_SRC_DIR="$$LAST"; \
	else \
		echo "[fuzz-replay] No batch directories found in $(FUZZ_DIR)/"; \
		echo "  Run 'make fuzz-inf' first."; exit 1; \
	fi

# ---------------------------------------------------------------------------
# fuzz-run-one: compile & run a single .S file (for debugging a specific case)
#   make fuzz-run-one SRC=build/fuzz/batch_42/fuzz_0003.S
# ---------------------------------------------------------------------------
SRC ?=## Single .S file to run
RUN_BUILD_DIR ?=## Optional output directory for fuzz-run-one artifacts
fuzz-run-one: check-prereqs ## Run a single .S test file (SRC=path/to/test.S)
	@test -n "$(SRC)" || { echo "[fuzz-run-one] ERROR: specify SRC=path/to/test.S"; exit 1; }
	@test -f "$(SRC)" || { echo "[fuzz-run-one] ERROR: $(SRC) not found"; exit 1; }
	@src_base="$${SRC%.S}"; out_base="$$src_base"; \
	if [ -n "$(RUN_BUILD_DIR)" ]; then \
		mkdir -p "$(RUN_BUILD_DIR)"; \
		out_base="$(RUN_BUILD_DIR)/$$(basename "$$src_base")"; \
	fi; \
	elf="$$out_base.elf"; bin="$$out_base.bin"; log="$$out_base.run.log"; \
	echo "[fuzz-run-one] $(SRC)"; \
	$(CC) $(GUEST_CPPFLAGS) -march=$(MARCH) -mabi=$(MABI) -nostdlib -nostartfiles \
		-T $(FUZZ_LINKER) -o "$$elf" "$(SRC)"; \
	$(OBJCOPY) -O binary "$$elf" "$$bin"; \
	$(NPC_BIN) -b -n $(NPC_MEM_ARGS) -d $(NEMU_SO) -r $(MROM_IMG) "$$bin" 2>&1 | tee "$$log"; \
	echo "[fuzz-run-one] Log: $$log"

zbb-strlen: ## Run the Linux RV64 strlen_zbb sequence through NPC/NEMU difftest
	@$(MAKE) --no-print-directory fuzz-run-one ISA=rv64 \
		SRC=$(RAPTOR_HOME)/app/tests/zbb/strlen.S \
		RUN_BUILD_DIR=$(RAPTOR_HOME)/app/build/rv64/tests/zbb

fuzz-inf: check-prereqs ## Continuous fuzz until Ctrl-C or saturation
	@python3 $(VERIFY_HOME)/scripts/run_fuzz_inf.py \
		--npc-bin "$(NPC_BIN)" --nemu-so "$(NEMU_SO)" --mrom-img "$(MROM_IMG)" \
		--fuzz-dir "$(FUZZ_DIR)" --timeout $(TIMEOUT) --cc "$(CC)" \
		--objcopy "$(OBJCOPY)" --march "$(MARCH)" --mabi "$(MABI)" \
		--xlen $(ISA_XLEN) --fuzz-gen "$(VERIFY_HOME)/scripts/riscv_fuzz_gen.py" \
		--batch-size $(FUZZ_INF_BATCH) --fuzz-len $(FUZZ_LEN) \
		--linker "$(FUZZ_LINKER)" --stale-limit $(FUZZ_STALE_LIMIT)

fuzz-clean: ## Clean fuzz artifacts
	rm -rf $(FUZZ_DIR)

# ============================================================================
# ACT4 Architectural Certification Testing (replaces deprecated RISCOF)
# ============================================================================
# Uses riscv-arch-test ACT4 framework: Makefile + Python based flow with
# Sail reference model for self-checking ELF generation.
# See: https://github.com/riscv-non-isa/riscv-arch-test (act4 branch)
# ============================================================================
ACT4_DIR       := $(VERIFY_HOME)/riscof
ACT4_REPO      := $(ACT4_DIR)/riscv-arch-test
ACT4_BRANCH    ?= act4
ACT4_UPDATE    ?= 1
ACT4_WORKDIR   := $(BUILD_DIR)/riscof
ACT4_DEFAULT_SUITE := raptor-rv32gc
ACT4_VFLAGS    :=
ACT4_NPC_ARCH  := riscv32
ifeq ($(ISA),rv64)
  ACT4_DEFAULT_SUITE := raptor-rva23s64
  ACT4_VFLAGS    := -DRAPT_RV64
  ACT4_NPC_ARCH  := riscv64
endif
ACT4_SUITE     ?= $(ACT4_DEFAULT_SUITE)
ACT4_CONFIG    := $(ACT4_DIR)/$(ACT4_SUITE)/test_config.yaml
ACT4_ELF_DIR    = $(ACT4_WORKDIR)/$(ACT4_SUITE)/elfs
# For raptor-rva23s64, leave ACT4_EXTENSIONS empty so UDB + Sail 0.17.1 generate
# all 94 ratified RVA23S64 suites (including V, Zvbb, Zvfhmin, Zfa, H, Svnapot,
# Smstateen, Sscofpmf, Zicbom/Zicboz, Zawrs, Supm/Ssnpm/Smnpm, Zfbfmin, etc.).
ifeq ($(ACT4_SUITE),raptor-rva23s64)
  ACT4_EXTENSIONS ?=
  ACT4_VECTOR_TESTS ?= 1
else ifeq ($(ISA),rv64)
  ACT4_EXTENSIONS ?= I,M,F,D,Zca,Zcd,Zicsr,Zicntr,Zifencei,Zaamo,Zalrsc,Zba,Zbb,Zbc,Zbs
  ACT4_VECTOR_TESTS ?= 0
else
  ACT4_EXTENSIONS ?= I,M,F,D,Zca,Zcf,Zcd,Zicsr,Zicntr,Zifencei,Zaamo,Zalrsc,Zba,Zbb,Zbc,Zbs
  ACT4_VECTOR_TESTS ?= 0
endif
ACT4_CLEAN_INTERMEDIATES ?=
ACT4_TRAP_ON_EBREAK ?= 1
ACT4_SHARD_INDEX ?= 0
ACT4_SHARD_COUNT ?= 1
# raptor-rva23s64 requires the full RVA23S64 profile when RAPT_CONFIG is unset.
ACT4_DEFAULT_CONFIG := $(if $(filter raptor-rva23s64,$(ACT4_SUITE)),default,$(RAPT_CONFIG))
ACT4_RAPT_CONFIG ?= $(if $(filter file,$(origin RAPT_CONFIG)),$(ACT4_DEFAULT_CONFIG),$(RAPT_CONFIG))
ACT4_BUILD_PROFILE ?= $(ACT4_RAPT_CONFIG)-act4-$(ISA)
ACT4_NPC_BIN   ?= $(NSIM_HOME)/build/$(ACT4_BUILD_PROFILE)/$(ACT4_NPC_ARCH)-npc-sim
SAIL_VERSION   ?= 0.17.1
ACT4_SAIL_DIR  ?= $(HOME)/.local/opt/sail-riscv-$(SAIL_VERSION)/bin
ACT4_SHIM_BIN  := $(BUILD_DIR)/act4-bin
ACT4_RUBY_DIR  ?= $(shell if command -v brew >/dev/null 2>&1; then \
	dir="$$(brew --prefix ruby@3.2 2>/dev/null)/bin"; \
	test -x "$$dir/ruby" && printf '%s' "$$dir"; fi)
ACT4_GEM_BIN   ?= $(shell if [ -n "$(ACT4_RUBY_DIR)" ]; then \
	PATH="$(ACT4_RUBY_DIR):$(PATH)" ruby -e 'print Gem.bindir' 2>/dev/null; fi)
ACT4_PATH_PREFIX := $(ACT4_SHIM_BIN):
ifneq ($(ACT4_RUBY_DIR),)
  ACT4_PATH_PREFIX := $(ACT4_PATH_PREFIX)$(ACT4_RUBY_DIR):
endif
ifneq ($(ACT4_GEM_BIN),)
  ACT4_PATH_PREFIX := $(ACT4_PATH_PREFIX)$(ACT4_GEM_BIN):
endif
ACT4_PATH      := $(ACT4_PATH_PREFIX)$(ACT4_SAIL_DIR):$(BUILD_DIR)/sail-riscv/bin:$(PATH)
ACT4_GEMFILE   := $(ACT4_REPO)/framework/src/act/data/Gemfile
ACT4_UV_CACHE_DIR ?= $(BUILD_DIR)/uv-cache
ACT4_XDG_DATA_HOME ?= $(BUILD_DIR)/xdg-data
ACT4_EBREAK_FLAG := $(if $(filter 1,$(ACT4_TRAP_ON_EBREAK)),--trap-on-ebreak,)

.PHONY: riscof riscof-setup riscof-gen riscof-run riscof-build-npc riscof-clean

riscof: riscof-setup ## Run ACT4 compliance tests
	+$(MAKE) --no-print-directory riscof-gen
	+$(MAKE) --no-print-directory riscof-run

riscof-setup: ## Clone or update ACT4 mainline repo and check prerequisites
	@if [ ! -d "$(ACT4_REPO)" ]; then \
		echo "[act4] Cloning riscv-arch-test ($(ACT4_BRANCH) branch)..."; \
		mkdir -p "$(ACT4_DIR)"; \
		git clone --depth 1 -b "$(ACT4_BRANCH)" \
			https://github.com/riscv-non-isa/riscv-arch-test.git "$(ACT4_REPO)"; \
	elif [ "$(ACT4_UPDATE)" = "1" ]; then \
		echo "[act4] Updating riscv-arch-test to latest origin/$(ACT4_BRANCH)..."; \
		git -C "$(ACT4_REPO)" fetch --depth 1 origin "$(ACT4_BRANCH)" && \
		git -C "$(ACT4_REPO)" checkout -- . && \
		git -C "$(ACT4_REPO)" reset --hard FETCH_HEAD; \
	else echo "[act4] Repo already present at $(ACT4_REPO) (ACT4_UPDATE=$(ACT4_UPDATE))"; fi
	@echo "[act4] Upstream revision: $$(git -C "$(ACT4_REPO)" log -n 1 --oneline)"
	@python3 $(VERIFY_HOME)/scripts/patch_act4_sail.py --repo "$(ACT4_REPO)" \
		--sail-version "$(SAIL_VERSION)"
	@echo "[act4] Checking prerequisites..."
	@command -v uv >/dev/null 2>&1 \
		&& echo "[act4] uv: $$(uv --version)" \
		|| { echo "[act4] ERROR: 'uv' not found."; exit 1; }
	@if [ -f "$(ACT4_GEMFILE)" ]; then \
		ACT4_RUBY_VERSION=$$(PATH="$(ACT4_PATH)" ruby -e 'print RUBY_VERSION[/^[0-9]+\.[0-9]+/]') \
		&& [ "$$ACT4_RUBY_VERSION" = "3.2" ] \
		&& echo "[act4] ruby: $$(PATH="$(ACT4_PATH)" ruby --version)" \
		&& echo "[act4] bundle: $$(PATH="$(ACT4_PATH)" command -v bundle)" \
		|| { echo "[act4] ERROR: Ruby 3.2 is required by the ACT4 UDB Gemfile."; \
		echo "  Install ruby@3.2 or set ACT4_RUBY_DIR."; exit 1; }; \
		mkdir -p "$(ACT4_SHIM_BIN)" && \
		ln -sf "$$(PATH="$(ACT4_PATH)" command -v ruby)" "$(ACT4_SHIM_BIN)/ruby3.2"; \
		BUNDLE_GEMFILE="$(ACT4_GEMFILE)" PATH="$(ACT4_PATH)" bundle check >/dev/null 2>&1 \
		|| BUNDLE_GEMFILE="$(ACT4_GEMFILE)" PATH="$(ACT4_PATH)" bundle install --jobs 4; \
		BUNDLE_GEMFILE="$(ACT4_GEMFILE)" PATH="$(ACT4_PATH)" bundle exec udb --help >/dev/null; \
	else \
		echo "[act4] udb: managed by uv (riscv-udb Python package)"; \
	fi
	@ACT4_SAIL_VERSION=$$(PATH="$(ACT4_PATH)" sail_riscv_sim --version 2>/dev/null) \
		&& [ "$$ACT4_SAIL_VERSION" = "$(SAIL_VERSION)" ] \
		&& echo "[act4] sail: $$ACT4_SAIL_VERSION ($$(PATH="$(ACT4_PATH)" command -v sail_riscv_sim))" \
		|| { echo "[act4] ERROR: Sail $(SAIL_VERSION) is required for ACT4."; \
		echo "  Install under $(ACT4_SAIL_DIR) or set ACT4_SAIL_DIR."; exit 1; }
	@PATH="$(ACT4_PATH)" sail_riscv_sim --config \
		"$(dir $(ACT4_CONFIG))sail.json" --validate-config >/dev/null
	@echo "[act4] Setup complete.  Config: $(ACT4_CONFIG)"

riscof-gen: ## Generate self-checking ELFs via ACT4 framework
	@test -d "$(ACT4_REPO)" || { echo "[act4] ERROR: repo not found. Run 'make riscof-setup' first."; exit 1; }
	@test -f "$(ACT4_CONFIG)" || { echo "[act4] ERROR: config not found: $(ACT4_CONFIG)"; exit 1; }
	@python3 $(VERIFY_HOME)/scripts/patch_act4_sail.py --repo "$(ACT4_REPO)" \
		--sail-version "$(SAIL_VERSION)"
	@mkdir -p "$(ACT4_SHIM_BIN)" && \
		if PATH="$(ACT4_PATH)" command -v ruby >/dev/null 2>&1; then \
			ln -sf "$$(PATH="$(ACT4_PATH)" command -v ruby)" "$(ACT4_SHIM_BIN)/ruby3.2"; \
		fi
	@echo "[act4] Generating self-checking ELFs..."
	@echo "  Config:  $(ACT4_CONFIG)"
	@echo "  Workdir: $(ACT4_WORKDIR)"
	@mkdir -p "$(ACT4_WORKDIR)" "$(ACT4_UV_CACHE_DIR)" "$(ACT4_XDG_DATA_HOME)"
	@if [ "$(ACT4_VECTOR_TESTS)" = "1" ]; then \
		cd "$(ACT4_REPO)" && \
		PATH="$(ACT4_PATH)" \
		$(if $(wildcard $(ACT4_GEMFILE)),BUNDLE_GEMFILE="$(ACT4_GEMFILE)",) \
		UV_CACHE_DIR="$(ACT4_UV_CACHE_DIR)" XDG_DATA_HOME="$(ACT4_XDG_DATA_HOME)" \
		$(MAKE) vector-tests WORKDIR="$(ACT4_WORKDIR)" JOBS="$(JOBS)"; \
	fi
	cd "$(ACT4_REPO)" && \
		PATH="$(ACT4_PATH)" \
		$(if $(wildcard $(ACT4_GEMFILE)),BUNDLE_GEMFILE="$(ACT4_GEMFILE)",) \
		UV_CACHE_DIR="$(ACT4_UV_CACHE_DIR)" XDG_DATA_HOME="$(ACT4_XDG_DATA_HOME)" \
		$(MAKE) elfs \
		CONFIG_FILES="$(ACT4_CONFIG)" \
		WORKDIR="$(ACT4_WORKDIR)" \
		EXTENSIONS="$(ACT4_EXTENSIONS)" \
		CLEAN_INTERMEDIATES="$(ACT4_CLEAN_INTERMEDIATES)" \
		JOBS="$(JOBS)"
	@echo "[act4] ELFs generated in $(ACT4_ELF_DIR)"

riscof-build-npc: ## Build single-threaded -O3 NPC for parallel ACT4 self-checking ELFs
	@# Single-threaded Verilator (-O3, VERILATOR_THREADS=1) avoids VlThreadPool
	@# spin-barrier preemption when running many ACT4 ELFs in parallel.
	@$(MAKE) -C $(NSIM_HOME) o2_defconfig RAPT_CONFIG=$(ACT4_RAPT_CONFIG) \
		BUILD_PROFILE=$(ACT4_BUILD_PROFILE) VFLAGS="$(ACT4_VFLAGS)" \
		VERILATOR_THREADS=1 SIM_OPT=-O3 SIM_TRACE=0
	@$(MAKE) -C $(NSIM_HOME) $(SUBMAKE_JOBS) RAPT_CONFIG=$(ACT4_RAPT_CONFIG) \
		BUILD_PROFILE=$(ACT4_BUILD_PROFILE) VFLAGS="$(ACT4_VFLAGS)" \
		VERILATOR_THREADS=1 SIM_OPT=-O3 SIM_TRACE=0
	@test -f $(ACT4_NPC_BIN) || { echo "[act4] ERROR: NPC build failed: $(ACT4_NPC_BIN)"; exit 1; }

riscof-run: riscof-build-npc $(MROM_IMG) ## Run ACT4 ELFs on Raptor NPC
	@test -d "$(ACT4_ELF_DIR)" || { echo "[act4] ERROR: ELF directory not found: $(ACT4_ELF_DIR)"; \
		echo "  Run 'make riscof-gen' first to generate self-checking ELFs."; exit 1; }
	@echo "================================================================"
	@echo "[act4] Running ACT4 tests on Raptor NPC"
	@echo "  NPC:    $(ACT4_NPC_BIN)"
	@echo "  ELFs:   $(ACT4_ELF_DIR)"
	@echo "  Shard:  $(ACT4_SHARD_INDEX)/$(ACT4_SHARD_COUNT)"
	@echo "  Logs:   $(ACT4_WORKDIR)/logs"
	@echo "================================================================"
	python3 $(VERIFY_HOME)/scripts/run_act4.py \
		--npc-bin "$(ACT4_NPC_BIN)" \
		--objcopy "$(OBJCOPY)" \
		--mrom-img "$(MROM_IMG)" \
		--mem-random-delay $(MEM_RANDOM_DELAY) \
		--mem-random-seed $(MEM_RANDOM_SEED) \
		--jobs $(JOBS) \
		--shard-index $(ACT4_SHARD_INDEX) \
		--shard-count $(ACT4_SHARD_COUNT) \
		--log-dir "$(ACT4_WORKDIR)/logs" \
		--timeout $(ACT4_TIMEOUT) \
		$(ACT4_EBREAK_FLAG) \
		"$(ACT4_ELF_DIR)"

riscof-clean: ## Clean ACT4 artifacts
	rm -rf $(ACT4_WORKDIR)

# ============================================================================
# Classic RISCOF (upstream riscv-arch-test main branch, sail reference model)
# ============================================================================
# Independent of ACT4: runs the stock RISCOF framework with a Raptor DUT plugin
# that drives `sim` via the new --sig signature dump option. Serves as a
# cross-check against the ACT4 flow and is closer to how most RISC-V projects
# (e.g. neorv32, hazard3) exercise RISCOF.
# ============================================================================
RISCOF_CLASSIC_DIR      := $(VERIFY_HOME)/riscof/classic
RISCOF_CLASSIC_SUITE    := $(RISCOF_CLASSIC_DIR)/riscv-arch-test
RISCOF_CLASSIC_WORKDIR  := $(BUILD_DIR)/riscof-classic
RISCOF_CLASSIC_TESTLIST := $(RISCOF_CLASSIC_WORKDIR)/test_list.yaml
RISCOF_CLASSIC_FILTERED_TESTLIST := $(BUILD_DIR)/riscof-classic.raptor-test_list.yaml
RISCOF_CLASSIC_ENV_PATCH := $(VERIFY_HOME)/scripts/patch_riscof_classic_env.py
RISCOF_CLASSIC_VENV ?= $(BUILD_DIR)/riscof-classic-venv
RISCOF_CLASSIC_BIN ?= $(RISCOF_CLASSIC_VENV)/bin/riscof
RISCOF_CLASSIC_PYTHON ?= $(RISCOF_CLASSIC_VENV)/bin/python
# Classic needs the full-access PMP precheck in our pinned Sail 0.17.1 build.
# ACT4 retains its independent SAIL_VERSION requirement above.
RISCOF_CLASSIC_SAIL_VERSION ?= 0.17.1
RISCOF_CLASSIC_SAIL_PREFIX ?= $(BUILD_DIR)/sail-riscv
RISCOF_CLASSIC_PATH := $(RISCOF_CLASSIC_SAIL_PREFIX)/bin:$(PATH)
# Large classic F/D vectors can take minutes in an RTL simulator.  Do not
# inherit the generic 10-second smoke-test budget unless explicitly requested.
RISCOF_CLASSIC_TIMEOUT ?= $(if $(filter command line environment override,$(origin TIMEOUT)),$(TIMEOUT),600)
RISCOF_CLASSIC_SHARD_INDEX ?= 0
RISCOF_CLASSIC_SHARD_COUNT ?= 1
# Use old-framework-3.x: the upstream 'main' branch was replaced by the ACT4
# layout, which drops riscv-test-suite/ in favour of a Makefile+Python flow.
# The classic RISCOF driver still expects the 3.x layout.
RISCOF_CLASSIC_BRANCH   ?= old-framework-3.x

.PHONY: riscof-classic riscof-classic-setup riscof-classic-run riscof-classic-clean riscof-classic-build-npc

.PHONY: riscof-classic-sail
riscof-classic-sail: ## Build the pinned classic Sail reference with Raptor's physical access policy
	JOBS="$(JOBS)" bash "$(VERIFY_HOME)/scripts/build_sail_reference.sh" \
		"$(BUILD_DIR)/sail-reference" "$(RISCOF_CLASSIC_SAIL_PREFIX)"

riscof-classic: riscof-classic-setup ## Run classic RISCOF compliance flow
	+$(MAKE) --no-print-directory riscof-classic-run

riscof-classic-build-npc: ## (Re)build NPC simulator without difftest for RISCOF
	@# RISCOF's DUT plugin invokes sim without `--diff`, so the simulator
	@# must be built with the plain (non-difftest) config; otherwise
	@# init_difftest aborts with `ref_so_file != NULL`.
	@$(MAKE) -C $(NSIM_HOME) o2_defconfig RAPT_CONFIG=$(RAPT_CONFIG) \
		BUILD_PROFILE=$(RISCOF_BUILD_PROFILE) VFLAGS=""
	@$(MAKE) -C $(NSIM_HOME) $(SUBMAKE_JOBS) RAPT_CONFIG=$(RAPT_CONFIG) \
		BUILD_PROFILE=$(RISCOF_BUILD_PROFILE) VFLAGS=""
	@test -f $(RISCOF_NPC_BIN_32) || { echo "[riscof-classic] ERROR: NPC build failed: $(RISCOF_NPC_BIN_32)"; exit 1; }

riscof-classic-setup: ## Clone upstream riscv-arch-test suite
	@if [ ! -d "$(RISCOF_CLASSIC_SUITE)" ]; then \
		echo "[riscof-classic] Cloning riscv-non-isa/riscv-arch-test ($(RISCOF_CLASSIC_BRANCH))..."; \
		mkdir -p "$(RISCOF_CLASSIC_DIR)"; \
		git clone --depth 1 -b $(RISCOF_CLASSIC_BRANCH) \
			https://github.com/riscv-non-isa/riscv-arch-test.git "$(RISCOF_CLASSIC_SUITE)"; \
	else echo "[riscof-classic] Suite already present at $(RISCOF_CLASSIC_SUITE)"; fi
	@if [ ! -x "$(RISCOF_CLASSIC_BIN)" ] && ! command -v riscof >/dev/null 2>&1; then \
		echo "[riscof-classic] 'riscof' not found; bootstrapping venv at $(RISCOF_CLASSIC_VENV)..."; \
		$(PYTHON) -m venv "$(RISCOF_CLASSIC_VENV)" || \
			{ echo "[riscof-classic] ERROR: python venv creation failed."; exit 1; }; \
		"$(RISCOF_CLASSIC_VENV)/bin/pip" install --quiet --upgrade pip && \
		"$(RISCOF_CLASSIC_VENV)/bin/pip" install --quiet riscof || { \
			echo "[riscof-classic] ERROR: pip install riscof failed (network?)."; \
			echo "  Manual fix: $(PYTHON) -m venv $(RISCOF_CLASSIC_VENV) && $(RISCOF_CLASSIC_VENV)/bin/pip install riscof"; \
			exit 1; }; \
	fi
	@SAIL_FOUND_VERSION=$$(PATH="$(RISCOF_CLASSIC_PATH)" sail_riscv_sim --version 2>/dev/null) \
		&& [ "$$SAIL_FOUND_VERSION" = "$(RISCOF_CLASSIC_SAIL_VERSION)" ] \
		|| { echo "[riscof-classic] ERROR: Sail $(RISCOF_CLASSIC_SAIL_VERSION)" \
			"is required (found '$$SAIL_FOUND_VERSION')."; exit 1; }
	@PATH="$(RISCOF_CLASSIC_PATH)" sail_riscv_sim --rv32 --validate-config \
		--config-override "$(RISCOF_CLASSIC_DIR)/plugins/sail_cSim/raptor.json" >/dev/null
	@echo "[riscof-classic] Setup complete."

riscof-classic-run: $(MROM_IMG) riscof-classic-build-npc ## Execute classic RISCOF flow
	@test -d "$(RISCOF_CLASSIC_SUITE)" || \
		{ echo "[riscof-classic] ERROR: suite not found. Run 'make riscof-classic-setup' first."; exit 1; }
	@# RISCOF's framework creates per-test dirs with os.mkdir() (no exist_ok),
	@# so a stale work-dir from a previous run crashes with FileExistsError.
	@# Wipe it before each run.
	rm -rf "$(RISCOF_CLASSIC_WORKDIR)"
	@mkdir -p "$(RISCOF_CLASSIC_WORKDIR)"
	@echo "================================================================"
	@echo "[riscof-classic] Running classic RISCOF flow"
	@echo "  NPC:     $(RISCOF_NPC_BIN_32)"
	@echo "  Suite:   $(RISCOF_CLASSIC_SUITE)"
	@echo "  Workdir: $(RISCOF_CLASSIC_WORKDIR)"
	@echo "================================================================"
	@$(PYTHON) "$(RISCOF_CLASSIC_ENV_PATCH)" \
		--env="$(RISCOF_CLASSIC_SUITE)/riscv-test-suite/env"
	cd "$(RISCOF_CLASSIC_DIR)" && \
		export PATH="$(RISCOF_CLASSIC_PATH)" \
			NPC_BIN="$(RISCOF_NPC_BIN_32)" MROM_IMG="$(MROM_IMG)" \
			NSIM_HOME="$(NSIM_HOME)" RAPT_TIMEOUT="$(RISCOF_CLASSIC_TIMEOUT)" \
			RAPT_JOBS="$(JOBS)" \
			RAPT_MEM_RANDOM_DELAY="$(MEM_RANDOM_DELAY)" \
			RAPT_MEM_RANDOM_SEED="$(MEM_RANDOM_SEED)"; \
		RISCOF_BIN="$(if $(wildcard $(RISCOF_CLASSIC_BIN)),$(RISCOF_CLASSIC_BIN),riscof)"; \
		"$$RISCOF_BIN" testlist \
			--config=config.ini \
			--suite=$(RISCOF_CLASSIC_SUITE)/riscv-test-suite/ \
			--env=$(RISCOF_CLASSIC_SUITE)/riscv-test-suite/env \
			--work-dir="$(RISCOF_CLASSIC_WORKDIR)" && \
		$(if $(wildcard $(RISCOF_CLASSIC_PYTHON)),$(RISCOF_CLASSIC_PYTHON),$(PYTHON)) \
			"$(VERIFY_HOME)/scripts/filter_riscof_testlist.py" \
			--input="$(RISCOF_CLASSIC_TESTLIST)" \
			--output="$(RISCOF_CLASSIC_FILTERED_TESTLIST)" \
			--shard-index="$(RISCOF_CLASSIC_SHARD_INDEX)" \
			--shard-count="$(RISCOF_CLASSIC_SHARD_COUNT)" \
			--drop-legacy-ad && \
		export NPC_BIN="$(RISCOF_NPC_BIN_32)" MROM_IMG="$(MROM_IMG)" \
			NSIM_HOME="$(NSIM_HOME)" RAPT_TIMEOUT="$(RISCOF_CLASSIC_TIMEOUT)" \
			RAPT_JOBS="$(JOBS)" \
			RAPT_MEM_RANDOM_DELAY="$(MEM_RANDOM_DELAY)" \
			RAPT_MEM_RANDOM_SEED="$(MEM_RANDOM_SEED)"; \
		"$$RISCOF_BIN" run \
			--config=config.ini \
			--suite=$(RISCOF_CLASSIC_SUITE)/riscv-test-suite/ \
			--env=$(RISCOF_CLASSIC_SUITE)/riscv-test-suite/env \
			--testfile="$(RISCOF_CLASSIC_FILTERED_TESTLIST)" \
			--work-dir="$(RISCOF_CLASSIC_WORKDIR)" \
			--no-browser
	@test -s "$(RISCOF_CLASSIC_WORKDIR)/report.html" || { \
		echo "[riscof-classic] ERROR: missing report.html; run did not complete."; exit 1; }
	@if ! grep -q 'class="col-result">Failed' "$(RISCOF_CLASSIC_WORKDIR)/report.html"; then \
		echo "[riscof-classic] PASS"; \
	else \
		echo "[riscof-classic] FAIL (see $(RISCOF_CLASSIC_WORKDIR)/report.html)"; \
		exit 1; \
	fi

riscof-classic-clean: ## Clean classic RISCOF artifacts
	rm -rf $(RISCOF_CLASSIC_WORKDIR)

# ============================================================================
# Classic RISCOF (NEMU as DUT)
# ============================================================================
# Runs the same riscv-arch-test compliance suite through NEMU (standalone
# executable) rather than the Raptor sim simulator. This verifies that
# NEMU itself passes the RISCOF suite and produces signatures byte-identical
# to sail_cSim, giving us confidence in the difftest reference model.
# Test suite is shared with the classic flow via symlink; workdir is
# separate so the two flows don't overwrite each other's results.
# ============================================================================
RISCOF_CLASSIC_NEMU_DIR     := $(VERIFY_HOME)/riscof/classic-nemu
RISCOF_CLASSIC_NEMU_SUITE   := $(RISCOF_CLASSIC_NEMU_DIR)/riscv-arch-test
RISCOF_CLASSIC_NEMU_WORKDIR := $(BUILD_DIR)/riscof-classic-nemu-$(ISA)
RISCOF_CLASSIC_NEMU_TESTLIST := $(RISCOF_CLASSIC_NEMU_WORKDIR)/test_list.yaml
RISCOF_CLASSIC_NEMU_FILTERED_TESTLIST := $(RISCOF_CLASSIC_NEMU_WORKDIR)/nemu-test_list.yaml
RISCOF_CLASSIC_NEMU_CONFIG := $(if $(filter rv64,$(ISA)),config-rv64.ini,config.ini)
NEMU_BIN_32  := $(NEMU_HOME)/build/riscv32-nemu-interpreter
NEMU_BIN_64  := $(NEMU_HOME)/build/riscv64-nemu-interpreter

ifeq ($(ISA),rv64)
  NEMU_BIN := $(NEMU_BIN_64)
else
  NEMU_BIN := $(NEMU_BIN_32)
endif

.PHONY: riscof-classic-nemu riscof-classic-nemu-setup riscof-classic-nemu-run \
	riscof-classic-nemu-clean riscof-classic-build-nemu

$(NEMU_BIN_32):
	@echo "[riscof-classic-nemu] Building NEMU standalone executable (rv32)..."
	$(MAKE) -C $(RAPTOR_HOME) build-nemu32

$(NEMU_BIN_64):
	@echo "[riscof-classic-nemu] Building NEMU standalone executable (rv64)..."
	+$(MAKE) -C $(NEMU_HOME) riscv64_defconfig
	+$(MAKE) -C $(NEMU_HOME) $(SUBMAKE_JOBS)

riscof-classic-build-nemu: ## Build NEMU standalone executable for classic RISCOF
	@test "$(ISA)" = rv32 -o "$(ISA)" = rv64 || { echo "Unsupported ISA: $(ISA)"; exit 1; }
	+$(MAKE) -C $(NEMU_HOME) riscv$(patsubst rv%,%,$(ISA))_riscof_defconfig
	+$(MAKE) -C $(NEMU_HOME) $(SUBMAKE_JOBS)
	@test -f $(NEMU_BIN) || { echo "[riscof-classic-nemu] ERROR: NEMU build failed: $(NEMU_BIN)"; exit 1; }

riscof-classic-nemu: riscof-classic-nemu-run ## Run classic RISCOF flow against NEMU

riscof-classic-nemu-setup: riscof-classic-setup riscof-classic-build-nemu
riscof-classic-nemu-setup: ## Ensure NEMU and the arch-test suite are ready
	@mkdir -p "$(RISCOF_CLASSIC_NEMU_DIR)"
	@if [ ! -e "$(RISCOF_CLASSIC_NEMU_SUITE)" ]; then \
		ln -s ../classic/riscv-arch-test "$(RISCOF_CLASSIC_NEMU_SUITE)"; \
		echo "[riscof-classic-nemu] Linked shared architecture test suite"; \
	fi
	@test -L "$(RISCOF_CLASSIC_NEMU_SUITE)" || { \
		echo "[riscof-classic-nemu] ERROR: missing symlink $(RISCOF_CLASSIC_NEMU_SUITE) -> ../classic/riscv-arch-test"; \
		exit 1; }
	@test -x "$(RISCOF_CLASSIC_BIN)" || command -v riscof >/dev/null 2>&1 || \
		{ echo "[riscof-classic-nemu] ERROR: 'riscof' not found."; exit 1; }
	@SAIL_FOUND_VERSION=$$(PATH="$(RISCOF_CLASSIC_PATH)" sail_riscv_sim --version 2>/dev/null) \
		&& [ "$$SAIL_FOUND_VERSION" = "$(RISCOF_CLASSIC_SAIL_VERSION)" ] \
		|| { echo "[riscof-classic-nemu] ERROR: Sail $(RISCOF_CLASSIC_SAIL_VERSION)" \
			"is required (found '$$SAIL_FOUND_VERSION')."; exit 1; }
	@echo "[riscof-classic-nemu] Setup complete. NEMU_BIN=$(NEMU_BIN)"

riscof-classic-nemu-run: riscof-classic-nemu-setup ## Execute classic RISCOF flow with NEMU as DUT
	@test -d "$(RISCOF_CLASSIC_NEMU_SUITE)" || \
		{ echo "[riscof-classic-nemu] ERROR: suite not found. Run 'make riscof-classic-setup' first."; exit 1; }
	@# Same FileExistsError guard as riscof-classic-run: wipe stale work-dir.
	rm -rf "$(RISCOF_CLASSIC_NEMU_WORKDIR)"
	@mkdir -p "$(RISCOF_CLASSIC_NEMU_WORKDIR)"
	@mkdir -p "$(RISCOF_CLASSIC_NEMU_WORKDIR)/tmp"
	@echo "================================================================"
	@echo "[riscof-classic-nemu] Running classic RISCOF flow (NEMU as DUT)"
	@echo "  NEMU:    $(NEMU_BIN)"
	@echo "  Suite:   $(RISCOF_CLASSIC_NEMU_SUITE)"
	@echo "  Workdir: $(RISCOF_CLASSIC_NEMU_WORKDIR)"
	@echo "================================================================"
	@$(PYTHON) "$(RISCOF_CLASSIC_ENV_PATCH)" \
		--env="$(RISCOF_CLASSIC_NEMU_SUITE)/riscv-test-suite/env"
	cd "$(RISCOF_CLASSIC_NEMU_DIR)" && \
		export PATH="$(RISCOF_CLASSIC_PATH)" NEMU_BIN="$(NEMU_BIN)" NEMU_HOME="$(NEMU_HOME)" \
			RAPT_TIMEOUT="$(or $(strip $(TIMEOUT)),10)" RAPT_JOBS="$(JOBS)" \
			RAPT_RISCV_PREFIX="$(CROSS_COMPILE)" TMPDIR="$(RISCOF_CLASSIC_NEMU_WORKDIR)/tmp"; \
		RISCOF_BIN="$(if $(wildcard $(RISCOF_CLASSIC_BIN)),$(RISCOF_CLASSIC_BIN),riscof)"; \
		"$$RISCOF_BIN" testlist \
			--config=$(RISCOF_CLASSIC_NEMU_CONFIG) \
			--suite=$(RISCOF_CLASSIC_NEMU_SUITE)/riscv-test-suite/ \
			--env=$(RISCOF_CLASSIC_NEMU_SUITE)/riscv-test-suite/env \
			--work-dir="$(RISCOF_CLASSIC_NEMU_WORKDIR)" && \
		$(if $(wildcard $(RISCOF_CLASSIC_PYTHON)),$(RISCOF_CLASSIC_PYTHON),$(PYTHON)) \
			"$(VERIFY_HOME)/scripts/filter_riscof_testlist.py" \
			--input="$(RISCOF_CLASSIC_NEMU_TESTLIST)" \
			--output="$(RISCOF_CLASSIC_NEMU_FILTERED_TESTLIST)" \
			--target=nemu --ad-policy=keep && \
		"$$RISCOF_BIN" run \
			--config=$(RISCOF_CLASSIC_NEMU_CONFIG) \
			--suite=$(RISCOF_CLASSIC_NEMU_SUITE)/riscv-test-suite/ \
			--env=$(RISCOF_CLASSIC_NEMU_SUITE)/riscv-test-suite/env \
			--testfile="$(RISCOF_CLASSIC_NEMU_FILTERED_TESTLIST)" \
			--work-dir="$(RISCOF_CLASSIC_NEMU_WORKDIR)" \
			--no-browser
	$(PYTHON) "$(VERIFY_HOME)/scripts/check_riscof_report.py" \
		--report "$(RISCOF_CLASSIC_NEMU_WORKDIR)/report.html" \
		--testlist "$(RISCOF_CLASSIC_NEMU_FILTERED_TESTLIST)"
	@echo "[riscof-classic-nemu] PASS"

riscof-classic-nemu-clean: ## Clean classic-nemu RISCOF artifacts
	rm -rf $(RISCOF_CLASSIC_NEMU_WORKDIR)


# ============================================================================
# Signature-based ISA Tests (lightweight, no ACT4 dependency)
# ============================================================================
SIGTEST_DIR    := $(BUILD_DIR)/sigtest
SIGTEST_LINKER := $(VERIFY_HOME)/scripts/fuzz_link.ld

.PHONY: sigtest sigtest-gen sigtest-run sigtest-clean

sigtest: sigtest-gen sigtest-run ## Generate and run signature-based ISA tests

sigtest-gen: ## Generate signature test programs
	@mkdir -p $(SIGTEST_DIR)
	python3 $(VERIFY_HOME)/scripts/gen_sigtests.py \
		--xlen $(ISA_XLEN) --outdir $(SIGTEST_DIR)
	@echo "[sigtest] Generated tests in $(SIGTEST_DIR)/"

sigtest-run: check-prereqs ## Run signature tests with difftest
	@test -f "$(SIGTEST_DIR)/manifest.txt" || \
		{ echo "[sigtest] ERROR: $(SIGTEST_DIR)/manifest.txt not found. Run 'make sigtest-gen' first."; exit 1; }
	@echo "================================================================"
	@echo "[sigtest] Running signature-based ISA tests with difftest"
	@echo "================================================================"
	@PASS=0; FAIL=0; ERR=0; TOTAL=0; FAIL_LIST=""; \
	while IFS= read -r name; do \
		TOTAL=$$((TOTAL + 1)); \
		src="$(SIGTEST_DIR)/$${name}.S"; \
		elf="$(SIGTEST_DIR)/$${name}.elf"; \
		bin="$(SIGTEST_DIR)/$${name}.bin"; \
		log="$(SIGTEST_DIR)/$${name}.run.log"; \
		if [ ! -f "$$src" ]; then echo "  [SKIP] $$name"; ERR=$$((ERR+1)); continue; fi; \
		if ! $(CC) $(GUEST_CPPFLAGS) -march=$(MARCH) -mabi=$(MABI) -nostdlib -nostartfiles \
			-T $(SIGTEST_LINKER) -o "$$elf" "$$src" 2>"$(SIGTEST_DIR)/$${name}.compile.log"; then \
			echo "  [CERR] $$name: compilation failed"; \
			head -5 "$(SIGTEST_DIR)/$${name}.compile.log" | sed 's/^/         /'; \
			ERR=$$((ERR+1)); continue; fi; \
		$(OBJCOPY) -O binary "$$elf" "$$bin"; \
		set +e; $(TIMEOUT_RUN) $(TIMEOUT) $(NPC_BIN) -b -n $(NPC_MEM_ARGS) \
			-d $(NEMU_SO) -r $(MROM_IMG) "$$bin" </dev/null >"$$log" 2>&1; \
		rc=$$?; set -e; \
		if [ $$rc -eq 0 ]; then \
			if grep -qiE "BAD TRAP|ABORT" "$$log"; then \
				echo "  [FAIL] $$name: BAD TRAP"; FAIL=$$((FAIL+1)); FAIL_LIST="$$FAIL_LIST $$name"; \
				tail -3 "$$log" | sed 's/^/         /'; \
			else echo "  [PASS] $$name"; PASS=$$((PASS+1)); fi; \
		elif [ $$rc -eq 124 ]; then \
			echo "  [TIME] $$name"; FAIL=$$((FAIL+1)); FAIL_LIST="$$FAIL_LIST $$name(timeout)"; \
		else \
			echo "  [FAIL] $$name (exit $$rc)"; FAIL=$$((FAIL+1)); FAIL_LIST="$$FAIL_LIST $$name"; \
			tail -5 "$$log" | sed 's/^/         /'; \
		fi; \
	done < "$(SIGTEST_DIR)/manifest.txt"; \
	echo ""; \
	echo "================================================================"; \
	echo "[sigtest] Results: $$PASS passed, $$FAIL failed, $$ERR errors (total $$TOTAL)"; \
	if [ -n "$$FAIL_LIST" ]; then echo "[sigtest] Failed:$$FAIL_LIST"; fi; \
	echo "================================================================"; \
	[ $$FAIL -eq 0 ] && [ $$ERR -eq 0 ]

sigtest-clean: ## Clean sigtest artifacts
	rm -rf $(SIGTEST_DIR)
