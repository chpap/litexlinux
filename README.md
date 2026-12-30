# LiteX 7-segment display peripheral

A memory-mapped 7-segment display controller in Verilog with a Wishbone slave,
for the built-in 8-digit display of the Digilent Nexys A7 (formerly Nexys 4 DDR).

| Layer | Status |
|---|---|
| Verilog core and testbench | Passes in simulation, works on the board |
| LiteX integration, BIOS register access | Passes in simulation, works on the board |
| Device tree node, Linux driver | Passes on Linux 6.12 on the simulated SoC, works on the board when loaded with `modprobe` |
| Clock program | Passes in RISC-V emulation with a stand-in for the driver's `text` file, not yet tried on the board |

## Files

- `rtl/sevenseg_wb.v`: Wishbone registers. This is the module to instantiate.
- `rtl/sevenseg_scan.v`: digit multiplexing, brightness and anti-ghosting blanking.
- `boards/nexys_a7/`: standalone demo and pin constraints, no SoC needed.
- `sim/tb_sevenseg.v`: self-checking testbench.
- `litex/`: the SoC, from
  [linux-on-litex-vexriscv](https://github.com/litex-hub/linux-on-litex-vexriscv)
  with the display core added for the `nexys4ddr` board.
- `driver/`: Linux kernel module.
- `clock/`: Linux program that shows the time on the display.
- `buildroot/`: Buildroot external tree that packages the module and the clock.

## Registers

32-bit registers at byte offsets from the base address, 0x90000000 in the LiteX SoC.

| Offset | Name | Access | Reset | Contents |
|---|---|---|---|---|
| 0x00 | ID | RO | 0x53534701 | "SSG", version 1 |
| 0x04 | CTRL | RW | 0x0000FF00 | bit 0 enable, bits 15:8 brightness (0 dark, 255 brightest) |
| 0x08 | DIGITS_LO | RW | 0 | digits 3 to 0, one byte each, digit 0 in bits 7:0 |
| 0x0C | DIGITS_HI | RW | 0 | digits 7 to 4, one byte each, digit 4 in bits 7:0 |

Digit 0 is the rightmost. Each byte is a raw pattern, `{dp,g,f,e,d,c,b,a}`,
where 1 lights the segment. The core handles the board's active-low pins.
Byte writes work. Everything else reads as zero and ignores writes.

`wb_adr_i` is a word address, matching the LiteX default, so offset 0x04 is
address 1. Set `CLK_HZ` to the clock that drives the core.

## Simulate

Needs Icarus Verilog and Verilator, plus Yosys for `make synth`.

    make         # lint and testbench
    make synth   # check that it maps to Xilinx 7-series cells

## Build the bitstream

Needs Vivado on your `PATH` (source `settings64.sh` from your install). This
builds the standalone demo:

    make vivado                            # Nexys A7-100T
    make vivado PART=xc7a50ticsg324-1L     # Nexys A7-50T

The result is `build/vivado/<part>/nexys_a7_demo.bit`, with the timing,
utilization and DRC reports beside it. The build fails if timing is not met.

Load the file with Vivado's Hardware Manager. The display should read
`76543210` with the decimal point lit on the rightmost digit only.

## Build the LiteX SoC

A Linux-capable VexRiscv-SMP SoC for the Nexys 4 DDR / Nexys A7-100T with DDR2,
Ethernet, SD card, VGA framebuffer and this display core.

Needs [LiteX](https://github.com/enjoy-digital/litex/wiki/Installation), a
RISC-V GCC, `dtc`, and Vivado on your `PATH` (or `LITEX_ENV_VIVADO` set to the
directory that holds `settings64.sh`).

    make soc       # bitstream: litex/build/nexys4ddr/gateware/nexys4ddr.bit
    make soc-gen   # SoC Verilog, BIOS and device tree only, no Vivado needed

Use `PYTHON=/path/to/python3` if LiteX is in a virtual environment, and
`SOC_ARGS` for more `make.py` options, such as `SOC_ARGS=--uart-baudrate=1000000`.

For 2 or 4 CPU cores, use `make soc CPUS=2`. LiteX does not ship that netlist for
this board, so it needs Java and `sbt`. Then run `make linux` and use both the new
bitstream and the new SD card image. Each build prints how many CPUs it is for,
and `nproc` shows how many Linux runs on.

LiteX does not stop when timing fails, so check `nexys4ddr_timing.rpt` beside
the bitstream.

At the BIOS prompt on the serial port (115200 baud), this shows `76543210`:

    mem_read  0x90000000 16          # starts with 01 47 53 53
    mem_write 0x90000008 0x4f5b063f
    mem_write 0x9000000c 0x077d6d66
    mem_write 0x90000004 0x0000ff01

## Watch the display bus with LiteScope

Builds a logic analyzer into the SoC, on the display core's bus and pins. Your computer
reads it over the board's USB-JTAG, so it also works while Linux runs, or hangs:

    make soc SOC_ARGS=--with-sevenseg-scope

Load the new bitstream. It keeps the register addresses, so the same SD card still boots.

On the computer the board is plugged into, install LiteX and OpenOCD, and close Vivado's
Hardware Manager, which holds the same USB port. Then, in `litex/build/nexys4ddr/`:

    litex_server --jtag --jtag-config=openocd_xc7_ft2232.cfg

In a second terminal, in the same directory, wait for the next access to the display:

    litescope_cli -r sevenseg_bus_cyc --offset 16

Now write to the display, from Linux (`echo 1234 > text`) or the BIOS. The capture is
saved as `dump.vcd`, which GTKWave opens. It holds 1024 samples, 13.6 us at 75 MHz.

- Trigger on `sevenseg_bus_cyc`. The other bus signals also move for accesses to other
  peripherals.
- `sevenseg_bus_adr` is the full word address: 0x24000002 is 0x90000008.
- To see all eight digits being scanned, slow the sampling down to cover about 11 ms:
  `litescope_cli -v sevenseg_an 0xfe --subsampling 800 --offset 0`. The pins are active low.

## Build Linux with the driver

Buildroot compiles the toolchain, the kernel (6.12 with the linux-on-litex
patches), the driver, a root filesystem and OpenSBI. The first build takes hours
and downloads its sources. Later builds only redo what changed.

    make soc       # or soc-gen: writes the device tree and Buildroot config
    make linux

`make linux` downloads Buildroot 2026.11 and the matching linux-on-litex files into
`build-linux/`. It needs `dtc` and
[Buildroot's usual host tools](https://buildroot.org/downloads/manual/manual.html#requirement).
`make clean` leaves `build-linux/` alone.

The images are in `build-linux/linux-on-litex-vexriscv/images/`. To boot from an SD
card, write `sdcard.img` to it (this erases the card, so check the device name),
put it in the board and reset:

    sudo dd if=build-linux/linux-on-litex-vexriscv/images/sdcard.img of=/dev/sdX bs=4M conv=fsync

If the BIOS stops at `Booting from boot.json...`, the same with and without a card, the
bitstream is older than the SD card power fix (`add_sdcard_power` in `litex/soc_linux.py`).
Rebuild it with `make soc`. The card does not need to be rewritten. Use an
SDHC or SDXC card (4 GB or more): the LiteX BIOS cannot start the oldest cards (SD 1.x).

After changing `driver/`, rebuild only the driver and the images:

    make -C build-linux/output sevenseg-rebuild all

The module loads at boot. For a card that leaves it unloaded, build with
`make linux SEVENSEG_AUTOLOAD=n`, then load it by hand with `modprobe sevenseg`.
Switching this option resets changes made with menuconfig.

To change other Buildroot options, use `make -C build-linux/output menuconfig`.
The driver is under "External options".

### Use the display

Log in as `root` on the serial console. The module loads at boot.

    cd /sys/bus/platform/devices/90000000.sevenseg
    echo 1234 > text
    echo 3.14 > text
    echo 64 > brightness
    echo 0 > enable

| File | Contents |
|---|---|
| `text` | Up to 8 printable ASCII characters, right-aligned. A `.` lights the point of the character before it and takes no digit of its own. |
| `brightness` | 0 (dark) to 255 |
| `enable` | 0 or 1. The text is kept while the display is off. |

Text that does not fit is rejected and the display keeps what it showed. If the
directory has no `text` file, look for the reason with `dmesg | grep sevenseg`.

### Show a clock

`sevenseg-clock` shows the time as `HH-MM-SS`. The board has no battery-backed
clock, so Linux starts in 1970 after every reset. Set the time first:

    modprobe sevenseg              # if the module was not loaded at boot
    date -s "2026-12-30 14:05:00"
    sevenseg-clock &

`killall sevenseg-clock` stops it and blanks the display. You can also set the
date while it runs. It follows the `TZ` variable, and shows UTC without one.

After changing `clock/`, rebuild with `make -C build-linux/output sevenseg-clock-rebuild all`.

### Simulate the SD card image

Both commands take the kernel and root filesystem out of an SD card image. Without
`SDCARD`, they use the one from `make linux`. They do not boot through the card, so
its partition table, `boot.json` and device tree are not tested. Both work on Linux
and macOS, and need `mtools`.

    make qemu SDCARD=/tmp/sdcard.img     # seconds, no LiteX hardware
    make sim  SDCARD=/tmp/sdcard.img     # slow, real CPU and display core

- `make qemu` needs QEMU. Press Ctrl-A and then X to quit. To debug with gdb, add
  `QEMU_ARGS="-s -S"` and connect to port 1234. There is no display, so the module
  loads but finds nothing.
- `make sim` needs LiteX, Verilator, `dtc`, a RISC-V GCC, json-c and libevent. Press
  Ctrl-C to quit. When the display changes, it prints the digits and their raw
  patterns: `DISPLAY [    1234]  00 00 00 00 06 5b 4f 66`.
  A Buildroot image takes about 20 minutes to reach the login prompt. On a Mac, put
  `caffeinate -i` in front, because sleep pauses the simulation.
- `CPUS=2` works with both, without `sbt`.

If QEMU stays blank, its built-in OpenSBI is too old. Pass a newer one (1.7 is known
to work) with `QEMU_ARGS="-bios /path/to/fw_dynamic.bin"`.

### Device tree

`make soc` adds this node, using the address from the SoC:

    sevenseg@90000000 {
        compatible = "custom,sevenseg-wb";
        reg = <0x90000000 0x1000>;
        num-digits = <8>;    /* optional, 1 to 8, default 8 */
    };
