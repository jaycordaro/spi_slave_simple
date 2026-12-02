# spi_slave_simple -- lint, simulation and waveform targets
#
#   make lint   Verilator lint (-Wall) of the RTL and the testbench
#   make sim    compile + run the testbench with Icarus Verilog
#   make waves  run sim, then open the VCD in a waveform viewer
#   make clean  remove build outputs

TOP      := spi_slave
TB_TOP   := spi_tb
RTL      := spi_slave.sv
TB       := spi_tb.sv

BUILD    := build
VVP      := $(BUILD)/$(TB_TOP).vvp
# VCD name is set by $dumpfile in spi_tb.sv
VCD      := $(BUILD)/clk_tb.vcd

VERILATOR      ?= verilator
IVERILOG       ?= iverilog
VVP_RUN        ?= vvp
LINT_FLAGS     ?= --lint-only -Wall
IVERILOG_FLAGS ?= -g2012 -Wall

# Use gtkwave if installed, else surfer; override with `make waves WAVE_VIEWER=...`
WAVE_VIEWER ?= $(firstword $(shell command -v gtkwave surfer 2>/dev/null))

.PHONY: all lint sim waves clean

all: lint sim

lint:
	$(VERILATOR) $(LINT_FLAGS) --top-module $(TOP) $(RTL)
	$(VERILATOR) $(LINT_FLAGS) --timing --top-module $(TB_TOP) $(RTL) $(TB)

$(VVP): $(RTL) $(TB) | $(BUILD)
	$(IVERILOG) $(IVERILOG_FLAGS) -s $(TB_TOP) -o $@ $(RTL) $(TB)

sim: $(VVP)
	cd $(BUILD) && $(VVP_RUN) -n $(notdir $(VVP))

waves: sim
ifeq ($(strip $(WAVE_VIEWER)),)
	@echo "No waveform viewer found. Install one (e.g. 'brew install --cask gtkwave' or surfer)"
	@echo "or run: make waves WAVE_VIEWER=<viewer>"
	@exit 1
else
	$(WAVE_VIEWER) $(VCD)
endif

$(BUILD):
	mkdir -p $@

clean:
	rm -rf $(BUILD)
