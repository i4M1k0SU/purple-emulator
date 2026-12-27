#!/bin/bash
# Builds the libxml2 the launcher ships as guest code.
#
#     tools/guestlibs/build_libxml2.sh SRC [OUT]
#
# SRC is an unpacked libxml2-2.9.14 (https://download.gnome.org/sources/libxml2/2.9/,
# sha256 60d74a257d1ccec0475e749cba2f21559e48139efba6ff28224357c7c798dfee).
# OUT, ios32/GuestLibraries unless given, gets libxml2.2.guestlib and the
# library's copyright notice beside it, which its licence asks to travel with
# it. The launcher converts the library into its shared store the first time
# an app linking /usr/lib/libxml2.2.dylib starts; see kShippedLibraries.
#
# A .guestlib is the dylib gzipped. Not to save the half megabyte: App Store
# Connect refuses a bundle holding a library that is not the app's own code,
# and an armv7 one besides, and a compressed file is not a library. The name
# is what keeps Xcode from trying to link it.
#
# Why guest code: an app of this era reads libxml2's structures directly --
# node->children, node->name, nodesetval->nodeTab -- at the 32-bit offsets its
# headers gave it, and the host's libxml2 is a 64-bit library whose every
# structure is laid out differently. Built for armv7 from its own source and
# run beside the app, interpreted, with its imports answered by the bridges
# like any app's, the library has nothing to translate. The host's answers most
# apps now, through a copy of its trees in guest memory
# (core/src/bridge/xml_bridge.mm; docs/bridge.md, libxml2), and this one is for
# those that call something the bridge does not answer, for whoever chooses it
# in the settings, and for tests/checks/libxml2.py to hold the other to.
#
# The configuration is iOS's: threads and iconv on; HTTP, FTP, zlib, lzma,
# ICU and loadable modules off, because each of those pulls in a family of
# imports (sockets, gz*, dlopen) for features nothing in the corpus calls.
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
SRC=$(cd "$1" && pwd)
OUT=$(mkdir -p "${2:-$HERE/../../ios32/GuestLibraries}" && cd "${2:-$HERE/../../ios32/GuestLibraries}" && pwd)
SDK=$(xcrun --sdk iphoneos --show-sdk-path)
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

cd "$SRC"
if [ ! -f config.h ]; then
    ./configure --without-python --without-lzma --without-zlib --without-http \
        --without-ftp --without-icu --without-modules --without-readline \
        --without-history --with-iconv --with-threads --disable-shared \
        --enable-static > "$WORK/configure.log"
fi

SRCS=(SAX.c entities.c encoding.c error.c parserInternals.c parser.c tree.c
      hash.c list.c xmlIO.c xmlmemory.c uri.c valid.c xlink.c HTMLparser.c
      HTMLtree.c debugXML.c xpath.c xpointer.c xinclude.c nanohttp.c nanoftp.c
      DOCBparser.c catalog.c globals.c threads.c c14n.c xmlstring.c buf.c
      xmlregexp.c xmlschemas.c xmlschemastypes.c xmlunicode.c xmlreader.c
      relaxng.c dict.c SAX2.c xmlwriter.c legacy.c chvalid.c pattern.c
      xmlsave.c xmlmodule.c schematron.c xzlib.c)
# Thumb-2 for armv7, as the era's compilers emitted. No stack protector and
# no auto-vectorisation: the first is two imports for nothing, the second
# turns plain loops into NEON forms the lowering may not have.
CFLAGS=(-target armv7-apple-ios6.0 -isysroot "$SDK" -Os -fno-stack-protector
        -fno-vectorize -fno-slp-vectorize -DHAVE_CONFIG_H -I. -Iinclude -w)
for f in "${SRCS[@]}"; do
    xcrun clang "${CFLAGS[@]}" -c "$f" -o "$WORK/${f%.c}.o"
done

# The linker insists on a libSystem. There is no armv7 one in any SDK this
# decade, so it is given a stub that exports exactly what the objects import:
# every one of those binds to libSystem by name, which is how an app's own
# libc imports arrive at the bridges.
UNDEF=$(xcrun nm -u "$WORK"/*.o | grep -E '^_' | sort -u)
DEFINED=$(xcrun nm -gU "$WORK"/*.o | awk 'NF==3 {print $3}' | sort -u)
IMPORTS=$(comm -23 <(echo "$UNDEF") <(echo "$DEFINED"))
{
    echo "--- !tapi-tbd"
    echo "tbd-version: 4"
    echo "targets: [ armv7-ios ]"
    echo "install-name: '/usr/lib/libSystem.B.dylib'"
    echo "current-version: 1281"
    echo "exports:"
    echo "  - targets: [ armv7-ios ]"
    echo "    symbols: [ dyld_stub_binder,"
    echo "$IMPORTS" | sed 's/^/               /; s/$/,/'
    echo "             ]"
    echo "..."
} > "$WORK/libSystem.tbd"
# A trailing comma before the bracket is not YAML; drop the last one.
sed -i '' -e ':a' -e 'N' -e '$!ba' -e 's/,\n             \]/\n             ]/' "$WORK/libSystem.tbd"

xcrun clang -target armv7-apple-ios6.0 -isysroot "$SDK" -dynamiclib -nostdlib \
    "$WORK"/*.o "$WORK/libSystem.tbd" \
    -install_name /usr/lib/libxml2.2.dylib \
    -compatibility_version 10.0.0 -current_version 10.9.0 \
    -o "$WORK/libxml2.2.dylib"
# -n: no name and no time in the header, so the same source gives the same file.
gzip -9 -n -c "$WORK/libxml2.2.dylib" > "$OUT/libxml2.2.guestlib"
cp -f "$SRC/Copyright" "$OUT/libxml2-Copyright.txt"
# What it leaves for the bridges, kept where the census and the tests read it
# rather than in the bundle.
echo "$IMPORTS" > "$HERE/libxml2.2.imports.txt"
echo "built $OUT/libxml2.2.guestlib ($(stat -f %z "$WORK/libxml2.2.dylib") bytes,"\
     "$(stat -f %z "$OUT/libxml2.2.guestlib") gzipped, $(echo "$IMPORTS" | wc -l | tr -d ' ') imports)"
