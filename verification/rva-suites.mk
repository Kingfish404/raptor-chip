# ============================================================================
# RVA22S64 / RVA23S64 Guest Suites, Checkpoints and MMIO Checks
# ============================================================================
# Included by verification/Makefile.

# Compare arbitrary simulator profiles with the shared workload tools; keep
# per-experiment port counts, scan windows and PPA snapshots outside this file.
INTEGER_SYSTEM_PORT_BIN ?= $(NSIM_HOME)/build/integer-ports-3-system-1/riscv32-npc-sim
INTEGER_SYSTEM_PORT_FP_DIR := $(BUILD_DIR)/integer-system-port-fp
.PHONY: integer-system-port-fp-test

ORDERED_HEAD_FP_BIN ?= $(NPC_BIN_32)
ORDERED_HEAD_FP_DIR := $(BUILD_DIR)/ordered-head-fp-rv32
.PHONY: ordered-head-fp-rv32
ordered-head-fp-rv32: ## Mixed load/S/D arithmetic self-check on an already-built RV32 simulator
	@test -x "$(ORDERED_HEAD_FP_BIN)" && test -f "$(NEMU_SO_32)" && test -f "$(MROM_IMG)"
	@mkdir -p "$(ORDERED_HEAD_FP_DIR)"
	$(CC) $(GUEST_CPPFLAGS) -march=rv32imafdc_zicsr -mabi=ilp32 -nostdlib -nostartfiles \
		-T "$(VERIFY_HOME)/scripts/fuzz_link.ld" -o "$(ORDERED_HEAD_FP_DIR)/test.elf" \
		"$(RAPTOR_HOME)/app/tests/baremetal/ordered_head_fp.S"
	$(OBJCOPY) -O binary "$(ORDERED_HEAD_FP_DIR)/test.elf" "$(ORDERED_HEAD_FP_DIR)/test.bin"
	@set -e; cd "$(NSIM_HOME)"; \
		"$(ORDERED_HEAD_FP_BIN)" -b -n --no-lightsss -t 120 \
		-d "$(NEMU_SO_32)" -r "$(MROM_IMG)" "$(ORDERED_HEAD_FP_DIR)/test.bin" \
		>"$(ORDERED_HEAD_FP_DIR)/run.log" 2>&1
	@grep -q "HIT GOOD TRAP" "$(ORDERED_HEAD_FP_DIR)/run.log"
	@! grep -qiE "HIT BAD TRAP|mismatch|\\[ERROR\\]" "$(ORDERED_HEAD_FP_DIR)/run.log"
	@echo "PASS: ordered-head FP RV32 mixed load/S/D arithmetic"

FP_PRODUCT_STREAM_BIN ?= $(NPC_BIN_$(FP_PRODUCT_STREAM_XLEN))
FP_PRODUCT_STREAM_REF ?= $(NEMU_SO_$(FP_PRODUCT_STREAM_XLEN))
FP_PRODUCT_STREAM_DIR = $(BUILD_DIR)/fp-product-stream-rv$(FP_PRODUCT_STREAM_XLEN)
.PHONY: fp-product-stream-rv32 fp-product-stream-rv64
fp-product-stream-rv32: FP_PRODUCT_STREAM_XLEN = 32
fp-product-stream-rv64: FP_PRODUCT_STREAM_XLEN = 64
# MUL/FMA handoff and flags on an already-built simulator; supply matching MROM_IMG.
fp-product-stream-rv32 fp-product-stream-rv64:
	@test -x "$(FP_PRODUCT_STREAM_BIN)" && test -f "$(FP_PRODUCT_STREAM_REF)" && test -f "$(MROM_IMG)"
	@mkdir -p "$(FP_PRODUCT_STREAM_DIR)"
	$(CC) $(GUEST_CPPFLAGS) -march=rv$(FP_PRODUCT_STREAM_XLEN)imafdc_zicsr \
		-mabi=$(if $(filter 64,$(FP_PRODUCT_STREAM_XLEN)),lp64,ilp32) -nostdlib -nostartfiles \
		-T "$(VERIFY_HOME)/scripts/fuzz_link.ld" -o "$(FP_PRODUCT_STREAM_DIR)/test.elf" \
		"$(RAPTOR_HOME)/app/tests/baremetal/fp_product_stream.S"
	$(OBJCOPY) -O binary "$(FP_PRODUCT_STREAM_DIR)/test.elf" "$(FP_PRODUCT_STREAM_DIR)/test.bin"
	@sha256sum "$(FP_PRODUCT_STREAM_BIN)" "$(FP_PRODUCT_STREAM_REF)" "$(MROM_IMG)" \
		"$(FP_PRODUCT_STREAM_DIR)/test.bin" > "$(FP_PRODUCT_STREAM_DIR)/inputs.sha256"
	@set -e; cd "$(NSIM_HOME)"; \
		"$(FP_PRODUCT_STREAM_BIN)" -b -n --no-lightsss -t 120 \
		-d "$(FP_PRODUCT_STREAM_REF)" -r "$(MROM_IMG)" "$(FP_PRODUCT_STREAM_DIR)/test.bin" \
		>"$(FP_PRODUCT_STREAM_DIR)/run.log" 2>&1
	@grep -q "HIT GOOD TRAP" "$(FP_PRODUCT_STREAM_DIR)/run.log"
	@! grep -qiE 'HIT BAD TRAP|mismatch|\[ERROR\]' "$(FP_PRODUCT_STREAM_DIR)/run.log"
	@echo "PASS: FP product stream RV$(FP_PRODUCT_STREAM_XLEN)"

