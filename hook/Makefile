TARGET := iphone:clang:16.5:16.0

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = vcam

vcam_FILES = Tweak.x
vcam_CFLAGS = -fobjc-arc -I../include
vcam_FRAMEWORKS = Foundation CoreFoundation CoreMedia CoreVideo Accelerate

include $(THEOS_MAKE_PATH)/tweak.mk
