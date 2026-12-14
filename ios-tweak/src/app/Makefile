TARGET := iphone:clang:16.5:14.0

include $(THEOS)/makefiles/common.mk

APPLICATION_NAME = PhoneView

PhoneView_FILES = main.m AppDelegate.m ViewController.m PVAppServer.m
PhoneView_FRAMEWORKS = UIKit Foundation Photos AVKit AVFoundation ReplayKit
PhoneView_CFLAGS = -fobjc-arc
PhoneView_CODESIGN_FLAGS = -S$(abspath ../../PhoneView.entitlements)

include $(THEOS_MAKE_PATH)/application.mk
