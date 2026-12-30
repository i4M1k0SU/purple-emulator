# The add-on for a jailbroken device, as a package. tools/make_addon.sh builds
# the host it carries and then this; `make package` alone wants HOST_APP, a
# device build of the scheme `ios32 JIT` made as that script makes it.
#
# UIKit treats a program by the SDK it was linked with, and standalone-start is the
# program of every app: so the SDK is of the first iOS this is for. The page in the
# Settings app has another, and so a Makefile of its own (settings/).
TARGET := iphone:clang:16.5:16.0
# Which kind of jailbreak the package is for: rootless, roothide with roothide's Theos, or
# nothing for a rootful one. Theos puts the architecture of a scheme in the place of the
# one `control` says.
export THEOS_PACKAGE_SCHEME ?= rootless
ADDITIONAL_OBJCFLAGS = -fobjc-arc
# Where the bundles of the installed apps are among the jailbreak's files: in its home
# directory, and for roothide, under whose /var iOS runs nothing, with the host
# (docs/standalone.md, "Where the bundle is").
PURPLE_BUNDLES := $(if $(filter roothide,$(THEOS_PACKAGE_SCHEME)),/Library/PurpleAddon/Bundles,/var/mobile/Library/PurpleAddon)
ADDITIONAL_CFLAGS = -D PURPLE_BUNDLES_IN_THE_ROOT="\"$(PURPLE_BUNDLES)\""

# The package has the version of the Purple Emulator in it, which the project
# gives (MARKETING_VERSION): `control` says none.
export HOST_APP ?= $(abspath ../build/addon/derived/Build/Products/Release-JIT-iphoneos/ios32.app)
PACKAGE_VERSION := $(if $(wildcard $(HOST_APP)/Info.plist),$(shell plutil \
	-extract CFBundleShortVersionString raw -o - "$(HOST_APP)/Info.plist"))

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = PurpleAddonInstall PurpleAddonHome PurpleAddonStore PurpleAddonStoreFront

# What a standalone app's bundle is made by.
BUNDLE_SOURCES = $(addprefix standalone/,CopiesDirectory.swift MachO.swift MovedSlice.swift \
	HomeMenu.swift Entitlements.swift Signature.swift Standalone.swift)

PurpleAddonInstall_FILES = PurpleAddonInstall.x standalone/InstalledApps.swift $(BUNDLE_SOURCES)
PurpleAddonHome_FILES = PurpleAddonHome.x
PurpleAddonStore_FILES = PurpleAddonStore.x store/Purchase.swift
PurpleAddonStoreFront_FILES = PurpleAddonStoreFront.x store/StoreScript.swift store/StoreLabel.swift

# The program in every standalone app, and the one that brings those that are
# installed up to this package (layout/DEBIAN/postinst). Theos names a Swift module
# after its part, and the name of a module has no hyphen.
TOOL_NAME = standalone-start purple-addon-standalone

standalone-start_ARCHS = arm64
standalone-start_FILES = standalone/Start.swift
standalone-start_SWIFTFLAGS = -module-name StandaloneStart
standalone-start_SWIFT_BRIDGING_HEADER = standalone/rootpath.h
standalone-start_INSTALL_PATH = /Library/PurpleAddon/ios32.app

purple-addon-standalone_ARCHS = arm64
purple-addon-standalone_FILES = standalone/main.swift $(BUNDLE_SOURCES)
purple-addon-standalone_SWIFTFLAGS = -module-name PurpleAddonStandalone -D PACKAGED
purple-addon-standalone_SWIFT_BRIDGING_HEADER = standalone/rootpath.h
purple-addon-standalone_CODESIGN_FLAGS = -Sstandalone/refresh.entitlements
purple-addon-standalone_INSTALL_PATH = /usr/libexec

SUBPROJECTS = settings

include $(THEOS_MAKE_PATH)/tweak.mk
include $(THEOS_MAKE_PATH)/tool.mk
include $(THEOS_MAKE_PATH)/aggregate.mk

# Before Theos puts standalone-start in it.
before-stage::
	@test -d "$(HOST_APP)" || { echo "no host at $(HOST_APP): run tools/make_addon.sh" >&2; exit 1; }
	$(ECHO_NOTHING)mkdir -p $(THEOS_STAGING_DIR)/Library/PurpleAddon$(ECHO_END)
	$(ECHO_NOTHING)rsync -a "$(HOST_APP)" $(THEOS_STAGING_DIR)/Library/PurpleAddon/$(ECHO_END)
	$(ECHO_NOTHING)$(TARGET_CODESIGN) -S $(THEOS_STAGING_DIR)/Library/PurpleAddon/ios32.app/ios32$(ECHO_END)

# The scripts of a package are run as they are, and have no macro to ask.
before-package::
	$(ECHO_NOTHING)sed -i "" -e "s|@THEOS_PACKAGE_INSTALL_PREFIX@|$(THEOS_PACKAGE_INSTALL_PREFIX)|g" \
		-e "s|@PURPLE_BUNDLES@|$(PURPLE_BUNDLES)|g" \
		$(THEOS_STAGING_DIR)/DEBIAN/postinst $(THEOS_STAGING_DIR)/DEBIAN/postrm$(ECHO_END)
