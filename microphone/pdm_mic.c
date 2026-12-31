// SPDX-License-Identifier: GPL-2.0
/*
 * Driver for the pdm_mic_wb microphone core (../rtl/pdm_mic_wb.v).
 *
 * The microphone can be read in two ways, by one program at a time:
 *
 * - as the ALSA card "mic", one mono capture device
 * - as /dev/mic, which gives the same signed 16-bit little-endian samples and
 *   needs no library. The microphone runs while the file is open.
 *
 * The sample rate is fixed by the core. It is also in
 * /sys/bus/platform/devices/<address>.microphone/rate.
 *
 * The core has no interrupt, so a timer empties its FIFO for ALSA.
 */

#include <linux/bits.h>
#include <linux/delay.h>
#include <linux/fs.h>
#include <linux/io.h>
#include <linux/miscdevice.h>
#include <linux/mod_devicetable.h>
#include <linux/module.h>
#include <linux/mutex.h>
#include <linux/platform_device.h>
#include <linux/sysfs.h>
#include <linux/timer.h>
#include <linux/uaccess.h>

#include <sound/core.h>
#include <sound/initval.h>
#include <sound/pcm.h>

#define PDM_MIC_ID		0x00
#define PDM_MIC_CTRL		0x04
#define PDM_MIC_RATE		0x08
#define PDM_MIC_STATUS		0x0c
#define PDM_MIC_DATA		0x10

#define PDM_MIC_ID_VALUE	0x50444d01	/* "PDM", version 1 */
#define PDM_MIC_CTRL_ENABLE	BIT(0)
#define PDM_MIC_STATUS_LEVEL	GENMASK(10, 0)
#define PDM_MIC_STATUS_LOST	BIT(31)
#define PDM_MIC_DATA_VALID	BIT(31)

/* The FIFO holds 1024 samples, 56 ms at 18.3 kHz. */
#define PDM_MIC_POLL_MS		10

struct pdm_mic {
	void __iomem *base;
	struct device *dev;
	struct miscdevice misc;
	struct mutex lock;	/* one reader of /dev/mic at a time */
	unsigned long busy;	/* bit 0: /dev/mic or the ALSA device is open */

	/* ALSA. Only used with the stream lock held, or while it is stopped. */
	struct snd_pcm_substream *substream;
	struct timer_list timer;
	snd_pcm_uframes_t pos;		/* in the buffer, of the next sample */
	snd_pcm_uframes_t pending;	/* samples since the last whole period */
};

static struct pdm_mic *to_pdm_mic(struct file *file)
{
	/* misc_open() puts the miscdevice here. */
	return container_of(file->private_data, struct pdm_mic, misc);
}

static int pdm_mic_open(struct inode *inode, struct file *file)
{
	struct pdm_mic *mic = to_pdm_mic(file);

	if (test_and_set_bit(0, &mic->busy))
		return -EBUSY;

	writel(PDM_MIC_CTRL_ENABLE, mic->base + PDM_MIC_CTRL);
	return stream_open(inode, file);
}

static int pdm_mic_release(struct inode *inode, struct file *file)
{
	struct pdm_mic *mic = to_pdm_mic(file);

	if (readl(mic->base + PDM_MIC_STATUS) & PDM_MIC_STATUS_LOST)
		dev_warn(mic->dev, "samples were lost, the program read too slowly\n");

	writel(0, mic->base + PDM_MIC_CTRL);
	clear_bit(0, &mic->busy);
	return 0;
}

/* Returns what is there, and waits only if there is nothing. */
static ssize_t pdm_mic_read(struct file *file, char __user *ubuf, size_t count, loff_t *ppos)
{
	struct pdm_mic *mic = to_pdm_mic(file);
	__le16 buf[64];
	size_t done = 0;
	ssize_t ret = 0;

	count = round_down(count, sizeof(buf[0]));
	if (!count)
		return -EINVAL;

	if (mutex_lock_interruptible(&mic->lock))
		return -ERESTARTSYS;

	while (done < count) {
		size_t want = min(count - done, sizeof(buf)) / sizeof(buf[0]);
		size_t n;

		for (n = 0; n < want; n++) {
			u32 data = readl(mic->base + PDM_MIC_DATA);

			if (!(data & PDM_MIC_DATA_VALID))
				break;
			buf[n] = cpu_to_le16(data);
		}

		if (copy_to_user(ubuf + done, buf, n * sizeof(buf[0]))) {
			ret = -EFAULT;
			break;
		}
		done += n * sizeof(buf[0]);

		if (n == want)
			continue;
		if (done)
			break;
		if (file->f_flags & O_NONBLOCK) {
			ret = -EAGAIN;
			break;
		}
		if (msleep_interruptible(PDM_MIC_POLL_MS)) {
			ret = -ERESTARTSYS;
			break;
		}
	}

	mutex_unlock(&mic->lock);
	return done ? done : ret;
}

