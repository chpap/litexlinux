// SPDX-License-Identifier: GPL-2.0
/*
 * Shows the microphone level on LEDs ld0 to ld15, 3 dB per LED.
 *
 *   vu-meter [gain]
 *
 * gain moves the scale by that many LEDs, -15 to 15. With 0, the last LED needs
 * -27 dB of full scale, about 93 dB SPL with the board's microphone.
 */

#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#ifndef MIC
#define MIC "/dev/mic"
#endif
#ifndef LEDS
#define LEDS "/sys/class/leds"
#endif

#define NUM_LEDS	16
#define BLOCK		512	/* samples per update, 28 ms at 18.3 kHz */
#define SKIP_BLOCKS	4	/* while the microphone and the filter settle */
#define FIRST_LED_POWER	32	/* mean square of a sample that lights ld0 */

static volatile sig_atomic_t stop;

static void on_signal(int sig)
{
	(void)sig;
	stop = 1;
}

static int open_led(int led)
{
	char path[64];
	int fd;

	/* A trigger would keep changing the LED. */
	snprintf(path, sizeof(path), LEDS "/ld%d/trigger", led);
	fd = open(path, O_WRONLY);
	if (fd >= 0) {
		if (write(fd, "none", 4) < 0)
			perror(path);
		close(fd);
	}

	snprintf(path, sizeof(path), LEDS "/ld%d/brightness", led);
	fd = open(path, O_WRONLY);
	if (fd < 0)
		perror(path);
	return fd;
}

/* Light the first "level" LEDs, writing only those that change. */
static int show(const int *leds, int *shown, int level)
{
	while (*shown != level) {
		int on = *shown < level;
		int led = on ? *shown : *shown - 1;

		if (write(leds[led], on ? "1" : "0", 1) < 0) {
			perror("vu-meter: LED");
			return -1;
		}
		*shown += on ? 1 : -1;
	}
	return 0;
}

/* Returns 1 for a full block, 0 at the end or on a signal, -1 on an error. */
static int read_block(int fd, uint8_t *buf, size_t size)
{
	size_t done = 0;

	while (done < size) {
		ssize_t n = read(fd, buf + done, size - done);

		if (n < 0 && errno == EINTR && !stop)
			continue;
		if (n < 0 && errno != EINTR) {
			perror("vu-meter: " MIC);
			return -1;
		}
		if (n <= 0)
			return 0;
		done += n;
	}
	return !stop;
}

/* Mean square of the block, without the microphone's DC offset. */
static uint32_t block_power(const uint8_t *buf)
{
	static int32_t dc;	/* running average, times 256 */
	uint64_t sum = 0;
	int i;

	for (i = 0; i < BLOCK; i++) {
		int32_t sample = (int16_t)(buf[2 * i] | buf[2 * i + 1] << 8);
		int32_t ac = sample - dc / 256;

		dc += (sample * 256 - dc) / 64;	/* 45 Hz high-pass */
		sum += (int64_t)ac * ac;
	}
	return sum / BLOCK;
}

static int power_to_level(uint32_t power, int gain)
{
	uint64_t scaled = gain >= 0 ? (uint64_t)power << gain : power >> -gain;
	int level = 0;

	/* Twice the power is 3 dB. */
	while (level < NUM_LEDS && scaled >= (uint64_t)FIRST_LED_POWER << level)
		level++;
	return level;
}

int main(int argc, char **argv)
{
	/* No SA_RESTART, so that a signal ends a waiting read(). */
	struct sigaction action = { .sa_handler = on_signal };
	uint8_t buf[2 * BLOCK];
	int leds[NUM_LEDS];
	int gain = 0, shown = NUM_LEDS, skip = SKIP_BLOCKS;
	int mic, i, ret;

	if (argc > 1) {
		char *end;

		gain = strtol(argv[1], &end, 10);
		if (argc > 2 || end == argv[1] || *end || gain < -15 || gain > 15) {
			fprintf(stderr, "usage: vu-meter [gain, -15 to 15 LEDs]\n");
			return 2;
		}
	}

	for (i = 0; i < NUM_LEDS; i++) {
		leds[i] = open_led(i);
		if (leds[i] < 0)
			return 1;
	}

	mic = open(MIC, O_RDONLY);
	if (mic < 0) {
		int missing = errno == ENOENT;

		perror("vu-meter: " MIC);
		if (missing)
			fprintf(stderr, "Load the driver first: modprobe pdm_mic\n");
		return 1;
	}

	sigaction(SIGINT, &action, NULL);
	sigaction(SIGTERM, &action, NULL);
	sigaction(SIGHUP, &action, NULL);

	if (show(leds, &shown, 0))
		return 1;

	while ((ret = read_block(mic, buf, sizeof(buf))) > 0) {
		int level = power_to_level(block_power(buf), gain);

		if (skip) {
			skip--;
			continue;
		}
		/* Rise at once, fall one LED at a time. */
		if (level < shown)
			level = shown - 1;
		if (show(leds, &shown, level))
			return 1;
	}

	if (show(leds, &shown, 0))
		return 1;
	return ret < 0;
}
