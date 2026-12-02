TARGET := iphone:clang:16.5:16.0

include $(THEOS)/makefiles/common.mk

APPLICATION_NAME = VCam

VCam_FILES = main.m
VCam_CFLAGS = -fobjc-arc -I../include
VCam_CODESIGN_FLAGS = -Sentitlements.plist
VCam_FRAMEWORKS = Foundation UIKit CoreGraphics AVFoundation CoreMedia CoreVideo PhotosUI UniformTypeIdentifiers

include $(THEOS_MAKE_PATH)/application.mk
