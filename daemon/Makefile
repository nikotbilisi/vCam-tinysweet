TARGET := iphone:clang:16.5:16.0

include $(THEOS)/makefiles/common.mk

TOOL_NAME = vcamd

vcamd_FILES = vcamd.m
vcamd_CFLAGS = -fobjc-arc -I../include
vcamd_INSTALL_PATH = /usr/libexec
vcamd_CODESIGN_FLAGS = -Sentitlements.plist
# Strictly NO CoreImage / OpenGLES / Metal: pure CPU CoreGraphics + ImageIO + AVFoundation
vcamd_FRAMEWORKS = Foundation AVFoundation CoreGraphics CoreMedia CoreVideo ImageIO

include $(THEOS_MAKE_PATH)/tool.mk
