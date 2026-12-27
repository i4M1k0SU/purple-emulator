# The page in the Settings app: the launcher's own settings, compiled in with what
# is the add-on's. It is built with Xcode's SDK, as a present compiler cannot read
# the SwiftUI of the older one the rest has.
TARGET := iphone:clang:latest:16.0
ARCHS := arm64 arm64e
THEOS_PACKAGE_SCHEME := rootless

include $(THEOS)/makefiles/common.mk

BUNDLE_NAME = PurpleAddonSettings

# The launcher's from the root on: Theos puts what it makes of a file under the file's
# own path, and `../` would lead out of the directory each processor has for it.
PurpleAddonSettings_FILES = PurpleAddonSettings.swift $(addprefix $(abspath ../../ios32)/,SettingsModel.swift \
	SettingsSections.swift JitState.swift Localisation.swift)
PurpleAddonSettings_SWIFT_BRIDGING_HEADER = Preferences.h
# The Settings app's framework, which Xcode's SDK does not have.
PurpleAddonSettings_LDFLAGS = $(THEOS)/sdks/iPhoneOS16.5.sdk/System/Library/PrivateFrameworks/Preferences.framework/Preferences.tbd
PurpleAddonSettings_INSTALL_PATH = /Library/PreferenceBundles

include $(THEOS_MAKE_PATH)/bundle.mk

# Beside Resources/, what is made of the launcher's: the version, the words and the icon.
SETTINGS_BUNDLE = $(THEOS_STAGING_DIR)/Library/PreferenceBundles/PurpleAddonSettings.bundle
SETTINGS_WORDS = ../../ios32/Localizable.xcstrings Addon.xcstrings
ICON := ../../ios32/Assets.xcassets/AppIcon.appiconset/purple-1024.png

internal-stage::
	$(ECHO_NOTHING)for key in CFBundleShortVersionString CFBundleVersion; do \
		plutil -insert $$key -string "$$(plutil -extract $$key raw -o - "$(HOST_APP)/Info.plist")" \
			$(SETTINGS_BUNDLE)/Info.plist || exit 1; done$(ECHO_END)
	$(ECHO_NOTHING)for words in $(SETTINGS_WORDS); do \
		xcrun xcstringstool compile $$words --output-directory $(SETTINGS_BUNDLE) || exit 1; done$(ECHO_END)
	$(ECHO_NOTHING)env -u SDKROOT xcrun --sdk macosx swift icon.swift $(ICON) $(SETTINGS_BUNDLE)$(ECHO_END)
