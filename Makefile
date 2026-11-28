TARGET := iphone:clang:16.5:16.0
INSTALL_TARGET_PROCESSES = mediaserverd cameracaptured

SUBPROJECTS = hook daemon app

include $(THEOS)/makefiles/common.mk
include $(THEOS_MAKE_PATH)/aggregate.mk

# Stage LaunchDaemon at scheme-neutral root inside $(THEOS_STAGING_DIR);
# Theos deb.mk automatically moves top-level dirs into var/jb/ on rootless
# and leaves them root-relative on roothide. ProgramArguments uses the exact
# scheme prefix ("/usr/libexec/vcamd" on roothide, "/var/jb/usr/libexec/vcamd" on rootless).
after-stage::
	mkdir -p "$(THEOS_STAGING_DIR)/Library/LaunchDaemons"
	sed "s|/usr/libexec/vcamd|$(THEOS_PACKAGE_INSTALL_PREFIX)/usr/libexec/vcamd|g" \
		daemon/com.tinysweet.vcamd.plist \
		> "$(THEOS_STAGING_DIR)/Library/LaunchDaemons/com.tinysweet.vcamd.plist"
	chmod 0644 "$(THEOS_STAGING_DIR)/Library/LaunchDaemons/com.tinysweet.vcamd.plist"

# deb.mk copies layout/DEBIAN during before-package::; enforce 0755 right after.
before-package::
	chmod 0755 "$(THEOS_STAGING_DIR)/DEBIAN/postinst" \
		"$(THEOS_STAGING_DIR)/DEBIAN/prerm" \
		"$(THEOS_STAGING_DIR)/DEBIAN/postrm"