integer-system-port-fp-test: ## Check FP/system shared completion with system capability at port 1
	@test -x "$(INTEGER_SYSTEM_PORT_BIN)" || { echo "missing $(INTEGER_SYSTEM_PORT_BIN)"; exit 1; }
	@mkdir -p "$(INTEGER_SYSTEM_PORT_FP_DIR)"
	$(CC) $(GUEST_CPPFLAGS) -march=rv32imafdc_zicsr -mabi=ilp32 -nostdlib -nostartfiles \
		-T "$(VERIFY_HOME)/scripts/fuzz_link.ld" \
		-o "$(INTEGER_SYSTEM_PORT_FP_DIR)/test.elf" \
		"$(RAPTOR_HOME)/app/tests/baremetal/integer_system_port_fp.S"
	$(OBJCOPY) -O binary "$(INTEGER_SYSTEM_PORT_FP_DIR)/test.elf" \
		"$(INTEGER_SYSTEM_PORT_FP_DIR)/test.bin"
	@if ! (cd "$(NSIM_HOME)"; \
		"$(INTEGER_SYSTEM_PORT_BIN)" -b -n --no-lightsss -t 120 \
		-d "$(NEMU_SO_32)" -r "$(MROM_IMG)" \
		"$(INTEGER_SYSTEM_PORT_FP_DIR)/test.bin" \
		>"$(INTEGER_SYSTEM_PORT_FP_DIR)/run.log" 2>&1); then \
		tail -80 "$(INTEGER_SYSTEM_PORT_FP_DIR)/run.log"; exit 1; \
	fi
	@grep -q "HIT GOOD TRAP" "$(INTEGER_SYSTEM_PORT_FP_DIR)/run.log" || { \
		tail -80 "$(INTEGER_SYSTEM_PORT_FP_DIR)/run.log"; exit 1; }
	@! grep -qiE "HIT BAD TRAP|mismatch|ERROR" "$(INTEGER_SYSTEM_PORT_FP_DIR)/run.log" || { \
		tail -80 "$(INTEGER_SYSTEM_PORT_FP_DIR)/run.log"; exit 1; }
	@echo "[integer-system-port] FP result, fflags CSR, NEMU difftest: PASS"


.PHONY: rva22s64-zkt-core-timing-run
rva22s64-zkt-core-timing-run: $(RVA22S64_MROM)
	$(PYTHON) "$(VERIFY_HOME)/scripts/zkt_core_timing.py" --xlen $(RVA22S64_XLEN) \
		--npc "$(RVA22S64_NPC)" --reference "$(NEMU_SO_$(RVA22S64_XLEN))" \
		--mrom "$(RVA22S64_MROM)" --output "$(BUILD_DIR)/zkt-core-timing"

# End-to-end supervisor test: caller supplies freshly built RV64 DUT/reference.
# Separate build/run targets keep shared simulator configuration mutations
# explicit and allow repeated memory timing runs with the exact same binaries.
RVA22S64_CORE_PROFILE ?= rva22s64-rv$(RVA22S64_XLEN)
RVA22S64_VFLAGS = $(if $(filter 64,$(RVA22S64_XLEN)),-DRAPT_RV64,) $(VFLAGS)
RVA22S64_PRIV_DIR := $(BUILD_DIR)/rva22s64-privileged-rv$(RVA22S64_XLEN)
RVA22S64_NPC ?= $(NSIM_HOME)/build/$(RVA22S64_CORE_PROFILE)/riscv$(RVA22S64_XLEN)-npc-sim
.PHONY: rva22s64-privileged-build rva22s64-privileged-run rva22s64-privileged-run-rv32 rva22s64-privileged-run-rv64
rva22s64-privileged-run-rv32:
	$(MAKE) rva22s64-privileged-run RVA22S64_XLEN=32
rva22s64-privileged-run-rv64:
	$(MAKE) rva22s64-privileged-run RVA22S64_XLEN=64
rva22s64-privileged-build:
	$(MAKE) -C "$(RAPTOR_HOME)" verilog
	$(MAKE) -C "$(NSIM_HOME)" RAPT_CONFIG=default BUILD_PROFILE="$(RVA22S64_CORE_PROFILE)" \
		VFLAGS="$(RVA22S64_VFLAGS)" nemu-reference all
rva22s64-privileged-run: $(RVA22S64_MROM)
	@mkdir -p "$(RVA22S64_PRIV_DIR)"
	$(CC) $(GUEST_CPPFLAGS) -march=rv$(RVA22S64_XLEN)imac_zicsr_zifencei \
		-mabi=$(if $(filter 64,$(RVA22S64_XLEN)),lp64,ilp32) -nostdlib -nostartfiles -static \
		-Wl,--no-relax -T "$(FUZZ_LINKER)" "$(RAPTOR_HOME)/app/tests/baremetal/rva22s64_privileged.S" \
		-o "$(RVA22S64_PRIV_DIR)/privileged.elf"
	$(OBJCOPY) -O binary "$(RVA22S64_PRIV_DIR)/privileged.elf" "$(RVA22S64_PRIV_DIR)/privileged.bin"
	$(PYTHON) "$(VERIFY_HOME)/scripts/rva22s64_privileged.py" \
		--npc "$(RVA22S64_NPC)" --reference "$(NEMU_SO_$(RVA22S64_XLEN))" --mrom "$(MROM_IMG)" \
		--image "$(RVA22S64_PRIV_DIR)/privileged.bin" --output "$(RVA22S64_PRIV_DIR)/runs"

