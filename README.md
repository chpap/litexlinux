# LiteX 7-segment display peripheral

A memory-mapped 7-segment display controller in Verilog with a Wishbone slave,
for the built-in 8-digit display of the Digilent Nexys A7 (formerly Nexys 4 DDR).

| Layer | Status |
|---|---|
| Verilog core and testbench | Passes in simulation, not yet tried on the board |
| LiteX integration, BIOS register access | Passes in simulation, not yet built in Vivado or tried on the board |
| Device tree node, Linux driver | Not started |

## Files

- `rtl/sevenseg_wb.v`: Wishbone registers. This is the module to instantiate.
- `rtl/sevenseg_scan.v`: digit multiplexing, brightness and anti-ghosting blanking.
- `boards/nexys_a7/`: standalone demo and pin constraints, no SoC needed.
- `sim/tb_sevenseg.v`: self-checking testbench.
- `litex/`: the SoC, from
  [linux-on-litex-vexriscv](https://github.com/litex-hub/linux-on-litex-vexriscv)
  with the display core added for the `nexys4ddr` board.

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
`SOC_ARGS` for more `make.py` options, such as `SOC_ARGS=--uart-baudrate=1000000`. Some
CPU options, such as `--cpu-count=2`, need a netlist that LiteX does not ship,
and then need `sbt`.

LiteX does not stop when timing fails, so check `nexys4ddr_timing.rpt` beside
the bitstream.

At the BIOS prompt on the serial port (115200 baud), this shows `76543210`:

    mem_read  0x90000000 16          # starts with 01 47 53 53
    mem_write 0x90000008 0x4f5b063f
    mem_write 0x9000000c 0x077d6d66
    mem_write 0x90000004 0x0000ff01
