// SPDX-License-Identifier: GPL-2.0
//
// Plays the microphone on the audio output as it records, and shows the level on
// LEDs ld0 to ld15, 3 dB per LED, like vu-meter.
//
//   mic-monitor [-g gain] [-l leds]
//
// -g  loudness of the sound, 0 to 8, each step doubles it (6 dB). Default 4.
// -l  moves the LED scale by that many LEDs, -15 to 15. Default 0.
//
// All arithmetic is with integers, because the CPU has no FPU.

#include <algorithm>
#include <array>
#include <cerrno>
#include <csignal>
#include <cstdint>
#include <cstdlib>
#include <cstring>
#include <iostream>
#include <stdexcept>
#include <string>
#include <vector>

#include <alsa/asoundlib.h>
#include <fcntl.h>
#include <sched.h>
#include <unistd.h>

#ifndef CAPTURE
#define CAPTURE "hw:mic"
#endif
#ifndef PLAYBACK
#define PLAYBACK "hw:pwmaudio"
#endif
#ifndef LEDS
#define LEDS "/sys/class/leds"
#endif

namespace {

constexpr int kBlock = 256;    // samples handled at a time, 14 ms at 18.3 kHz
constexpr int kReserve = 1024; // samples kept waiting for playback, 56 ms
constexpr int kSettle = 8;     // blocks to mute while the microphone settles

volatile std::sig_atomic_t stop = 0;

extern "C" void on_signal(int) { stop = 1; }

int check(int result, const std::string &what)
{
	if (result < 0)
		throw std::runtime_error(what + ": " + snd_strerror(result));
	return result;
}

// One direction of a sound card: 16-bit mono, without any conversion.
class Pcm {
public:
	Pcm(const char *name, snd_pcm_stream_t stream, const char *module) : name_(name)
	{
		int ret = snd_pcm_open(&pcm_, name, stream, 0);

		if (ret == -ENOENT || ret == -ENODEV)
			throw std::runtime_error(name_ + " not found. Load the driver first: modprobe " + module);
		if (ret == -EBUSY)
			throw std::runtime_error(name_ + " is in use by another program");
		check(ret, name_);
	}
	~Pcm() { snd_pcm_close(pcm_); }
	Pcm(const Pcm &) = delete;
	Pcm &operator=(const Pcm &) = delete;

	// A rate of 0 takes the lowest one, which is the only one of the microphone.
	// The device starts once "start" samples have been written, or at the first read.
	unsigned int configure(unsigned int rate, snd_pcm_uframes_t start)
	{
		snd_pcm_uframes_t period = kBlock, buffer = 16 * kBlock;
		snd_pcm_hw_params_t *hw;
		snd_pcm_sw_params_t *sw;

		snd_pcm_hw_params_alloca(&hw);
		check(snd_pcm_hw_params_any(pcm_, hw), name_);
		check(snd_pcm_hw_params_set_access(pcm_, hw, SND_PCM_ACCESS_RW_INTERLEAVED), name_ + " access");
		check(snd_pcm_hw_params_set_format(pcm_, hw, SND_PCM_FORMAT_S16_LE), name_ + " format");
		check(snd_pcm_hw_params_set_channels(pcm_, hw, 1), name_ + " mono");
		if (rate)
			check(snd_pcm_hw_params_set_rate(pcm_, hw, rate, 0), name_ + " rate");
		else
			check(snd_pcm_hw_params_set_rate_first(pcm_, hw, &rate, nullptr), name_ + " rate");
		check(snd_pcm_hw_params_set_period_size_near(pcm_, hw, &period, nullptr), name_ + " period");
		check(snd_pcm_hw_params_set_buffer_size_near(pcm_, hw, &buffer), name_ + " buffer");
		check(snd_pcm_hw_params(pcm_, hw), name_ + " settings");

		snd_pcm_sw_params_alloca(&sw);
		check(snd_pcm_sw_params_current(pcm_, sw), name_);
		check(snd_pcm_sw_params_set_start_threshold(pcm_, sw, start), name_ + " start");
		check(snd_pcm_sw_params(pcm_, sw), name_ + " settings");
		return rate;
	}