# Directed guest programs, one name each: app/tests/baremetal/<name with _>.S
# unless a per-case RVA22S64_TEST_SOURCE override below says otherwise.
RVA22S64_CASES := \
	amo-access-fault amo-minmax amo-page-fault atomic-pma bare-mode-switch bare-pa-alias bit-xlen-legality \
	branch-sq-forward btb-amo-slot-reuse btb-exception-slot-reuse \
	bus-read-error bus-write-error cycle-counter clint-mtime-shared clint-mtime-write \
	clint-subword clint-subword-msip clint-subword-time clint-subword-write clint-width \
	clint-word-irq compressed-register-legality compressed-zero-immediate csr-architectural \
	data-span fence-i-self-modify fp-ooo fp-context fp-page-nested-irq fp-page-retry fp-privilege \
	hpm-permissions ifetch-asid-recycle ifetch-cross-page ifetch-mapping-replace ifetch-pma \
	ifetch-superpage-replace load-overlap-widths load-pmp-float load-pmp-footprint \
	load-pmp-translated load-pmp-translated-float lrsc-exact-extent lrsc-misaligned \
	lrsc-reservation lsu-dependence-disjoint lsu-dependence-alias lsu-dependence-late-data \
	m-privileged-edges platform-memory-map plic-completion-context \
	plic-completion-id plic-contract pmp-address-span ptw-pma ptw-pmp-span readonly-pma \
	split-page-fault split-page-permissions sram-pma store-cross-page store-overlap \
	store-overlap-widths svinval-page-retry svpbmt-enabled svpbmt-wrong-ifetch svpbmt-wrong-path \
	zero-pma zexth-xlen
# Cases whose sources #error on RV32 (Sv39, high PMP or mode-switch scope).
RVA22S64_RV64_CASES := \
	bare-mode-switch bare-pa-alias fp-page-nested-irq fp-page-retry ifetch-superpage-replace pmp-address-span \
	svinval-page-retry svpbmt-enabled svpbmt-wrong-ifetch svpbmt-wrong-path
RVA22S64_CASE_TARGETS := $(RVA22S64_CASES:%=rva22s64-%-run)
.PHONY: $(RVA22S64_CASE_TARGETS) rva22s64-directed
rva22s64-directed: ## Run every directed RVA22S64 case for RVA22S64_XLEN (skips RV64-only on RV32)
	@$(MAKE) --no-print-directory -k \
		$(if $(filter 32,$(RVA22S64_XLEN)),\
			$(filter-out $(RVA22S64_RV64_CASES:%=rva22s64-%-run),$(RVA22S64_CASE_TARGETS)),\
			$(RVA22S64_CASE_TARGETS))
# Shared guest sources keep separate named scenarios and output directories.
RVA22S64_TEST_DIR ?= $(RAPTOR_HOME)/app/tests/baremetal
RVA22S64_TEST_SOURCE ?= $(subst -,_,$(patsubst rva22s64-%-run,%,$@))
rva22s64-clint-mtime-shared-run: RVA22S64_TEST_SOURCE = clint_mtime_write
rva22s64-clint-mtime-shared-run: RVA22S64_CASE_CPPFLAGS = -DCHECK_CSR_TIME=1
rva22s64-fp-page-nested-irq-run: RVA22S64_TEST_SOURCE = fp_page_retry
rva22s64-fp-page-nested-irq-run: RVA22S64_CASE_CPPFLAGS = -DFP_PAGE_NESTED_IRQ=1
rva22s64-svinval-page-retry-run: RVA22S64_TEST_SOURCE = fp_page_retry
rva22s64-svinval-page-retry-run: RVA22S64_CASE_CPPFLAGS = -DFP_PAGE_SINVAL=1
rva22s64-load-pmp-float-run: RVA22S64_TEST_SOURCE = load_pmp_footprint
rva22s64-load-pmp-float-run: RVA22S64_CASE_CPPFLAGS = -DPMP_TEST_FP=1
rva22s64-load-pmp-translated-float-run: RVA22S64_TEST_SOURCE = load_pmp_translated
rva22s64-load-pmp-translated-float-run: RVA22S64_CASE_CPPFLAGS = -DPMP_TEST_FP=1
rva22s64-lsu-dependence-disjoint-run \
rva22s64-lsu-dependence-alias-run \
rva22s64-lsu-dependence-late-data-run: RVA22S64_TEST_SOURCE = lsu_dependence
rva22s64-lsu-dependence-disjoint-run: RVA22S64_CASE_CPPFLAGS = -DLSU_DEPENDENCE_CASE=0
rva22s64-lsu-dependence-alias-run: RVA22S64_CASE_CPPFLAGS = -DLSU_DEPENDENCE_CASE=1
rva22s64-lsu-dependence-late-data-run: RVA22S64_CASE_CPPFLAGS = -DLSU_DEPENDENCE_CASE=2
rva22s64-lrsc-exact-extent-run: RVA22S64_TEST_SOURCE = lrsc_reservation
rva22s64-lrsc-exact-extent-run: RVA22S64_CASE_CPPFLAGS = -DREQUIRE_EXACT_LR_EXTENT=1
rva22s64-ptw-pma-run: RVA22S64_TEST_SOURCE = ptw_pmp_span
rva22s64-ptw-pma-run: RVA22S64_CASE_CPPFLAGS = -DPTW_PMA_TEST=1
rva22s64-split-page-permissions-run: RVA22S64_TEST_SOURCE = split_page_fault
rva22s64-split-page-permissions-run: RVA22S64_CASE_CPPFLAGS = -DSPLIT_EXEC_ONLY=1
rva22s64-store-cross-page-run: RVA22S64_TEST_SOURCE = split_page_fault
rva22s64-store-cross-page-run: RVA22S64_CASE_CPPFLAGS = -DCROSS_PAGE_ONLY=1
rva22s64-readonly-pma-run: RVA22S64_TEST_SOURCE = zero_pma
rva22s64-readonly-pma-run: RVA22S64_CASE_CPPFLAGS = -DPMA_READONLY=1
rva22s64-plic-completion-context-run rva22s64-plic-completion-id-run: RVA22S64_TEST_SOURCE = plic_contract
rva22s64-plic-completion-context-run: RVA22S64_CASE_CPPFLAGS = -DPLIC_CASE=2
rva22s64-plic-completion-id-run: RVA22S64_CASE_CPPFLAGS = -DPLIC_CASE=1
rva22s64-clint-subword-write-run rva22s64-clint-subword-time-run \
	rva22s64-clint-subword-msip-run: RVA22S64_TEST_SOURCE = clint_subword
