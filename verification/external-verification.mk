# Additional upstream ISA/data-hazard corpus; ACT4 and block-level checks remain separate.
RISCV_TESTS_ROOT ?= $(BUILD_DIR)/riscv-tests
RISCV_TESTS_REPO ?= $(RISCV_TESTS_ROOT)/source
RISCV_TESTS_OUT ?= $(RISCV_TESTS_ROOT)/rv$(ISA_XLEN)-$(RAPT_CONFIG)
RISCV_TESTS_GROUPS ?= ui um ua uc uf ud uzba uzbb uzbc uzbs uzicond
RISCV_TESTS_SELECT ?=
RISCV_TESTS_TIMEOUT ?= 60
RISCV_TESTS_MEM_DELAYS ?= 0 31
RISCV_TESTS_MEM_SEEDS ?= 1
RISCV_TESTS_JOBS ?= 1
RISCV_TESTS_SIM_ROOT ?= $(RISCV_TESTS_ROOT)/sim
RISCV_TESTS_SIM_PROFILE := $(RAPT_CONFIG)-upstream-tests
RISCV_TESTS_NPC ?= $(RISCV_TESTS_SIM_ROOT)/$(RISCV_TESTS_SIM_PROFILE)/riscv$(ISA_XLEN)-npc-sim
RISCV_TESTS_MROM ?= $(RISCV_TESTS_ROOT)/mrom-rv$(ISA_XLEN)/mrom-data.bin
RISCV_TESTS_SPIKE ?= $(wildcard $(NEMU_HOME)/tools/spike-diff/repo/build/spike)
RISCV_TESTS_RUNNER := $(VERIFY_HOME)/scripts/run_riscv_tests.py
RISCV_TESTS_ARGS = --repo "$(RISCV_TESTS_REPO)" --xlen $(ISA_XLEN)

.PHONY: riscv-tests-setup riscv-tests-list riscv-tests-build-sim riscv-tests riscv-tests-driver-check

riscv-tests-setup: ## Fetch the pinned upstream riscv-tests and test environment
	$(PYTHON) "$(RISCV_TESTS_RUNNER)" setup $(RISCV_TESTS_ARGS)

riscv-tests-list: ## List selected upstream physical-environment ISA tests without running them
	$(PYTHON) "$(RISCV_TESTS_RUNNER)" list $(RISCV_TESTS_ARGS) \
		--groups $(RISCV_TESTS_GROUPS) --tests $(RISCV_TESTS_SELECT)

riscv-tests-build-sim: ## Build an isolated difftest-capable NPC and matching MROM
	$(MAKE) -C "$(NSIM_HOME)" all RAPT_CONFIG="$(RAPT_CONFIG)" DIFFTEST=1 \
		BUILD_ROOT="$(RISCV_TESTS_SIM_ROOT)" BUILD_PROFILE="$(RISCV_TESTS_SIM_PROFILE)" \
		VFLAGS="$(VFLAGS)"
	$(MAKE) -C "$(NSIM_HOME)/csrc/mem/mrom-data" all \
		BUILD_DIR="$(dir $(RISCV_TESTS_MROM))" ISA64=$(if $(filter 64,$(ISA_XLEN)),1,0)
	$(MAKE) -C "$(NSIM_HOME)" nemu-reference RAPT_CONFIG="$(RAPT_CONFIG)" \
		BUILD_ROOT="$(RISCV_TESTS_SIM_ROOT)" BUILD_PROFILE="$(RISCV_TESTS_SIM_PROFILE)" \
		VFLAGS="$(VFLAGS)"

