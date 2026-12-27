#!/bin/sh
# The build with the JIT, as an unsigned .ipa named after its version and commit:
#
#   tools/make_ipa.sh   build/ipa/PurpleEmulator-<version>-build<number>-jit-<commit>.ipa
#                       and its SHA-256 beside it, the same name and .sha256
#
# The app is built two ways (docs/building.md). The App Store's is an archive of the
# scheme `ios32`, which has no JIT in it, and is not submitted for now. This is
# the one published: the scheme `ios32 JIT` built for a device with nothing
# signing it, and its ios32.app put in a Payload directory and zipped, which is
# all an .ipa is. Whoever installs it signs it themselves, for development --
# that signature is what gives the copy get-task-allow, without which no
# debugger can attach and its JIT can never run. Continuous integration runs
# this and nothing else to make the .ipa of a release (.github/workflows/release.yml).
#
# A script and not a target of the Makefile: the Makefile builds the host's
# tools and says of itself that the project is the only build of the launcher,
# and nothing here is a file make could know to be out of date.
#
# Everything is made under build/, which the repository ignores, and nothing
# in the tree is written. A tree with edits in it is not the commit it names,
# so the name says so (-dirty), as the stamp in the bundle does with a +.
set -eu
cd "$(dirname "$0")/.."

SCHEME="ios32 JIT"
CONFIGURATION=Release-JIT
OUT=build/ipa
DERIVED=$OUT/derived
STAGE=$OUT/stage

H=$(git rev-parse --short=7 HEAD)
STAMP=$H
COMMIT=$H
if [ -n "$(git status --porcelain)" ]; then
  STAMP="$H+"
  COMMIT="$H-dirty"
fi

mkdir -p "$OUT"
xcodebuild -project ios32.xcodeproj -scheme "$SCHEME" -configuration "$CONFIGURATION" \
  -destination 'generic/platform=iOS' -derivedDataPath "$DERIVED" \
  CODE_SIGNING_ALLOWED=NO build

APP=$DERIVED/Build/Products/$CONFIGURATION-iphoneos/ios32.app
if [ ! -d "$APP" ]; then
  echo "error: the build left no $APP" >&2
  exit 1
fi
# What was built is what the name says: the bundle's own stamp, written by
# the project's last phase, and the JIT in it -- the Rust core's entry is a
# symbol only a build with the JIT has.
BUILT=$(cat "$APP/ios32-commit.txt" 2>/dev/null || true)
if [ "$BUILT" != "$STAMP" ]; then
  echo "error: $APP is stamped '$BUILT', and this tree is $STAMP" >&2
  exit 1
fi
if ! nm "$APP/ios32" 2>/dev/null | grep -q ' T _ios32_jit_run$'; then
  echo "error: $APP/ios32 has no JIT in it" >&2
  exit 1
fi
# The version and the build number are the bundle's, which the project gives
# it (MARKETING_VERSION and CURRENT_PROJECT_VERSION): numbers and dots, or the
# name could say something the bundle does not.
VERSION=$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$APP/Info.plist" 2>/dev/null || true)
NUMBER=$(/usr/libexec/PlistBuddy -c "Print :CFBundleVersion" "$APP/Info.plist" 2>/dev/null || true)
case "$VERSION:$NUMBER" in
  [0-9]*.[0-9]*:[0-9]*) ;;
  *) echo "error: $APP's version is '$VERSION' and its build number '$NUMBER'" >&2; exit 1 ;;
esac
case "$VERSION$NUMBER" in
  *[!0-9.]*) echo "error: $APP's version is '$VERSION' and its build number '$NUMBER'" >&2; exit 1 ;;
esac
NAME=PurpleEmulator-$VERSION-build$NUMBER-jit-$COMMIT
IPA=$OUT/$NAME.ipa

rm -rf "$STAGE" "$IPA" "$IPA.sha256"
mkdir -p "$STAGE/Payload"
cp -R "$APP" "$STAGE/Payload/ios32.app"
(cd "$STAGE" && zip -qry "../$NAME.ipa" Payload)
rm -rf "$STAGE"
(cd "$OUT" && shasum -a 256 "$NAME.ipa" > "$NAME.ipa.sha256")
echo "$IPA: $(du -h "$IPA" | cut -f1), version $VERSION ($NUMBER), commit $STAMP, unsigned, with the JIT"
