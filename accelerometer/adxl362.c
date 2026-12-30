// SPDX-License-Identifier: GPL-2.0
/*
 * Analog Devices ADXL362 3-axis accelerometer, SPI.
 *
 * The kernel's adxl367 driver does not fit this chip. It accepts the ADXL362,
 * because it only checks the vendor ID, but the data registers have their bytes
 * in the opposite order and 12 bits instead of 14, so it reports wrong values.
 */

#include <linux/bits.h>
#include <linux/delay.h>
#include <linux/iio/iio.h>
#include <linux/mod_devicetable.h>
#include <linux/module.h>
#include <linux/spi/spi.h>
#include <linux/unaligned.h>

#define ADXL362_CMD_WRITE	0x0A
#define ADXL362_CMD_READ	0x0B

#define ADXL362_REG_DEVID_AD	0x00	/* Followed by DEVID_MST and PARTID. */
#define ADXL362_REG_XDATA_L	0x0E	/* Followed by X high, then Y and Z. */
#define ADXL362_REG_SOFT_RESET	0x1F
#define ADXL362_REG_FILTER_CTL	0x2C
#define ADXL362_REG_POWER_CTL	0x2D

#define ADXL362_RESET_KEY	0x52
#define ADXL362_FILTER_2G_100HZ	0x13	/* +-2 g, 100 samples/s, half bandwidth. */
#define ADXL362_POWER_STANDBY	0x00
#define ADXL362_POWER_MEASURE	0x02

/* 1 mg per LSB in the +-2 g range, in nano m/s^2. */
#define ADXL362_SCALE_NANO	9806650

static int adxl362_read(struct spi_device *spi, u8 reg, void *buf, size_t len)
{
	u8 cmd[] = { ADXL362_CMD_READ, reg };

	return spi_write_then_read(spi, cmd, sizeof(cmd), buf, len);
}

static int adxl362_write(struct spi_device *spi, u8 reg, u8 val)
{
	u8 cmd[] = { ADXL362_CMD_WRITE, reg, val };

	return spi_write_then_read(spi, cmd, sizeof(cmd), NULL, 0);
}

static int adxl362_read_raw(struct iio_dev *indio_dev,
			    struct iio_chan_spec const *chan,
			    int *val, int *val2, long mask)
{
	struct spi_device *spi = *(struct spi_device **)iio_priv(indio_dev);
	u8 buf[2];
	int ret;

	switch (mask) {
	case IIO_CHAN_INFO_RAW:
		ret = adxl362_read(spi, chan->address, buf, sizeof(buf));
		if (ret)
			return ret;
		/* The chip repeats the sign in the top 4 bits. */
		*val = sign_extend32(get_unaligned_le16(buf), 11);
		return IIO_VAL_INT;
	case IIO_CHAN_INFO_SCALE:
		*val = 0;
		*val2 = ADXL362_SCALE_NANO;
		return IIO_VAL_INT_PLUS_NANO;
	default:
		return -EINVAL;
	}
}

static const struct iio_info adxl362_info = {
	.read_raw = adxl362_read_raw,
};

#define ADXL362_CHANNEL(axis, index) {					\
	.type = IIO_ACCEL,						\
	.modified = 1,							\
	.channel2 = IIO_MOD_##axis,					\
	.address = ADXL362_REG_XDATA_L + 2 * (index),			\
	.info_mask_separate = BIT(IIO_CHAN_INFO_RAW),			\
	.info_mask_shared_by_type = BIT(IIO_CHAN_INFO_SCALE),		\
}

static const struct iio_chan_spec adxl362_channels[] = {
	ADXL362_CHANNEL(X, 0),
	ADXL362_CHANNEL(Y, 1),
	ADXL362_CHANNEL(Z, 2),
};

static void adxl362_standby(void *spi)
{
	adxl362_write(spi, ADXL362_REG_POWER_CTL, ADXL362_POWER_STANDBY);
}

static int adxl362_probe(struct spi_device *spi)
{
	struct device *dev = &spi->dev;
	struct iio_dev *indio_dev;
	u8 id[3];
	int ret;

	indio_dev = devm_iio_device_alloc(dev, sizeof(spi));
	if (!indio_dev)
		return -ENOMEM;
	*(struct spi_device **)iio_priv(indio_dev) = spi;

	ret = adxl362_write(spi, ADXL362_REG_SOFT_RESET, ADXL362_RESET_KEY);
	if (ret)
		return dev_err_probe(dev, ret, "reset failed\n");
	usleep_range(1000, 2000);	/* The chip needs 0.5 ms. */

	ret = adxl362_read(spi, ADXL362_REG_DEVID_AD, id, sizeof(id));
	if (ret)
		return dev_err_probe(dev, ret, "cannot read the ID\n");
	if (id[0] != 0xAD || id[1] != 0x1D || id[2] != 0xF2)
		return dev_err_probe(dev, -ENODEV,
				     "ID is %3ph, expected ad 1d f2\n", id);

	ret = adxl362_write(spi, ADXL362_REG_FILTER_CTL, ADXL362_FILTER_2G_100HZ);
	if (ret)
		return ret;
	ret = adxl362_write(spi, ADXL362_REG_POWER_CTL, ADXL362_POWER_MEASURE);
	if (ret)
		return ret;
	ret = devm_add_action_or_reset(dev, adxl362_standby, spi);
	if (ret)
		return ret;

	indio_dev->name = "adxl362";
	indio_dev->info = &adxl362_info;
	indio_dev->modes = INDIO_DIRECT_MODE;
	indio_dev->channels = adxl362_channels;
	indio_dev->num_channels = ARRAY_SIZE(adxl362_channels);

	return devm_iio_device_register(dev, indio_dev);
}

static const struct of_device_id adxl362_of_match[] = {
	{ .compatible = "adi,adxl362" },
	{ }
};
MODULE_DEVICE_TABLE(of, adxl362_of_match);

static const struct spi_device_id adxl362_id[] = {
	{ "adxl362" },
	{ }
};
MODULE_DEVICE_TABLE(spi, adxl362_id);

static struct spi_driver adxl362_driver = {
	.driver = {
		.name = "adxl362",
		.of_match_table = adxl362_of_match,
	},
	.probe = adxl362_probe,
	.id_table = adxl362_id,
};
module_spi_driver(adxl362_driver);

MODULE_DESCRIPTION("Analog Devices ADXL362 accelerometer driver");
MODULE_LICENSE("GPL");