static const struct file_operations pdm_mic_fops = {
	.owner = THIS_MODULE,
	.open = pdm_mic_open,
	.release = pdm_mic_release,
	.read = pdm_mic_read,
};

static const struct snd_pcm_hardware pdm_mic_hardware = {
	.info = SNDRV_PCM_INFO_INTERLEAVED | SNDRV_PCM_INFO_MMAP |
		SNDRV_PCM_INFO_MMAP_VALID | SNDRV_PCM_INFO_BATCH,
	.formats = SNDRV_PCM_FMTBIT_S16_LE,
	.rates = SNDRV_PCM_RATE_KNOT,	/* rate_min and rate_max are set in open */
	.channels_min = 1,
	.channels_max = 1,
	.buffer_bytes_max = 64 * 1024,
	.period_bytes_min = 512,	/* 14 ms, longer than the timer's interval */
	.period_bytes_max = 32 * 1024,
	.periods_min = 2,
	.periods_max = 128,
};

/* Move what is in the FIFO to the ALSA buffer. */
static void pdm_mic_timer(struct timer_list *timer)
{
	struct pdm_mic *mic = from_timer(mic, timer, timer);
	struct snd_pcm_substream *substream = mic->substream;
	struct snd_pcm_runtime *runtime = substream->runtime;
	unsigned long flags;
	__le16 *samples;
	u32 status, n;

	snd_pcm_stream_lock_irqsave(substream, flags);
	if (!snd_pcm_running(substream))
		goto unlock;

	status = readl(mic->base + PDM_MIC_STATUS);
	if (status & PDM_MIC_STATUS_LOST) {
		/* Report an overrun. The program starts the stream again. */
		snd_pcm_stop(substream, SNDRV_PCM_STATE_XRUN);
		goto unlock;
	}

	samples = (__le16 *)runtime->dma_area;
	n = status & PDM_MIC_STATUS_LEVEL;
	mic->pending += n;
	while (n--) {
		samples[mic->pos] = cpu_to_le16(readl(mic->base + PDM_MIC_DATA));
		if (++mic->pos == runtime->buffer_size)
			mic->pos = 0;
	}

	if (mic->pending >= runtime->period_size) {
		mic->pending %= runtime->period_size;
		snd_pcm_period_elapsed_under_stream_lock(substream);
	}

	/* That stops the stream if the program has let the buffer fill up. */
	if (snd_pcm_running(substream))
		mod_timer(timer, jiffies + msecs_to_jiffies(PDM_MIC_POLL_MS));
unlock:
	snd_pcm_stream_unlock_irqrestore(substream, flags);
}

static int pdm_mic_pcm_open(struct snd_pcm_substream *substream)
{
	struct pdm_mic *mic = snd_pcm_substream_chip(substream);
	struct snd_pcm_runtime *runtime = substream->runtime;

	runtime->hw = pdm_mic_hardware;
	runtime->hw.rate_min = readl(mic->base + PDM_MIC_RATE);
	runtime->hw.rate_max = runtime->hw.rate_min;

	if (test_and_set_bit(0, &mic->busy))
		return -EBUSY;
	mic->substream = substream;
	return 0;
}

static int pdm_mic_pcm_close(struct snd_pcm_substream *substream)
{
	struct pdm_mic *mic = snd_pcm_substream_chip(substream);

	clear_bit(0, &mic->busy);
	return 0;
}

static int pdm_mic_pcm_prepare(struct snd_pcm_substream *substream)
{
	struct pdm_mic *mic = snd_pcm_substream_chip(substream);

	mic->pos = 0;
	mic->pending = 0;
	return 0;
}

static int pdm_mic_pcm_trigger(struct snd_pcm_substream *substream, int cmd)
{
	struct pdm_mic *mic = snd_pcm_substream_chip(substream);

	switch (cmd) {
	case SNDRV_PCM_TRIGGER_START:
		writel(PDM_MIC_CTRL_ENABLE, mic->base + PDM_MIC_CTRL);
		mod_timer(&mic->timer, jiffies + msecs_to_jiffies(PDM_MIC_POLL_MS));
		return 0;
	case SNDRV_PCM_TRIGGER_STOP:
		/* Also empties the FIFO. The timer finds the stream stopped. */
		writel(0, mic->base + PDM_MIC_CTRL);
		return 0;
	default:
		return -EINVAL;
	}
}

/* Called before prepare and close, without the stream lock. */
static int pdm_mic_pcm_sync_stop(struct snd_pcm_substream *substream)
{
	struct pdm_mic *mic = snd_pcm_substream_chip(substream);

	timer_delete_sync(&mic->timer);
	return 0;
}

