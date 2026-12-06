export THEOS_PACKAGE_SCHEME ?= rootless
export TARGET := iphone:clang:16.5:14.0
export ARCHS := arm64 arm64e

include $(THEOS)/makefiles/common.mk

SUBPROJECTS += src/daemon src/tweak src/app

include $(THEOS_MAKE_PATH)/aggregate.mk

before-package::
	@for p in "$(THEOS_STAGING_DIR)/Library/LaunchDaemons/com.phoneview.daemon.plist" "$(THEOS_STAGING_DIR)/var/jb/Library/LaunchDaemons/com.phoneview.daemon.plist"; do \
		if [ "$(THEOS_PACKAGE_SCHEME)" = "rootless" ] && [ -f "$$p" ]; then \
			sed -i.bak 's|/usr/local/bin/phoneviewd|/var/jb/usr/local/bin/phoneviewd|g' "$$p" && rm -f "$$p.bak"; \
		fi; \
	done
	@chmod 0755 $(THEOS_STAGING_DIR)/DEBIAN/postinst $(THEOS_STAGING_DIR)/DEBIAN/prerm 2>/dev/null || true
