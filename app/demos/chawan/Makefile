APP_HOME := $(abspath $(dir $(lastword $(MAKEFILE_LIST)))/../..)
RAPTOR_HOME := $(abspath $(APP_HOME)/..)
PYTHON ?= python3
NPROC := $(shell nproc 2>/dev/null || echo 4)

CHAWAN_REPO ?= https://github.com/sourcehut-mirrors/chawan.git
CHAWAN_REF ?= 2ef852fcea460da0f94db1057d4306cbaa1ea877
CHAWAN_TARGET ?= release-nolto
CHAWAN_WORK ?= $(APP_HOME)/build/chawan-work
CHAWAN_OUT ?= $(APP_HOME)/build/linux-rv64/demos/chawan
ROOTFS ?=

.PHONY: build verify install clean help

help: ## Show Chawan RISC-V demo targets
	@echo "Targets:"
	@echo "  build              Cross-compile static RV64 Linux Chawan into $(CHAWAN_OUT)"
	@echo "  verify             Smoke-test built RV64 cha under qemu-riscv64"
	@echo "  install ROOTFS=... Install built Chawan into a Linux distro rootfs"
	@echo "  clean              Remove Chawan staging and build cache"

build: ## Cross-compile static RV64 Linux (musl) Chawan browser suite
	$(PYTHON) "$(CURDIR)/build_chawan.py" \
		--repo-url "$(CHAWAN_REPO)" \
		--ref "$(CHAWAN_REF)" \
		--target "$(CHAWAN_TARGET)" \
		--work-dir "$(CHAWAN_WORK)" \
		--output "$(CHAWAN_OUT)" \
		--jobs "$(NPROC)"

verify: ## Run offline HTML/Markdown rendering smoke tests via qemu-riscv64
	@test -x "$(CHAWAN_OUT)/bin/cha" || { echo "Run make build first"; exit 1; }
	@command -v qemu-riscv64 >/dev/null 2>&1 || { echo "qemu-riscv64 not found"; exit 1; }
	qemu-riscv64 "$(CHAWAN_OUT)/bin/cha" --version
	printf '<h1>Raptor Chawan</h1><p>RV64 Linux OK</p>\n' | \
		qemu-riscv64 "$(CHAWAN_OUT)/bin/cha" -T text/html -d | grep -q "RV64 Linux OK"
	printf '# Raptor Markdown\n\n- item 1\n- item 2\n' | \
		qemu-riscv64 "$(CHAWAN_OUT)/bin/cha" -T text/markdown -d | grep -q "item 2"
	@echo "PASS: Chawan RV64 static smoke check"

install: ## Install built Chawan into ROOTFS (Alpine/Debian/Ubuntu)
	@test -n "$(ROOTFS)" || { echo "Set ROOTFS=/path/to/distro/rootfs"; exit 1; }
	$(PYTHON) "$(CURDIR)/build_chawan.py" \
		--skip-build \
		--output "$(CHAWAN_OUT)" \
		--install-rootfs "$(ROOTFS)"

clean: ## Remove Chawan build cache and staged RV64 artifacts
	rm -rf "$(CHAWAN_WORK)" "$(CHAWAN_OUT)"
