# The add-on for a jailbroken device, as a package. tools/make_addon.sh builds
# the host it carries and then this; `make package` alone wants HOST_APP, a
# device build of the scheme `ios32 JIT` made as that script makes it.
#
# UIKit treats a program by the SDK it was linked with, and standalone-start is the
# program of every app: so the SDK is of the first iOS this is for. The page in the
# Settings app has another, and so a Makefile of its own (settings/).
TARGET := iphone:clang:16.5:16.0
ARCHS := arm64 arm64e
THEOS_PACKAGE_SCHEME := rootless
INSTALL_TARGET_PROCESSES := installd appstored AppStore

# The package has the version of the Purple Emulator in it, which the project
# gives (MARKETING_VERSION): `control` says none.
HOST_APP ?= $(abspath ../build/addon/derived/Build/Products/Release-JIT-iphoneos/ios32.app)
export HOST_APP
PACKAGE_VERSION := $(if $(wildcard $(HOST_APP)/Info.plist),$(shell plutil \
	-extract CFBundleShortVersionString raw -o - "$(HOST_APP)/Info.plist"))

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = PurpleAddonInstall PurpleAddonStore PurpleAddonStoreFront

# What a standalone app's bundle is made by.
BUNDLE_SOURCES = $(addprefix standalone/,MachO.swift Entitlements.swift Signature.swift Standalone.swift)

PurpleAddonInstall_FILES = PurpleAddonInstall.x standalone/InstalledApps.swift $(BUNDLE_SOURCES)
PurpleAddonInstall_CFLAGS = -fobjc-arc
PurpleAddonInstall_FRAMEWORKS = Foundation

PurpleAddonStore_FILES = PurpleAddonStore.x store/Purchase.swift
PurpleAddonStore_CFLAGS = -fobjc-arc
PurpleAddonStore_FRAMEWORKS = Foundation

PurpleAddonStoreFront_FILES = PurpleAddonStoreFront.x store/StoreScript.swift
PurpleAddonStoreFront_CFLAGS = -fobjc-arc
PurpleAddonStoreFront_FRAMEWORKS = Foundation JavaScriptCore

# The program in every standalone app, and the one that brings those that are
# installed up to this package (layout/DEBIAN/postinst). Theos names a Swift module
# after its part, and the name of a module has no hyphen.
TOOL_NAME = standalone-start purple-addon-standalone

standalone-start_ARCHS = arm64
standalone-start_FILES = standalone/Start.swift
standalone-start_SWIFTFLAGS = -module-name StandaloneStart
standalone-start_FRAMEWORKS = Foundation UIKit
standalone-start_INSTALL_PATH = /Library/PurpleAddon/ios32.app

purple-addon-standalone_ARCHS = arm64
purple-addon-standalone_FILES = standalone/main.swift $(BUNDLE_SOURCES)
purple-addon-standalone_SWIFTFLAGS = -module-name PurpleAddonStandalone
purple-addon-standalone_FRAMEWORKS = Foundation
purple-addon-standalone_CODESIGN_FLAGS = -Sstandalone/refresh.entitlements
purple-addon-standalone_INSTALL_PATH = /usr/libexec

SUBPROJECTS = settings

include $(THEOS_MAKE_PATH)/tweak.mk
include $(THEOS_MAKE_PATH)/tool.mk
include $(THEOS_MAKE_PATH)/aggregate.mk

internal-stage::
	@test -d "$(HOST_APP)" || { echo "no host at $(HOST_APP): run tools/make_addon.sh" >&2; exit 1; }
	$(ECHO_NOTHING)mkdir -p $(THEOS_STAGING_DIR)/Library/PurpleAddon$(ECHO_END)
	$(ECHO_NOTHING)rsync -a --delete --exclude standalone-start "$(HOST_APP)" $(THEOS_STAGING_DIR)/Library/PurpleAddon/$(ECHO_END)
	$(ECHO_NOTHING)$(TARGET_CODESIGN) -S $(THEOS_STAGING_DIR)/Library/PurpleAddon/ios32.app/ios32$(ECHO_END)
