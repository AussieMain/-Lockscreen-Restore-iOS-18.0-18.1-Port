export THEOS_PACKAGE_SCHEME = rootless
TARGET := iphone:clang:latest:15.0
ARCHS = arm64 arm64e
INSTALL_TARGET_PROCESSES = SpringBoard Preferences

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = LSRPort
LSRPort_FILES = Tweak.x
LSRPort_CFLAGS = -fobjc-arc -Wno-deprecated-declarations -Wno-unused-variable
LSRPort_FRAMEWORKS = UIKit Foundation AVFoundation

include $(THEOS_MAKE_PATH)/tweak.mk
