ARCHS = armv7
TARGET = iphone:clang:10.3:10.0
include $(THEOS)/makefiles/common.mk

TOOL_NAME = arcring-audiorestart arcring-keeper
arcring-audiorestart_FILES = main.c ../LibcShim.c
arcring-audiorestart_CFLAGS = -Wno-error -fno-builtin-memcmp -fno-builtin-bcmp -fno-builtin-strcmp
arcring-audiorestart_LDFLAGS = -Wl,-ld_classic
arcring-audiorestart_INSTALL_PATH = /usr/libexec
arcring-audiorestart_CODESIGN_FLAGS = -Shelper-ent.plist
arcring-keeper_FILES = keeper.c ../LibcShim.c
arcring-keeper_FRAMEWORKS = CoreFoundation
arcring-keeper_CFLAGS = -Wno-error -fno-builtin-memcmp -fno-builtin-bcmp -fno-builtin-strcmp
arcring-keeper_LDFLAGS = -Wl,-ld_classic
arcring-keeper_INSTALL_PATH = /usr/libexec
arcring-keeper_CODESIGN_FLAGS = -Skeeper-ent.plist
include $(THEOS_MAKE_PATH)/tool.mk
../LibcShim.c_CFLAGS = -fno-builtin -O1