static snd_pcm_uframes_t pdm_mic_pcm_pointer(struct snd_pcm_substream *substream)
{
	struct pdm_mic *mic = snd_pcm_substream_chip(substream);

	return mic->pos;
}

static const struct snd_pcm_ops pdm_mic_pcm_ops = {
	.open = pdm_mic_pcm_open,
	.close = pdm_mic_pcm_close,
	.prepare = pdm_mic_pcm_prepare,
	.trigger = pdm_mic_pcm_trigger,
	.sync_stop = pdm_mic_pcm_sync_stop,
	.pointer = pdm_mic_pcm_pointer,
};

static int pdm_mic_add_card(struct pdm_mic *mic)
{
	struct snd_card *card;
	struct snd_pcm *pcm;
	int ret;

	/*
	 * A negative index is a mask of the allowed ones. Leave out 0, the default
	 * for playback, whichever of the two sound drivers is loaded first.
	 */
	ret = snd_devm_card_new(mic->dev, ~BIT(0), "mic", THIS_MODULE, 0, &card);
	if (ret)
		return ret;

	strscpy(card->driver, "pdm-mic");
	strscpy(card->shortname, "PDM microphone");
	snprintf(card->longname, sizeof(card->longname), "PDM microphone at %s",
		 dev_name(mic->dev));

	ret = snd_pcm_new(card, "PDM microphone", 0, 0, 1, &pcm);
	if (ret)
		return ret;
	pcm->private_data = mic;
	strscpy(pcm->name, "PDM microphone");
	snd_pcm_set_ops(pcm, SNDRV_PCM_STREAM_CAPTURE, &pdm_mic_pcm_ops);
	ret = snd_pcm_set_managed_buffer_all(pcm, SNDRV_DMA_TYPE_VMALLOC, NULL, 0, 0);
	if (ret)
		return ret;

	return snd_card_register(card);
}

static ssize_t rate_show(struct device *dev, struct device_attribute *attr, char *buf)
{
	struct pdm_mic *mic = dev_get_drvdata(dev);

	return sysfs_emit(buf, "%u\n", readl(mic->base + PDM_MIC_RATE));
}
static DEVICE_ATTR_RO(rate);

static struct attribute *pdm_mic_attrs[] = {
	&dev_attr_rate.attr,
	NULL
};
ATTRIBUTE_GROUPS(pdm_mic);

static void pdm_mic_deregister(void *misc)
{
	misc_deregister(misc);
}

static int pdm_mic_probe(struct platform_device *pdev)
{
	struct device *dev = &pdev->dev;
	struct pdm_mic *mic;
	u32 id;
	int ret;

	mic = devm_kzalloc(dev, sizeof(*mic), GFP_KERNEL);
	if (!mic)
		return -ENOMEM;

	mic->base = devm_platform_ioremap_resource(pdev, 0);
	if (IS_ERR(mic->base))
		return PTR_ERR(mic->base);

	id = readl(mic->base + PDM_MIC_ID);
	if (id != PDM_MIC_ID_VALUE)
		return dev_err_probe(dev, -ENODEV, "unexpected ID 0x%08x\n", id);

	mic->dev = dev;
	mutex_init(&mic->lock);
	timer_setup(&mic->timer, pdm_mic_timer, 0);
	platform_set_drvdata(pdev, mic);
	writel(0, mic->base + PDM_MIC_CTRL);

	mic->misc.minor = MISC_DYNAMIC_MINOR;
	mic->misc.name = "mic";
	mic->misc.fops = &pdm_mic_fops;
	mic->misc.parent = dev;
	ret = misc_register(&mic->misc);
	if (ret)
		return dev_err_probe(dev, ret, "cannot create /dev/mic\n");

	ret = devm_add_action_or_reset(dev, pdm_mic_deregister, &mic->misc);
	if (ret)
		return ret;

	return pdm_mic_add_card(mic);
}

static const struct of_device_id pdm_mic_of_match[] = {
	{ .compatible = "custom,pdm-mic-wb" },
	{ }
};
MODULE_DEVICE_TABLE(of, pdm_mic_of_match);

static struct platform_driver pdm_mic_driver = {
	.probe = pdm_mic_probe,
	.driver = {
		.name = "pdm_mic",
		.of_match_table = pdm_mic_of_match,
		.dev_groups = pdm_mic_groups,
		/* An open file keeps the module loaded, but not the device bound. */
		.suppress_bind_attrs = true,
	},
};
module_platform_driver(pdm_mic_driver);

MODULE_DESCRIPTION("Wishbone PDM microphone driver");
MODULE_LICENSE("GPL");
