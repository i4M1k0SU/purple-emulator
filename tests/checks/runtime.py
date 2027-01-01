"""The host runtime: finding and building apps, launching one, its windows and its rotation."""

from __future__ import annotations

from pathlib import Path
import os
import platform
import plistlib
import re
import struct
import subprocess
import tempfile
import zlib

from tests.harness import (ARMV6_SYMTAB_APP, CATEGORIES_IMAGE, M32RUN, PRIMARY_IMAGE, ROOT, check, fixture, fixture_image,
                           read_source, staged_image)
from tests.harness import fixture_values, tier  # noqa: E402
from tools import fixtures  # noqa: E402
from tools.m32 import MachO
from tools.m32 import ObjCImage


def _own_nib(part: str) -> Path:
    """The view controller nib named for the executable that plays a part, as the template of the day made it:
    <executable>ViewController.nib beside it."""
    exe = fixture(part)
    return exe.parent / f"{exe.name}ViewController.nib"


@tier("anywhere")
def check_guest_orientation_reset() -> None:
    """The guest's word about which way up it is dies with the guest.

    +orientationsFor: prefers the guest's own -setStatusBarOrientation: over
    the plist, and the launcher turns the host to suit an app *before* running
    any of its code -- because that is where iOS turned it, and
    -[UIApplication statusBarOrientation] is the one thing a landscape guest is
    ever told about its own orientation.

    So the mask has to be cleared when a session *stops*, not only when the
    next one starts. Cleared only at the start of a launch, it is still the
    last app's when the pre-boot turn asks: a portrait app launched after a
    landscape one is turned landscape before its first instruction, lays a
    480-wide world across a 320-wide window and is never turned back.
    """
    src = read_source("core/host/guest_runtime.mm")
    stop = src.index("+ (void)stop {")
    launch = src.index("g_declared_mask = 0;")
    check("the declared orientation is cleared at the start of a launch",
          launch < stop, True)
    check("...and again when a session stops",
          src.count("g_declared_mask = 0;") >= 2 and
          "g_declared_mask = 0;" in src[stop:], True)


@tier("local")
def check_load_methods_are_found() -> None:
    """The image's +load methods are found, as dyld would run them.

    Nothing ran them. JSONModel fills its tables in +load, found them nil, and
    refused its first model's float property. A class's +load is its
    metaclass's own method; a category's is in its class methods.
    """
    print("\n+load methods are found")
    out = lambda image: re.sub(r"\033\[[0-9;]*m", "", subprocess.run(
        [str(M32RUN), str(image), "--classes", "0", "--loads"],
        capture_output=True, text=True).stdout)
    # Which class's +load the primary image has, and how many each image has, are the overlay's.
    known = fixture_values("check_load_methods_are_found")
    if known is not None:
        primary = out(PRIMARY_IMAGE)
        check("a class's +load, by the class it is on",
              (f"{known['primary_class']} at 0x" in primary, f"{known['primary_loads']} +load methods" in primary),
              (True, True))
        categories = out(CATEGORIES_IMAGE)
        # A category on a framework class: named by the handle the bind wrote,
        # so the probe cannot read a name for it.
        check("...and a category's, on a framework class",
              f"{known['categories_loads']} +load methods" in categories, True)
    rt = read_source("core/host/guest_runtime.mm")
    i = rt.index("const auto loads = s->bridge->guestLoadMethods(*img, slide);")
    check("...run before the image's initialisers, with self and _cmd",
          i < rt.index("for (uint32_t i = 0; i < img->initialiserCount(); ++i) {\n            const uint32_t at")
          and "runGuest(imp, 20000000, &interpreter, {self, load_sel});" in rt, True)


@tier("local")
def check_a_guest_class_walks_to_nsobject() -> None:
    """A guest class's superclass chain, read as memory, ends at NSObject.

    The superclass word of a guest class_t was a handle, and with the handle
    range readable a walk through class_ro_t names read handle after handle and
    never ended: a +load that walks so hung the boot for good. Those words are
    shadow classes now; everything else keeps its handle.
    """
    print("\nthe superclass chain as memory")
    out = re.sub(r"\033\[[0-9;]*m", "", subprocess.run(
        [str(M32RUN), str(PRIMARY_IMAGE), "--classes", "0", "--superwalk"],
        capture_output=True, text=True).stdout)
    m = re.search(r"(\d+) classes; (\d+) chains end, (\d+) of them at NSObject", out)
    check("every guest class's chain ends, at NSObject",
          m and (int(m.group(1)) > 0, m.group(2) == m.group(1), m.group(3) == m.group(1)),
          (True, True, True))
    src = read_source("core/src/bridge/objc_bridge.mm")
    check("...while a class's handle stays what everything else is given",
          "if (swift_present_) {\n        auto sh = shadow_classes_.find(obj);" in src, True)
    # And a boot call that does not end is stopped all the same: the budget
    # is per slice, and a loop that traps as it goes renewed it for ever.
    rt = read_source("core/host/guest_runtime.mm")
    fn = rt[rt.index("StopReason runGuest(uint32_t addr, uint64_t budget, Interpreter* out,"):]
    fn = fn[:fn.index("\n}\n")]
    cpu = read_source("core/include/ios32/cpu.h")
    served = cpu[cpu.index("StopReason runServingTraps("):]
    served = served[:served.index("\n}\n")]
    check("...and a boot call is bounded as a whole, not only per slice",
          ("return runServingTraps(*out, addr, args, budget," in fn,
           "if (guest.steps() - began >= whole) return StopReason::StepLimit;" in served), (True, True))


@tier("anywhere")
def check_an_ipad_bundle_reads_as_an_ipad() -> None:
    """An iPad app's resources are found by the names an iPad finds them by.

    Foundation picks `X~iphone` before `X` and never reads `X~ipad` on this
    device, which is a phone. An iPad-only app may ship `~iphone` nibs all the
    same: loaded, the phone's nib has an outlet the iPad's controller has no
    ivar for, and the screen stays black. Another has a picture only under its
    `~ipad` name. The bundle overlay gives every `~ipad` entry the `~iphone`
    name too and leaves the app's own `~iphone` entries out.
    """
    print("\nan iPad bundle reads as an iPad")
    src = read_source("core/host/guest_runtime.mm")
    i = src.index("static NSRange deviceModifier(NSString* name, NSString* modifier) {")
    mod = src[i:src.index("\n}\n", i)]
    i = src.index("static NSArray<NSString*>* namesOnThisDevice(NSString* name, bool pad) {")
    names = src[i:src.index("\n}\n", i)]
    check("a modifier counts only as the last thing before the extension or the end",
          ("if (end != name.length && [name characterAtIndex:end] != '.')" in mod,
           "options:NSBackwardsSearch" in mod),
          (True, True))
    check("...a phone app's names are its own; an iPad app's ~iphone go, ~ipad answer for both",
          ("if (!pad) return @[ name ];" in names,
           'if (deviceModifier(name, @"~iphone").location != NSNotFound) return @[];' in names,
           'return @[ name, [name stringByReplacingCharactersInRange:r withString:@"~iphone"] ];'
           in names),
          (True, True, True))
    i = src.index("NSString* moddedBundlePath(Ios32AppEntry* app) {")
    fn = src[i:src.index("\n}\n", i)]
    check("the overlay is built for such an iPad app even with no mod, and only then",
          ("const bool pad = guestIsPadOnly(app.directory) && bundleNamesADevice(app.directory);"
           in fn,
           "if (!modded && !pad) return app.directory;" in fn,
           "NSArray<NSString*>* names = namesOnThisDevice(name, pad);" in fn),
          (True, True, True))
    check("...a second name links to the overlay's own first, so a nib directory is the merged one",
          ("NSString* first = [into stringByAppendingPathComponent:sub];" in fn,
           "[fm createSymbolicLinkAtPath:at withDestinationPath:first error:nil];" in fn),
          (True, True))
    check("...and the walk does not go into an entry the overlay leaves out",
          "if (is_dir && namesOnThisDevice(name, pad).count) {" in fn, True)
    i = src.index("+ (BOOL)launch:(Ios32AppEntry*)app")
    launch = src[i:src.index("\n}\n", i)]
    check("...built once per launch, since each build throws the last away",
          (launch.count("moddedBundlePath(app)"),
           "registerGuestFonts(bundle_dir);" in launch,
           "bundleExecutable(bundle_dir)" in launch),
          (1, True, True))


@tier("local")
def check_an_overlays_files_are_files() -> None:
    """A bundle overlay's file entries are hard links, and the overlay goes with the app.

    The overlay was real directories with every file a symbolic link into the
    app's bundle or the person's mod. That reads the same through open and
    stat, and differently to anything that asks what an entry is: readdir's
    d_type says DT_LNK, lstat S_IFLNK, the file manager NSFileTypeSymbolicLink
    with the link's own size. A game whose own directory lister takes regular
    files and directories and nothing else found no files in its bundle, read
    none of its configuration, and died on what the configuration would have
    made. On a device every file of a bundle was a regular file.

    So a file entry is the file under a second name: ObjCBridge::
    makeOverlayFileEntry makes a hard link, following a target that is itself
    a link, and a symbolic link only where the file system refuses the name.
    A directory's second name stays a link to the overlay's own directory.
    m32run --overlaylinks makes a small overlay with it and asks the three
    questions as a guest does.

    A second name keeps a file's bytes on the disk, so the overlay is removed
    with the app, and the last launch's is removed at every launch whether or
    not another is built. Not when the session stops: the fonts the bundle
    lists stay registered by their overlay paths until the next launch.
    """
    print("\nan overlay's files are files")
    r = subprocess.run([str(M32RUN), str(PRIMARY_IMAGE), "--overlaylinks", "--classes", "0"],
                       capture_output=True, text=True, timeout=300,
                       env={**os.environ, "IOS32_TRACE": "0"})
    if r.returncode != 0:
        raise SystemExit(f"m32run --overlaylinks failed:\n{r.stdout}\n{r.stderr}")
    out = re.sub(r"\033\[[0-9;]*m", "", r.stdout)
    out = out[out.index("what a bundle overlay's entries are to a guest"):]
    got = dict(re.findall(r'^  (\S.{0,38}?)\s\s+(\S.*)$', out, re.M))
    check("every entry of a file is a hard link, a link in the app followed",
          got.get("five entries are made as"), '"hhhhh"')
    check("readdir_r says DT_REG for each and DT_DIR for a directory",
          (got.get("readdir_r's d_type, the overlay"), got.get("...and its directory")),
          ('"also.json=8 atlas~ipad.png=8 atlas~iphone.png=8 data=4 game.json=8"',
           '"level.txt=8"'))
    check("lstat says a regular file, of the file's own size",
          [got.get(k) for k in ("lstat: a file entry (8)", "...a second name (8)",
                                "...a file in a directory (8)",
                                "...a name that was a link (8)",
                                "...a directory (4)", "...with the file's own size (12)")],
          ["8", "8", "8", "8", "4", "12"])
    check("the file manager says NSFileTypeRegular",
          got.get("the file manager's NSFileType"), '"NSFileTypeRegular"')
    check("the entry reads as the app's file, which outlives it",
          (got.get("an entry reads as the app's file"),
           got.get("the app's file outlives the overlay (1)")), ('"level"', "1"))
    check("a name the file system refuses is the symbolic link it used to be",
          got.get("a refused name is a link"), '"s" 1')
    bridge = read_source("core/src/bridge/objc_bridge.mm")
    i = bridge.index("char ObjCBridge::makeOverlayFileEntry(const char* target, const char* at) {")
    maker = bridge[i:bridge.index("\n}\n", i)]
    check("the maker tries the hard link first and the symbolic link after",
          (maker.index("::linkat(AT_FDCWD, target, AT_FDCWD, at, AT_SYMLINK_FOLLOW) == 0")
           < maker.index("::symlink(target, at) == 0")), True)
    src = read_source("core/host/guest_runtime.mm")
    i = src.index("NSString* moddedBundlePath(Ios32AppEntry* app) {")
    fn = src[i:src.index("\n}\n", i)]
    check("the overlay makes its file entries and a file's second name with it",
          (fn.count("ObjCBridge::makeOverlayFileEntry("),
           fn.count("createSymbolicLinkAtPath:")), (2, 1))
    check("the last launch's overlay is removed before it is decided whether to build one",
          (fn.index("[fm removeItemAtPath:root error:nil];")
           < fn.index("if (!modded && !pad) return app.directory;"),
           "NSString* root = bundleOverlayRoot(app.identifier);" in fn), (True, True))
    i = src.index("+ (BOOL)removeApp:(Ios32AppEntry*)app error:(NSString**)error {")
    remove = src[i:src.index("\n}\n", i)]
    check("...and removing an app removes its overlay",
          "removeItemAtPath:bundleOverlayRoot(app.identifier)" in remove, True)
    i = src.index("+ (NSArray<Ios32AppEntry*>*)catalog {")
    check("...and the list of apps those of apps gone some other way, but for the one that is up",
          "pruneOrphanOverlays(fm, listed ? claimed : nil, "
          "[self isRunning] ? [self runningApp].identifier : nil);"
          in re.sub(r"\s+", " ", src[i:src.index("\n}\n", i)]), True)


@tier("anywhere")
def check_the_container_halves_are_spelled_as_a_phone_spells_them() -> None:
    """data/<id> holds Documents, Library and Keychain; mods/<id> is made only by a person.

    The halves are spelled as a phone spells them. The keychain sits beside
    them rather than in Library, because a phone keeps it outside the app's
    container: not in the guest's home, and not emptied by an app that resets
    its own Library. Library/Caches is made at launch, as Preferences is,
    because a phone has it from install.

    mods/<id> used to be made on every launch, so Documents/mods held an empty
    tree for every app ever opened. Now only the launcher's long-press menu
    makes it.

    What earlier hosts named or placed differently is moved by
    migrateGuestDirectories; see check_migrations_are_in_one_place.
    """
    print("\nthe container halves are spelled as a phone spells them")
    bridge = read_source("core/src/bridge/objc_bridge.mm")
    home = bridge[bridge.index(
        "std::string ObjCBridge::setGuestContainer(const std::string& bundle_id) {"):]
    home = home[:home.index("\n}\n")]
    check("data/<id> has Documents and Library, as a phone has them",
          ('@"Documents" : [data stringByAppendingPathComponent:@"Documents"]' in home,
           '@"Library" : [data stringByAppendingPathComponent:@"Library"]' in home,
           'stringByAppendingPathComponent:@"documents"]' in home,
           'stringByAppendingPathComponent:@"library"]' in home),
          (True, True, False, False))
    check("...and the preferences go in that Library",
          'NSString* library = [home stringByAppendingPathComponent:layout[@"Library"]];'
          in home, True)
    check("Library/Caches is made at launch, as Preferences is",
          '[fm createDirectoryAtPath:[library stringByAppendingPathComponent:@"Caches"]'
          in home, True)
    i = home.index("NSString* keychain = [[home stringByAppendingPathComponent:data]")
    keychain = home[i:home.index("Ios32SetGuestKeychain(ident, keychain);", i) + 40]
    check("the keychain is data/<id>/Keychain, beside Documents and Library, not in the home",
          ('stringByAppendingPathComponent:@"Keychain"];' in keychain,
           "Ios32SetGuestKeychain(ident, keychain);" in keychain,
           '@"Keychain" :' in home),
          (True, True, False))
    store = bridge[bridge.index("static void Ios32SetGuestKeychain(NSString* identifier, NSString* dir) {"):]
    store = store[:store.index("\n}\n")]
    check("...and the store is handed that directory rather than making one in Library",
          ('[library stringByAppendingPathComponent:@"Keychain"]' in store,
           "[dir stringByAppendingPathComponent:identifier]" in store),
          (False, True))

    host = read_source("core/host/guest_runtime.mm")
    i = host.index("void applyWritableMods(Ios32AppEntry* app) {")
    mods = host[i:host.index("\n}\n", i)]
    check("a mod's Documents and Library are put in front of data's",
          ('for (NSString* half in @[ @"Documents", @"Library" ]) {' in mods,
           "NSString* into = [data stringByAppendingPathComponent:half];" in mods),
          (True, True))
    i = host.index("BOOL makeModDirectory(NSString* identifier, NSString** error) {")
    make = host[i:host.index("\n}\n", i)]
    check("mods/<id> is made with app, Documents, Library and dylib",
          '@[ @"app", @"Documents", @"Library", @"dylib" ]' in make, True)
    i = host.index("+ (BOOL)launch:(Ios32AppEntry*)app")
    launch = host[i:host.index("\n}\n", i)]
    check("...and a launch reads the mods but never makes the directory",
          ("applyWritableMods(app);" in launch,
           "makeModDirector" in launch.replace("See makeModDirectory.", "")),
          (True, False))
    header = read_source("core/host/guest_runtime.h")
    check("...the launcher asks whether it is there and makes it through the runtime",
          ("+ (BOOL)hasModDirectoryFor:(Ios32AppEntry *)app;" in header,
           "+ (BOOL)makeModDirectoryFor:(Ios32AppEntry *)app" in header,
           "return makeModDirectory(app.identifier, error);" in host),
          (True, True, True))


@tier("anywhere")
def check_migrations_are_in_one_place() -> None:
    """Every migration is in migrations.mm, called from a line marked MIGRATION:.

    The host has not been released, so the migrations go once the devices it
    ran on have been through them. Kept in one file and marked at every call,
    removing them is deleting the file and the marked lines; docs/migrations.md
    lists them. Delete this check with them.
    """
    print("\nmigrations are in one place")
    rt = read_source("core/host/guest_runtime.mm")
    mig = (ROOT / "core/host/guest_runtime/migrations.mm").read_text()

    def fn(src: str, head: str) -> str:
        i = src.index(head)
        return src[i:src.index("\n}\n", i)]

    guest = fn(mig, "void migrateGuestDirectories(NSString* identifier) {")
    check("documents and library become Documents and Library, in data and in mods",
          ('for (NSString* dir in @[ data, mods ]) {' in guest,
           'moveIfOnlyOld(fm, dir, @"documents", dir, @"Documents");' in guest,
           'moveIfOnlyOld(fm, dir, @"library", dir, @"Library");' in guest),
          (True, True, True))
    check("...and Library/Keychain becomes data/<id>/Keychain, after Library is named",
          guest.index('@"library", dir, @"Library"')
          < guest.index('[data stringByAppendingPathComponent:@"Library"], @"Keychain", data,'),
          True)
    move = fn(mig, "static void moveIfOnlyOld(")
    check("...by exact name in the listing, keeping the new one when both are there",
          ("if (!hasExactly(fm, from_dir, from_name)) return;" in move,
           "if (hasExactly(fm, to_dir, to_name)) {" in move,
           "rename(from.fileSystemRepresentation, to.fileSystemRepresentation)" in move,
           "[[fm contentsOfDirectoryAtPath:dir error:nil] containsObject:name]"
           in fn(mig, "static BOOL hasExactly(")),
          (True, True, True, True))
    lib = fn(mig, "void migrateSharedLibraryStore(NSFileManager* fm, NSString* dir) {")
    check("Documents/lib and its vN go into images/lib, flat entries first, then vN newest first",
          ('[documents stringByAppendingPathComponent:@"lib"]' in lib,
           "[NSMutableArray arrayWithObject:old_root]" in lib,
           "return [b compare:a options:NSNumericSearch];" in lib,
           "[fm removeItemAtPath:old_root error:nil];" in lib),
          (True, True, True, True))
    check("...and the links that pointed at Documents/lib point at images/lib",
          ('if (![target hasPrefix:@"../../../lib/"]) continue;' in lib,
           '[@"../../lib" stringByAppendingPathComponent:target.lastPathComponent]' in lib),
          (True, True))
    images = fn(mig, "void moveImagesOutOfBundles(NSFileManager* fm, NSString* user_root) {")
    check("a bundle's image and Frameworks links move to images/X_app, against the flat lib",
          ("NSString* into = imageDirectoryFor(dir);" in images,
           '[@"../../lib"' in images and "target.lastPathComponent" in images,
           "unlink(from.fileSystemRepresentation);" in images),
          (True, True, True))

    # Called once each, and only from a marked line.
    calls = {
        "migrateGuestDirectories(app.identifier);": "+ (BOOL)launch:(Ios32AppEntry*)app",
        "migrateSharedLibraryStore(NSFileManager.defaultManager, dir);": "NSString* sharedLibraryDirectory() {",
        "moveImagesOutOfBundles(fm, user_root);": "+ (NSArray<Ios32AppEntry*>*)catalog {",
    }
    outside = rt.replace(mig, "")
    for call, home in calls.items():
        body = fn(outside, home)
        before = body[:body.index(call)] if call in body else ""
        check(f"{call.split('(')[0]} is called once, under a MIGRATION: line",
              (outside.count(call), "MIGRATION:" in before[-400:]), (1, True))
    i = outside.index("+ (BOOL)launch:(Ios32AppEntry*)app")
    launch = outside[i:outside.index("\n}\n", i)]
    check("...the guest's directories before the container links to them",
          launch.index("migrateGuestDirectories(app.identifier);")
          < launch.index("s->bridge->setGuestContainer(app.identifier.UTF8String);")
          < launch.index("applyWritableMods(app);"), True)
    marked = []
    for rel in ("core", "ios32", "tools"):
        for path in sorted((ROOT / rel).rglob("*")):
            if path.suffix not in (".mm", ".cpp", ".h", ".swift", ".py") or path.name == "migrations.mm":
                continue
            text = path.read_text(errors="replace")
            marked += [str(path.relative_to(ROOT))] * text.count("MIGRATION:")
    check("...and the marked lines are the ones docs/migrations.md lists",
          sorted(marked),
          ["core/host/guest_runtime/image_store.mm",
           "core/host/guest_runtime/runtime_catalog_install.mm",
           "core/host/guest_runtime/runtime_launch.mm",
           "ios32/LauncherModel.swift",
           "tools/compat/crawl.py"])
    doc = (ROOT / "docs/migrations.md").read_text()
    check("...each by name",
          all(name in doc for name in ("migrateGuestDirectories", "migrateSharedLibraryStore",
                                       "moveImagesOutOfBundles", "removeGuestData", "crawl.py")),
          True)
    bridge = read_source("core/src/bridge/objc_bridge.mm")
    home = bridge[bridge.index("std::string ObjCBridge::setGuestContainer(const std::string& bundle_id) {"):]
    home = home[:home.index("\n}\n")]
    code = "\n".join(l for l in outside.splitlines() if not l.strip().startswith("//"))
    check("nothing outside migrations.mm moves an old layout",
          ("lowercaseString" in home, "::rename(" in home, "lib/v" in code,
           "spellingsIn(" in code),
          (False, False, False, False))


@tier("anywhere")
def check_library_images_have_a_store_each_and_go_when_unused() -> None:
    """A library image is NAME-DIGEST.i32, in the store of whoever loads it.

    images/lib holds the libraries apps ship, each reached by a link from
    images/X_app/Frameworks, so what is still used is read from the links
    alone; a mod's dylib is in images/mods/<id> and a library the launcher
    ships in images/system, each settled by the launch that loads it. Mod and
    shipped images used to go into images/lib under the digest alone, where
    nothing linked them: telling whether they were used meant reading and
    hashing their sources again. images is excluded from backup whole, in one
    place.
    """
    print("\nlibrary images have a store each and go when unused")
    rt = read_source("core/host/guest_runtime.mm")

    def fn(head: str) -> str:
        i = rt.index(head)
        return rt[i:rt.index("\n}\n", i)]

    name = fn("NSString* storedLibraryName(NSString* name, NSData* bytes) {")
    check("the name is NAME-, sixteen bytes of the SHA-256 in hex, .i32",
          ('stringWithFormat:@"%@-", name]' in name,
           "for (int i = 0; i < 16; ++i)" in name,
           '[out appendString:@".i32"];' in name),
          (True, True, True))
    stem = fn("static NSString* storedLibraryStem(NSString* entry) {")
    check("...and read back only from a name of that shape",
          ("base.length - dash.location - 1 != 32" in stem,
           '@"0123456789abcdef"' in stem),
          (True, True))
    build = fn("+ (void)buildImageFor:(Ios32AppEntry*)app")
    link = fn("static void linkConvertedLibrary(")
    check("a Frameworks library is named as its link is: libX for libX.dylib, X.framework",
          ("lib_name = file.stringByDeletingPathExtension;" in build,
           "lib_name = file;" in build and "linkConvertedLibrary(src, lib_name, fw_images, lib_name, &sink);" in build,
           "NSString* key = storedLibraryName(lib_name, lib);" in link,
           "[called stringByAppendingPathExtension:@\"i32\"]" in link),
          (True, True, True, True))
    check("mods and shipped libraries have stores of their own",
          ('[[userImagesRoot() stringByAppendingPathComponent:@"mods"]'
           in fn("NSString* modLibraryDirectory(NSString* identifier) {"),
           '[userImagesRoot() stringByAppendingPathComponent:@"system"]'
           in fn("NSString* systemLibraryDirectory() {")),
          (True, True))
    launch = fn("+ (BOOL)launch:(Ios32AppEntry*)app")
    check("...which the launch loads from and then clears of what it did not ask for",
          ("inject(dylibsIn(directory), modLibraryDirectory(app.identifier));" in launch,
           "openStoredLibrary(store, file.stringByDeletingPathExtension, bytes," in launch,
           "removeStoredLibrariesExcept(store, loaded, nil);" in launch,
           "openStoredLibrary(systemLibraryDirectory(), shipped.resource, bytes," in launch,
           "removeStoredLibrariesExcept(systemLibraryDirectory(), [NSSet setWithObject:entry],"
           in launch,
           "sharedLibraryDirectory()" in launch),
          (True, True, True, True, True, False))
    keep = fn("void removeStoredLibrariesExcept(")
    check("...touching only NAME-DIGEST entries, and only that NAME's when one is given",
          ("if (!stem || (name && ![comparableName(stem) isEqualToString:comparableName(name)]))"
           in keep,
           "rmdir(dir.fileSystemRepresentation);" in keep),
          (True, True))
    collect = fn("void collectUnusedLibraries() {")
    check("images/lib loses what no images/X_app/Frameworks link names",
          ('if (![app hasSuffix:@"_app"]) continue;' in collect,
           "destinationOfSymbolicLinkAtPath:" in collect,
           "if ([used containsObject:comparableName(entry)]) continue;" in collect,
           "if (!apps) return;" in collect),
          (True, True, True, True))
    i = rt.index("+ (NSArray<Ios32AppEntry*>*)catalog {")
    catalog = rt[i:rt.index("\n}\n", i)]
    remove = fn("+ (BOOL)removeApp:(Ios32AppEntry*)app error:(NSString**)error {")
    after_build = build[build.index("if (!ok) unlink(part_path.UTF8String);"):]
    check("...asked after a prune that removed a directory, a removal, and a conversion",
          ("if (pruneOrphanImages(fm, listed) && !g_building) collectUnusedLibraries();"
           in catalog,
           "if (!g_building) collectUnusedLibraries();" in remove,
           "collectUnusedLibraries();" in after_build[:600]),
          (True, True, True))
    check("...and never where it would run on every read of the list",
          catalog.index("collectUnusedLibraries();") > catalog.index("if (cached && [now isEqualToString:stamp]) return cached;"),
          True)
    prune = fn("NSUInteger pruneOrphanImages(")
    check("images/mods/<id> goes when mods/<id>/dylib holds no dylib",
          ("userModsDylibDirectory(ident)" in prune,
           'logf("ios32: removed images/mods/%s, whose dylibs are gone"' in prune),
          (True, True))
    root = fn("NSString* makeImagesRoot() {")
    check("images is excluded from backup whole, by makeImagesRoot alone",
          ("excludeFromBackup(root);" in root,
           rt.count("excludeFromBackup("),
           "makeImagesRoot();" in catalog),
          (True, 2, True))


# The image stores of core/host/guest_runtime/image_store.mm, over a directory of the check's: a conversion
# is a file written, and one of a library called "broken" fails.
_STORES_DRIVER = r"""
#import <CommonCrypto/CommonDigest.h>
#import <Foundation/Foundation.h>
#include <string>
#include <unistd.h>

struct BlockProgress {};
struct Image {
    bool open(const char* path, std::string*) { return access(path, R_OK) == 0; }
};
static NSString* g_root;
static void logf(const char*, ...) {}
static NSString* userImagesRoot() { return g_root; }
static NSString* bundleOverlaysRoot() { return [g_root stringByAppendingPathComponent:@"overlays"]; }
static void migrateSharedLibraryStore(NSFileManager*, NSString*) {}
static BOOL libraryImageIsCurrent(NSString* path) { return access(path.UTF8String, R_OK) == 0; }
static bool convertInto(NSString* path, NSData* bytes, BlockProgress*, std::string* err) {
    *err = "it did not convert";
    return ![path.lastPathComponent hasPrefix:@"broken"] && [bytes writeToFile:path atomically:NO];
}

//@@STORES@@

static void say(const char* when) {
    NSArray* there = [[NSFileManager.defaultManager contentsOfDirectoryAtPath:g_root error:nil]
        sortedArrayUsingSelector:@selector(compare:)];
    printf("%s: %s\n", when, [there componentsJoinedByString:@" "].UTF8String);
}

// What the conversion of an app does with a library it ships.
static void ships(NSString* app, NSString* name) {
    NSString* fw = [NSString stringWithFormat:@"%@/%@/Frameworks", g_root, app];
    [NSFileManager.defaultManager createDirectoryAtPath:fw withIntermediateDirectories:YES attributes:nil error:nil];
    NSData* bytes = [name dataUsingEncoding:NSUTF8StringEncoding];
    NSString* key = storedLibraryName(name, bytes);
    std::string err;
    if (storeLibrary([sharedLibraryDirectory() stringByAppendingPathComponent:key], bytes, nullptr, &err))
        symlink([@"../../lib" stringByAppendingPathComponent:key].UTF8String,
                [fw stringByAppendingPathComponent:[name stringByAppendingString:@".i32"]].UTF8String);
}

int main(int, char** argv) {
    @autoreleasepool {
        g_root = [@(argv[1]) retain];
        NSFileManager* fm = NSFileManager.defaultManager;
        sharedLibraryDirectory();
        collectUnusedLibraries();
        say("asked for");
        ships(@"A_app", @"libOne");
        ships(@"B_app", @"libOne");
        ships(@"B_app", @"libTwo");
        collectUnusedLibraries();
        say("two apps");
        [fm removeItemAtPath:[g_root stringByAppendingPathComponent:@"B_app"] error:nil];
        collectUnusedLibraries();
        say("one of them gone");
        [fm removeItemAtPath:[g_root stringByAppendingPathComponent:@"A_app"] error:nil];
        collectUnusedLibraries();
        say("both gone");
        ships(@"C_app", @"broken");
        collectUnusedLibraries();
        say("one that did not convert");
        [fm removeItemAtPath:[g_root stringByAppendingPathComponent:@"C_app"] error:nil];
        for (NSString* store in @[ systemLibraryDirectory(), modLibraryDirectory(@"com.example.app") ]) {
            NSString* entry = nil;
            std::string err;
            openStoredLibrary(store, @"libThree", [NSData dataWithBytes:"3" length:1], &entry, &err);
            removeStoredLibrariesExcept(store, [NSSet setWithObject:entry], nil);
        }
        say("a mod's and the launcher's");
        for (NSString* store in @[ systemLibraryDirectory(), modLibraryDirectory(@"com.example.app") ])
            removeStoredLibrariesExcept(store, [NSSet set], nil);
        say("neither loaded");
        // Bundle overlays, one of them named in a script whose letters a file
        // system may keep decomposed.
        NSString* kana = @"\u30ac\u30fc\u30c9";
        NSArray* made = @[ @"com.example.gone", @"com.example.here", @"com.example.up", kana ];
        for (NSString* ident in made)
            [fm createDirectoryAtPath:[bundleOverlaysRoot() stringByAppendingPathComponent:
                                          [ident stringByAppendingPathComponent:@"X.app"]]
                withIntermediateDirectories:YES attributes:nil error:nil];
        auto left = [&](const char* when) {
            NSArray* there = [fm contentsOfDirectoryAtPath:bundleOverlaysRoot() error:nil];
            NSMutableString* said = [NSMutableString string];
            for (NSString* ident in made)
                for (NSString* entry in there)
                    if ([comparableName(entry) isEqualToString:comparableName(ident)])
                        [said appendFormat:@" %@", ident == kana ? @"kana" : ident.pathExtension];
            printf("%s:%s\n", when, said.UTF8String);
        };
        pruneOrphanOverlays(fm, nil, nil);
        left("overlays, the apps not read");
        NSSet* listed = [NSSet setWithObjects:@"com.example.here", kana, nil];
        pruneOrphanOverlays(fm, listed, @"com.example.up");
        left("overlays, one app gone and one gone while it runs");
        pruneOrphanOverlays(fm, listed, nil);
        left("overlays, nothing running");
    }
}
"""


@tier("mac")
def check_a_library_store_is_there_while_it_holds_something() -> None:
    """images/lib, images/mods and images/system are each made by the first image kept there, and go with the last.

    images/lib was made whenever the list of apps was read, so it stood empty
    beside apps that ship no library, where the others are only ever there
    with something in them. The functions are the host's own, cut out and run
    over a directory of this check's.

    With them the removal of the bundle overlays of apps that are gone. An
    overlay's files are second names of the bundle's, so a bundle deleted in
    the Files app gave back none of its bytes: the crawl, which removes the
    apps it stages the same way, left 12 GB of them on three simulators.
    """
    print("\na library store is there while it holds something")
    src = read_source("core/host/guest_runtime/image_store.mm")

    def fn(head: str) -> str:
        i = src.index(head)
        return src[i:src.index("\n}\n", i) + 3]
    cut = "\n".join(fn(head) for head in (
        "NSString* sharedLibraryDirectory() {", "NSString* modLibraryDirectory(NSString* identifier) {",
        "NSString* systemLibraryDirectory() {", "NSString* storedLibraryName(NSString* name, NSData* bytes) {",
        "static NSString* comparableName(NSString* name) {", "static NSString* storedLibraryStem(NSString* entry) {",
        "bool storeLibrary(", "Image* openStoredLibrary(", "void removeStoredLibrariesExcept(",
        "void collectUnusedLibraries() {", "void pruneOrphanOverlays("))
    with tempfile.TemporaryDirectory() as tmp:
        program, exe, images = Path(tmp) / "stores.mm", Path(tmp) / "stores", Path(tmp) / "images"
        program.write_text(_STORES_DRIVER.replace("//@@STORES@@", cut))
        images.mkdir()
        built = subprocess.run(["xcrun", "clang++", "-std=c++17", "-fno-objc-arc", "-w", "-framework", "Foundation",
                                "-o", str(exe), str(program)], capture_output=True, text=True, timeout=300)
        check("the host's functions compile on their own", (built.returncode, built.stderr[-500:]), (0, ""))
        if built.returncode:
            return
        ran = subprocess.run([str(exe), str(images)], capture_output=True, text=True, timeout=60)
    check("each store is there from its first image to its last, and not for having been asked for",
          ran.stdout.splitlines(),
          ["asked for: ", "two apps: A_app B_app lib", "one of them gone: A_app lib", "both gone: ",
           "one that did not convert: C_app", "a mod's and the launcher's: mods system", "neither loaded: ",
           "overlays, the apps not read: gone here up kana",
           "overlays, one app gone and one gone while it runs: here up kana",
           "overlays, nothing running: here kana"])


_LOOSE_MAIN = r"""
static NSData* executableBytes(NSString* path, NSString*) { return [NSData dataWithContentsOfFile:path]; }

//@@LINKS@@

static void put(NSString* bundle, NSString* file, const void* bytes, size_t n) {
    NSString* at = [bundle stringByAppendingPathComponent:file];
    [NSFileManager.defaultManager createDirectoryAtPath:at.stringByDeletingLastPathComponent
                            withIntermediateDirectories:YES attributes:nil error:nil];
    [[NSData dataWithBytes:bytes length:n] writeToFile:at atomically:NO];
}

int main(int, char** argv) {
    @autoreleasepool {
        g_root = [@(argv[1]) retain];
        NSFileManager* fm = NSFileManager.defaultManager;
        NSString* bundle = [@(argv[2]) stringByAppendingPathComponent:@"X.app"];
        const uint32_t dylib[] = {0xFEEDFACE, 12, 9, 6, 1}, loadable[] = {0xFEEDFACE, 12, 9, 8, 2},
                       program[] = {0xFEEDFACE, 12, 9, 2}, wide[] = {0xFEEDFACF, 0x0100000C, 0, 6},
                       fat[] = {0xBEBAFECA, 0x02000000, 0, 0}, elf[] = {0x464C457F, 0x00010101, 0, 0};
        put(bundle, @"one.dylib", dylib, sizeof dylib);
        put(bundle, @"modules/deep/two.SO", loadable, sizeof loadable);
        put(bundle, @"modules/both.dylib", fat, sizeof fat);
        put(bundle, @"modules/program.dylib", program, sizeof program);
        put(bundle, @"modules/wide.dylib", wide, sizeof wide);
        put(bundle, @"modules/other.so", elf, sizeof elf);
        put(bundle, @"modules/short.dylib", dylib, 6);
        put(bundle, @"modules/one.txt", dylib, sizeof dylib);
        put(bundle, @"PlugIns/P.appex/its.dylib", dylib, sizeof dylib);
        NSArray<NSString*>* loose = looseLibraries(bundle);
        printf("found: %s\n", [loose componentsJoinedByString:@" "].UTF8String);

        NSString* images = imageDirectoryFor(bundle);
        NSString* links = [images stringByAppendingPathComponent:@"Libraries"];
        [fm createDirectoryAtPath:images withIntermediateDirectories:YES attributes:nil error:nil];
        printf("an image alone: %d\n", librariesAreCurrent(bundle));
        [fm createDirectoryAtPath:links withIntermediateDirectories:YES attributes:nil error:nil];
        for (NSString* file in loose)
            linkConvertedLibrary([bundle stringByAppendingPathComponent:file],
                                 file.lastPathComponent.stringByDeletingPathExtension, links, file, nullptr);
        collectUnusedLibraries();
        // Each link read through, for what it leads to.
        for (NSString* file in loose) {
            NSString* link = [links stringByAppendingPathComponent:[file stringByAppendingString:@".i32"]];
            printf("%s: %d\n", file.UTF8String,
                   [[NSData dataWithContentsOfFile:link]
                       isEqualToData:[NSData dataWithContentsOfFile:[bundle stringByAppendingPathComponent:file]]]);
        }
        printf("converted: %d\n", librariesAreCurrent(bundle));
        NSString* lib = [g_root stringByAppendingPathComponent:@"lib"];
        for (NSString* entry in [fm contentsOfDirectoryAtPath:lib error:nil])
            if ([entry hasPrefix:@"two"]) [fm removeItemAtPath:[lib stringByAppendingPathComponent:entry] error:nil];
        printf("one image gone: %d\n", librariesAreCurrent(bundle));
        [fm removeItemAtPath:images error:nil];
        collectUnusedLibraries();
        printf("the app gone: %d\n", [fm fileExistsAtPath:lib]);

        // An app with none, whose image is of before they were looked for: asked once.
        NSString* plain = [@(argv[2]) stringByAppendingPathComponent:@"Y.app"];
        put(plain, @"a.txt", dylib, sizeof dylib);
        [fm createDirectoryAtPath:imageDirectoryFor(plain) withIntermediateDirectories:YES attributes:nil error:nil];
        const BOOL first = librariesAreCurrent(plain);
        printf("none: %d, looked for again: %d\n", first,
               ![fm fileExistsAtPath:[imageDirectoryFor(plain) stringByAppendingPathComponent:@"Libraries"]]);
    }
}
"""


@tier("mac")
def check_a_library_elsewhere_in_the_bundle_is_converted_too() -> None:
    """A library an app opens itself may lie anywhere in its bundle, and is converted with the app.

    One game keeps its modules beside its levels and a collection of
    emulators keeps its cores in a directory of its own; neither is in
    Frameworks, and dlopen found no image of them. What is no 32-bit ARM
    library is left: some archives carry another system's, under the same
    extension.
    """
    print("\na library elsewhere in the bundle is converted with the app")
    src = read_source("core/host/guest_runtime/image_store.mm")
    install = read_source("core/host/guest_runtime/runtime_catalog_install.mm")

    def fn(head: str, text: str = src) -> str:
        i = text.index(head)
        return text[i:text.index("\n}\n", i) + 3]
    places = read_source("core/host/guest_runtime/bundles_mods.mm")
    stores = "\n".join([fn("NSString* imageDirectoryName(NSString* bundle_name) {", places),
                        fn("NSString* imageDirectoryFor(NSString* bundle_dir) {", places)] + [fn(head) for head in (
        "NSArray<NSString*>* looseLibraries(NSString* bundle_dir) {", "NSString* sharedLibraryDirectory() {",
        "NSString* storedLibraryName(NSString* name, NSData* bytes) {",
        "static NSString* comparableName(NSString* name) {", "bool storeLibrary(",
        "void collectUnusedLibraries() {", "BOOL librariesAreCurrent(NSString* bundle_dir) {")])
    prelude = _STORES_DRIVER[:_STORES_DRIVER.index("static void say(")]
    program_text = (prelude.replace("//@@STORES@@", stores)
                    + _LOOSE_MAIN.replace("//@@LINKS@@", fn("static void linkConvertedLibrary(", install)))
    with tempfile.TemporaryDirectory() as tmp:
        program, exe = Path(tmp) / "loose.mm", Path(tmp) / "loose"
        images, apps = Path(tmp) / "images", Path(tmp) / "apps"
        program.write_text(program_text)
        images.mkdir()
        apps.mkdir()
        built = subprocess.run(["xcrun", "clang++", "-std=c++17", "-fno-objc-arc", "-w", "-framework", "Foundation",
                                "-o", str(exe), str(program)], capture_output=True, text=True, timeout=300)
        check("the host's functions compile on their own", (built.returncode, built.stderr[-500:]), (0, ""))
        if built.returncode:
            return
        ran = subprocess.run([str(exe), str(images), str(apps)], capture_output=True, text=True, timeout=60)
    check("every 32-bit ARM library outside Frameworks and PlugIns is found, linked under its path, and collected "
          "with its app",
          ran.stdout.splitlines(),
          ["found: modules/both.dylib modules/deep/two.SO one.dylib", "an image alone: 0",
           "modules/both.dylib: 1", "modules/deep/two.SO: 1", "one.dylib: 1", "converted: 1",
           "one image gone: 0", "the app gone: 0", "none: 1, looked for again: 0"])


@tier("anywhere")
def check_the_image_store_compares_names_precomposed() -> None:
    """Every set of file names in the image store is built and asked in NFC.

    NSFileManager writes a name decomposed, and a listing gives it back that
    way, while a bundle's own name is usually precomposed. A bundle named with
    a voiced kana had its fresh image directory removed by the catalog as the
    image of an app that was gone, and its launch found no image.
    """
    print("\nthe image store compares names precomposed")
    rt = read_source("core/host/guest_runtime.mm")

    def fn(head: str) -> str:
        i = rt.index(head)
        return rt[i:rt.index("\n}\n", i)]

    check("comparableName is the precomposed form",
          "return name.precomposedStringWithCanonicalMapping;"
          in fn("static NSString* comparableName(NSString* name) {"), True)
    prune = fn("NSUInteger pruneOrphanImages(")
    check("pruneOrphanImages builds and asks its set through it",
          ("[wanted addObject:comparableName(imageDirectoryName(name))];" in prune,
           "[wanted containsObject:comparableName(entry)]" in prune),
          (True, True))
    keep = fn("void removeStoredLibrariesExcept(")
    collect = fn("void collectUnusedLibraries() {")
    check("...and so do removeStoredLibrariesExcept and collectUnusedLibraries",
          ("for (NSString* k in keep) [kept addObject:comparableName(k)];" in keep,
           "if ([kept containsObject:comparableName(entry)]) continue;" in keep,
           "[used addObject:comparableName(target.lastPathComponent)];" in collect),
          (True, True, True))
    # The log line that named the directory was itself unreadable: NSLogv reads
    # %s in the system's 8-bit encoding.
    log = fn("void logf(const char* fmt, ...) {")
    check("logf formats with vasprintf and logs the result as UTF-8",
          ("vasprintf(&text, fmt, ap)" in log, "encoding:NSUTF8StringEncoding" in log,
           "NSLogv(" in log),
          (True, True, False))

@tier("anywhere")
def check_images_live_outside_the_bundle() -> None:
    """An app's image is images/X_app/guest.i32 and its libraries' are images/lib/NAME-DIGEST.i32.

    The bundle is left as the person put it: X.app is the app and nothing
    else, which is why the image directory is X_app. A replaced bundle is
    noticed by the SHA-256 of its executable, recorded at conversion and
    compared only once the size or time has moved. The library store is flat,
    and each entry is checked for this host's format and lowering the way an
    app's image is -- the old lib/vN only retired the store on a format change
    and never removed a retired one, and a lowering bump left every library
    image stale. Images an earlier host wrote into a bundle are moved out.
    """
    print("\nimages live outside the bundle")
    rt = read_source("core/host/guest_runtime.mm")

    def fn(head: str) -> str:
        i = rt.index(head)
        return rt[i:rt.index("\n}\n", i)]

    name = fn("NSString* imageDirectoryName(NSString* bundle_name) {")
    check("X.app's image directory is X_app, under images of the host's own directory, the launcher's Documents",
          ('stringByAppendingString:@"_app"' in name,
           'return [hostStore() stringByAppendingPathComponent:@"images"];'
           in fn("NSString* userImagesRoot() {")
           and "return NSSearchPathForDirectoriesInDomains(NSDocumentDirectory," in fn("NSString* hostStore() {"),
           'stringByAppendingPathComponent:@"guest.i32"]' in fn("NSString* imagePathFor(")),
          (True, True, True))
    build = fn("+ (void)buildImageFor:(Ios32AppEntry*)app")
    link = fn("static void linkConvertedLibrary(")
    check("the build writes there, links libraries from images/X_app/Frameworks and /Libraries to ../../lib",
          ("NSString* final_path = imagePathFor(app.directory);" in build,
           '[image_dir stringByAppendingPathComponent:@"Frameworks"]' in build,
           '[image_dir stringByAppendingPathComponent:@"Libraries"]' in build,
           build.count("linkConvertedLibrary("),
           '[@"../../lib" stringByAppendingPathComponent:key]' in link,
           "lib/v%u" in rt,
           "if (!storeLibrary(shared, lib, progress, &lib_err)) {" in link),
          (True, True, True, 2, True, False, True))
    check("...and records the SHA-256 of the executable it was built from, as the file has it",
          ("NSData* stored = [NSData dataWithContentsOfFile:exe" in build,
           "recordImageSource(app.directory, exe, stored ? sha256Hex(stored) : nil);" in build), (True, True))
    match = fn("BOOL imageMatchesBundle(NSString* bundle_dir, NSString* exe) {")
    check("a size and time that match are trusted; otherwise the digest decides",
          ("if (same_name && same_size && fabs(now - then) < 1.0) return YES;" in match,
           "if ([have isEqualToString:want]) {" in match,
           "recordImageSource(bundle_dir, exe, nil);" in match),
          (True, True, True))
    lib = fn("BOOL libraryImageIsCurrent(NSString* path) {")
    check("a library image is current only at this host's format and lowering",
          "return hdr.image.version == ios32::kImageVersion &&\n"
          "           hdr.image.lowering == ios32::kLoweringRevision;" in lib, True)
    head = fn("BOOL readImageHeader(NSString* path, ios32::PackedImageHeader* out) {")
    check("...and an image that is not packed as this host packs one is none, an app's and a library's alike",
          ('memcmp(head.bytes, "IOS32PAK", 8) != 0) return NO;' in head,
           "return out->version == ios32::kPackedVersion;" in head,
           "if (!readImageHeader(path, &hdr)) return NO;" in lib,
           "if (!readImageHeader(path, &packed)) return NO;"
           in fn("BOOL imageIsCurrent(NSString* path, NSString* binary) {")), (True,) * 4)
    libs = fn("BOOL librariesAreCurrent(NSString* bundle_dir) {")
    check("an image with no Frameworks directory, beside a bundle that ships a library, is stale",
          ("if (!links) {" in libs,
           '[bundle_dir stringByAppendingPathComponent:@"Frameworks"]' in libs,
           '[f.pathExtension isEqualToString:@"framework"]' in libs),
          (True, True, True))
    build_fw = build[build.index("if (ok) {\n                NSString* fw ="):]
    check("...which the conversion always makes, before its first library",
          build_fw.index("createDirectoryAtPath:fw_images")
          < build_fw.index("for (NSString* file in files) {"), True)
    store = fn("NSString* sharedLibraryDirectory() {")
    check("the library store is images/lib, flat, beside the X_app directories",
          'dir = [[userImagesRoot() stringByAppendingPathComponent:@"lib"] retain];' in store,
          True)
    check("...which pruning never takes for an app's directory",
          'if (![entry hasSuffix:@"_app"] || [wanted containsObject:comparableName(entry)]) continue;'
          in fn("NSUInteger pruneOrphanImages("), True)
    i = rt.index("+ (NSArray<Ios32AppEntry*>*)catalog {")
    catalog = rt[i:rt.index("\n}\n", i)]
    # The migration lines (sharedLibraryDirectory and moveImagesOutOfBundles
    # before the stamp) go with the migrations; see check_migrations_are_in_one_place.
    check("the catalog asks all three questions, then prunes",
          ("!librariesAreCurrent(dir)" in catalog,
           "if (pruneOrphanImages(fm, listed) && !g_building) collectUnusedLibraries();"
           in catalog,
           catalog.index("sharedLibraryDirectory();")
           < catalog.index("moveImagesOutOfBundles(fm, user_root);")
           < catalog.index("NSString* now = userAppsStamp(fm, user_root);")),
          (True, True, True))
    launch = fn("+ (BOOL)launch:(Ios32AppEntry*)app")
    check("the launch, the stamp and removal all use images/X_app",
          ("std::string image_path = imagePathFor(app.directory).UTF8String;" in launch,
           '[imageDirectoryFor(app.directory) stringByAppendingPathComponent:@"Frameworks"]'
           in launch,
           "for (NSString* p in @[dir, imagePathFor(dir)]) {" in rt,
           "removeItemAtPath:imageDirectoryFor(app.directory) error:nil];"
           in fn("+ (BOOL)removeApp:(Ios32AppEntry*)app error:(NSString**)error {")),
          (True, True, True, True))
    check("...and nothing still looks for an image inside the bundle",
          'stringByAppendingPathComponent:@"guest.i32"].UTF8String' in rt, False)
    model = read_source("ios32/LauncherModel.swift")
    check("re-conversion deletes the image where it now is",
          "try FileManager.default.removeItem(at: URL(fileURLWithPath: app.convertedImagePath))"
          in model, True)
    from tools.compat import crawl
    check("the crawl stages an image where the launcher looks",
          (str(crawl.image_dir(Path("/d"), "X.app")), str(crawl.image_dir(Path("/d"), "X_app.app"))),
          ("/d/Documents/images/X_app", "/d/Documents/images/X_app_app"))


def _stops_threads_by_port(data: bytes, rule: str) -> bool:
    """stopsThreadsByPort (core/host/guest_runtime/guest_info.mm), asked of an executable's bytes as the builders
    read them: the slice tools/m32/macho.py picks, the marks in its own __TEXT, and its imports. The marks are
    read out of the rule's source, so that the two cannot look for different strings."""
    at = rule.index("kMarks[] = {")
    marks = [m.encode() for m in re.findall(r'"([^"]+)"', rule[at:rule.index("};", at)])]
    boehm = re.search(r'kBoehm\[\] = "([^"]+)";', rule).group(1).encode()
    mo = MachO(data)
    seg = mo.segment("__TEXT")
    if seg is None or not seg.vmsize:
        return False
    text = mo.read(seg.vmaddr, min(seg.vmsize, seg.filesize))
    if any(m in text for m in marks):
        return True
    if boehm not in text:
        return False
    return any(b.symbol == "_thread_get_state" for b in mo.binds())


@tier("local")
def check_ports_follow_the_collector() -> None:
    """An app that carries Boehm's Darwin stop-the-world gets Mach ports of its own, for that and nothing else.

    That collector finds itself among its thread records by comparing ports, so
    the constant port pairs its own sp with every record's stack top: a guest
    answered that way scans from one stack to another and faults past the call
    area. Apps measured to need the ports were once named in a list of bundle
    identifiers, one at a time; the private overlay's fixture-values.toml keeps
    which they were. Each of them carries the code, and the staged apps that
    carry it are exactly those -- so the rule answers every one of them as the
    list did, and the list is gone. This is the check of that: the rule, asked
    of each one's own executable as the builders read it, and each one's
    identifier, asked of the bridge with no collector behind it
    (check_an_identifier_alone_turns_no_ports_on).
    """
    print("\nports follow the collector")
    objc = read_source("core/src/bridge/objc_bridge.mm")
    runtime = read_source("core/host/guest_runtime.mm")
    check("the launch asks the image", "stopsThreadsByPort(*s->memory, *s->loader)" in runtime
          and '        "thread_get_state failed",' in runtime, True)
    # And an embedded JavaScriptCore, whose MachineStackMarker stops its
    # registered threads the same way and CRASH()es when thread_get_state is
    # refused: Titanium's TiCore is one.
    check("...and a JavaScriptCore of the app's own is the same kind of collector",
          '"garbage collection failed because thread_get_state returned an error",'
          in runtime, True)
    # It reads every thread that ever entered JavaScript, including a
    # framework thread whose callback has ended: that context runs no guest
    # code, so it is granted the stop and reads as an empty stack.
    check("...and a context running no guest code reads as an empty stack",
          ("if (!t->interpreter || t->done) {" in objc
           and "c.sp() = kGuestStackTop;" in objc
           and objc.count("if (!t->interpreter || t->done) {") == 2), True)
    check("...and the answer turns the ports on",
          "g_mach_threads.store(stops_threads_by_port ? 1 : 0, std::memory_order_relaxed);" in objc, True)
    # And a Boehm built without its abort messages: GC_LOOP_ON_ABORT in the
    # app's own __TEXT and an import of thread_get_state. A MonoTouch collector
    # built this way skips a refused thread instead of aborting, so its
    # collections free what only another thread's stack holds.
    rule = runtime[runtime.index("bool stopsThreadsByPort(const GuestMemory& memory, const Loader& loader) {"):]
    rule = rule[:rule.index("\n}\n")]
    check("...and a Boehm with no abort messages that imports thread_get_state",
          ('static const char kBoehm[] = "GC_LOOP_ON_ABORT";' in rule,
           'im.symbol == "_thread_get_state"' in rule,
           rule.index("if (!boehm) return false;") <
           rule.index("for (const Import& im : loader.imports())")),
          (True, True, True))
    measured = fixture_values("check_ports_follow_the_collector")
    if measured is None:
        return
    listed = set(measured["measured"])
    # Each identifier was enough, once, to turn the ports on whatever the
    # image carried. Now it is only the name in the log line.
    if M32RUN.exists():
        from tests.checks.objc_objects import _mach_ports_for  # noqa: PLC0415
        said = _mach_ports_for(*sorted(listed))
        check("no measured app's identifier turns the ports on by itself, and its collector does",
              {k: said.get(k) for k in sorted(listed)}, {k: ("constant", "own") for k in sorted(listed)})
    carries = set()
    answered = {}
    seen = 0
    for d in sorted(ROOT.glob("apps/**/*.app")):
        try:
            info = plistlib.loads((d / "Info.plist").read_bytes())
        except Exception:
            continue
        exe = d / str(info.get("CFBundleExecutable", d.stem))
        if not exe.is_file():
            continue
        seen += 1
        data = exe.read_bytes()
        if b"thread_get_state failed" in data:
            carries.add(info.get("CFBundleIdentifier"))
        if info.get("CFBundleIdentifier") in listed:
            answered[info.get("CFBundleIdentifier")] = _stops_threads_by_port(data, rule)
    if seen < 20:
        print("  \033[33mskip\033[0m the staged apps are not here")
        return
    check("the staged apps that carry the collector are the ones measured", carries, listed)
    check("...and the rule, asked of each one's own executable, gives each of them the ports",
          answered, {k: True for k in listed})


@tier("anywhere")
def check_the_dump_says_why_a_view_ignores_a_drag() -> None:
    """"It does not scroll" and "it does not respond" have several answers.

    They look identical from outside and need completely different fixes:
    scrolling switched off, a content size no bigger than the view, a view that
    takes no touches at all, or a recogniser one level up that takes the drag
    before the view under the finger sees a -touchesMoved:. The walk printed
    frames and colours and none of those four.

    The lines added here can say that none of the four is the answer -- a text
    view that is scroll-enabled, whose content is taller than it is, that is
    not deaf, and whose only pan is its own UIScrollViewPanGestureRecognizer,
    enabled. Which is worth as much as a fix would have been, because every one
    of those was a plausible cause and each would have been guessed at in turn.

    The sheet presentation controller's exterior pan is the case this project
    has already been caught by once, and naming recognisers rather than
    counting them is what would have found it in one look.
    """
    src = read_source("core/host/guest_runtime.mm")
    walk = src[src.index("void dumpViewTree("):]
    walk = walk[:walk.index("\nvoid dumpGuestWindows()")]
    check("a view that takes no touches says so", '@" deaf"' in walk, True)
    check("...and a scroll view says whether it can scroll",
          "sv.scrollEnabled" in walk and "sv.contentSize" in walk, True)
    check("...and where it is scrolled to, which a stuck one answers",
          "sv.contentOffset" in walk, True)
    check("...and a text view says whether anything drives its pan",
          "tv.selectable" in walk, True)
    # And who it answers to. A scroll view drives its delegate on every step of
    # a drag, and when that delegate is the guest those are sends into an
    # interpreter -- so whether there is one is the first thing to know about a
    # scroll that does not happen.
    check("...and which delegate it drives", "sv.delegate" in walk, True)
    # And a frame and a bounds that disagree, which means a transform. Every
    # question about what fits inside a view -- a scroll view's content, a hit
    # test's rectangle -- is asked in the bounds, and a frame alone cannot say
    # what they are.
    check("...and a bounds that differs from the frame",
          "CGSizeEqualToSize(v.bounds.size, f.size)" in walk, True)
    # Named by object_getClassName, which sends nothing: a recogniser is often
    # the guest's own class. See check_the_view_dump_asks_a_guests_view_nothing.
    check("...and every recogniser is named, not counted",
          "gestureRecognizers" in walk and "object_getClassName(r)" in walk,
          True)
    check("...with the ones that are switched off marked",
          '"(off)"' in walk, True)



@tier("anywhere")
def check_the_host_diagnostics_ask_the_guests_objects_nothing() -> None:
    """The host's own log lines and dumps name a guest's object without a send.

    The bridge's were audited after a log line's question killed an app (see
    check_log_lines_ask_the_guests_objects_nothing); the host side had the
    same shapes. Twenty-seven class names asked for with -class in the view
    dumps and the orientation lines -- every one only for a line, so none is
    kept -- and, in the dumps, -isKindOfClass:, -respondsToSelector:, KVC
    that ran a guest view's own -text and asked whatever came back its
    -UTF8String, a colour's -description, a recogniser's -isEnabled, a scroll
    view's own getters, a film layer looked for by -respondsToSelector:,
    -containsObject: (which asks every window -isEqual:), and an uncaught
    exception's -class, -description and -respondsToSelector:. Each now walks
    the class, names it with object_getClassName, reads the method lists, or
    asks through framework_object.h.
    """
    print("\nthe host's diagnostics ask the guest's objects nothing")
    unit = read_source("core/host/guest_runtime.mm")
    # Nothing is kept: every one of them was a log line's.
    check("no class is asked its name with a send anywhere in the host's unit",
          re.findall(r"class_getName\(\[[^\n]*? class\]\)", unit), [])
    check("...which includes the rule",
          '#include "ios32/framework_object.h"' in unit, True)
    walk = unit[unit.index("void dumpViewTree("):]
    walk = walk[:walk.index("\nvoid dumpGuestWindows()")]
    check("the view walk asks no kind, no response and nothing by KVC",
          [w for w in ("isKindOfClass:", "respondsToSelector:", "valueForKey:",
                       ".description.UTF8String", " class])") if w in walk], [])
    check("...finds a scroll view, a text view and a film's layer by the class chain",
          [f"ios32::objectOfKind({a}" in walk
           for a in ("v, UIScrollView.class)", "v, UITextView.class)", "sub, AVPlayerLayer.class)",
                     "sub.delegate, UIView.class)", "c.delegate, UIView.class)")],
          [True] * 5)
    check("...and asks what only some views have through the rule",
          ("ios32::frameworkMethodsOfKind(v, UIView.class, {sel})" in walk,
           "ios32::frameworkMethodsOfKind(r, UIGestureRecognizer.class," in walk,
           "ios32::frameworkObjectToAsk(c, UIColor.class, {@selector(description)})" in walk,
           "ios32::frameworkUTF8(s)" in walk),
          (True, True, True, True))
    windows = unit[unit.index("void dumpGuestWindows()"):]
    windows = windows[:windows.index("\n}\n")]
    check("a guest's window is found in its scene's list by identity, not -isEqual:",
          ("containsObject:w]" in windows, "indexOfObjectIdenticalTo:w" in windows),
          (False, True))
    at = unit.find("void reportUncaughtObjCException(id ex) {")
    report = unit[at:unit.index("\nvoid hookSignalsOnce()")] if at >= 0 else ""
    hook = unit[unit.index("void hookSignalsOnce() {"):]
    hook = hook[:hook.index("\n}\n")]
    check("an uncaught exception is reported without asking it anything it may answer",
          ("reportUncaughtObjCException(ex);" in hook, "[ex class]" in unit,
           "[ex description]" in unit, "respondsToSelector:" in report,
           "ios32::exceptionForTheLog(ex)" in report,
           "ios32::frameworkMethodsOfKind(ex, NSException.class, {@selector(callStackSymbols)})"
           in report),
          (True, False, False, False, True, True))
    watch = unit[unit.index('if (getenv("IOS32_ANIMWATCH")) {'):]
    watch = watch[:watch.index('logf("ios32: animwatch: watching')]
    check("the animation watch reads a delegate's methods and walks its class",
          ("[delegate respondsToSelector:" in watch, "isKindOfClass:" in watch,
           "ios32::listedImplementation(" in watch,
           "ios32::objectOfKind(layer.delegate, UIView.class)" in watch),
          (False, False, True, True))


_HOST_DUMP_DRIVER = r"""// Plays the guest to the host's view dump and uncaught-exception report, cut
// out of core/host/guest_runtime/diagnostics.mm as they stand: views, a
// recogniser, a scroll view's delegate, a layer and its delegate, a colour
// and exceptions of classes made at run time, as the bridge makes every class
// of the guest's, each method of its own writing down that it was sent.
#import <AVFoundation/AVFoundation.h>
#import <QuartzCore/QuartzCore.h>
#import <UIKit/UIKit.h>
#include <objc/message.h>
#include <objc/runtime.h>

#include <cstdarg>
#include <cstdio>
#include <string>
#include <vector>

#include "ios32/framework_object.h"

static bool g_watching = false;
static std::vector<std::string> g_sent;

static void logf(const char* fmt, ...) {
    va_list ap;
    va_start(ap, fmt);
    vprintf(fmt, ap);
    va_end(ap);
    printf("\n");
    fflush(stdout);
}

static void noteSent(id self, SEL sel) {
    if (!g_watching) return;
    g_sent.push_back(std::string("-") + sel_getName(sel) + " to " + object_getClassName(self));
}

// A class of the guest's: made at run time, so in no image.
static Class guestClass(const char* name, Class super) {
    Class c = objc_allocateClassPair(super, name, 0);
    objc_registerClassPair(c);
    return c;
}

// The guest's own method for `sel`, which writes down that it was sent and
// then answers as the class above would.
static void overrideNoting(Class c, SEL sel) {
    Class super = class_getSuperclass(c);
    Method m = class_getInstanceMethod(super, sel);
    const char* types = method_getTypeEncoding(m);
    IMP imp = nullptr;
    if (sel == @selector(class)) {
        imp = imp_implementationWithBlock(^Class(id self) {
            noteSent(self, @selector(class));
            return class_getSuperclass(object_getClass(self));
        });
    } else if (sel == @selector(description)) {
        imp = imp_implementationWithBlock(^id(id self) {
            noteSent(self, @selector(description));
            return @"THE GUEST'S DESCRIPTION";
        });
    } else if (sel == @selector(isKindOfClass:) || sel == @selector(respondsToSelector:) ||
               sel == @selector(isEqual:)) {
        IMP above = class_getMethodImplementation(super, sel);
        imp = imp_implementationWithBlock(^BOOL(id self, id arg) {
            noteSent(self, sel);
            return ((BOOL(*)(id, SEL, id))above)(self, sel, arg);
        });
    } else if (sel == @selector(reason) || sel == @selector(name)) {
        imp = imp_implementationWithBlock(^id(id self) {
            noteSent(self, sel);
            return @"THE GUEST'S OWN ANSWER";
        });
    } else if (sel == @selector(isEnabled)) {
        imp = imp_implementationWithBlock(^BOOL(id self) {
            noteSent(self, @selector(isEnabled));
            return YES;
        });
    } else if (sel == @selector(contentOffset)) {
        imp = imp_implementationWithBlock(^CGPoint(id self) {
            noteSent(self, @selector(contentOffset));
            return CGPointZero;
        });
    }
    class_addMethod(c, sel, imp, types);
}

// A method of the guest's own that no framework class has, answering an
// object that is no string -- as a view of its own with a -text or -image
// might.
static void ownMethod(Class c, SEL sel) {
    class_addMethod(c, sel, imp_implementationWithBlock(^id(id self) {
                        noteSent(self, sel);
                        return @42;
                    }),
                    "@@:");
}

//@@CUT@@

int main() {
    @autoreleasepool {
        // A view of the guest's that answers every question the dump used to
        // put to it with its own code, and has a -text of its own whose answer
        // is a number.
        Class GuestView = guestClass("GuestView", [UIView class]);
        for (SEL s : {@selector(class), @selector(description), @selector(isKindOfClass:),
                      @selector(respondsToSelector:), @selector(isEqual:)})
            overrideNoting(GuestView, s);
        ownMethod(GuestView, @selector(text));
        ownMethod(GuestView, @selector(textColor));
        Class GuestImageHolder = guestClass("GuestImageHolder", [UIView class]);
        ownMethod(GuestImageHolder, @selector(image));
        Class GuestLabel = guestClass("GuestLabel", [UILabel class]);
        Class GuestOwnTextLabel = guestClass("GuestOwnTextLabel", [UILabel class]);
        ownMethod(GuestOwnTextLabel, @selector(text));
        Class GuestImageView = guestClass("GuestImageView", [UIImageView class]);
        Class GuestScroll = guestClass("GuestScroll", [UIScrollView class]);
        Class GuestOwnScroll = guestClass("GuestOwnScroll", [UIScrollView class]);
        overrideNoting(GuestOwnScroll, @selector(contentOffset));
        Class GuestDelegate = guestClass("GuestDelegate", [NSObject class]);
        for (SEL s : {@selector(class), @selector(description), @selector(isKindOfClass:)})
            overrideNoting(GuestDelegate, s);
        Class GuestPan = guestClass("GuestPan", [UIPanGestureRecognizer class]);
        overrideNoting(GuestPan, @selector(class));
        overrideNoting(GuestPan, @selector(isEnabled));
        Class GuestTap = guestClass("GuestTap", [UITapGestureRecognizer class]);
        Class GuestLayer = guestClass("GuestLayer", [CALayer class]);
        ownMethod(GuestLayer, @selector(player));
        overrideNoting(GuestLayer, @selector(class));
        // A colour of the guest's class below the one UIKit makes an RGB colour
        // of, with a -description of its own.
        Class GuestColour = guestClass(
            "GuestColour", object_getClass([UIColor colorWithRed:0.5 green:0.5 blue:0.5
                                                           alpha:1]));
        overrideNoting(GuestColour, @selector(description));

        UIView* root = [[GuestView alloc] initWithFrame:CGRectMake(0, 0, 320, 480)];
        UILabel* label = [[GuestLabel alloc] initWithFrame:CGRectMake(0, 0, 100, 20)];
        label.text = @"framework text";
        [root addSubview:label];
        UILabel* own = [[GuestOwnTextLabel alloc] initWithFrame:CGRectMake(0, 20, 100, 20)];
        [root addSubview:own];
        UIGraphicsBeginImageContext(CGSizeMake(3, 2));
        UIImage* picture = UIGraphicsGetImageFromCurrentImageContext();
        UIGraphicsEndImageContext();
        UIImageView* iv = [[GuestImageView alloc] initWithImage:picture];
        [root addSubview:iv];
        UIView* holder = [[GuestImageHolder alloc] initWithFrame:CGRectMake(0, 40, 10, 10)];
        [root addSubview:holder];
        UIScrollView* sv = [[GuestScroll alloc] initWithFrame:CGRectMake(0, 60, 100, 100)];
        sv.contentSize = CGSizeMake(100, 400);
        id delegate = [[GuestDelegate alloc] init];
        sv.delegate = delegate;
        [root addSubview:sv];
        UIScrollView* own_scroll =
            [[GuestOwnScroll alloc] initWithFrame:CGRectMake(0, 160, 100, 100)];
        [root addSubview:own_scroll];
        UIPanGestureRecognizer* pan = [[GuestPan alloc] initWithTarget:nil action:nil];
        [root addGestureRecognizer:pan];
        UITapGestureRecognizer* tap = [[GuestTap alloc] initWithTarget:nil action:nil];
        tap.enabled = NO;
        [root addGestureRecognizer:tap];
        // A label of the framework's own class whose ink is the guest's colour.
        UILabel* inked = [[UILabel alloc] initWithFrame:CGRectMake(0, 340, 100, 20)];
        inked.text = @"inked";
        inked.textColor = [[GuestColour alloc] initWithRed:0.5 green:0.5 blue:0.5 alpha:1];
        [root addSubview:inked];
        CALayer* drawn = [[GuestLayer alloc] init];
        drawn.frame = CGRectMake(5, 5, 50, 50);
        drawn.delegate = delegate;
        [root.layer addSublayer:drawn];
        UIView* plain = [[UIView alloc] initWithFrame:CGRectMake(0, 320, 10, 10)];
        plain.backgroundColor = UIColor.redColor;
        [root addSubview:plain];

        g_sent.clear();
        g_watching = true;
        @try {
            dumpViewTree(root, 0);
            printf("dump: finished\n");
        } @catch (NSException* e) {
            printf("dump: raised %s: %s\n", object_getClassName(e), e.reason.UTF8String);
        }
        g_watching = false;
        for (const std::string& s : g_sent) printf("dump sent: %s\n", s.c_str());
        fflush(stdout);

        // The uncaught report and the caught exception's reason.
        Class GuestException = guestClass("GuestException", [NSException class]);
        for (SEL s : {@selector(class), @selector(description), @selector(reason),
                      @selector(name), @selector(respondsToSelector:)})
            overrideNoting(GuestException, s);
        Class GuestPlainException = guestClass("GuestPlainException", [NSException class]);
        Class GuestThing = guestClass("GuestThing", [NSObject class]);
        for (SEL s : {@selector(class), @selector(description), @selector(respondsToSelector:)})
            overrideNoting(GuestThing, s);
        id answering = [[GuestException alloc] initWithName:@"GuestName"
                                                     reason:@"the guest's reason"
                                                   userInfo:nil];
        id plain_exc = [[GuestPlainException alloc] initWithName:@"PlainName"
                                                          reason:@"a plain reason"
                                                        userInfo:nil];
        id nameless = [[GuestPlainException alloc] initWithName:@"OnlyAName"
                                                         reason:nil
                                                       userInfo:nil];
        id thing = [[GuestThing alloc] init];
        g_sent.clear();
        g_watching = true;
        reportUncaughtObjCException(answering);
        reportUncaughtObjCException(plain_exc);
        reportUncaughtObjCException(thing);
        reportUncaughtObjCException(@"a framework string thrown");
        printf("told: %s\n", ios32::exceptionForTheLog(answering).UTF8String);
        printf("told: %s\n", ios32::exceptionForTheLog(plain_exc).UTF8String);
        printf("told: %s\n", ios32::exceptionForTheLog(nameless).UTF8String);
        printf("told: %s\n",
               ios32::exceptionForTheLog([NSException exceptionWithName:@"FrameworkName"
                                                                 reason:@"a framework reason"
                                                               userInfo:nil])
                   .UTF8String);
        for (id e : {answering, plain_exc, nameless})
            printf("named: %s\n", ios32::exceptionNameAndReasonForTheLog(e).UTF8String);
        // What a test that decides what to do with a raise is given.
        auto given = [](id e, SEL getter) {
            NSString* s = ios32::frameworkExceptionString(
                e, getter, {@selector(hasPrefix:), @selector(rangeOfString:)});
            printf("given: %s\n", s ? s.UTF8String : "nil");
        };
        given(answering, @selector(reason));
        given(answering, @selector(name));
        given(plain_exc, @selector(reason));
        given(plain_exc, @selector(name));
        given(nameless, @selector(reason));
        given([NSException exceptionWithName:NSInternalInconsistencyException
                                      reason:@"View was already initialized"
                                    userInfo:nil],
              @selector(reason));
        given(plain_exc, @selector(description));
        given(thing, @selector(reason));
        g_watching = false;
        for (const std::string& s : g_sent) printf("report sent: %s\n", s.c_str());
        g_sent.clear();
        g_watching = true;
        printf("kind: %d %d %d %d\n", (int)ios32::objectOfKind(root, [UIView class]),
               (int)ios32::objectOfKind(root, [UIScrollView class]),
               (int)ios32::objectOfKind(nil, [UIView class]),
               (int)ios32::objectOfKind(delegate, [NSObject class]));
        g_watching = false;
        printf("kind sent: %zu\n", g_sent.size());
    }
    return 0;
}
"""


def _host_dump_answers() -> tuple[str, str]:
    """What the view dump and the uncaught report say of the guest's objects, run.

    Both are in the app, which a check does not launch; but UIKit is on this
    Mac as Mac Catalyst's, so the two functions are cut out of the host's unit
    as they stand and built under _HOST_DUMP_DRIVER, which plays the guest.
    Returns (what went wrong, what it printed).
    """
    unit = read_source("core/host/guest_runtime.mm")
    try:
        walk = unit[unit.index("void dumpViewTree(UIView* v, int depth) {"):]
        walk = walk[:walk.index("\nvoid dumpGuestWindows()")]
    except ValueError:
        return "the dump is not where the cut looks for it", ""
    # The report is a function of its own; where it is not, the walk is still
    # run, and the report's checks fail on what it did not say.
    at = unit.find("void reportUncaughtObjCException(id ex) {")
    report = (unit[at:unit.index("\nvoid hookSignalsOnce()")] if at >= 0 else
              'void reportUncaughtObjCException(id) { printf("report: not found\\n"); }\n')
    sdk = subprocess.run(["xcrun", "--sdk", "macosx", "--show-sdk-path"],
                         capture_output=True, text=True).stdout.strip()
    frameworks = f"{sdk}/System/iOSSupport/System/Library/Frameworks"
    with tempfile.TemporaryDirectory() as tmp:
        program = Path(tmp) / "dump.mm"
        program.write_text(_HOST_DUMP_DRIVER.replace(
            "//@@CUT@@", "void dumpViewTree(UIView* v, int depth);\n" + report + "\n" + walk))
        exe = Path(tmp) / "dump"
        try:
            built = subprocess.run(
                ["xcrun", "clang++", "-std=c++17", "-fno-objc-arc", "-w",
                 "-target", f"{platform.machine()}-apple-ios17.0-macabi", "-isysroot", sdk,
                 "-iframework", frameworks, "-F", frameworks, f"-I{ROOT / 'core/include'}",
                 "-framework", "UIKit", "-framework", "Foundation", "-framework", "CoreGraphics",
                 "-framework", "QuartzCore", "-framework", "AVFoundation",
                 "-o", str(exe), str(program)], capture_output=True, text=True, timeout=600)
        except subprocess.TimeoutExpired:
            return "the dump took more than ten minutes to build", ""
        if built.returncode != 0:
            return "the dump does not build: " + built.stderr.strip()[-3000:], ""
        try:
            ran = subprocess.run([str(exe)], capture_output=True, text=True, timeout=120)
        except subprocess.TimeoutExpired:
            return "the dump did not finish in two minutes", ""
        out = ran.stdout + ran.stderr
        if ran.returncode != 0:
            return f"the dump exited {ran.returncode}: {ran.stderr.strip()[-3000:]}", out
        return "", out


@tier("mac")
def check_the_view_dump_asks_a_guests_view_nothing() -> None:
    """The view dump and the uncaught report, run against the guest's classes.

    The driver makes classes as the bridge makes every class of the guest's,
    at run time, and gives them methods of their own that write down that
    they were sent: a view that answers -class, -description,
    -isKindOfClass:, -respondsToSelector: and -isEqual: itself and has a
    -text that answers a number; a label of its own -text; a scroll view
    that keeps its own offset and a delegate that answers -class; a
    recogniser with its own -isEnabled; a layer with a -player of its own; a
    colour with its own -description; an exception that answers -reason and
    -name itself, one that does not, and an object that is no exception.
    The old walk sent them fourteen messages and then raised on the
    number's -UTF8String; the old report asked whatever was thrown its
    -class and -description. Now nothing is sent to any of them -- and what
    is the framework's is still said: a guest's label that overrides nothing
    says its text, a guest's image view its image, a guest's scroll view its
    content, offset and delegate, a guest's exception that overrides nothing
    its reason.
    """
    print("\nthe view dump asks a guest's view nothing")
    error, out = _host_dump_answers()
    check("the dump and the report build and run with Mac Catalyst's UIKit", error, "")
    check("the walk finishes, and sends the guest's objects nothing",
          ("dump: finished" in out, re.findall(r"^dump sent: (.*)$", out, re.M)),
          (True, []))
    lines = {m.group(1): m.group(0)
             for m in re.finditer(r"^ios32: view\s+(?:layer )?(\w+) .*$", out, re.M)}
    view = lines.get("GuestView", "")
    check("a view is named by its class, not by what -class answers",
          ("GuestView" in lines, "GuestLayer" in lines), (True, True))
    check("...a -text and -textColor of the guest's own are not asked",
          "text (its own -text, not asked) ink (its own -textColor, not asked)" in view, True)
    check("...nor a recogniser's own -isEnabled, while UIKit's says it is off",
          "gestures GuestPan(its own -isEnabled, not asked) GuestTap(off)" in view, True)
    check("a guest's label that overrides nothing says its text, one with its own -text does not",
          ("text framework text ink" in lines.get("GuestLabel", ""),
           "text (its own -text, not asked)" in lines.get("GuestOwnTextLabel", "")),
          (True, True))
    check("a guest's image view says its image, a view with its own -image does not",
          ("image 3x2" in lines.get("GuestImageView", ""),
           "image (its own -image, not asked)" in lines.get("GuestImageHolder", "")),
          (True, True))
    check("a guest's scroll view says its content and names its delegate; one with its own "
          "offset is not asked",
          ("scroll on content 100x400 at 0,0 delegate GuestDelegate" in lines.get("GuestScroll", ""),
           "scroll (its own, not asked)" in lines.get("GuestOwnScroll", "")),
          (True, True))
    check("a colour of the guest's is named, a framework's is described",
          ("ink a GuestColour" in lines.get("UILabel", ""),
           re.search(r"^ios32: view   UIView 0,320 .* bg UIExtendedSRGBColorSpace 1 0 0 1 ",
                     out, re.M) is not None),
          (True, True))
    check("an uncaught exception of the guest's that answers -reason is named, one that does not "
          "says its reason, and anything else thrown is written only where it is a framework's",
          ("ios32: uncaught GuestException: a GuestException (reason not asked)" in out,
           "ios32: uncaught GuestPlainException: a plain reason" in out,
           "ios32: uncaught GuestThing: a GuestThing" in out,
           re.search(r"ios32: uncaught \S+: a framework string thrown", out) is not None,
           re.findall(r"^report sent: (.*)$", out, re.M)),
          (True, True, True, True, []))
    check("a caught exception's reason, its name where it has none, through the rule",
          re.findall(r"^told: (.*)$", out, re.M),
          ["a GuestException (reason not asked)", "a plain reason", "OnlyAName",
           "a framework reason"])
    check("...and its name and reason together",
          re.findall(r"^named: (.*)$", out, re.M),
          ["a GuestException (reason not asked)", "PlainName: a plain reason",
           "OnlyAName: (no reason)"])
    # A test that decides what to do with a raise is given nothing to match for
    # an exception the rule will not let be asked, which is what it does with a
    # raise it does not recognise.
    check("a test that decides by a raise's text is given it only through the rule",
          re.findall(r"^given: (.*)$", out, re.M),
          ["nil", "nil", "a plain reason", "PlainName", "nil", "View was already initialized",
           "nil", "nil"])
    kind = re.search(r"^kind: (.*)$", out, re.M)
    kind_sent = re.search(r"^kind sent: (.*)$", out, re.M)
    check("a kind is found by the class chain, asking nothing",
          (kind.group(1) if kind else None, kind_sent.group(1) if kind_sent else None),
          ("1 0 0 1", "0"))


@tier("anywhere")
def check_settled_view_walk() -> None:
    """IOS32_VIEWDUMP says what is on the screen once it has stopped moving.

    The walk that prints every control with its place on the glass runs at
    -applicationDidBecomeActive:, and a guest that turns its own screen is
    refitted after that -- so the rectangles printed there belong to a window
    that has since moved, and a tap aimed from them misses, in one case by 47
    points.
    """
    src = read_source("core/host/guest_runtime.mm")
    dump = src[src.index('if (const char* w = getenv("IOS32_VIEWDUMP"))'):]
    dump = dump[:dump.index("\n    }\n") + 7]
    check("the timed dump prints the windows",
          "dumpGuestWindows();" in dump, True)
    check("...and the walk under them, at the second the caller named",
          "reportWindowsOverTheScreen()" in dump, True)


@tier("local")
def check_legacy_lproj_titles() -> None:
    """A .lproj named after the language in English is still a localisation.

    An app of this era spells its localisations the way the desktop did --
    Japanese.lproj, English.lproj -- and eleven of the bundles staged here
    still do, six of them with an InfoPlist.strings in one. An app's Info.plist
    may give the developer's name for it while the name every device has ever
    shown exists only in Japanese.lproj. A lookup that builds a path out of the
    language code and `.lproj` looks for ja.lproj, finds nothing, and falls
    back to the developer's own name.

    So the title reads the directories that are actually there and asks
    Foundation what each of their names means. Checked as the absence of the
    composed path as much as the presence of the canonicaliser: the composed
    form is the bug, and it is the thing that would come back.
    """
    legacy = {"english", "japanese", "french", "german", "italian", "chinese",
              "dutch", "spanish", "korean", "portuguese", "swedish", "danish",
              "norwegian", "finnish"}
    carriers = sorted(
        bundle.name for bundle in (ROOT / "apps").glob("*.app")
        if any(lproj.stem.lower() in legacy and (lproj / "InfoPlist.strings").is_file()
               for lproj in bundle.glob("*.lproj")))
    # The bundle that does is the private overlay's legacy_lproj part (tools/fixtures.py).
    named = fixtures.where("legacy_lproj")
    if named is None:
        print("  \033[33mskip\033[0m the private overlay names no legacy_lproj app")
    else:
        check("a staged bundle names a .lproj after the language in English",
              named.parent.name in carriers, True)

    src = read_source("core/host/guest_runtime.mm")
    title = src[src.index("NSString* bundleTitle("):]
    title = title[:title.index("\n}\n")]
    check("...so the title reads the .lproj directories that are there",
          "contentsOfDirectoryAtPath" in title, True)
    check("...canonicalising the name each one was given",
          "canonicalLanguageIdentifierFromString:stem" in title, True)
    check("...and the language it is being asked for",
          "canonicalLanguageIdentifierFromString:language" in title, True)
    check("...rather than spelling a directory out of the language code",
          'stringByAppendingPathExtension:@"lproj"' in title, False)


@tier("local")
def check_substitutions() -> None:
    """The stand-ins: what may be replaced, and whether the replacement is right.

    A guest function replaced by host code is the emulator asserting what a
    name means, and getting that wrong is a class of failure nothing else here
    can catch -- the app runs, the picture is wrong, and no log line says so.
    So three things are held down.

    First, which names. The list lives in core/include/ios32/standins.h and is
    copied into tools/m32/image.py because both builders write the table, and
    a name in one and not the other means an image whose contents depend on
    which builder made it -- on a phone, or here. They are counted against
    each other rather than trusted.

    Second, that the table reaches the image. The image checked carries
    stb_image v1 (the private overlay's stb_image part), and the profile that
    started this named _do_zlib, _paeth and _create_png_image_raw as most of
    the call a launch spends the better part of a minute in.

    Third -- and this is the one that matters -- that the inflate underneath
    the stand-in produces the same bytes as an implementation that shares
    nothing with it. The oracle is Python's zlib, on IDAT taken out of the
    app's own PNGs, because the risk here is not that RFC 1951 is ambiguous;
    it is that this side's loop around it is wrong.
    """
    hdr = read_source("core/include/ios32/standins.h")
    py = read_source("tools/m32/image.py")

    in_h = dict(re.findall(r'\{"([^"]+)",\s*StandinId::(\w+)\}', hdr))
    ids = dict(re.findall(r"^\s+(\w+) = (\d+),", hdr, re.M))
    block = py[py.index("SUBSTITUTIONS = {"):]
    block = block[:block.index("}")]
    in_py = {m[0]: int(m[1]) for m in re.findall(r'"([^"]+)":\s*(\d+)', block)}

    check("both builders look for the same names",
          sorted(in_h), sorted(in_py))
    # And the same code hashes, for the stand-ins that have no name to match.
    # An app is stripped, its hot loops are local symbols, and the name table
    # cannot see them: one guest's frame is forty-seven per cent one such
    # function. A hash over six hundred bytes is a stronger claim than a name,
    # not a weaker one -- a name can be shared by two implementations of the
    # same idea and the bytes cannot be anything but themselves.
    codes_h = dict(
        (m[0].lower(), (m[1].lower(), m[2]))
        for m in re.findall(r"\{(0x[0-9a-fA-F]+)ull,\s*(0x[0-9a-fA-F]+),"
                            r"\s*StandinId::(\w+)\}", hdr))
    block_c = py[py.index("SUBSTITUTION_CODES = {"):]
    block_c = block_c[:block_c.index("}")]
    codes_py = dict(
        (m[0].lower(), (m[1].lower(), int(m[2])))
        for m in re.findall(r"(0x[0-9A-Fa-f]+):\s*\((0x[0-9A-Fa-f]+),\s*(\d+)\)",
                            block_c))
    check("both builders look for the same code hashes",
          sorted(codes_h), sorted(codes_py))
    check("and agree on the size and the stand-in for each",
          sorted((h, sz, int(ids[k])) for h, (sz, k) in codes_h.items()),
          sorted((h, sz, i) for h, (sz, i) in codes_py.items()))
    # A hash is only a claim about code that is the same wherever it lands.
    # Position-independent, or the entry would match in one build and not
    # another for reasons nobody could see.
    check("a hash is long enough to mean one function",
          [h for h, (sz, _) in codes_h.items() if int(sz, 16) < 64], [])
    check("and ask for the same stand-in for each",
          sorted((n, int(ids[k])) for n, k in in_h.items()),
          sorted(in_py.items()))
    # A name loose enough to belong to something else is the failure this
    # cannot detect at runtime, so it is refused here instead.
    check("no name on the list is one another library could answer to",
          [n for n in in_h if len(n) < 12 or "_" not in n[1:]], [])

    # Where stb_image's zlib entry point is in that image is the overlay's.
    image = fixture_image("stb_image")
    stb = fixture_values("stb_image") if image.exists() else None
    if stb is not None:
        blob = image.read_bytes()
        off = struct.unpack_from("<I", blob, 124)[0]
        check("the image of the app with stb_image carries a substitution table", off != 0, True)
        if off:
            n = struct.unpack_from("<I", blob, off)[0]
            entries = [struct.unpack_from("<2I", blob, off + 4 + i * 8)
                       for i in range(n)]
            check("with the one entry stb_image's zlib entry point earns",
                  [(hex(a), i) for a, i in entries], [(hex(a), i) for a, i in stb["standins"]])
            # Thumb, and the address the disassembly puts the function at.
            check("...marked thumb, as the symbol table says it is",
                  entries[0][0] & 1, 1)

    # And an app with nothing to stand in for still carries the table, empty.
    # "Looked at, found none" and "converted before the table existed" have to
    # be different answers, or an image that is merely old is indistinguishable
    # from one that is complete -- which is the silent staleness this project
    # has been caught by twice. See ImageHeader::off_standin.
    plain = staged_image(ARMV6_SYMTAB_APP)
    if plain.exists():
        blob = plain.read_bytes()
        off = struct.unpack_from("<I", blob, 124)[0]
        check("an app with no stand-ins still says it was looked at",
              off != 0, True)
        if off:
            check("...with a table of none", struct.unpack_from("<I", blob, off)[0], 0)

    # The inflate itself, against an oracle with nothing in common with it.
    runner = ROOT / "build/m32run"
    png = None
    for cand in sorted(fixture("stb_image").parent.rglob("*.png")):
        data = cand.read_bytes()
        if data[:8] != b"\x89PNG\r\n\x1a\n":
            continue
        at, idat = 8, b""
        while at + 8 <= len(data):
            size, kind = struct.unpack_from(">I4s", data, at)
            if kind == b"IDAT":
                idat += data[at + 8:at + 8 + size]
            at += 12 + size
            if kind == b"IEND":
                break
        if len(idat) > 1000:
            png = idat
            break
    if runner.exists() and png:
        with tempfile.TemporaryDirectory() as tmp:
            src, got = Path(tmp) / "idat.bin", Path(tmp) / "out.bin"
            src.write_bytes(png)
            r = subprocess.run([str(runner), "--inflate", str(src), str(got)],
                               capture_output=True, text=True)
            check("the stand-in's inflate reads a real IDAT", r.returncode, 0)
            if r.returncode == 0:
                check("...and answers exactly what zlib does",
                      got.read_bytes() == zlib.decompress(png), True)
                check("...to the byte", len(got.read_bytes()),
                      len(zlib.decompress(png)))
            # A stream it cannot read has to be refused rather than guessed
            # at: the guest's own function answers null there, and a stand-in
            # that answered something else would be worse than none.
            half = Path(tmp) / "half.bin"
            half.write_bytes(png[:len(png) // 2])
            r2 = subprocess.run([str(runner), "--inflate", str(half), str(got)],
                                capture_output=True, text=True)
            check("a truncated stream is refused rather than half-answered",
                  r2.returncode, 2)
            empty = Path(tmp) / "empty.bin"
            empty.write_bytes(b"")
            r3 = subprocess.run([str(runner), "--inflate", str(empty), str(got)],
                                capture_output=True, text=True)
            check("and so is one with nothing in it", r3.returncode, 2)

            # The one place this deliberately parts from zlib. stb_image reads
            # the two header bytes and never looks at the adler32 after the
            # data; zlib checks it and fails the stream. An app has been
            # decoding whatever it has all along, so a stand-in that refused a
            # bad checksum would turn a picture that worked into one that does
            # not -- which is the single outcome a stand-in must never
            # produce. It is supposed to be the same function, faster.
            bad = Path(tmp) / "bad-adler.bin"
            broken = bytearray(png)
            broken[-1] ^= 0xFF
            bad.write_bytes(bytes(broken))
            r4 = subprocess.run([str(runner), "--inflate", str(bad), str(got)],
                                capture_output=True, text=True)
            check("a stream whose adler32 is wrong is read anyway, as stb does",
                  r4.returncode, 0)
            if r4.returncode == 0:
                check("...and gives the same bytes it always did",
                      got.read_bytes() == zlib.decompress(png), True)
            # And a header stb would have refused is refused here too.
            nonsense = Path(tmp) / "nonsense.bin"
            nonsense.write_bytes(b"\xff\xff" + png[2:])
            r5 = subprocess.run([str(runner), "--inflate", str(nonsense),
                                 str(got)], capture_output=True, text=True)
            check("a header that is not zlib's is refused", r5.returncode, 2)
            # And a big picture, which stb grows into however far realloc lets
            # it. A 12 MB cap declines a 2048-pixel atlas -- sixteen megabytes
            # of pixels -- and the app faults on the image it was not given.
            big = Path(tmp) / "big.bin"
            raw = bytes(range(256)) * (17 * 4096)
            big.write_bytes(zlib.compress(raw, 9))
            r6 = subprocess.run([str(runner), "--inflate", str(big), str(got)],
                                capture_output=True, text=True)
            check("a 17 MB picture is inflated whole, as stb would",
                  (r6.returncode, got.stat().st_size if r6.returncode == 0 else 0),
                  (0, len(raw)))

    # The stand-in has to fire when the *guest* calls the function, not only
    # when the host does. The first version fired on `last_was_call_`, which
    # the loop computes only when a recompiler is linked -- so on a phone it
    # was false always, the stand-in registered, never ran, and the log said
    # what a working one would have said. What replaces it is a condition on
    # the function rather than on the arrival: an entry that begins by pushing
    # cannot also be a loop head, because the push would run every iteration.
    interpreter = read_source("core/src/interpreter.cpp")
    at = interpreter.index("if (__builtin_expect(have_standins_, 0)")
    check("the stand-in does not wait for a call the loop cannot see",
          "last_was_call_" not in interpreter[at:at + 200], True)
    check("it is taken only for an entry that begins by pushing",
          "does not begin by pushing" in interpreter, True)
    check("...checked for both instruction sets",
          all(w in interpreter for w in ("0xB400u", "0x092D0000u")), True)
    # And a tally of zero has to be sayable, which is the thing that would
    # have caught the above in one device run instead of two.
    bridge = read_source("core/src/bridge/objc_bridge.mm")
    check("a session reports the tally whenever a stand-in was registered",
          "if (ios32_standins_registered()) {" in bridge, True)
    # The three states an image can be in, and three lines. A table that is
    # present and empty printed nothing at all, which reads exactly like a host
    # that never looked -- and one image was in that state on the phone and on
    # the simulator, converted after the table existed and before the cascade
    # was on the list. The session report cannot cover it: that one is gated on
    # something having been registered, which is the thing that did not happen.
    # Adding a name deliberately does not raise kLoweringRevision (that refuses
    # to launch every app until somebody converts it again), so this line is the
    # whole of how anybody finds out.
    rt = read_source("core/host/guest_runtime.mm")
    # And saying it is not enough on its own, which two device runs proved: the
    # line was read, the app was launched again, and nothing had changed
    # because nothing re-converts an image that is current by every measure the
    # host had. The measure it was missing is the app's own symbol table --
    # an image whose substitution table is shorter than what this host would
    # now find in the binary is stale, and no header word can say so.
    check("an image missing a stand-in this host has is not current",
          "if (!hdr->off_standin || !binary.length) return YES;" in rt
          and "ios32_image_substitution_count_for(" in rt
          and "if (have >= want) return YES;" in rt, True)
    check("...and the app's own binary is what it is asked about",
          "BOOL imageIsCurrent(NSString* path, NSString* binary)" in rt
          and "NSString* exe = bundleExecutable(dir);" in rt
          and "!imageIsCurrent(img, exe) || !imageMatchesBundle(dir, exe)" in rt, True)
    # One implementation of the scan, or the launcher and the builder would
    # disagree and an app would be re-converted on every launch for ever.
    lower = read_source("rust/crates/ios32-core/src/build.rs")
    launcher = read_source("rust/crates/ios32-image/src/launcher.rs")
    abi = read_source("rust/crates/ios32-core/src/image.rs")
    check("the launcher's scan is the builder's scan: one scan, in Rust, asked both ways through one "
          "list of stand-ins",
          ("let standin_recs = substitutions_in(mo, STANDIN_NAMES, STANDIN_CODES);" in lower,
           "launcher::substitution_count_for(file, writer::STANDIN_NAMES, writer::STANDIN_CODES).unwrap_or(u32::MAX)"
           in abi,
           "    Ok(substitutions_in(&mo, names, codes).len() as u32)\n" in launcher),
          (True, True, True))
    check("an image with no stand-in table says so",
          "this image predates the stand-in table" in rt, True)
    check("...one that has them says how many",
          "guest function(s) answered by this host rather" in rt, True)
    check("...and one that was looked at and had none says that too",
          "looked at for stand-ins and carries" in rt, True)
    # Every stand-in, not the first one. A tally that names one of two says
    # nothing about the other, and "registered and never fired" is the failure
    # this report exists to catch -- for whichever stand-in has it.
    tally = bridge[bridge.index("if (ios32_standins_registered()) {"):]
    tally = tally[:tally.index("\n    }\n")]
    # Twice each: a tally line names its stand-in once for the call count and
    # once for what came out of it. `None` is the absence of one, not one.
    check("...for every stand-in on the list, not just the first",
          sorted(re.findall(r"StandinId::(\w+)\)", tally)),
          sorted([k for k in ids if k != "None"] * 2))

    # End to end: the guest's own function, called, running none of its own
    # instructions. --bench is the only way to enter a guest function from
    # here, and it counts what the interpreter executed -- so the stand-in
    # firing and the stand-in not firing are two numbers rather than a claim.
    entry = None
    if PRIMARY_IMAGE.exists():
        blob = PRIMARY_IMAGE.read_bytes()
        off = struct.unpack_from("<I", blob, 124)[0]
        if off and struct.unpack_from("<I", blob, off)[0]:
            entry = struct.unpack_from("<I", blob, off + 4)[0]
    if runner.exists() and entry:
        def bench_instructions(env_extra: dict) -> int:
            env = dict(os.environ)
            env.update(env_extra)
            r = subprocess.run([str(runner), str(PRIMARY_IMAGE), "--bench",
                                f"{entry:#x}:3"],
                               capture_output=True, text=True, env=env)
            m = re.search(r"->\s+\w+\s+(\d+) instructions", r.stdout)
            return int(m.group(1)) if m else -1

        check("with the stand-in, the guest's own function runs no instructions",
              bench_instructions({}), 0)
        # The same binary, one flag apart -- which is what IOS32_NO_STANDINS is
        # for on a device, where a difference anyone can see needs somewhere
        # to be attributed.
        check("without it, the guest's own copy runs and the call still returns",
              bench_instructions({"IOS32_NO_STANDINS": "1"}) > 0, True)

    # ---- the Haar stand-in, which claims a struct layout rather than a format
    #
    # standins.h says there is no differential mode and gives the reason: the
    # oracle is the guest's own function, and calling it from inside the
    # stand-in means re-entering the interpreter and catching its return. That
    # is true at run time. It is not true of a harness, which can call the
    # guest's function with substitutions off and get the answer the app would
    # have got -- and for this stand-in it has to, because what it promises is
    # where the corner pointers, the weights, the threshold and the two child
    # indices sit inside somebody's CvHidHaarTreeNode. None of that is in the
    # name it was matched by.
    # The app whose stripped functions the stand-ins match by the hash of their code is the overlay's
    # code_hash_standins part, and where its functions are, the overlay's table of that name.
    haar = fixture_image("code_hash_standins")
    hashed = fixture_values("code_hash_standins") if haar.exists() or fixture("code_hash_standins").exists() else None
    if haar.exists() and hashed is not None:
        blob = haar.read_bytes()
        off = struct.unpack_from("<I", blob, 124)[0]
        entries = []
        if off:
            n = struct.unpack_from("<I", blob, off)[0]
            entries = [struct.unpack_from("<2I", blob, off + 4 + i * 8)
                       for i in range(n)]
        check("the image asks for the stand-ins it earns",
              [(hex(a), i) for a, i in entries],
              [(hex(a), i) for a, i in hashed["standins"]])
        # ARM, not Thumb: the thumb bit is the low bit of the recorded address
        # and this function is the one the disassembly shows at an even one.
        check("...at an ARM entry", entries and entries[0][0] & 1, 0)

    binary = fixture("code_hash_standins")
    hdr_hash = re.search(r"kHaarEvalHash = (0x[0-9a-f]+)ull", hdr)
    hdr_len = re.search(r"kHaarEvalBytes = (0x[0-9a-f]+)", hdr)
    if binary.exists() and hashed is not None and hdr_hash and hdr_len:
        # The constant against the app's own bytes, so that it cannot rot into
        # a number nothing answers to. __TEXT is at file offset zero in this
        # binary, at the vmaddr the overlay says, which is what makes the
        # subtraction below the whole of the mapping.
        n = int(hdr_len.group(1), 16)
        code = binary.read_bytes()[hashed["haar_eval"] - hashed["text_vmaddr"]:][:n]
        h = 0xCBF29CE484222325
        for b in code:
            h = ((h ^ b) * 0x100000001B3) & 0xFFFFFFFFFFFFFFFF
        check("the code hash is the one the app's own function hashes to",
              hex(h), hdr_hash.group(1))
        # And it is that function: the first and last instructions of the
        # range, so a length that drifted would be caught rather than hashed.
        check("...over a range that begins with its push",
              code[:4].hex(), hashed["haar_eval_first"])
        check("...and ends with its pop",
              code[-4:].hex(), hashed["haar_eval_last"])

    if runner.exists() and haar.exists():
        r = subprocess.run([str(runner), str(haar), "--haar-diff"],
                           capture_output=True, text=True)
        # The harness forces IOS32_NO_STANDINS on itself, or the interpreter takes
        # the stand-in and the oracle is this side against itself:
        # --resample-diff reported "0 guest instructions" and a ratio of 1.0
        # the moment the image carried the entry.
        m32 = read_source("core/host/m32run.cpp")
        check("the differentials keep their oracle by forcing IOS32_NO_STANDINS",
              'if (do_haardiff || do_resamplediff || do_planesdiff || '
              'do_hashdiff) setenv("IOS32_NO_STANDINS", "1", 1);' in m32, True)
        check("the cascade stand-in agrees with the function it replaces",
              r.returncode, 0)
        m = re.search(r"(\d+) cases, (\d+) identical, (\d+) declined", r.stdout)
        check("...over every case the harness put to it",
              (m.group(1), m.group(2), m.group(3)) if m else None,
              ("20000", "20000", "0"))
        # The check that makes the layout claim safe: the name chooses the
        # candidate and the code proves it. A build this side has not read has
        # to decline, and declining has to leave the guest able to run its own
        # copy -- so the message says which it was.
        check("...having proved the code is the build the offsets came from",
              "is the build this side read" in r.stderr, True)
        # It is supposed to be faster. A stand-in that agreed and was slower
        # would be a worse version of doing nothing.
        speed = re.search(r"stand-in\s+[\d.]+ ms, ([\d.]+)x", r.stdout)
        check("...and is worth having", float(speed.group(1)) > 4.0 if speed else 0,
              True)


@tier("anywhere")
def check_what_an_initialiser_is_given_outlives_its_pool() -> None:
    """An object in the guest window handed out by an initialiser is kept.

    On a device +load methods and static initialisers run before main() with no
    autorelease pool, so what they are handed autoreleased leaks and a static
    may hold it unretained. A static initialiser may keep [CCArray
    arrayWithObjects:...] so; drained by the host pool, the address becomes
    another object, and a later -objectAtIndex: is sent to that.
    """
    print("\nwhat an initialiser is given outlives its pool")
    src = read_source("core/src/bridge/objc_bridge.mm")
    rt = read_source("core/host/guest_runtime.mm")
    win = src[src.index("    if (in_window) {\n        // Kept alive if the guest is being handed it"):]
    win = win[:win.index("        return static_cast<uint32_t>(static_cast<const uint8_t*>(obj) - memory_.base());")]
    on = rt.index("s->bridge->setInitialisersRunning(true);")
    off = rt.index("s->bridge->setInitialisersRunning(false);")
    check("the window's objects are retained once while initialisers run, and only then",
          ("initialisers_running_" in win, "held_for_initialisers_.insert(obj).second" in win,
           "if (fresh) [(id)obj retain];" in win,
           on < rt.index("const auto loads = s->bridge->guestLoadMethods(*img, slide);") < off,
           rt.index('logf("ios32: %s%d/%u initialisers completed"') < off),
          (True, True, True, True, True))


@tier("anywhere")
def check_a_fatal_signal_prints_every_register() -> None:
    """A host crash prints the whole register file, not only x0-x3.

    A crash that reads a pointer out of a block something else overwrote
    names the garbage, and the block it was read from is in another register
    of the frame that loaded it. With all of them printed, malloc_history can
    be asked about each while IOS32_HOLD_ON_FATAL keeps the process.
    """
    print("\na fatal signal prints every register")
    src = read_source("core/host/guest_runtime.mm")
    h = src[src.index('"ios32:   touching %p; x0 %llx x1 %llx x2 %llx "'):]
    h = h[:h.index("the selector was")]
    check("x4 to x28 follow the first line, seven to a line, then fp and sp",
          ("for (int first = 4; first <= 28; first += 7) {" in h,
           "i < first + 7 && i <= 28" in h,
           '" x%d %llx", i,' in h,
           '"ios32:   fp %llx sp %llx\\n"' in h,
           "ss.__fp" in h and "ss.__sp" in h),
          (True, True, True, True, True))
    check("...each line bounded by the buffer it is written into",
          h.count("sizeof msg - (size_t)at") >= 2, True)


_SELECTOR_LINE_DRIVER = r"""// Written by tests/checks/runtime.py,
// check_a_fatal_signal_names_the_selector_it_names_before: the fatal-signal
// handler's copy of x1's name (copySelectorName), cut out of
// core/host/guest_runtime/diagnostics.mm as it stands, against the rule it
// replaced -- read only inside an image (dladdr) or inside the shared cache,
// whose extent dyld answers with a function of its own that is in no header,
// looked up here to compare and never by the app.
#import <Foundation/Foundation.h>
#include <dlfcn.h>
#include <mach/mach.h>
#include <objc/runtime.h>
#include <sys/mman.h>
#include <unistd.h>

#include <cstdint>
#include <cstdio>
#include <cstring>
#include <initializer_list>
#include <set>

//@@CUT@@

static uintptr_t g_lo = 0, g_hi = 0;

// What the handler printed before: "%.96s" of the word, where it was inside
// the shared cache or an image. Empty where it printed nothing.
static void before(const char* sel, char* out, size_t cap) {
    out[0] = 0;
    Dl_info info;
    const uintptr_t at = reinterpret_cast<uintptr_t>(sel);
    if (sel && ((at >= g_lo && at < g_hi) || (dladdr(sel, &info) && info.dli_fname)))
        snprintf(out, cap, "%.96s", sel);
}

static const char* now(uintptr_t at, char* out, size_t cap) {
    return copySelectorName(at, out, cap) ? out : "";
}

int main() {
    using CacheRange = const void* (*)(size_t*);
    if (auto range = reinterpret_cast<CacheRange>(dlsym(RTLD_DEFAULT, "_dyld_get_shared_cache_range"))) {
        size_t length = 0;
        if (const void* base = range(&length)) {
            g_lo = reinterpret_cast<uintptr_t>(base);
            g_hi = g_lo + length;
        }
    }
    printf("shared cache: %s\n", g_hi > g_lo ? "found" : "not found");
    // Every selector of every method of the classes of libobjc, CoreFoundation,
    // Foundation and AppKit -- the shared cache's -- and of this program's own
    // image, each name once.
    std::set<const char*> seen;
    unsigned total = 0, alike = 0, cache = 0, image = 0;
    const char* first_unlike = nullptr;
    for (const char* name : {"NSObject", "__NSCFString", "NSString", "NSApplication", "Probe"}) {
        Class c = objc_getClass(name);
        Dl_info where;
        if (!c || !dladdr((const void*)c, &where) || !where.dli_fname) continue;
        unsigned n = 0;
        const char** names = objc_copyClassNamesForImage(where.dli_fname, &n);
        for (unsigned i = 0; i < n; ++i) {
            Class k = objc_getClass(names[i]);
            for (Class side : {k, k ? object_getClass(k) : Nil}) {
                if (!side) continue;
                unsigned m = 0;
                Method* list = class_copyMethodList(side, &m);
                for (unsigned j = 0; j < m; ++j) {
                    const char* sel = sel_getName(method_getName(list[j]));
                    if (!seen.insert(sel).second) continue;
                    ++total;
                    const uintptr_t at = reinterpret_cast<uintptr_t>(sel);
                    if (at >= g_lo && at < g_hi) ++cache;
                    else ++image;
                    char was[128], is[128];
                    before(sel, was, sizeof was);
                    if (strcmp(was, now(at, is, 97)) == 0 && was[0]) ++alike;
                    else if (!first_unlike) first_unlike = sel;
                }
                free(list);
            }
        }
        free(names);
    }
    printf("selectors: %u\n", total);
    printf("in the shared cache: %s\n", cache ? "some" : "none");
    printf("the same line as before: %s\n",
           total && alike == total ? "every one" : first_unlike ? first_unlike : "none");
    char was[128], is[128];
    // A name the runtime made, which is in neither: given from writable memory,
    // which the runtime copies into its own rather than keep.
    char asked[] = "aSelectorMadeByName:atRunTime:";
    const char* made = sel_getName(sel_registerName(asked));
    memset(asked, 0, sizeof asked);
    before(made, was, sizeof was);
    printf("a name the runtime made: before '%s', now '%s'\n", was, now((uintptr_t)made, is, 97));
    // One longer than the line's limit: its first 96 bytes, as before.
    const char* longer = sel_getName(sel_registerName(
        "aSelectorWhoseNameIsLongerThanTheLineHasRoomFor:andThenSomeMore:andMoreStill:andYetMore:"
        "andTheLast:"));
    printf("a name longer than the line: %zu bytes\n", strlen(now((uintptr_t)longer, is, 97)));
    // Nothing, and an address nothing is mapped at.
    printf("null: '%s'\n", now(0, is, 97));
    printf("unmapped: '%s'\n", now(16, is, 97));
    // A name that ends where a page that cannot be read begins, and one that
    // runs into it; and bytes that are not a name.
    const size_t page = static_cast<size_t>(getpagesize());
    char* two = static_cast<char*>(mmap(nullptr, page * 2, PROT_READ | PROT_WRITE,
                                        MAP_PRIVATE | MAP_ANON, -1, 0));
    mprotect(two + page, page, PROT_NONE);
    memcpy(two + page - 6, "edge:", 6);
    printf("a name ending at an unreadable page: '%s'\n", now((uintptr_t)(two + page - 6), is, 97));
    memcpy(two + page - 5, "into:", 5);
    printf("a name running into an unreadable page: '%s'\n", now((uintptr_t)(two + page - 5), is, 97));
    const unsigned char bytes[] = {0x48, 0x01, 0x02, 0x9f, 0x00};
    printf("bytes that are not a name: '%s'\n", now((uintptr_t)bytes, is, 97));
    printf("an empty name: '%s'\n", now((uintptr_t)"", is, 97));
    return 0;
}

@interface Probe : NSObject
@end
@implementation Probe
- (void)aMethodOfThisProgramsOwn:(id)arg {
}
@end
"""


@tier("mac")
def check_a_fatal_signal_names_the_selector_it_names_before() -> None:
    """The handler's selector line, through published calls, says what it said before and more.

    A host crash in objc_msgSend prints the selector x1 holds. The handler read
    it only inside an image or inside the shared cache -- where today's
    selectors are, in strings that belong to no image -- and asked dyld for
    the cache's extent with a function of its own that is in no public
    header. It copies the name through the kernel now (vm_read_overwrite),
    which answers an address that cannot be read with an error instead of a
    second fault. Cut out as it stands (copySelectorName) and run against the
    old rule, here on this Mac: every selector of every method of libobjc's,
    CoreFoundation's, Foundation's and AppKit's classes and of the probe's
    own gives the same line as before; a name the runtime made, which is in
    neither, is printed now and was not; a name longer than the line is cut
    where it was; and nothing is printed for a null, an unmapped address,
    bytes that are not a name, or a name that runs into a page that cannot be
    read, while one that ends where such a page begins is printed whole.
    """
    print("\na fatal signal names the selector it named before")
    src = read_source("core/host/guest_runtime.mm")
    at = src.find("static size_t copySelectorName(uintptr_t at, char* out, size_t cap) {")
    check("the handler copies the name with a function of its own", at >= 0, True)
    if at < 0:
        return
    cut = src[at:src.index("\n}\n", at) + 3]
    sdk = subprocess.run(["xcrun", "--sdk", "macosx", "--show-sdk-path"],
                         capture_output=True, text=True).stdout.strip()
    with tempfile.TemporaryDirectory() as tmp:
        program = Path(tmp) / "selector_line.mm"
        program.write_text(_SELECTOR_LINE_DRIVER.replace("//@@CUT@@", cut))
        exe = Path(tmp) / "selector_line"
        built = subprocess.run(["xcrun", "clang++", "-std=c++17", "-fno-objc-arc", "-isysroot", sdk,
                                "-framework", "Foundation", "-framework", "AppKit",
                                "-o", str(exe), str(program)], capture_output=True, text=True)
        check("...which builds", built.stderr.strip()[-3000:] if built.returncode else "", "")
        if built.returncode:
            return
        ran = subprocess.run([str(exe)], capture_output=True, text=True, timeout=120)
    said = dict(re.findall(r"^([^:\n]+): (.*)$", ran.stdout, re.M))
    check("...and runs", (ran.returncode, said.get("shared cache")), (0, "found"))
    check("every selector of the frameworks and the program gives the line it gave before",
          (int(said.get("selectors", "0")) > 10000, said.get("in the shared cache"),
           said.get("the same line as before")),
          (True, "some", "every one"))
    check("...a name the runtime made, in no image and not in the cache, is printed now",
          said.get("a name the runtime made"), "before '', now 'aSelectorMadeByName:atRunTime:'")
    check("...a name longer than the line is cut where it was",
          said.get("a name longer than the line"), "96 bytes")
    check("...and nothing is printed for what is not a name it can read",
          tuple(said.get(k) for k in ("null", "unmapped", "a name running into an unreadable page",
                                      "bytes that are not a name", "an empty name")),
          ("''",) * 5)
    check("...while a name that ends where such a page begins is read whole",
          said.get("a name ending at an unreadable page"), "'edge:'")


@tier("anywhere")
def check_an_ipad_app_is_told_it_is_on_an_ipad() -> None:
    """An iPad app and nothing else is given an iPad: idiom, model and screen.

    Every guest used to be told it was on a phone, and an iPad-only app has no
    phone branch to take -- one read through a null looking for a phone's art.
    749 of the corpus's 1346 are iPad-only. Such a guest gets the iPad idiom,
    "iPad" from -model, iPad traits on its window and a 768x1024 screen;
    everything else keeps the phone.
    """
    print("\nan iPad app is told it is on an iPad")
    rt = read_source("core/host/guest_runtime.mm")
    fam = rt[rt.index("static void guestInfoFamily(NSDictionary* info, bool* pad, bool* phone) {"):]
    fam = fam[:fam.index("\n}\n")]
    fn = rt[rt.index("static bool guestInfoIsPadOnly(NSDictionary* info) {"):]
    fn = fn[:fn.index("\n}\n")]
    bridge = read_source("core/src/bridge/objc_bridge.mm")
    pred = bridge[bridge.index("bool guestRunsAsPadFor(bool names_pad, bool names_phone, "
                               "bool host_is_pad) {"):]
    pred = pred[:pred.index("\n}\n")]
    check("iPad-only is UIDeviceFamily naming the iPad and not the phone",
          ('info[@"UIDeviceFamily"]' in fam,
           "if ([f intValue] == 2) *pad = true;" in fam,
           "if ([f intValue] == 1) *phone = true;" in fam,
           "guestInfoFamily(info, &pad, &phone);" in fn,
           "return ios32::guestRunsAsPadFor(pad, phone, /*host_is_pad=*/false);" in fn,
           "return names_pad && (!names_phone || host_is_pad);" in pred),
          (True, True, True, True, True, True))
    screen = rt[rt.index("std::string guestScreen(NSString* directory) {"):]
    screen = screen[:screen.index("\n}\n")]
    check("...given a 768x1024 screen, ahead of the expanded room",
          screen.index('upright = "768x1024";') < screen.index("g_expanded_screen.width > 0"), True)
    check("...which is the screen of every guest that runs as an iPad",
          ("if (guestRunsAsPad(directory)) {" in screen, "guestIsPadOnly" in screen),
          (True, False))
    # At the scale of its era: an iPad app built before iOS 5.1, when the first
    # retina iPad arrived, had only ever been told 1. A Unity 3 guest built
    # against SDK 4.2 and told 2 draws its 1024x768 into a quarter of a
    # 2048x1536 surface.
    check("...at scale 1 when it was built before the retina iPad existed",
          ('if (guestLinkedBefore(directory, 5.1)) scale = "@1";' in screen,
           "return upright + scale;" in screen,
           "std::to_string(w) + scale;" in screen),
          (True, True, True))
    turn = rt[rt.index("static std::string turnedScreenSpec(const std::string& upright) {"):]
    turn = turn[:turn.index("\n}\n")]
    check("...and the scale survives the screen being turned",
          "upright.substr(at)" in turn, True)
    check("...and the flag set beside the screen at launch",
          ("    const bool as_pad = guestRunsAsPad(app.directory);\n"
           "    setGuestIsPad(as_pad);\n" in rt,
           rt.count("setGuestIsPad("), "setGuestIsPad(guestIsPadOnly" in rt),
          (True, 1, False))
    src = read_source("core/src/bridge/objc_bridge.mm")
    check("...the idiom, the model and the window's traits follow it",
          "guestIsPad() ? UIUserInterfaceIdiomPad" in src
          and '(guestIsPad() ? @"iPad" : @"iPhone")' in src
          and "pad ? UIUserInterfaceSizeClassRegular" in src, True)


@tier("anywhere")
def check_a_universal_app_runs_as_an_ipad_on_an_ipad() -> None:
    """A universal app on an iPad is an iPad app, as it was on a real iPad.

    Reported on an iPad Pro 9.7: a universal rhythm game reached its title with
    its screen the phone version enlarged. A guest was told it was on an iPad
    only when it was iPad-only, so a universal app -- UIDeviceFamily naming
    both -- took its phone branch on an iPad too. One predicate now decides
    the device the guest is on, guestRunsAsPadFor: the iPad named and either
    the phone not named or an iPad under it. A phone under it decides it as
    iPad-only did, and a phone app on an iPad stays a phone app, as iPadOS runs
    one.

    Every answer that names the device follows it: the idiom, the model and the
    window's traits through guestIsPad (checked beside the iPad-only case), the
    machine, the Info.plist device keys -- the orientations here, the main nib
    in the bridge -- the screen, and the launch image. Only the overlay that
    lets a phone's Foundation read an iPad app's bundle still asks what the
    bundle is, guestIsPadOnly: on an iPad Foundation already reads `~ipad`.
    m32run --guestinfo prints the predicate's table and asks a universal
    bundle on each device; see check_a_bundles_info_is_read_on_the_guests_device.
    """
    print("\na universal app runs as an iPad on an iPad")
    rt = read_source("core/host/guest_runtime.mm")

    def body(src: str, head: str) -> str:
        i = src.index(head)
        return src[i:src.index("\n}\n", i)]

    runs = body(rt, "static bool guestInfoRunsAsPad(NSDictionary* info) {")
    host = body(rt, "static bool hostIsPad() {")
    check("runs as an iPad: the family it names and the device under it",
          ("guestInfoFamily(info, &pad, &phone);" in runs,
           "return ios32::guestRunsAsPadFor(pad, phone, hostIsPad());" in runs,
           "UIDevice.currentDevice.userInterfaceIdiom == UIUserInterfaceIdiomPad" in host),
          (True, True, True))
    check("...asked of a bundle as iPad-only is, from the same file",
          "return guestInfoRunsAsPad([NSDictionary" in body(
              rt, "bool guestRunsAsPad(NSString* directory) {"), True)
    keys = body(rt, "static NSArray<NSString*>* guestInfoKeys(NSDictionary* info, NSString* key) {")
    check("the Info.plist keys read are those of the device it runs as",
          ('NSString* device = guestInfoRunsAsPad(info) ? @"~ipad" : @"~iphone";' in keys,
           "guestInfoIsPadOnly" in keys),
          (True, False))
    launch = body(rt, "+ (BOOL)launch:(Ios32AppEntry*)app")
    check("the launch tells the guest that device, and its machine is the same one",
          ("    setGuestIsPad(as_pad);\n" in launch,
           "const char* const machine = guestMachineFor(as_pad," in launch,
           "guestMachineFor(guestIsPadOnly" in launch),
          (True, True, False))
    check("...and says so, with the screen it was told",
          ('logf("ios32: the guest is told it is on %s%s, with a %s screen",' in launch,
           '" (a universal app on an iPad)"' in launch),
          (True, True))
    check("the launch image is the device's too, and no padOnly is left to ask",
          ("- (BOOL)runsAsPad {\n    return guestRunsAsPad(_directory);\n}" in rt,
           "@property(nonatomic, readonly) BOOL runsAsPad;"
           in read_source("core/host/guest_runtime.h"),
           "launchImage(in: app.directory, pad: app.runsAsPad,"
           in read_source("ios32/GuestChrome.swift"),
           "padOnly" in rt + read_source("core/host/guest_runtime.h")
           + read_source("ios32/GuestChrome.swift")),
          (True, True, True, False))
    # The one place the question is what the bundle is: the overlay that a
    # phone's Foundation needs to read an iPad app's `~ipad` names. And the log
    # line, which tells a universal app on an iPad from an iPad-only one.
    check("guestIsPadOnly is asked by the phone's overlay and the log line alone",
          (rt.count("guestIsPadOnly(app.directory)"),
           "const bool pad = guestIsPadOnly(app.directory) && bundleNamesADevice(app.directory);"
           in rt,
           "as_pad && !guestIsPadOnly(app.directory)" in launch),
          (2, True, True))
    # The bridge's answers read the one flag, so they follow without a change
    # of their own; their checks are beside the iPad-only case.
    bridge = read_source("core/src/bridge/objc_bridge.mm")
    check("the bridge's machine is chosen by the device it runs as",
          ("const char* guestMachineFor(bool as_pad, double sdk, bool supports_568) {"
           in bridge, "    if (as_pad) return sdk < 4.3" in bridge),
          (True, True))
    check("...and the docs say a universal app on an iPad is told 768x1024",
          "or on an iPad a universal one, whose" in read_source("docs/debugging.md"), True)


@tier("anywhere")
def check_an_array_that_names_all_four() -> None:
    """The launcher has to read the orientation keys the way the guest does.

    An app of this era whose UISupportedInterfaceOrientations names all four
    has said nothing -- that is the template's default, not a claim -- and its
    UIInterfaceOrientation is what iOS started it in. guestIsLandscapeOnly has
    taken that view for a while; declaredOrientationsFor: had not, so the
    launcher read such an app as "supports everything", took the both-ways
    branch of HostOrientation.mask(for:) and stayed upright. The game ran as a
    landscape band across the middle of a portrait screen where a 32-bit phone
    gives it the whole screen on its side.
    """
    print("\nan array that names all four says nothing, to both readers")
    src = read_source("core/host/guest_runtime.mm")
    for name, at in (("guestIsLandscapeOnly", "bool guestIsLandscapeOnly("),
                     ("declaredOrientationsFor:", "declaredOrientationsFor:(")):
        body = src[src.index(at):]
        body = body[:body.index("\n}\n")]
        check(f"{name} applies it",
              "guestOrientationArraySaysNothing" in body, True)


@tier("local")
def check_landscape_from_the_nib() -> None:
    """Which of two apps with the same plist expected UIKit to turn its view.

    An app that names a landscape UIInterfaceOrientation and no
    UISupportedInterfaceOrientations is one of two kinds and the plist does not
    say which. One kind expected UIKit to turn its view, which is what UIKit
    did for it on a device; the other turns its own world and must not be
    turned again. Two such apps, one of each kind, can both declare
    UIInterfaceOrientationLandscapeRight, both have a MainWindow nib, and both
    be of an early SDK -- no line worth trusting anywhere in the two files.

    UIKit decided it by asking the root controller
    -shouldAutorotateToInterfaceOrientation:, and measured here two such apps
    do answer differently: the first says 1 and the second says 0. That answer
    does not exist until the controller does, so it cannot be the *boot's* test
    -- it is asked once the app is up and it moves an app whose bundle could
    not be read either way. See check_the_controller_answers_the_rotation.

    The nib holds the same fact before anything runs, because it holds the view
    the controller was drawn with: the first's view controller nib archives a
    full-screen view on its side and the second's one upright. Each is telling
    the truth about the surface it means to draw into. The two read below are
    the private overlay's parts landscape_key_turned_by_uikit and
    landscape_key_turns_itself (tools/fixtures.py).

    What it cost to have this wrong: an app of the first kind was told a
    portrait screen, laid out 320x480, and had its window turned a quarter to
    fit the landscape rectangle the mask had already asked the host for -- so
    its picture stood on end. Told 480x320 and left unturned it lies flat,
    which is a thing a person sees and no log line said.
    """
    print("\nlandscape from the nib")
    src = read_source("core/host/guest_runtime.mm")
    check("the older orientation key is read when there is no array",
          "NSString* one = guestLaunchOrientation(d);" in src
          and "return guestNibViewIsLandscape(directory);" in src, True)
    check("...and the nib decides which kind of landscape app it is",
          "static bool guestNibViewIsLandscape(NSString* directory) {" in src
          and 'sscanf(buf, "{{%lf, %lf}, {%lf, %lf}}", &x, &y, &w, &h) != 4'
          in src, True)
    # The window is 320x480 in every one of these whichever way the app runs,
    # so counting MainWindow.nib would make every app look portrait.
    check("...reading the views and not the window",
          'if ([name.stringByDeletingPathExtension isEqualToString:@"MainWindow"])'
          in src, True)
    # And a full-screen portrait view anywhere settles it, because an app that
    # was laid out portrait is not one UIKit turned.
    check("...where one full-screen portrait view is the whole answer",
          "if (!landscape) return -1;  // a full-screen portrait view settles it"
          in src, True)
    # The two nibs really do say this. Read here rather than trusted, because
    # the whole rule rests on it and the bundles are not in the tree.
    # Which two apps those are is the private overlay's: the parts landscape_key_turned_by_uikit and
    # landscape_key_turns_itself (tools/fixtures.py).
    import re as _re
    for name, path, want in (
            ("the first", _own_nib("landscape_key_turned_by_uikit"), "landscape"),
            ("the second", _own_nib("landscape_key_turns_itself"), "portrait")):
        if not path.exists():
            continue
        rects = _re.findall(rb"\{\{[-0-9. ,]+\}, \{([0-9.]+), ([0-9.]+)\}\}",
                            path.read_bytes())
        full = [(float(w), float(h)) for w, h in rects
                if 315 <= min(float(w), float(h)) <= 325
                and 440 <= max(float(w), float(h)) <= 580]
        got = "landscape" if full and all(w > h for w, h in full) else "portrait"
        check(f"...and {name}'s own nib says {want}", got, want)


@tier("local")
def check_landscape_with_nothing_declared() -> None:
    """An app whose plist says nothing at all about which way up it runs.

    Such an app's Info.plist names UIStatusBarHidden and no orientation key of
    either generation -- not the array, not the older UIInterfaceOrientation --
    so the older-key branch answered no and the app was told a portrait screen.
    What a person sees is the app drawn sideways.

    Two independent things in a bundle can say it is landscape. The nib named
    for its executable archives {{0, 0}, {480, 320}}. And its Default.png is a
    320x480 file whose artwork lies on its side, which is what a launch image
    for a landscape app looked like when the springboard always displayed it
    upright.

    The app's own nib has to be asked rather than all of them: an app may ship
    more than a hundred of OpenFeint's alongside it, and those come in both
    orientations, so a full-screen portrait view among them would settle the
    question wrongly. The one named for the executable is the app's own, which
    is what the template of the day produced.

    Measured over every bundle in the tree, this rule moves exactly one app.
    Every other app that declares nothing has no nib named for its executable,
    so there is no evidence and nothing changes, which is the point: absence of
    evidence must not become a guess. A looser rule would damage an app that
    declares the older landscape key, whose nibs archive no full-screen view at
    all, and which plays correctly today by turning its own world.
    """
    print("\nlandscape with nothing declared")
    src = read_source("core/host/guest_runtime.mm")
    check("with no orientation key at all the app's own nib is asked",
          "if (![one isKindOfClass:NSString.class])\n"
          "            return guestOwnNibIsLandscape(directory, d);" in src, True)
    check("...and it is the nib named for the executable",
          'NSString* exe = info[@"CFBundleExecutable"];' in src
          and "if (![name hasPrefix:exe]) continue;" in src, True)

    # The app it moves is the private overlay's no_orientation_declared part (tools/fixtures.py).
    exe = fixture("no_orientation_declared")
    app = exe.parent
    if (app / "Info.plist").exists():
        import plistlib
        with open(app / "Info.plist", "rb") as fh:
            info = plistlib.load(fh)
        # Both generations of the key, absent. This is the premise of the rule.
        check("the app declares no orientation of either generation",
              info.get("UISupportedInterfaceOrientations") is None
              and not isinstance(info.get("UIInterfaceOrientation"), str), True)
        import re as _re
        nib = _own_nib("no_orientation_declared").read_bytes()
        rects = _re.findall(rb"\{\{[-0-9. ,]+\}, \{([0-9.]+), ([0-9.]+)\}\}", nib)
        full = [(float(w), float(h)) for w, h in rects
                if 315 <= min(float(w), float(h)) <= 325
                and 440 <= max(float(w), float(h)) <= 580]
        check("...and its own nib archives one full-screen view, landscape",
              bool(full) and all(w > h for w, h in full), True)
        # The OpenFeint nibs beside it are why the scan cannot be widened.
        others = [p.name for p in app.glob("*.nib")
                  if not p.name.startswith(exe.name)
                  and p.name != "MainWindow.nib"]
        check("...among many nibs that are not the app's own", len(others) > 100, True)


@tier("local")
def check_the_nibarchive_spelling() -> None:
    """A nib of this era is two formats, and only one spells the rectangle ASCII.

    The scan used to read the bytes for {{0, 0}, {480, 320}} and nothing else,
    with a comment claiming a NIBArchive spelled it the same way. It does not.
    A NIBArchive stores UIBounds as a tagged blob -- one byte of 6, meaning
    float, then x, y, width and height as little-endian floats -- so every
    NIBArchive read as holding no view at all.

    One staged app showed this: one nib of its own, NIBArchive, and the old
    scan found nothing in it. Decoded properly it holds {0, 0, 320, 460},
    which is portrait, so the answer for that app does not change. That
    is worth having anyway: the difference between "portrait" and "unreadable"
    is the difference between a measurement and a guess, and the comment that
    said otherwise was wrong.

    Measured across every bundle in the tree, teaching the scan this second
    spelling changes no app's verdict.
    """
    print("\nthe NIBArchive spelling")
    src = read_source("core/host/guest_runtime.mm")
    check("the NIBArchive header is recognised",
          'memcmp(d, "NIBArchive", 10) != 0' in src, True)
    check("...its varint ends on the high bit rather than continuing on it",
          "if (b & 0x80) {" in src and "shift += 7;" in src, True)
    check("...UIBounds is found by key rather than by position",
          'memcmp(d + i, "UIBounds", 8) == 0' in src, True)
    check("...and read as a float tag followed by four floats",
          "len == 1 + 4 * sizeof(float) && d[i] == 6" in src, True)
    # Every walk is bounded by the length: these files are app data.
    check("...with every run bounded by the file's length",
          "if (!nibVarint(d, n, &i, &len) || len > n - i) return 0;" in src
          and "if (width > n - i) break;" in src, True)

    # The claim about the format, checked against the actual bundle rather
    # than trusted -- the whole paragraph above rests on it.
    # The app is the private overlay's landscape_key_nibarchive part (tools/fixtures.py).
    nib = _own_nib("landscape_key_nibarchive")
    if nib.exists():
        import struct
        d = nib.read_bytes()
        check("the app's own nib really is a NIBArchive",
              d[:10] == b"NIBArchive", True)
        check("...and holds no ASCII rectangle at all", b"{{0, 0}, {" in d, False)

        def _varint(buf, i):
            v = s_ = 0
            while True:
                b = buf[i]
                i += 1
                v |= (b & 0x7F) << s_
                s_ += 7
                if b & 0x80:
                    return v, i

        counts = struct.unpack("<10I", d[10:50])
        keys = []
        i = counts[5]
        for _ in range(counts[4]):
            n, i = _varint(d, i)
            keys.append(d[i:i + n])
            i += n
        found = []
        i = counts[7]
        for _ in range(counts[6]):
            ki, i = _varint(d, i)
            t = d[i]
            i += 1
            if t == 8:
                n, i = _varint(d, i)
                if keys[ki] == b"UIBounds" and n == 17 and d[i] == 6:
                    found.append(struct.unpack("<4f", d[i + 1:i + 17]))
                i += n
            else:
                i += {0: 1, 1: 2, 2: 4, 6: 4, 3: 8, 7: 8, 10: 4}.get(t, 0)
        check("...whose UIBounds decodes to the portrait 320x460",
              found and found[0][2:] == (320.0, 460.0), True)


@tier("local")
def check_the_controller_answers_the_rotation() -> None:
    """The one question that separates two apps their bundles cannot tell apart.

    Every byte the launcher can read before an app runs can say the same thing
    about two apps, as it does of the staged pair checked here (the private
    overlay's parts landscape_key_nibarchive and landscape_key_turns_itself,
    tools/fixtures.py). Both declare `UIInterfaceOrientation =
    LandscapeRight` and no array; both hide the status bar; both ship a
    MainWindow nib holding one 320x480 window; and both ship a view controller
    nib holding one empty full-screen 320x460 view and nothing else -- one a
    binary plist, one a NIBArchive, the same rectangle either way. Neither
    ships a nib that says landscape, so guestNibViewIsLandscape says no to
    both. They need opposite treatment: one turns its own world and its window
    is turned back, the other lays a 480x320 world out flat and needs the
    landscape screen.

    Turned as well, the second comes up a quarter turn out, its picture
    reading up the side of the display with a third of it off the edge.
    Nothing in the log says so.

    What separates them is what UIKit asked before it turned an app's view:
    -shouldAutorotateToInterfaceOrientation:. A controller that said yes had
    its view given the swapped bounds and a quarter turn and the app built a
    landscape interface inside it; a controller that said no was never turned,
    so an app that wanted the long side across turned itself. Measured on the
    running apps: one controller accepts orientation 3, the other refuses it --
    and its whole method is `movs r0, #0; bx lr`, which is in the binary here
    and read below.

    Asked at the first settle rather than at the boot, because the controller
    is made by the app's own main nib and does not exist until the app is
    running. An app already on the landscape screen has nothing to reconsider
    and one that is not being turned is not asked at all, so the only apps this
    can move are the ones the bundle could not decide.
    """
    print("\nthe controller answers the rotation")
    rt = read_source("core/host/guest_runtime.mm")
    check("the guest's own controller is asked which way UIKit would have "
          "turned it",
          "+ (void)reconsiderGuestRotationWithTurnedFurniture:(BOOL)furnitureTurned {" in rt
          and "SEL asks = @selector(shouldAutorotateToInterfaceOrientation:);"
          in rt, True)
    # Only an app the launcher is turning. One on the landscape screen was
    # already treated the way UIKit treated it.
    check("...only for an app whose window is being turned",
          "if (![self guestTurnsItself]) return;" in rt, True)
    # And the other way round, for an app on the landscape screen: one with no
    # controller UIKit could have turned that sets the bar to landscape turns
    # its own world -- cocos2d 0.99's director does -- and gets the upright
    # screen back, once its window holds something.
    other = rt[rt.index("    if (screenFollowsOrientation()) {\n        bool built = false;"):]
    other = other[:other.index("    if (![self guestTurnsItself]) return;")]
    check("...and an app on the landscape screen with no controller that says it "
          "is landscape turns itself after all",
          ("if (w.rootViewController || w.subviews.count) built = true;" in other,
           "if (root && !refused && !beside && !stays) return;" in other,
           "guestTurnsItselfAfterAll();" in other), (True, True, True))
    # Or that says nothing and draws with GL, in a binary from before iOS 8:
    # with a portrait window and no controller, nothing turned its world for
    # it -- such a guest rotates its projection by the device's orientation and
    # never sets the bar. A splash image alone is not enough, since the
    # controller UIKit turns can come after it.
    check("...or one from before iOS 8 that draws with GL and says nothing",
          ("if (!guestSaidLandscape() &&\n"
           "            !(old_binary && (!owner || owner_turned_nothing) && guestWindowsDrawWithGL()) &&\n"
           "            !beside && !stays)\n"
           "            return;" in other,
           other.index("if (!built) return;") < other.index("if (!guestSaidLandscape() &&"),
           other.index("if (!guestSaidLandscape() &&") < other.index("g_asked_controller_rotation = true;")),
          (True, True, True))
    # Decided as the main nib is read where the nib is that whole interface --
    # a window, a GL view, no controller -- because the renderer measures its
    # view in -applicationDidFinishLaunching:, before any settle: one measured
    # 1024x768 and drew squeezed into the 768x1024 it got later. And once
    # decided, a controller that appears afterwards does not undo it.
    bridge_src = read_source("core/src/bridge/objc_bridge.mm")
    nibfn = bridge_src[bridge_src.index("bool mainNibIsAWindowNobodyTurned(NSArray* top) {"):]
    nibfn = nibfn[:nibfn.index("\n}\n")]
    # The whole of the lambda that reads the main nib, to the one made after it.
    nib = bridge_src[bridge_src.index("auto loadMainNib = [&](id* nib_delegate) -> bool {"):]
    nib = nib[:nib.index("auto makePrincipal")]
    check("...and the main nib decides it first, when it is a window and a GL view "
          "with no controller in a binary from before iOS 8",
          ("if (couldTurn(obj)) return false;" in nibfn,
           "if (!window || couldTurn(window.rootViewController)) return false;" in nibfn,
           "if (couldTurn(v.nextResponder)) return false;" in nibfn,
           "if (g_screen_follows_orientation && g_screen_bounds_upright &&\n"
           "                    mainNibIsAWindowNobodyTurned(top)) {\n"
           "                    guestTurnsItselfAfterAll();" in nib,
           nib.index("mainNibIsAWindowNobodyTurned(top)") < nib.index("adoptWindow((void*)obj);")),
          (True,) * 5)
    after = bridge_src[bridge_src.index("void guestTurnsItselfAfterAll() {"):]
    after = after[:after.index("\n}\n")]
    reset = bridge_src[bridge_src.index("void setScreenOverride(const std::string& spec) {"):]
    reset = reset[:reset.index("\n}\n")]
    check("...and once decided it stays decided for that launch",
          ("g_turned_itself_after_all = true;" in after,
           "g_turned_itself_after_all = false;" in reset,
           "    if (guestTurnedItselfAfterAll()) return;\n" in rt[rt.index(
               "+ (void)reconsiderGuestRotationWithTurnedFurniture:(BOOL)furnitureTurned {"):]),
          (True, True, True))
    gl = rt[rt.index("static bool guestWindowsDrawWithGL() {"):]
    gl = gl[:gl.index("\n}\n")]
    check("...where drawing with GL is a CAEAGLLayer or the CAMetalLayer that stands for one",
          ('NSClassFromString(@"CAMetalLayer")' in gl, 'NSClassFromString(@"CAEAGLLayer")' in gl,
           "if (depth >= 3) return false;" in gl), (True, True, True))
    bridge = read_source("core/src/bridge/objc_bridge.mm")
    after_all = bridge[bridge.index("void guestTurnsItselfAfterAll() {"):]
    after_all = after_all[:after_all.index("\n}\n")]
    check("...by turning the screen back upright and the launcher's turn back on",
          ("std::to_string(h) + \"x\" + std::to_string(w)" in after_all,
           "g_screen_follows_orientation = false;" in after_all), (True, True))
    # And only where the plist left it to the nib. An app that names a
    # supported-orientations array has answered already: one that names Portrait
    # there, turns its own world and plays correctly may have a controller that
    # would say yes to the question below.
    check("...and only where the bundle had nothing left to say",
          "static bool guestLandscapeIsAGuess(NSString* directory) {" in rt
          and "if (named) return false;" in rt
          and "if (!guestLandscapeIsAGuess(g_session->app.directory)) return;"
          in rt, True)
    # An array naming all four is no statement: an iPad app may name all four,
    # make itself landscape, and have a controller that accepts every
    # orientation -- UIKit turned it, and turning its window as well puts the
    # picture a quarter turn round and in a corner.
    guess = rt[rt.index("static bool guestLandscapeIsAGuess(NSString* directory) {"):]
    guess = guess[:guess.index("\n}\n")]
    check("...where an array naming all four counts as nothing said",
          "if (named && guestOrientationArraySaysNothing(named)) return true;" in guess,
          True)
    check("...and turning the screen back keeps its scale",
          "g_screen_override.substr(at)" in after_all, True)
    # A controller with no opinion is one UIKit never turned: an app need not
    # implement the method at all.
    check("...and a controller with no opinion is left alone",
          "if (![vc respondsToSelector:asks]) {" in rt, True)
    # The pair, in the order the boot sets them: setScreenOverride clears the
    # flag, so it goes first.
    check("...which moves it to the landscape screen and stops the turn",
          "setScreenOverride(turnedScreenSpec(guestScreen(app.directory)));\n"
          "    setScreenFollowsOrientation(true);" in rt, True)
    check("...by turning the upright spec over and nothing else",
          "static std::string turnedScreenSpec(const std::string& upright) {"
          in rt
          and 'if (sscanf(upright.c_str(), "%ux%u", &w, &h) != 2) return upright;'
          in rt, True)
    # Once a session, and cleared by each launch: the last app's answer must
    # not decide the next one's screen.
    check("...once a session, cleared at the start of each launch",
          "g_asked_controller_rotation = false;" in rt
          and "if (g_asked_controller_rotation || !g_session) return;" in rt,
          True)
    # A debugging session that has forced the pair keeps both of them.
    check("...and IOS32_TURN or IOS32_SCREEN still wins",
          'if (getenv("IOS32_TURN") || getenv("IOS32_SCREEN")) return;' in rt,
          True)
    # Before anything is placed, because what it changes is what placing reads.
    chrome = read_source("ios32/GuestChrome.swift")
    settle = chrome[chrome.index("static func settleGuestWindows() {"):]
    check("...asked before the windows are settled",
          "Ios32Runtime.reconsiderGuestRotation(" in settle
          and settle.index("Ios32Runtime.reconsiderGuestRotation(")
          < settle.index("GuestChromeWindow.shared.fitToScreen()"), True)
    # And not moved at all where the view it draws in was already turned with
    # its window's furniture: the move would lay such an app out again.
    check("...and an app whose view was turned with its furniture is left as it is",
          ("if (furnitureTurned) {" in rt,
           "withTurnedFurniture: Ios32Runtime.guestWindows().contains" in chrome),
          (True, True))
    # A question the guest could not take is not a "no". The send is a
    # callback, and a declined callback returns zero: a guest relaunched while
    # two workers held the turn had all four answers declined, was decided as
    # refusing landscape, and its menu stayed upright with its right side cut
    # off. Every rotation question goes through askGuestController, which takes
    # the turn for a quarter second and compares the main thread's decline count
    # around the send; an unanswered one decides nothing and is put again by a
    # settle of its own.
    import re as _re  # noqa: PLC0415
    rot = rt[rt.index("+ (void)reconsiderGuestRotationWithTurnedFurniture:(BOOL)furnitureTurned {"):]
    rot = rot[:rot.index("static void onGuestWindowShown(void* window_ptr) {")]
    ask = rt[rt.index("static BOOL askGuestController(UIViewController* vc, SEL asks, long orientation) {"):]
    ask = ask[:ask.index("\n}\n")]
    unanswered = rt[rt.index("static bool rotationWentUnanswered(UIViewController* vc) {"):]
    unanswered = unanswered[:unanswered.index("\n}\n")]
    check("...and a declined rotation question is no answer: every send goes "
          "through askGuestController",
          (_re.findall(r"objc_msgSend\)\(\w+, asks", rot), "askGuestController(" in rot), ([], True))
    check("...which takes the turn briefly and compares the main thread's declines",
          ("GuestTurn turn(*b, 0.25);" in ask,
           "if (!turn.held()) {\n        g_rotation_unanswered = true;" in ask,
           "const uint64_t before = b->mainDeclinedCalls();" in ask,
           "if (b->mainDeclinedCalls() != before) g_rotation_unanswered = true;" in ask,
           "uint64_t mainDeclinedCalls() const { return main_declined_; }"
           in read_source("core/include/ios32/objc_bridge.h")),
          (True,) * 5)
    # Each of the three asks is followed by the check before anything is
    # decided from it. The second is put by a function of its own, which asks
    # of portrait and of both landscapes.
    asked = [rot.index(ask) for ask in
             ("!askGuestController(root, asks, want)",
              "= landscapeOfAControllerThatRefusesPortrait(vc, asks);",
              "turned_by_uikit = askGuestController(vc, asks, (long)now);")]
    follow = [rot.index("if (rotationWentUnanswered(", s) for s in asked]
    decided = [rot.index(d, s) for s, d in zip(
        asked, ("if (root && !refused && !beside && !stays) return;",
                "if (!landscape) return notHeldSideways();",
                "g_asked_controller_rotation = true;"))]
    check("...each answer checked before anything is decided from it",
          [s < f < d for s, f, d in zip(asked, follow, decided)], [True] * 3)
    swift = read_source("ios32/LauncherModel.swift")
    check("...and an unanswered one decides nothing and is asked again by a settle, "
          "a bounded number of times, in the same session only",
          ("g_asked_controller_rotation = false;" in unanswered,
           "if (++g_rotation_retries > kRetries) {" in unanswered,
           "if (!g_session || g_session_number != session || g_asked_controller_rotation)"
           in unanswered,
           "g_settle_handler();" in unanswered,
           "g_rotation_retries = 0;\n    ++g_session_number;" in rt,
           "Ios32Runtime.setSettleHandler {" in swift
           and "GuestTransition.settleGuestWindows()"
           in swift[swift.index("Ios32Runtime.setSettleHandler {"):][:300]),
          (True,) * 6)

    # The premise: the two bundles really are indistinguishable, and the two
    # controllers really do answer differently. Read here rather than trusted.
    # The pair, and the two apps read after them, are the private overlay's
    # parts (tools/fixtures.py): landscape_key_nibarchive, the one that lays a
    # landscape world out flat, and landscape_key_turns_itself.
    flat = fixture("landscape_key_nibarchive").parent
    itself = fixture("landscape_key_turns_itself")
    if (flat / "Info.plist").exists() and (itself.parent / "Info.plist").exists():
        import plistlib
        same = []
        for app in (flat, itself.parent):
            with open(app / "Info.plist", "rb") as fh:
                info = plistlib.load(fh)
            same.append((info.get("UIInterfaceOrientation"),
                         info.get("UISupportedInterfaceOrientations"),
                         info.get("UIStatusBarHidden")))
        check("the two declare the same thing",
              same[0] == same[1]
              and same[0][0] == "UIInterfaceOrientationLandscapeRight"
              and same[0][1] is None, True)

    # `movs r0, #0; bx lr` -- the whole of the refusing controller's answer, in
    # Thumb, and the reason a controller can be trusted to say no. Read out of
    # the image rather than believed, because the rule rests on the two
    # answering differently and only one of them is measured on a running phone
    # here.
    refuses = b"\x00\x20\x70\x47"

    def _rotation_imp(exe):
        mo = MachO.from_file(str(exe))
        for addr, name in ObjCImage(mo).imp_map().items():
            if name.endswith(" shouldAutorotateToInterfaceOrientation:]"):
                return mo.read(addr, 4)
        return None

    if itself.exists():
        check("the self-turning app's controller is `movs r0, #0; bx lr` and nothing else",
              _rotation_imp(itself), refuses)
    turned = fixture("landscape_key_turned_by_uikit")
    if turned.exists():
        # It tests its argument -- `eors r2, r3` against 3 -- so whatever it
        # answers, it is not the constant refusal above.
        check("...and the controller of the app UIKit turned is not",
              _rotation_imp(turned) not in (None, refuses), True)

    # The app read here is the one the narrowing above exists for: its
    # controller tests its argument and answers yes for a landscape one, and it
    # turns its own world all the same. The array in its plist is what keeps the
    # question away from it. It is the overlay's orientation_array_answers part.
    answered = fixture("orientation_array_answers")
    if (answered.parent / "Info.plist").exists():
        import plistlib
        with open(answered.parent / "Info.plist", "rb") as fh:
            info = plistlib.load(fh)
        check("an app with an array names one, so the bundle has already answered",
              info.get("UISupportedInterfaceOrientations")
              == ["UIInterfaceOrientationPortrait"]
              and info.get("UIInterfaceOrientation")
              == "UIInterfaceOrientationLandscapeRight", True)
        check("...which matters, because its controller does not refuse",
              _rotation_imp(answered) not in (None, refuses),
              True)



_NIB_NOBODY_TURNED_DRIVER = r"""
#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <utility>
#include <vector>

// The SDK the guest was built against, which the bridge reads off its
// bundle; each case below sets it.
static double g_sdk = 4.0;
static double guestLinkedSdkTold() { return g_sdk; }
static id g_never_heard_of = nil;
static bool itsWindowNeverHeardOf(const void* c) { return c == (const void*)g_never_heard_of; }

//@@NEVER@@

// A window as the nib's question sees one -- a view with a root controller.
// Mac Catalyst's UIWindow is not made outside an app, so the cut asks this
// in its place. Unlike UIKit's, it does not put its root's view into itself:
// that is the window of a nib read and not yet shown, which is when the
// question is asked.
@interface NibWindow : UIView
@property(nonatomic, retain) UIViewController* rootViewController;
@end
@implementation NibWindow
@end

//@@CUT@@

// A view drawn with GL, as the stand-in's EAGLView is: a CAMetalLayer.
@interface GuestGLView : UIView
@end
@implementation GuestGLView
+ (Class)layerClass { return [CAMetalLayer class]; }
@end

// A controller of a class of the guest's own, which answers the rotation
// question itself.
@interface GuestController : UIViewController
@end
@implementation GuestController
@end

static UIView* glView() { return [[GuestGLView alloc] initWithFrame:CGRectMake(0, 0, 320, 480)]; }
static UIView* plainView() { return [[UIView alloc] initWithFrame:CGRectMake(0, 0, 320, 480)]; }
static NibWindow* aWindow() { return [[NibWindow alloc] initWithFrame:CGRectMake(0, 0, 320, 480)]; }

static void ask(const char* what, double sdk, NSArray* top) {
    g_sdk = sdk;
    printf("%s, SDK %g: %s\n", what, sdk,
           mainNibIsAWindowNobodyTurned(top) ? "turns its own world" : "left to its controller");
}

int main() {
    @autoreleasepool {
        // The game's nib: a window, two plain controllers, and its GL view
        // the view of one of them, here the window's root.
        auto rootWithGL = [](UIViewController* root) {
            NibWindow* w = aWindow();
            root.view = glView();
            w.rootViewController = root;
            return @[ w, root, [[UIViewController alloc] init] ];
        };
        NSArray* game = rootWithGL([[UIViewController alloc] init]);
        for (double sdk : {3.1, 4.0, 5.1, 0.0, 6.0, 7.1})
            ask("a plain root whose view is the GL view", sdk, game);
        // And once the root's view is in the window, as UIKit puts it there
        // when the window is shown.
        [(NibWindow*)game[0] addSubview:[(UIViewController*)game[1] view]];
        ask("a plain root whose view is the GL view, in the window", 4.0, game);
        ask("a plain root whose view is the GL view, in the window", 6.0, game);
        // The same, the view put straight into the window and no root.
        NibWindow* w2 = aWindow();
        UIViewController* c2 = [[UIViewController alloc] init];
        c2.view = glView();
        [w2 addSubview:c2.view];
        ask("a plain controller's GL view straight in the window", 4.0, @[ w2, c2 ]);
        ask("a plain controller's GL view straight in the window", 6.0, @[ w2, c2 ]);
        // A plain controller of the nib's with nothing in the window, and a
        // GL view of the window's own.
        NibWindow* w3 = aWindow();
        [w3 addSubview:glView()];
        UIViewController* c3 = [[UIViewController alloc] init];
        ask("a plain controller beside a GL view of the window's own", 4.0, @[ w3, c3 ]);
        // No controller at all, as before.
        ask("a window and a GL view and no controller", 4.0, @[ w3 ]);
        ask("a window and a GL view and no controller", 6.0, @[ w3 ]);
        // A controller of the guest's, in each of the three places.
        ask("a root of the guest's class whose view is the GL view", 4.0,
            rootWithGL([[GuestController alloc] init]));
        ask("a controller of the guest's beside a plain root", 4.0,
            [game arrayByAddingObject:[[GuestController alloc] init]]);
        NibWindow* w4 = aWindow();
        UIViewController* c4 = [[GuestController alloc] init];
        c4.view = glView();
        [w4 addSubview:c4.view];
        ask("a GL view of a controller of the guest's straight in the window", 4.0, @[ w4 ]);
        g_never_heard_of = c4;
        ask("...which lay there before it was that one's", 4.0, @[ w4, c4 ]);
        g_never_heard_of = nil;
        // A framework class that is not UIViewController itself.
        NibWindow* w5 = aWindow();
        UIViewController* inside = [[UIViewController alloc] init];
        inside.view = glView();
        UINavigationController* nav =
            [[UINavigationController alloc] initWithRootViewController:inside];
        w5.rootViewController = nav;
        ask("a navigation controller of UIKit's as the root", 4.0, @[ w5, nav ]);
        // Nothing drawn with GL.
        NibWindow* w6 = aWindow();
        UIViewController* c6 = [[UIViewController alloc] init];
        c6.view = plainView();
        w6.rootViewController = c6;
        ask("a plain root with no GL view", 4.0, @[ w6, c6 ]);
        // And the switch.
        setenv("IOS32_PLAIN_CONTROLLER_UPRIGHT", "0", 1);
        ask("with IOS32_PLAIN_CONTROLLER_UPRIGHT=0, a plain root whose view is the GL view", 4.0,
            game);
        ask("with IOS32_PLAIN_CONTROLLER_UPRIGHT=0, a window and a GL view and no controller", 4.0,
            @[ w3 ]);
    }
    return 0;
}
"""


@tier("mac")
def check_a_plain_controller_turned_nothing_before_ios_6() -> None:
    """A UIViewController of the framework's own class, before iOS 6, is no controller UIKit turned.

    Before iOS 6 UIKit turned a controller's view only where the controller
    accepted the orientation, and UIViewController's own
    -shouldAutorotateToInterfaceOrientation: accepted portrait alone. A
    landscape iOS 4 racing game's main nib is a window, two plain
    UIViewControllers and its EAGLView, the view of one of them; the game sets
    a 320x480 viewport and draws its landscape menu a quarter round in it, and
    turns its own UIKit panels where it makes them. The nib's "no controller
    anywhere" test read the plain controllers as controllers UIKit turned, the
    app kept the landscape screen, its view was laid 480x320, and the 320x480
    viewport put the menu on its side in a square at the left of the picture.

    Which controllers those are is a pure function, asked through **m32run
    --never-turned**. The nib's question is cut from the bridge as it stands
    and run against Mac Catalyst's UIKit on nibs made of real controllers and
    a view with a CAMetalLayer, in a window that is a view with a root
    controller (Mac Catalyst's UIWindow is not made outside an app); the
    settle's question is read.
    IOS32_PLAIN_CONTROLLER_UPRIGHT=0 counts every controller, as before.
    """
    print("\na plain controller turned nothing before iOS 6")
    never = [
        # The framework's own class in a guest of iPhone OS 2 to iOS 5, and
        # in one whose bundle names no SDK, which is older than the key.
        "plain/2.2", "plain/3.1", "plain/4.0", "plain/5.1", "plain/0",
    ]
    asked = [
        # From iOS 6 the plist and the controller's mask decided, and a plain
        # controller was turned with its app.
        "plain/6.0", "plain/7.1", "plain/9.0",
        # A class of the guest's answers the question itself.
        "own/3.1", "own/4.0", "own/5.1", "own/6.0",
    ]
    table = never + asked
    r = subprocess.run([str(M32RUN), "--never-turned", *table],
                       capture_output=True, text=True, timeout=30)
    got = {line.split("\t")[0]: line.split("\t")[1]
           for line in r.stdout.strip().splitlines() if "\t" in line}
    check("m32run --never-turned: the framework's own UIViewController before iOS 6, and no other",
          [got.get(a) for a in table], ["never"] * len(never) + ["asked"] * len(asked))
    r = subprocess.run([str(M32RUN), "--never-turned", *table], capture_output=True, text=True,
                       timeout=30, env=dict(os.environ, IOS32_PLAIN_CONTROLLER_UPRIGHT="0"))
    got = {line.split("\t")[0]: line.split("\t")[1]
           for line in r.stdout.strip().splitlines() if "\t" in line}
    check("...and IOS32_PLAIN_CONTROLLER_UPRIGHT=0 has every one asked",
          [got.get(a) for a in table], ["asked"] * len(table))

    src = read_source("core/src/bridge/objc_bridge.mm")
    try:
        at = src.index("bool mainNibIsAWindowNobodyTurned(NSArray* top) {")
        cut = src[at:src.index("\n}\n", at) + 3]
        at = src.index("bool aControllerUIKitNeverTurned(bool plain_class, double linked_sdk) {")
        never_fn = src[at:src.index("\n}\n", at) + 3]
    except ValueError:
        check("the nib's question is where the cut looks for it", False, True)
        return
    check("the nib's question counts a controller only where it could have turned what it holds",
          ("auto couldTurn = [sdk](id obj) {" in cut,
           "!aControllerUIKitNeverTurned([obj class] == [UIViewController class], sdk) &&" in cut,
           "const double sdk = guestLinkedSdkTold();" in cut,
           cut.count("couldTurn("), "isKindOfClass:UIViewController.class]) return false;" in cut),
          (True, True, True, 3, False))
    sdk = subprocess.run(["xcrun", "--sdk", "macosx", "--show-sdk-path"],
                         capture_output=True, text=True).stdout.strip()
    frameworks = f"{sdk}/System/iOSSupport/System/Library/Frameworks"
    with tempfile.TemporaryDirectory() as tmp:
        program = Path(tmp) / "nib.mm"
        program.write_text(_NIB_NOBODY_TURNED_DRIVER.replace("//@@NEVER@@", never_fn)
                           .replace("//@@CUT@@", cut.replace("UIWindow", "NibWindow")))
        exe = Path(tmp) / "nib"
        try:
            built = subprocess.run(
                ["xcrun", "clang++", "-std=c++17", "-fno-objc-arc", "-w",
                 "-target", f"{platform.machine()}-apple-ios17.0-macabi", "-isysroot", sdk,
                 "-iframework", frameworks, "-F", frameworks,
                 "-framework", "UIKit", "-framework", "Foundation", "-framework", "QuartzCore",
                 "-o", str(exe), str(program)], capture_output=True, text=True, timeout=600)
            ran = (subprocess.run([str(exe)], capture_output=True, text=True, timeout=120)
                   if built.returncode == 0 else None)
        except subprocess.TimeoutExpired:
            built, ran = None, None
    turns, left = "turns its own world", "left to its controller"
    check("built and run on Mac Catalyst's UIKit: a nib of a window, plain controllers and a GL view, "
          "before iOS 6, is one nobody turned; a controller of the guest's, a container of UIKit's, "
          "iOS 6 and the switch are not",
          (built.returncode if built else "timed out", built.stderr.strip()[-1500:] if built else "",
           ran.stdout.splitlines() if ran else None),
          (0, "", [
              f"a plain root whose view is the GL view, SDK 3.1: {turns}",
              f"a plain root whose view is the GL view, SDK 4: {turns}",
              f"a plain root whose view is the GL view, SDK 5.1: {turns}",
              f"a plain root whose view is the GL view, SDK 0: {turns}",
              f"a plain root whose view is the GL view, SDK 6: {left}",
              f"a plain root whose view is the GL view, SDK 7.1: {left}",
              f"a plain root whose view is the GL view, in the window, SDK 4: {turns}",
              f"a plain root whose view is the GL view, in the window, SDK 6: {left}",
              f"a plain controller's GL view straight in the window, SDK 4: {turns}",
              f"a plain controller's GL view straight in the window, SDK 6: {left}",
              f"a plain controller beside a GL view of the window's own, SDK 4: {turns}",
              f"a window and a GL view and no controller, SDK 4: {turns}",
              f"a window and a GL view and no controller, SDK 6: {turns}",
              f"a root of the guest's class whose view is the GL view, SDK 4: {left}",
              f"a controller of the guest's beside a plain root, SDK 4: {left}",
              f"a GL view of a controller of the guest's straight in the window, SDK 4: {left}",
              f"...which lay there before it was that one's, SDK 4: {turns}",
              f"a navigation controller of UIKit's as the root, SDK 4: {left}",
              f"a plain root with no GL view, SDK 4: {left}",
              f"with IOS32_PLAIN_CONTROLLER_UPRIGHT=0, a plain root whose view is the GL view, SDK 4: {left}",
              f"with IOS32_PLAIN_CONTROLLER_UPRIGHT=0, a window and a GL view and no controller, SDK 4: "
              f"{turns}",
          ]))
    # Asked where it was asked before: as the main nib is read, before its
    # windows are adopted and shown, on the landscape screen of a binary from
    # before iOS 8.
    nib = src[src.index("auto loadMainNib = [&](id* nib_delegate) -> bool {"):]
    nib = nib[:nib.index("auto makePrincipal")]
    check("...asked as the main nib is read, before its windows are shown",
          ("if (g_screen_follows_orientation && g_screen_bounds_upright &&\n"
           "                    mainNibIsAWindowNobodyTurned(top)) {" in nib,
           0 <= nib.find("mainNibIsAWindowNobodyTurned(top)") < nib.find("adoptWindow((void*)obj);")),
          (True, True))
    # And at a settle, of a root made in code: a plain one in a binary from
    # before iOS 6 is no controller for the GL view's test, and its refusal
    # is the one of its day, not today's UIKit's.
    rt = read_source("core/host/guest_runtime.mm")
    arm = rt[rt.index("    if (screenFollowsOrientation()) {\n        bool built = false;"):]
    arm = arm[:arm.index("    if (![self guestTurnsItself]) return;")]
    check("...and the settle asks the same of a root made in code",
          ("const bool plain = owner && [owner class] == [UIViewController class];" in arm and
           "const bool owner_turned_nothing =\n"
           "            owner && ios32::aControllerUIKitNeverTurned(\n"
           "                         plain || refuses, guestLinkedSdk(g_session->app.directory));" in arm,
           "!(old_binary && (!owner || owner_turned_nothing) && guestWindowsDrawWithGL()) &&" in arm,
           "refused = (root == owner && owner_turned_nothing) ||" in arm,
           0 <= arm.find("const bool owner_turned_nothing =") < arm.find("if (!guestSaidLandscape() &&")
           < arm.find("refused = (root == owner && owner_turned_nothing) ||")
           < arm.find("guestTurnsItselfAfterAll();")),
          (True, True, True, True))
    doc = (ROOT / "docs" / "debugging.md").read_text()
    check("...which docs/debugging.md says",
          "- `IOS32_PLAIN_CONTROLLER_UPRIGHT=0` counts a plain" in doc, True)


@tier("anywhere")
def check_a_controller_that_refuses_both_landscapes_was_left_upright() -> None:
    """A game of iOS 4 whose plist names landscape and whose controller answers no.

    UIKit asked the controller for every orientation, had a no to each and
    turned nothing (tools/devprobe's fw.turned.refused.gl, on an iPhone 5), so
    the game drew its menu a quarter round in the upright view. It never set the
    bar, which was what the settle knew such an app by where it had a controller
    of its own class, so it kept the landscape screen: the view was laid
    480x320 and the menu was on its side, cut off above and below.
    """
    print("\na controller that refuses both landscapes was left upright")
    rt = read_source("core/host/guest_runtime.mm")
    arm = rt[rt.index("    if (screenFollowsOrientation()) {\n        bool built = false;"):]
    arm = arm[:arm.index("guestTurnsItselfAfterAll();")]
    asks = "guestWindowsDrawWithGL() && refusesBothLandscapes(owner);"
    check("the settle asks the guest's own controller, where the app draws with GL and nothing else says",
          ("const bool refuses = owner && !plain && !beside && !stays && !guestSaidLandscape() &&\n"
           "                             " + asks in arm,
           arm.index(asks) < arm.index("if (rotationWentUnanswered(owner)) return;")
           < arm.index("plain || refuses, guestLinkedSdk(") < arm.index("g_asked_controller_rotation = true;")),
          (True, True))
    fn = rt[rt.index("static bool refusesBothLandscapes(UIViewController* vc) {"):]
    fn = fn[:fn.index("\n}\n")]
    check("...for the two landscapes, before iOS 6, of a controller no turn has reached",
          ("!guestLinkedBefore(g_session->app.directory, 6.0) || ![vc respondsToSelector:asks] ||" in fn,
           "g_session->bridge->controllerTurnedTo((__bridge const void*)vc," in fn,
           "askGuestController(vc, asks, UIInterfaceOrientationLandscapeLeft) ||" in fn,
           "askGuestController(vc, asks, UIInterfaceOrientationLandscapeRight);" in fn,
           "return !accepts;" in fn),
          (True, True, True, True, True))
    check("...once, but for a question the guest was too busy for, which is no refusal",
          (fn.index("asked_of == (__bridge const void*)vc) return false;")
           < fn.index("if (g_rotation_unanswered) return false;")
           < fn.index("asked_of = (__bridge const void*)vc;")), True)


@tier("local")
def check_a_guest_that_turns_its_own_view() -> None:
    """Which of the two landscape screens a Unity guest must be told about.

    Unity 3.x turns its own drawing view, in AppController's OrientView: it
    sets a transform, reads [[UIScreen mainScreen] bounds], and sets the view's
    bounds to the **transpose** of what it read. It swaps whatever it is told.

    Handed the turned 568x320 this tree makes for a landscape-only plist, it
    produced a 320x568 drawable and then went on setting glViewport 0 0 1136
    640 into it -- measured, the drawable flipped 1136x640 -> 640x1136 the
    instant -[EAGLView setTransform:] ran, and the picture came up a quarter
    turn out, filling 320 of the window's 568 points. Told the upright 320x568,
    the same swap produces 568x320 and the viewport agrees.

    Unity 4.0 moved that turn onto UnityViewControllerBase and UIKit's own
    autorotation, which is why 4.x guests need the opposite treatment and
    already have it. So the version is the question.

    Read as a whole C string, not as a substring: a digits-dot-digits run
    occurs in plenty of data and what is wanted is the string that is only
    that.

    The census below is the point of the rule. Of the Unity apps in the tree
    four are 3.x. Two declare landscape alone and take this branch; one
    declares every orientation and one none, so neither reaches it -- and
    every 4.x app is untouched. (The census read apps/ and apps/new until the
    tree's apps were gathered into apps/ alone, which added the second pair.)
    """
    print("\na guest that turns its own view")
    src = read_source("core/host/guest_runtime.mm")
    check("the version decides which screen a landscape guest is told about",
          "static bool guestTurnsItsOwnView(NSString* directory) {" in src, True)
    check("...and it is asked at both places the pair is decided",
          "if (guestIsLandscapeOnly(directory) && !guestTurnsItsOwnView(directory)) {"
          in src
          and "const bool turning_for_it = guestIsLandscapeOnly(app.directory) &&"
          in src
          and "setScreenFollowsOrientation(turning_for_it);" in src, True)
    # The same pair, named at the launch site because the answer is now read
    # twice there: once to decide whether to turn the window, and once to
    # decide whether the app has to be told which way it starts instead. See
    # check_the_orientation_it_launches_in.
    check("...and the launch site reads that answer rather than asking twice",
          src.count("guestIsLandscapeOnly(app.directory)") == 1, True)
    check("...major 3 and below turns its own view",
          "return major <= 3;" in src, True)
    # A whole string, not a substring found anywhere in the image.
    check("...matched as a complete C string",
          "if (i < n && p[i]) continue;              // still inside a string"
          in src, True)

    # The census, read out of the bundles rather than trusted.
    import os, plistlib, re as _re
    pat = _re.compile(rb"\x00([0-9]\.[0-9]+\.[0-9]+[fpb][0-9]+)\x00")
    found = {}
    for root in ("apps",):
        d = ROOT / root
        if not d.is_dir():
            continue
        for name in sorted(os.listdir(d)):
            if not name.endswith(".app"):
                continue
            app = d / name
            try:
                with open(app / "Info.plist", "rb") as fh:
                    exe = plistlib.load(fh).get("CFBundleExecutable")
                blob = (app / exe).read_bytes()
            except Exception:
                continue
            m = pat.search(blob)
            if m:
                found[name] = m.group(1).decode()
    if found:
        # Which four bundles those are is the private overlay's.
        census = fixture_values("check_a_guest_that_turns_its_own_view")
        if census is not None:
            threes = sorted(k for k, v in found.items() if int(v[0]) <= 3)
            check("the Unity 3.x apps in the tree are the four known ones",
                  threes, census["unity3_bundles"])
        # And every 4.x one keeps the treatment it has and works on.
        fours = sorted(k for k, v in found.items() if int(v[0]) >= 4)
        check("...and the 4.x ones are untouched", len(fours) >= 4, True)


@tier("anywhere")
def check_a_refusing_controller_turns_its_own_world() -> None:
    """A landscape app whose controller refuses the turn is turned by the launcher.

    Before iOS 6 -shouldAutorotateToInterfaceOrientation: was all UIKit asked,
    so a no is a controller UIKit left upright. An app may name LandscapeRight
    alone, have a controller that answers no, and turn its GL view itself;
    given the landscape screen as well, its menu comes up on its side with a
    third of it off the edge.
    """
    print("\na refusing controller turns its own world")
    rt = read_source("core/host/guest_runtime.mm")
    i = rt.index("// Or one that refuses the landscape it says it is in.")
    region = rt[i:i + 3600]
    check("the controller is asked, for a binary older than iOS 6",
          ("guestLinkedBefore(g_session->app.directory, 6.0)" in region,
           "refused = (root == owner && owner_turned_nothing) ||\n"
           "                          !askGuestController(root, asks, want);" in region,
           "if (root && !refused && !beside && !stays) return;" in region,
           "guestTurnsItselfAfterAll();" in region),
          (True, True, True, True))
    # Unless the bridge turned that controller already on its yes: a no from
    # it later is "do not turn from here", which never undid a turn made. An
    # SDK overlay that has the root controller refuse everything, and sets the
    # bar on the way, must not have the window put on its side.
    chrome = read_source("core/src/bridge/objc_bridge.mm")
    told = chrome[chrome.index("void ObjCBridge::tellControllerWhichWayUp(void* receiver, bool came_again) {"):]
    told = told[:told.index("\n}\n")]
    check("...but not one the bridge turned on its own yes",
          ("!g_session->bridge->controllerTurnedTo((__bridge const void*)root, want)" in region,
           told.index("self_->rotation_accepted_[(const void*)vc] = want;")
           > told.index("if (!asks(vc, @selector(shouldAutorotateToInterfaceOrientation:), want))")),
          (True, True))


@tier("mac")
def check_a_root_the_launcher_adopted_is_not_one_uikit_turned() -> None:
    """A controller is one UIKit turned only where UIKit of the guest's years turned it.

    A window the guest gave no root is given one by the launcher, because
    today's UIKit wants one; the device's window had none. From iOS 6 UIKit
    turned a window's root view controller and what that presented, and a
    controller whose view was added to the window with -addSubview: was not
    turned at all. An iPad game linked against iOS 6 may add its controller's
    view to the window, set no root, and turn its world into the 768x1024 GL
    view the device left it. Its controller answered "UIKit turned it" twice
    over -- linked from iOS 6 before the launcher adopted it, the window's
    root after -- so the view was laid 1024x768 with nothing noted, and the
    portrait picture lay on its side in three quarters of the window with
    the touches a quarter turn from the buttons.

    The decision is ios32::whoseTurnAControllersViewIs, run by **m32run
    --uikit-turned**; where the adoption is noted, forgotten and read is
    read, the launcher being Swift and the runtime's half needing UIKit.
    """
    print("\na root the launcher adopted is not one UIKit turned")
    # <linked before 6><linked before 8><root><adopted><presented>
    asked = ["01100", "01110", "01000", "01001", "01111", "11100", "11110", "11000", "11001",
             "00100", "00110", "00000", "00001"]

    def answers(env: dict | None = None) -> list[str]:
        r = subprocess.run([str(M32RUN), "--uikit-turned", *asked], capture_output=True,
                           text=True, timeout=60, env=env)
        return [line.split("\t")[1] for line in r.stdout.splitlines() if "\t" in line]

    # From iOS 6: the root the guest set, and what was presented. Before:
    # "UIKit" for all five. The root the guest set is asked whether it
    # autorotates: see
    # check_a_root_that_refuses_to_autorotate_is_not_one_uikit_turned.
    check("m32run --uikit-turned: from iOS 6 the root the guest set and what it presented, and no other controller",
          answers()[:5], ["asked since", "nobody", "nobody", "UIKit", "UIKit"])
    # Before iOS 6 the root the guest set as before, and every other
    # controller is asked -- the adopted root with them, which was "UIKit".
    check("...before iOS 6 the root the guest set, and every other is asked, the adopted root with them",
          answers()[5:9], ["UIKit", "asked", "asked", "asked"])
    # From iOS 8 a window is the landscape's own shape and nothing is asked.
    check("...and from iOS 8 every controller, as before",
          answers()[9:], ["UIKit"] * 4)
    check("IOS32_TURN_ADOPTED=0 answers for any root and any later SDK's controller as before",
          answers({**os.environ, "IOS32_TURN_ADOPTED": "0"}),
          ["UIKit"] * 5 + ["UIKit", "UIKit", "asked", "asked"] + ["UIKit"] * 4)
    check("...and the switch is written down",
          "`IOS32_TURN_ADOPTED=0`" in read_source("docs/debugging.md"), True)
    rt = read_source("core/host/guest_runtime.mm")
    name = "+ (BOOL)controllerTurnsItsView:(UIViewController*)controller inWindow:(UIWindow*)window {"
    fn = rt[rt.index(name):]
    fn = fn[:fn.index("\n}\n")]
    check("the runtime asks it with the root, who set it and whether the controller was presented",
          ("const bool root = window.rootViewController == controller;" in fn,
           "const bool adopted = root && ios32::isARootTheLauncherAdopted(" in fn,
           "guestLinkedBefore(g_session->app.directory, 6.0),\n"
           "        guestLinkedBefore(g_session->app.directory, 8.0), root, adopted,\n"
           "        controller.presentingViewController != nil);" in fn,
           fn.count("return YES;"),
           fn.index("if (whose == ios32::ViewsTurn::kUIKits) return YES;")
           < fn.index("const bool asked_then = whose == ios32::ViewsTurn::kTheErasQuestion;")
           < fn.index("const long now = ios32::hostInterfaceOrientation();")),
          (True, True, True, 8, True))
    # Nobody's turn is a no without a question: from iOS 6 UIKit did not ask
    # this controller for it. Only once the yeses every controller has are
    # past -- no landscape, a controller the bridge turned -- and kept, so it
    # is said once.
    check("...nobody's is a no with no question put, kept as an answer is and said once",
          ("asked_since || (asked_then && [controller respondsToSelector:asks]);" in fn,
           fn.index("if (b->controllerTurnedTo((__bridge const void*)controller, now)) return YES;")
           < fn.index("const bool has_an_opinion =")
           < fn.index("objc_setAssociatedObject(controller, answer,")
           < fn.index("} else if (!turns && !asked_then) {"),
           "so UIKit from iOS 6 never \"\n             \"turned its view\"," in fn),
          (True, True, True))
    # Only a guest's own class is excused the era's question; a later SDK's
    # controller of UIKit's own class in a window with no root was not turned
    # either.
    check("...and a controller of UIKit's own class is excused only the era's question",
          "if (asked_then) {\n        const std::string& prefix = b->classPrefix();" in fn, True)
    chrome = read_source("ios32/GuestChrome.swift")
    adopt = chrome[chrome.index("static func adoptGuestRoots() {"):]
    adopt = adopt[:adopt.index("\n    }\n")]
    check("the launcher notes the root it adopts, as it gives the window that root",
          re.sub(r"\s*//[^\n]*", "", adopt).count(
              "Ios32Runtime.resize(sub, to: w.bounds.size) { w.rootViewController = vc }\n"
              "                    }\n"
              "                    Ios32Runtime.quietGuestDisappearance(false)\n"
              "                    Ios32Runtime.noteAdoptedRoot(vc, in: w)"), 1)
    check("...through the runtime, to the bridge's note",
          ("+ (void)noteAdoptedRoot:(UIViewController*)controller inWindow:(UIWindow*)window;"
           in read_source("core/host/guest_runtime.h"),
           "+ (void)noteAdoptedRoot:(UIViewController*)controller inWindow:(UIWindow*)window {\n"
           "    ios32::noteARootTheLauncherAdopted((__bridge const void*)window,\n"
           "                                       (__bridge const void*)controller);\n}" in rt),
          (True, True))
    bridge = read_source("core/src/bridge/objc_bridge.mm")
    i = bridge.index('strcmp(sel_name, "setRootViewController:") == 0 && receiver &&\n'
                     "        std::find(guest_windows_.begin(), guest_windows_.end(),")
    arm = bridge[i:i + 1400]
    check("a root the guest sets itself is the guest's from then on, and the note goes with the launch",
          ("runOnMainThread(^{" in arm
           and arm.index("runOnMainThread(^{")
           < arm.index("forgetARootTheLauncherAdopted((const void*)window);")
           < arm.index("IMP hide = class_getMethodImplementation([UIWindow class],"),
           "    g_upright_view_controller.store(nullptr, std::memory_order_relaxed);\n"
           "    g_adopted_roots.clear();" in bridge,
           "return controller && it != g_adopted_roots.end() && it->second == controller;"
           in bridge),
          (True, True, True))
    # The window shown on the landscape screen was turned for a controller
    # with no rotation method "by the plist" from iOS 6: the same premise.
    shown = rt[rt.index("static void turnAWindowShownOnTheLandscapeScreen(UIWindow* w) {"):]
    shown = shown[:shown.index("\n}\n")]
    check("a window shown on the landscape screen is turned by the plist only for the root the guest set",
          ("} else if (guestLinkedBefore(g_session->app.directory, 6.0)) {\n"
           "        return;\n"
           "    } else if (w.rootViewController != vc ||\n"
           "               ios32::isARootTheLauncherAdopted((__bridge const void*)w,\n"
           "                                                (__bridge const void*)vc)) {" in shown),
          True)


@tier("mac")
def check_a_root_that_refuses_to_autorotate_is_not_one_uikit_turned() -> None:
    """On iOS 6 and 7 the root a guest set is one UIKit turned unless it answers -shouldAutorotate with a no.

    UIKit of those years turned a root's view through its autorotation and
    asked the root -shouldAutorotate first. A game linked against iOS 6.1 may
    show its help pages from a root that answers yes and play from a second
    root whose -shouldAutorotate answers no: its GL view is made 320x568, the
    640x1136 surface is never made again, and it draws its world a quarter
    round into that, which is right only in a view UIKit left upright. Taken
    for a root UIKit had turned, the view had the landscape window's shape
    with nothing noted, and the renderer had no note to give the portrait
    shape back by.

    The decision is ios32::whoseTurnAControllersViewIs, run by **m32run
    --uikit-turned**; the asking and the launcher's half are read.
    """
    print("\na root that refuses to autorotate is not one UIKit turned")
    # <linked before 6><linked before 8><root><adopted><presented>
    asked = ["01100", "01101", "11100", "01110", "01000", "00100"]

    def answers(env: dict | None = None) -> list[str]:
        r = subprocess.run([str(M32RUN), "--uikit-turned", *asked], capture_output=True,
                           text=True, timeout=60, env=env)
        return [line.split("\t")[1] for line in r.stdout.splitlines() if "\t" in line]

    # Before: "UIKit" for the first two. From iOS 8 the window is the
    # landscape's own and nothing is asked.
    check("m32run --uikit-turned: on iOS 6 and 7 the root the guest set is asked the later question; before and after, it is UIKit's as it was",
          answers(), ["asked since", "asked since", "UIKit", "nobody", "nobody", "UIKit"])
    check("IOS32_TURN_REFUSED_ROOT=0 takes the root the guest set for one UIKit turned, as before, and moves nothing else",
          answers({**os.environ, "IOS32_TURN_REFUSED_ROOT": "0"}),
          ["UIKit", "UIKit", "UIKit", "nobody", "nobody", "UIKit"])
    check("...and the switch is written down",
          "`IOS32_TURN_REFUSED_ROOT=0`" in read_source("docs/debugging.md"), True)
    rt = read_source("core/host/guest_runtime.mm")
    name = "+ (BOOL)controllerTurnsItsView:(UIViewController*)controller inWindow:(UIWindow*)window {"
    fn = rt[rt.index(name):]
    fn = fn[:fn.index("\n}\n")]
    # UIKit's own -shouldAutorotate answers yes, so only a guest's is put, and
    # put as every rotation question is: with the guest turn held, a question
    # nobody took being no answer.
    check("the root is asked -shouldAutorotate where the guest has one of its own, and UIKit's is a yes",
          ("const bool asked_since = whose == ios32::ViewsTurn::kTheLaterQuestion;" in fn,
           'if (asked_since && !b->guestImplements((__bridge void*)controller, "shouldAutorotate"))\n'
           "        return YES;" in fn,
           "SEL asks = asked_since ? @selector(shouldAutorotate)\n"
           "                           : @selector(shouldAutorotateToInterfaceOrientation:);" in fn,
           "turns = askGuestController(controller, asks, now);" in fn,
           fn.index("const bool asked_since =") < fn.index("const long now = ios32::hostInterfaceOrientation();")
           < fn.index("if (b->controllerTurnedTo((__bridge const void*)controller, now)) return YES;")
           < fn.index("SEL asks = asked_since")),
          (True, True, True, True, True))
    # Kept apart from the answer to the other questions: a controller judged
    # before it was the root has a no from then that is not this one's.
    check("...and its answer is kept apart from what the controller was told as no root",
          ("static char kAutorotatesAnswer;" in rt,
           "const void* const answer = asked_since ? &kAutorotatesAnswer : &kTurnsItsViewAnswer;" in fn,
           "objc_getAssociatedObject(controller, answer);" in fn,
           "objc_setAssociatedObject(controller, answer, @(now * 2 + (turns ? 1 : 0))," in fn,
           "answers -shouldAutorotate with a \"\n             \"no, so UIKit of iOS 6 and 7 never turned its view\"," in fn),
          (True, True, True, True, True))
    # The launcher's half: a GL view that already has the landscape window's
    # shape is noted with the portrait one where no controller UIKit turned
    # owns it. Before, any owner at all kept the note off.
    chrome = read_source("ios32/GuestChrome.swift")
    turn = chrome[chrome.index("private static func turnToTheWindow(_ v: UIView, in w: UIWindow) {"):]
    turn = turn[:turn.index("\n    }\n")]
    fills = turn[turn.index("if around.width > around.height,\n"):]
    fills = fills[:fills.index("return\n")]
    check("a GL view that fills its landscape window is noted with the portrait shape unless a controller UIKit turned owns it",
          ("Ios32Runtime.guestSaidLandscape(), !aTurnedControllerOwns(v, below: w)," in fills,
           "!aControllerOwns(v, below: w)" in fills,
           "v.layer is CAMetalLayer || v.layer is CAEAGLLayer," in fills,
           'v.layer.value(forKey: "ios32TurnedFrom") == nil {' in fills,
           "v.layer.setValue(NSValue(cgSize: CGSize(width: inside.height, height: inside.width)),"
           in fills,
           "v.frame = " in fills),
          (True, False, True, True, True, False))


@tier("mac")
def check_a_turned_storage_is_given_back_after_a_time() -> None:
    """A surface that is its layer's note to the pixel is given back after a time, not after thirty presents.

    The renderer gives a view its portrait shape back when the guest has
    drawn portrait into the turned surface for thirty presents in a row. A
    game that presents only when its picture changes made four to six
    presents in a whole session, and its 640x1136 picture stayed squeezed
    into a view 568 points wide for all of it. Where the evidence is the
    surface itself -- the shape noted on the layer times the scale is the
    surface, given once and never made again -- no later frame adds to it:
    the wait is half a second from the first such present, and the main
    queue looks again by itself for a guest that has stopped drawing.

    The decision is ios32::aTurnedDrawingIsGivenBack, run by **m32run
    --given-back**; the renderer's half needs a layer and is read.
    """
    print("\na turned storage is given back after a time")
    # <presents>:<seconds>:<viewport><storage><projection><the note is the storage>
    asked = ["1:0.6:0101", "5:0.5:0101", "1:0.4:0101", "29:0.1:0101", "30:0.1:0101",
             "2:9:1000", "29:9:1000", "30:0.5:1000", "29:9:0010", "30:0.5:0010",
             "29:9:0100", "30:0.5:0100", "29:9:1001", "29:9:0011", "29:9:1110",
             "40:9:0000", "40:9:0001", "0:9:0101", "1:0.6:1101", "x", "1:0.6:01", "1:0.6:0101z"]
    back, waits = "given back", "waits"
    want = [back, back, waits, waits, back,
            waits, waits, back, waits, back,
            waits, back, waits, waits, waits,
            waits, waits, waits, back, "?", "?", "?"]
    r = subprocess.run([str(M32RUN), "--given-back", *asked], capture_output=True, text=True,
                       timeout=60)
    got = {line.split("\t")[0]: line.split("\t")[1]
           for line in r.stdout.strip().splitlines() if "\t" in line}
    # Before: the arm did not exist, and thirty presents were needed whatever
    # the evidence.
    check("m32run --given-back: the note is the storage, one present, 0.6 s: given back",
          [got.get(a) for a in asked[:5]], want[:5])
    check("...a viewport or a projection alone, and a storage that is not the note's, keep their thirty presents",
          [got.get(a) for a in asked[5:15]], want[5:15])
    check("...nothing without evidence or without a present, and a malformed row is refused",
          [got.get(a) for a in asked[15:]], want[15:])
    gl = read_source("core/src/metal_gl.mm")
    watch = gl[gl.index("static void watchTheTurn() {"):]
    watch = watch[:watch.index("\n}\n")]
    # The note is the storage: the drawable is its layer's transpose, and the
    # shape noted on the layer at the layer's scale is the drawable.
    check("the renderer reads the note against the surface before it counts",
          ('NSValue* from = storage_turned ? [s.layer valueForKey:@"ios32TurnedFrom"] : nil;' in watch,
           "const bool note_is_the_storage = from && fabs(noted.width * sc - fw) < 1.0 &&\n"
           "                                     fabs(noted.height * sc - fh) < 1.0;" in watch,
           "if (++s.turn_frames == 1) s.turn_since = now;" in watch,
           "if (++s.turn_frames < 30) return;" in watch,
           0 < watch.find("const bool note_is_the_storage =")
           < watch.find("if (!ios32::aTurnedDrawingIsGivenBack(s.turn_frames, now - s.turn_since, viewport_turned,\n"
                        "                                          storage_turned, projection_turned,\n"
                        "                                          note_is_the_storage))\n        return;")),
          (True, True, True, False, True))
    check("...a run that breaks starts its count and its time again",
          "    if (!viewport_turned && !storage_turned && !projection_turned) {\n"
          "        s.turn_frames = 0;\n        s.turn_since = 0;\n        return;\n    }" in watch, True)
    # One look from the main queue, for a guest that does not present again.
    again = gl[gl.index("static void lookAgainAtATurnedStorage(CAMetalLayer* layer) {"):]
    again = again[:again.index("\n}\n")]
    check("the main queue is asked to look again once, the wait after the first such present",
          ("if (note_is_the_storage && !s.turn_recheck.exchange(true)) {" in watch,
           "(int64_t)(ios32::kTurnedStorageWait * NSEC_PER_SEC))," in watch,
           "lookAgainAtATurnedStorage(again);" in watch,
           "S().turn_recheck.store(false);" in again,
           "constexpr double kTurnedStorageWait = 0.5;" in read_source("core/include/ios32/metal_gl.h"),
           "storage_turned && note_is_the_storage && seconds >= kTurnedStorageWait;" in gl),
          (True, True, True, True, True, True))
    check("...and reads it all again: the note, the layer its transpose, the surface still the note's",
          ('NSValue* from = [layer valueForKey:@"ios32TurnedFrom"];' in again,
           "if (!v || !v.superview || !from) return;" in again,
           "fabs(b.width - was.height) >= 1.0" in again and "fabs(b.height - was.width) >= 1.0" in again,
           "fabs(d.width - was.width * sc) >= 1.0" in again
           and "fabs(d.height - was.height * sc) >= 1.0" in again,
           "const CGSize d = layer.drawableSize;" in again),
          (True, True, True, True, True))
    check("...under the renderer's lock, not after a present has given the shape back",
          ("ios32::GlLock gl_lock;" in again,
           "if (now.layer != layer || now.turn_layer != (const void*)layer || now.turn_undone)\n"
           "            return;" in again,
           0 < again.find("ios32::GlLock gl_lock;") < again.find("now.turn_undone = true;")
           < again.find("    }\n    giveAViewItsShapeBack(layer);")),
          (True, True, True))
    # One give-back for both, on the main thread; nothing of it written out
    # twice.
    give = gl[gl.index("static bool giveAViewItsShapeBack(CAMetalLayer* layer) {"):]
    give = give[:give.index("\n}\n")]
    check("the present and the look again make the same give-back",
          (gl.count("if (giveAViewItsShapeBack(layer) ||"), again.count("giveAViewItsShapeBack(layer);"),
           gl.count("v.bounds = CGRectMake(0, 0, was.width, was.height);"),
           gl.count('[layer setValue:@YES forKey:@"ios32TurnedByLauncher"];'),
           "v.bounds = CGRectMake(0, 0, was.width, was.height);" in give,
           '[layer setValue:nil forKey:@"ios32TurnedFrom"];' in give,
           "dispatch_async(dispatch_get_main_queue(), ^{\n        undoTheTurn(layer);" in watch),
          (1, 1, 1, 1, True, True, True))
    # The surface is the same one after such a give-back, so the guest's
    # whole-surface viewport and the projection it made for it are not
    # exchanged: there is no size to turn back from.
    check("a surface that was the note's all along leaves no size to turn back from",
          ("    if (!note_is_the_storage) {\n        s.turned_w = fw;\n        s.turned_h = fh;\n    }" in watch,
           watch.count("s.turned_w = fw;"), "turned_w" in again, "turned_w" in give),
          (True, 1, False, False))
    # A view the bridge turned with its controller has a note of its own
    # (noteTheUprightShape), and is what the app asked for: a surface that is
    # not made again yet, or a projection, is no reason to take it back.
    # Before: a game that set its viewport and a quarter turn once, by the
    # surface it was made with, lay on its side for good.
    era = 'if (!from && viewport_turned) from = [s.layer valueForKey:@"ios32EraTurnedFrom"];'
    check("a view turned with its controller is given its shape back for an upright viewport alone, after thirty",
          (0 < watch.find("note_is_the_storage))\n        return;")
           < watch.find('if (!from) from = [s.layer valueForKey:@"ios32TurnedFrom"];')
           < watch.find(era) < watch.find("    if (!from) return;\n    s.turn_undone = true;"),
           watch.count("ios32EraTurnedFrom"), "ios32EraTurnedFrom" in again), (True, 1, False))
    check("...by the same give-back, which forgets both notes",
          ("NSValue* from = owedItsShape(layer);" in give
           and 'return [layer valueForKey:@"ios32TurnedFrom"] ?: [layer valueForKey:@"ios32EraTurnedFrom"];' in gl,
           '[layer setValue:nil forKey:@"ios32EraTurnedFrom"];' in give), (True, True))


@tier("anywhere")
def check_the_apps_frameworks_are_loaded() -> None:
    """Every public framework the app links is loaded before its classes bind.

    dyld loaded what the load commands list whether or not anything bound to
    it; the bridge only loaded a library a bind named. An app may link
    AdSupport and reach ASIdentifierManager by name only.
    """
    print("\nthe app's frameworks are loaded")
    rt = read_source("core/host/guest_runtime.mm")
    i = rt.index("static std::vector<std::string> linkedLibraries(NSString* path)")
    body = rt[i:rt.index("// What jetsam measures the process against.", i)]
    check("the load commands are read from every ARM slice, all five linking kinds",
          ("if (be32(arch) == 12) slices.push_back(be32(arch + 8));" in body,
           "cmd == 0xC || cmd == 0x80000018u || cmd == 0x8000001Fu" in body,
           "cmd == 0x20 || cmd == 0x80000023u" in body),
          (True, True, True))
    check("...public frameworks only, through loadImportLibrary",
          ('static const std::string kRoot = "/System/Library/Frameworks/";' in body,
           'bridge.loadImportLibrary(lib.substr(slash + 1), "the app\'s load commands");' in body),
          (True, True))
    boot = rt[rt.index('bootf("binding classes");'):]
    check("...before the classes are bound",
          boot.index("linkTheAppsFrameworks(*s->bridge, app.directory);")
          < boot.index("s->bridge->bindClasses();"), True)


@tier("anywhere")
def check_the_view_dump_walks_guest_layers() -> None:
    """IOS32_VIEWDUMP walks the layers that are nobody's view, and says if they
    were ever committed; IOS32_ANIMWATCH follows each animation added.

    A guest may build its screen out of CALayer subclasses that draw in
    -drawInContext:, and such a screen can be black with every one of them
    present: a dump that names only views says nothing of layers that never
    reached the render server.
    """
    print("\nthe view dump walks guest layers")
    src = read_source("core/host/guest_runtime.mm")
    dump = src[src.index("void dumpViewTree(UIView* v, int depth) {"):]
    dump = dump[:dump.index("\n}\n")]
    check("non-view layers are walked to depth, with their contents and commit state",
          ("if (ios32::objectOfKind(sub.delegate, UIView.class)) continue;" in dump,
           "CALayer* shown = l.presentationLayer;" in dump,
           '" NEVER COMMITTED, not even after a flush"' in dump,
           "l.contents ? object_getClassName(l.contents) : \"nil\"" in dump),
          (True, True, True, True))
    check("...and IOS32_ANIMWATCH says who an animation tells and whether it finished",
          ('if (getenv("IOS32_ANIMWATCH")) {' in src,
           "[layer animationForKey:held] ? \"still there\"" in src),
          (True, True))


@tier("anywhere")
def check_a_landscape_only_controller_without_a_plist_is_held_sideways() -> None:
    """A pre-iOS 6 app naming no orientation, whose controller accepts only landscape, gets the landscape screen.

    An app may name none while its controller refuses portrait, and its
    1024x768 menu then comes up in the upright window with a quarter of it off
    the edge and white below. A launch orientation of Portrait is no more of a
    statement -- it is the default -- and an app may name it while its
    controller accepts only the two landscapes. Nor is an array naming all
    four.

    And a controller whose own view is drawn with GL is asked like any other.
    For a while one was not, once its GL layer had storage: a game whose
    cocos2d view is its root controller's view went 480x320 to 800x800 to
    960x640 in a 480x320 window after the move, and the view was taken for one
    that measures once. It measures again at every layout. The sizes were its
    template's -willRotateToInterfaceOrientation: writing the screen times the
    scale factor, sent by UIKit's own rotation once the host was turned, and
    the two window resizes after it; the written size is put back as the
    callback is left now, as UIKit's turn of the day wrote over it. Kept
    upright for its storage, every game of that template -- a controller that
    accepts only the landscapes, under a plist that says nothing -- drew its
    landscape scene in an upright window with the right-hand third off the
    edge.
    """
    print("\na landscape-only controller without a plist is held sideways")
    gr = read_source("core/host/guest_runtime.mm")
    helper = gr[gr.index("static bool guestDeclaresNoOrientation(NSString* directory) {"):]
    helper = helper[:helper.index("\n}\n")]
    check("no orientation is no supported array (or all four), and a launch orientation absent or Portrait",
          ("if (named && !guestOrientationArraySaysNothing(named) && guestOrientationArrayNamesALandscape(named))\n"
           "        return false;" in helper,
           "return !launch || ([launch isKindOfClass:NSString.class] &&" in helper,
           '[launch isEqualToString:@"UIInterfaceOrientationPortrait"]);' in helper),
          (True, True, True))
    arm = gr[gr.index("    const bool by_its_controller = guestDeclaresNoOrientation(g_session->app.directory) &&"):]
    arm = arm[:arm.index("    if (![self guestTurnsItself]) return;")]
    asker = gr[gr.index("static long landscapeOfAControllerThatRefusesPortrait(UIViewController* vc, SEL asks) {"):]
    asker = asker[:asker.index("\n}\n")]
    check("...asked of a pre-6 root controller, a GL view beside it or none, portrait refused and a landscape accepted",
          ("guestLinkedBefore(g_session->app.directory, 6.0)" in arm,
           "if (![vc respondsToSelector:asks]) return notHeldSideways();" in arm
           and "guestGLViewBesideTheController" not in arm,
           "const bool upright = accepts(UIInterfaceOrientationPortrait) ||" in asker,
           # LandscapeLeft first, as the device asked. The right was asked first.
           "const bool left = !upright && accepts(UIInterfaceOrientationLandscapeLeft);\n"
           "    const bool right = !upright && !left && accepts(UIInterfaceOrientationLandscapeRight);" in asker,
           arm.index("const long landscape = landscapeOfAControllerThatRefusesPortrait(vc, asks);")
           < arm.index("if (rotationWentUnanswered(vc)) return;")
           < arm.index("if (!landscape) return notHeldSideways();")),
          (True, True, True, True, True))
    check("...given the landscape screen, and the host turned to the landscape it accepts",
          ("setScreenOverride(turnedScreenSpec(guestScreen(app.directory)));" in arm,
           "setScreenFollowsOrientation(true);" in arm,
           "handler(mask);" in arm,
           "right ? UIInterfaceOrientationMaskLandscapeRight" in arm),
          (True, True, True, True))
    # Before: `if (gl(vc.viewIfLoaded, 0)) return;` stood between the GL view
    # beside the controller and the four questions, and asked the backend
    # whether the layer had storage.
    beside = "if (![vc respondsToSelector:asks]) return notHeldSideways();"
    asked = arm[arm.index(beside):]
    asked = asked[:asked.index("const long landscape = ")]
    code = "\n".join(line for line in asked.splitlines()
                     if not line.strip().startswith("//"))
    check("...and a GL view in the controller's own view does not keep it upright, storage or none",
          ("gl(vc.viewIfLoaded" in arm,
           "metalGlLayerHasStorage" in arm,
           "CAMetalLayer" in arm or "CAEAGLLayer" in arm,
           "return" in code.replace(beside, "")),
          (False, False, False, False))
    mg = read_source("core/src/metal_gl.mm")
    head = read_source("core/include/ios32/metal_gl.h")
    check("...so the backend keeps no mark of which layers were given storage",
          ("metalGlLayerHasStorage" in mg, "kGivenStorage" in mg,
           "metalGlLayerHasStorage" in head),
          (False, False, False))
    # What had made the old answer look right is answered where it is made:
    # the size a rotation callback writes into the view is put back as the
    # callback is left, whoever sent it. Without that the move this arm
    # makes leaves a view of scale two 960x640 in its 480x320 window.
    src = read_source("core/src/bridge/objc_bridge.mm")
    tramp = src[src.index("void trampolineCall(ffi_cif* cif, void* ret, void** avalues, Trampoline* t) {"):]
    tramp = tramp[:tramp.index("// A table's counts asked while the guest is still putting it into a view")]
    check("...and the size a rotation callback wrote into the view is put back as the callback is left",
          ("struct ToldSizeGuard {" in src,
           "ToldSizeGuard told_size;" in tramp,
           't->selector == "willRotateToInterfaceOrientation:duration:"' in tramp,
           "told_size.arm(self_obj);" in tramp),
          (True, True, True, True))


@tier("mac")
def check_an_ios6_root_that_allows_only_landscape_holds_its_app_sideways() -> None:
    """An iOS 6 app whose root controller allows only landscape is a landscape app.

    From iOS 6 the plist's array and the root controller's
    -supportedInterfaceOrientations decided together: UIKit launched the app
    in an orientation both allowed and turned the root view. A guest's array
    can name both landscapes and Portrait, and its root controller answer the
    two landscapes. The launcher read the array twice and apart -- the host's
    mask found a portrait and stayed upright, the guest's orientation was the
    first named, a landscape, so its window was turned as for an app that
    turns its own world -- and the game was a small band on its side in an
    upright screen.

    The root is asked, for an SDK of 6 or 7 whose array names a portrait and
    a landscape and not all four, and where what it allows of the array is
    landscape alone the app gets the landscape screen and the host is turned,
    as the held-sideways arm does for an app of before iOS 6. The decision is
    asked of **m32run --root-holds**.
    """
    print("\nan iOS 6 root that allows only landscape holds its app sideways")
    gr = read_source("core/host/guest_runtime.mm")
    fn = gr[gr.index("+ (void)reconsiderGuestRotationWithTurnedFurniture:(BOOL)furnitureTurned {"):]
    # Before: there was no such arm, and the last one left every app whose
    # array is a statement as it was.
    start = "    if (guestLinkedBefore(g_session->app.directory, 8.0) &&\n" \
            "        !guestLinkedBefore(g_session->app.directory, 6.0) &&\n" \
            "        ios32::landscapeARootHoldsItsAppTo("
    check("there is an arm for an SDK of 6 or 7 whose array leaves the way up to the root",
          fn.count(start), 1)
    if start not in fn:
        return
    arm = fn[fn.index(start):]
    arm = arm[:arm.index("    if (![self guestTurnsItself]) return;")]
    check("...after the held-sideways arm and before the one for a guess",
          (fn.index("guestDeclaresNoOrientation(g_session->app.directory) &&") < fn.index(start)
           < fn.index("if (!guestLandscapeIsAGuess(g_session->app.directory)) return;"),),
          (True,))
    check("...which asks a root the guest wrote the answer for, with the guest turn held",
          ('if (b && b->guestImplements((__bridge void*)vc, "supportedInterfaceOrientations")) {' in arm,
           arm.index("GuestTurn turn(*b, 0.25);")
           < arm.index("vc, @selector(supportedInterfaceOrientations));")
           < arm.index("if (rotationWentUnanswered(vc)) return;")
           < arm.index("ios32::landscapeARootHoldsItsAppTo(named, allows);"),
           "if (b->mainDeclinedCalls() != before) g_rotation_unanswered = true;" in arm),
          (True, True, True))
    held = arm[arm.index("const bool said = guestSaidLandscape();"):]
    held = held[:held.index("    if (!g_declared_mask && [self guestTurnsItself]) {")]
    check("...and gives an app held to landscape the landscape screen, the host turned to one landscape",
          ("setScreenOverride(turnedScreenSpec(guestScreen(app.directory)));" in held,
           "setScreenFollowsOrientation(true);" in held,
           "setScreenBoundsUpright(guestLinkedBeforeIOS8(app.directory));" in held,
           "keepGuestSaidLandscape(said);" in held,
           "if (held == UIInterfaceOrientationMaskLandscape) {" in held,
           "handler(mask);" in held),
          (True, True, True, True, True, True))
    said = arm[arm.index("    if (!g_declared_mask && [self guestTurnsItself]) {"):]
    check("...and a window left turned under a host whose mask allows portrait too is said, once a session",
          (arm.index("            return;\n        }\n    }\n")
           < arm.index("    if (!g_declared_mask && [self guestTurnsItself]) {"),
           "[self declaredOrientationsFor:g_session->app];" in said,
           "if (said_for != g_session_number && (host & upright) &&" in said,
           "(host & UIInterfaceOrientationMaskLandscape)) {" in said,
           "said_for = g_session_number;" in said,
           "the plist was read two ways" in said,
           "setScreen" in said or "handler(" in said),
          (True, True, True, True, True, True, False))
    mask = gr[gr.index(
        "static UIInterfaceOrientationMask guestSupportedOrientationMask(NSString* directory) {"):]
    mask = mask[:mask.index("\n}\n")]
    check("...the array read as it is written, from the key for the device the guest is told it is",
          ("for (id o in guestSupportedOrientations(info)) {" in mask,
           "guestOrientationArraySaysNothing" in mask),
          (True, False))
    # Portrait 2, upside down 4, LandscapeRight 8, LandscapeLeft 16.
    asked = [
        # Both landscapes and Portrait, a root that allows the landscapes; one
        # landscape of the two; a plist with one landscape; upside down for
        # the portrait.
        "0x1a/0x18", "0x1a/0x8", "0x1a/0x10", "0xa/0x18", "0x1c/0x18", "0x1e/0x18",
        # A root that allows a portrait the plist names, everything, nothing,
        # or only what the plist does not name.
        "0x1a/0x1a", "0x1a/0x1e", "0x1a/0x2", "0x1a/0", "0xa/0x10", "0x1a/0x4",
        # A plist that has said it already, either way, and one that names
        # all four or nothing.
        "0x18/0x18", "0x8/0x18", "0x2/0x18", "0x6/0x18", "0x1e/0x1e", "0/0x18",
    ]
    r = subprocess.run([str(M32RUN), "--root-holds", *asked],
                       capture_output=True, text=True, timeout=30)
    got = {line.split("\t")[0]: line.split("\t")[1]
           for line in r.stdout.strip().splitlines() if "\t" in line}
    check("...where what the root allows of a both-ways array is landscape and nothing else",
          [got.get(a) for a in asked],
          ["0x18", "0x8", "0x10", "0x8", "0x18", "-"] + ["-"] * 12)


@tier("mac")
def check_a_launch_orientation_that_names_none_is_absent() -> None:
    """An empty UIInterfaceOrientation is a key that is not there.

    Two games of one engine ship a plist whose UIInterfaceOrientation is the
    empty string -- the row an editor wrote out with nothing chosen -- beside
    a supported array naming the two landscapes. The launcher's mask for the
    host read the array and turned the phone landscape. The guest's own
    orientation was read from the older key first: a string, so the array was
    never asked, and no Landscape in it, so the app was upright -- told
    orientation 1 on an upright screen, it drew a 640x960 picture that stood
    as a band in the middle of a landscape host.

    iOS read a launch orientation it did not know as none given. So does
    every reader of the key here now, through one helper, and the array then
    decides for the window and the guest as it did for the host. What counts
    as naming one is asked of **m32run --orientation-name**.
    """
    print("\na launch orientation that names none is absent")
    gr = read_source("core/host/guest_runtime.mm")
    helper = gr[gr.index("static NSString* guestLaunchOrientation(NSDictionary* info) {"):]
    helper = helper[:helper.index("\n}\n")]
    check("the launch orientation is the key's value only where it names an orientation",
          ('id named = guestInfoValue(info, @"UIInterfaceOrientation");' in helper,
           "if (![named isKindOfClass:NSString.class]) return nil;" in helper,
           "return ios32::isAnOrientationName([(NSString*)named UTF8String]) ? named : nil;"
           in helper),
          (True, True, True))
    # Before: five readers took the key's value as it was, an empty string
    # included.
    check("...and every reader of the key asks for it that way",
          (gr.count('@"UIInterfaceOrientation")'), gr.count("guestLaunchOrientation(")),
          (1, 6))
    name = gr[gr.index("NSString* guestOrientationName(NSString* directory) {"):]
    name = name[:name.index("\n}\n")]
    check("...so one that names none leaves the supported array to say which way the guest is",
          (name.index("NSString* declared = guestLaunchOrientation(info);")
           < name.index("NSArray* supported = guestSupportedOrientations(info);")
           < name.index("if (supported) declared = supported.firstObject;"),),
          (True,))
    asked = ["", " ", "UIInterfaceOrientation", "landscape", "0", "YES",
             "UIInterfaceOrientationPortrait", "UIInterfaceOrientationPortraitUpsideDown",
             "UIInterfaceOrientationLandscapeLeft", "UIInterfaceOrientationLandscapeRight",
             "UIDeviceOrientationLandscapeLeft", "Landscape"]
    r = subprocess.run([str(M32RUN), "--orientation-name", *asked],
                       capture_output=True, text=True, timeout=30)
    got = [line.split("\t")[1] for line in r.stdout.splitlines() if "\t" in line]
    check("...and a name is a string with Portrait or Landscape in it; the empty string is none",
          got, ["none"] * 6 + ["named"] * 6)


@tier("mac")
def check_a_plist_that_lists_portrait_never_launches_upside_down() -> None:
    """An array that begins with PortraitUpsideDown and lists Portrait launches in Portrait.

    With no UIInterfaceOrientation, the guest is launched in the first entry
    of its supported array, which stands for the way a person held a game
    whose array begins with a landscape. Twenty bundles list
    PortraitUpsideDown first, as an editor happened to write the four, and
    were told orientation 2 by the status bar, the device and each controller
    -- which no device did to an app it could start upright. Which entry it
    is, is asked of **m32run --orientation-name** with the array.
    """
    print("\na plist that lists Portrait never launches a guest upside down")
    pt, ud, ll, lr = ("UIInterfaceOrientationPortrait", "UIInterfaceOrientationPortraitUpsideDown",
                      "UIInterfaceOrientationLandscapeLeft", "UIInterfaceOrientationLandscapeRight")
    arrays = [[ud, pt, lr, ll], [ud, ll, lr, pt], [ud, pt], [ll, lr, ud, pt], [lr, pt, ud, ll],
              [pt, ud], [ud, ll], [ud, lr, ll], [ll, pt]]
    asked = [",".join(a) for a in arrays]
    out = subprocess.run([str(M32RUN), "--orientation-name", *asked],
                         capture_output=True, text=True, timeout=30)
    got = {line.split("\t")[0]: line.split("\t")[1]
           for line in out.stdout.strip().splitlines() if "\t" in line}
    # Before: the first entry of every one, so PortraitUpsideDown for the
    # first three.
    check("upside down first and Portrait listed is Portrait; every other array is its first entry",
          [got.get(a) for a in asked], [pt, pt, pt, ll, lr, pt, ud, ud, ll])
    gr = read_source("core/host/guest_runtime.mm")
    name = gr[gr.index("NSString* guestOrientationName(NSString* directory) {"):]
    name = name[:name.index("\n}\n")]
    check("the guest's launch orientation is taken from the array that way, where no key gives one",
          (name.index("NSString* declared = guestLaunchOrientation(info);")
           < name.index("if (![declared isKindOfClass:NSString.class]) {")
           < name.index("if (supported) declared = supported.firstObject;")
           < name.find("declared = supported[ios32::launchOrientationAmong(names)];"),),
          (True,))


@tier("mac")
def check_a_plist_orientation_is_its_interface_number() -> None:
    """An orientation's name in an Info.plist is UIInterfaceOrientation's number, LandscapeLeft 4.

    The interface and the device name the two landscapes the other way round:
    the home button on the left is UIInterfaceOrientationLandscapeLeft and
    UIDeviceOrientationLandscapeRight, both 4. A plist's name read as the
    device's is a picture upside down and nothing in any log. The core reads
    a name in one place, ios32::interfaceOrientationNamed, for what the guest
    is told at its launch and for +launchOrientationFor:, which the launcher
    turns the launch image by; asked of **m32run --orientation-number**.
    """
    print("\na plist's orientation is its interface number")
    asked = ["UIInterfaceOrientationLandscapeLeft", "UIInterfaceOrientationLandscapeRight",
             "UIInterfaceOrientationPortraitUpsideDown", "UIInterfaceOrientationPortrait",
             "UIInterfaceOrientationLandscape", "", "nonsense"]
    r = subprocess.run([str(M32RUN), "--orientation-number", *asked],
                       capture_output=True, text=True, timeout=30)
    got = [line.split("\t")[1] for line in r.stdout.splitlines() if "\t" in line]
    check("LandscapeLeft 4, LandscapeRight 3, PortraitUpsideDown 2, Portrait and nothing 1",
          got, ["4", "3", "2", "1", "3", "1", "1"])
    gr = read_source("core/host/guest_runtime.mm")
    check("...which is what the guest is told at launch and what the launcher's launch image is turned by",
          (gr.count("ios32::interfaceOrientationNamed(guestOrientationName(app.directory).UTF8String)"),
           "+ (NSInteger)launchOrientationFor:(Ios32AppEntry*)app {" in gr),
          (2, True))


@tier("mac")
def check_a_controller_is_told_the_orientation_the_guest_is_told() -> None:
    """A guest whose window the launcher turns is answered, asking a controller its -interfaceOrientation, the orientation it is told everywhere else.

    UIKit answers that question from a window and a scene the guest never
    sees. A Unity 3 game whose plist names its landscape only in the
    supported array asks its root controller as it starts, turns its GL view
    by the answer -- a quarter clockwise for LandscapeRight, anticlockwise
    for LandscapeLeft, as UIKit of the day turned a root view -- and never
    asks again. Told LandscapeLeft by its plist and its window turned back
    for it, it was answered the other landscape by UIKit, and its view and
    its window turned the same way round: every screen after its splash
    upside down. The answer is now hostInterfaceOrientation's, which
    -statusBarOrientation and -[UIDevice orientation] answer, for a guest
    whose window the launcher turns; a turn of the host on its way is still
    the answer while there is one, and a guest given the landscape screen is
    still UIKit's to answer. Asked of **m32run --controller-told**, with
    IOS32_CONTROLLER_TOLD=0 as before; the arm in the bridge is read, and the
    view dump says a view's turn, which is how a simulator shows which way
    round the guest turned its view.
    """
    print("\na controller is told the orientation the guest is told")
    asked = ["0/4/0", "0/3/0", "0/1/0", "0/2/0", "1/4/0", "1/3/0", "1/4/3", "0/4/3", "0/0/0",
             "0/5/0", "x"]
    env = {k: v for k, v in os.environ.items()
           if k not in ("IOS32_CONTROLLER_TOLD", "IOS32_CONTROLLER_KEEPS_ITS_TURN")}

    def answers(env: dict, asked: list = asked) -> list:
        r = subprocess.run([str(M32RUN), "--controller-told", *asked], capture_output=True,
                           text=True, timeout=30, env=env)
        got = {line.split("\t")[0]: line.split("\t")[1]
               for line in r.stdout.strip().splitlines() if "\t" in line}
        return [got.get(a) for a in asked]

    # Before: "uikit" for every row without a turn on its way.
    check("a guest whose window the launcher turns is answered what it is told; one given the landscape "
          "screen is UIKit's; a turn on its way first",
          answers(env), ["4", "3", "1", "2", "uikit", "uikit", "3", "3", "uikit", "uikit", "?"])
    check("IOS32_CONTROLLER_TOLD=0 answers the turn on its way alone, as before",
          answers({**env, "IOS32_CONTROLLER_TOLD": "0"}),
          ["uikit", "uikit", "uikit", "uikit", "uikit", "uikit", "3", "3", "uikit", "uikit", "?"])
    # An app linked before iOS 6, by an iPhone 5's answers (fw.barasked.* in
    # tools/devprobe): the bar at 1, 3 and 4 with a controller that was turned
    # to 4, one whose view went in with the bar at 1, and one that is nowhere.
    era = {f"0/{bar}/0/era/{how}": to for how, tos in
           {"turned=4/accepts=34": "444", "entered=1/accepts=1234": "111", "accepts=34": "334",
            "accepts=1": "111", "accepts=14": "114", "accepts=24": "444", "accepts=23": "333",
            "accepts=0": "111", "accepts=2": "111", "entered=3/accepts=1": "111"}.items()
           for bar, to in zip("134", tos)}
    check("an app of before iOS 6 is answered the controller's own orientation, whatever it made of the bar, "
          "and never one the controller refuses", answers(env, list(era)), list(era.values()))
    late = {"0/1/4/era/entered=1/accepts=34": "4", "0/1/4/era/accepts=1": "1", "1/1/0/era/turned=3": "uikit",
            "1/3/0/era/turned=3": "3", "1/3/0/turned=3": "uikit", "1/3/0/era/entered=3": "uikit",
            "1/1/0/era/turned=3/spoken": "3", "1/1/0/era/entered=3/spoken": "uikit",
            "1/1/3/era/turned=4/spoken": "3", "0/1/0/turned=4/entered=4/accepts=34": "1"}
    # An iPhone 5 answers 4 in a window that was shown first (fw.holder.in.plainlater); UIKit here said 1.
    check("...a turn on its way first, and on the landscape screen only once it has set the bar or as the bar "
          "says itself; from iOS 6 nothing of it", answers(env, list(late)), list(late.values()))
    check("IOS32_CONTROLLER_KEEPS_ITS_TURN=0 answers by the bar",
          answers({**env, "IOS32_CONTROLLER_KEEPS_ITS_TURN": "0"},
                  ["0/1/0/era/turned=4/accepts=34", "0/3/0/era/accepts=1", "1/1/0/era/turned=3/spoken"]),
          ["1", "3", "uikit"])
    bridge = read_source("core/src/bridge/objc_bridge.mm")
    send = bridge[bridge.index("    // Which way up a controller is.\n"):]
    send = send[:send.index("    // The screen the guest is shown.")]
    check("the bridge answers by it, before UIKit, only UIKit's own answer, and says what UIKit would have",
          ("const int told = hostInterfaceOrientation();" in send,
           "orientationAControllerAnswers((void*)receiver, told, ahead))" in send,
           '!guestImplements(receiver, "interfaceOrientation")' in send,
           "is answered %d, \"\n                      @\"%s (UIKit would have said %@)" in send,
           "[NSThread isMainThread]" in send,
           bridge.index("    // Which way up a controller is.\n")
           < bridge.index("    // The screen the guest is shown.")),
          (True, True, True, True, True, True))
    diag = read_source("core/host/guest_runtime.mm")
    tree = diag[diag.index("void dumpViewTree(UIView* v, int depth) {"):]
    tree = tree[:tree.index("\n}\n")]
    bar = bridge[bridge.index('strcmp(sel_name, "statusBarOrientation") == 0 &&'):]
    bar = bar[:bar.index("            return result;")]
    check("...and -statusBarOrientation's answer is said, with where it was asked from",
          ("const int told = hostInterfaceOrientation();" in bar,
           '"ios32: -[UIApplication statusBarOrientation] asked from %#x is answered %d"' in bar,
           "returnToGuest(interpreter, (uint32_t)told);" in bar),
          (True, True, True))
    check("...and the view dump says each view's turn beside its bounds, wherever it is not level",
          ("const CGAffineTransform t = v.transform;\n    if (!CGAffineTransformIsIdentity(t)) {" in tree,
           '@" turn [%.3g,%.3g,%.3g,%.3g]"' in tree,
           "IOS32_CONTROLLER_TOLD=0" in read_source("docs/debugging.md")),
          (True, True, True))
    check("docs/debugging.md has the switch",
          "- `IOS32_CONTROLLER_KEEPS_ITS_TURN=0`" in (ROOT / "docs" / "debugging.md").read_text(), True)


@tier("anywhere")
def check_a_gl_controller_is_turned_as_its_window_is_shown() -> None:
    """A landscape guess with a GL controller view is settled as the window is shown.

    The rotation question was asked at the first settle, after the launch. A
    guest may name all four orientations and have cocos2d-x's EAGLView as its
    root controller's view, and applicationDidFinishLaunching -- right after
    -makeKeyAndVisible -- reads its bounds once. They were 320x568, so the
    viewport stayed 640x1136 inside a 1136x640 surface and the menu was drawn
    squeezed into its left part. On a device UIKit turned the controller's view
    inside -makeKeyAndVisible. The bridge now tells the launcher there, and the
    launcher asks the question then for that case alone.
    """
    print("\nA GL controller is turned as its window is shown")
    head = read_source("core/include/ios32/objc_bridge.h")
    br = read_source("core/src/bridge/objc_bridge.mm")
    rt = read_source("core/host/guest_runtime.mm")
    check("the bridge has a hook for a shown window",
          "void setGuestWindowShownHook(void (*hook)(void* window));" in head, True)
    adopt = br[br.index("            adoptWindow((void*)receiver);"):]
    adopt = adopt[:adopt.index("\n        }\n")]
    check("...called for -makeKeyAndVisible, after the window is adopted",
          'if (g_window_shown_hook && strcmp(sel_name, "makeKeyAndVisible") == 0)\n'
          "                g_window_shown_hook((void*)receiver);" in adopt, True)
    check("...and the launcher registers it with the session's other hooks",
          "    setGuestChromeHook(onGuestChrome);\n    setGuestWindowShownHook(onGuestWindowShown);" in rt,
          True)
    fn = rt[rt.index("static void onGuestWindowShown(void* window_ptr) {"):]
    fn = fn[:fn.index("\n}\n")]
    # Which apps is aShownWindowIsTurnedNow's to say: the guess here, and the
    # app held sideways in the check after this one.
    check("...which asks only where the question is unsettled, for the apps the decision names",
          ("if (!g_session || g_asked_controller_rotation || !window_ptr) return;" in fn,
           "if (screenFollowsOrientation() || guestTurnedItselfAfterAll()) return;" in fn,
           "const ios32::ShownTurn shown = ios32::aShownWindowIsTurnedNow(\n"
           "        [Ios32Runtime guestTurnsItself], guestLandscapeIsAGuess(directory),\n"
           "        guestDeclaresNoOrientation(directory), guestLinkedBefore(directory, 6.0));\n"
           "    if (shown == ios32::ShownTurn::kWaits) return;" in fn,
           "if (![Ios32Runtime guestTurnsItself]) return;" in fn),
          (True, True, True, False))
    check("...whose controller's own view draws with GL",
          ("if (!gl(v, 0)) return;" in fn, "[u.layer isKindOfClass:metal_layer]" in fn,
           fn.index("if (!gl(v, 0)) return;") < fn.index("reconsiderGuestRotationWithTurnedFurniture:NO")),
          (True, True, True))
    check("...and on a yes lays the window and the view out the long side across",
          ("if (had.width < had.height) w.bounds = CGRectMake(0, 0, had.height, had.width);" in fn,
           "v.frame = w.bounds;" in fn,
           fn.index("if (!screenFollowsOrientation()) return;") < fn.index("v.frame = w.bounds;")),
          (True, True, True))
    # Asked that early, the scene can still be upright on its way to the
    # landscape the launcher requested: asked about the scene, a controller
    # refuses portrait and the guest stays on its side. The question is about
    # the guest's orientation, as UIKit's was.
    arm = rt[rt.index("    SEL asks = @selector(shouldAutorotateToInterfaceOrientation:);\n"
                      "    // A controller with no opinion"):]
    arm = arm[:arm.index("is an app UIKit turned")]
    check("...and the controller is asked about the guest's orientation, not the scene's",
          ("(UIInterfaceOrientation)ios32::hostInterfaceOrientation();" in arm,
           "interfaceOrientation" not in arm.replace("hostInterfaceOrientation", "")),
          (True, True))


@tier("mac")
def check_a_held_sideways_gl_controller_is_laid_out_as_its_window_is_shown() -> None:
    """An app held sideways is turned, and laid out, as its window is shown.

    An app with no orientation in its plist, linked before iOS 6, whose root
    controller refuses portrait and accepts a landscape is given the landscape
    screen with the host turned -- at the first settle, after
    -application:didFinishLaunching: has returned. UIKit of the day made that
    turn inside -makeKeyAndVisible and laid the turned view out there. A game
    of a 2010 engine template shows its window and runs its first scene in the
    same callback; the scene reads the director's size once, which the
    director has from its GL view's -layoutSubviews alone, so it read 320x480
    and drew a 480x320 scene 160 points too high for good.

    The held-sideways arm is now run as the window is shown too, where the
    controller's own view draws with GL, and the window is laid out before
    the send returns. Which apps are asked there is asked of **m32run
    --shown-turns**; IOS32_TURN_AS_SHOWN=0 leaves the app held sideways to
    the settle.
    """
    print("\nan app held sideways is turned and laid out as its window is shown")
    head = read_source("core/include/ios32/objc_bridge.h")
    rt = read_source("core/host/guest_runtime.mm")
    check("the decision is a function of the bridge's",
          "ShownTurn aShownWindowIsTurnedNow(bool turns_itself, bool landscape_is_a_guess,\n"
          "                                  bool declares_no_orientation, bool linked_before_6);"
          in head, True)
    fn = rt[rt.index("static void onGuestWindowShown(void* window_ptr) {"):]
    fn = fn[:fn.index("\n}\n")]
    if "ShownTurn::kHeldSideways" not in fn:
        check("the shown window's hook knows an app held sideways", False, True)
        return
    check("the hook asks for the controller the held-sideways arm will find",
          ("const bool held_sideways = shown == ios32::ShownTurn::kHeldSideways;" in fn,
           "if (held_sideways && guestRootController() != vc) return;" in fn,
           fn.index("if (held_sideways && guestRootController() != vc) return;")
           < fn.index("if (!gl(v, 0)) return;")
           < fn.index("[Ios32Runtime reconsiderGuestRotationWithTurnedFurniture:NO];")),
          (True, True, True))
    # The arm it reaches is the settle's own, with the same three conditions; an
    # app that has said a landscape itself is past it by then.
    arm = "    const bool by_its_controller = guestDeclaresNoOrientation(g_session->app.directory) &&\n" \
          "                                   guestLinkedBefore(g_session->app.directory, 6.0);\n" \
          "    if (by_its_controller && [self guestTurnsItself] && guestSaidLandscape() && guestRootController())\n" \
          "        g_turned_by_its_own_word = true;\n" \
          "    if (by_its_controller && ![self guestTurnsItself] && !g_turned_by_its_own_word) {"
    check("...which is the settle's arm, under the conditions the decision repeats",
          rt.count(arm), 1)
    # Before: nothing was laid out here at all.
    check("the window is laid out once, after the turn, and only for the app held sideways",
          (fn.count("layoutIfNeeded"),
           fn.index("if (!screenFollowsOrientation()) return;") < fn.index("v.frame = w.bounds;")
           < fn.index("if (held_sideways && g_session->bridge) {")
           < fn.index("[w layoutIfNeeded];"),
           "    if (held_sideways && g_session->bridge) {\n"
           "        GuestTurn turn(*g_session->bridge, 0.25);\n"
           "        if (turn.held()) {\n"
           "            [w layoutIfNeeded];" in fn),
          (1, True, True))
    # The launcher turns the window / its landscape is a guess / the plist
    # names no orientation / linked before iOS 6.
    asked = ["1100", "1110", "1101", "1111", "1000", "1011", "1001", "1010",
             "0011", "0111", "0001", "0010", "0000", "0100", "0110", "0101", "11", "2011"]
    # A window the launcher turns whose landscape is no guess, linked before
    # iOS 6, is a kind of its own, whose controller is turned as its view
    # goes into the window: see
    # check_a_controller_is_turned_as_its_view_goes_into_its_turned_window.
    turned = "in its turned window"
    want = (["guess"] * 4 + ["waits", turned, turned, "waits"] + ["held sideways"] * 2
            + ["waits"] * 6 + ["?"] * 2)
    env = {k: v for k, v in os.environ.items() if k != "IOS32_TURN_AS_SHOWN"}
    r = subprocess.run([str(M32RUN), "--shown-turns", *asked],
                       capture_output=True, text=True, timeout=30, env=env)
    got = {line.split("\t")[0]: line.split("\t")[1]
           for line in r.stdout.strip().splitlines() if "\t" in line}
    check("m32run --shown-turns: a guess the launcher turns, or no orientation before iOS 6 with nothing turned",
          [got.get(a) for a in asked], want)
    r = subprocess.run([str(M32RUN), "--shown-turns", *asked],
                       capture_output=True, text=True, timeout=30,
                       env={**env, "IOS32_TURN_AS_SHOWN": "0"})
    got = {line.split("\t")[0]: line.split("\t")[1]
           for line in r.stdout.strip().splitlines() if "\t" in line}
    check("...and IOS32_TURN_AS_SHOWN=0 leaves the app held sideways to the settle, the guess as it is",
          [got.get(a) for a in asked],
          ["waits" if w in ("held sideways", turned) else w for w in want])


@tier("mac")
def check_an_app_held_sideways_is_answered_landscape_before_the_turn_lands() -> None:
    """An app held sideways is told its landscape while the host's turn is on its way.

    The launcher decides that an app is held sideways inside
    -makeKeyAndVisible and queues the host's turn, which runs after the
    launch callback has returned. UIKit of the day had turned the app inside
    that send. A game asks its root controller's -interfaceOrientation later
    in the same callback, which UIKit answers from a scene that is upright
    still, and hands the 1 to an SDK that sets the status bar to it: that
    was heard as the guest's own word, and the host was turned back upright.

    The landscape decided is now kept from the decision until the scene is
    seen in it, and is the scene's answer ahead of the scene: to
    hostInterfaceOrientation (-statusBarOrientation, -[UIDevice
    orientation]) below the guest's word and its plist, and to a
    controller's -interfaceOrientation in msgSend. It is not the guest's
    statement. The calls are made by **m32run --sideways-early**, a scene of
    its own in hand; the launcher's half and the send need UIKit and are
    read. IOS32_SIDEWAYS_ANSWERED_EARLY=0 leaves every answer to the scene.
    """
    print("\nan app held sideways is answered its landscape before the host's turn lands")
    # d<n> the launcher decides, v<n> as a view goes into its window and with
    # the screen upright yet, s<n> the guest sets the bar, p<n> its plist,
    # @<n> the scene, n the next launch, ? asked: bar/controller/said.
    asked = ["?", "d3?", "d4?", "d3?@3?@1?", "d3s1?", "d3s3?@3?", "s1d3?@3?", "d3@3s1@1?",
             "d3p4?", "d2?", "d1?", "d3n?", "d3?s1?", "x3?", "d", "p1?v3?d3?", "p4v3?", "p1v4s1?"]
    want = ["1/u/0", "3/3/0", "4/4/0", "3/3/0 3/u/0 1/u/0", "1/u/0", "3/3/1 3/u/1",
            "1/3/0 1/u/0", "1/u/0", "4/3/0", "1/u/0", "1/u/0", "1/u/0", "3/3/0 1/u/0",
            "?", "?", "1/u/0 3/3/0 3/3/0", "4/3/0", "1/u/0"]
    env = {k: v for k, v in os.environ.items() if k != "IOS32_SIDEWAYS_ANSWERED_EARLY"}

    def answers(env: dict) -> list:
        r = subprocess.run([str(M32RUN), "--sideways-early", *asked], capture_output=True,
                           text=True, timeout=30, env=env)
        got = {line.split("\t")[0]: line.split("\t")[1]
               for line in r.stdout.strip().splitlines() if "\t" in line}
        return [got.get(a) for a in asked]

    # Before: no such answer. "d3?" was 1 from the upright scene, to the bar
    # and (from UIKit) to the controller.
    check("m32run --sideways-early: the landscape decided is the answer until the scene is in it, "
          "the scene's after, and the guest's own word whenever it has one",
          answers(env), want)
    check("IOS32_SIDEWAYS_ANSWERED_EARLY=0 leaves it to the scene, as before",
          answers({**env, "IOS32_SIDEWAYS_ANSWERED_EARLY": "0"}),
          ["1/u/0", "1/u/0", "1/u/0", "1/u/0 3/u/0 1/u/0", "1/u/0", "3/u/1 3/u/1",
           "1/u/0 1/u/0", "1/u/0", "4/u/0", "1/u/0", "1/u/0", "1/u/0", "1/u/0 1/u/0",
           "?", "?", "1/u/0 1/u/0 1/u/0", "4/u/0", "1/u/0"])
    bridge = read_source("core/src/bridge/objc_bridge.mm")
    if "void noteTheHostIsBeingTurnedTo(int orientation) {" not in bridge:
        check("the bridge keeps a turn the launcher has decided", False, True)
        return
    said = bridge[bridge.index("void noteGuestOrientation(int orientation) {"):]
    said = said[:said.index("\n}\n")]
    told = bridge[bridge.index("int interfaceOrientationTold(int scene) {"):]
    told = told[:told.index("\n}\n")]
    note = bridge[bridge.index("void noteTheHostIsBeingTurnedTo(int orientation) {"):]
    note = note[:note.index("\n}\n")]
    # An app that names nothing begins upright, 1, and a controller of its that
    # refuses portrait is turned as its view goes in: told the plist's 1 there,
    # it said no, and the view stayed upright.
    check("the decision is kept apart from what the guest said, below its word and a landscape of its plist",
          ("g_guest_orientation" in note, "g_guest_turns_itself" in note,
           told.index("if (g_guest_orientation) return g_guest_orientation;")
           < told.index("if (starts_sideways) return g_declared_orientation;")
           < told.index("if (const int to = orientationOfTheTurnOnItsWay(scene)) return to;")
           < told.index("if (g_declared_orientation) return g_declared_orientation;"),
           "int hostInterfaceOrientation() { return interfaceOrientationTold("
           "sceneInterfaceOrientation()); }" in bridge),
          (False, False, True, True))
    check("a guest that sets the bar to another orientation is heard as it was, the hook included",
          ("if (to && to != orientation) {\n            forgetTheTurnOnItsWay();" in said,
           said.index("forgetTheTurnOnItsWay();")
           < said.index("if (g_orientation_hook) g_orientation_hook(orientation);"),
           said.count("g_orientation_hook(orientation);")),
          (True, True, 1))
    send = bridge[bridge.index("    // Which way up a controller is.\n"):]
    send = send[:send.index("    // The screen the guest is shown.")]
    # The arm is shared with the answer a guest whose window the launcher
    # turns is given; see check_a_controller_is_told_the_orientation_the_guest_is_told.
    check("a controller's -interfaceOrientation is answered ahead of the scene, where UIKit would answer",
          ("(cs.flags & CachedSel::kInterfaceOrientation) &&\n"
           "        messageable(receiver) &&\n"
           "        classDescendsFrom(nativeClassOf(receiver), objc_getClass(\"UIViewController\")) &&\n"
           "        !guestImplements(receiver, \"interfaceOrientation\")) {" in send,
           "aTurnOfTheHostWasSaid() ? orientationOfTheTurnOnItsWay(sceneInterfaceOrientation()) : 0;" in send,
           "!super && !stret" in send),
          (True, True, True))
    rt = read_source("core/host/guest_runtime.mm")
    arm = rt[rt.index("so a person held it sideways; it gets \""):]
    arm = arm[:arm.index("        return;\n    }\n")]
    # After the screen's settings, which forget the turn before; with the
    # orientation of the mask the host is asked for; only where it is asked.
    check("the held-sideways arm says its turn as it queues it, in the landscape it asks the host for",
          ("        if (g_orientation_handler) {" in arm,
           arm.index("        if (g_orientation_handler) {")
           < arm.index("ios32::noteTheHostIsBeingTurnedTo(right ? UIInterfaceOrientationLandscapeRight\n"
                       "                                                    : UIInterfaceOrientationLandscapeLeft);")
           < arm.index("handler(mask);") < arm.index("watchTheTurnLand(40);")
           if "ios32::noteTheHostIsBeingTurnedTo(" in arm and "watchTheTurnLand(40);" in arm
           else False,
           "const UIInterfaceOrientationMask mask = right ? UIInterfaceOrientationMaskLandscapeRight\n"
           in arm,
           rt.index("        setScreenOverride(turnedScreenSpec(guestScreen(app.directory)));")
           < rt.index("ios32::noteTheHostIsBeingTurnedTo(")),
          (True, True, True, True))
    reset = bridge[bridge.index("void setScreenOverride(const std::string& spec) {"):]
    reset = reset[:reset.index("\n}\n")]
    check("a change of screen forgets a turn decided for the last one",
          "    forgetTheTurnOnItsWay();" in reset, True)
    doc = (ROOT / "docs" / "debugging.md").read_text()
    check("...and docs/debugging.md has the switch",
          "- `IOS32_SIDEWAYS_ANSWERED_EARLY=0` leaves" in doc, True)


@tier("mac")
def check_a_controller_is_turned_as_its_view_goes_into_its_turned_window() -> None:
    """The controller of a window the launcher turns is turned as its view goes into the window.

    An app whose plist says landscape, linked before iOS 6, with the upright
    screen and its window turned by the launcher has nothing left to decide
    about its screen. But UIKit turned the view of the window's controller
    -- the three rotation callbacks, the bounds the long side across and a
    quarter rotation -- as the window took the first controller's view,
    inside -[UIWindow addSubview:], and the bridge made that turn on the
    next turn of the main queue, after the launch callback had returned. An
    engine of 2011 that leaves its launch turn to its controller's yes makes
    its GL surface from the view on the lines after the -addSubview:, shows
    the window after that, and loads its first scene later in the same
    callback: it laid the scene out for the 640x960 surface and drew that
    into the left two thirds of the 960x640 one for good.

    The turn was first moved to -makeKeyAndVisible, and that was worse: the
    surface was made by then, the engine's -didRotate does not make it again
    until its launch is over, and its -willRotate stops the turn the engine
    makes by itself. So the makeKeyAndVisible arm tells nothing, and the
    send that puts the view into the window does, once it has been
    forwarded.

    Which apps is asked of **m32run --shown-turns**; the turn itself needs
    UIKit and is read. IOS32_TURN_AS_SHOWN=0 leaves the turn to the queue.
    """
    print("\na controller is turned as its view goes into its turned window")
    # The launcher turns the window / its landscape is a guess / the plist
    # names no orientation / linked before iOS 6. Before: "waits" for the
    # first two.
    asked = ["1001", "1011", "1000", "1010", "1101", "0001", "0011"]
    env = {k: v for k, v in os.environ.items() if k != "IOS32_TURN_AS_SHOWN"}

    def answers(env: dict) -> list[str]:
        r = subprocess.run([str(M32RUN), "--shown-turns", *asked], capture_output=True,
                           text=True, timeout=30, env=env)
        got = {line.split("\t")[0]: line.split("\t")[1]
               for line in r.stdout.strip().splitlines() if "\t" in line}
        return [got.get(a) for a in asked]

    check("m32run --shown-turns: a window the launcher turns, no guess, before iOS 6, is the kind whose controller is turned in it",
          answers(env),
          ["in its turned window", "in its turned window", "waits", "waits", "guess", "waits",
           "held sideways"])
    check("IOS32_TURN_AS_SHOWN=0 leaves it to the queue, as before",
          answers({**env, "IOS32_TURN_AS_SHOWN": "0"}),
          ["waits", "waits", "waits", "waits", "guess", "waits", "waits"])
    rt = read_source("core/host/guest_runtime.mm")
    shown = rt[rt.index("static void onGuestWindowShown(void* window_ptr) {"):]
    shown = shown[:shown.index("\n}\n")]
    # Not as the window is shown: the surface is made by then. That arm
    # leaves, before anything is asked or laid out. Before, it called the
    # turn from here.
    check("the makeKeyAndVisible arm tells that app's controller nothing",
          ("    if (shown == ios32::ShownTurn::kInItsTurnedWindow) return;\n" in shown,
           "tellControllerAs" in shown, "turnTheController" in shown,
           shown.index("if (shown == ios32::ShownTurn::kWaits) return;")
           < shown.index("if (shown == ios32::ShownTurn::kInItsTurnedWindow) return;")
           < shown.index("const bool held_sideways = shown == ios32::ShownTurn::kHeldSideways;")),
          (True, False, False, True))
    # The send that puts a controller's view into a window says so once it
    # has been forwarded and before the guest goes on.
    bridge = read_source("core/src/bridge/objc_bridge.mm")
    head = read_source("core/include/ios32/objc_bridge.h")
    says = bridge.find("        noteAControllerViewInItsWindow(receiver, sel_name, storage);\n")
    sent = bridge.rfind("                ffi_call(&cif, FFI_FN(imp), ret_buf.data(), values.data());", 0, says)
    back = bridge.rfind("    regainGuestTurn(lent);\n", 0, says)
    answer = bridge.find("    uint64_t ret_storage = 0;\n    memcpy(&ret_storage, ret_buf.data(), sizeof ret_storage);", says)
    check("a send that put a controller's view into a window says so after it is forwarded and before it returns",
          (0 < sent < back < says < answer,
           "    if (cs.flags & CachedSel::kSpecialCase)\n"
           "        noteAControllerViewInItsWindow(receiver, sel_name, storage);\n" in bridge,
           bridge.count("noteAControllerViewInItsWindow(receiver, sel_name, storage);")),
          (True, True, 1))
    note = bridge[bridge.index("void ObjCBridge::noteAControllerViewInItsWindow(void* receiver, const char* sel_name,"):]
    note = note[:note.index("\n}\n")]
    check("...-addSubview: with a view a controller owns, or -setRootViewController:, to a window, on the main thread",
          ('const bool as_root = strcmp(sel_name, "setRootViewController:") == 0;' in note,
           'if (!as_root && !inserted && strcmp(sel_name, "addSubview:") != 0) return;' in note,
           "if (args.size() < 3 || !args[2] || ![NSThread isMainThread]) return;" in note,
           note.index("if (!classDescendsFrom(nativeClassOf((const void*)receiver), window_class)) {\n")
           < note.index("        return;\n    }\n") < note.index("g_controller_view_in_window_hook(receiver,"),
           "id owner = ((UIView*)arg).nextResponder;\n"
           "            if ([owner isKindOfClass:controller_class]) controller = owner;" in note,
           "if (classDescendsFrom(nativeClassOf(arg), controller_class)) controller = arg;" in note,
           "g_controller_view_in_window_hook(receiver, (void*)controller);" in note,
           # Not only windows the bridge has adopted: a window is adopted as
           # it is shown, which is the later moment.
           "guest_windows_" in note),
          (True, True, True, True, True, True, True, False))
    check("...through a hook the launcher sets with the session's others",
          ("void setGuestControllerViewInWindowHook(void (*hook)(void* window, void* controller));" in head,
           "void (*g_controller_view_in_window_hook)(void* window, void* controller) = nullptr;" in bridge,
           "    setGuestWindowShownHook(onGuestWindowShown);\n"
           "    setGuestControllerViewInWindowHook(onGuestControllerViewInItsWindow);\n" in rt),
          (True, True, True))
    hook = rt[rt.index("static void onGuestControllerViewInItsWindow(void* window_ptr, void* controller_ptr) {"):]
    hook = hook[:hook.index("\n}\n")]
    # What keeps the window-shown hook out keeps this one out, and only the
    # one kind of app is turned here.
    check("the launcher's hook keeps the shown hook's exclusions and turns that kind alone",
          ("if (!g_session || !window_ptr || !controller_ptr) return;" in hook
           and "const bool guess = !guestTurnedItselfAfterAll() && guestLandscapeIsAGuess(directory);" in hook,
           hook.index("    if (screenFollowsOrientation()) {") < hook.index("        return;\n    }")
           < hook.index("if (g_asked_controller_rotation) return;")
           < hook.index("!ios32::aViewIsTurnedAsItGoesIntoItsWindow("),
           'if (getenv("IOS32_TURN") || getenv("IOS32_SCREEN")) return;' in hook,
           "    if (!unnamed &&\n        !ios32::aViewIsTurnedAsItGoesIntoItsWindow(turns_itself, guess, none, before_6))\n"
           "        return;" in hook,
           hook.index('if (getenv("IOS32_TURN") || getenv("IOS32_SCREEN")) return;')
           < hook.index("!ios32::aViewIsTurnedAsItGoesIntoItsWindow(")
           < hook.index("turnTheControllerWhoseViewWentIntoItsTurnedWindow(")),
          (True, True, True, True, True))
    fn = rt[rt.index("static void turnTheControllerWhoseViewWentIntoItsTurnedWindow(UIWindow* w,"):]
    fn = fn[:fn.index("\n}\n")]
    check("the controller is the one the window of the day turned -- its root, or the first controller-backed view's -- and the one that came in",
          ("    UIViewController* const vc =\n        w.rootViewController ?: "
           "(__bridge UIViewController*)b->firstControllerIn((__bridge void*)w);" in fn,
           "if (!vc || vc != entered) return;" in fn,
           "if (!theGuestAnswersForItsTurn(b, vc)) return;" in fn),
          (True, True, True))
    # Not only one drawn with GL: a view its GL view is put into on the next
    # line was left upright until the settle, which then resized both.
    check("...its view in that window, level in an upright window, upright or lying across, whatever is in it, in a "
          "landscape",
          ("if (!v || v.window != w) return;" in fn,
           "if (around.width > around.height) return;\n"
           "    const bool outright = theTurnSetsItOutright(w, v);\n"
           "    if (!outright && (!CGAffineTransformIsIdentity(v.transform) ||\n"
           "                      (inside.width >= inside.height &&\n"
           "                       !ios32::aLevelViewLiesAcross(inside.width, inside.height, around.width,\n"
           "                                                    around.height))))\n"
           "        return;" in fn,
           "if (!draws && !guess) return;" in fn or "if (!draws) return;" in fn,
           "[u.layer isKindOfClass:metal_layer]" in fn and "[u.layer isKindOfClass:eagl_layer]" in fn,
           "    if (!unnamed && now != UIInterfaceOrientationLandscapeLeft &&\n"
           "        now != UIInterfaceOrientationLandscapeRight)\n"
           "        return;" in fn),
          (True, True, False, True, True))
    # Before the send returns: nothing here is queued. With the guest turn
    # held, a guest too busy being left to the queue as before. And nothing
    # laid out: the view of such an engine has no -layoutSubviews to make a
    # surface in. Before, the window was laid out here, which did nothing.
    tell = "b->tellControllerAsItsViewGoesIntoItsWindow((__bridge void*)vc);"
    check("the telling is made there, with the guest turn held, and nothing is laid out",
          ("dispatch_async" in fn or "dispatch_after" in fn,
           "GuestTurn turn(*b, 0.25);\n        if (!turn.held()) return;" in fn,
           0 < fn.find("GuestTurn turn(*b, 0.25);") < fn.find(tell)
           < fn.find("        if (CGAffineTransformIsIdentity(v.transform)) {\n"
                     "            if (unnamed) ios32::forgetTheTurnOnItsWay();\n"
                     "            return;")
           < fn.find("was turned as its view went into its window"),
           "layoutIfNeeded" in fn),
          (False, True, True, False))
    # The bridge's half: the telling that was queued is the one made, once.
    told = bridge[bridge.index("void ObjCBridge::tellControllerWhichWayUp(void* receiver, bool came_again) {"):]
    told = told[:told.index("\n}\n")]
    check("the bridge keeps the telling it queued, and makes it once whoever asks first",
          ("std::unordered_map<const void*, std::shared_ptr<std::function<void()>>> rotation_waiting_;"
           in head,
           "void tellControllerAsItsViewGoesIntoItsWindow(void* controller);" in head,
           "auto told = std::make_shared<bool>(false);" in told,
           told.index("if (*told) return;\n        *told = true;")
           < told.index("id vc = objc_loadWeak(weak.get());"),
           "    rotation_waiting_[(const void*)receiver] = again;\n"
           "    dispatch_async(dispatch_get_main_queue(), ^{ (*again)(); });" in told),
          (True, True, True, True, True))
    # Both of the telling's waits -- a view not in a window yet, a window not
    # put back upright -- leave it unmade, so the retry it queues still runs;
    # and a telling made is taken off the list.
    check("...a telling put off is not made yet, and one made is no longer waiting",
          (told.count("*told = false;\n"),
           told.count("if (++*tries < 20) {\n                *told = false;")
           + told.count("if (++*tries < 20) {\n                    *told = false;"),
           "if (*told) bridge->rotation_waiting_.erase(controller);" in told),
          (2, 2, True))
    now = bridge[bridge.index("bool ObjCBridge::tellControllerNow(void* controller) {"):]
    now = now[:now.index("\n}\n")]
    check("...made now through the queued one, so every reason to tell a controller nothing still holds",
          ("tellControllerWhichWayUp(controller);" in now,
           now.index("tellControllerWhichWayUp(controller);")
           < now.index("const auto waiting = rotation_waiting_.find((const void*)controller);")
           < now.index("if (waiting == rotation_waiting_.end()) return false;")
           < now.index("(*now)();"),
           "dispatch_" in now),
          (True, True, False))
    check("the switch is written down for it",
          "the controller of a window the launcher turns" in read_source("docs/debugging.md"), True)


@tier("anywhere")
def check_a_view_that_drops_the_turn_turns_its_own_world() -> None:
    """A root view that refuses UIKit's quarter turn gets the upright screen.

    Before iOS 8 UIKit turned a landscape app by sending its root controller's
    view a quarter-turn -setTransform: with the bounds swapped. A guest's view
    may answer -setTransform: with nothing and lock -setBounds:, so on a device
    it stayed 768x1024; the game sets a 1536x2048 viewport once and rotates its
    world into it. Given the landscape screen, today's UIKit framed the view
    1024x768 without asking -setBounds:, the storage came out 2048x1536, and
    the picture was on its side.
    """
    print("\nA view that drops the turn turns its own world")
    head = read_source("core/include/ios32/objc_bridge.h")
    rt = read_source("core/host/guest_runtime.mm")
    check("the bridge says whether the guest's own class answers a selector",
          "bool guestImplements(void* obj, const char* name) const { return guestImp(obj, name) != 0; }"
          in head, True)
    fn = rt[rt.index("static UIView* guestViewRefusingTheTurn(UIViewController* vc) {"):]
    fn = fn[:fn.index("\n}\n")]
    check("...asked only of a guest view with its own -setTransform:",
          ("UIView* const v = vc.viewIfLoaded;" in fn,
           'if (!g_session->bridge->guestImplements((__bridge void*)v, "setTransform:")) return nil;' in fn),
          (True, True))
    check("...which is tried with a quarter turn and given back what it had when it took",
          ("v.transform = CGAffineTransformRotate(had, M_PI_2);" in fn,
           "const bool took = !CGAffineTransformEqualToTransform(v.transform, had);" in fn,
           "if (took) v.transform = had;" in fn, "return took ? nil : v;" in fn),
          (True, True, True, True))
    arm = rt[rt.index("        UIView* const beside = old_binary && owner ? guestGLViewBesideTheController(owner) : nil;"):]
    arm = arm[:arm.index("        guestTurnsItselfAfterAll();")]
    check("the landscape-screen arm asks it of an old binary's controller",
          ("old_binary && owner && !beside ? guestViewRefusingTheTurn(owner) : nil;" in arm,
           "!(old_binary && (!owner || owner_turned_nothing) && guestWindowsDrawWithGL()) &&\n"
           "            !beside && !stays)" in arm,
           "if (root && !refused && !beside && !stays) return;" in arm),
          (True, True, True))


@tier("mac")
def check_a_view_whose_subviews_lie_on_their_side_stays_upright() -> None:
    """A guest that laid everything in its view on its side means it upright.

    An app of SDK 2.0 names LandscapeRight, has a controller that accepts it,
    turns the text fields of the controller's GL view a quarter as it loads
    and draws a 320x480 world on its side. UIKit of iPhone OS 2.1 left a
    launching app's view alone. Turned, as an iPhone 5 on iOS 9 turns it, the
    whole game was on its side, squeezed into 480x320.

    A game built against 5.1 lays its 320x568 launch picture, turned a
    quarter, over its GL view, the one subview that has as it launches. The
    picture lies so only in a view UIKit turned, being wider than the upright
    one. Taken for a view its guest means upright, it was left unturned, and
    the whole game came out on its side.

    A picture book built against 4.2 keeps its pages in a view turned a quarter
    the other way, back from the landscape it is told: its pictures were drawn
    on their side, and are level in the view UIKit turned. Taken for a world
    drawn upright, it was shown on its side.

    The decision is a function in the core, asked through **m32run
    --laid-on-their-side**; where it is asked is read.
    """
    print("\nA view whose subviews lie on their side stays upright")
    left, right, none = "0,1,-1,0,200,30", "0,-1,1,0,200,30", "1,0,0,1,200,30"
    whole = "0,1,-1,0,480,320"
    asked = [left, right, f"{left}/{left}/{left}/{left}", "0,0.5,-0.5,0,200,30", whole, "0,0.5,-0.5,0,960,640",
             "0,1,-1,0,512,512", "-", none, f"{left}/{none}", f"{left}/{right}", "-1,0,0,-1,200,30",
             "0.7,0.7,-0.7,0.7,200,30", "0,1,1,0,200,30"]
    r = subprocess.run([str(M32RUN), "--laid-on-their-side", *asked], capture_output=True, text=True, timeout=30)
    got = dict(line.split("\t") for line in r.stdout.strip().splitlines() if "\t" in line)
    check("every one a quarter turn the same way, whatever its scale; nothing else",
          [got.get(a) for a in asked], ["laid"] * 7 + ["not"] * 7)
    across = ["0,-1,1,0,320,480", "0,-1,1,0,320,568", f"{right}/0,-1,1,0,320,568", "0,0.5,-0.5,0,640,960"]
    r = subprocess.run([str(M32RUN), "--laid-on-their-side", *across], capture_output=True, text=True, timeout=30)
    check("...and not where one lies across the upright view, as an upright picture turned for a landscape one does",
          r.stdout.split(), [w for a in across for w in (a, "not")])
    told = [f"3:{left}/{left}", f"4:{right}", f"1:{right}", f"3:{right}", f"4:{left}"]
    r = subprocess.run([str(M32RUN), "--laid-on-their-side", *told], capture_output=True, text=True, timeout=30)
    check("...and in a landscape only the turn that landscape asks of an upright world, not the one back from it",
          [line.split("\t")[1] for line in r.stdout.splitlines()], ["laid"] * 3 + ["not"] * 2)
    r = subprocess.run([str(M32RUN), "--laid-on-their-side", left], capture_output=True, text=True, timeout=30,
                       env=dict(os.environ, IOS32_LAID_BY_HAND="0"))
    check("...and IOS32_LAID_BY_HAND=0 says no to all", r.stdout.strip(), f"{left}\tnot")
    rt = read_source("core/host/guest_runtime.mm")
    fn = rt[rt.index("static UIView* guestViewRefusingTheTurn(UIViewController* vc) {"):]
    fn = fn[:fn.index("\n}\n")]
    check("the launcher asks it of a controller's view ahead of the trial turn",
          0 < fn.find("if (ios32::aViewIsLaidOutOnItsSide((__bridge void*)v)) {")
          < fn.index('"setTransform:")) return nil;'), True)
    told = read_source("core/src/bridge/objc_bridge/run_loop_chrome.mm")
    asks = told[told.index("bool aViewIsLaidOutOnItsSide(void* view, bool presented) {"):]
    check("the width asked about is the upright view's, whether it has been turned by then or not",
          "presented ? fmax(has.width, has.height) : fmin(has.width, has.height)," in asks[:asks.index("\n}\n")], True)
    check("...and the bridge, telling the controller its orientation, makes none of its turns of such a view",
          ("const bool on_its_side = aViewIsLaidOutOnItsSide((__bridge void*)view);" in told,
           told.count("content && !on_its_side && CGAffineTransformIsIdentity(view.transform) &&")), (True, 3))


@tier("anywhere")
def check_a_guessed_landscape_asks_the_view_as_well() -> None:
    """A controller's yes is not UIKit's turn when its view drops the turn.

    An app whose plist names only the older UIInterfaceOrientation is a guess,
    settled by asking its controller. A guest's controller can accept landscape
    for its keyboard and alerts, while its GL view answers -setTransform: with
    nothing, locks -setBounds:, stays 320x480 and has the engine rotate a
    480x320 world into it. Taken at the controller's word it got the landscape
    screen, the view was framed 480x320 through -setFrame:, and the picture
    came up on its side. The arm for a plist that names landscape outright
    already asked the view; the guess asks it too, and leaves the same state.
    """
    print("\nA guessed landscape asks the view as well as the controller")
    rt = read_source("core/host/guest_runtime.mm")
    arm = rt[rt.index("    const BOOL turned_by_uikit = askGuestController(vc, asks, (long)now);"):]
    arm = arm[:arm.index("\n}\n")]
    # A yes to the landscape asked about, or to the other one where that is
    # the landscape the app is held in; see
    # check_a_controller_refusing_its_plists_landscape_is_asked_the_other.
    check("the guess asks the view only after a yes, of a binary from before iOS 8",
          ("if ((turned_by_uikit || held_in) && !g_rotation_unanswered && g_session->bridge &&\n"
           "        guestLinkedBefore(g_session->app.directory, 8.0)) {" in arm,
           "stays = guestViewRefusingTheTurn(vc);" in arm),
          (True, True))
    check("...with the guest turn held, and a declined trial is no answer",
          ("GuestTurn turn(*b, 0.25);" in arm,
           arm.index("GuestTurn turn(*b, 0.25);") < arm.index("stays = guestViewRefusingTheTurn(vc);"),
           "if (b->mainDeclinedCalls() != before) {\n"
           "                g_rotation_unanswered = true;\n"
           "                stays = nil;" in arm,
           arm.index("stays = guestViewRefusingTheTurn(vc);")
           < arm.index("if (rotationWentUnanswered(vc)) return;")
           < arm.index("g_asked_controller_rotation = true;")),
          (True, True, True, True))
    check("...and a view that stays keeps the upright screen, settled as the other arm settles it",
          ("if (stays) {" in arm,
           arm.index("if (!turned_by_uikit && !held_in) return;") < arm.index("if (stays) {")
           < arm.index("guestTurnsItselfAfterAll();")
           < arm.index("setScreenOverride(turnedScreenSpec(guestScreen(app.directory)));"),
           "return;" in arm[arm.index("guestTurnsItselfAfterAll();"):
                            arm.index("setScreenOverride(turnedScreenSpec(")]),
          (True, True, True))
    shown = rt[rt.index("static void onGuestWindowShown(void* window_ptr) {"):]
    shown = shown[:shown.index("\n}\n")]
    check("...so the window shown is not made the long side across",
          shown.index("reconsiderGuestRotationWithTurnedFurniture:NO")
          < shown.index("if (!screenFollowsOrientation()) return;")
          < shown.index("v.frame = w.bounds;"), True)


@tier("mac")
def check_a_turn_told_as_the_view_went_in_is_told_once() -> None:
    """A controller turned as its view goes into its window is not told of the same turn again.

    An iPhone 5 calls -willRotate and -didRotate once, inside the -addSubview:. Here the host's window follows
    some frames later, and UIKit told a controller whose view draws with GL a second time that it was turned to
    where it was already (fw.turned.gl under a plist that names no orientation). A turn to another orientation
    is told, and so is every one after it. The rule is asked of **m32run --turn-echo**, the calls are read."""
    print("\na turn told as the view went in is told once")
    asked = ["4/w4,a4,d1", "4/w4,a4,d1,w4,a4,d4", "4/w3,a3,d4,w4,a4,d3", "4/w4,a4,d1,w3,a3,d4", "3/a4,d4", "0/w4,a4,d1"]

    def answers(**env: str) -> list:
        r = subprocess.run([str(M32RUN), "--turn-echo", *asked], capture_output=True, text=True, timeout=30,
                           env={k: v for k, v in os.environ.items() if k != "IOS32_TURN_TOLD_TWICE"} | env)
        return [line.split("\t")[1].strip() for line in r.stdout.splitlines() if "\t" in line]

    check("the same turn is kept from it, however often; another is told, and those after it", answers(),
          ["- - -", "- - - - - -", "w3 a3 d4 w4 a4 d3", "- - - w3 a3 d4", "a4 d4", "w4 a4 d1"])
    check("IOS32_TURN_TOLD_TWICE=1 keeps nothing", answers(IOS32_TURN_TOLD_TWICE="1"),
          [a.split("/")[1].replace(",", " ") for a in asked])
    src = read_source("core/src/bridge/objc_bridge.mm")
    fn = src[src.index("void ObjCBridge::tellControllerAsItsViewGoesIntoItsWindow(void* controller) {"):]
    fn = fn[:fn.index("\n}\n")]
    check("where it was turned is written down once it has been told", 0 < fn.find("!tellControllerNow(controller)") <
          fn.find("turned_in_window_[(const void*)controller] = to;"), True)
    call = src[src.index("b->isKeptFromAController((const void*)self_obj, t->selector.c_str(), avalues + 2)"):][:120]
    check("UIKit's call is left before the guest is reached", "return;" in call, True)


@tier("mac")
def check_a_running_guests_turn_is_the_launchers_to_tell() -> None:
    """A controller of a guest that is followed with the device hears of each turn once, from the launcher.

    Today's UIKit turns the guest's windows with the scene and tells their controllers, and the launcher tells
    them in the order an iPhone 5 did: each heard -willRotate, -willAnimate and -didRotate twice, the first two
    before the launcher had asked whether the guest turns at all (tools/devprobe/cases/fw_turn_order.m). Which
    calls reach a controller is asked of **m32run --turn-teller**, the calls are read."""
    print("\na running guest's turn is the launcher's to tell")
    cases = {
        "UIKit's own while the guest is launched": ("wA,aA,dA", "wA aA dA"),
        "of a followed guest none of UIKit's, and the launcher's once":
            ("follow,wA,aA,heard,tell,wA,aA,fA,bA,sA,dA,told,dA", "- - wA aA fA bA sA dA -"),
        "the end of a turn UIKit began before that": ("wA,aA,follow,dA,wA", "wA aA dA -"),
        "...though the controller has a method for the end alone": ("follow,dA,heard,dA", "dA -"),
        "what a container hands on, and its child not once more": ("follow,heard,tell,wA,wB,wB,dA,dB,told", "wA wB - dA dB"),
        "a second turn as the first": ("follow,heard,tell,wA,dA,told,wA,tell,wA,dA,told", "wA dA - wA dA"),
        "the guest's own send": ("follow,heard,wA!,dA!", "wA! dA!"),
    }

    def answers(**env: str) -> list[str]:
        r = subprocess.run([str(M32RUN), "--turn-teller", *(a for a, _ in cases.values())], capture_output=True,
                           text=True, timeout=30,
                           env={k: v for k, v in os.environ.items() if k != "IOS32_TURN_TOLD_TWICE"} | env)
        return [line.split("\t")[1].strip() for line in r.stdout.splitlines() if "\t" in line]

    for what, got, (_, want) in zip(cases, answers(), cases.values()):
        check(f"told: {what}", got, want)
    check("IOS32_TURN_TOLD_TWICE=1 keeps nothing", answers(IOS32_TURN_TOLD_TWICE="1")[1],
          "wA aA wA aA fA bA sA dA dA")
    src = read_source("core/src/bridge/objc_bridge.mm")
    rt = read_source("core/host/guest_runtime.mm")
    turn = rt[rt.index("static void turnWithTheDevice("):]
    turn = turn[turn.index("    @autoreleasepool {"):]
    check("the launcher's telling is known as its own, now and as a controller's view first comes up",
          (turn.index("ios32::TurnTeller::Telling telling(b->turnTeller());") < turn.index("runTheTurn("),
           "TurnTeller::Telling telling(self_->turn_teller_);" in src), (True, True))
    follow = rt[rt.index("+ (void)turnWithTheDeviceAtTheLaunch {"):]
    follow = follow[:follow.index("\n}\n")]
    hear = rt[rt.index("+ (void)theDeviceTurnedTo:(NSInteger)to from:(NSInteger)from {"):]
    hear = hear[:hear.index("\n}\n")]
    swift = read_source("ios32/Ios32App.swift")
    begin = swift[swift.index("    static func begin(tries: Int = 12) {"):]
    begin = begin[:begin.index("\n    }\n")]
    check("it is the launcher's from where the guest is followed, whether or not it is turned there",
          (0 < follow.find("turnTeller().follow();") < follow.index("if (!g_launch_turn) return;"),
           "turnTeller().heard();" in hear, "Ios32Runtime.turnWithTheDeviceAtTheLaunch()" in begin),
          (True, True, True))
    check("each window on the screen has its controllers told, of an app linked against iOS 6 or later",
          "if (!r.turned_by_launcher && r.sdk >= 6.0)\n        for (void* p : b->guestWindows())" in rt, True)
    check("a controller that is gone is forgotten", "turn_teller_.forget(obj);" in src, True)


@tier("mac")
def check_a_guessed_landscape_is_turned_as_its_view_goes_into_its_window() -> None:
    """A controller of a landscape the older key names is turned as its view goes into the window.

    UIKit of before iOS 6 asked the controller, and turned its view, inside
    -[UIWindow addSubview:]. An app puts its 480x320 view, flexible both
    ways, into the controller's on the next line, and there on a device it
    fitted. Here such an app's landscape is a guess the settle has to
    confirm, after the launch callback: the view went into a 320x480 one that
    the settle then made 480x320, and was resized once more than it ever was,
    to 640x160. Three games drew their picture four times as wide as it is
    high.

    Which apps is asked of **m32run --shown-turns**, in its last column; the
    asking and the turn need UIKit and are read.
    """
    print("\na guessed landscape is turned as its view goes into its window")
    # The launcher turns the window / its landscape is a guess / the plist
    # names no orientation / linked before iOS 6.
    asked = ["1101", "1111", "1100", "0101", "1001", "1000", "0011", "0111", "0010"]
    env = {k: v for k, v in os.environ.items() if k != "IOS32_TURN_AS_SHOWN"}

    def answers(env: dict) -> list[str | None]:
        r = subprocess.run([str(M32RUN), "--shown-turns", *asked], capture_output=True,
                           text=True, timeout=30, env=env)
        got = {line.split("\t")[0]: line.split("\t")[-1]
               for line in r.stdout.strip().splitlines() if "\t" in line}
        return [got.get(a) for a in asked]

    now, not_then, first = "asked as its view goes in", "not asked then", "asked for portrait first"
    check("m32run --shown-turns: a guess whose plist names the landscape, before iOS 6, is asked then",
          answers(env)[:6], [now, not_then, not_then, not_then, now, not_then])
    check("...and one that names nothing, or all four, is asked for portrait first", answers(env)[6:],
          [first, first, not_then])
    check("IOS32_TURN_AS_SHOWN=0 asks nobody then, as before",
          answers({**env, "IOS32_TURN_AS_SHOWN": "0"}), [not_then] * len(asked))
    rt = read_source("core/host/guest_runtime.mm")
    fn = rt[rt.index("static void turnTheControllerWhoseViewWentIntoItsTurnedWindow(UIWindow* w,"):]
    fn = fn[:fn.index("\n}\n")]
    asks = fn[fn.index("        if (guess || outright) {"):fn.index("b->tellControllerAsItsViewGoesIntoItsWindow(")]
    # An app that names nothing: its bar is upright, and the landscape is the
    # one a refusal of portrait leaves. It is what the guest is told until the
    # settle's arm for such an app has the scene turned, or takes it back.
    hook = rt[rt.index("static void onGuestControllerViewInItsWindow(void* window_ptr, void* controller_ptr) {"):]
    hook = hook[:hook.index("\n}\n")]
    arm = rt[rt.index("const auto notHeldSideways = [] { ios32::forgetTheTurnOnItsWay(); };"):]
    check("the landscape of one that names nothing is what its controller takes for portrait, during the launch alone",
          (fn.index("if (guess && !unnamed && guestGLViewBesideTheController(vc)) return;")
           < fn.index("long now = ios32::hostInterfaceOrientation();")
           < fn.index("    if (!unnamed && now != UIInterfaceOrientationLandscapeLeft &&\n")
           < fn.index("if (!turn.held()) return;")
           < fn.index("        if (unnamed) {\n")
           < fn.index("now = landscapeOfAControllerThatRefusesPortrait(")
           < fn.index("            if (!now) return;\n")
           < fn.index("        if (guess || outright) {")
           < fn.index("if (unnamed) ios32::noteTheHostIsBeingTurnedTo((int)now);")
           < fn.index("b->tellControllerAsItsViewGoesIntoItsWindow(")
           < fn.index("if (unnamed) ios32::forgetTheTurnOnItsWay();"),
           "g_session->bridge->launchIsOpen() &&\n"
           "                         ios32::aViewIsTurnedUnlessItTakesPortrait(turns_itself, none, before_6);" in hook,
           "        guess || unnamed, unnamed);" in hook,
           arm[:arm.index("setScreenOverride(")].count("return notHeldSideways();")), (True, True, True, 2))
    check("the controller is asked with the guest turn held, the other landscape after a no",
          (fn.index("if (!turn.held()) return;") < fn.index("        if (guess || outright) {"),
           "const BOOL accepts = askGuestController(vc, asks, now);" in asks,
           ": otherLandscapeARefusalIsHeldIn(vc, asks, now);" in asks,
           asks.index("if (unanswered || (!accepts && !held_in)) return;")
           < asks.index("if (held_in) turnTheHostToTheOtherLandscape(vc, now, held_in);")),
          (True, True, True, True))
    check("...and a question the guest was too busy for leaves the settle's own asking as it was",
          asks.index("const bool pending = g_rotation_unanswered;")
          < asks.index("g_rotation_unanswered = false;")
          < asks.index("const bool unanswered = g_rotation_unanswered;")
          < asks.index("g_rotation_unanswered = pending;"), True)
    # A view that draws with GL is turned then as well -- a game reads its
    # view's height before it shows the window, and turned its touches the right
    # way up by 1024 where the device had 768 -- but not one that drops the turn.
    check("a view that draws with GL is turned then too, unless it drops the turn",
          ("const bool draws = gl(v, 0);" in fn,
           asks.index("if (unanswered || (!accepts && !held_in)) return;")
           < asks.index("if (draws || outright) {")
           < asks.index("if (guestViewRefusingTheTurn(vc) || b->mainDeclinedCalls() != before) return;")
           < asks.index("if (held_in) turnTheHostToTheOtherLandscape(vc, now, held_in);")),
          (True, True))
    shown = rt[rt.index("static void onGuestWindowShown(void* window_ptr) {"):]
    shown = shown[:shown.index("\n}\n")]
    check("...and the shown window, given the landscape screen, takes the quarter rotation off",
          ("if (!CGAffineTransformIsIdentity(v.transform) && !turned_in_it) return;" in shown,
           shown.index("reconsiderGuestRotationWithTurnedFurniture:NO")
           < shown.index("if (!screenFollowsOrientation()) return;")
           < shown.index("    if (turned_in_it) {")
           < shown.index('[v.layer setValue:nil forKey:@"ios32EraTurned"];')
           < shown.index("v.transform = CGAffineTransformIdentity;")
           < shown.index("v.frame = w.bounds;")),
          (True, True))
    # The settle reads a quarter turn on the view as the app's own and leaves
    # it the upright screen; this one is not the app's.
    settle = rt[rt.index("    UIViewController* vc = guestRootController();\n    // Nothing to ask yet. Left unanswered"):]
    settle = settle[:settle.index("carries a quarter turn already")]
    check("the turn made then is marked, and the settle does not take it for one the app made",
          ('if (guess) [v.layer setValue:@YES forKey:@"ios32TurnedInItsWindow"];' in fn,
           'if (vc_view && ![[vc_view.layer valueForKey:@"ios32TurnedInItsWindow"] boolValue]) {' in settle),
          (True, True))


@tier("mac")
def check_a_controller_refusing_its_plists_landscape_is_asked_the_other() -> None:
    """A root controller that refuses the one landscape its plist names is
    asked the other before its app is taken for one that turns its own world.

    Before iOS 6 the plist set where the status bar began and the controller
    was asked again whenever the device was turned. One SDK's controller
    reads UIInterfaceOrientation from its plist and accepts the orientation
    numbered as the device orientation of that name -- the opposite
    landscape, and no portrait. On a device it came up when the person held
    it that way. Here it was asked the plist's landscape alone, refused, and
    its game was a portrait window on its side: a picture 480 points wide in
    320, the right-hand third with the menu's buttons off the edge.

    The decision is a function in the core, asked through **m32run
    --other-landscape**; the asking and what follows are read.
    """
    print("\na controller refusing its plist's landscape is asked the other")
    asked = ["4/10", "3/10", "4/11", "3/11", "4/00", "3/01", "1/10", "2/10", "0/10", "5/10"]
    r = subprocess.run([str(M32RUN), "--other-landscape", *asked],
                       capture_output=True, text=True, timeout=30)
    got = {line.split("\t")[0]: line.split("\t")[1]
           for line in r.stdout.strip().splitlines() if "\t" in line}
    # Before: there was no such question, and every one of these was "-".
    check("the other landscape, where it is accepted and no portrait is; nothing otherwise",
          [got.get(a) for a in asked], ["3", "4", "-", "-", "-", "-", "-", "-", "-", "-"])
    env = dict(os.environ, IOS32_OTHER_LANDSCAPE="0")
    r = subprocess.run([str(M32RUN), "--other-landscape", "4/10", "3/10"],
                       capture_output=True, text=True, timeout=30, env=env)
    got = {line.split("\t")[0]: line.split("\t")[1]
           for line in r.stdout.strip().splitlines() if "\t" in line}
    check("...and IOS32_OTHER_LANDSCAPE=0 holds no app in the other landscape, as before",
          [got.get(a) for a in ("4/10", "3/10")], ["-", "-"])
    rt = read_source("core/host/guest_runtime.mm")
    arm = rt[rt.index("    const BOOL turned_by_uikit = askGuestController(vc, asks, (long)now);"):]
    arm = arm[:arm.index("\n}\n")]
    at = arm.find("long held_in = 0;")
    ask = rt[rt.index("static long otherLandscapeARefusalIsHeldIn(UIViewController* vc, SEL asks, long now) {"):]
    ask = ask[:ask.index("\n}\n")]
    check("the other landscape and both portraits are asked after a no, of a binary from before iOS 6",
          ("if (!turned_by_uikit && !g_rotation_unanswered)\n"
           "        held_in = otherLandscapeARefusalIsHeldIn(vc, asks, (long)now);" in arm,
           "!guestLinkedBefore(g_session->app.directory, 6.0))\n        return 0;" in ask,
           "const bool accepts_other = askGuestController(vc, asks, other);" in ask,
           "askGuestController(vc, asks, UIInterfaceOrientationPortrait) ||" in ask,
           "askGuestController(vc, asks, UIInterfaceOrientationPortraitUpsideDown);" in ask,
           "return ios32::landscapeARefusingControllerIsHeldIn(now, accepts_other," in ask),
          (True, True, True, True, True, True))
    check("...a declined question is no answer, and nothing is decided until it is asked again",
          (ask.index("if (g_rotation_unanswered) return 0;")
           < ask.index("return ios32::landscapeARefusingControllerIsHeldIn("),
           0 <= at < arm.index("if (rotationWentUnanswered(vc)) return;")
           < arm.index("g_asked_controller_rotation = true;")
           < arm.index("if (!turned_by_uikit && !held_in) return;")),
          (True, True))
    held = arm[arm.find("    if (held_in) {"):]
    held = held[:held.find('logf("ios32: %s is an app UIKit turned;')]
    turned = rt[rt.index("static void turnTheHostToTheOtherLandscape(UIViewController* vc, long now, long held_in) {"):]
    turned = turned[:turned.index("\n}\n")]
    check("the app is given the landscape screen as one UIKit turned, and is told the landscape it accepts",
          (arm.index("setScreenOverride(turnedScreenSpec(guestScreen(app.directory)));")
           < arm.index("setScreenFollowsOrientation(true);")
           < arm.index("    if (held_in) {"),
           "turnTheHostToTheOtherLandscape(vc, (long)now, held_in);" in held,
           "setGuestDeclaredOrientation((int)held_in);" in turned),
          (True, True, True))
    check("...and the host is turned to it, and stays turned by it at a later settle",
          ("static_cast<UIInterfaceOrientationMask>(1u << held_in);" in turned,
           "g_declared_mask = mask;" in turned,
           "handler(mask);" in turned,
           "return;" in held),
          (True, True, True, True))
    # A view that drops UIKit's turn keeps the upright screen whichever
    # landscape its controller accepted.
    check("...unless the controller's view refuses the turn, as after a yes to the plist's own",
          arm.index("if (stays) {") < arm.index("    if (held_in) {"), True)


@tier("anywhere")
def check_an_app_on_the_landscape_screen_has_the_landscape_its_controller_accepts() -> None:
    """A plist that names LandscapeLeft first, over a controller that accepts LandscapeRight alone.

    UIKit of before iOS 6 asked the first controller as its view went into the
    window, for one landscape and then the other, and turned the view to the
    one it accepted whichever the plist named (tools/devprobe's
    fw.turned.only3.gl, on an iPhone 5). An app whose plist names both
    landscapes is on the landscape screen from the boot, and there nothing
    asked: the controller refused the first landscape of the plist, was told of
    no turn, and the game drew its menu upright on a landscape screen.
    """
    print("\nan app on the landscape screen has the landscape its controller accepts")
    rt = read_source("core/host/guest_runtime.mm")
    hook = rt[rt.index("static void onGuestControllerViewInItsWindow(void* window_ptr, void* controller_ptr) {"):]
    hook = hook[:hook.index("\n}\n")]
    arm = hook[hook.index("    if (screenFollowsOrientation()) {"):]
    check("asked as the controller's view goes into the window",
          "turnTheFirstControllerOfTheLandscapeScreen((__bridge UIWindow*)window_ptr,"
          in arm[:arm.index("        return;\n    }")], True)
    shown = rt[rt.index("static void onGuestWindowShown(void* window_ptr) {"):]
    check("...and of a window's root as it is shown, before the window is turned",
          0 <= shown.find("turnTheFirstControllerOfTheLandscapeScreen(w, w.rootViewController);")
          < shown.index("turnAWindowShownOnTheLandscapeScreen(w);"), True)
    fn = rt[rt.index("static void turnTheFirstControllerOfTheLandscapeScreen(UIWindow* w, "
                     "UIViewController* vc) {"):]
    fn = fn[:fn.index("\n}\n")]
    check("a controller of the guest's own answer, before iOS 6, the first of the session",
          ("decided_in == g_session_number" in fn,
           "!guestLinkedBefore(g_session->app.directory, 6.0) ||" in fn,
           "!theGuestAnswersForItsTurn(b, vc))" in fn),
          (True, True, True))
    check("...with the guest turn held; a question it was too busy for decides nothing",
          (fn.index("if (!turn.held()) return;")
           < fn.index("const BOOL accepts = across && askGuestController(vc, asks, now);")
           < fn.index("accepts || g_rotation_unanswered ? 0\n"
                      "                         : across ? otherLandscapeARefusalIsHeldIn(vc, asks, now)")
           < fn.index("g_rotation_unanswered = pending;")
           < fn.index("if (unanswered) return;")
           < fn.index("decided_in = g_session_number;")
           < fn.index("if (held_in) turnTheHostToTheOtherLandscape(vc, now, held_in);")), True)
    # And its view is turned there and then, the window upright still, as the
    # iPhone 5's was 568x320 when -addSubview: came back: a game that hears the
    # device's orientation before it shows its window reads its view then, and
    # made its surface 640x960 under a landscape menu.
    check("...and the view is turned as it goes in, for a yes and a view the shown window turns",
          (fn.index("decided_in = g_session_number;")
           < fn.index("if (upright || (!accepts && !held_in)) return;")
           < (gl := fn.index("if (!glViewOfAWindowTheLandscapeScreenTurns(w, vc)) return;"))
           < fn.index("if (guestViewRefusingTheTurn(vc) || b->mainDeclinedCalls() != before) return;", gl)
           < fn.index("b->tellControllerAsItsViewGoesIntoItsWindow((__bridge void*)vc);")
           < fn.index("if (!w.hidden) turnAWindowShownOnTheLandscapeScreen(w);")), True)
    check("...where the controller takes no portrait: with one that does it went in upright",
          "const BOOL upright = accepts && !g_rotation_unanswered &&\n"
          "                         askGuestController(vc, asks, UIInterfaceOrientationPortrait);" in fn, True)


@tier("mac")
def check_the_first_controllers_view_is_set_outright() -> None:
    """The turn made as the first controller's view goes in writes over what the app gave it.

    An app linked before iOS 6 that starts in landscape had its first
    controller's view turned inside -addSubview:, and the turn set the size and
    the transform whatever they were: on an iPhone 5 a view of 1136x640 with a
    quarter turn of either hand or none, one of 113.6x64 and one drawn twice as
    large all came out 568 wide under UIKit's quarter turn (tools/devprobe's
    fw.turned.own.*). A game with a nib in pixels for every phone loads its GL
    view 960x640, puts a quarter turn on it and draws 960x640 pixels into what
    that is afterwards, 480x320 at two pixels a point. Here the size and the
    turn stayed the app's: its picture lay on its side, in a quarter of a
    surface of 1920x1280.
    """
    print("\na first controller's view is set outright as it goes into its window")
    rt = read_source("core/host/guest_runtime.mm")
    fn = rt[rt.index("static void turnTheFirstControllerOfTheLandscapeScreen(UIWindow* w, "
                     "UIViewController* vc) {"):]
    fn = fn[:fn.index("\n}\n")]
    asked = fn.index("if (theTurnSetsItOutright(w, vc.viewIfLoaded)) {")
    check("asked of a view straight in the window, whose controller takes the landscape and no portrait, before "
          "the era's own turn is made",
          (fn.index("if (upright || (!accepts && !held_in)) return;")
           < asked
           < fn.index("if (guestViewRefusingTheTurn(vc) || b->mainDeclinedCalls() != before) return;")
           < fn.index("makeItTheWindowsOwnLevel(w, vc);")
           < fn.index("if (!glViewOfAWindowTheLandscapeScreenTurns(w, vc)) return;")), True)
    older = rt[rt.index("static void turnTheControllerWhoseViewWentIntoItsTurnedWindow(UIWindow* w,"):]
    older = older[:older.index("\n}\n")]
    check("...and of an app whose plist names its landscape by the older key, once its controller has said yes",
          (older.index("const bool outright = theTurnSetsItOutright(w, v);")
           < older.index("if (guess || outright) {")
           < older.index("if (unanswered || (!accepts && !held_in)) return;")
           < older.index("if (guestViewRefusingTheTurn(vc) || b->mainDeclinedCalls() != before) return;")
           < older.index("if (outright) makeItTheWindowsOwnLevel(w, vc);")
           < older.index("b->tellControllerAsItsViewGoesIntoItsWindow((__bridge void*)vc);")), True)
    rule = rt[rt.index("static bool theTurnSetsItOutright(UIWindow* w, UIView* v) {"):]
    rule = rule[:rule.index("\n}\n")]
    make = rt[rt.index("static void makeItTheWindowsOwnLevel(UIWindow* w, UIViewController* vc) {"):]
    make = make[:make.index("\n}\n")]
    check("...of one the era's turn is not on yet, which is given the window's size, level",
          ("if (!v || (v.superview != w && w.rootViewController.viewIfLoaded != v) || theErasTurnIsOn(v))\n"
           "        return false;" in rule,
           "return ios32::aFirstViewIsSetOutright(" in rule,
           "v.transform = CGAffineTransformIdentity;\n    v.frame = w.bounds;" in make), (True, True, True))
    level, cw, ccw = "1,0,0,1,0,0", "-4.3711388286737929e-08,1,-1,-4.3711388286737929e-08,0,0", "0,-1,1,0,0,0"
    given = [
        # The iPhone 5's, in a window upright and in one the long side across.
        *(f"{turn}/{size}@{window}" for window in ("320x568", "568x320") for turn, size in
          ((cw, "1136x640"), (ccw, "1136x640"), (level, "1136x640"), (cw, "320x568"),
           (level, "113.6x64"), ("2,0,0,2,0,0", "284x160"))),
        f"{cw}/960x640@480x320",
        f"{cw}/480x320@480x320",
        f"{ccw}/480x480@320x480",
    ]
    left = [
        # The window's own shape, either way round, with the dust of a turn and
        # back, and less a status bar along either side.
        f"{level}/320x480@320x480", f"{level}/320x480@480x320",
        f"{level}/480x320@480x320", f"{level}/320x480@479.99999999999994x319.99999999999994",
        f"{level}/320x460@320x480", f"{level}/300x480@320x480", f"{level}/480x300@480x320",
        f"{level}/768x1004@1024x768",
    ]
    # The landscape's shape in an upright window, whole and less a status bar.
    across = [f"{level}/480x320@320x480", f"{level}/568x320@320x568", f"{level}/1024x748@768x1024",
              f"{level}/480x320@319.99999999999994x479.99999999999994", f"{level}/460x320@320x480"]

    def answers(asked: list[str], **env: str) -> list:
        r = subprocess.run([str(M32RUN), "--first-view", *asked], capture_output=True, text=True, timeout=30,
                           env=dict(os.environ, **env))
        got = dict(line.split("\t") for line in r.stdout.strip().splitlines() if "\t" in line)
        return [got.get(a) for a in asked]
    check("...which is any but a level one of the window's shape", answers(given), ["set"] * len(given))
    check("...or of that less a status bar, which is turned as it always was", answers(left), ["kept"] * len(left))
    check("...and one of the landscape's size in an upright window gets the turn alone", answers(across),
          ["turned"] * len(across))
    check("...and IOS32_FIRST_VIEW_OUTRIGHT=0 leaves every one as the app made it",
          answers(given + across, IOS32_FIRST_VIEW_OUTRIGHT="0"), ["kept"] * len(given + across))
    tell = read_source("core/src/bridge/objc_bridge/run_loop_chrome.mm")
    at = tell.index("aLevelViewLiesAcross(")
    arm = tell[tell.rindex("} else if (", 0, at):tell.index("{\n", at)]
    check("...only the window's own view, and not where the window itself is laid across",
          ("!screenFollowsOrientation() &&" in arm, "!on_its_side && CGAffineTransformIsIdentity(view.transform)" in arm,
           "(holder == view.window || view.window.rootViewController == c) &&" in arm,
           "turnALevelViewLyingAcross(view, around," in arm), (True, True, True, True))


@tier("mac")
def check_a_screen_is_presented_and_dismissed_before_the_call_returns() -> None:
    """An app linked before iOS 8 has its transitions made in the call that asks for them.

    A plug-in dismissed its film player and took the presenter's view out of
    the window on the next line. Today's UIKit makes the dismissal at the end of
    the turn, and put the view back: empty, over the game, and taking every
    touch. The main run loop is turned in the call until UIKit is done, in a mode
    of this side's, and what the device would not have run there waits.
    """
    def answers(*sdk: str, **env: str) -> list:
        r = subprocess.run([str(M32RUN), "--transitions", *sdk], capture_output=True, text=True, timeout=30,
                           env=dict(os.environ, **env))
        return [line.split("\t")[-1] for line in r.stdout.strip().splitlines()]
    check("a transition is made at once before SDK 8, as on the iPhone 5",
          answers("0", "3.0", "4.3", "6.1", "7.0", "7.1", "8.0", "9.0", "12.1"), ["at once"] * 6 + ["later"] * 3)
    check("...and IOS32_TRANSITIONS_AT_ONCE=0 leaves all to the end of the turn",
          answers("4.3", "9.0", IOS32_TRANSITIONS_AT_ONCE="0"), ["later"] * 2)

    src = read_source("core/src/bridge/objc_bridge.mm")
    binds = read_source("core/src/bridge/objc_bridge/bind_classes.mm")
    presents = "bridge->finishTransition((void*)shown, true, animated);"
    check("the presentation and both ways to dismiss are finished after UIKit was asked",
          (binds.count(presents), binds.count("bridge->finishTransition((void*)going, false, animated);"),
           binds.index("bridge->settleGuestPresentation((void*)shown);") < binds.index(presents)), (1, 2, True))
    finish = src[src.index("void ObjCBridge::finishTransition("):]
    finish = finish[:finish.index("\n}\n")]
    turn = finish[finish.index("in_transition_turn_ = true;"):finish.index("in_transition_turn_ = false;")]
    check("...in a mode of this side's, with nothing of the guest's run in it",
          ("CFRunLoopRunInMode(mode, 0.004, true)" in turn,
           'CFSTR("Ios32TransitionRunLoopMode")' in finish,
           "if (!in_transition_turn_) idlePump();" in src,
           "if (in_transition_turn_) return;\n                sweepTransientHandles();" in src,
           "if (!in_transition_turn_) topUpGuestVsync();" in src,
           "if (in_transition_turn_) return false;\n    if (in_display_tick_) {" in src,
           "t->bridge->keptForAfterTheTransition(" in src,
           "if (g_bridge && g_bridge->in_transition_turn_) return;" in src), (True,) * 8)
    check("...not during the launch, and not for ever",
          ("launch_open_" in finish, "idle < 8 && (served || (idle < 3 && turns < 20))" in turn), (True, True))


@tier("mac")
def check_a_guest_that_turns_its_own_picture_keeps_its_upright_view() -> None:
    """A yes to the landscape a guest put the bar in itself is not always a view UIKit turned.

    A guest whose supported array names all four has its landscape guessed,
    and the settle asked its root controller about the orientation the guest
    is in: a yes gave it the landscape screen. A guest can be started upright
    by its plist, set its GL viewport once from the screen's size with the
    short side first, turn its picture inside that and set the bar to
    LandscapeLeft itself, with a controller that accepts 1 and 4. Given the landscape
    screen its view was laid 480x320 and the picture lay on its side in a
    square of the window.

    Where the plist started the app upright, the guest set the bar itself and
    the controller accepts Portrait and not the other landscape, the yes is
    an answer about the bar and the app keeps its upright view. Which answers
    those are is asked of **m32run --own-picture**; IOS32_OWN_TURN=0 takes every
    yes as before.
    """
    print("\na guest that turns its own picture keeps its upright view")
    # linked before iOS 6, started upright by its plist, set the bar itself,
    # accepts Portrait, accepts the other landscape
    asked = ["11110", "11111", "11100", "11010", "10110", "01110", "00000", "11101", "01111"]
    r = subprocess.run([str(M32RUN), "--own-picture", *asked],
                       capture_output=True, text=True, timeout=30)
    got = {line.split("\t")[0]: line.split("\t")[1]
           for line in r.stdout.strip().splitlines() if "\t" in line}
    # Before: there was no such question, and every yes was UIKit's turn.
    check("its own turn where all four hold and the other landscape is refused; UIKit's otherwise",
          [got.get(a) for a in asked], ["its own"] + ["uikit's"] * 8)
    env = dict(os.environ, IOS32_OWN_TURN="0")
    r = subprocess.run([str(M32RUN), "--own-picture", "11110"],
                       capture_output=True, text=True, timeout=30, env=env)
    check("...and IOS32_OWN_TURN=0 takes the yes for UIKit's turn, as before",
          r.stdout.strip().split("\t")[-1], "uikit's")
    rt = read_source("core/host/guest_runtime.mm")
    arm = rt[rt.index("    const BOOL turned_by_uikit = askGuestController(vc, asks, (long)now);"):]
    arm = arm[:arm.index("\n}\n")]
    check("the settle asks it after a yes, before the yes gives the app the landscape screen",
          ("if (turned_by_uikit && !g_rotation_unanswered &&\n"
           "        aYesLeavesTheGuestItsOwnTurn(vc, asks, now)) {\n"
           "        return;" in arm,
           arm.find("aYesLeavesTheGuestItsOwnTurn(vc, asks, now)") < arm.index("long held_in = 0;")
           < arm.index("setScreenOverride(turnedScreenSpec(guestScreen(app.directory)));")),
          (True, True))
    at = rt.find("static bool aYesLeavesTheGuestItsOwnTurn(UIViewController* vc, SEL asks,")
    own = rt[at:rt.index("\n}\n", at)] if at >= 0 else ""
    check("...of a landscape, by what the plist and the guest said",
          ("if (now != UIInterfaceOrientationLandscapeLeft && "
           "now != UIInterfaceOrientationLandscapeRight)" in own,
           "const bool before_6 = guestLinkedBefore(directory, 6.0);" in own,
           "guestDeclaresNoOrientation(directory) &&" in own,
           "(guestSupportedOrientationMask(directory) & UIInterfaceOrientationMaskPortrait) != 0;"
           in own,
           "const bool said_landscape = guestSaidLandscape();" in own),
          (True, True, True, True, True))
    check("...the controller is asked Portrait and the other landscape, and a declined question "
          "decides nothing",
          (own.find("askGuestController(vc, asks, UIInterfaceOrientationPortrait);")
           < own.find("const bool accepts_other = askGuestController(vc, asks, other);")
           < own.find("if (rotationWentUnanswered(vc)) return true;")
           < own.find("accepts_portrait, accepts_other))"),
           own.find("askGuestController(vc, asks, UIInterfaceOrientationPortrait);") > 0),
          (True, True))
    kept = own[own.find("accepts_portrait, accepts_other))"):]
    check("...and the app is left one that turns its own world, with the bridge told whose view stays",
          ("g_asked_controller_rotation = true;" in kept,
           "ios32::keepTheUprightViewOf((__bridge const void*)vc);" in kept,
           "return true;" in kept,
           "setScreenOverride(" in own),
          (True, True, True, False))
    bridge = read_source("core/src/bridge/objc_bridge.mm")
    tell = bridge[bridge.index("void ObjCBridge::tellControllerWhichWayUp(void* receiver, bool came_again) {"):]
    tell = tell[:tell.index("\n}\n")]
    check("the bridge neither tells that controller of a turn nor turns its view",
          (tell.index("if (want == UIInterfaceOrientationPortrait) return;")
           < tell.find("if (keepsItsUprightView((const void*)vc)) {")
           < tell.index('NSLog(@"ios32: telling %s it is orientation %ld, which UIKit no longer "')
           < tell.index('[view.layer setValue:@YES forKey:@"ios32EraTurned"];'),),
          (True,))
    check("...and which controller that is, is forgotten with the launch",
          ("g_upright_view_controller.store(nullptr, std::memory_order_relaxed);"
           in bridge[bridge.index("void setScreenOverride(const std::string& spec) {"):]
           [:700],),
          (True,))
    doc = (ROOT / "docs" / "debugging.md").read_text()
    check("...which docs/debugging.md says", "- `IOS32_OWN_TURN=0` takes" in doc, True)


@tier("anywhere")
def check_a_controller_uikit_answers_for_is_asked_outright() -> None:
    """A rotation question the guest has no method for does not wait for the guest.

    The question the settle puts to a controller is a callback where the
    guest wrote the answer: it runs guest code, so the guest's turn is taken
    first, for a quarter of a second, and a guest too busy to give it leaves
    the question unanswered and put again half a second later. A controller
    with no method of the guest's for it -- a UIViewController of the
    framework's own class as its window's root, or a subclass that leaves the
    question to UIKit -- runs no guest code: UIKit answers.

    A guest's worker can hold the turn through the launch. Its plain root
    controller "could not be asked", nothing was decided, and the settle that
    had asked went on to give the window the landscape screen's size; half a
    second later the answer came, the app was one that turns its own world,
    and the window was made upright again -- the guest's GL view laid out for
    each, where a device laid it out once.

    Read: which controllers the guest answers for is the bridge's table of
    the guest's methods, which has nothing in it without a guest.
    """
    print("\na controller UIKit answers for is asked outright")
    rt = read_source("core/host/guest_runtime.mm")
    ask = rt[rt.index("static BOOL askGuestController(UIViewController* vc, SEL asks, long orientation) {"):]
    ask = ask[:ask.index("\n}\n")]
    # Before: every controller's question took the turn, the framework's own
    # among them, and was "unanswered" where a worker held it.
    outright = ask.find(
        "    if (!b->guestImplements((__bridge void*)vc, sel_getName(asks)))\n"
        "        return ((GuestBOOL (*)(id, SEL, long))objc_msgSend)(vc, asks, orientation) != 0;\n")
    turn = ask.find("GuestTurn turn(*b, 0.25);")
    check("askGuestController asks a controller with no method of the guest's for the question directly, before the turn is taken",
          (0 <= outright < turn, ask.count("b->guestImplements("), ask.count("GuestTurn turn(")),
          (True, 1, 1))
    check("...leaving nothing marked unanswered on that road",
          "g_rotation_unanswered" in ask[:turn] if turn >= 0 else None, False)
    check("...while one the guest answers for still waits for the turn and has its declines counted",
          (0 <= turn < ask.find("if (!turn.held()) {\n        g_rotation_unanswered = true;")
           < ask.find("const uint64_t before = b->mainDeclinedCalls();")
           < ask.find("if (b->mainDeclinedCalls() != before) g_rotation_unanswered = true;"),),
          (True,))
    sends = read_source("core/include/ios32/objc_bridge/sends_classes.h")
    imp = read_source("core/src/bridge/objc_bridge.mm")
    walk = imp[imp.index("uint32_t ObjCBridge::guestImp(void* obj, const char* name) const {"):]
    walk = walk[:walk.index("\n}\n")]
    check("...a method of the guest's being one on the object's class or on any class above it",
          ("bool guestImplements(void* obj, const char* name) const { return guestImp(obj, name) != 0; }"
           in sends,
           "for (Class c = object_getClass((id)obj); c; c = class_getSuperclass(c)) {" in walk),
          (True, True))
    # The precedent: -supportedInterfaceOrientations is asked with the turn
    # only where the guest wrote it.
    check("...as -supportedInterfaceOrientations is asked",
          'if (b && b->guestImplements((__bridge void*)vc, "supportedInterfaceOrientations")) {\n'
          "            GuestTurn turn(*b, 0.25);" in rt, True)


@tier("anywhere")
def check_a_landscape_plist_window_is_turned_as_it_is_shown() -> None:
    """A window shown upright on the landscape screen is turned before the send returns.

    A guest whose plist names landscape alone is on the landscape screen from
    the boot, and one linked before iOS 8 still makes its window from UIScreen's
    upright bounds. On a device UIKit turned its root controller's view inside
    -makeKeyAndVisible. Here the window was laid the long side across by the
    settle after the launch, and an engine that reads its GL view's bounds once,
    right after showing the window, had read 320x568 by then: its projection
    stayed upright in a landscape surface and the game was drawn into a square
    at the left. The hook for a shown window had an arm for a landscape guess
    only; it has one for this, which turns the window and the controller's view
    while the guest is still inside the send, and decides nothing else.
    """
    print("\nA landscape plist's window is turned as it is shown")
    rt = read_source("core/host/guest_runtime.mm")
    shown = rt[rt.index("static void onGuestWindowShown(void* window_ptr) {"):]
    shown = shown[:shown.index("\n}\n")]
    call = "turnAWindowShownOnTheLandscapeScreen(w);"
    check("the hook has an arm for an app already on the landscape screen",
          ("if (g_session && window_ptr && screenFollowsOrientation() && "
           "!guestTurnedItselfAfterAll()) {" in shown,
           call in shown,
           shown.index(call) < shown.index("return;")
           < shown.index("if (!g_session || g_asked_controller_rotation || !window_ptr) return;")),
          (True, True, True))
    fn = rt[rt.index("static void turnAWindowShownOnTheLandscapeScreen(UIWindow* w) {"):]
    fn = fn[:fn.index("\n}\n")]
    swap = "w.bounds = CGRectMake(0, 0, had.height, had.width);"
    lay = "layTheWindowTheLongSideAcross(w, v, drawn);"
    which = rt[rt.index("static UIView* glViewOfAWindowTheLandscapeScreenTurns("
                        "UIWindow* w, UIViewController* vc) {"):]
    which = which[:which.index("\n}\n")]
    check("...for a window that is the landscape screen's transpose, before iOS 8",
          ("if (!guestLinkedBefore(g_session->app.directory, 8.0)) return;" in fn,
           "UIView* const drawn = glViewOfAWindowTheLandscapeScreenTurns(w, vc);\n"
           "    if (!drawn) return;" in fn,
           "if (sw <= sh) return nil;" in which,
           "if (fabs(had.width - sh) >= 0.5 || fabs(had.height - sw) >= 0.5) return nil;" in which,
           'if (getenv("IOS32_TURN") || getenv("IOS32_SCREEN")) return;' in fn),
          (True, True, True, True, True))
    check("...whose controller's view is in it, level or turned by the bridge, and drawn with GL",
          ("if (!v || !(w.rootViewController == vc || v.window == w)) return nil;" in which,
           "if (!CGAffineTransformIsIdentity(v.transform) && !theErasTurnIsOn(v)) return nil;" in which,
           "[u.layer isKindOfClass:metal_layer]" in which
           and "[u.layer isKindOfClass:eagl_layer]" in which,
           "UIView* const drawn = gl(v, 0);" in which),
          (True, True, True, True))
    check("...and not beside a GL view of the window's own, nor a view that drops the turn",
          ("return drawn && !guestGLViewBesideTheController(vc) ? drawn : nil;" in which,
           "UIView* const stays = guestViewRefusingTheTurn(vc);\n"
           "        if (stays || b->mainDeclinedCalls() != before) return;" in fn,
           fn.index("GuestTurn turn(*b, 0.25);\n        if (!turn.held()) return;")
           < fn.index("guestViewRefusingTheTurn(vc)") < fn.rindex(lay)),
          (True, True, True))
    # The controller is asked the way every rotation question is, about the
    # orientation the interface is in, and a question the guest could not take
    # is no answer: the mark is the settle's and is put back.
    check("...whose controller accepts the orientation it is in, a declined question being none",
          ("const long now = ios32::hostInterfaceOrientation();" in fn,
           "const BOOL accepts = askGuestController(vc, asks, now);" in fn,
           "const bool unanswered = g_rotation_unanswered && !pending;\n"
           "        g_rotation_unanswered = pending;\n"
           "        if (unanswered || !accepts) return;" in fn,
           "} else if (guestLinkedBefore(g_session->app.directory, 6.0)) {\n        return;" in fn,
           fn.index("askGuestController(vc, asks, now)") < fn.rindex(lay)),
          (True, True, True, True, True))
    laid = rt[rt.index("static void layTheWindowTheLongSideAcross(UIWindow* w, UIView* v, UIView* drawn) {"):]
    laid = laid[:laid.index("\n}\n")]
    check("...and then the window and the view are the long side across, before the send returns",
          (swap + "\n    v.frame = w.bounds;" in laid,
           "dispatch_async" in fn + laid or "dispatch_after" in fn + laid,
           "drawn.frame = CGRectMake(0, 0, around.width, around.height);" in laid,
           laid.index(swap) < laid.index("drawn.frame = ") < laid.index("was turned as it was shown")),
          (True, False, True, True))
    # A view turned as it went into the window has a quarter rotation on, which
    # is one too many in a window the long side across: off, and the mark with
    # it, before anything is asked of the controller again.
    check("...and a view that was turned on its way in is laid out in it level, asked nothing again",
          0 <= fn.find("    if (theErasTurnIsOn(v)) {\n"
                       '        [v.layer setValue:nil forKey:@"ios32EraTurned"];\n'
                       "        v.transform = CGAffineTransformIdentity;\n"
                       "        layTheWindowTheLongSideAcross(w, v, drawn);\n        return;\n    }\n")
          < fn.index("askGuestController(vc, asks, now)"), True)
    # It lays out and decides nothing: the screen, and whether the settle's own
    # question has been put, are as the boot and the settle leave them.
    check("...with nothing decided that the settle decides",
          ("g_asked_controller_rotation" in fn, "setScreenOverride(" in fn,
           "guestTurnsItselfAfterAll();" in fn, "setScreenFollowsOrientation(" in fn),
          (False, False, False, False))
    # The bridge calls the hook from inside the guest's own send.
    br = read_source("core/src/bridge/objc_bridge.mm")
    adopt = br[br.index("            adoptWindow((void*)receiver);"):]
    adopt = adopt[:adopt.index("\n        }\n")]
    check("...the hook being called while the guest is still inside -makeKeyAndVisible",
          'if (g_window_shown_hook && strcmp(sel_name, "makeKeyAndVisible") == 0)\n'
          "                g_window_shown_hook((void*)receiver);" in adopt, True)


@tier("anywhere")
def check_upside_down_is_not_a_phone_turn() -> None:
    """A guest's PortraitUpsideDown is not asked of a phone's scene.

    An iPhone without a home button never presents upside down. Asked for that
    alone, the scene was left with the launcher's window upright inside a
    landscape scene and the guest's picture a window's width off to the side:
    the PlayRing SDK sets the bar upside down from -applicationDidBecomeActive
    while Unity 3 draws for its plist's LandscapeRight.
    """
    print("\nupside down is not a phone turn")
    src = read_source("core/host/guest_runtime.mm")
    fn = src[src.index("void onGuestOrientation(int orientation) {"):]
    fn = fn[:fn.index("\n}\n")]
    check("a phone's PortraitUpsideDown returns before the mask is taken or the host turned",
          ("orientation == UIInterfaceOrientationPortraitUpsideDown &&" in fn,
           "UIDevice.currentDevice.userInterfaceIdiom == UIUserInterfaceIdiomPhone" in fn,
           fn.index("UIUserInterfaceIdiomPhone") < fn.index("g_declared_mask = mask;")
           < fn.index("dispatch_async(dispatch_get_main_queue(), ^{ handler(mask); });")),
          (True, True, True))


@tier("mac")
def check_a_bar_orientation_its_root_refuses_does_not_turn_the_host() -> None:
    """A guest linked from iOS 6 that sets the bar to an orientation its root
    controller does not allow does not turn the host.

    For a guest of that SDK -setStatusBarOrientation: did nothing on an
    iPhone 5 (fw.barset.* in tools/devprobe). One game, landscape by its plist and by a root that answers the two
    landscapes, sets the bar upright while it loads; heard, the host was
    turned upright and the game's landscape window fitted into it as a band.

    Which orientations a root refuses is one function in the core, asked
    through **m32run --host-hears** as <orientation>@<mask>, with /5 for a
    guest linked before iOS 6 -- where a root that refuses what the bar says
    is the guest that turns its own world, and is heard as before.
    IOS32_BAR_REFUSED_BY_ROOT=0 has no root refuse anything. The asking is
    read: from the main queue, with the guest turn held, of the root the
    guest set.
    """
    print("\na bar orientation the guest's root refuses does not turn the host")
    asked = ["1@0x18", "3@0x18", "4@0x18", "1@0x1e", "1@0", "3@0x2", "4@0x8",
             "1@0x4000163000000018", "1@0x18/5", "3@0x2/5", "5@0x18", "1@", "1@0x18/7"]
    r = subprocess.run([str(M32RUN), "--host-hears", *asked],
                       capture_output=True, text=True, timeout=30)
    got = {line.split("\t")[0]: line.split("\t")[1]
           for line in r.stdout.strip().splitlines() if "\t" in line}
    # Before: every one of these was "?", the arm reading a number alone.
    check("an orientation outside the mask its root names is unheard; one inside it, a root "
          "that names none, and any guest linked before iOS 6 are heard",
          [got.get(a) for a in asked],
          ["unheard", "heard", "heard", "heard", "heard", "unheard", "unheard",
           "unheard", "heard", "heard", "unheard", "?", "?"])
    env = dict(os.environ, IOS32_BAR_REFUSED_BY_ROOT="0")
    r = subprocess.run([str(M32RUN), "--host-hears", "1@0x18", "3@0x2", "5@0x18"],
                       capture_output=True, text=True, timeout=30, env=env)
    got = {line.split("\t")[0]: line.split("\t")[1]
           for line in r.stdout.strip().splitlines() if "\t" in line}
    check("...and IOS32_BAR_REFUSED_BY_ROOT=0 has no root refuse anything, as before",
          [got.get(a) for a in ("1@0x18", "3@0x2", "5@0x18")], ["heard", "heard", "unheard"])
    sets = ["1/3/8.3", "1/4/6.0", "2/3/6.1", "3/3/8.3", "4/3/8.3", "1/1/8.3", "1/0/8.3", "3/1/8.3",
            "1/3/5.1", "1/3/0"]
    r = subprocess.run([str(M32RUN), "--host-hears", *sets], capture_output=True, text=True, timeout=30)
    check("a guest of that SDK started in a landscape that sets the bar upright does nothing by it; one "
          "started upright, one that says a landscape, and an older one are heard",
          [line.split("\t")[1] for line in r.stdout.splitlines()], ["unheard"] * 3 + ["heard"] * 7)
    r = subprocess.run([str(M32RUN), "--host-hears", "1/3/8.3"], capture_output=True, text=True, timeout=30,
                       env=env)
    check("...but for the same switch", r.stdout.split(), ["1/3/8.3", "heard"])
    arm = read_source("core/src/bridge/objc_bridge/msgsend_body_2.mm")
    arm = arm[arm.index('strcmp(sel_name, "setStatusBarOrientation:") == 0'):]
    arm = arm[:arm.index("++messages_;")]
    check("...which the set is asked before anything is noted",
          (arm.index("if (aSetOfTheBarDoesNothing(says, guestLinkedSdkTold(), orientationTheGuestStartedIn())) {")
           < arm.index("} else {") < arm.index("noteGuestOrientation(says);"), arm.count("noteGuestOrientation(")),
          (True, 1))
    chrome = read_source("core/src/bridge/objc_bridge/run_loop_chrome.mm")
    tell = chrome[chrome.index("void ObjCBridge::tellControllerWhichWayUp(void* receiver, bool came_again) {"):]
    check("...and a controller whose mask leaves the orientation out is not turned, nor asked the older question",
          tell.index("if (aRootRefusesTheBarOrientation(static_cast<int>(want), guestLinkedSdkTold() < 6.0, allows)) {")
          < tell.index("if (!asks(vc, @selector(shouldAutorotateToInterfaceOrientation:), want))"), True)
    src = read_source("core/host/guest_runtime.mm")
    fn = src[src.index("void onGuestOrientation(int orientation) {"):]
    fn = fn[:fn.index("\n}\n")]
    could = ("if (ios32::aRootRefusesTheBarOrientation(orientation, "
             "ios32::guestLinkedSdkTold() < 6.0,\n"
             "                                             0x1eul & ~(1ul << orientation)) &&\n"
             "        g_bar_allowed.exchange(0) != mask) {")
    check("the hook leaves an orientation a root could refuse to the main queue, before "
          "anything is recorded",
          (could in fn,
           fn.index("if (mask == g_declared_mask) return;") < fn.index(could)
           < fn.index("askTheRootAboutTheBar(orientation, session, 20);")
           < fn.index("    g_declared_mask = mask;") if could in fn else False,
           "if (g_bar_asked.exchange(mask) == mask) return;" in fn),
          (True, True, True))
    ask = src[src.index("static int whatTheGuestsRootAllows("):]
    ask = ask[:ask.index("\n}\n")]
    check("the root is the one the guest gave its window, with an answer of the guest's own, "
          "asked with the guest turn held; a declined question is no answer",
          ("UIViewController* root = w.rootViewController;" in ask,
           "ios32::isARootTheLauncherAdopted((__bridge const void*)w," in ask,
           'if (!b->guestImplements((__bridge void*)root, "supportedInterfaceOrientations"))\n'
           "            return 0;" in ask,
           "GuestTurn turn(*b, 0.25);\n        if (!turn.held()) return -1;" in ask,
           "if (b->mainDeclinedCalls() != before) return -1;" in ask,
           ask.index("GuestTurn turn(*b, 0.25);") < ask.index("@selector(supportedInterfaceOrientations));")
           if "GuestTurn turn(*b, 0.25);" in ask else False,
           "*allows = said & 0x1eul;" in ask),
          (True,) * 7)
    act = src[src.index("static void askTheRootAboutTheBar("):]
    act = act[:act.index("\n}\n")]
    check("a refusal records nothing and turns nothing; an allowed orientation is heard "
          "where every other is",
          ("if (!g_session || g_session_number != session) return;" in act,
           act.index("ios32::aRootRefusesTheBarOrientation(orientation, ")
           < act.index("        return;\n    }\n    g_bar_refused.store(0);")
           < act.index("    g_bar_allowed.store(mask);\n    onGuestOrientation(orientation);"),
           "g_declared_mask" in act, "handler(" in act),
          (True, True, False, False))
    launch = src[src.index("    // Each app speaks for itself; the last one's word must not outlive it."):]
    launch = launch[:launch.index("++g_session_number;")]
    check("...and what was asked and refused is a launch's",
          ("g_bar_asked.store(0);" in launch, "g_bar_refused.store(0);" in launch,
           "g_bar_allowed.store(0);" in launch), (True, True, True))
    doc = (ROOT / "docs" / "debugging.md").read_text()
    check("...which docs/debugging.md says", "- `IOS32_BAR_REFUSED_BY_ROOT=0` has" in doc, True)


@tier("mac")
def check_what_a_guest_said_does_not_outlive_its_session() -> None:
    """A guest is not told the orientation the guest before it set the bar to.

    What a guest says with -setStatusBarOrientation: is kept, because it is
    the answer to what the guest asks later, and is the first thing
    hostInterfaceOrientation answers. It was kept in a static that nothing
    cleared: setScreenOverride clears the rest of a launch's state and not
    that. So the second guest of a process was answered with the first one's
    word until it set the bar itself, and its plist's orientation, seeded a
    few lines later, was never reached. A guest may set the bar upright while
    it loads; launched again, its landscape root was asked whether it turns
    to portrait as it came on screen, said no, and was not told which way up
    it was.

    The calls of two launches are made by **m32run --said-orientation**. The
    launch forgets the word beside its setScreenOverride and not inside it:
    the launcher calls that again mid-session, for a screen decided late,
    and what the guest has said by then still stands.
    """
    print("\nwhat a guest said about its orientation does not outlive its session")
    asked = ["1/3", "4/1", "3/0", "1/4", "3/3"]
    r = subprocess.run([str(M32RUN), "--said-orientation", *asked],
                       capture_output=True, text=True, timeout=30)
    got = {line.split("\t")[0]: line.split("\t")[1:]
           for line in r.stdout.strip().splitlines() if "\t" in line}
    # Before: 1, 4, 3, 1, 3 -- the last guest's word each time.
    check("the next guest is told its own plist's orientation, or upright where it has none",
          [(got.get(a) or ["?"])[0] for a in asked], ["3", "1", "1", "4", "3"])
    check("...and a guest is still told what it said itself, for as long as it runs",
          [(got.get(a) or ["?", "?"])[1] for a in asked], ["1", "4", "3", "1", "3"])
    bridge = read_source("core/src/bridge/objc_bridge.mm")
    reset = bridge[bridge.index("void setScreenOverride(const std::string& spec) {"):]
    reset = reset[:reset.index("\n}\n")]
    launch = read_source("core/host/guest_runtime.mm")
    check("the launch forgets it beside its setScreenOverride, and setScreenOverride does not",
          ("    setScreenOverride(guestScreen(app.directory));\n" in launch,
           launch.index("    setScreenOverride(guestScreen(app.directory));\n")
           < launch.index("    forgetWhatTheLastGuestSaid();\n")
           < launch.index("    setGuestIsPad(as_pad);")
           if "    forgetWhatTheLastGuestSaid();\n" in launch else False,
           launch.count("forgetWhatTheLastGuestSaid();"),
           "g_guest_orientation" in reset, "forgetWhatTheLastGuestSaid" in reset),
          (True, True, 1, False, False))
    forget = bridge[bridge.index("void forgetWhatTheLastGuestSaid() {"):]
    forget = forget[:forget.index("\n}\n")]
    # And the turns of the device a session told its guest after its launch,
    # which are that guest's as its word is (see noteTheGuestWasTurnedTo).
    check("...which clears the word, and the turns of the device told after the launch",
          ("    g_guest_orientation = 0;\n" in forget, "    g_followed_orientation = 0;\n" in forget,
           "    g_device_turned_to = 0;\n" in forget, "g_said_at.store(0);" in forget,
           "g_followed_at.store(0);" in forget),
          (True, True, True, True, True))


@tier("mac")
def check_the_host_hears_a_guests_landscape_left() -> None:
    """A guest that sets the bar to LandscapeLeft turns the host, as one that says LandscapeRight does.

    UIInterfaceOrientation numbers LandscapeRight 3 and LandscapeLeft 4. The
    hook that hands a guest's -setStatusBarOrientation: to the launcher
    returned for anything above LandscapeRight, so a 4 was recorded by the
    bridge -- the guest was told 4 from then on -- and never reached the mask
    the host is turned by. A game that says 4 under a plist that names no
    landscape was left an upright app with its own turned views on their side,
    where the same game saying 3 has its window turned and the host with it.

    Which numbers are heard is asked of **m32run --host-hears**;
    IOS32_HEAR_LANDSCAPE_LEFT=0 leaves 4 unheard.
    """
    print("\nthe host hears a guest's LandscapeLeft")
    asked = ["-1", "0", "1", "2", "3", "4", "5", "16"]
    r = subprocess.run([str(M32RUN), "--host-hears", *asked],
                       capture_output=True, text=True, timeout=30)
    got = {line.split("\t")[0]: line.split("\t")[1]
           for line in r.stdout.strip().splitlines() if "\t" in line}
    # Before: 4 was above the largest orientation the hook let through.
    check("each of the four orientations is heard, LandscapeLeft's 4 among them, and nothing else",
          [got.get(a) for a in asked],
          ["unheard", "unheard", "heard", "heard", "heard", "heard", "unheard", "unheard"])
    env = dict(os.environ, IOS32_HEAR_LANDSCAPE_LEFT="0")
    r = subprocess.run([str(M32RUN), "--host-hears", "3", "4"],
                       capture_output=True, text=True, timeout=30, env=env)
    got = {line.split("\t")[0]: line.split("\t")[1]
           for line in r.stdout.strip().splitlines() if "\t" in line}
    check("...and IOS32_HEAR_LANDSCAPE_LEFT=0 leaves 4 unheard, as before",
          [got.get(a) for a in ("3", "4")], ["heard", "unheard"])
    src = read_source("core/host/guest_runtime.mm")
    fn = src[src.index("void onGuestOrientation(int orientation) {"):]
    fn = fn[:fn.index("\n}\n")]
    check("the hook asks that of what the guest said, and no longer stops at LandscapeRight",
          ("if (!ios32::aGuestOrientationIsHeard(orientation)) return;" in fn,
           "orientation > UIInterfaceOrientationLandscapeRight" in fn),
          (True, False))
    check("...before the phone's upside-down rule, and before the mask is taken",
          (fn.find("ios32::aGuestOrientationIsHeard(orientation)")
           < fn.index("orientation == UIInterfaceOrientationPortraitUpsideDown &&")
           < fn.index("static_cast<UIInterfaceOrientationMask>(1u << orientation);")),
          True)
    doc = (ROOT / "docs" / "debugging.md").read_text()
    check("...which docs/debugging.md says", "- `IOS32_HEAR_LANDSCAPE_LEFT=0` leaves" in doc, True)


@tier("anywhere")
def check_an_uncaught_exception_says_where_it_was_raised() -> None:
    """The launcher's last words name the raise, not only the rethrow.

    A teardown can end the launcher from Core Data's rethrow around a block on
    the main queue, and the stack printed then names the queue and nothing that
    ran inside the block.
    """
    print("\nan uncaught exception says where it was raised")
    src = read_source("core/host/guest_runtime.mm")
    term = src[src.index("std::set_terminate([] {"):]
    term = term[:term.index("std::abort();")]
    # Through the report, which asks for the frames only where NSException's
    # own method answers: see check_the_view_dump_asks_a_guests_view_nothing.
    at = src.find("void reportUncaughtObjCException(id ex) {")
    report = src[at:src.index("\nvoid hookSignalsOnce()")] if at >= 0 else ""
    check("the terminate handler prints the exception's own call stack",
          ("reportUncaughtObjCException(ex);" in term,
           "[(NSException*)ex callStackSymbols]" in report, "ios32: raised at" in report),
          (True, True, True))
