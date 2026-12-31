################################################################################
#
# vu-meter
#
################################################################################

VU_METER_VERSION = 1.0
VU_METER_SITE = $(BR2_EXTERNAL_SEVENSEG_PATH)/../vu-meter
VU_METER_SITE_METHOD = local
VU_METER_LICENSE = GPL-2.0

define VU_METER_BUILD_CMDS
	$(TARGET_CC) $(TARGET_CFLAGS) $(TARGET_LDFLAGS) -Wall -Wextra \
		-o $(@D)/vu-meter $(@D)/vu-meter.c
endef

define VU_METER_INSTALL_TARGET_CMDS
	$(INSTALL) -D -m 0755 $(@D)/vu-meter $(TARGET_DIR)/usr/bin/vu-meter
endef

$(eval $(generic-package))
