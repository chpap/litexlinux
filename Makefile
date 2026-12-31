RTL  := rtl/sevenseg_wb.v rtl/sevenseg_scan.v
DEMO := boards/nexys_a7/nexys_a7_demo.v
TB   := sim/tb_sevenseg.v
MIC  := rtl/pdm_mic_wb.v rtl/pdm_filter.v
MIC_TB := sim/tb_pdm_mic.v
AUDIO  := rtl/pwm_audio_wb.v rtl/pwm_modulator.v
AUDIO_TB := sim/tb_pwm_audio.v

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

# Boot the kernel and root filesystem of an SD card image without the board.
SDCARD    ?= $(LOL_DIR)/images/sdcard.img
SIM_DIR   := build/sim
QEMU      ?= qemu-system-riscv32
QEMU_ARGS ?=
# LiteX ships the CPU for these memory widths, so no sbt is needed.
SIM_WIDTH  = $(if $(filter 1,$(CPUS)),64,128)

.PHONY: all test lint synth vivado soc soc-gen linux sim-images qemu sim clean
.DELETE_ON_ERROR:

all: lint test

test: build/tb.vvp build/tb_pdm_mic.vvp build/tb_pwm_audio.vvp
	vvp -N build/tb.vvp
	vvp -N build/tb_pdm_mic.vvp
	vvp -N build/tb_pwm_audio.vvp

build/tb.vvp: $(TB) $(DEMO) $(RTL)
	@mkdir -p build
	iverilog -g2005-sv -Wall -Wno-timescale -o $@ $^

build/tb_pdm_mic.vvp: $(MIC_TB) $(MIC)
	@mkdir -p build
	iverilog -g2005-sv -Wall -Wno-timescale -o $@ $^

build/tb_pwm_audio.vvp: $(AUDIO_TB) $(AUDIO)
	@mkdir -p build
	iverilog -g2005-sv -Wall -Wno-timescale -o $@ $^

lint:
	verilator --lint-only -Wall -Wno-WIDTHEXPAND --top-module nexys_a7_demo $(DEMO) $(RTL)
	verilator --lint-only -Wall -Wno-WIDTHEXPAND --top-module pdm_mic_wb $(MIC)
	verilator --lint-only -Wall -Wno-WIDTHEXPAND --top-module pwm_audio_wb $(AUDIO)

