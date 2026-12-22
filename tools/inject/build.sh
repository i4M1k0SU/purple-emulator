#!/bin/sh
# Build one .c into an armv7 dylib this emulator will load.
#
#     tools/inject/build.sh tools/inject/inject_alert.c out.dylib
#
# Put the result in Documents/mods/<bundle id>/dylib on the device and it is
# loaded ahead of the app's own libraries, its constructors and +load methods
# run before the app's own initialisers, and what it exports is added to what
# the app can resolve -- after everything the app brought itself, so a name
# somebody else already defines is not displaced. See userModsDylibDirectory.
#
# Two things make this different from building a dylib for a real device.
#
# No SDK ships armv7 libraries any more, and ld will not make a dylib with
# nothing to link against, so libSystem.tbd beside this script stands in for
# one. It is a text file listing symbol names; nothing is read out of it but
# the names, because nothing here is resolved by dyld. Purple Emulator's
# loader turns every symbol no loaded image defines into a trap, and the
# bridge answers the trap -- so an undefined name is not a failure to link, it
# is the normal way a guest reaches the system. Add names to the tbd as the
# source needs them.
#
# The minimum version says 8.0 only to keep ld quiet about an embedded
# dylib; nothing reads it. A guest of 2009 is armv7 either way.
#
# And -fno-stack-protector, -fno-builtin and no CRT: there is no libgcc, no
# compiler-rt and no crt1 for this target here either. What the compiler emits
# for the C in the file is all there is.
set -e
src=$1
out=${2:-$(basename "${1%.c}").dylib}
here=$(cd "$(dirname "$0")" && pwd)
xcrun -sdk iphoneos clang \
    -arch armv7 -miphoneos-version-min=8.0 \
    -dynamiclib -nostdlib -fno-stack-protector -fno-builtin \
    -Wl,-no_adhoc_codesign \
    -install_name "@executable_path/$(basename "$out")" \
    "$here/libSystem.tbd" "$src" -o "$out"
echo "$out"