riscv-tests: riscv-tests-setup riscv-tests-build-sim ## Run upstream tests with NEMU and optional Spike
	$(PYTHON) "$(RISCV_TESTS_RUNNER)" run $(RISCV_TESTS_ARGS) \
		--npc "$(RISCV_TESTS_NPC)" --mrom "$(RISCV_TESTS_MROM)" --nemu "$(NEMU_SO)" \
		$(if $(RISCV_TESTS_SPIKE),--spike "$(RISCV_TESTS_SPIKE)") \
		--cross "$(CROSS_COMPILE)" --output "$(RISCV_TESTS_OUT)" --preset "$(RAPT_CONFIG)" \
		--groups $(RISCV_TESTS_GROUPS) --tests $(RISCV_TESTS_SELECT) \
		--timeout $(RISCV_TESTS_TIMEOUT) --jobs $(RISCV_TESTS_JOBS) \
		--mem-delays $(RISCV_TESTS_MEM_DELAYS) --mem-seeds $(RISCV_TESTS_MEM_SEEDS)

riscv-tests-driver-check: ## Check HTIF termination and upstream-runner failure handling
	cd "$(VERIFY_HOME)/scripts" && $(PYTHON) -m unittest \
		test_external_drivers.UpstreamRunnerTest test_external_drivers.HtifMemoryTest

# Independent model checker and the upstream academic Cascade program generator.
PONO_OUT ?= $(BUILD_DIR)/pono-recovery
PONO ?= $(RAPTOR_HOME)/third_party/oss-cad-suite/bin/pono
BTORSIM ?= $(RAPTOR_HOME)/third_party/oss-cad-suite/bin/btorsim
PONO_ARGS ?=
CASCADE_ROOT ?= $(BUILD_DIR)/cascade
CASCADE_REPO ?= $(CASCADE_ROOT)/source
CASCADE_VENV ?= $(CASCADE_ROOT)/venv
CASCADE_PYTHON ?= $(CASCADE_VENV)/bin/python
CASCADE_OUT ?= $(CASCADE_ROOT)/rv$(ISA_XLEN)-$(RAPT_CONFIG)
CASCADE_SPIKE ?= $(NEMU_HOME)/tools/spike-diff/repo/build/spike
CASCADE_SEEDS ?= 0 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15
CASCADE_BLOCKS ?= 20
CASCADE_INSTRUCTIONS ?= 1000
CASCADE_MEM_DELAYS ?= 0 31
CASCADE_TIMEOUT ?= 120
CASCADE_MEM_BYTES ?= 65536
CASCADE_MEMORY_SEED ?= 1
CASCADE_ISA_PROFILE ?= gc
CASCADE_RUNNER := $(VERIFY_HOME)/scripts/cascade_fuzz.py
EXTENDED_CAMPAIGN_OUT ?= $(BUILD_DIR)/extended-campaign
EXTENDED_CAMPAIGN_SECONDS ?= 10800
EXTENDED_CAMPAIGN_PRESETS ?= small middle-cache default-w4-cache
EXTENDED_CAMPAIGN_XLENS ?= 32 64

.PHONY: formal-pono-recovery cascade-setup cascade-fuzz advanced-driver-check
.PHONY: extended-campaign

formal-pono-recovery: ## Prove recovery selection with Pono; replay covers and mutation failures
	$(PYTHON) "$(VERIFY_HOME)/scripts/pono_recovery.py" --output "$(PONO_OUT)" \
		--pono "$(PONO)" --btorsim "$(BTORSIM)" $(PONO_ARGS)

cascade-setup: ## Fetch pinned Cascade sources and install its isolated Python dependencies
	$(PYTHON) "$(CASCADE_RUNNER)" setup --repo "$(CASCADE_REPO)"
	@test -x "$(CASCADE_PYTHON)" || $(PYTHON) -m venv "$(CASCADE_VENV)"
	"$(CASCADE_PYTHON)" -m pip install numpy==2.4.6 filelock==4.2.4

