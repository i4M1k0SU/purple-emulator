#!/bin/sh
# Builds the add-on for a jailbroken device: tweak/packages/*.deb.
#
#   tools/make_addon.sh
#
# The host first, which is the launcher with IOS32_ADDON=1 and a library and not
# a program: the apps made on the device load it from where the package puts it
# (docs/standalone.md). Then the package around it, with Theos
# (https://theos.dev), looked for in $THEOS or in ~/theos.
set -eu
cd "$(dirname "$0")/.."
THEOS="${THEOS:-$HOME/theos}"
[ -f "$THEOS/makefiles/common.mk" ] || { echo "no Theos at $THEOS: see https://theos.dev" >&2; exit 1; }
derived="$PWD/build/addon/derived"
log="$PWD/build/addon/xcodebuild.log"
mkdir -p build/addon
xcodebuild -project ios32.xcodeproj -scheme 'ios32 JIT' -configuration Release-JIT \
    -destination 'generic/platform=iOS' -derivedDataPath "$derived" \
    CODE_SIGNING_ALLOWED=NO IOS32_ADDON=1 MACH_O_TYPE=mh_dylib \
    LD_DYLIB_INSTALL_NAME=/var/jb/Library/PurpleAddon/ios32.app/ios32 build >"$log" 2>&1 ||
    { tail -40 "$log" >&2; echo "the host did not build: $log" >&2; exit 1; }
export THEOS
make -C tweak package FINALPACKAGE=1 HOST_APP="$derived/Build/Products/Release-JIT-iphoneos/ios32.app"
