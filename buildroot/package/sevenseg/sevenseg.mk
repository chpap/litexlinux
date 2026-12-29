################################################################################
#
# sevenseg
#
################################################################################

SEVENSEG_VERSION = 1.0
SEVENSEG_SITE = $(BR2_EXTERNAL_SEVENSEG_PATH)/../driver
SEVENSEG_SITE_METHOD = local
SEVENSEG_LICENSE = GPL-2.0

# The linux-on-litex kernel config leaves unloading out, and rmmod needs it.
define SEVENSEG_LINUX_CONFIG_FIXUPS
	$(call KCONFIG_ENABLE_OPT,CONFIG_MODULE_UNLOAD)
endef

# S11modules, from Buildroot's initscripts package, loads what is listed here.
define SEVENSEG_INSTALL_TARGET_CMDS
	mkdir -p $(TARGET_DIR)/etc/modules-load.d
	echo sevenseg > $(TARGET_DIR)/etc/modules-load.d/sevenseg.conf
endef

$(eval $(kernel-module))
$(eval $(generic-package))
