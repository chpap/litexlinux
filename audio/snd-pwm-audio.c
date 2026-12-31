// SPDX-License-Identifier: GPL-2.0
/*
 * ALSA driver for the pwm_audio_wb sound output core (../rtl/pwm_audio_wb.v).
 *
 * One playback device: mono, 16 bits, 8 to 48 kHz. The core has no DMA, so the
 * driver copies the samples to its FIFO, when the program writes them and in the
 * interrupt that ends each period.
 */

#include <linux/bits.h>
#include <linux/interrupt.h>
#include <linux/io.h>
#include <linux/math64.h>
#include <linux/mod_devicetable.h>
#include <linux/module.h>
#include <linux/platform_device.h>

#include <sound/control.h>
#include <sound/core.h>
#include <sound/initval.h>
#include <sound/pcm.h>
#include <sound/tlv.h>

#define PWM_AUDIO_ID		0x00
#define PWM_AUDIO_CTRL		0x04
#define PWM_AUDIO_CLOCK		0x08
#define PWM_AUDIO_STEP		0x0c
#define PWM_AUDIO_VOLUME	0x10
#define PWM_AUDIO_PERIOD	0x14
#define PWM_AUDIO_STATUS	0x18
#define PWM_AUDIO_DATA		0x1c

#define PWM_AUDIO_ID_VALUE	0x50574d01	/* "PWM", version 1 */
#define PWM_AUDIO_CTRL_RUN	BIT(0)
#define PWM_AUDIO_CTRL_AMP	BIT(1)
#define PWM_AUDIO_CTRL_IRQ	BIT(2)
#define PWM_AUDIO_CTRL_FLUSH	BIT(8)
#define PWM_AUDIO_STATUS_LEVEL	GENMASK(11, 0)
#define PWM_AUDIO_STATUS_IRQ	BIT(30)
#define PWM_AUDIO_STATUS_EMPTY	BIT(31)

#define PWM_AUDIO_FIFO		2048	/* samples, 43 ms at 48 kHz */
#define PWM_AUDIO_VOLUME_MAX	256

struct pwm_audio {
	void __iomem *base;
	struct snd_pcm_substream *substream;
	u32 clock;			/* of the core, in Hz */
	snd_pcm_uframes_t copied;	/* to the FIFO, counts like appl_ptr */
};

static const struct snd_pcm_hardware pwm_audio_hardware = {
	/* What is in the FIFO cannot be changed any more, so there is no rewinding. */
	.info = SNDRV_PCM_INFO_INTERLEAVED | SNDRV_PCM_INFO_MMAP |
		SNDRV_PCM_INFO_MMAP_VALID | SNDRV_PCM_INFO_PAUSE |
		SNDRV_PCM_INFO_SYNC_APPLPTR | SNDRV_PCM_INFO_NO_REWINDS,
	.formats = SNDRV_PCM_FMTBIT_S16_LE,
	.rates = SNDRV_PCM_RATE_CONTINUOUS | SNDRV_PCM_RATE_8000_48000,
	.rate_min = 8000,
	.rate_max = 48000,
	.channels_min = 1,
	.channels_max = 1,
	.buffer_bytes_max = 64 * 1024,
	.period_bytes_min = 128,
	/* Half of the FIFO: the other half plays until the interrupt is handled. */
	.period_bytes_max = PWM_AUDIO_FIFO / 2 * sizeof(s16),
	.periods_min = 2,
	.periods_max = 512,
};

static u32 pwm_audio_level(struct pwm_audio *audio)
{
	return readl(audio->base + PWM_AUDIO_STATUS) & PWM_AUDIO_STATUS_LEVEL;
}

/* Copy what the program has written, as far as it fits. The stream is locked. */
static void pwm_audio_fill(struct pwm_audio *audio, struct snd_pcm_runtime *runtime)
{
	snd_pcm_uframes_t space = PWM_AUDIO_FIFO - pwm_audio_level(audio);
	snd_pcm_sframes_t ready = runtime->control->appl_ptr - audio->copied;
	const __le16 *samples = (const __le16 *)runtime->dma_area;
	snd_pcm_uframes_t pos = audio->copied % runtime->buffer_size;
	snd_pcm_uframes_t n;

	if (ready < 0)
		ready += runtime->boundary;
	n = min_t(snd_pcm_uframes_t, ready, space);

	audio->copied += n;
	if (audio->copied >= runtime->boundary)
		audio->copied -= runtime->boundary;

	while (n--) {
		writel(le16_to_cpu(samples[pos]), audio->base + PWM_AUDIO_DATA);
		if (++pos == runtime->buffer_size)
			pos = 0;
	}
}