	// Both return false when the device ran dry or over, after making it ready to
	// start again, and when a signal arrived.
	bool read(int16_t *samples, int count)
	{
		return transfer([&](int done) { return snd_pcm_readi(pcm_, samples + done, count - done); }, count);
	}
	bool write(const int16_t *samples, int count)
	{
		return transfer([&](int done) { return snd_pcm_writei(pcm_, samples + done, count - done); }, count);
	}

	// Samples that wait to be played.
	long waiting()
	{
		snd_pcm_sframes_t delay = 0;

		return snd_pcm_delay(pcm_, &delay) < 0 ? 0 : delay;
	}

private:
	template <typename Function> bool transfer(Function function, int count)
	{
		for (int done = 0; done < count;) {
			snd_pcm_sframes_t n = function(done);

			if (n == -EINTR || n == -EAGAIN) {
				if (stop)
					return false;
				continue;
			}
			if (n == -EPIPE) {
				check(snd_pcm_prepare(pcm_), name_);
				return false;
			}
			done += check(n, name_);
		}
		return true;
	}

	snd_pcm_t *pcm_ = nullptr;
	std::string name_;
};

// Removes the microphone's DC offset with a 45 Hz high-pass filter.
class DcFilter {
public:
	int32_t operator()(int32_t sample)
	{
		int32_t out = sample - average_ / 256;

		average_ += (sample * 256 - average_) / 64;
		return out;
	}

private:
	int32_t average_ = 0; // times 256
};

class LedMeter {
public:
	explicit LedMeter(int shift) : shift_(shift)
	{
		fds_.fill(-1);
		for (std::size_t i = 0; i < fds_.size(); i++) {
			std::string led = LEDS "/ld" + std::to_string(i);
			int trigger = open((led + "/trigger").c_str(), O_WRONLY);

			// A trigger would keep changing the LED.
			if (trigger >= 0) {
				if (::write(trigger, "none", 4) < 0)
					std::cerr << led << ": cannot turn its trigger off\n";
				close(trigger);
			}
			fds_[i] = open((led + "/brightness").c_str(), O_WRONLY);
			if (fds_[i] < 0) {
				std::string reason = std::strerror(errno);

				close_all();
				throw std::runtime_error(led + ": " + reason);
			}
		}
		show(0);
	}
	~LedMeter()
	{
		show(0);
		close_all();
	}
	LedMeter(const LedMeter &) = delete;
	LedMeter &operator=(const LedMeter &) = delete;

	void add(int32_t sample)
	{
		sum_ += static_cast<int64_t>(sample) * sample;
		if (++count_ < kSamples)
			return;
		if (skip_ > 0)
			skip_--;
		else // Rise at once, fall one LED at a time.
			show(std::max(level(sum_ / kSamples), shown_ - 1));
		sum_ = 0;
		count_ = 0;
	}

private:
	static constexpr int kSamples = 512;     // per update, 28 ms
	static constexpr uint64_t kFirstLed = 32; // mean square that lights ld0

	int level(uint64_t power) const
	{
		int leds = 0;

		power = shift_ >= 0 ? power << shift_ : power >> -shift_;
		// Twice the power is 3 dB.
		while (leds < static_cast<int>(fds_.size()) && power >= kFirstLed << leds)
			leds++;
		return leds;
	}

	// Write only the LEDs that change.
	void show(int leds)
	{
		for (; shown_ < leds; shown_++)
			set(shown_, "1");
		for (; shown_ > leds; shown_--)
			set(shown_ - 1, "0");
	}

	void set(int led, const char *value)
	{
		if (::write(fds_[led], value, 1) < 0 && !failed_) {
			std::cerr << "cannot write to ld" << led << ": " << std::strerror(errno) << "\n";
			failed_ = true;
		}
	}

	void close_all()
	{
		for (int fd : fds_)
			if (fd >= 0)
				close(fd);
	}

