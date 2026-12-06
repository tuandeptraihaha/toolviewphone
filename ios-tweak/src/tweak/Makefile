TARGET := iphone:clang:latest:14.0

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = PhoneViewSB

PhoneViewSB_FILES = Tweak.x ../common/PVProtocol.m
PhoneViewSB_CFLAGS = -fobjc-arc
PhoneViewSB_FRAMEWORKS = Foundation UIKit CoreGraphics

include $(THEOS_MAKE_PATH)/tweak.mk