static irqreturn_t pwm_audio_interrupt(int irq, void *data)
{
	struct pwm_audio *audio = data;
	struct snd_pcm_substream *substream;
	unsigned long flags;

	if (!(readl(audio->base + PWM_AUDIO_STATUS) & PWM_AUDIO_STATUS_IRQ))
		return IRQ_NONE;
	writel(PWM_AUDIO_STATUS_IRQ, audio->base + PWM_AUDIO_STATUS);

	/* Closing waits for this handler (card->sync_irq), so the stream stays valid. */
	substream = READ_ONCE(audio->substream);
	if (!substream)
		return IRQ_HANDLED;

	snd_pcm_stream_lock_irqsave(substream, flags);
	if (snd_pcm_running(substream)) {
		pwm_audio_fill(audio, substream->runtime);
		snd_pcm_period_elapsed_under_stream_lock(substream);
	}
	snd_pcm_stream_unlock_irqrestore(substream, flags);
	return IRQ_HANDLED;
}

static int pwm_audio_open(struct snd_pcm_substream *substream)
{
	struct pwm_audio *audio = snd_pcm_substream_chip(substream);
	int ret;

	substream->runtime->hw = pwm_audio_hardware;
	/* The interrupt comes every period, so the buffer must hold whole ones. */
	ret = snd_pcm_hw_constraint_integer(substream->runtime, SNDRV_PCM_HW_PARAM_PERIODS);
	if (ret < 0)
		return ret;

	WRITE_ONCE(audio->substream, substream);
	writel(PWM_AUDIO_CTRL_AMP | PWM_AUDIO_CTRL_FLUSH, audio->base + PWM_AUDIO_CTRL);
	return 0;
}

static int pwm_audio_close(struct snd_pcm_substream *substream)
{
	struct pwm_audio *audio = snd_pcm_substream_chip(substream);

	writel(PWM_AUDIO_CTRL_FLUSH, audio->base + PWM_AUDIO_CTRL);
	WRITE_ONCE(audio->substream, NULL);
	return 0;
}

static int pwm_audio_prepare(struct snd_pcm_substream *substream)
{
	struct pwm_audio *audio = snd_pcm_substream_chip(substream);
	struct snd_pcm_runtime *runtime = substream->runtime;

	writel(PWM_AUDIO_CTRL_AMP | PWM_AUDIO_CTRL_FLUSH, audio->base + PWM_AUDIO_CTRL);
	writel(PWM_AUDIO_STATUS_IRQ | PWM_AUDIO_STATUS_EMPTY, audio->base + PWM_AUDIO_STATUS);
	writel(DIV_U64_ROUND_CLOSEST((u64)runtime->rate << 32, audio->clock),
	       audio->base + PWM_AUDIO_STEP);
	writel(runtime->period_size, audio->base + PWM_AUDIO_PERIOD);
	audio->copied = 0;
	return 0;
}

static int pwm_audio_trigger(struct snd_pcm_substream *substream, int cmd)
{
	struct pwm_audio *audio = snd_pcm_substream_chip(substream);

	switch (cmd) {
	case SNDRV_PCM_TRIGGER_START:
	case SNDRV_PCM_TRIGGER_PAUSE_RELEASE:
		pwm_audio_fill(audio, substream->runtime);
		writel(PWM_AUDIO_CTRL_AMP | PWM_AUDIO_CTRL_IRQ | PWM_AUDIO_CTRL_RUN,
		       audio->base + PWM_AUDIO_CTRL);
		return 0;
	case SNDRV_PCM_TRIGGER_STOP:
	case SNDRV_PCM_TRIGGER_PAUSE_PUSH:
		writel(PWM_AUDIO_CTRL_AMP, audio->base + PWM_AUDIO_CTRL);
		return 0;
	default:
		return -EINVAL;
	}
}

/* What has left the FIFO has been played. */
static snd_pcm_uframes_t pwm_audio_pointer(struct snd_pcm_substream *substream)
{
	struct pwm_audio *audio = snd_pcm_substream_chip(substream);
	snd_pcm_uframes_t size = substream->runtime->buffer_size;
	snd_pcm_uframes_t level = pwm_audio_level(audio);

	return (audio->copied % size + size - level) % size;
}

/* The program has written samples. */
static int pwm_audio_ack(struct snd_pcm_substream *substream)
{
	pwm_audio_fill(snd_pcm_substream_chip(substream), substream->runtime);
	return 0;
}

static const struct snd_pcm_ops pwm_audio_ops = {
	.open = pwm_audio_open,
	.close = pwm_audio_close,
	.prepare = pwm_audio_prepare,
	.trigger = pwm_audio_trigger,
	.pointer = pwm_audio_pointer,
	.ack = pwm_audio_ack,
};

static int pwm_audio_volume_info(struct snd_kcontrol *kcontrol, struct snd_ctl_elem_info *info)
{
	info->type = SNDRV_CTL_ELEM_TYPE_INTEGER;
	info->count = 1;
	info->value.integer.min = 0;
	info->value.integer.max = PWM_AUDIO_VOLUME_MAX;
	return 0;
}

