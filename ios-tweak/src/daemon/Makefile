TARGET := iphone:clang:16.5:14.0

include $(THEOS)/makefiles/common.mk

TOOL_NAME = phoneviewd

phoneviewd_FILES = main.m PVServer.m PVScreenCapture.m PVTouchInjector.m PVVideoImporter.m PVClipboardSync.m
phoneviewd_CFLAGS = -fobjc-arc
phoneviewd_FRAMEWORKS = Foundation CoreGraphics CoreImage CoreVideo IOSurface QuartzCore ImageIO Photos UIKit
phoneviewd_CODESIGN_FLAGS = -S$(abspath ../../PhoneView.entitlements)
phoneviewd_INSTALL_PATH = /usr/local/bin

include $(THEOS_MAKE_PATH)/tool.mk