# Open-source synthesis check. A bitstream still needs Vivado.
synth:
	@mkdir -p build
	yosys -q -l build/synth.log -p "read_verilog $(DEMO) $(RTL); synth_xilinx -family xc7 -top nexys_a7_demo; check -assert; stat"
	yosys -q -l build/synth_mic.log -p "read_verilog $(MIC); synth_xilinx -family xc7 -top pdm_mic_wb; check -assert; stat"
	yosys -q -l build/synth_audio.log -p "read_verilog $(AUDIO); synth_xilinx -family xc7 -top pwm_audio_wb; check -assert; stat"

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
	@# Buildroot patches a kernel only when it unpacks it.
	@list=$(BR_OUT)/build/linux-6.12/.applied_patches_list; \
	for p in $(notdir $(wildcard buildroot/patches/linux/6.12/*.patch)); do \
	  if [ -f $$list ] && ! grep -q $$p $$list; then \
	    echo "the kernel in $(BR_OUT) lacks $$p. Unpack it again" >&2; \
	    echo "(this discards changes made with linux-menuconfig), then run 'make linux':" >&2; \
	    echo "  make -C $(BR_OUT) linux-dirclean sevenseg-dirclean adxl362-dirclean" >&2; exit 1; fi; done
	@mkdir -p $(LOL_DIR)/images
	cp litex/images/rv32.dtb litex/images/boot.json $(LOL_DIR)/images/
	@{ cat $(SOC_DIR)/buildroot_defconfig; echo BR2_PACKAGE_SEVENSEG=y; echo BR2_PACKAGE_SEVENSEG_CLOCK=y; \
	  echo BR2_PACKAGE_ADXL362=y; echo BR2_PACKAGE_PDM_MIC=y; echo BR2_PACKAGE_VU_METER=y; \
	  echo BR2_PACKAGE_MIC_MONITOR=y; echo BR2_TOOLCHAIN_BUILDROOT_CXX=y; \
	  echo BR2_PACKAGE_PYTHON3=y; echo BR2_PACKAGE_PYTHON_ALSAAUDIO=y; \
	  echo BR2_PACKAGE_PWM_AUDIO=y; echo BR2_PACKAGE_ALSA_UTILS=y; echo BR2_PACKAGE_ALSA_UTILS_APLAY=y; \
	  echo BR2_PACKAGE_ALSA_UTILS_AMIXER=y; echo BR2_PACKAGE_ALSA_UTILS_SPEAKER_TEST=y; \
	  echo 'BR2_GLOBAL_PATCH_DIR="$$(BR2_EXTERNAL_LITEX_VEXRISCV_PATH)/patches $$(BR2_EXTERNAL_SEVENSEG_PATH)/patches"'; \
	  echo BR2_PACKAGE_SEVENSEG_AUTOLOAD=$(SEVENSEG_AUTOLOAD); } > $(LINUX_DIR)/defconfig.new
	@# Reconfigure only on a change, to keep edits made with menuconfig.
	@if cmp -s $(LINUX_DIR)/defconfig.new $(LINUX_DIR)/defconfig && [ -f $(BR_OUT)/.config ]; then \
	  rm $(LINUX_DIR)/defconfig.new; \
	else \
	  mv $(LINUX_DIR)/defconfig.new $(LINUX_DIR)/defconfig && \
	  env -u LD_PRELOAD $(MAKE) -C $(BR_DIR) O=$(abspath $(BR_OUT)) \
	    BR2_EXTERNAL=$(abspath $(LOL_DIR)/buildroot):$(abspath buildroot) \
	    BR2_DEFCONFIG=$(abspath $(LINUX_DIR)/defconfig) defconfig || \
	  { rm -f $(LINUX_DIR)/defconfig; exit 1; }; \
	fi
	@# A toolchain built before the first C++ program has no C++ compiler. Buildroot does
	@# not notice that the option changed, so build that part of it again.
	@if ls $(BR_OUT)/host/bin/*-linux-*-gcc >/dev/null 2>&1 && ! ls $(BR_OUT)/host/bin/*-linux-*-g++ >/dev/null 2>&1; then \
	  echo "Adding C++ to the toolchain, this rebuilds GCC once"; \
	  env -u LD_PRELOAD $(MAKE) -C $(BR_OUT) host-gcc-final-dirclean gcc-final-dirclean; fi
	@# A preloaded library can bring in an older copy of one that Buildroot builds.
	@# A Vivado container that preloads GTK breaks host-python3 this way.
	env -u LD_PRELOAD $(MAKE) -C $(BR_OUT)
	@echo "Images: $(LOL_DIR)/images, CPUs: $(DTB_CPUS)"

# The boot partition is the first one: its start sector is at byte 454 of the MBR.
sim-images:
	@command -v mcopy >/dev/null || { echo "mcopy not found: install mtools" >&2; exit 1; }
	@[ -f "$(SDCARD)" ] || { \
	  echo "no SD card image at $(SDCARD): pass SDCARD=/path/to/sdcard.img" >&2; exit 1; }
	@mkdir -p $(SIM_DIR)/images
	@start=$$(od -An -tu4 -j454 -N4 "$(SDCARD)" | tr -d ' ') && \
	  MTOOLS_SKIP_CHECK=1 mcopy -o -n -i "$(SDCARD)@@$$((start * 512))" \
	    ::Image ::rootfs.cpio.gz ::opensbi.bin $(SIM_DIR)/images/

# Fast, for the kernel and programs. It has none of the LiteX hardware.
qemu: sim-images
	@command -v $(QEMU) >/dev/null || { echo "$(QEMU) not found: install QEMU" >&2; exit 1; }
	@echo "To quit, press Ctrl-A and then X."
	$(QEMU) -M virt -cpu rv32 -smp $(CPUS) -m 256 -nographic \
	  -kernel $(SIM_DIR)/images/Image -initrd $(SIM_DIR)/images/rootfs.cpio.gz \
	  -append "console=hvc0" $(QEMU_ARGS)

# Slow, with the real CPU and the display core. It runs in its own directory, so
# the board's device tree in litex/images is left alone. The root filesystem is
# unpacked here, because the simulated CPU needs many minutes to do it. The
# kernel accepts it either way.
sim: sim-images
	cd $(SIM_DIR)/images && gzip -dc rootfs.cpio.gz > rootfs.cpio && mv -f rootfs.cpio rootfs.cpio.gz
	cp litex/images/boot_ram0.json $(SIM_DIR)/images/
	cd $(SIM_DIR) && $(PYTHON) $(abspath litex/sim.py) --threads 1 --opt-level O3 \
	  --hardware-breakpoints=0 --cpu-count=$(CPUS) --sdram-data-width=$(SIM_WIDTH)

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
