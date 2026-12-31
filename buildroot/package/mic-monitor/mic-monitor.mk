################################################################################
#
# mic-monitor
#
################################################################################

MIC_MONITOR_VERSION = 1.0
MIC_MONITOR_SITE = $(BR2_EXTERNAL_SEVENSEG_PATH)/../mic-monitor
MIC_MONITOR_SITE_METHOD = local
MIC_MONITOR_LICENSE = GPL-2.0
MIC_MONITOR_DEPENDENCIES = alsa-lib

define MIC_MONITOR_BUILD_CMDS
	$(TARGET_CXX) $(TARGET_CXXFLAGS) $(TARGET_LDFLAGS) -std=c++17 -Wall -Wextra \
		-o $(@D)/mic-monitor $(@D)/mic-monitor.cpp -lasound
endef

define MIC_MONITOR_INSTALL_TARGET_CMDS
	$(INSTALL) -D -m 0755 $(@D)/mic-monitor $(TARGET_DIR)/usr/bin/mic-monitor
	$(if $(BR2_PACKAGE_PYTHON_ALSAAUDIO),\
		$(INSTALL) -D -m 0755 $(@D)/mic-monitor.py $(TARGET_DIR)/usr/bin/mic-monitor.py)
endef

$(eval $(generic-package))