# Reuse the isolated difftest-capable simulator/MROM build, without fetching riscv-tests.
cascade-fuzz: riscv-tests-build-sim ## Run Cascade plus Spike state checks and NEMU lockstep
	"$(CASCADE_PYTHON)" "$(CASCADE_RUNNER)" run --repo "$(CASCADE_REPO)" \
		--output "$(CASCADE_OUT)" --xlen $(ISA_XLEN) --preset "$(RAPT_CONFIG)" \
		--npc "$(RISCV_TESTS_NPC)" --mrom "$(RISCV_TESTS_MROM)" --nemu "$(NEMU_SO)" \
		--spike "$(CASCADE_SPIKE)" --objcopy "$(CROSS_COMPILE)objcopy" \
		--seeds $(CASCADE_SEEDS) --blocks $(CASCADE_BLOCKS) \
		--instructions $(CASCADE_INSTRUCTIONS) --mem-delays $(CASCADE_MEM_DELAYS) \
		--isa-profile "$(CASCADE_ISA_PROFILE)" --mem-bytes $(CASCADE_MEM_BYTES) \
		--memory-seed $(CASCADE_MEMORY_SEED) \
		--timeout $(CASCADE_TIMEOUT)

advanced-driver-check: ## Check formal outcomes, epilogue guards and checkpoint failure detection
	cd "$(VERIFY_HOME)/scripts" && $(PYTHON) -m unittest $(addprefix test_external_drivers.,\
		PonoOutcomes CascadeChecks ExtendedCampaignChecks)

extended-campaign: ## Run snapshotted formal/fuzz lanes for at least three active hours each
	$(PYTHON) "$(VERIFY_HOME)/scripts/extended_campaign.py" \
		--output "$(EXTENDED_CAMPAIGN_OUT)" --seconds $(EXTENDED_CAMPAIGN_SECONDS) \
		--presets $(EXTENDED_CAMPAIGN_PRESETS) --xlens $(EXTENDED_CAMPAIGN_XLENS) \
		--cascade-repo "$(CASCADE_REPO)" --python "$(CASCADE_PYTHON)" \
		--spike "$(CASCADE_SPIKE)" --nemu32 "$(NEMU_SO_32)" --nemu64 "$(NEMU_SO_64)" \
		--objcopy "$(CROSS_COMPILE)objcopy" --cross "$(CROSS_COMPILE)" \
		--pono "$(PONO)" --btorsim "$(BTORSIM)"

# P1 verification suite entry points: RVWMO litmus, RTLCheck LSU, AST mutation, RVV/H fuzz.
LITMUS_OUT ?= $(BUILD_DIR)/rvwmo-litmus
RTLCHECK_OUT ?= $(BUILD_DIR)/rtlcheck-lsu
RVV_HYP_OUT ?= $(BUILD_DIR)/rvv-hyp-fuzz
RVV_HYP_MODE ?= rvv
RVV_HYP_NUM ?= 50
RVV_HYP_BLOCKS ?= 10
FORCE_RISCV_ROOT ?= $(BUILD_DIR)/force-riscv

.PHONY: rvwmo-litmus-gen formal-rtlcheck-lsu rvv-hyp-fuzz-gen p1-unittests force-riscv-check

rvwmo-litmus-gen: ## Generate RVWMO litmus .S suite and herd7 .litmus exports
	$(PYTHON) "$(VERIFY_HOME)/litmus/rvwmo_litmus.py" generate \
		--xlen $(ISA_XLEN) --outdir "$(LITMUS_OUT)/rv$(ISA_XLEN)"
	$(PYTHON) "$(VERIFY_HOME)/litmus/rvwmo_litmus.py" export-herd7 \
		--outdir "$(LITMUS_OUT)/herd7"

formal-rtlcheck-lsu: ## Prove LSU/SQ RVWMO ordering axioms and AST mutation controls
	PYTHONPATH="$(VERIFY_HOME)/scripts" $(PYTHON) "$(VERIFY_HOME)/scripts/rtlcheck_formal.py" \
		--output "$(RTLCHECK_OUT)"

