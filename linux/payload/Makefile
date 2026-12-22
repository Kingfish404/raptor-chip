CFLAGS=-march=rv32ima_zicntr_zicond_zicsr_zifencei_zcb_zba_zbb_zbc_zbs -mabi=ilp32 -nostdlib

help: ## Show this help message
	@echo "Usage: make <target> [VAR=value ...]"
	@printf '\nTargets:\n'
	@awk -F ':.*## ' '/^[a-zA-Z0-9_-]+:.*## / { printf "  %-20s %s\n", $$1, $$2 }' $(MAKEFILE_LIST)

init_loop: ## Build init loop binary
	riscv64-linux-gnu-gcc $(CFLAGS) -static -o init init_loop.c $(LDFLAG)

install: init ## Install init to initramfs
	cp init ../initramfs
