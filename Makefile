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
# CPU cores: 1, 2 or 4. More than one needs sbt.
CPUS      ?= 1
SOC_ARGS  ?=
SOC_DIR   := litex/build/nexys4ddr
SOC_MAKE   = cd litex && $(PYTHON) make.py --board=nexys4ddr --hardware-breakpoints=0 --cpu-count=$(CPUS)
# What the generated device tree tells Linux.
DTB_CPUS   = $$(dtc -q -I dtb -O dts litex/images/rv32.dtb | grep -c 'device_type = "cpu"')

# Linux for that SoC, with the display driver. Both versions are pinned: the
# linux-on-litex commit is the one litex/ comes from, and it sets kernel 6.12.
BUILDROOT_VERSION := 2026.11
LINUX_ON_LITEX    := 25a4a0296629d0ee7fcd2ebae287013d3ae245d8
LINUX_DIR         := build-linux
BR_DIR            := $(LINUX_DIR)/buildroot
LOL_DIR           := $(LINUX_DIR)/linux-on-litex-vexriscv
BR_OUT            := $(LINUX_DIR)/output
# n leaves the display driver on the card but does not load it at boot.
SEVENSEG_AUTOLOAD ?= y

.PHONY: all test lint synth vivado soc soc-gen linux clean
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
	@echo "Bitstream: $(SOC_DIR)/gateware/nexys4ddr.bit, CPUs: $(DTB_CPUS)"

# Everything except the Vivado run: SoC Verilog, BIOS, csr.json and device tree.
soc-gen:
	$(SOC_MAKE) $(SOC_ARGS)
	@echo "SoC sources: $(SOC_DIR)/gateware, CPUs: $(DTB_CPUS)"

# Kernel, driver, root filesystem, OpenSBI and SD card image. The defconfig and
# device tree come from 'make soc' or 'make soc-gen', so they match the SoC.
linux: $(BR_DIR)/Makefile $(LOL_DIR)/buildroot/external.desc
	@[ -f litex/images/rv32.dtb ] && [ -f $(SOC_DIR)/buildroot_defconfig ] || { \
	  echo "no device tree yet: run 'make soc' or 'make soc-gen' first" >&2; exit 1; }
	@mkdir -p $(LOL_DIR)/images
	cp litex/images/rv32.dtb litex/images/boot.json $(LOL_DIR)/images/
	@{ cat $(SOC_DIR)/buildroot_defconfig; echo BR2_PACKAGE_SEVENSEG=y; echo BR2_PACKAGE_SEVENSEG_CLOCK=y; \
	  echo BR2_PACKAGE_SEVENSEG_AUTOLOAD=$(SEVENSEG_AUTOLOAD); } > $(LINUX_DIR)/defconfig.new
	@# Reconfigure only on a change, to keep edits made with menuconfig.
	@if cmp -s $(LINUX_DIR)/defconfig.new $(LINUX_DIR)/defconfig && [ -f $(BR_OUT)/.config ]; then \
	  rm $(LINUX_DIR)/defconfig.new; \
	else \
	  mv $(LINUX_DIR)/defconfig.new $(LINUX_DIR)/defconfig && \
	  $(MAKE) -C $(BR_DIR) O=$(abspath $(BR_OUT)) \
	    BR2_EXTERNAL=$(abspath $(LOL_DIR)/buildroot):$(abspath buildroot) \
	    BR2_DEFCONFIG=$(abspath $(LINUX_DIR)/defconfig) defconfig || \
	  { rm -f $(LINUX_DIR)/defconfig; exit 1; }; \
	fi
	$(MAKE) -C $(BR_OUT)
	@echo "Images: $(LOL_DIR)/images, CPUs: $(DTB_CPUS)"

$(BR_DIR)/Makefile:
	rm -rf $(BR_DIR)
	git clone --depth 1 -b $(BUILDROOT_VERSION) https://github.com/buildroot/buildroot $(BR_DIR)

$(LOL_DIR)/buildroot/external.desc:
	rm -rf $(LOL_DIR)
	git init -q $(LOL_DIR)
	git -C $(LOL_DIR) fetch --depth 1 https://github.com/litex-hub/linux-on-litex-vexriscv $(LINUX_ON_LITEX)
	git -C $(LOL_DIR) checkout -q FETCH_HEAD

# Keeps $(LINUX_DIR), which takes hours to rebuild.
clean:
	rm -rf build litex/build
