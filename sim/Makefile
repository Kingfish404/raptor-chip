ifneq ($(words $(CURDIR)),1)
 $(error Unsupported: GNU Make cannot build in directories containing spaces, build elsewhere: '$(CURDIR)')
endif

# Keep RAPTOR_HOME as the canonical repo root.
RAPTOR_HOME ?= $(abspath $(CURDIR)/..)
NEMU_HOME ?= $(abspath $(RAPTOR_HOME)/nemu)
export NEMU_HOME

ifeq ($(wildcard $(RAPTOR_HOME)/sim/Makefile),)
	$(error RAPTOR_HOME=$(RAPTOR_HOME) is not a raptor-chip repo)
endif

ifeq ($(VERILATOR_ROOT),)
VERILATOR = verilator
else
export VERILATOR_ROOT
VERILATOR = $(VERILATOR_ROOT)/bin/verilator
endif

XLEN ?= $(if $(findstring DRAPT_RV64,$(VFLAGS)),64,32)
XLEN := $(strip $(XLEN))
ifeq ($(filter $(XLEN),32 64),)
$(error XLEN must be 32 or 64)
endif
SIM_MEM_PROFILE ?= default
SIM_MEM_PROFILE := $(strip $(SIM_MEM_PROFILE))
ifeq ($(filter $(SIM_MEM_PROFILE),default large),)
$(error SIM_MEM_PROFILE must be default or large)
endif
ifeq ($(SIM_MEM_PROFILE),large)
override VFLAGS += -DRAPT_LARGE_PMEM -DRAPT_PMEM_BYTES=2147483648
endif
ifeq ($(XLEN),64)
ifeq ($(findstring DRAPT_RV64,$(VFLAGS)),)
override VFLAGS += -DRAPT_RV64
endif
endif

NSIM_HOME = $(abspath .)
VSRC_PATH ?= $(abspath ../rtl)