rva22s64-clint-subword-write-run: RVA22S64_CASE_CPPFLAGS = -DCLINT_SUBWORD_CASE=1
rva22s64-clint-subword-time-run: RVA22S64_CASE_CPPFLAGS = -DCLINT_SUBWORD_CASE=2
rva22s64-clint-subword-msip-run: RVA22S64_CASE_CPPFLAGS = -DCLINT_SUBWORD_CASE=3
RVA22S64_TEST_MARCH ?= rv$(RVA22S64_XLEN)imac_zicsr_zifencei
.PHONY: rva22s64-svpbmt-axi-check
.PHONY: rva22s64-svpbmt-cross-page-check
rva22s64-svpbmt-cross-page-check: RVA22S64_XLEN = 64
rva22s64-svpbmt-cross-page-check: $(RVA22S64_MROM)
	$(PYTHON) "$(VERIFY_HOME)/scripts/svpbmt_cross_page.py" \
		--npc "$(RVA22S64_NPC)" --reference "$(NEMU_SO_64)" --mrom "$(MROM_IMG)" \
		--output "$(BUILD_DIR)/svpbmt-cross-page"
# Supply an RV64 DUT built with VFLAGS="-DRAPT_RV64 -DRAPT_AXI_OBSERVE".
rva22s64-svpbmt-axi-check: rva22s64-svpbmt-enabled-run
	$(PYTHON) "$(VERIFY_HOME)/scripts/svpbmt_axi_check.py" \
		--summary "$(BUILD_DIR)/svpbmt-enabled/runs/summary.json" \
		--elf "$(BUILD_DIR)/svpbmt-enabled/test.elf" \
		--output "$(BUILD_DIR)/svpbmt-enabled/axi-summary.json"
.PHONY: rva22s64-svpbmt-wrong-ifetch-check
rva22s64-svpbmt-wrong-ifetch-run: RVA22S64_XLEN = 64
rva22s64-svpbmt-wrong-ifetch-check: rva22s64-svpbmt-wrong-ifetch-run
	$(PYTHON) "$(VERIFY_HOME)/scripts/svpbmt_wrong_ifetch_check.py" \
		--summary "$(BUILD_DIR)/svpbmt-wrong-ifetch/runs/summary.json" \
		--elf "$(BUILD_DIR)/svpbmt-wrong-ifetch/test.elf" \
		--output "$(BUILD_DIR)/svpbmt-wrong-ifetch/ifetch-summary.json"
.PHONY: rva22s64-svpbmt-wrong-path-check
# Also requires RAPT_SPEC_OBSERVE for queue/recovery/commit coverage.
rva22s64-svpbmt-wrong-path-run: RVA22S64_XLEN = 64
rva22s64-svpbmt-wrong-path-check: rva22s64-svpbmt-wrong-path-run
	$(PYTHON) "$(VERIFY_HOME)/scripts/svpbmt_wrong_path_check.py" \
		--summary "$(BUILD_DIR)/svpbmt-wrong-path/runs/summary.json" \
		--elf "$(BUILD_DIR)/svpbmt-wrong-path/test.elf" \
		--output "$(BUILD_DIR)/svpbmt-wrong-path/spec-summary.json"
rva22s64-fp-ooo-run rva22s64-svinval-page-retry-run rva22s64-fp-page-nested-irq-run \
	rva22s64-fp-page-retry-run rva22s64-hpm-permissions-run rva22s64-fp-context-run \
	rva22s64-fp-privilege-run: \
	RVA22S64_TEST_MARCH = rv$(RVA22S64_XLEN)imafdc_zicsr_zifencei_zfhmin
rva22s64-svinval-page-retry-run rva22s64-fp-page-nested-irq-run rva22s64-fp-page-retry-run: RVA22S64_XLEN = 64
rva22s64-svinval-page-retry-run: RVA22S64_TEST_MARCH = rv64imafdc_zicsr_zifencei_zfhmin_svinval
# The exhaustive HPM permission matrix executes thousands of traps. Delayed
# bus runs need a larger wall-clock budget than the smaller directed programs.
rva22s64-hpm-permissions-run: RVA22S64_RUN_TIMEOUT = 900
rva22s64-svpbmt-enabled-run: RVA22S64_XLEN = 64
rva22s64-svpbmt-enabled-run: RVA22S64_TEST_MARCH = rv64imac_zicsr_zifencei_zicbom
rva22s64-bus-read-error-run rva22s64-data-span-run rva22s64-store-cross-page-run \
	rva22s64-split-page-fault-run rva22s64-split-page-permissions-run: \
	RVA22S64_TEST_MARCH = rv$(RVA22S64_XLEN)imafdc_zicsr_zifencei
