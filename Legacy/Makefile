ARCHS = armv7
TARGET = iphone:clang:10.3:10.0
include $(THEOS)/makefiles/common.mk

APPLICATION_NAME = ArcRingLegacy
ArcRingLegacy_FILES = main.m WiFiRelay.m CallBannerRadio.m SIMBridge.m AudioRelay.m TCPLink.m WakeBeacon.m SIMData.m LibcShim.c
ArcRingLegacy_FRAMEWORKS = UIKit CoreBluetooth CallKit CoreFoundation MultipeerConnectivity Security Contacts MessageUI AVFoundation CoreLocation CoreTelephony
ArcRingLegacy_CFLAGS = -fobjc-arc -Wno-deprecated-module-dot-map -Wno-error -fno-builtin-memcmp -fno-builtin-bcmp -fno-builtin-strcmp
ArcRingLegacy_LDFLAGS = -Wl,-ld_classic
ArcRingLegacy_LIBRARIES = sqlite3
ArcRingLegacy_CODESIGN_FLAGS = -Sent.plist
include $(THEOS_MAKE_PATH)/application.mk
SUBPROJECTS += AudioTap AudioHelper
include $(THEOS_MAKE_PATH)/aggregate.mk

# the package tool refuses scripts that are not executable (a checkout from Windows loses that)
before-package::
	chmod 0755 $(THEOS_STAGING_DIR)/DEBIAN/postinst $(THEOS_STAGING_DIR)/DEBIAN/prerm

after-install::
	install.exec "killall -9 mediaserverd || true"

LibcShim.c_CFLAGS = -fno-builtin -O1
