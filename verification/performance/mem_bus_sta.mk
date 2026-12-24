# Add to synth/yosys/Makefile with -f. Time the same mapping used by sta.
MEM_BUS_STA_DIR := $(dir $(abspath $(lastword $(MAKEFILE_LIST))))
.PHONY: mem-bus-fmax
mem-bus-fmax: sta
	@STA_TOP='$(TOP)' STA_NETLIST='$(NETLIST)' STA_LIB_FILES='$(STA_LIB_FILES)' \
	 STA_CLK='$(CLOCK_PORT)' STA_IO_DELAY_FRAC='$(IO_DELAY_FRAC)' \
	 STA_OUTPUT_LOAD_FF='$(OUTPUT_LOAD_FF)' STA_PERIOD='$(PERIOD_NS)' \
	 $(OPENSTA) -exit $(MEM_BUS_STA_DIR)mem_bus_sta.tcl