$(RVA22S64_CASE_TARGETS): $(RVA22S64_MROM)
	@mkdir -p "$(BUILD_DIR)/$(patsubst rva22s64-%-run,%,$@)"
	$(CC) $(GUEST_CPPFLAGS) $(RVA22S64_TEST_CPPFLAGS) $(RVA22S64_CASE_CPPFLAGS) \
		-march=$(RVA22S64_TEST_MARCH) -mabi=$(if $(filter 64,$(RVA22S64_XLEN)),lp64,ilp32) \
		-nostdlib -nostartfiles -static \
		-Wl,--no-relax -T "$(FUZZ_LINKER)" "$(RVA22S64_TEST_DIR)/$(RVA22S64_TEST_SOURCE).S" \
		-o "$(BUILD_DIR)/$(patsubst rva22s64-%-run,%,$@)/test.elf"
	$(OBJCOPY) -O binary "$(BUILD_DIR)/$(patsubst rva22s64-%-run,%,$@)/test.elf" \
		"$(BUILD_DIR)/$(patsubst rva22s64-%-run,%,$@)/test.bin"
	$(PYTHON) "$(VERIFY_HOME)/scripts/rva22s64_privileged.py" --name "$(patsubst rva22s64-%-run,%,$@)" \
		--timeout "$(or $(RVA22S64_RUN_TIMEOUT),60)" \
		--npc "$(RVA22S64_NPC)" --reference "$(NEMU_SO_$(RVA22S64_XLEN))" --mrom "$(MROM_IMG)" \
		--image "$(BUILD_DIR)/$(patsubst rva22s64-%-run,%,$@)/test.bin" \
		--output "$(BUILD_DIR)/$(patsubst rva22s64-%-run,%,$@)/runs"

# Directed RV64 RVA23S64 guest suite: Svnapot, Sscofpmf, Smstateen/Ssstateen,
# Smnpm/Ssnpm, and full Sha/H two-stage translation + HLV/HLVX/HSV + Sstc + V.
RVA23S64_NPC ?= $(NSIM_HOME)/build/default/riscv64-npc-sim
RVA23S64_MROM := $(BUILD_DIR)/mrom-rv64/mrom-data.bin
RVA23S64_MARCH ?= rv64gcv_zba_zbb_zbc_zbs_zicsr_zifencei
RVA23S64_CASES := \
	rva23s64-profile rva23-hypervisor rva23-sstc \
	h-gstage-irq h-gstage-irq-clock h-gstage-irq-delta \
	svnapot sscofpmf-irq pointer-mask
RVA23S64_CASE_TARGETS := $(RVA23S64_CASES:%=rva23s64-%-run)
.PHONY: $(RVA23S64_CASE_TARGETS) rva23s64-directed rva23s64-sv48-dual-mode-run
rva23s64-directed: ## Run every directed RVA23S64 case on RV64 default with NEMU difftest
	@$(MAKE) --no-print-directory -k $(RVA23S64_CASE_TARGETS) rva23s64-sv48-dual-mode-run

# Reuse the exact image checked by the standalone reference.
rva23s64-sv48-dual-mode-run: nemu-sv48-dual-mode-check $(RVA23S64_MROM)
	$(PYTHON) "$(VERIFY_HOME)/scripts/rva22s64_privileged.py" --name sv48-dual-mode \
		--npc "$(RVA23S64_NPC)" --reference "$(NEMU_SO_64)" --mrom "$(RVA23S64_MROM)" \
		--image "$(SV48_DIR)/test.bin" --output "$(SV48_DIR)/runs"

rva23s64-rva23s64-profile-run: RVA23S64_TEST_SOURCE = rva23s64_profile
rva23s64-rva23-hypervisor-run: RVA23S64_TEST_SOURCE = nemu_rva23_hypervisor
rva23s64-rva23-sstc-run: RVA23S64_TEST_SOURCE = nemu_rva23_sstc
rva23s64-h-gstage-irq-run: RVA23S64_TEST_SOURCE = nemu_h_gstage_irq
rva23s64-h-gstage-irq-run: RVA23S64_CASE_CPPFLAGS = -DHARTS=1
rva23s64-h-gstage-irq-clock-run: RVA23S64_TEST_SOURCE = nemu_h_gstage_irq
rva23s64-h-gstage-irq-clock-run: RVA23S64_CASE_CPPFLAGS = -DHARTS=1 -DNEMU_H_IRQ_CLOCK
rva23s64-h-gstage-irq-delta-run: RVA23S64_TEST_SOURCE = nemu_h_gstage_irq
rva23s64-h-gstage-irq-delta-run: RVA23S64_CASE_CPPFLAGS = \
	-DHARTS=1 -DNEMU_H_IRQ_CLOCK -DNEMU_H_IRQ_DELTA
rva23s64-svnapot-run: RVA23S64_TEST_SOURCE = nemu_svnapot
rva23s64-svnapot-run: RVA23S64_CASE_CPPFLAGS = -DHARTS=1
rva23s64-sscofpmf-irq-run: RVA23S64_TEST_SOURCE = nemu_sscofpmf_irq
rva23s64-pointer-mask-run: RVA23S64_TEST_SOURCE = nemu_pointer_mask
rva23s64-pointer-mask-run: RVA23S64_CASE_CPPFLAGS = -DHARTS=1
$(RVA23S64_CASE_TARGETS): $(RVA23S64_MROM)
	@mkdir -p "$(BUILD_DIR)/$(patsubst %-run,%,$@)"
	$(CC) $(GUEST_CPPFLAGS) $(RVA23S64_CASE_CPPFLAGS) -march=$(RVA23S64_MARCH) -mabi=lp64 \
		-fno-pic -fno-pie -no-pie -nostdlib -nostartfiles -static \
		-Wl,--no-relax -Wl,--build-id=none \
		-T "$(FUZZ_LINKER)" "$(RVA22S64_TEST_DIR)/$(RVA23S64_TEST_SOURCE).S" \
		-o "$(BUILD_DIR)/$(patsubst %-run,%,$@)/test.elf"
	$(OBJCOPY) -O binary "$(BUILD_DIR)/$(patsubst %-run,%,$@)/test.elf" \
		"$(BUILD_DIR)/$(patsubst %-run,%,$@)/test.bin"
	$(PYTHON) "$(VERIFY_HOME)/scripts/rva22s64_privileged.py" \
		--name "$(patsubst rva23s64-%-run,%,$@)" \
		--npc "$(RVA23S64_NPC)" --reference "$(NEMU_SO_64)" --mrom "$(RVA23S64_MROM)" \
		--image "$(BUILD_DIR)/$(patsubst %-run,%,$@)/test.bin" \
		--output "$(BUILD_DIR)/$(patsubst %-run,%,$@)/runs"


