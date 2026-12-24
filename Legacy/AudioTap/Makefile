ARCHS = armv7
TARGET = iphone:clang:10.3:10.0
include $(THEOS)/makefiles/common.mk

TWEAK_NAME = ArcRingAudioTap
ArcRingAudioTap_FILES = Tweak.x ../LibcShim.c
ArcRingAudioTap_FRAMEWORKS = Foundation AudioToolbox
ArcRingAudioTap_CFLAGS = -fobjc-arc -Wno-deprecated-module-dot-map -Wno-unused-variable -Wno-error -fno-builtin-memcmp -fno-builtin-bcmp -fno-builtin-strcmp
ArcRingAudioTap_LDFLAGS = -Wl,-ld_classic
include $(THEOS_MAKE_PATH)/tweak.mk
../LibcShim.c_CFLAGS = -fno-builtin -O1
