TARGET := iphone:clang:latest:14.0

include $(THEOS)/makefiles/common.mk

TOOL_NAME = phoneviewd

phoneviewd_FILES = main.m PVServer.m PVScreenCapture.m PVTouchInjector.m PVVideoImporter.m ../common/PVProtocol.m
phoneviewd_CFLAGS = -fobjc-arc
phoneviewd_FRAMEWORKS = Foundation CoreGraphics ImageIO Photos UIKit
phoneviewd_CODESIGN_FLAGS = -S../../PhoneView.entitlements
phoneviewd_INSTALL_PATH = /usr/local/bin

include $(THEOS_MAKE_PATH)/tool.mk
