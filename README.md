# LiteX 7-segment display peripheral

A memory-mapped 7-segment display controller in Verilog with a Wishbone slave,
for the built-in 8-digit display of the Digilent Nexys A7 (formerly Nexys 4 DDR).

| Layer | Status |
|---|---|
| Verilog core and testbench | Passes in simulation, works on the board |
| LiteX integration, BIOS register access | Passes in simulation, works on the board |
| Device tree node, Linux driver | Passes on Linux 6.12 on the simulated SoC, works on the board when loaded with `modprobe` |
| LEDs, switches, I2C and accelerometer | Works on the board |
| LED classes and triggers | Pass on Linux 6.12 in QEMU with the real drivers and stand-in registers, not yet tried on the board |
| Microphone core and BIOS register access | Pass in simulation, not yet tried on the board |
| Microphone driver and VU meter | Record with `arecord` and light the LEDs on Linux 6.12 in QEMU with stand-in registers, not yet tried on the board |
| Sound output core and BIOS register access | Pass in simulation, not yet tried on the board |
| Sound output driver | Plays with `aplay` on Linux 6.12 in QEMU with stand-in registers, not yet tried on the board |
| Temperature sensor | Builds, not yet tried on the board. The I2C bus works on the board |
| Live microphone monitor, in C++ and Python | Passes on a PC with simulated sound, not yet tried on the board |
| Clock program | Passes in RISC-V emulation with a stand-in for the driver's `text` file, not yet tried on the board |

