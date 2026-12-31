################################################################################
#
# pdm-mic
#
################################################################################

PDM_MIC_VERSION = 1.0
PDM_MIC_SITE = $(BR2_EXTERNAL_SEVENSEG_PATH)/../microphone
PDM_MIC_SITE_METHOD = local
PDM_MIC_LICENSE = GPL-2.0

# Makes the microphone and the audio output ALSA's default devices.
define PDM_MIC_INSTALL_TARGET_CMDS
	$(INSTALL) -D -m 0644 $(@D)/asound.conf $(TARGET_DIR)/etc/asound.conf
endef

$(eval $(kernel-module))
$(eval $(generic-package))
