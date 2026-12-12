# spi_slave_simple -- lint, simulation and waveform targets
#
#   make lint        Verilator lint (-Wall) of the RTL in several parameter
#                    sets, and of the testbench
#   make sim         run the testbench with Icarus Verilog in every
#                    configuration in SIM_CONFIGS
#   make sim-<cfg>   run one configuration, e.g. make sim-a8p16
#   make waves       run sim-a7p8_strobe, then open its VCD in a waveform viewer
#   make clean       remove build outputs

TOP      := spi_slave
TB_TOP   := spi_tb
RTL      := spi_slave.sv
TB       := apb_slave_model.sv spi_tb.sv

BUILD    := build

VERILATOR      ?= verilator
IVERILOG       ?= iverilog
VVP_RUN        ?= vvp
LINT_FLAGS     ?= --lint-only -Wall
IVERILOG_FLAGS ?= -g2012 -Wall

# Simulation configurations: testbench parameter overrides
#   a7p8_strobe   defaults: 7-bit address, 8-bit units, PARTIAL_WRITE="STROBE"
#   a7p8_drop     PARTIAL_WRITE="DROP"
#   a8p16         8-bit address, 16-bit units (bridge at 0x80)
#   a6p32         6-bit address, 32-bit units (bridge at 0x20)
#   a5p12_direct  5-bit address, 12-bit units, APB_BRIDGE=0 (direct only)
SIM_CONFIGS := a7p8_strobe a7p8_drop a8p16 a6p32 a5p12_direct

P_a7p8_strobe  :=
P_a7p8_drop    := -P$(TB_TOP).PARTIAL_WRITE=\"DROP\"
P_a8p16        := -P$(TB_TOP).ADDRSZ=8 -P$(TB_TOP).PAYLOAD=16
P_a6p32        := -P$(TB_TOP).ADDRSZ=6 -P$(TB_TOP).PAYLOAD=32
P_a5p12_direct := -P$(TB_TOP).ADDRSZ=5 -P$(TB_TOP).PAYLOAD=12 -P$(TB_TOP).APB_BRIDGE=0

# RTL lint parameter sets (match the simulation configurations)
LINT_SETS := "" \
             "-Gpayload=16 -Gaddrsz=8 -Gheader=9 -Gpktsz=25" \
             "-Gpayload=32 -Gaddrsz=6 -Gheader=7 -Gpktsz=39" \
             "-GAPB_BRIDGE=0 -Gpayload=12 -Gaddrsz=5 -Gheader=6 -Gpktsz=18"

# Use gtkwave if installed, else surfer; override with `make waves WAVE_VIEWER=...`
WAVE_VIEWER ?= $(firstword $(shell command -v gtkwave surfer 2>/dev/null))

.PHONY: all lint sim waves clean $(addprefix sim-,$(SIM_CONFIGS))

all: lint sim

lint:
	@for g in $(LINT_SETS); do \
		echo "$(VERILATOR) $(LINT_FLAGS) --top-module $(TOP) $$g $(RTL)"; \
		$(VERILATOR) $(LINT_FLAGS) --top-module $(TOP) $$g $(RTL) || exit 1; \
	done
	$(VERILATOR) $(LINT_FLAGS) --timing --top-module $(TB_TOP) $(RTL) $(TB)

$(BUILD)/spi_tb_%.vvp: $(RTL) $(TB) | $(BUILD)
	$(IVERILOG) $(IVERILOG_FLAGS) -s $(TB_TOP) $(P_$*) -o $@ $(RTL) $(TB)

sim: $(addprefix sim-,$(SIM_CONFIGS))

$(addprefix sim-,$(SIM_CONFIGS)): sim-%: $(BUILD)/spi_tb_%.vvp
	cd $(BUILD) && $(VVP_RUN) -n spi_tb_$*.vvp +vcd=spi_tb_$*.vcd

waves: sim-a7p8_strobe
ifeq ($(strip $(WAVE_VIEWER)),)
	@echo "No waveform viewer found. Install one (e.g. 'brew install --cask gtkwave' or surfer)"
	@echo "or run: make waves WAVE_VIEWER=<viewer>"
	@exit 1
else
	$(WAVE_VIEWER) $(BUILD)/spi_tb_a7p8_strobe.vcd
endif

$(BUILD):
	mkdir -p $@

clean:
	rm -rf $(BUILD)