The SoC also connects the board's LEDs, switches, temperature sensor bus and accelerometer.
See [LEDs, switches and sensors](#leds-switches-and-sensors). A second Verilog core reads the
board's microphone, see [Microphone and VU meter](#microphone-and-vu-meter), and a third one drives the audio
jack, see [Sound output](#sound-output).

## Files

- `rtl/sevenseg_wb.v`: Wishbone registers. This is the module to instantiate.
- `rtl/sevenseg_scan.v`: digit multiplexing, brightness and anti-ghosting blanking.
- `boards/nexys_a7/`: standalone demo and pin constraints, no SoC needed.
- `rtl/pdm_mic_wb.v`: microphone core, Wishbone registers and FIFO.
- `rtl/pdm_filter.v`: turns the microphone's 1-bit stream into 16-bit samples.
- `rtl/pwm_audio_wb.v`: sound output core, Wishbone registers and FIFO.
- `rtl/pwm_modulator.v`: turns 16-bit samples into pulses.
- `sim/tb_sevenseg.v`, `sim/tb_pdm_mic.v`, `sim/tb_pwm_audio.v`: self-checking testbenches.
- `litex/`: the SoC, from
  [linux-on-litex-vexriscv](https://github.com/litex-hub/linux-on-litex-vexriscv)
  with the display core added for the `nexys4ddr` board.
- `driver/`: Linux kernel module.
- `clock/`: Linux program that shows the time on the display.
- `accelerometer/`: Linux kernel module for the board's ADXL362.
- `microphone/`: Linux kernel module for the microphone core, an ALSA driver.
- `audio/`: Linux kernel module for the sound output core, an ALSA driver.
- `vu-meter/`: Linux program that shows the microphone level on the 16 LEDs.
- `mic-monitor/`: Linux program that plays the microphone live and shows its level on the LEDs,
  in C++ and in Python.
- `buildroot/`: Buildroot external tree that packages the modules and programs, with
  kernel patches for SPI and GPIO, and the kernel options for the LEDs, sound and
  temperature sensor.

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

    make         # lint and testbenches
    make synth   # check that the cores map to Xilinx 7-series cells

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

### LEDs, switches and sensors

These are LiteX cores, not the Wishbone display core. Their addresses are fixed in
`litex/make.py`, so the older peripherals keep theirs.

| Hardware | Address | In Linux |
|---|---|---|
| 16 LEDs | 0xf0003800 | `ld0` to `ld15` in `/sys/class/leds`, off after reset |
| I2C bus of the temperature sensor (ADT7420, address 0x4b) | 0xf0006000 | `adt7420` in `/sys/class/hwmon`, `/dev/i2c-0` |
| SPI bus of the accelerometer (ADXL362) | 0xf0006800 | `adxl362` module |
| 16 switches | 0xf0007000 | GPIO inputs, with interrupts |
| RGB LED LD16: red, green, blue | 0xf0007800, 0xf0008000, 0xf0008800 | `ld16` in `/sys/class/leds` |
| RGB LED LD17: red, green, blue | 0xf0009000, 0xf0009800, 0xf000a000 | `ld17` in `/sys/class/leds` |

Check them at the BIOS prompt first. The I2C scan should find 0x4b:

    mem_write 0xf0003800 0xffff      # all 16 LEDs on
    mem_read  0xf0007000 4           # the switches, SW7 to SW0 in the first byte
    i2c_scan

In Linux, turn on LED 0, then make it follow switch 0, then blink:

    cd /sys/class/leds/ld0
    echo 1 > brightness
    echo gpio > trigger              # ld0 follows SW0, ld1 follows SW1, up to ld15
    echo heartbeat > trigger
    echo timer > trigger; echo 100 > delay_on; echo 900 > delay_off
    echo none > trigger              # back to brightness

`cat trigger` lists the triggers. `mmc0` shows SD card activity, `cpu` and `activity` show
CPU load. For network traffic:

    echo netdev > trigger; echo eth0 > device_name; echo 1 > rx; echo 1 > tx

The RGB LEDs take a color first, as red, green and blue from 0 to 255. They stay dark
until it is set, with triggers too. They are very bright, so use small values:

    cd /sys/class/leds/ld16
    echo "25 0 10" > multi_intensity
    echo 255 > brightness            # scales the color, 0 is off
    echo heartbeat > trigger

Read switch 0. Add 1 to 15 to the base for the others:

    cd /sys/class/gpio
    sw=$(cat /sys/bus/platform/devices/f0007000.gpio/gpio/gpiochip*/base)
    echo $sw > export; cat gpio$sw/value

The LED driver owns the pins of all LEDs, so they can no longer be exported in
`/sys/class/gpio` or `/sys/class/pwm`. A switch cannot be exported while a `gpio` trigger uses it.

Read the temperature, in thousandths of a degree Celsius:

    cd $(dirname $(grep -l adt7420 /sys/class/hwmon/*/name))
    cat temp1_input                  # 24500 is 24.5 C

The kernel's own `adt7410` driver handles this chip. It is built into the kernel, so there is
no module to load. `temp1_max`, `temp1_min` and `temp1_crit` are limits that you can write, and
each one has an alarm file that reads 1 once the temperature has passed it:

    echo 28000 > temp1_max
    cat temp1_max_alarm              # 1 when the sensor is above 28 C

If no directory is found, check `dmesg | grep -i adt74`, then look for the chip on the bus. It
is at 0x4b, which shows as `UU` while the driver holds it. Its ID register is 0xcb:

    i2cdetect -y 0
    i2cget -f -y 0 0x4b 0x0b

Read the accelerometer. With the board flat, Z is about 1000 or -1000, in units of 1 mg:

    modprobe adxl362
    cat /sys/bus/iio/devices/iio:device0/in_accel_*_raw

The kernel's own `adxl367` driver does not work for this chip. It accepts it, because it only
checks the vendor ID, but it expects the bytes of each reading in the opposite order.

If `make linux` says that the kernel lacks a patch, it was unpacked before the patch was
added. Run the command it prints, which discards changes made with `linux-menuconfig`.

### Microphone and VU meter

The microphone core is at 0x90001000. A bitstream built before it was added does not have it,
so rebuild with `make soc`, then `make linux`. In Linux:

    modprobe pdm_mic
    vu-meter

`vu-meter` lights `ld0` to `ld15`, 3 dB per LED. Each step doubles the sound power. All 16 light
at about 93 dB SPL, going by the microphone's typical sensitivity. For a quieter room,
`vu-meter 5` moves everything up by 5 LEDs (-15 to 15). It takes over the LEDs from
their triggers, and turns them off when Ctrl-C or `killall vu-meter` stops it.

The microphone is also an ALSA sound card, `mic`. To record 5 seconds and play them on the
[sound output](#sound-output):

    arecord -f S16_LE -r 18310 -d 5 /tmp/mic.wav
    modprobe snd-pwm-audio
    aplay /tmp/mic.wav

The core always takes 18310 samples per second, 16-bit mono. For other formats, such as
`-r 16000` or `-f cd`, `arecord` converts them. `arecord` and `aplay` find the right cards by
themselves because of `/etc/asound.conf`. `arecord -l` lists the microphone.

Programs that do not use ALSA, such as `vu-meter`, read the same samples from `/dev/mic`:
signed 16-bit little-endian, mono. One program can use the microphone at a time, so `arecord`
says that the device is busy while `vu-meter` runs. The microphone is off when it is not used.

| Offset | Name | Access | Contents |
|---|---|---|---|
| 0x00 | ID | RO | 0x50444D01, "PDM", version 1 |
| 0x04 | CTRL | RW | bit 0 enable. While 0, the clock is off and the FIFO is empty. |
| 0x08 | RATE | RO | samples per second |
| 0x0C | STATUS | RO | bits 10:0 samples in the FIFO (up to 1024), bit 31 samples were lost since enabling |
| 0x10 | DATA | RO | bits 15:0 signed sample, bit 31 valid. A read removes the sample from the FIFO. |

At the BIOS prompt:

    mem_read  0x90001000 16          # starts with 01 4d 44 50
    mem_write 0x90001004 1
    mem_read  0x90001010 4           # a sample, the last byte is 80 if it is valid

After changing `microphone/` or `vu-meter/`, rebuild with
`make -C build-linux/output pdm-mic-rebuild vu-meter-rebuild all`.
If the module's build reports undefined `snd_` symbols, the kernel there is older than its sound
options: run `make -C build-linux/output linux-reconfigure` first.

### Sound output

The sound output core is at 0x90002000 and plays on the board's audio jack, in mono. A
bitstream built before it was added does not have it, so rebuild with `make soc`, then
`make linux`. In Linux:

    modprobe snd-pwm-audio
    amixer set Master 25%
    speaker-test -t sine -f 440 -c 1 -l 1
    aplay music.wav

This is an ALSA sound card. It takes 16-bit mono samples at any rate from 8 to 48 kHz, and
`aplay` converts other files, such as stereo ones. The volume is linear and starts at 25%
(-12 dB) after a reset. The full level is loud on headphones, so raise it with care.
`aplay -l` lists the card. The programs `aplay`, `amixer`, `alsamixer` and `speaker-test`
are on the SD card.

To hear the microphone, see [Microphone and VU meter](#microphone-and-vu-meter).

The pin switches at 293 kHz, and the board's low-pass filter, at about 12 kHz, turns the
pulses into a voltage. The core shapes the rounding error of the pulses so that most of it
is above what can be heard. In simulation, noise and distortion of a loud 1 kHz tone are
78 dB below it. The board's own analog parts are not part of that number.

| Offset | Name | Access | Reset | Contents |
|---|---|---|---|---|
| 0x00 | ID | RO | 0x50574D01 | "PWM", version 1 |
| 0x04 | CTRL | RW | 0 | bit 0 run, bit 1 amplifier on, bit 2 interrupt enable, bit 8 write 1 to empty the FIFO |
| 0x08 | CLOCK | RO | 75000000 | frequency of the core's clock in Hz |
| 0x0C | STEP | RW | 48 kHz | sample rate * 2^32 / CLOCK |
| 0x10 | VOLUME | RW | 64 | 0 (silent) to 256 (full) |
| 0x14 | PERIOD | RW | 0 | sample times between interrupts, up to 65535, 0 for none |
| 0x18 | STATUS | RW | 0 | bits 11:0 samples in the FIFO (up to 2048), bit 30 interrupt pending, bit 31 the FIFO ran empty. Write 1 to bit 30 or 31 to clear it. |
| 0x1C | DATA | WO | | bits 15:0 signed sample |

Only 32-bit writes have an effect. At the BIOS prompt:

    mem_read  0x90002000 32          # starts with 01 4d 57 50
    mem_write 0x9000201c 0x4000      # puts a sample in the FIFO
    mem_read  0x90002018 4           # the FIFO holds 1

After changing `audio/`, rebuild with `make -C build-linux/output pwm-audio-rebuild all`.

### Hear the microphone live

`mic-monitor` plays the microphone on the audio jack while you speak, and shows the level on
`ld0` to `ld15` with the same scale as `vu-meter`. `mic-monitor.py` is the same program in Python:

    modprobe pdm_mic
    modprobe snd-pwm-audio
    mic-monitor                      # or mic-monitor.py, Ctrl-C stops it

Use headphones. A loudspeaker near the microphone starts to whistle, because the microphone
picks it up again.

| Option | Meaning |
|---|---|
| `-g 4` | Loudness, 0 to 8. Each step doubles it. The microphone is quiet, so the default is 4, which is 16 times. |
| `-l 0` | Moves the LED scale by up to 15 LEDs up or down, like the number after `vu-meter`. |

`amixer` changes the volume of the output as well. By design the sound is about 0.1 s late in
the C++ version and 0.15 s in the Python one, which works in larger blocks because it is slower.
If either prints `recording fell behind` or `playback ran dry` again and again, the CPU does not
keep up.

These programs need C++ and Python in the SD card image. With an image folder from before they
were added, run `make soc-gen` and then `make linux`. The first one writes a device tree with
room for a root filesystem of 32 MB instead of 8 MB, and does not touch the bitstream. The second
one rebuilds GCC once and compiles Python, which takes a while.

After changing `mic-monitor/`, rebuild with
`make -C build-linux/output mic-monitor-rebuild all`.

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

`make soc` adds these nodes, using the addresses from the SoC:

    sevenseg@90000000 {
        compatible = "custom,sevenseg-wb";
        reg = <0x90000000 0x1000>;
        num-digits = <8>;    /* optional, 1 to 8, default 8 */
    };

    microphone@90001000 {
        compatible = "custom,pdm-mic-wb";
        reg = <0x90001000 0x1000>;
    };

    audio@90002000 {
        compatible = "custom,pwm-audio-wb";
        reg = <0x90002000 0x1000>;
        interrupts = <6>;    /* the number LiteX gave the core */
    };

    &i2c0 {
        temperature-sensor@4b {
            compatible = "adi,adt7420";
            reg = <0x4b>;
        };
    };