.PHONY: rva22s64-split-page-permissions-run


# Architectural snapshot persistence for posted-write diagnostics. The caller
# supplies a freshly built DUT/reference; output must be fresh (no stale saves).
.PHONY: rva22s64-bus-error-checkpoint-run
RVA22S64_CHECKPOINT_DIR = $(BUILD_DIR)/bus-error-checkpoint-rv$(RVA22S64_XLEN)
rva22s64-bus-error-checkpoint-run: $(RVA22S64_MROM)
	@mkdir -p "$(RVA22S64_CHECKPOINT_DIR)"
	$(CC) $(GUEST_CPPFLAGS) -DRAPT_CKPT_ERROR -march=rv$(RVA22S64_XLEN)imac_zicsr_zifencei \
		-mabi=$(if $(filter 64,$(RVA22S64_XLEN)),lp64,ilp32) -nostdlib -nostartfiles -static \
		-Wl,--no-relax -T "$(VERIFY_HOME)/scripts/fuzz_link.ld" \
		"$(RAPTOR_HOME)/app/tests/baremetal/bus_write_error.S" \
		-o "$(RVA22S64_CHECKPOINT_DIR)/test.elf"
	$(OBJCOPY) -O binary "$(RVA22S64_CHECKPOINT_DIR)/test.elf" "$(RVA22S64_CHECKPOINT_DIR)/test.bin"
	$(PYTHON) "$(VERIFY_HOME)/scripts/checkpoint_milestones.py" bus-error \
		--npc "$(RVA22S64_NPC)" --reference "$(NEMU_SO_$(RVA22S64_XLEN))" --mrom "$(MROM_IMG)" \
		--elf "$(RVA22S64_CHECKPOINT_DIR)/test.elf" \
		--image "$(RVA22S64_CHECKPOINT_DIR)/test.bin" \
		--output "$(RVA22S64_CHECKPOINT_DIR)/runs"

SQ_CHECKPOINT_BIN ?= $(NPC_BIN_$(SQ_CHECKPOINT_XLEN))
SQ_CHECKPOINT_KIND ?= word
SQ_CHECKPOINT_REQUIRE_L2 ?= 0
SQ_CHECKPOINT_DIR = $(BUILD_DIR)/sq-checkpoint-rv$(SQ_CHECKPOINT_XLEN)-$(SQ_CHECKPOINT_KIND)
.PHONY: sq-checkpoint-rv32 sq-checkpoint-rv64
sq-checkpoint-rv32: SQ_CHECKPOINT_XLEN = 32
sq-checkpoint-rv64: SQ_CHECKPOINT_XLEN = 64
sq-checkpoint-rv32: $(BUILD_DIR)/mrom-rv32/mrom-data.bin
sq-checkpoint-rv64: $(BUILD_DIR)/mrom-rv64/mrom-data.bin
sq-checkpoint-rv32 sq-checkpoint-rv64: ## Pending retired stores survive save/load; supply the matching simulator
	@test -x "$(SQ_CHECKPOINT_BIN)" && test -f "$(NEMU_SO_$(SQ_CHECKPOINT_XLEN))" && test -f "$(MROM_IMG)"
	@mkdir -p "$(SQ_CHECKPOINT_DIR)"
	$(CC) $(GUEST_CPPFLAGS) $(if $(filter fp64,$(SQ_CHECKPOINT_KIND)),-DCHECKPOINT_FP64) \
		$(if $(filter unaligned,$(SQ_CHECKPOINT_KIND)),-DCHECKPOINT_UNALIGNED) \
		-march=rv$(SQ_CHECKPOINT_XLEN)imafdc_zicsr_zifencei \
		-mabi=$(if $(filter 64,$(SQ_CHECKPOINT_XLEN)),lp64,ilp32) -nostdlib -nostartfiles \
		-Wl,--no-relax -T "$(VERIFY_HOME)/scripts/fuzz_link.ld" \
		"$(RAPTOR_HOME)/app/tests/baremetal/$(if $(filter cache,$(SQ_CHECKPOINT_KIND)),cache_checkpoint,sq_checkpoint).S" \
		-o "$(SQ_CHECKPOINT_DIR)/test.elf"
	$(OBJCOPY) -O binary "$(SQ_CHECKPOINT_DIR)/test.elf" "$(SQ_CHECKPOINT_DIR)/test.bin"
	$(PYTHON) "$(VERIFY_HOME)/scripts/sq_checkpoint.py" --xlen "$(SQ_CHECKPOINT_XLEN)" \
		--kind "$(SQ_CHECKPOINT_KIND)" --nm "$(CROSS_COMPILE)nm" \
		$(if $(filter 1,$(SQ_CHECKPOINT_REQUIRE_L2)),--require-l2) \
		--npc "$(SQ_CHECKPOINT_BIN)" --reference "$(NEMU_SO_$(SQ_CHECKPOINT_XLEN))" --mrom "$(MROM_IMG)" \
		--elf "$(SQ_CHECKPOINT_DIR)/test.elf" --image "$(SQ_CHECKPOINT_DIR)/test.bin" --output "$(SQ_CHECKPOINT_DIR)/runs"