static int pwm_audio_volume_get(struct snd_kcontrol *kcontrol, struct snd_ctl_elem_value *value)
{
	struct pwm_audio *audio = snd_kcontrol_chip(kcontrol);

	value->value.integer.value[0] = readl(audio->base + PWM_AUDIO_VOLUME);
	return 0;
}

static int pwm_audio_volume_put(struct snd_kcontrol *kcontrol, struct snd_ctl_elem_value *value)
{
	struct pwm_audio *audio = snd_kcontrol_chip(kcontrol);
	long volume = value->value.integer.value[0];

	if (volume < 0 || volume > PWM_AUDIO_VOLUME_MAX)
		return -EINVAL;
	if (volume == readl(audio->base + PWM_AUDIO_VOLUME))
		return 0;
	writel(volume, audio->base + PWM_AUDIO_VOLUME);
	return 1;
}

/* The core multiplies the samples by volume / 256. */
static const DECLARE_TLV_DB_LINEAR(pwm_audio_volume_tlv, TLV_DB_GAIN_MUTE, 0);

static const struct snd_kcontrol_new pwm_audio_volume = {
	.iface = SNDRV_CTL_ELEM_IFACE_MIXER,
	.name = "Master Playback Volume",
	.access = SNDRV_CTL_ELEM_ACCESS_READWRITE | SNDRV_CTL_ELEM_ACCESS_TLV_READ,
	.info = pwm_audio_volume_info,
	.get = pwm_audio_volume_get,
	.put = pwm_audio_volume_put,
	.tlv.p = pwm_audio_volume_tlv,
};

static int pwm_audio_probe(struct platform_device *pdev)
{
	struct device *dev = &pdev->dev;
	struct pwm_audio *audio;
	struct snd_card *card;
	struct snd_pcm *pcm;
	void __iomem *base;
	int irq, ret;
	u32 id;

	base = devm_platform_ioremap_resource(pdev, 0);
	if (IS_ERR(base))
		return PTR_ERR(base);

	id = readl(base + PWM_AUDIO_ID);
	if (id != PWM_AUDIO_ID_VALUE)
		return dev_err_probe(dev, -ENODEV, "unexpected ID 0x%08x\n", id);

	irq = platform_get_irq(pdev, 0);
	if (irq < 0)
		return irq;

	ret = snd_devm_card_new(dev, SNDRV_DEFAULT_IDX1, "pwmaudio", THIS_MODULE,
				sizeof(*audio), &card);
	if (ret)
		return ret;

	audio = card->private_data;
	audio->base = base;
	audio->clock = readl(base + PWM_AUDIO_CLOCK);
	if (!audio->clock)
		return dev_err_probe(dev, -ENODEV, "the core reports no clock\n");
	writel(PWM_AUDIO_CTRL_FLUSH, base + PWM_AUDIO_CTRL);

	ret = devm_request_irq(dev, irq, pwm_audio_interrupt, 0, dev_name(dev), audio);
	if (ret)
		return dev_err_probe(dev, ret, "cannot get interrupt %d\n", irq);
	card->sync_irq = irq;

	strscpy(card->driver, "pwm-audio");
	strscpy(card->shortname, "PWM audio output");
	snprintf(card->longname, sizeof(card->longname), "PWM audio output at %s", dev_name(dev));

	ret = snd_pcm_new(card, "PWM audio", 0, 1, 0, &pcm);
	if (ret)
		return ret;
	pcm->private_data = audio;
	strscpy(pcm->name, "PWM audio");
	snd_pcm_set_ops(pcm, SNDRV_PCM_STREAM_PLAYBACK, &pwm_audio_ops);
	ret = snd_pcm_set_managed_buffer_all(pcm, SNDRV_DMA_TYPE_VMALLOC, NULL, 0, 0);
	if (ret)
		return ret;

	strscpy(card->mixername, "PWM audio");
	ret = snd_ctl_add(card, snd_ctl_new1(&pwm_audio_volume, audio));
	if (ret)
		return ret;

	return snd_card_register(card);
}

static const struct of_device_id pwm_audio_of_match[] = {
	{ .compatible = "custom,pwm-audio-wb" },
	{ }
};
MODULE_DEVICE_TABLE(of, pwm_audio_of_match);

static struct platform_driver pwm_audio_driver = {
	.probe = pwm_audio_probe,
	.driver = {
		.name = "snd-pwm-audio",
		.of_match_table = pwm_audio_of_match,
	},
};
module_platform_driver(pwm_audio_driver);

MODULE_DESCRIPTION("Wishbone PWM audio output driver");
MODULE_LICENSE("GPL");
