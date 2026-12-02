TARGET := iphone:clang:16.5:16.0

include $(THEOS)/makefiles/common.mk

TOOL_NAME = vcamd

vcamd_FILES = vcamd.m
vcamd_CFLAGS = -fobjc-arc -I../include
vcamd_INSTALL_PATH = /usr/libexec
vcamd_CODESIGN_FLAGS = -Sentitlements.plist
# Strictly zero-codec headless daemon: NO CoreImage / AVFoundation / VideoToolbox / ImageIO / OpenGLES / UIKit
vcamd_FRAMEWORKS = Foundation Accelerate

include $(THEOS_MAKE_PATH)/tool.mk
