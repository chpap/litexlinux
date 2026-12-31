################################################################################
#
# pdm-mic
#
################################################################################

PDM_MIC_VERSION = 1.0
PDM_MIC_SITE = $(BR2_EXTERNAL_SEVENSEG_PATH)/../microphone
PDM_MIC_SITE_METHOD = local
PDM_MIC_LICENSE = GPL-2.0

$(eval $(kernel-module))
$(eval $(generic-package))
