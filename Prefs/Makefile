TARGET := iphone:clang:latest:15.0
ARCHS = arm64 arm64e

include $(THEOS)/makefiles/common.mk

BUNDLE_NAME = FBSaverPrefs
FBSaverPrefs_FILES = FBSRootListController.m
FBSaverPrefs_FRAMEWORKS = UIKit
FBSaverPrefs_PRIVATE_FRAMEWORKS = Preferences
FBSaverPrefs_INSTALL_PATH = /Library/PreferenceBundles
FBSaverPrefs_CFLAGS = -fobjc-arc

include $(THEOS_MAKE_PATH)/bundle.mk
