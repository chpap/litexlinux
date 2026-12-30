################################################################################
#
# adxl362
#
################################################################################

ADXL362_VERSION = 1.0
ADXL362_SITE = $(BR2_EXTERNAL_SEVENSEG_PATH)/../accelerometer
ADXL362_SITE_METHOD = local
ADXL362_LICENSE = GPL-2.0

# The linux-on-litex kernel config leaves the sensor framework out.
define ADXL362_LINUX_CONFIG_FIXUPS
	$(call KCONFIG_ENABLE_OPT,CONFIG_IIO)
endef

$(eval $(kernel-module))
$(eval $(generic-package))
