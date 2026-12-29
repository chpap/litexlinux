// SPDX-License-Identifier: GPL-2.0
/*
 * Driver for the sevenseg_wb 7-segment display core (../rtl/sevenseg_wb.v).
 *
 * The hardware takes raw segment patterns. The character font is here.
 *
 * sysfs files, in /sys/bus/platform/devices/<address>.sevenseg/:
 *   text        ASCII, right-aligned. A '.' lights the point of the digit before it.
 *   brightness  0 (dark) to 255
 *   enable      0 or 1
 */

#include <linux/bits.h>
#include <linux/ctype.h>
#include <linux/device.h>
#include <linux/err.h>
#include <linux/io.h>
#include <linux/kstrtox.h>
#include <linux/map_to_7segment.h>
#include <linux/mod_devicetable.h>
#include <linux/module.h>
#include <linux/mutex.h>
#include <linux/platform_device.h>
#include <linux/property.h>
#include <linux/string.h>
#include <linux/sysfs.h>

#define SEVENSEG_ID		0x00
#define SEVENSEG_CTRL		0x04
#define SEVENSEG_DIGITS_LO	0x08
#define SEVENSEG_DIGITS_HI	0x0c

#define SEVENSEG_ID_VALUE	0x53534701	/* "SSG", version 1 */

#define SEVENSEG_CTRL_ENABLE	BIT(0)
#define SEVENSEG_CTRL_BRIGHT(x)	((u32)(x) << 8)

#define SEVENSEG_DP		BIT(7)
#define SEVENSEG_MAX_DIGITS	8

struct sevenseg {
	void __iomem *base;
	struct mutex lock;	/* protects the fields below and the registers */
	u32 num_digits;
	bool enable;
	u8 brightness;
	char text[2 * SEVENSEG_MAX_DIGITS + 1];	/* every digit may have a point */
};

static const SEG7_DEFAULT_MAP(sevenseg_font);

static void sevenseg_write_ctrl(struct sevenseg *priv)
{
	writel(SEVENSEG_CTRL_BRIGHT(priv->brightness) |
	       (priv->enable ? SEVENSEG_CTRL_ENABLE : 0),
	       priv->base + SEVENSEG_CTRL);
}

/* Convert text to segments, one byte per digit, with the last digit in byte 0. */
static int sevenseg_encode(const char *text, size_t len, u32 num_digits, u64 *segments)
{
	bool can_take_point = false;
	unsigned int used = 0;
	u64 out = 0;
	size_t i;

	for (i = 0; i < len; i++) {
		unsigned char c = text[i];

		if (!isascii(c) || !isprint(c))
			return -EINVAL;

		if (c == '.' && can_take_point) {
			out |= SEVENSEG_DP;
			can_take_point = false;
			continue;
		}

		if (++used > num_digits)
			return -EINVAL;

		out <<= 8;
		out |= c == '.' ? SEVENSEG_DP : sevenseg_font.table[c];
		can_take_point = c != '.';
	}

	*segments = out;
	return 0;
}

static ssize_t text_show(struct device *dev, struct device_attribute *attr, char *buf)
{
	struct sevenseg *priv = dev_get_drvdata(dev);
	ssize_t ret;

	mutex_lock(&priv->lock);
	ret = sysfs_emit(buf, "%s\n", priv->text);
	mutex_unlock(&priv->lock);

	return ret;
}

static ssize_t text_store(struct device *dev, struct device_attribute *attr,
			  const char *buf, size_t count)
{
	struct sevenseg *priv = dev_get_drvdata(dev);
	size_t len = count;
	u64 segments;
	int ret;

	if (len && buf[len - 1] == '\n')
		len--;

	/* Bounded by the digit count, so the text always fits in priv->text. */
	ret = sevenseg_encode(buf, len, priv->num_digits, &segments);
	if (ret)
		return ret;

	mutex_lock(&priv->lock);
	memcpy(priv->text, buf, len);
	priv->text[len] = '\0';
	writel(lower_32_bits(segments), priv->base + SEVENSEG_DIGITS_LO);
	writel(upper_32_bits(segments), priv->base + SEVENSEG_DIGITS_HI);
	mutex_unlock(&priv->lock);

	return count;
}
static DEVICE_ATTR_RW(text);