rvv-hyp-fuzz-gen: ## Generate constrained-random RVV 1.0 or Hypervisor stress suite
	$(PYTHON) "$(VERIFY_HOME)/scripts/rvv_hyp_fuzz.py" --mode "$(RVV_HYP_MODE)" \
		--seed $(SEED) --num $(RVV_HYP_NUM) --blocks $(RVV_HYP_BLOCKS) \
		--outdir "$(RVV_HYP_OUT)/$(RVV_HYP_MODE)"

p1-unittests: ## Run unit tests for AST mutator, RVWMO litmus, and RVV/H fuzzer
	PYTHONPATH="$(VERIFY_HOME)/scripts" $(PYTHON) -m unittest -v \
		test_external_drivers.AstMutatorTest \
		test_external_drivers.RvwmoLitmusTest \
		test_external_drivers.RvvHypFuzzTest

force-riscv-check: ## Check external FORCE-RISCV checkout availability for RVV/H fuzzing
	@test -d "$(FORCE_RISCV_ROOT)" || { \
		echo "FORCE-RISCV not found at $(FORCE_RISCV_ROOT)."; \
		echo "Clone https://github.com/openhwgroup/force-riscv and set FORCE_RISCV_ROOT=<path>."; \
		exit 1; }
	@echo "[force-riscv] Found checkout at $(FORCE_RISCV_ROOT)"

# RISCover (CISPA differential Linux user-space CPU fuzzer) and continuous Linux Cascade.
RISCOVER_ROOT ?= $(BUILD_DIR)/riscover
RISCOVER_OUT ?= $(RISCOVER_ROOT)/campaign
RISCOVER_PROFILE ?= rv64gcv
RISCOVER_SEQ_LEN ?= 5
RISCOVER_PORT ?= 13370
RISCOVER_SEED ?= 1
RISCOVER_REMOTE_SSH ?=
RISCOVER_SERVER_IP ?=
RISCOVER_DUT_NAME ?= raptor-ku15p
RISCOVER_MAX_HOURS ?= 0
RISCOVER_MAX_BUGS ?= 0
RISCOVER_STATUS_INTERVAL ?= 15
RISCOVER_CROSS ?= riscv64-linux-gnu-

CASCADE_LINUX_RUNNER ?= $(CASCADE_ROOT)/bin/cascade-linux-runner
CASCADE_CAMPAIGN_OUT ?= $(CASCADE_ROOT)/linux-campaign
CASCADE_BACKEND ?= linux-local
CASCADE_REMOTE_SSH ?=
CASCADE_START_SEED ?= 0
CASCADE_MAX_SEEDS ?= 0
CASCADE_MAX_HOURS ?= 0
CASCADE_MAX_BUGS ?= 0
CASCADE_WORKERS ?= 4
CASCADE_STATUS_INTERVAL ?= 15

.PHONY: riscover-setup riscover-build-client riscover-smoke riscover-fuzz
.PHONY: cascade-build-linux-runner cascade-linux-smoke cascade-linux-campaign

riscover-setup: ## Clone pinned CISPA RISCover, fetch LFS assets, build static zlib and venv
	$(PYTHON) "$(VERIFY_HOME)/scripts/riscover_fuzz.py" setup \
		--root "$(RISCOVER_ROOT)" --cross "$(RISCOVER_CROSS)"

riscover-build-client: ## Cross-compile static riscv64 RISCover clients (rv64gc and rv64gcv)
	$(PYTHON) "$(VERIFY_HOME)/scripts/riscover_fuzz.py" build-client \
		--root "$(RISCOVER_ROOT)" --cross "$(RISCOVER_CROSS)" \
		--profile rv64gc --seq-len $(RISCOVER_SEQ_LEN)
	$(PYTHON) "$(VERIFY_HOME)/scripts/riscover_fuzz.py" build-client \
		--root "$(RISCOVER_ROOT)" --cross "$(RISCOVER_CROSS)" \
		--profile rv64gcv --seq-len $(RISCOVER_SEQ_LEN)

