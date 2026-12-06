TARGET := iphone:clang:latest:14.0

include $(THEOS)/makefiles/common.mk

APPLICATION_NAME = PhoneView

PhoneView_FILES = main.m AppDelegate.m ViewController.m
PhoneView_FRAMEWORKS = UIKit Foundation Photos AVKit AVFoundation
PhoneView_CFLAGS = -fobjc-arc
PhoneView_CODESIGN_FLAGS = -S../../PhoneView.entitlements

include $(THEOS_MAKE_PATH)/application.mk
