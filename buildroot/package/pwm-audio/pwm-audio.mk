################################################################################
#
# pwm-audio
#
################################################################################

PWM_AUDIO_VERSION = 1.0
PWM_AUDIO_SITE = $(BR2_EXTERNAL_SEVENSEG_PATH)/../audio
PWM_AUDIO_SITE_METHOD = local
PWM_AUDIO_LICENSE = GPL-2.0

$(eval $(kernel-module))
$(eval $(generic-package))