static ssize_t brightness_show(struct device *dev, struct device_attribute *attr, char *buf)
{
	struct sevenseg *priv = dev_get_drvdata(dev);

	return sysfs_emit(buf, "%u\n", READ_ONCE(priv->brightness));
}

static ssize_t brightness_store(struct device *dev, struct device_attribute *attr,
				const char *buf, size_t count)
{
	struct sevenseg *priv = dev_get_drvdata(dev);
	u8 brightness;
	int ret;

	ret = kstrtou8(buf, 0, &brightness);
	if (ret)
		return ret;

	mutex_lock(&priv->lock);
	WRITE_ONCE(priv->brightness, brightness);
	sevenseg_write_ctrl(priv);
	mutex_unlock(&priv->lock);

	return count;
}
static DEVICE_ATTR_RW(brightness);

static ssize_t enable_show(struct device *dev, struct device_attribute *attr, char *buf)
{
	struct sevenseg *priv = dev_get_drvdata(dev);

	return sysfs_emit(buf, "%u\n", READ_ONCE(priv->enable));
}

static ssize_t enable_store(struct device *dev, struct device_attribute *attr,
			    const char *buf, size_t count)
{
	struct sevenseg *priv = dev_get_drvdata(dev);
	bool enable;
	int ret;

	ret = kstrtobool(buf, &enable);
	if (ret)
		return ret;

	mutex_lock(&priv->lock);
	WRITE_ONCE(priv->enable, enable);
	sevenseg_write_ctrl(priv);
	mutex_unlock(&priv->lock);

	return count;
}
static DEVICE_ATTR_RW(enable);

static struct attribute *sevenseg_attrs[] = {
	&dev_attr_text.attr,
	&dev_attr_brightness.attr,
	&dev_attr_enable.attr,
	NULL
};
ATTRIBUTE_GROUPS(sevenseg);

static void sevenseg_off(void *data)
{
	struct sevenseg *priv = data;

	writel(0, priv->base + SEVENSEG_CTRL);
}

static int sevenseg_probe(struct platform_device *pdev)
{
	struct device *dev = &pdev->dev;
	struct sevenseg *priv;
	u32 id;
	int ret;

	priv = devm_kzalloc(dev, sizeof(*priv), GFP_KERNEL);
	if (!priv)
		return -ENOMEM;

	priv->base = devm_platform_ioremap_resource(pdev, 0);
	if (IS_ERR(priv->base))
		return PTR_ERR(priv->base);

	id = readl(priv->base + SEVENSEG_ID);
	if (id != SEVENSEG_ID_VALUE)
		return dev_err_probe(dev, -ENODEV, "unexpected ID 0x%08x\n", id);

	priv->num_digits = SEVENSEG_MAX_DIGITS;
	device_property_read_u32(dev, "num-digits", &priv->num_digits);
	if (!priv->num_digits || priv->num_digits > SEVENSEG_MAX_DIGITS)
		return dev_err_probe(dev, -EINVAL, "num-digits must be 1 to %u\n",
				     SEVENSEG_MAX_DIGITS);

	mutex_init(&priv->lock);
	platform_set_drvdata(pdev, priv);

	/* Start blank and lit, so that writing text is enough to see it. */
	priv->enable = true;
	priv->brightness = 255;
	writel(0, priv->base + SEVENSEG_DIGITS_LO);
	writel(0, priv->base + SEVENSEG_DIGITS_HI);
	sevenseg_write_ctrl(priv);

	ret = devm_add_action_or_reset(dev, sevenseg_off, priv);
	if (ret)
		return ret;

	dev_info(dev, "%u-digit 7-segment display\n", priv->num_digits);
	return 0;
}

static const struct of_device_id sevenseg_of_match[] = {
	{ .compatible = "custom,sevenseg-wb" },
	{ }
};
MODULE_DEVICE_TABLE(of, sevenseg_of_match);

static struct platform_driver sevenseg_driver = {
	.probe = sevenseg_probe,
	.driver = {
		.name = "sevenseg",
		.of_match_table = sevenseg_of_match,
		.dev_groups = sevenseg_groups,
	},
};
module_platform_driver(sevenseg_driver);

MODULE_DESCRIPTION("Wishbone 7-segment display driver");
MODULE_LICENSE("GPL");
