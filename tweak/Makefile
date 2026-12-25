# The add-on for a jailbroken device, as a package. tools/make_addon.sh builds
# the host it carries and then this; `make package` alone wants HOST_APP, a
# device build of the scheme `ios32 JIT` made as that script makes it.
TARGET := iphone:clang:16.5:16.0
ARCHS := arm64 arm64e
THEOS_PACKAGE_SCHEME := rootless
INSTALL_TARGET_PROCESSES := installd appstored AppStore

# The package has the version of the Purple Emulator in it, which the project
# gives (MARKETING_VERSION): `control` says none.
HOST_APP ?= ../build/addon/derived/Build/Products/Release-JIT-iphoneos/ios32.app
PACKAGE_VERSION := $(if $(wildcard $(HOST_APP)/Info.plist),$(shell plutil \
	-extract CFBundleShortVersionString raw -o - "$(HOST_APP)/Info.plist"))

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

# The program in every standalone app, and the one that brings those that are
# installed up to this package (layout/DEBIAN/postinst).
TOOL_NAME = standalone-start purple-addon-standalone

standalone-start_ARCHS = arm64
standalone-start_FILES = standalone/start.m
standalone-start_CFLAGS = -fobjc-arc
standalone-start_FRAMEWORKS = Foundation UIKit
standalone-start_INSTALL_PATH = /Library/PurpleAddon/ios32.app

purple-addon-standalone_ARCHS = arm64
purple-addon-standalone_FILES = standalone/main.m standalone/standalone.m standalone/sign.m
purple-addon-standalone_CFLAGS = -fobjc-arc -Wno-unused-parameter
purple-addon-standalone_FRAMEWORKS = Foundation
purple-addon-standalone_CODESIGN_FLAGS = -Sstandalone/refresh.entitlements
purple-addon-standalone_INSTALL_PATH = /usr/libexec

include $(THEOS_MAKE_PATH)/tweak.mk
include $(THEOS_MAKE_PATH)/tool.mk

# The page in the Settings app: the launcher's own settings, compiled in with
# what is the add-on's. Not by Theos's rules but by Xcode's compiler over its own
# SDK, because it cannot read the SwiftUI of the older one the rest is built
# with. The Settings app's framework is in that one alone, and is named by its
# file: with its directory to search, the older UIKit was found there too.
SETTINGS_BUNDLE = $(THEOS_STAGING_DIR)/Library/PreferenceBundles/PurpleAddonSettings.bundle
SETTINGS_SOURCES = settings/PurpleAddonSettings.swift $(addprefix ../ios32/,SettingsModel.swift \
	SettingsSections.swift JitState.swift Localisation.swift)
SETTINGS_WORDS = ../ios32/Localizable.xcstrings settings/Addon.xcstrings
PREFERENCES := $(THEOS)/sdks/iPhoneOS16.5.sdk/System/Library/PrivateFrameworks/Preferences.framework/Preferences.tbd
# Purple Emulator's icon, which settings/icon.swift makes the page's of.
ICON := ../ios32/Assets.xcassets/AppIcon.appiconset/purple-1024.png

internal-stage::
	@test -d "$(HOST_APP)" || { echo "no host at $(HOST_APP): run tools/make_addon.sh" >&2; exit 1; }
	$(ECHO_NOTHING)mkdir -p $(THEOS_STAGING_DIR)/Library/PurpleAddon$(ECHO_END)
	$(ECHO_NOTHING)rsync -a --delete --exclude standalone-start "$(HOST_APP)" $(THEOS_STAGING_DIR)/Library/PurpleAddon/$(ECHO_END)
	$(ECHO_NOTHING)$(TARGET_CODESIGN) -S $(THEOS_STAGING_DIR)/Library/PurpleAddon/ios32.app/ios32$(ECHO_END)
	$(ECHO_NOTHING)mkdir -p $(SETTINGS_BUNDLE)$(ECHO_END)
	$(ECHO_NOTHING)cp settings/Info.plist $(SETTINGS_BUNDLE)/$(ECHO_END)
	$(ECHO_NOTHING)for key in CFBundleShortVersionString CFBundleVersion; do \
		plutil -insert $$key -string "$$(plutil -extract $$key raw -o - "$(HOST_APP)/Info.plist")" \
			$(SETTINGS_BUNDLE)/Info.plist || exit 1; done$(ECHO_END)
	$(ECHO_NOTHING)for arch in $(ARCHS); do \
		mkdir -p $(THEOS_OBJ_DIR)/$$arch && \
		env -u SDKROOT xcrun --sdk iphoneos swiftc -target $$arch-apple-ios16.0 -swift-version 5 -O \
			-module-name PurpleAddonSettings -parse-as-library -emit-library -Xlinker -dead_strip \
			-import-objc-header settings/Preferences.h $(SETTINGS_SOURCES) $(PREFERENCES) \
			-o $(THEOS_OBJ_DIR)/$$arch/PurpleAddonSettings || exit 1; done$(ECHO_END)
	$(ECHO_NOTHING)xcrun lipo -create $(ARCHS:%=$(THEOS_OBJ_DIR)/%/PurpleAddonSettings) \
		-output $(SETTINGS_BUNDLE)/PurpleAddonSettings$(ECHO_END)
	$(ECHO_NOTHING)for words in $(SETTINGS_WORDS); do \
		xcrun xcstringstool compile $$words --output-directory $(SETTINGS_BUNDLE) || exit 1; done$(ECHO_END)
	$(ECHO_NOTHING)$(TARGET_CODESIGN) -S $(SETTINGS_BUNDLE)/PurpleAddonSettings$(ECHO_END)
	$(ECHO_NOTHING)env -u SDKROOT xcrun --sdk macosx swift settings/icon.swift $(ICON) $(SETTINGS_BUNDLE)$(ECHO_END)
