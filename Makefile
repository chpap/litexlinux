RTL  := rtl/sevenseg_wb.v rtl/sevenseg_scan.v
DEMO := boards/nexys_a7/nexys_a7_demo.v
TB   := sim/tb_sevenseg.v

.PHONY: all test lint synth clean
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

clean:
	rm -rf build
