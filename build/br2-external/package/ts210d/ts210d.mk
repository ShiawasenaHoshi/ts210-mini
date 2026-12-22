################################################################################
# ts210d: board daemon for the QNAP TS-210 PIC (source in this tree)
################################################################################
TS210D_VERSION = 1.0
TS210D_SITE = $(BR2_EXTERNAL_TS210_PATH)/package/ts210d/src
TS210D_SITE_METHOD = local
TS210D_LICENSE = GPL-3.0-or-later

define TS210D_BUILD_CMDS
	$(TARGET_CC) $(TARGET_CFLAGS) -Wall -Wextra -Os -o $(@D)/ts210d $(@D)/ts210d.c $(TARGET_LDFLAGS)
endef

define TS210D_INSTALL_TARGET_CMDS
	$(INSTALL) -D -m 0755 $(@D)/ts210d $(TARGET_DIR)/usr/sbin/ts210d
endef

$(eval $(generic-package))
