#
# This file is part of Linux-on-LiteX-VexRiscv
#
# Copyright (c) 2019-2024, Linux-on-LiteX-VexRiscv Developers
# SPDX-License-Identifier: BSD-2-Clause

import os
import json
import shutil
import subprocess

from migen import *

from migen.fhdl.specials import Tristate

from litex.gen import LiteXModule

from litex.build.generic_platform import IOStandard, Subsignal

from litex.soc.interconnect.csr import *
from litex.soc.interconnect     import wishbone
from litex.soc.integration.soc  import SoCRegion

from litex.soc.cores.cpu.vexriscv_smp import VexRiscvSMP
from litex.soc.cores.gpio    import GPIOOut, GPIOIn
from litex.soc.cores.spi     import SPIMaster
from litex.soc.cores.bitbang import I2CMaster
from litex.soc.cores.pwm     import PWM

from litex.tools.litex_json2dts_linux import generate_dts

# SoCLinux -----------------------------------------------------------------------------------------

def SoCLinux(soc_cls, **kwargs):
    class _SoCLinux(soc_cls):
        def __init__(self, **kwargs):

            video_framebuffer_fifo_depth = kwargs.pop("video_framebuffer_fifo_depth", None)
            if isinstance(video_framebuffer_fifo_depth, str):
                video_framebuffer_fifo_depth = int(video_framebuffer_fifo_depth, 0)
            self.video_framebuffer_fifo_depth = video_framebuffer_fifo_depth

            # SoC ----------------------------------------------------------------------------------

            soc_cls.__init__(self, cpu_type="vexriscv_smp", cpu_variant="linux", **kwargs)

        # Leds -------------------------------------------------------------------------------------

        # Plain outputs. LiteX's LedChaser (with_led_chaser) claims the same pins.
        def add_leds(self):
            pads = self.platform.request_all("user_led")
            self.leds = GPIOOut(pads)
            self.leds_count = len(pads)
            self.add_constant("LEDS_NGPIO", len(pads))

        # LED class devices ld0, ld1... The "gpio" trigger makes each one follow its switch.
        def leds_dts(self):
            dts = """
/ {
        leds {
            compatible = "gpio-leds";
"""
            for i in range(self.leds_count):
                source = f"trigger-sources = <&switches {i} 0>;" if hasattr(self, "switches") else ""
                dts += f"""
            led-{i} {{
                label = "ld{i}";
                gpios = <&leds {i} 0>;
                {source}
            }};
"""
            return dts + """
        };
};
"""

        # RGB Leds ---------------------------------------------------------------------------------

        # One PWM per color: rgb_led_r0, rgb_led_g0, rgb_led_b0, then rgb_led_r1...
        def add_rgb_led(self, count=1):
            self.rgb_led_count = count
            for i in range(count):
                rgb_led_pads = self.platform.request("rgb_led", i)
                for n in "rgb":
                    self.add_module(name=f"rgb_led_{n}{i}", module=PWM(getattr(rgb_led_pads, n)))

        # LiteX's generator only knows the first RGB led, and gives its PWMs a 100MHz clock.
        def rgb_led_dts(self, csr_bases):
            dts = ""
            for i in range(self.rgb_led_count):
                for n in "rgb":
                    name = f"rgb_led_{n}{i}"
                    if i == 0:
                        dts += f"""
&{name} {{
        clock = <{int(self.clk_freq)}>;
}};
"""
                    else:
                        base = csr_bases[name]
                        dts += f"""
&{{/soc}} {{
        {name}: pwm@{base:x} {{
            compatible = "litex,pwm";
            reg = <0x{base:x} 0x24>;
            clock = <{int(self.clk_freq)}>;
            #pwm-cells = <3>;
            status = "okay";
        }};
}};
"""
            # Multicolor LED class devices, numbered after the single leds, as on the board: ld16, ld17.
            for i in range(self.rgb_led_count):
                dts += f"""
/ {{
        rgb-led-{i} {{
            compatible = "pwm-leds-multicolor";
            multi-led {{
                label = "ld{getattr(self, "leds_count", 0) + i}";
                color = <9>;
                max-brightness = <255>;
                led-red   {{ pwms = <&rgb_led_r{i} 0 1000000 0>; color = <1>; }};
                led-green {{ pwms = <&rgb_led_g{i} 0 1000000 0>; color = <2>; }};
                led-blue  {{ pwms = <&rgb_led_b{i} 0 1000000 0>; color = <3>; }};
            }};
        }};
}};
"""
            return dts

        # Switches ---------------------------------------------------------------------------------

        def add_switches(self):
            pads = self.platform.request_all("user_sw")
            self.switches = GPIOIn(Cat(pads), with_irq=True)
            self.irq.add("switches")
            self.add_constant("SWITCHES_NGPIO", len(pads))

        # SDCard -----------------------------------------------------------------------------------

        # For boards where the SDCard reset pin switches the slot's power (low = on). Since June 2026
        # LiteSDCard pulses that pin for 10 ms on each BIOS init attempt, but the BIOS sends CMD0 and
        # CMD8 after 1 and 2 ms, so the card never sees them. Take the pin away from LiteSDCard and
        # keep the slot powered. Call before add_sdcard.
        def add_sdcard_power(self):
            available = self.platform.constraint_manager.available
            index     = next(i for i, io in enumerate(available) if io[0] == "sdcard")
            sdcard    = available[index]
            is_rst    = lambda e: isinstance(e, Subsignal) and e.name == "rst"
            rst       = next(e for e in sdcard if is_rst(e))
            available[index] = tuple(e for e in sdcard if not is_rst(e))
            self.platform.add_extension([("sdcard_power_n", 0, *rst.constraints, IOStandard("LVCMOS33"))])
            self.comb += self.platform.request("sdcard_power_n").eq(0)

        # 7-Segment Display ------------------------------------------------------------------------

        # The Verilog core in ../rtl, not LiteX's own CSR-based SevenSegmentDisplay (with_seven_seg),
        # which would claim the same pins. Register map: see ../README.md.
        def add_sevenseg(self, origin=0x90000000):
            rtl_dir = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "rtl")
            self.platform.add_source(os.path.join(rtl_dir, "sevenseg_wb.v"))
            self.platform.add_source(os.path.join(rtl_dir, "sevenseg_scan.v"))

            self.sevenseg_bus = bus = wishbone.Interface(data_width=32, adr_width=30, addressing="word")
            self.sevenseg_seg = Signal(8)
            self.sevenseg_an  = Signal(8)
            self.comb += [
                self.platform.request("seven_seg").eq(self.sevenseg_seg),
                self.platform.request("seven_seg_ctrl_n").eq(self.sevenseg_an),
            ]
            self.bus.add_slave("sevenseg", bus, SoCRegion(origin=origin, size=0x1000, cached=False))
            self.specials += Instance("sevenseg_wb",
                p_CLK_HZ   = int(self.clk_freq),
                i_clk      = ClockSignal("sys"),
                i_rst      = ResetSignal("sys"),
                i_wb_adr_i = bus.adr[:10],
                i_wb_dat_i = bus.dat_w,
                o_wb_dat_o = bus.dat_r,
                i_wb_sel_i = bus.sel,
                i_wb_we_i  = bus.we,
                i_wb_cyc_i = bus.cyc,
                i_wb_stb_i = bus.stb,
                o_wb_ack_o = bus.ack,
                o_seg      = self.sevenseg_seg,
                o_an       = self.sevenseg_an,
            )

        # Microphone -------------------------------------------------------------------------------

        # The PDM microphone core in ../rtl. Register map: see ../README.md.
        def add_microphone(self, origin=0x90001000):
            rtl_dir = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "rtl")
            self.platform.add_source(os.path.join(rtl_dir, "pdm_mic_wb.v"))
            self.platform.add_source(os.path.join(rtl_dir, "pdm_filter.v"))

            bus  = wishbone.Interface(data_width=32, adr_width=30, addressing="word")
            pads = self.platform.request("microphone")
            self.bus.add_slave("microphone", bus, SoCRegion(origin=origin, size=0x1000, cached=False))
            self.specials += Instance("pdm_mic_wb",
                p_CLK_HZ     = int(self.clk_freq),
                p_CLK_DIV    = 2*round(self.clk_freq/2.4e6/2), # The microphone wants 1 to 3.3MHz.
                i_clk        = ClockSignal("sys"),
                i_rst        = ResetSignal("sys"),
                i_wb_adr_i   = bus.adr[:10],
                i_wb_dat_i   = bus.dat_w,
                o_wb_dat_o   = bus.dat_r,
                i_wb_sel_i   = bus.sel,
                i_wb_we_i    = bus.we,
                i_wb_cyc_i   = bus.cyc,
                i_wb_stb_i   = bus.stb,
                o_wb_ack_o   = bus.ack,
                o_mic_clk    = pads.clk,
                i_mic_data   = pads.data,
                o_mic_lr_sel = pads.lr_sel,
            )

        # The driver is in ../microphone.
        def microphone_dts(self):
            region = self.bus.regions["microphone"]
            return f"""
&{{/soc}} {{
        microphone@{region.origin:x} {{
            compatible = "custom,pdm-mic-wb";
            reg = <0x{region.origin:x} 0x{region.size:x}>;
        }};
}};
"""

        # Audio output -----------------------------------------------------------------------------

        # The PWM audio core in ../rtl. Register map: see ../README.md. Call after the other
        # peripherals, which then keep their interrupt numbers.
        def add_audio(self, origin=0x90002000):
            rtl_dir = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "rtl")
            self.platform.add_source(os.path.join(rtl_dir, "pwm_audio_wb.v"))
            self.platform.add_source(os.path.join(rtl_dir, "pwm_modulator.v"))

            bus  = wishbone.Interface(data_width=32, adr_width=30, addressing="word")
            pads = self.platform.request("audio")
            pwm  = Signal()
            self.audio     = LiteXModule()
            self.audio.irq = Signal()
            self.irq.add("audio")
            self.bus.add_slave("audio", bus, SoCRegion(origin=origin, size=0x1000, cached=False))
            self.specials += Instance("pwm_audio_wb",
                p_CLK_HZ   = int(self.clk_freq),
                i_clk      = ClockSignal("sys"),
                i_rst      = ResetSignal("sys"),
                i_wb_adr_i = bus.adr[:10],
                i_wb_dat_i = bus.dat_w,
                o_wb_dat_o = bus.dat_r,
                i_wb_sel_i = bus.sel,
                i_wb_we_i  = bus.we,
                i_wb_cyc_i = bus.cyc,
                i_wb_stb_i = bus.stb,
                o_wb_ack_o = bus.ack,
                o_irq      = self.audio.irq,
                o_pwm      = pwm,
                o_amp_on   = pads.sd, # The amplifier's shutdown pin is active low.
            )
            # Open drain: the board pulls the pin up to the filter's clean 3.3V.
            self.specials += Tristate(pads.pwm, o=Constant(0), oe=~pwm)

        # The driver is in ../audio.
        def audio_dts(self):
            region = self.bus.regions["audio"]
            return f"""
&{{/soc}} {{
        audio@{region.origin:x} {{
            compatible = "custom,pwm-audio-wb";
            reg = <0x{region.origin:x} 0x{region.size:x}>;
            interrupts = <{self.irq.locs["audio"]}>;
        }};
}};
"""

        # LiteScope on the display's bus and pins, read out over the board's USB-JTAG so that it does
        # not depend on the CPU or on Linux.
        def add_sevenseg_scope(self, csr_csv, depth=1024):
            from litescope import LiteScopeAnalyzer
            self.add_jtagbone()
            # Last CSR slot: the other peripherals keep their addresses, so the same SD card boots.
            self.csr.add("analyzer", n=self.csr.n_locs - 1)
            bus = self.sevenseg_bus
            self.add_module(name="analyzer", module=LiteScopeAnalyzer([
                    bus.cyc, bus.stb, bus.ack, bus.we, bus.sel, bus.adr, bus.dat_w, bus.dat_r,
                    self.sevenseg_seg, self.sevenseg_an,
                ],
                depth        = depth,
                clock_domain = "sys",
                samplerate   = self.sys_clk_freq,
                register     = True,
                csr_csv      = csr_csv,
            ))

        # LiteX's generator does not know this core. The driver is in ../driver.
        def sevenseg_dts(self):
            region = self.bus.regions["sevenseg"]
            return f"""
&{{/soc}} {{
        sevenseg@{region.origin:x} {{
            compatible = "custom,sevenseg-wb";
            reg = <0x{region.origin:x} 0x{region.size:x}>;
            num-digits = <8>;
        }};
}};
"""

        # SPI --------------------------------------------------------------------------------------

        def add_spi(self, data_width, clk_freq, pads="spi"):
            spi_pads = self.platform.request(pads)
            self.spi = SPIMaster(spi_pads, data_width, self.clk_freq, clk_freq)

        # The ADXL362 takes the place of the generic spidev device that LiteX's generator puts on the
        # bus. The driver is in ../accelerometer.
        def add_accelerometer(self):
            self.with_accelerometer = True
            self.add_spi(data_width=8, clk_freq=1e6, pads="accelerometer")

        def accelerometer_dts(self):
            return """
&litespi0 {
        /delete-node/ spidev@0;
        accelerometer@0 {
            compatible = "adi,adxl362";
            reg = <0>;
            spi-max-frequency = <1000000>;
        };
};
"""

        # I2C --------------------------------------------------------------------------------------

        def add_i2c(self, pads="i2c"):
            self.i2c0 = I2CMaster(self.platform.request(pads, 0))

        # The Nexys4 DDR's ADT7420 is alone on its bus. The driver is the kernel's own adt7410. The
        # sensor's interrupt pins are not connected, so alarms are only seen when they are read.
        def add_temperature_sensor(self):
            self.with_temperature_sensor = True
            self.add_i2c("temp_sensor")

        def temperature_sensor_dts(self):
            return """
&i2c0 {
        temperature-sensor@4b {
            compatible = "adi,adt7420";
            reg = <0x4b>;
        };
};
"""

        # Video ------------------------------------------------------------------------------------

        def add_video_framebuffer(self, *args, **kwargs):
            if self.video_framebuffer_fifo_depth is not None and len(args) < 6 and "fifo_depth" not in kwargs:
                kwargs["fifo_depth"] = self.video_framebuffer_fifo_depth
            return soc_cls.add_video_framebuffer(self, *args, **kwargs)

        # DTS generation ---------------------------------------------------------------------------

        def generate_dts(
            self,
            board_name,
            rootfs      = "ram0",
            nfs_server  = None,
            nfs_root    = None,
            nfs_options = None,
        ):
            json_src = os.path.join("build", board_name, "csr.json")
            dts = os.path.join("build", board_name, "{}.dts".format(board_name))
            if rootfs == "ram0":
                initrd = os.path.join("images", "rootfs.cpio.gz")
                if not os.path.exists(initrd):
                    initrd = "enabled"
            else:
                initrd = "disabled"

            with open(json_src) as json_file, open(dts, "w") as dts_file:
                csr = json.load(json_file)
                dts_content = generate_dts(csr,
                    initrd      = initrd,
                    initrd_size = 32*1024*1024, # Python does not fit in the default of 8MB.
                    polling     = False,
                    root_device = rootfs
                )
                if rootfs == "nfs":
                    if nfs_server is None or nfs_root is None:
                        raise ValueError("nfs_server and nfs_root are required for NFS rootfs")
                    nfsroot = f"{nfs_server}:{nfs_root}"
                    if nfs_options:
                        nfsroot += f",{nfs_options}"
                    dts_content = dts_content.replace(
                        "rootwait root=/dev/nfs",
                        f"root=/dev/nfs nfsroot={nfsroot}",
                    )
                if "sevenseg" in self.bus.regions:
                    dts_content += self.sevenseg_dts()
                if "microphone" in self.bus.regions:
                    dts_content += self.microphone_dts()
                if "audio" in self.bus.regions:
                    dts_content += self.audio_dts()
                if hasattr(self, "leds_count"):
                    dts_content += self.leds_dts()
                if hasattr(self, "rgb_led_count"):
                    dts_content += self.rgb_led_dts(csr["csr_bases"])
                if hasattr(self, "with_accelerometer"):
                    dts_content += self.accelerometer_dts()
                if hasattr(self, "with_temperature_sensor"):
                    dts_content += self.temperature_sensor_dts()
                dts_file.write(dts_content)

        # DTS compilation --------------------------------------------------------------------------

        def compile_dts(self, board_name, symbols=False):
            dts = os.path.join("build", board_name, "{}.dts".format(board_name))
            dtb = os.path.join("build", board_name, "{}.dtb".format(board_name))
            subprocess.check_call(
                "dtc {} -O dtb -o {} {}".format("-@" if symbols else "", dtb, dts), shell=True)

        # DTB combination --------------------------------------------------------------------------

        def combine_dtb(self, board_name, overlays=""):
            dtb_in = os.path.join("build", board_name, "{}.dtb".format(board_name))
            dtb_out = os.path.join("images", "rv32.dtb")
            if overlays == "":
                shutil.copyfile(dtb_in, dtb_out)
            else:
                subprocess.check_call(
                    "fdtoverlay -i {} -o {} {}".format(dtb_in, dtb_out, overlays), shell=True)

        # Documentation generation -----------------------------------------------------------------
        def generate_doc(self, board_name):
            from litex.soc.doc import generate_docs
            doc_dir = os.path.join("build", board_name, "doc")
            generate_docs(self, doc_dir)
            os.system("sphinx-build -M html {}/ {}/_build".format(doc_dir, doc_dir))

    return _SoCLinux(**kwargs)
