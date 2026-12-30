#!/bin/sh
# The add-on for a jailbroken device, as a package named after its version and commit:
#
#   tools/make_addon.sh [rootless | rootful | roothide]...
#       build/addon/PurpleAddon-<version>-build<number>-<kind>-<commit>.deb
#       and its SHA-256 beside it, the same name and .sha256
#
# One for each kind of jailbreak that is named, and for a rootless one where none is.
# roothide wants roothide's own Theos (https://github.com/roothide/theos), looked for in
# $ROOTHIDE_THEOS, or in the place of the other where that is not set.
#
# The host first, which is the launcher with IOS32_ADDON=1 and a library and not
# a program: the apps made on the device load it from where the package puts it
# (docs/standalone.md). It is the same whatever the jailbreak. Then the package around
# it, with Theos (https://theos.dev), looked for in $THEOS or in ~/theos. The version, the build
# number and the commit are the host's own, as an .ipa's are the launcher's
# (tools/make_ipa.sh): -dirty is after a commit whose tree had edits. Continuous
# integration runs this and nothing else to make the package of a release
# (.github/workflows/release.yml).
set -eu
cd "$(dirname "$0")/.."
THEOS="${THEOS:-$HOME/theos}"
theos_for() { [ "$1" = roothide ] && echo "${ROOTHIDE_THEOS:-$THEOS}" || echo "$THEOS"; }
[ "$#" -gt 0 ] || set -- rootless
for kind; do
    its=$(theos_for "$kind")
    [ -f "$its/makefiles/common.mk" ] || { echo "no Theos at $its: see https://theos.dev" >&2; exit 1; }
    case "$kind" in
    rootful) ;;
    rootless | roothide)
        [ -d "$its/vendor/mod/$kind" ] || [ -d "$its/mod/$kind" ] ||
            { echo "the Theos at $its makes no package for $kind" >&2; exit 1; } ;;
    *) echo "$kind is not rootless, rootful or roothide" >&2; exit 1 ;;
    esac
done
out=build/addon
derived="$PWD/$out/derived"
log="$PWD/$out/xcodebuild.log"
mkdir -p "$out"
xcodebuild -project ios32.xcodeproj -scheme 'ios32 JIT' -configuration Release-JIT \
    -destination 'generic/platform=iOS' -derivedDataPath "$derived" \
    CODE_SIGNING_ALLOWED=NO IOS32_ADDON=1 MACH_O_TYPE=mh_dylib \
    LD_DYLIB_INSTALL_NAME=@rpath/ios32 build >"$log" 2>&1 ||
    { tail -40 "$log" >&2; echo "the host did not build: $log" >&2; exit 1; }
host="$derived/Build/Products/Release-JIT-iphoneos/ios32.app"
version=$(plutil -extract CFBundleShortVersionString raw -o - "$host/Info.plist")
number=$(plutil -extract CFBundleVersion raw -o - "$host/Info.plist")
commit=$(sed 's/+$/-dirty/' "$host/ios32-commit.txt")
# The package for a kind of jailbreak.
pack() {
    kind=$1
    export THEOS="$(theos_for "$kind")"
    # As Theos has them: no scheme for a rootful one, the architecture of each, and where the
    # files are put before they are packed.
    case "$kind" in
    rootful) scheme= arch=iphoneos-arm staged=tweak/.theos/_ ;;
    rootless) scheme=rootless arch=iphoneos-arm64 staged=tweak/.theos/_/var/jb ;;
    roothide) scheme=roothide arch=iphoneos-arm64e staged=tweak/.theos/_ ;;
    esac
    # What was compiled for another has its paths.
    make -C tweak clean >/dev/null
    THEOS_PACKAGE_SCHEME="$scheme" make -C tweak package FINALPACKAGE=1 HOST_APP="$host"
    # What is loaded into Apple's programs is of no use on an A12 or later without
    # its arm64e half, and nothing there would say so.
    for part in "$staged"/Library/MobileSubstrate/DynamicLibraries/*.dylib \
        "$staged"/Library/PreferenceBundles/PurpleAddonSettings.bundle/PurpleAddonSettings; do
        [ "$(lipo -archs "$part")" = "arm64 arm64e" ] ||
            { echo "$part is $(lipo -archs "$part"), and not arm64 and arm64e" >&2; exit 1; }
    done
    # What is in Swift has the system's own libraries of it. The compiler asks for one
    # beside the program where what is written is of a later iOS than the first this is
    # for, and a process that does not find it there is ended.
    app="$staged/Library/PurpleAddon/ios32.app"
    strange=$(otool -L "$staged"/Library/MobileSubstrate/DynamicLibraries/*.dylib \
        "$staged"/Library/PreferenceBundles/PurpleAddonSettings.bundle/PurpleAddonSettings \
        "$app/ios32" "$app/standalone-start" "$staged"/usr/libexec/purple-addon-standalone |
        grep '^	.*/libswift' | grep -v '^	/usr/lib/swift/' || :)
    [ -z "$strange" ] || { printf '%s\nwhich is not the system'"'"'s\n' "$strange" >&2; exit 1; }
    # UIKit treats a process by the SDK its program was linked with, and this one is the
    # program of every app.
    sdk=$(xcrun vtool -show-build "$app/standalone-start" | awk '$1 == "sdk" { print $2 }')
    [ "${sdk%%.*}" = 16 ] || { echo "an app's program is of the SDK $sdk, and not of Theos's" >&2; exit 1; }
    name="PurpleAddon-$version-build$number-$kind-$commit"
    # By its version, which is in the name Theos gives it.
    cp "tweak/packages/jp.i4m1k0su.purple-addon_${version}_$arch.deb" "$out/$name.deb"
    (cd "$out" && shasum -a 256 "$name.deb" >"$name.deb.sha256")
    echo "$out/$name.deb: $(du -h "$out/$name.deb" | cut -f1), version $version ($number), commit $commit"
}
for kind; do pack "$kind"; done
