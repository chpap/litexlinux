#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0
"""Plays the microphone on the audio output as it records, and shows the level on
LEDs ld0 to ld15, 3 dB per LED. The Python version of mic-monitor.cpp.

The CPU is slow and has no FPU, so whole blocks of samples go through C functions
such as math.sumprod, and all arithmetic is with integers.
"""

import argparse
import errno
import math
import os
import signal
import sys
from array import array
from pathlib import Path

import alsaaudio

BLOCK = 512  # samples handled at a time, 28 ms at 18.3 kHz
PERIODS = 8  # in the buffers, 224 ms
RESERVE = 3 * BLOCK  # samples kept waiting for playback, 84 ms
FIRST_LED = 32  # mean square of a sample that lights ld0
SILENCE = bytes(2 * BLOCK)

MIC = "hw:mic"
OUTPUT = "hw:pwmaudio"
LEDS = Path("/sys/class/leds")


def open_pcm(kind, device, module, rate):
    try:
        pcm = alsaaudio.PCM(kind, alsaaudio.PCM_NORMAL, device=device, channels=1, rate=rate,
                            format=alsaaudio.PCM_FORMAT_S16_LE, periodsize=BLOCK, periods=PERIODS)
    except alsaaudio.ALSAAudioError as error:
        sys.exit(f"mic-monitor.py: {error}\nIs the driver loaded (modprobe {module}), "
                 "and no other program using it?")
    info = pcm.info()
    if (info["period_size"], info["channels"]) != (BLOCK, 1):
        sys.exit(f"mic-monitor.py: {device} does not take these settings")
    return pcm, info["rate"]


class LedMeter:
    """Rises at once, falls one LED at a time, and writes only the LEDs that change."""

    def __init__(self, shift):
        self.shift = shift
        self.files = []
        self.shown = 16  # so that show(0) turns all of them off
        for i in range(16):
            led = LEDS / f"ld{i}"
            (led / "trigger").write_text("none")  # a trigger would keep changing the LED
            self.files.append(os.open(led / "brightness", os.O_WRONLY))
        self.show(0)

    def show(self, leds):
        while self.shown < leds:
            os.write(self.files[self.shown], b"1")
            self.shown += 1
        while self.shown > leds:
            self.shown -= 1
            os.write(self.files[self.shown], b"0")

    def update(self, power):
        power = power << self.shift if self.shift >= 0 else power >> -self.shift
        # Twice the power is one more LED, 3 dB.
        self.show(max(min((power // FIRST_LED).bit_length(), 16), self.shown - 1))


class Amplifier:
    """Takes the DC offset off the samples, multiplies them and clips them, all with one
    table lookup per sample. A calculation for each sample would be too slow."""

    def __init__(self, gain):
        linear = 32768 >> gain
        clipped = 65536 - linear
        # The output for each input from -65536 to 65535.
        self.outputs = (array("h", [-32768]) * clipped + array("h", range(-32768, 32768, 1 << gain))
                        + array("h", [32767]) * clipped)
        self.set_offset(0)

    def set_offset(self, offset):
        self.offset = offset
        zero = 65536 - offset
        # Negative samples are negative indexes, which Python counts from the end.
        self.table = (self.outputs[zero:zero + 32768] + self.outputs[zero - 32768:zero])

    def __call__(self, samples, offset):
        if abs(offset - self.offset) > 2:
            self.set_offset(offset)
        # By way of lists, because an array takes twice as long to fill from an iterator.
        return array("h", list(map(self.table.__getitem__, samples)))


def monitor(gain, meter, mic, output, stopping):
    amplify = Amplifier(gain)
    average = None  # of the samples: the microphone's DC offset, times 256
    skip = 2  # blocks while the microphone settles
    fill = True
    waiting = blocks = extra = 0

    while not stopping:
        count, data = mic.read()
        if count == -errno.EPIPE:
            print("recording fell behind", file=sys.stderr)
            continue
        if count != BLOCK:
            continue
        samples = array("h", data).tolist()

        total = sum(samples)
        mean = total * 256 // BLOCK
        if skip:
            skip -= 1
            average = mean
            continue
        average += (mean - average) // 16
        meter.update((math.sumprod(samples, samples) * BLOCK - total * total) // BLOCK ** 2)
        played = amplify(samples, average // 256)
        if extra > 0:
            played.append(played[-1])
        elif extra < 0:
            played.pop()

        # Silence first, so that playback does not run dry before the next block.
        if fill:
            for _ in range(RESERVE // BLOCK):
                output.write(SILENCE)
            fill = False
            waiting = blocks = 0
        extra = 0

        if output.write(played.tobytes()) == -errno.EPIPE:
            print("playback ran dry", file=sys.stderr)
            fill = True
            continue

        # The two cards run at slightly different speeds. Now and then, leave out or
        # repeat a sample, so that the waiting ones neither pile up nor run out.
        waiting += PERIODS * BLOCK - output.avail()
        blocks += 1
        if blocks == 16:
            error = waiting // blocks - RESERVE
            extra = -1 if error > BLOCK else 1 if error < -BLOCK else 0
            waiting = blocks = 0


def ranged(low, high):
    def parse(text):
        value = int(text)
        if not low <= value <= high:
            raise argparse.ArgumentTypeError(f"must be {low} to {high}")
        return value
    return parse


def main():
    parser = argparse.ArgumentParser(description="Play the microphone and show its level on the LEDs.")
    parser.add_argument("-g", dest="gain", type=ranged(0, 8), default=4,
                        help="loudness of the sound, 0 to 8, each step doubles it (default 4)")
    parser.add_argument("-l", dest="leds", type=ranged(-15, 15), default=0,
                        help="move the LED scale by this many LEDs, -15 to 15 (default 0)")
    args = parser.parse_args()

    stopping = []
    for number in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
        signal.signal(number, lambda number, _: stopping.append(number))
        signal.siginterrupt(number, False)  # finish the read that is waiting

    try:
        # Go before other programs, so that they do not interrupt the sound.
        os.sched_setscheduler(0, os.SCHED_FIFO, os.sched_param(10))
    except OSError:
        pass

    mic, rate = open_pcm(alsaaudio.PCM_CAPTURE, MIC, "pdm_mic", 18310)
    output, _ = open_pcm(alsaaudio.PCM_PLAYBACK, OUTPUT, "snd-pwm-audio", rate)
    try:
        meter = LedMeter(args.leds)
    except OSError as error:
        sys.exit(f"mic-monitor.py: {error}")
    try:
        monitor(args.gain, meter, mic, output, stopping)
    finally:
        meter.show(0)


if __name__ == "__main__":
    main()