	std::array<int, 16> fds_;
	int shift_;
	int shown_ = 16; // so that show(0) turns all of them off
	int skip_ = 4;   // updates while the microphone settles
	int count_ = 0;
	uint64_t sum_ = 0;
	bool failed_ = false;
};

// The two cards run at slightly different speeds, because the microphone's rate is
// not a whole number. This says when to leave out or repeat a sample, so that the
// waiting ones neither pile up nor run out.
class DriftControl {
public:
	// Returns -1, 0 or 1 samples to add.
	int operator()(long waiting)
	{
		sum_ += waiting;
		if (++count_ < kBlocks)
			return 0;

		long error = sum_ / kBlocks - kReserve;

		reset();
		return error > kBlock ? -1 : error < -kBlock ? 1 : 0;
	}
	void reset() { sum_ = count_ = 0; }

private:
	static constexpr int kBlocks = 32; // 0.45 s

	long sum_ = 0;
	int count_ = 0;
};

void monitor(int gain, int led_shift)
{
	Pcm mic(CAPTURE, SND_PCM_STREAM_CAPTURE, "pdm_mic");
	Pcm output(PLAYBACK, SND_PCM_STREAM_PLAYBACK, "snd-pwm-audio");
	LedMeter meter(led_shift);
	DcFilter filter;
	DriftControl drift;
	const std::vector<int16_t> silence(kReserve);
	std::vector<int16_t> in(kBlock), out(kBlock + 1);
	bool fill = true;
	int extra = 0, settle = kSettle;

	output.configure(mic.configure(0, 1), kReserve + 1);

	while (!stop) {
		if (!mic.read(in.data(), kBlock)) {
			if (!stop)
				std::cerr << "recording fell behind\n";
			continue;
		}

		for (int i = 0; i < kBlock; i++) {
			int32_t sample = filter(in[i]);

			meter.add(sample);
			out[i] = settle ? 0 : std::clamp(sample * (1 << gain), -32768, 32767);
		}
		if (settle)
			settle--;
		out[kBlock] = out[kBlock - 1];

		// Silence first, so that playback does not run dry before the next block.
		if (fill && !output.write(silence.data(), kReserve))
			continue;
		fill = false;

		if (!output.write(out.data(), kBlock + extra)) {
			if (!stop)
				std::cerr << "playback ran dry\n";
			fill = true;
			extra = 0;
			drift.reset();
			continue;
		}
		extra = drift(output.waiting());
	}
}

int parse(const char *text, int low, int high)
{
	char *end;
	long value = std::strtol(text, &end, 10);

	if (end == text || *end || value < low || value > high)
		throw std::invalid_argument(text);
	return value;
}

} // namespace

int main(int argc, char **argv)
{
	int gain = 4, led_shift = 0;

	try {
		for (int option; (option = getopt(argc, argv, "g:l:")) != -1;) {
			if (option == 'g')
				gain = parse(optarg, 0, 8);
			else if (option == 'l')
				led_shift = parse(optarg, -15, 15);
			else
				throw std::invalid_argument("option");
		}
		if (optind != argc)
			throw std::invalid_argument("argument");
	} catch (const std::invalid_argument &) {
		std::cerr << "usage: mic-monitor [-g gain, 0 to 8] [-l LEDs, -15 to 15]\n";
		return 2;
	}

	// No SA_RESTART, so that a signal ends a waiting read.
	struct sigaction action = {};
	action.sa_handler = on_signal;
	for (int signal : {SIGINT, SIGTERM, SIGHUP})
		sigaction(signal, &action, nullptr);

	// Go before other programs, so that they do not interrupt the sound. It also
	// works without this.
	struct sched_param priority = {};
	priority.sched_priority = 10;
	sched_setscheduler(0, SCHED_FIFO, &priority);

	try {
		monitor(gain, led_shift);
	} catch (const std::exception &error) {
		std::cerr << "mic-monitor: " << error.what() << "\n";
		return 1;
	}
	return 0;
}
