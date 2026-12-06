THEOS_PACKAGE_SCHEME ?= rootless
TARGET := iphone:clang:latest:14.0
ARCHS := arm64 arm64e

include $(THEOS)/makefiles/common.mk

SUBPROJECTS += src/daemon src/tweak src/app

include $(THEOS_MAKE_PATH)/aggregate.mk

after-stage::
	@PLIST="$(THEOS_STAGING_DIR)$(THEOS_PACKAGE_INSTALL_PREFIX)/Library/LaunchDaemons/com.phoneview.daemon.plist"; \
	if [ "$(THEOS_PACKAGE_SCHEME)" = "rootless" ] && [ -f "$$PLIST" ]; then \
		sed -i.bak 's|/usr/local/bin/phoneviewd|/var/jb/usr/local/bin/phoneviewd|g' "$$PLIST" && rm -f "$$PLIST.bak"; \
	fi
	@chmod 0755 $(THEOS_STAGING_DIR)/DEBIAN/postinst $(THEOS_STAGING_DIR)/DEBIAN/prerm 2>/dev/null || true