riscover-smoke: ## Run short local dual-QEMU RISCover end-to-end smoke test
	$(PYTHON) "$(VERIFY_HOME)/scripts/riscover_fuzz.py" run \
		--root "$(RISCOVER_ROOT)" --output "$(RISCOVER_ROOT)/smoke" \
		--profile "$(RISCOVER_PROFILE)" --seq-len $(RISCOVER_SEQ_LEN) \
		--port $(RISCOVER_PORT) --seed $(RISCOVER_SEED) \
		--smoke-dual-qemu --max-hours 0.005 --status-interval 4

riscover-fuzz: ## Run continuous RISCover server + QEMU ref against remote Linux board
	$(PYTHON) "$(VERIFY_HOME)/scripts/riscover_fuzz.py" run \
		--root "$(RISCOVER_ROOT)" --output "$(RISCOVER_OUT)" \
		--profile "$(RISCOVER_PROFILE)" --seq-len $(RISCOVER_SEQ_LEN) \
		--port $(RISCOVER_PORT) --seed $(RISCOVER_SEED) \
		$(if $(RISCOVER_REMOTE_SSH),--remote-ssh "$(RISCOVER_REMOTE_SSH)") \
		$(if $(RISCOVER_SERVER_IP),--server-ip "$(RISCOVER_SERVER_IP)") \
		--dut-name "$(RISCOVER_DUT_NAME)" \
		--max-hours $(RISCOVER_MAX_HOURS) --max-bugs $(RISCOVER_MAX_BUGS) \
		--status-interval $(RISCOVER_STATUS_INTERVAL)

cascade-build-linux-runner: ## Cross-compile static riscv64 Linux user-space Cascade runner
	$(PYTHON) "$(VERIFY_HOME)/scripts/cascade_campaign.py" build-linux-runner \
		--cross "$(RISCOVER_CROSS)" --out "$(CASCADE_LINUX_RUNNER)"

cascade-linux-smoke: cascade-build-linux-runner ## Run short local QEMU Cascade Linux-user smoke
	$(PYTHON) "$(VERIFY_HOME)/scripts/cascade_campaign.py" run \
		--repo "$(CASCADE_REPO)" --cascade-python "$(CASCADE_PYTHON)" \
		--spike "$(CASCADE_SPIKE)" --linux-runner "$(CASCADE_LINUX_RUNNER)" \
		--output "$(CASCADE_ROOT)/linux-smoke" --backend linux-local \
		--isa-profile "$(CASCADE_ISA_PROFILE)" --objcopy "$(RISCOVER_CROSS)objcopy" \
		--max-seeds 8 --workers $(CASCADE_WORKERS) --status-interval 2

cascade-linux-campaign: cascade-build-linux-runner ## Run continuous Cascade campaign on Linux board
	$(PYTHON) "$(VERIFY_HOME)/scripts/cascade_campaign.py" run \
		--repo "$(CASCADE_REPO)" --cascade-python "$(CASCADE_PYTHON)" \
		--spike "$(CASCADE_SPIKE)" --linux-runner "$(CASCADE_LINUX_RUNNER)" \
		--output "$(CASCADE_CAMPAIGN_OUT)" --backend "$(CASCADE_BACKEND)" \
		$(if $(CASCADE_REMOTE_SSH),--remote-ssh "$(CASCADE_REMOTE_SSH)") \
		--isa-profile "$(CASCADE_ISA_PROFILE)" --objcopy "$(RISCOVER_CROSS)objcopy" \
		--start-seed $(CASCADE_START_SEED) --max-seeds $(CASCADE_MAX_SEEDS) \
		--max-hours $(CASCADE_MAX_HOURS) --max-bugs $(CASCADE_MAX_BUGS) \
		--blocks $(CASCADE_BLOCKS) --instructions $(CASCADE_INSTRUCTIONS) \
		--mem-bytes $(CASCADE_MEM_BYTES) --timeout $(CASCADE_TIMEOUT) \
		--workers $(CASCADE_WORKERS) --status-interval $(CASCADE_STATUS_INTERVAL)
