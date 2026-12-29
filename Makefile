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

.PHONY: all test lint synth vivado clean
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

clean:
	rm -rf build
