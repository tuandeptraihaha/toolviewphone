TARGET := iphone:clang:16.5:14.0

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = PhoneViewSB

PhoneViewSB_FILES = Tweak.x
PhoneViewSB_CFLAGS = -fobjc-arc
PhoneViewSB_FRAMEWORKS = Foundation UIKit CoreGraphics

include $(THEOS_MAKE_PATH)/tweak.mk
