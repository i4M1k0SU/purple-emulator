# The add-on for a jailbroken device, as a package. tools/make_addon.sh builds
# the host it carries and then this; `make package` alone wants HOST_APP, a
# device build of the scheme `ios32 JIT` made with IOS32_ADDON=1.
TARGET := iphone:clang:16.5:16.0
ARCHS := arm64
THEOS_PACKAGE_SCHEME := rootless
INSTALL_TARGET_PROCESSES := installd appstored AppStore

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = PurpleAddonInstall PurpleAddonStore PurpleAddonStoreFront

PurpleAddonInstall_FILES = PurpleAddonInstall.x standalone/standalone.m standalone/sign.m
PurpleAddonInstall_CFLAGS = -fobjc-arc -Wno-unused-parameter
PurpleAddonInstall_FRAMEWORKS = Foundation

PurpleAddonStore_FILES = PurpleAddonStore.x store/purchase.m
PurpleAddonStore_CFLAGS = -fobjc-arc
PurpleAddonStore_FRAMEWORKS = Foundation

PurpleAddonStoreFront_FILES = PurpleAddonStoreFront.x store/script.m
PurpleAddonStoreFront_CFLAGS = -fobjc-arc
PurpleAddonStoreFront_FRAMEWORKS = Foundation JavaScriptCore

BUNDLE_NAME = PurpleAddonSettings

PurpleAddonSettings_FILES = settings/PurpleAddonSettingsController.m
PurpleAddonSettings_RESOURCE_DIRS = settings/Resources
PurpleAddonSettings_CFLAGS = -fobjc-arc -Wno-unused-parameter
PurpleAddonSettings_FRAMEWORKS = UIKit CoreHaptics
PurpleAddonSettings_PRIVATE_FRAMEWORKS = Preferences
PurpleAddonSettings_INSTALL_PATH = /Library/PreferenceBundles

include $(THEOS_MAKE_PATH)/tweak.mk
include $(THEOS_MAKE_PATH)/bundle.mk

# Purple Emulator's icon, which settings/icon.swift makes the page's of.
ICON := ../ios32/Assets.xcassets/AppIcon.appiconset/purple-1024.png
SETTINGS_BUNDLE = $(THEOS_STAGING_DIR)$(PurpleAddonSettings_INSTALL_PATH)/PurpleAddonSettings.bundle

HOST_APP ?= ../build/addon/derived/Build/Products/Release-JIT-iphoneos/ios32.app

internal-stage::
	@test -d "$(HOST_APP)" || { echo "no host at $(HOST_APP): run tools/make_addon.sh" >&2; exit 1; }
	$(ECHO_NOTHING)mkdir -p $(THEOS_STAGING_DIR)/Library/PurpleAddon$(ECHO_END)
	$(ECHO_NOTHING)rsync -a --delete "$(HOST_APP)" $(THEOS_STAGING_DIR)/Library/PurpleAddon/$(ECHO_END)
	$(ECHO_NOTHING)mkdir -p $(SETTINGS_BUNDLE)$(ECHO_END)
	$(ECHO_NOTHING)env -u SDKROOT xcrun --sdk macosx swift settings/icon.swift $(ICON) $(SETTINGS_BUNDLE)$(ECHO_END)
