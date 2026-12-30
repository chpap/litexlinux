// SPDX-License-Identifier: GPL-2.0
/*
 * Show the time of day on the 7-segment display, as HH-MM-SS.
 *
 * Writes to the "text" file of the sevenseg driver (../driver/sevenseg.c), once
 * a second. The display is blanked on exit, so it never shows a stopped clock.
 */

#include <fcntl.h>
#include <glob.h>
#include <signal.h>
#include <stdio.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

/* Found through the driver, so the display's address is not repeated here. */
#define TEXT_FILE "/sys/bus/platform/drivers/sevenseg/*/text"

static volatile sig_atomic_t stop;

static void on_signal(int sig)
{
	(void)sig;
	stop = 1;
}

static int open_display(void)
{
	glob_t found;
	int fd;

	if (glob(TEXT_FILE, 0, NULL, &found)) {
		fprintf(stderr, "sevenseg-clock: no display, try \"modprobe sevenseg\"\n");
		return -1;
	}

	fd = open(found.gl_pathv[0], O_WRONLY);
	if (fd < 0)
		perror(found.gl_pathv[0]);
	globfree(&found);
	return fd;
}

/* The driver takes each write as a whole new text. */
static int show(int fd, const char *text)
{
	if (write(fd, text, strlen(text)) < 0) {
		perror("sevenseg-clock: display");
		return -1;
	}
	return 0;
}

int main(void)
{
	int fd = open_display();

	if (fd < 0)
		return 1;

	signal(SIGINT, on_signal);
	signal(SIGTERM, on_signal);
	signal(SIGHUP, on_signal);

	while (!stop) {
		struct timespec now, wait = { 0 };
		char text[16];

		clock_gettime(CLOCK_REALTIME, &now);
		strftime(text, sizeof(text), "%H-%M-%S\n", localtime(&now.tv_sec));
		if (show(fd, text))
			return 1;

		/*
		 * Sleep for the rest of this second. Not until an absolute time:
		 * setting the clock back would then stop the display.
		 */
		if (now.tv_nsec)
			wait.tv_nsec = 1000000000L - now.tv_nsec;
		else
			wait.tv_sec = 1;
		nanosleep(&wait, NULL);
	}

	return show(fd, "\n") ? 1 : 0;
}
