################################################################################
#
# sevenseg-clock
#
################################################################################

SEVENSEG_CLOCK_VERSION = 1.0
SEVENSEG_CLOCK_SITE = $(BR2_EXTERNAL_SEVENSEG_PATH)/../clock
SEVENSEG_CLOCK_SITE_METHOD = local
SEVENSEG_CLOCK_LICENSE = GPL-2.0

define SEVENSEG_CLOCK_BUILD_CMDS
	$(TARGET_CC) $(TARGET_CFLAGS) $(TARGET_LDFLAGS) -Wall -Wextra \
		-o $(@D)/sevenseg-clock $(@D)/sevenseg-clock.c
endef

define SEVENSEG_CLOCK_INSTALL_TARGET_CMDS
	$(INSTALL) -D -m 0755 $(@D)/sevenseg-clock $(TARGET_DIR)/usr/bin/sevenseg-clock
endef

$(eval $(generic-package))
