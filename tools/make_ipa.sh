#!/bin/sh
# The build with the JIT, as an unsigned .ipa named after its commit:
#
#   tools/make_ipa.sh          build/ipa/ios32-jit-<commit>.ipa
#
# The app is published two ways (README.md). The App Store's is an archive of
# the scheme `ios32`, which has no JIT in it. This is the other: the scheme
# `ios32 JIT` built for a device with nothing signing it, and its ios32.app
# put in a Payload directory and zipped, which is all an .ipa is. Whoever
# installs it signs it themselves, for development -- that signature is what
# gives the copy get-task-allow, without which no debugger can attach and its
# JIT can never run.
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
NAME=$H
if [ -n "$(git status --porcelain)" ]; then
  STAMP="$H+"
  NAME="$H-dirty"
fi
IPA=$OUT/ios32-jit-$NAME.ipa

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

rm -rf "$STAGE" "$IPA"
mkdir -p "$STAGE/Payload"
cp -R "$APP" "$STAGE/Payload/ios32.app"
(cd "$STAGE" && zip -qry "../ios32-jit-$NAME.ipa" Payload)
rm -rf "$STAGE"
echo "$IPA: $(du -h "$IPA" | cut -f1), commit $STAMP, unsigned, with the JIT"