# Shared CLINT/CSR time across actual save/exit/load, including legacy metadata.
.PHONY: rva22s64-clint-time-checkpoint-run
RVA22S64_TIME_CHECKPOINT_DIR = $(BUILD_DIR)/clint-time-checkpoint-rv$(RVA22S64_XLEN)
RVA22S64_TIME_CHECKPOINT_CPPFLAGS ?= -DCHECKPOINT_SSTC
rva22s64-clint-time-checkpoint-run: $(RVA22S64_MROM)
	@mkdir -p "$(RVA22S64_TIME_CHECKPOINT_DIR)"
	$(CC) $(GUEST_CPPFLAGS) $(RVA22S64_TIME_CHECKPOINT_CPPFLAGS) \
		-march=rv$(RVA22S64_XLEN)imac_zicsr_zifencei \
		-mabi=$(if $(filter 64,$(RVA22S64_XLEN)),lp64,ilp32) -nostdlib -nostartfiles -static \
		-Wl,--no-relax -T "$(VERIFY_HOME)/scripts/fuzz_link.ld" \
		"$(RAPTOR_HOME)/app/tests/baremetal/clint_time_checkpoint.S" \
		-o "$(RVA22S64_TIME_CHECKPOINT_DIR)/test.elf"
	$(OBJCOPY) -O binary "$(RVA22S64_TIME_CHECKPOINT_DIR)/test.elf" "$(RVA22S64_TIME_CHECKPOINT_DIR)/test.bin"
	$(PYTHON) "$(VERIFY_HOME)/scripts/clint_time_checkpoint.py" --xlen "$(RVA22S64_XLEN)" \
		--npc "$(RVA22S64_NPC)" --reference "$(NEMU_SO_$(RVA22S64_XLEN))" --mrom "$(MROM_IMG)" \
		--elf "$(RVA22S64_TIME_CHECKPOINT_DIR)/test.elf" \
		--image "$(RVA22S64_TIME_CHECKPOINT_DIR)/test.bin" \
		--output "$(RVA22S64_TIME_CHECKPOINT_DIR)/runs"

# Smstateen + senvcfg + Zicbom U-mode cbo.flush persistence across save/load.
.PHONY: rva22s64-stateen-senvcfg-checkpoint-run
RVA22S64_STATEEN_CHECKPOINT_DIR = $(BUILD_DIR)/stateen-senvcfg-checkpoint-rv$(RVA22S64_XLEN)
rva22s64-stateen-senvcfg-checkpoint-run: $(RVA22S64_MROM)
	@rm -rf "$(RVA22S64_STATEEN_CHECKPOINT_DIR)/runs"
	@mkdir -p "$(RVA22S64_STATEEN_CHECKPOINT_DIR)"
	$(CC) $(GUEST_CPPFLAGS) \
		-march=rv$(RVA22S64_XLEN)imac_zicsr_zifencei \
		-mabi=$(if $(filter 64,$(RVA22S64_XLEN)),lp64,ilp32) -nostdlib -nostartfiles -static \
		-Wl,--no-relax -T "$(VERIFY_HOME)/scripts/fuzz_link.ld" \
		"$(RAPTOR_HOME)/app/tests/baremetal/stateen_senvcfg_checkpoint.S" \
		-o "$(RVA22S64_STATEEN_CHECKPOINT_DIR)/test.elf"
	$(OBJCOPY) -O binary "$(RVA22S64_STATEEN_CHECKPOINT_DIR)/test.elf" "$(RVA22S64_STATEEN_CHECKPOINT_DIR)/test.bin"
	$(PYTHON) "$(VERIFY_HOME)/scripts/stateen_senvcfg_checkpoint.py" --xlen "$(RVA22S64_XLEN)" \
		--nm "$(CROSS_COMPILE)nm" \
		--npc "$(RVA22S64_NPC)" --reference "$(NEMU_SO_$(RVA22S64_XLEN))" --mrom "$(MROM_IMG)" \
		--elf "$(RVA22S64_STATEEN_CHECKPOINT_DIR)/test.elf" \
		--image "$(RVA22S64_STATEEN_CHECKPOINT_DIR)/test.bin" \
		--output "$(RVA22S64_STATEEN_CHECKPOINT_DIR)/runs"

HOST_CXX ?= c++
.PHONY: mmio-alignment-check
mmio-alignment-check: $(MROM_IMG)
	$(PYTHON) "$(VERIFY_HOME)/scripts/mmio_alignment_check.py" \
		--npc "$(RVA22S64_NPC)" --reference "$(NEMU_SO_$(RVA22S64_XLEN))" \
		--mrom "$(MROM_IMG)" --xlen "$(RVA22S64_XLEN)" \
		--output "$(BUILD_DIR)/mmio-alignment-rv$(RVA22S64_XLEN)"
.PHONY: mmio-transaction-check mmio-virtio-mask-check mmio-uart-read-check
.PHONY: sim-assert-check
sim-assert-check: ## Check host Assert semantics and real Capstone startup in RV32/RV64
	$(PYTHON) "$(VERIFY_HOME)/scripts/test_sim_assert.py"

.PHONY: uart-platform-check mmio-uart-irq-check
uart-platform-check:
	$(PYTHON) "$(VERIFY_HOME)/scripts/test_uart_platform.py"

mmio-uart-irq-check: $(MROM_IMG)
	$(PYTHON) "$(VERIFY_HOME)/scripts/mmio_transaction_check.py" --uart-irq \
		--npc "$(RVA22S64_NPC)" --no-difftest \
		--mrom "$(MROM_IMG)" --xlen "$(RVA22S64_XLEN)" \
		--output "$(BUILD_DIR)/mmio-uart-irq-rv$(RVA22S64_XLEN)"

