RTL  := rtl/sevenseg_wb.v rtl/sevenseg_scan.v
DEMO := boards/nexys_a7/nexys_a7_demo.v
TB   := sim/tb_sevenseg.v

# FPGA on the Nexys A7-100T. The part is in the output path, so builds for
# different boards do not overwrite each other.
VIVADO     ?= vivado
PART       ?= xc7a100tcsg324-1
XDC        := boards/nexys_a7/nexys_a7.xdc
BUILD_TCL  := boards/nexys_a7/build.tcl
VIVADO_DIR := build/vivado/$(PART)
BIT        := $(VIVADO_DIR)/nexys_a7_demo.bit

# LiteX SoC for the Nexys4 DDR / Nexys A7-100T, with the display core on its bus.
# No hardware breakpoints: that CPU netlist ships with LiteX, others need sbt.
PYTHON    ?= python3
SOC_ARGS  ?=
SOC_DIR   := litex/build/nexys4ddr
SOC_MAKE   = cd litex && $(PYTHON) make.py --board=nexys4ddr --hardware-breakpoints=0

.PHONY: all test lint synth vivado soc soc-gen clean
.DELETE_ON_ERROR:

all: lint test

test: build/tb.vvp
	vvp -N $<

build/tb.vvp: $(TB) $(DEMO) $(RTL)
	@mkdir -p build
	iverilog -g2005-sv -Wall -Wno-timescale -o $@ $^

lint:
	verilator --lint-only -Wall -Wno-WIDTHEXPAND --top-module nexys_a7_demo $(DEMO) $(RTL)

# Open-source synthesis check. A bitstream still needs Vivado.
synth:
	@mkdir -p build
	yosys -q -l build/synth.log -p "read_verilog $(DEMO) $(RTL); synth_xilinx -family xc7 -top nexys_a7_demo; check -assert; stat"

# Bitstream for the standalone board demo.
vivado: $(BIT)
	@echo "Bitstream: $(BIT)"

$(BIT): $(DEMO) $(RTL) $(XDC) $(BUILD_TCL)
	@command -v $(VIVADO) >/dev/null || { \
	  echo "vivado not found: source settings64.sh from your Vivado install, or pass VIVADO=/path/to/vivado" >&2; exit 1; }
	@mkdir -p $(VIVADO_DIR)
	cd $(VIVADO_DIR) && $(VIVADO) -mode batch -nojournal -log vivado.log \
	  -source $(abspath $(BUILD_TCL)) \
	  -tclargs $(PART) $(abspath $(XDC) $(DEMO) $(RTL))

# LiteX tracks its own sources, so these always run.
soc:
	@command -v vivado >/dev/null || [ -n "$$LITEX_ENV_VIVADO" ] || { \
	  echo "vivado not found: source settings64.sh from your Vivado install, or run 'make soc-gen' for the sources only" >&2; exit 1; }
	$(SOC_MAKE) --build $(SOC_ARGS)
	@echo "Bitstream: $(SOC_DIR)/gateware/nexys4ddr.bit"

# Everything except the Vivado run: SoC Verilog, BIOS, csr.json and device tree.
soc-gen:
	$(SOC_MAKE) $(SOC_ARGS)
	@echo "SoC sources: $(SOC_DIR)/gateware"

clean:
	rm -rf build litex/build