# Configuration preset selection. Each preset lives in
# `$(RAPTOR_HOME)/rtl/configs/<name>/rapt_config.svh` and is picked up first via
# include path so it takes precedence over any older copy. Override at the
# command line: `make pack RAPT_CONFIG=small`.
RAPT_CONFIG ?= default
# Defensive strip: top-level Makefiles use `?= default ## help text` style;
# GNU make's `#` comment can leave trailing whitespace in the value, which
# corrupts BUILD_DIR (e.g. `./build/default ` with a trailing space).
RAPT_CONFIG := $(strip $(RAPT_CONFIG))
CONFIG_DIR  := $(abspath $(RAPTOR_HOME)/rtl/configs/$(RAPT_CONFIG))
ifeq ($(wildcard $(CONFIG_DIR)/rapt_config.svh),)
$(error RAPT_CONFIG='$(RAPT_CONFIG)' but $(CONFIG_DIR)/rapt_config.svh does not exist. \
Available: $(notdir $(wildcard $(RAPTOR_HOME)/rtl/configs/*)))
endif

# Each profile/XLEN owns its Kconfig state, generated headers and run output.
# No source-tree .config or generated header is read or rewritten.
SIM_PLATFORM ?= sim
SIM_PLATFORM := $(strip $(SIM_PLATFORM))
BUILD_ROOT ?= ./build
BUILD_PROFILE ?= $(RAPT_CONFIG)$(if $(filter ysyxsoc,$(SIM_PLATFORM)),-ysyxsoc,)$(if $(filter large,$(SIM_MEM_PROFILE)),-pmem2g,)
BUILD_PROFILE := $(strip $(BUILD_PROFILE))
BUILD_DIR = $(BUILD_ROOT)/$(BUILD_PROFILE)
ISA_NAME = $(if $(findstring DRAPT_RV64,$(VFLAGS)),riscv64,riscv32)
SIM_CONFIG_ROOT ?= $(abspath $(BUILD_DIR)/config-$(ISA_NAME))
SIM_CONFIG_FILE := $(SIM_CONFIG_ROOT)/.config
SIM_AUTOCONFIG := $(SIM_CONFIG_ROOT)/include/config/auto.conf
SIM_AUTOHEADER := $(SIM_CONFIG_ROOT)/include/generated/autoconf.h
DIFFTEST ?= 1
DIFFTEST := $(strip $(DIFFTEST))
ifeq ($(filter $(DIFFTEST),0 1),)
$(error DIFFTEST must be 0 or 1)
endif
# Opt-in throughput build. Keep architectural observation, difftest and assertions
# intact. Retain trace metadata even without waveform dumping: it can affect
# Verilator's observer aliases. Explicit thread/optimization overrides still win.
SIM_FAST ?= 0## High-throughput build: 4 threads, -O3 -march=native, no trace/assert
SIM_FAST := $(strip $(SIM_FAST))
ifeq ($(filter $(SIM_FAST),0 1),)
$(error SIM_FAST must be 0 or 1)
endif
SIM_TRACE ?= $(if $(filter 1,$(SIM_FAST)),0,1)## Compile Verilator FST waveform tracing support (1=on, 0=off)
SIM_TRACE := $(strip $(SIM_TRACE))
ifeq ($(filter $(SIM_TRACE),0 1),)
$(error SIM_TRACE must be 0 or 1)
endif
SIM_TRACE_FLAGS := $(if $(filter 1,$(SIM_TRACE)),--trace-fst,)
NPC_DEFCONFIG ?= $(if $(filter 1,$(DIFFTEST)),o2_difftest_defconfig,o2_defconfig)
DATA_DIR ?= $(abspath $(BUILD_DIR)/run-$(ISA_NAME)/data)
RUN_DIR ?= $(abspath $(BUILD_DIR)/run-$(ISA_NAME))
-include $(SIM_AUTOCONFIG)
-include $(SIM_AUTOCONFIG).cmd

# Config dir MUST come before rtl/include so its rapt_config.svh wins.
INC_PATH ?= $(CONFIG_DIR) $(SIM_CONFIG_ROOT)/include $(abspath ./include) $(abspath $(VSRC_PATH)/include) $(NEMU_HOME)/include

remove_quote = $(patsubst "%",%,$(1))
NPROC ?= $(shell nproc 2>/dev/null || getconf _NPROCESSORS_ONLN 2>/dev/null || sysctl -n hw.ncpu 2>/dev/null || echo 4)
SUBMAKE_JOBS = $(if $(filter --jobserver-auth=% --jobserver-fds=%,$(MAKEFLAGS)),,-j$(NPROC))
# Verilated translation units are memory-heavy. Keep the recursive C++ build
# conservative by default; callers with more RAM can override explicitly.
VERILATOR_JOBS ?= $(shell awk 'BEGIN { n=$(NPROC); print (n < 4 ? n : 4) }')
# Verilator 5.052 races while ordering packed-struct variables in parallel
# (https://github.com/verilator/verilator/pull/8451). Serialize code generation
# independently of the C++ build jobs and generated model evaluation threads.
VERILATOR_CODEGEN_JOBS ?= 1
# Verilator otherwise tends to aggregate generated sources into roughly the
# build-job count.  For this core that produces a few enormous C++ translation
# units which have repeatedly made GCC die with SIGBUS during parallel gates.
# More, smaller groups retain compile parallelism while bounding each cc1plus
# process's working set.
VERILATOR_OUTPUT_GROUPS ?= 16
# Verilator multi-threaded evaluation. 1 keeps the historical single-threaded
# model and artifact names. Speedup depends on the RTL partition and available
# cores; oversubscribing the spin-based thread pool can slow the run down.
VERILATOR_THREADS ?= $(if $(filter 1,$(SIM_FAST)),4,1)
VERILATOR_THREADS := $(strip $(VERILATOR_THREADS))
VERILATOR_THREADS := $(if $(VERILATOR_THREADS),$(VERILATOR_THREADS),1)

SIM_PLATFORM ?= sim
SIM_PLATFORM := $(strip $(SIM_PLATFORM))
ifeq ($(SIM_PLATFORM),ysyxsoc)
ifeq ($(SIM_MEM_PROFILE),large)
$(error SIM_MEM_PROFILE=large is only supported for SIM_PLATFORM=sim)
endif
ifneq (,$(findstring DRAPT_RV64,$(VFLAGS)))
$(error ysyxSoC has a 32-bit CPU interface; use SIM_PLATFORM=sim for RV64)
endif
SOC_HOME ?= $(abspath $(RAPTOR_HOME)/third_party/OSCPU/ysyxSoC)
SOC_VSRC ?= $(SOC_HOME)/build/ysyxSoCFull.v
VTARGET = ysyxSoCFull
# Upstream leaves the SPI XIP sequencer as an exercise. FAST_FLASH is its
# provided functional boot path; it does not validate serial flash timing.
YSYXSOC_FAST_FLASH ?= 1
PLATFORM_VFLAGS = -DRAPT_YSYXSOC $(if $(filter 1,$(YSYXSOC_FAST_FLASH)),-DFAST_FLASH,)
PLATFORM_CFLAGS = -DRAPT_SOC
SOC_SOURCE = $(filter-out $(SOC_HOME)/perip/sdram/sdram.v $(SOC_HOME)/perip/psram/psram.v, $(shell find $(SOC_HOME)/perip -name '*.v')) $(SOC_VSRC) $(abspath ./ysyxsoc/sdram.sv) $(abspath ./ysyxsoc/psram.sv)
INC_PATH += $(SOC_HOME)/perip/uart16550/rtl $(SOC_HOME)/perip/spi/rtl
INC_PATH += $(abspath $(VSRC_PATH)/include/ysyxsoc)
else ifeq ($(SIM_PLATFORM),sim)
ifeq ($(CONFIG_wrapBus), y)
VTARGET=wrapSoC
else
VTARGET=raptSoC
endif
INC_PATH += $(abspath $(VSRC_PATH)/include/npc)
else
$(error Unknown SIM_PLATFORM=$(SIM_PLATFORM); expected sim or ysyxsoc)
endif
# Scope all build artifacts under $(BUILD_ROOT)/$(BUILD_PROFILE).  Normally the
# build profile matches the RTL preset, but verification flows that require a
# different simulator configuration (for example, plain RISCOF versus a
# difftest/coverage build) can select a separate artifact directory without
# inventing a non-existent rtl/configs preset.
RAPT_SIM_PROFILE ?= 0## Enable Verilator C profiling instrumentation (1=on, 0=off)
RAPT_SIM_PROFILE := $(strip $(RAPT_SIM_PROFILE))
PROFILE_SUFFIX = $(if $(filter 1,$(RAPT_SIM_PROFILE)),-profile,)
# Give each thread count its own model/binary so a model built with one mtask
# schedule is never reused for another.  Threads=1 keeps the historical names.
THREADS_SUFFIX = $(if $(filter-out 1,$(VERILATOR_THREADS)),-t$(VERILATOR_THREADS),)
OBJ_DIR = $(BUILD_DIR)/obj_dir$(PROFILE_SUFFIX)-$(ISA_NAME)$(THREADS_SUFFIX)-$(SIM_BUILD_KEY)
BIN = $(BUILD_DIR)/$(ISA_NAME)-npc-$(if $(filter ysyxsoc,$(SIM_PLATFORM)),soc,sim)$(PROFILE_SUFFIX)$(THREADS_SUFFIX)
MODEL_BIN = $(OBJ_DIR)/$(notdir $(BIN))
VERILATOR_PROFILE_FLAGS :=
ifeq ($(RAPT_SIM_PROFILE),1)
VERILATOR_PROFILE_FLAGS := --prof-c --prof-cfuncs
endif
# The C++ monitor reads internal signals, so --public stays. Verilator 5.054
# warns about it (UNOPTPUBLIC) while parsing --public, so the waiver must come
# first; older releases reject that warning name.
VERILATOR_PUBLIC_WAIVER := $(shell $(VERILATOR) -Wno-UNOPTPUBLIC --version >/dev/null 2>&1 \
	&& echo -Wno-UNOPTPUBLIC)
VERILATOR_VERSION := $(shell $(VERILATOR) --version 2>/dev/null)
# Verilator 5.040 hits V3DfgBreakCycles and false array-slice UNOPTFLAT diagnostics.
VERILATOR_DFG_WORKAROUND := $(if $(findstring Verilator 5.040,$(VERILATOR_VERSION)),\
	-fno-dfg-break-cycles -Wno-UNOPTFLAT,)
VERILATOR_FLAG = $(VERILATOR_PROFILE_FLAGS) $(VERILATOR_PUBLIC_WAIVER) \
	$(VERILATOR_DFG_WORKAROUND) --public \
	--autoflush --timescale "1ns/1ns" --no-timing \
	-Wno-WIDTHEXPAND -Wno-WIDTHTRUNC # -Wall -Wno-DECLFILENAME -Wno-UNUSED
VERILATOR_FLAG += -Wno-ASCRANGE -Wno-UNSIGNED
VERILATOR_FLAG += --verilate-jobs $(VERILATOR_CODEGEN_JOBS)
VERILATOR_EXTRA ?= ## Extra Verilator CLI flags (e.g. --coverage-line --coverage-toggle)
VERILATOR_EXTRA_EFFECTIVE := --output-groups $(VERILATOR_OUTPUT_GROUPS) $(strip $(VERILATOR_EXTRA))
ifeq ($(origin CXX),default)
VERILATOR_ROOT_DIR := $(shell $(VERILATOR) --getenv VERILATOR_ROOT 2>/dev/null)
VERILATOR_MK := $(VERILATOR_ROOT_DIR)/include/verilated.mk
VERILATOR_CFG_CXX := $(if $(wildcard $(VERILATOR_MK)),$(shell \
	sed -n 's/^CXX[[:space:]]*=[[:space:]]*//p' "$(VERILATOR_MK)" | head -n 1),)
CXX := $(if $(VERILATOR_CFG_CXX),$(VERILATOR_CFG_CXX),c++)
endif
# Probe the compiler used by Verilator's nested make, including CXX overrides.
SIM_CXX_MACROS := $(shell $(CXX) -dM -E -x c++ /dev/null 2>/dev/null)
SIM_CXX_WARNING_FLAGS := -Wall -Werror -Wno-bool-operation \
	-Wno-implicit-fallthrough -Wno-unused-variable -Wno-unused-but-set-variable
ifneq ($(findstring __clang__,$(SIM_CXX_MACROS)),)
SIM_CXX_WARNING_FLAGS += -Wno-macro-redefined -Wno-parentheses-equality
VERILATOR_COMPILER_FLAGS := --compiler clang
else ifneq ($(findstring __GNUC__,$(SIM_CXX_MACROS)),)
# GCC diagnoses Verilator 5.052's VL_MULS_WWW scratch array at -O2.
# Keep the diagnostic visible without letting this warning stop the build.
SIM_CXX_WARNING_FLAGS += -Wno-error=maybe-uninitialized -Wno-sign-compare \
	-Wno-int-in-bool-context -Wno-parentheses -Wno-uninitialized \
	-Wno-unused-parameter -Wno-tautological-compare -Wno-shadow
VERILATOR_COMPILER_FLAGS := --compiler gcc
else
VERILATOR_COMPILER_FLAGS :=
endif
# Keep optimization out of -CFLAGS: Verilator appends those flags after
# OPT_SLOW, which would optimize the large coverage-registration functions
# even though they only run at startup. Apply Kconfig's optimization to hot
# code and the runtime library, and leave cold code at -O0.
SIM_OPT ?= $(if $(filter 1,$(SIM_FAST)),-O3,$(call remove_quote,$(CONFIG_CC_OPT)))
# Avoid host-specific -march=native on CI where build caches cross runner CPUs.
SIM_ARCH_FLAGS ?= $(if $(and $(filter 1,$(SIM_FAST)),$(if $(CI),,1)),-march=native,)
# Verilator's installed verilated.mk may carry clang-only flags when built with
# clang++; override them cleanly when the user selects g++ (which also produces
# much smaller .text and fewer host L1I misses on wide out-of-order cores).
SIM_GCC_MAKEFLAGS := $(if $(filter --compiler gcc,$(VERILATOR_COMPILER_FLAGS)),\
	CFG_CXXFLAGS_NO_UNUSED=-faligned-new CFG_CXXFLAGS_PCH_I=-include CFG_GCH_IF_CLANG=,)
SIM_MAKEFLAGS = CXX=$(CXX) OPT_FAST=$(SIM_OPT) OPT_GLOBAL=$(SIM_OPT) OPT_SLOW=-O0 $(SIM_GCC_MAKEFLAGS)
CXXFLAGS = $(SIM_CXX_WARNING_FLAGS) $(SIM_ARCH_FLAGS)
ifeq ($(SIM_MEM_PROFILE),large)
CXXFLAGS += -DRAPT_LARGE_PMEM
endif
LDFLAGS = -lreadline -ldl
# Verilator FST includes lz4.h and links -llz4. Homebrew may keep lz4 in its
# own keg, so its headers and libraries are not necessarily on compiler paths.
LZ4_PREFIX ?= $(shell brew --prefix lz4 2>/dev/null)
ifneq ($(wildcard $(LZ4_PREFIX)/include/lz4.h),)
CXXFLAGS += -I$(LZ4_PREFIX)/include
LDFLAGS += -L$(LZ4_PREFIX)/lib
endif
# -ltinfo does not exist on macOS (readline links against system ncurses there).
ifneq ($(shell uname -s),Darwin)
LDFLAGS += -ltinfo
endif

# RV64 support: pass VFLAGS="-DRAPT_RV64" to enable 64-bit mode.
# Simulation assertions are enabled by default for Verilator builds only;
# pack/STA/synthesis still use raw VFLAGS and therefore do not pick up the
# default assertion define.
VFLAGS ?= ## Extra RTL defines for NPC (-DRAPT_RV64, etc.)
LINT_EXTRA ?= ## Extra Verilator lint flags (for example -Wno-fatal in matrix checks)
RAPT_SIM_ASSERT ?= $(if $(filter 1,$(SIM_FAST)),0,1)## Enable RTL SVA assertions by default in Verilator simulation (1=on, 0=off)
RAPT_SIM_ASSERT := $(strip $(RAPT_SIM_ASSERT))
SIM_ASSERT_VFLAGS :=
ifneq ($(RAPT_SIM_ASSERT),0)
ifeq (,$(findstring DRAPT_ASSERT_EN,$(VFLAGS)))
SIM_ASSERT_VFLAGS := -DRAPT_ASSERT_EN
endif
endif
SIM_VFLAGS := $(strip $(VFLAGS) $(PLATFORM_VFLAGS) $(SIM_ASSERT_VFLAGS))
# Expanding assertion macros is not enough: Verilator also needs --assert to
# execute concurrent properties. Keep both controls in the build signature.
SIM_ASSERT_FLAGS := $(if $(findstring DRAPT_ASSERT_EN,$(SIM_VFLAGS)),--assert,)

RTL_PA_WIDTHS := $(shell python3 "$(NSIM_HOME)/scripts/paddr_config.py" \
  --features --verilator "$(VERILATOR)" --config "$(CONFIG_DIR)" \
  --hdl "$(VSRC_PATH)" -- $(SIM_VFLAGS))
ifneq ($(filter ERROR,$(RTL_PA_WIDTHS)),)
$(error Invalid RTL physical-address configuration; see PA configuration error above)
endif
RTL_PMPADDR_BITS := $(word 2,$(RTL_PA_WIDTHS))
RTL_VECTOR_EN := $(word 3,$(RTL_PA_WIDTHS))
RTL_RAW_EXTENSIONS := $(filter-out -,$(word 7,$(RTL_PA_WIDTHS)))
rtl_isa_comma := ,
RTL_ISA_EXTENSIONS := $(subst $(rtl_isa_comma), ,$(RTL_RAW_EXTENSIONS))
RTL_VECTOR_ZICCLSM := $(and $(filter zicclsm,$(RTL_ISA_EXTENSIONS)),$(filter 1,$(RTL_VECTOR_EN)))
CXXFLAGS += -DRAPT_VECTOR_ENABLED=$(RTL_VECTOR_EN)
CXXFLAGS += -DRAPT_VECTOR_VLEN=$(word 4,$(RTL_PA_WIDTHS))
CXXFLAGS += $(if $(filter zawrs,$(RTL_ISA_EXTENSIONS)),-DRAPT_DUT_ZAWRS)
CXXFLAGS += $(if $(filter zfa,$(RTL_ISA_EXTENSIONS)),-DRAPT_DUT_ZFA)
CXXFLAGS += $(if $(filter ssnpm,$(RTL_ISA_EXTENSIONS)),-DRAPT_DUT_SSNPM)
CXXFLAGS += $(if $(filter smnpm,$(RTL_ISA_EXTENSIONS)),-DRAPT_DUT_SMNPM)
CXXFLAGS += $(if $(filter svnapot,$(RTL_ISA_EXTENSIONS)),-DRAPT_DUT_SVNAPOT)
CXXFLAGS += $(if $(filter sscofpmf,$(RTL_ISA_EXTENSIONS)),-DRAPT_DUT_SSCOFPMF)
CXXFLAGS += $(if $(filter smstateen,$(RTL_ISA_EXTENSIONS)),-DRAPT_DUT_SMSTATEEN)
CXXFLAGS += $(if $(filter h,$(RTL_ISA_EXTENSIONS)),-DRAPT_DUT_H_EXTENSION)
CXXFLAGS += $(if $(filter zvbb,$(RTL_ISA_EXTENSIONS)),-DRAPT_DUT_ZVBB)
CXXFLAGS += $(if $(filter zvfhmin,$(RTL_ISA_EXTENSIONS)),-DRAPT_DUT_ZVFHMIN)
CXXFLAGS += $(if $(RTL_VECTOR_ZICCLSM),-DRAPT_DUT_ZICCLSM_VECTOR)
CXXFLAGS += $(if $(filter zkn,$(RTL_ISA_EXTENSIONS)),-DRAPT_DUT_ZKN)
# BUILD_PROFILE may intentionally differ from RAPT_CONFIG.  Include the actual
# RTL preset in the signature so reusing a profile with another preset cannot
# silently reuse an incompatible Verilated model.
SIM_BUILD_SIGNATURE := SIM_PLATFORM=$(SIM_PLATFORM) SOC_VSRC=$(SOC_VSRC) RAPT_CONFIG=$(RAPT_CONFIG) SIM_VFLAGS=$(SIM_VFLAGS) SIM_ASSERT_FLAGS=$(SIM_ASSERT_FLAGS) CXX=$(CXX) SIM_CXX_WARNING_FLAGS=$(SIM_CXX_WARNING_FLAGS)
ifneq (,$(findstring DRAPT_RV64,$(VFLAGS)))
CXXFLAGS += -DCONFIG_ISA64
ISA64 = 1
else
ISA64 = 0
endif

FILELIST_MK = $(shell find -L ./csrc -name "filelist.mk")
include $(FILELIST_MK)


# sim-owned RTL: TB-only top-level wrappers (raptSoC / wrap_rnp_soc /
# rapt_npc_soc) live under $(NSIM_HOME)/rtl/ so the simulation/test harness
# can wire them without touching hdl. They are still treated as RTL for
# packing and verilation.
NSIM_RTL_PATH := $(abspath ./rtl)
INC_PATH += $(NSIM_RTL_PATH)
GENERATED_RTL_PATH := $(abspath $(VSRC_PATH)/generated)
GENERATED_DECODERS := $(GENERATED_RTL_PATH)/rapt_idu_decoder.sv \
	$(GENERATED_RTL_PATH)/rapt_idu_decoder_c.sv
CHISEL_DECODER_SRCS := $(shell find $(RAPTOR_HOME)/tools/decodegen/src -type f) \
	$(RAPTOR_HOME)/tools/decodegen/Makefile $(RAPTOR_HOME)/tools/decodegen/build.sbt \
	$(RAPTOR_HOME)/tools/decodegen/project/build.properties

# The instruction decoders are generated and ignored by Git. Make them explicit
# prerequisites so a clean checkout can build the simulator without a separate
# manual `make -C tools/decodegen verilog` step.
$(GENERATED_DECODERS) &: $(CHISEL_DECODER_SRCS)
	$(MAKE) -C $(RAPTOR_HOME)/tools/decodegen verilog BUILD_DIR="$(GENERATED_RTL_PATH)"

.PHONY: rtl-decoders
rtl-decoders: $(GENERATED_DECODERS)

VSRCS_RAW = $(shell find $(VSRC_PATH) $(NSIM_RTL_PATH) -path $(GENERATED_RTL_PATH) -prune -o -name "*.sv" -print) \
	$(GENERATED_DECODERS)
# Ensure rapt_pkg.sv comes first (DC requires package before import)
VSRCS_PKG = $(filter %/rapt_pkg.sv, $(VSRCS_RAW))
VSRCS = $(VSRCS_PKG) $(filter-out %/rapt_pkg.sv, $(VSRCS_RAW)) $(SOC_SOURCE)
VHSRCS = $(shell find $(VSRC_PATH) $(NSIM_RTL_PATH) -name "*.svh")
CSRCS = $(shell find $(abspath ./csrc) -name "*.c")
CCSRCS = $(shell find $(abspath ./csrc) -name "*.cc" -or -name "*.cpp")
CHSRCS = $(filter-out $(abspath ./include/generated/autoconf.h),$(shell find $(abspath ./csrc) $(abspath ./include) -name "*.h" -or -name "*.hpp")) $(SIM_AUTOHEADER)

MROM_DEFAULT_ISA := $(if $(filter 1,$(word 3,$(RTL_PA_WIDTHS))),gc,ima)
MROM_DEFAULT_DT := spike-rv$(if $(filter 1,$(ISA64)),64,32)$(MROM_DEFAULT_ISA).dts
MROM_DT_SOURCE := $(or $(strip $(DT_SOURCE)),$(MROM_DEFAULT_DT))
MROM_BUILD_TAG := rv$(if $(filter 1,$(ISA64)),64,32)-$(basename $(notdir $(MROM_DT_SOURCE)))
MROM_BUILD_TAG := $(MROM_BUILD_TAG)-v$(word 3,$(RTL_PA_WIDTHS))
ifneq ($(strip $(RTL_ISA_EXTENSIONS)),)
MROM_ISA_HASH := $(shell printf '%s' '$(RTL_ISA_EXTENSIONS)' | sha256sum | cut -c1-12)
MROM_BUILD_TAG := $(MROM_BUILD_TAG)-$(MROM_ISA_HASH)
endif
MROM_BUILD_DIR := $(abspath $(BUILD_DIR)/mrom/$(MROM_BUILD_TAG))
MROM_IMG ?= $(MROM_BUILD_DIR)/mrom-data.bin
MROM_DT_PATH := $(if $(filter /%,$(MROM_DT_SOURCE)),$(MROM_DT_SOURCE),$(RAPTOR_HOME)/linux/dts/$(MROM_DT_SOURCE))
MROM_INPUTS := $(NSIM_HOME)/csrc/mem/mrom-data/Makefile \
	$(NSIM_HOME)/csrc/mem/mrom-data/rom.c $(NSIM_HOME)/scripts/paddr_config.py $(MROM_DT_PATH)

# Keep this as a real file target so independent test runners do not rebuild the
# same MROM concurrently.  The input list still propagates source/DT changes.
$(MROM_IMG): $(MROM_INPUTS)
	+$(MAKE) -C $(NSIM_HOME)/csrc/mem/mrom-data BUILD_DIR=$(MROM_BUILD_DIR) \
		ISA64=$(ISA64) DT_SOURCE=$(MROM_DT_SOURCE) VECTOR=$(word 3,$(RTL_PA_WIDTHS)) \
		ISA_EXTENSIONS="$(RTL_ISA_EXTENSIONS)"

ifeq ($(SIM_PLATFORM),ysyxsoc)
$(SOC_VSRC):
	@echo "Missing upstream SoC RTL: $@. Run make -C $(RAPTOR_HOME) ysyxsoc-setup."
	@exit 1
endif

memory-map-check:
	python3 $(RAPTOR_HOME)/verification/scripts/check_memory_map.py

all: memory-map-check $(BIN) ## Build NPC simulator

INCFLAGS = $(addprefix -I, $(INC_PATH))
SIM_DEBUG_FLAGS := $(if $(filter 1,$(SIM_FAST)),,-g)
CXXFLAGS += $(PLATFORM_CFLAGS) $(SIM_DEBUG_FLAGS) $(INCFLAGS) -DTOP_NAME="\"V$(VTARGET)\""

ifneq (,$(filter sta% pack%,$(MAKECMDGOALS)))
INC_PATH += $(abspath $(VSRC_PATH)/include/dpic_mock)
else
INC_PATH += $(abspath $(VSRC_PATH)/include/dpic)
endif

# Read-only fingerprinting at parse time; changing options selects another
# object directory instead of deleting an existing build or stale-config stamp.
_sim_quote = '$(subst ','"'"',$(1))'
SIM_BUILD_KEY := $(shell python3 $(NSIM_HOME)/scripts/build_cache.py fingerprint \
    --config $(call _sim_quote,$(SIM_CONFIG_FILE)) \
    -- \
    $(call _sim_quote,$(SIM_BUILD_SIGNATURE)) \
    $(call _sim_quote,$(SIM_TRACE_FLAGS) $(VERILATOR_FLAG) $(SIM_ASSERT_FLAGS) $(VERILATOR_EXTRA_EFFECTIVE)) \
    $(call _sim_quote,$(CXXFLAGS) $(LDFLAGS)) $(call _sim_quote,$(SIM_MAKEFLAGS)) \
    $(call _sim_quote,$(VERILATOR_THREADS)))

$(MODEL_BIN): $(VSRCS) $(VHSRCS) $(CCSRCS) $(CHSRCS)
	@mkdir -p "$(OBJ_DIR)"
	+$(VERILATOR) $(SIM_TRACE_FLAGS) -cc --exe --build -j $(VERILATOR_JOBS) \
		$(VERILATOR_COMPILER_FLAGS) $(VERILATOR_FLAG) $(SIM_ASSERT_FLAGS) $(VERILATOR_EXTRA_EFFECTIVE) \
		$(filter-out $(CHSRCS) $(VHSRCS),$^) \
		--threads $(VERILATOR_THREADS) \
		--top-module $(VTARGET) \
		-MAKEFLAGS "$(SIM_MAKEFLAGS)" \
		$(addprefix -CFLAGS , $(CXXFLAGS)) $(addprefix -LDFLAGS , $(LDFLAGS)) \
		$(addprefix -I, $(INC_PATH)) \
		$(SIM_VFLAGS) \
		--Mdir $(OBJ_DIR) --exe -o $(abspath $(MODEL_BIN))

.PHONY: sim-publish-force
sim-publish-force:

$(BIN): $(MODEL_BIN) sim-publish-force
	@python3 "$(NSIM_HOME)/scripts/build_cache.py" publish "$(MODEL_BIN)" "$@"

NEMU_REF_PMPADDR_BITS ?= $(RTL_PMPADDR_BITS)
ifeq ($(ISA64),1)
ifneq ($(NEMU_REF_PMPADDR_BITS),$(RTL_PMPADDR_BITS))
$(error NEMU PMP width mismatch: reference $(NEMU_REF_PMPADDR_BITS), RTL $(RTL_PMPADDR_BITS))
endif
NEMU_REF_WIDTH_SUFFIX := $(if $(filter 30,$(NEMU_REF_PMPADDR_BITS)),,-pmp$(NEMU_REF_PMPADDR_BITS))
NEMU_REF_DEFCONFIG := $(if $(filter large,$(SIM_MEM_PROFILE)),riscv64_ref_2g_defconfig,riscv64_ref_defconfig)
NEMU_REF_SO := $(abspath $(NEMU_HOME)/build/ref/$(NEMU_REF_DEFCONFIG)$(NEMU_REF_WIDTH_SUFFIX)/riscv64-nemu-interpreter-so)
else
NEMU_REF_DEFCONFIG := $(if $(filter large,$(SIM_MEM_PROFILE)),riscv32_ref_2g_defconfig,riscv32_ref_defconfig)
NEMU_REF_SO := $(abspath $(NEMU_HOME)/build/ref/$(NEMU_REF_DEFCONFIG)/riscv32-nemu-interpreter-so)
endif

# Default difftest runs need a matching NEMU reference. Leave an explicit
# DIFF_REF_SO override, including DIFF_REF_SO= to disable difftest, untouched.
ifeq ($(SIM_PLATFORM),ysyxsoc)
DIFF_REF_SO ?=
endif

ifeq ($(DIFFTEST),0)
override DIFF_REF_SO :=
endif

ifeq ($(origin DIFF_REF_SO), undefined)
DIFF_REF_SO := -d $(NEMU_REF_SO)
NEMU_REF_DEP := nemu-reference
endif

.PHONY: nemu-reference
nemu-reference:
	+$(MAKE) -C $(NEMU_HOME) reference REF_DEFCONFIG=$(NEMU_REF_DEFCONFIG) \
		$(if $(filter 1,$(ISA64)),REF_PMPADDR_BITS=$(NEMU_REF_PMPADDR_BITS),) $(SUBMAKE_JOBS)

SIM_RANDOM_DELAY ?= 0
SIM_RANDOM_SEED ?= 1
SIM_MEM_READ_LATENCY ?= 0
SIM_MEM_WRITE_LATENCY ?= 0
SIM_MEM_SERIALIZE_WRITES ?= 0
SIM_MEM_WRITE_OUTSTANDING ?= 1
SIM_RANDOM_ARGS = $(if $(filter-out 0,$(strip $(SIM_RANDOM_DELAY))),--mem-random-delay=$(strip $(SIM_RANDOM_DELAY)) --mem-random-seed=$(strip $(SIM_RANDOM_SEED)),) \
  $(if $(filter-out 0,$(strip $(SIM_MEM_READ_LATENCY))),--mem-read-latency=$(strip $(SIM_MEM_READ_LATENCY)),) \
  $(if $(filter-out 0,$(strip $(SIM_MEM_WRITE_LATENCY))),--mem-write-latency=$(strip $(SIM_MEM_WRITE_LATENCY)),) \
  $(if $(filter 1,$(strip $(SIM_MEM_SERIALIZE_WRITES))),--mem-serialize-writes,) \
  $(if $(filter-out 1,$(strip $(SIM_MEM_WRITE_OUTSTANDING))),--mem-write-outstanding=$(strip $(SIM_MEM_WRITE_OUTSTANDING)),)

IMG ?= ## Custom image to load
DISK ?= ## Virtio block disk image to load with --disk
SDCARD ?= ## LiteX SPI SD-card image to load with --sdcard
NPC_EXEC = $(abspath $(MODEL_BIN)) $(ARGS) $(SIM_RANDOM_ARGS) $(if $(DISK),--disk $(abspath $(DISK)),) $(if $(SDCARD),--sdcard $(abspath $(SDCARD)),) $(DIFF_REF_SO) -r $(abspath $(MROM_IMG)) $(if $(IMG),$(abspath $(IMG)))

verilog: ## Generate SystemVerilog from Chisel
	$(MAKE) -C $(RAPTOR_HOME)/tools/decodegen verilog

run: $(BIN) $(MROM_IMG) $(NEMU_REF_DEP) ## Run NPC simulation
	@mkdir -p "$(RUN_DIR)/data"
	cd "$(RUN_DIR)" && $(NPC_EXEC)


print-npc-exec: $(BIN) $(MROM_IMG) $(NEMU_REF_DEP) ## Print NPC run command (without ARGS/IMG/DISK, for parallel callers)
	@echo $(abspath $(BIN)) $(SIM_RANDOM_ARGS) $(DIFF_REF_SO) -r $(abspath $(MROM_IMG))

run_log: $(BIN) $(MROM_IMG) $(NEMU_REF_DEP) ## Run NPC and log output
	@mkdir -p "$(RUN_DIR)/data" "$(DATA_DIR)"
	cd "$(RUN_DIR)" && $(NPC_EXEC) 2>&1 | tee "$(DATA_DIR)/npc.log"

sim: $(BIN) ## Run NPC binary directly
	@$^

jtag-selftest: ## Build and run JTAG TAP/DTM/DM self-test (no NEMU needed)
	$(MAKE) all
	$(BIN) --jtag-selftest

# JTAG OpenOCD bridge: spins the live RTL TAP and serves OpenOCD over its
# `remote_bitbang` TCP protocol on 127.0.0.1:9824. Pair with
# `openocd -f verification/jtag/openocd.cfg` in another shell.
JTAG_PORT ?= 9824
jtag-server: ## Build & launch sim as an OpenOCD remote_bitbang server
	$(MAKE) all
	$(BIN) --jtag-server --jtag-port=$(JTAG_PORT)

perf: ## Run MicroBench with reproducible random sim memory delays
	$(MAKE) -C $(RAPTOR_HOME) microbench-rv32 SIM_RANDOM_DELAY=31

YOSYS_OPENSTA = $(RAPTOR_HOME)/third_party/yosys-opensta
YOSYS_SLANG = $(YOSYS_OPENSTA)/yosys-slang

YOSYS_OPENSTA:
	git clone https://github.com/Kingfish404/yosys-opensta $(YOSYS_OPENSTA)
	bash "$(RAPTOR_HOME)/setup-rtl.sh" cudd "$(YOSYS_OPENSTA)"
	make -C $(YOSYS_OPENSTA) setup-opensta setup-sv-elab setup-nangate45 setup-sky130hd

# Normal STA consumes installed tools. Network updates and installation belong
# to the explicit setup target: do not mutate a working toolchain mid-analysis.
.PHONY: sta-deps sta-setup synth-frontend-check
synth-frontend-check: ## Check the installed Yosys/slang frontend without installing tools
	@command -v yosys >/dev/null || { echo "ERROR: yosys is not installed." >&2; exit 1; }
	@yosys -Q -T -m slang -p 'slang_version' >/dev/null 2>&1 || { \
		echo "ERROR: $$(command -v yosys) cannot load its slang frontend." >&2; \
		yosys -V >&2; \
		echo "After a Yosys upgrade, rebuild/install slang for the new Yosys ABI and plugin directory." >&2; \
		echo "Run: make -C $(NSIM_HOME) sta-setup STA_PLATFORM=$(STA_PLATFORM)" >&2; \
		exit 1; }

sta-deps: synth-frontend-check
	@$(MAKE) -s -C "$(RAPTOR_HOME)/synth/yosys" doctor \
		PDK=$(if $(filter sky130hd,$(STA_PLATFORM)),sky130,$(STA_PLATFORM)) \
		SRAM_MODE=flops OPENSTA="$(YOSYS_OPENSTA)/third_party/OpenSTA/build/sta" \
		FLOW_ROOT="$(YOSYS_OPENSTA)" || { \
		  echo "STA dependencies unavailable; run 'make -C sim sta-setup STA_PLATFORM=$(STA_PLATFORM)' explicitly."; \
		  exit 1; }
	@test -f "$(YOSYS_OPENSTA)/platforms/$(STA_PLATFORM)/config.tcl" || { \
		  echo "missing STA platform config for $(STA_PLATFORM)"; exit 1; }
	@if [ "$(STA_PLATFORM)" = nangate45 ]; then \
		  test -f "$(YOSYS_OPENSTA)/third_party/lib/nangate45/lib/NangateOpenCellLibrary_typical.lib" || { \
		    echo "missing NanGate45 STA Liberty; run 'make -C sim sta-setup'"; exit 1; }; \
		fi

# Explicit provisioning may fetch/update repositories and install tools.
sta-setup: ## Install/update the STA toolchain and fetch selected PDK data (network required)
	@if [ ! -d $(YOSYS_OPENSTA) ]; then \
	  echo ">>> [sta] cloning yosys-opensta ..."; \
	  git clone https://github.com/Kingfish404/yosys-opensta $(YOSYS_OPENSTA); \
	fi
	@set -e; \
	if [ ! -x $(YOSYS_OPENSTA)/third_party/OpenSTA/build/sta ]; then \
	  echo ">>> [sta] building OpenSTA (CUDD) ..."; \
	  bash "$(RAPTOR_HOME)/setup-rtl.sh" cudd "$(YOSYS_OPENSTA)"; \
	  $(MAKE) -C $(YOSYS_OPENSTA) setup-opensta; \
	fi
	@set -e; \
	if [ ! -d $(YOSYS_SLANG)/.git ]; then \
	  echo ">>> [sta] cloning yosys-slang ..."; \
	  git clone --recursive https://github.com/povik/yosys-slang $(YOSYS_SLANG); \
	fi
	@set -e; \
	if [ -n "$$(git -C $(YOSYS_SLANG) status --porcelain --untracked-files=no)" ]; then \
	  echo ">>> [sta] ERROR: $(YOSYS_SLANG) has local changes; update it manually."; \
	  exit 1; \
	fi; \
	if ! git -C $(YOSYS_SLANG) fetch origin master; then \
	  echo ">>> [sta] WARNING: could not refresh yosys-slang; using cached origin/master."; \
	fi; \
	if [ "$$(git -C $(YOSYS_SLANG) rev-parse HEAD)" != \
	     "$$(git -C $(YOSYS_SLANG) rev-parse origin/master)" ]; then \
	  echo ">>> [sta] updating yosys-slang to latest origin/master ..."; \
	  git -C $(YOSYS_SLANG) merge --ff-only origin/master; \
	  git -C $(YOSYS_SLANG) submodule update --init --recursive; \
	fi; \
	current_rev=$$(git -C $(YOSYS_SLANG) rev-parse HEAD); \
	installed_rev=$$(yosys -m slang -p "slang_version" 2>/dev/null | \
	  awk '/^(yosys-slang|sv-elab) revision/{print $$3}'); \
	if [ "$$installed_rev" != "$$current_rev" ]; then \
	  echo ">>> [sta] building yosys-slang plugin ..."; \
	  cmake -S $(YOSYS_SLANG) -B $(YOSYS_SLANG)/build; \
	  cmake --build $(YOSYS_SLANG)/build --parallel $(NPROC); \
	  cmake --install $(YOSYS_SLANG)/build; \
	fi
	@if [ ! -d $(YOSYS_OPENSTA)/third_party/lib/$(STA_PLATFORM) ]; then \
	  echo ">>> [sta] fetching PDK data for $(STA_PLATFORM) ..."; \
	  $(MAKE) -C $(YOSYS_OPENSTA) setup-$(STA_PLATFORM); \
	fi

# A CPU export contains the adapter, but no upstream SoC or pin-level models.
PACK_VSRCS = $(filter-out $(SOC_SOURCE),$(VSRCS))
pack: $(PACK_VSRCS) $(VHSRCS) ## Pack all SV files into one
	mkdir -p $(BUILD_DIR)
	verilator -E -P -DSYNTHESIS $(VFLAGS) $(PLATFORM_VFLAGS) $(addprefix -I, $(INC_PATH)) $(PACK_VSRCS) > $(BUILD_DIR)/rapt_pack.sv
	verilator -E -P --dump-defines -DSYNTHESIS $(VFLAGS) $(PLATFORM_VFLAGS) $(addprefix -I, $(INC_PATH)) $(PACK_VSRCS) > $(BUILD_DIR)/rapt_pack.svh

STA_PLATFORM ?= nangate45 ## STA platform: nangate45, asap7, sky130hd (alias: sky130)
CLK_FREQ_MHZ ?= 50 ## Target clock frequency for STA (MHz)
# The flow calls SkyWater HD sky130hd; synth/ calls the same PDK sky130.
# Override is required here because ordinary assignments cannot normalize a
# command-line STA_PLATFORM, including values forwarded by the root Makefile.
override STA_PLATFORM := $(patsubst sky130,sky130hd,$(strip $(STA_PLATFORM)))
CLK_FREQ_MHZ := $(strip $(CLK_FREQ_MHZ))

# Keep this gate independent of sta-deps: checking installed tools must not
# fetch tool repositories or install dependencies. No frontend relaxation flags.
.PHONY: pack-synth-check pack-sram-synth-check
pack-synth-check: synth-frontend-check pack ## Check packed RTL with native Slang semantics and default loop limits
	yosys -Q -T -m slang -l $(BUILD_DIR)/pack-synth-check.log -p \
		'read_slang --top rapt $(abspath $(BUILD_DIR)/rapt_pack.sv); hierarchy -check -top rapt; select -assert-none t:$$check t:$$assert t:$$assume t:$$cover'

MEMORY ?= sram
MEMORY := $(strip $(MEMORY))
ifeq ($(filter $(MEMORY),sram dff),)
$(error MEMORY must be sram or dff)
endif
STA_REPORT_ONLY ?= 0 ## Skip large SDC/SDF/timing-model/JSON/src-netlist exports (0|1)
STA_REPORT_ONLY := $(strip $(STA_REPORT_ONLY))
ifeq ($(filter $(STA_REPORT_ONLY),0 1),)
$(error STA_REPORT_ONLY must be 0 or 1)
endif
SYNTH_GENERIC_ABC ?= 1 ## Run generic ABC inside yosys synth before Liberty mapping (0|1)
SYNTH_GENERIC_ABC := $(strip $(SYNTH_GENERIC_ABC))
ifeq ($(filter $(SYNTH_GENERIC_ABC),0 1),)
$(error SYNTH_GENERIC_ABC must be 0 or 1)
endif
SYNTH_ABC_SCRIPT ?= default ## Liberty ABC mapping preset: default or fast
SYNTH_ABC_SCRIPT := $(strip $(SYNTH_ABC_SCRIPT))
ifeq ($(filter $(SYNTH_ABC_SCRIPT),default fast),)
$(error SYNTH_ABC_SCRIPT must be default or fast)
endif
STA_WORK_DIR ?= $(abspath $(BUILD_DIR))/sta/$(MEMORY)/$(RAPT_CONFIG)/$(ISA_NAME)/$(STA_PLATFORM)/$(CLK_FREQ_MHZ)MHz
STA_PACK_NAME = $(if $(filter sram,$(MEMORY)),rapt_pack_sram.sv,rapt_pack.sv)
.PHONY: sta sta-detail sta-check
sta-check: ## Elaborate the selected memory implementation (MEMORY=sram|dff)
	$(MAKE) $(if $(filter sram,$(MEMORY)),pack-sram-synth-check,pack-synth-check) BUILD_DIR="$(STA_WORK_DIR)/rtl" VFLAGS="$(VFLAGS) $(if $(filter dff,$(MEMORY)),-URAPT_USE_SRAM_MACRO,)"

sta sta-detail: sta-check sta-deps $(if $(filter sram,$(MEMORY)),sram-ensure-libs,) ## Isolated STA (MEMORY=sram|dff XLEN=32|64)
	python3 "$(NSIM_HOME)/scripts/sta.py" --backend "$(YOSYS_OPENSTA)" \
		--work-dir "$(STA_WORK_DIR)/backend" --rtl "$(STA_WORK_DIR)/rtl/$(STA_PACK_NAME)" \
		--platform "$(STA_PLATFORM)" --frequency "$(CLK_FREQ_MHZ)" --memory "$(MEMORY)" \
		$(if $(filter 1,$(STA_REPORT_ONLY)),--report-only,) \
		$(if $(filter 0,$(SYNTH_GENERIC_ABC)),--no-generic-abc,) \
		--abc-script "$(SYNTH_ABC_SCRIPT)" \
		$(if $(filter sram,$(MEMORY)),$(foreach lib,$(RAPT_SRAM_LIBS),--lib "$(lib)"),) \
		$(if $(filter sta-detail,$@),--detail,)

# =====================================================================
#  STA with OpenRAM SRAM macros (rapt_sram_1rw -> OpenRAM 1RW blackbox)
#  Workflow: see sim/sram/README.md
# =====================================================================
RAPT_SRAM_DIR    := $(abspath $(NSIM_HOME)/sram)
SRAM_PLATFORM    ?= $(STA_PLATFORM) ## SRAM timing model platform; defaults to the standard-cell platform
RAPT_SRAM_LIBS    = $(shell $(MAKE) --no-print-directory -s -C $(RAPT_SRAM_DIR) print-libs PLATFORM=$(SRAM_PLATFORM))
RAPT_SRAM_BB_V    = $(shell $(MAKE) --no-print-directory -s -C $(RAPT_SRAM_DIR) print-blackbox)

sram-macros: ## Compile OpenRAM SRAM macros (see sim/sram/README.md)
	$(MAKE) -C $(RAPT_SRAM_DIR) all PLATFORM=$(SRAM_PLATFORM)

sram-stubs: ## Generate behavioural .lib/.v stubs (no OpenRAM/PDK needed)
	$(MAKE) -C $(RAPT_SRAM_DIR) stubs PLATFORM=$(SRAM_PLATFORM)

sram-ensure-libs: ## Generate conservative SRAM timing stubs when selected libraries are absent
	@missing=0; \
	for lib in $(RAPT_SRAM_LIBS); do \
	  if [ ! -f "$$lib" ]; then missing=1; break; fi; \
	done; \
	if [ $$missing -eq 1 ]; then \
	  echo ">>> SRAM libraries missing for $(SRAM_PLATFORM); generating conservative placeholder timing"; \
	  $(MAKE) -C $(RAPT_SRAM_DIR) stubs PLATFORM=$(SRAM_PLATFORM); \
	fi

sram-doctor: ## Diagnose OpenRAM / PDK / docker prerequisites
	$(MAKE) -C $(RAPT_SRAM_DIR) doctor PLATFORM=$(SRAM_PLATFORM)

sram-test: ## Validate SRAM macro integration consistency (no external deps)
	$(MAKE) -C $(RAPT_SRAM_DIR) test

sram-test-sta: ## Opt-in SRAM STA smoke (needs yosys+slang+OpenSTA)
	$(MAKE) -C $(RAPT_SRAM_DIR) test-sta

# Pack RTL with RAPT_USE_SRAM_MACRO so rapt_sram_1rw instantiates the
# OpenRAM 1RW blackbox declared in sim/sram/wrappers/rapt_sram_blackbox.v.
pack-sram: $(PACK_VSRCS) $(VHSRCS)
	mkdir -p $(BUILD_DIR)
	verilator -E -P -DSYNTHESIS $(VFLAGS) $(PLATFORM_VFLAGS) -DRAPT_USE_SRAM_MACRO $(addprefix -I, $(INC_PATH)) $(PACK_VSRCS) > $(BUILD_DIR)/rapt_pack_sram.sv

pack-sram-synth-check: synth-frontend-check pack-sram ## Check packed RTL against SRAM blackbox port contracts
	yosys -Q -T -m slang -l $(BUILD_DIR)/pack-sram-synth-check.log -p \
		'read_slang --top rapt $(abspath $(BUILD_DIR)/rapt_pack_sram.sv) $(RAPT_SRAM_BB_V); hierarchy -check -top rapt; select -assert-none t:$$check t:$$assert t:$$assume t:$$cover'

lint: memory-map-check ## Lint RTL with Verilator
	$(VERILATOR) --lint-only -Wall $(VERILATOR_DFG_WORKAROUND) $(LINT_EXTRA) \
		$(SIM_ASSERT_FLAGS) $(VSRCS) $(INCFLAGS) $(SIM_VFLAGS) --top-module $(VTARGET)

VSRCS_LINT = $(filter-out $(abspath $(VSRC_PATH)/generated/%), $(VSRCS))

lint-verible: ## Lint RTL with Verible
	verible-verilog-lint $(VSRCS_LINT)

test:
	echo $(CXXFLAGS)

include ../Makefile

help: ## Show this help message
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
			printf "  %-20s %s\n", target, desc }' $(firstword $(MAKEFILE_LIST))
	@echo ""
	@echo "Variables (override with VAR=value):"
	@grep -hE '^[A-Z_]+\s*\?=' $(firstword $(MAKEFILE_LIST)) | \
		awk '{ \
			if (match($$0, /## /)) { \
				name=$$0; sub(/\s*\?=.*/, "", name); \
				desc=substr($$0, RSTART+3); \
				printf "  %-20s %s\n", name, desc } \
			else { \
				split($$0, a, "\\?="); \
				gsub(/^[ \t]+|[ \t]+$$/, "", a[1]); gsub(/^[ \t]+|[ \t]+$$/, "", a[2]); \
				printf "  %-20s %s\n", a[1], a[2] } }'

maintainer-copy::
clean mostlyclean distclean maintainer-clean:: ## Explicitly clean only the selected build profile
	@case "$(abspath $(BUILD_DIR))" in "$(abspath $(BUILD_ROOT))"/*) ;; *) echo "Refusing to clean outside BUILD_ROOT" >&2; exit 1;; esac
	@test "$(abspath $(BUILD_DIR))" != / && test "$(abspath $(BUILD_DIR))" != "$(NSIM_HOME)" && test "$(abspath $(BUILD_DIR))" != "$(RAPTOR_HOME)" && test "$(abspath $(BUILD_DIR))" != "$(HOME)"
	rm -rf -- "$(abspath $(BUILD_DIR))"

include ./scripts/config.mk

all: $(BINARY)
.DEFAULT_GOAL = all

.PHONY: print-jtag-bin
print-jtag-bin: ## Print selected simulator path for JTAG runners
	@printf "%s\n" "$(abspath $(BIN))"