.PHONY: mmio-spi-read-mask-check
mmio-spi-read-mask-check:
	@mkdir -p "$(BUILD_DIR)"
	$(HOST_CXX) -std=c++17 -O2 -ffunction-sections -Wl,--gc-sections \
		-I"$(NSIM_HOME)/include" "$(RAPTOR_HOME)/app/tests/host/mmio_spi_read_mask.cc" \
		-o "$(BUILD_DIR)/mmio-spi-read32"
	"$(BUILD_DIR)/mmio-spi-read32"
	$(HOST_CXX) -std=c++17 -O2 -ffunction-sections -Wl,--gc-sections -DCONFIG_ISA64 \
		-I"$(NSIM_HOME)/include" "$(RAPTOR_HOME)/app/tests/host/mmio_spi_read_mask.cc" \
		-o "$(BUILD_DIR)/mmio-spi-read64"
	"$(BUILD_DIR)/mmio-spi-read64"
mmio-uart-read-check: $(MROM_IMG)
	$(PYTHON) "$(VERIFY_HOME)/scripts/mmio_transaction_check.py" --uart-read \
		--npc "$(RVA22S64_NPC)" --reference "$(NEMU_SO_$(RVA22S64_XLEN))" \
		--mrom "$(MROM_IMG)" --xlen "$(RVA22S64_XLEN)" \
		--output "$(BUILD_DIR)/mmio-uart-read-rv$(RVA22S64_XLEN)"
mmio-transaction-check: $(MROM_IMG)
	$(PYTHON) "$(VERIFY_HOME)/scripts/mmio_transaction_check.py" \
		--npc "$(RVA22S64_NPC)" --reference "$(NEMU_SO_$(RVA22S64_XLEN))" \
		--mrom "$(MROM_IMG)" --xlen "$(RVA22S64_XLEN)" \
		--output "$(BUILD_DIR)/mmio-transactions-rv$(RVA22S64_XLEN)"
mmio-virtio-mask-check:
	@mkdir -p "$(BUILD_DIR)"
	$(HOST_CXX) -std=c++17 -O2 -I"$(NSIM_HOME)/include" \
		"$(RAPTOR_HOME)/app/tests/host/mmio_virtio_mask.cc" -o "$(BUILD_DIR)/mmio-virtio-mask32"
	"$(BUILD_DIR)/mmio-virtio-mask32"
	$(HOST_CXX) -std=c++17 -O2 -DCONFIG_ISA64 -I"$(NSIM_HOME)/include" \
		"$(RAPTOR_HOME)/app/tests/host/mmio_virtio_mask.cc" -o "$(BUILD_DIR)/mmio-virtio-mask64"
	"$(BUILD_DIR)/mmio-virtio-mask64"
.PHONY: npc-event-bridge-check
npc-event-bridge-check: ## Check NPC half-cycle external-write notification ordering
	mkdir -p "$(BUILD_DIR)/npc-event-bridge"
	$(HOST_CXX) -std=c++17 -Wall -Wextra -Werror -I"$(NSIM_HOME)/include" \
		"$(RAPTOR_HOME)/app/tests/host/npc_eval_events.cc" -o "$(BUILD_DIR)/npc-event-bridge/test"
	"$(BUILD_DIR)/npc-event-bridge/test"

.PHONY: rva22s64-lrsc-sv39-alias-run
rva22s64-lrsc-sv39-alias-run: RVA22S64_XLEN = 64
rva22s64-lrsc-sv39-alias-run: $(RVA22S64_MROM)
	@mkdir -p "$(BUILD_DIR)/lrsc-sv39-alias"
	$(CC) $(GUEST_CPPFLAGS) -march=rv64imac_zicsr_zifencei -mabi=lp64 \
		-nostdlib -nostartfiles -static -Wl,--no-relax -T "$(FUZZ_LINKER)" \
		"$(RAPTOR_HOME)/app/tests/baremetal/lrsc_sv39_alias.S" \
		-o "$(BUILD_DIR)/lrsc-sv39-alias/test.elf"
	$(OBJCOPY) -O binary "$(BUILD_DIR)/lrsc-sv39-alias/test.elf" \
		"$(BUILD_DIR)/lrsc-sv39-alias/test.bin"
	$(PYTHON) "$(VERIFY_HOME)/scripts/rva22s64_privileged.py" --name lrsc-sv39-alias \
		--npc "$(RVA22S64_NPC)" --reference "$(NEMU_SO_64)" --mrom "$(MROM_IMG)" \
		--image "$(BUILD_DIR)/lrsc-sv39-alias/test.bin" \
		--output "$(BUILD_DIR)/lrsc-sv39-alias/runs"

rva22s64-lrsc-misaligned-run: RVA22S64_RUN_TIMEOUT = 180

rva22s64-ifetch-mapping-replace-run: RVA22S64_TEST_MARCH = rv$(RVA22S64_XLEN)imafdc_zicsr_zifencei_svinval

rva22s64-ifetch-asid-recycle-run: RVA22S64_TEST_MARCH = rv$(RVA22S64_XLEN)imafdc_zicsr_zifencei_svinval


rva22s64-ifetch-superpage-replace-run: RVA22S64_TEST_MARCH = rv64imafdc_zicsr_zifencei_svinval

rva22s64-load-overlap-widths-run rva22s64-store-overlap-widths-run: \
	RVA22S64_TEST_MARCH = rv$(RVA22S64_XLEN)imafdc_zicsr_zifencei

rva22s64-load-pmp-float-run rva22s64-load-pmp-translated-float-run: \
	RVA22S64_TEST_MARCH = rv$(RVA22S64_XLEN)imafdc_zicsr_zifencei

rva22s64-bit-xlen-legality-run: RVA22S64_TEST_MARCH = rv$(RVA22S64_XLEN)imac_zicsr_zifencei_zba_zbb_zbs

rva22s64-zexth-xlen-run: RVA22S64_TEST_MARCH = rv$(RVA22S64_XLEN)imac_zicsr_zifencei_zba_zbb_zbs
