// SPDX-License-Identifier: GPL-2.0
/*
 * Driver for the pdm_mic_wb microphone core (../rtl/pdm_mic_wb.v).
 *
 * /dev/mic gives signed 16-bit little-endian mono samples. The microphone runs
 * while the file is open, and only one program can open it at a time. The
 * sample rate is in /sys/bus/platform/devices/<address>.microphone/rate.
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
#include <linux/uaccess.h>

#define PDM_MIC_ID		0x00
#define PDM_MIC_CTRL		0x04
#define PDM_MIC_RATE		0x08
#define PDM_MIC_STATUS		0x0c
#define PDM_MIC_DATA		0x10

#define PDM_MIC_ID_VALUE	0x50444d01	/* "PDM", version 1 */
#define PDM_MIC_CTRL_ENABLE	BIT(0)
#define PDM_MIC_STATUS_LOST	BIT(31)
#define PDM_MIC_DATA_VALID	BIT(31)

/* The FIFO holds 1024 samples, 56 ms at 18.3 kHz. */
#define PDM_MIC_POLL_MS		10

struct pdm_mic {
	void __iomem *base;
	struct device *dev;
	struct miscdevice misc;
	struct mutex lock;	/* one reader at a time */
	unsigned long busy;	/* bit 0: the file is open */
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
	platform_set_drvdata(pdev, mic);
	writel(0, mic->base + PDM_MIC_CTRL);

	mic->misc.minor = MISC_DYNAMIC_MINOR;
	mic->misc.name = "mic";
	mic->misc.fops = &pdm_mic_fops;
	mic->misc.parent = dev;
	ret = misc_register(&mic->misc);
	if (ret)
		return dev_err_probe(dev, ret, "cannot create /dev/mic\n");

	return devm_add_action_or_reset(dev, pdm_mic_deregister, &mic->misc);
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
