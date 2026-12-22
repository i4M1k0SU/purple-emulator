"""The staged apps the local checks and the Makefile read, found by the part each plays.

An app a person has is not the tree's: apps/ is outside version control, and
which apps a checkout has there is that person's. So nothing in the tree
names one. What a check needs is an app that *does* something -- has
Objective-C categories, imports libdispatch, is armv6 with only LC_SYMTAB --
and it asks for it by that part, here. Which app plays the part is said by a
file outside the tree's own, the private overlay's fixtures.toml:

    # private/fixtures.toml
    [primary]
    bundle = "Name.app"         # apps/Name.app
    executable = "Name"         # apps/Name.app/Name; the bundle's stem if left out

The overlay is the directory `private/` at the top of the tree, or the one
the environment's IOS32_PRIVATE names. A part the file does not name, a file
that is not there, and an app the file names that is not under apps/ are all
the same answer to a check: nothing to read, which it skips over.

    where(part)  the executable the file names for the part, there or not;
                 None when the file or the part is not there
    app(part)    the same, when the executable is there; None otherwise
    image(part)  where the part's image is built: build/fixtures/<part>.i32

From the command line (the Makefile's APP is `where primary`):

    python3 -m tools.fixtures where PART   # the path, relative to the tree, or nothing
    python3 -m tools.fixtures app PART     # the same, only if the executable is there
    python3 -m tools.fixtures parts        # every part and what it is
"""

from __future__ import annotations

import os
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent

# Where the staged apps are: apps/ at the top of the tree.
APPS = ROOT / "apps"

# Every part an app can play, and what it is. A part says what the app does,
# not which app it is.
PARTS = {
    "primary": "the app the local checks are mostly of: m32run, the benchmarks and the frozen records' "
               "staged lines run its image (the Makefile's APP and IMAGE)",
    "categories": "an app with Objective-C categories of its own: the checks of categories were written for it",
    "dispatch": "an app that imports libdispatch, so that its import traps lead to the queue shims",
    "armv6_symtab": "an armv6 binary whose only symbol table is LC_SYMTAB, with no LC_DYLD_INFO",
    "conforms_to_protocol": "Unity against the iOS 9.1 SDK, whose own code asks a class whether it conforms "
                            "to a protocol",
    # The Objective-C bridge's checks (objc_msgsend, objc_dispatch, objc_guest, objc_trampolines) and the
    # probes' (probes_bridge).
    "cocos2d_scene": "a game on an early cocos2d whose scene class writes a -dealloc of its own, over cocos2d's "
                     "Scene, which writes none, over CocosNode, whose -dealloc releases the children",
    "kvo_plain_setters": "an app whose view controller observes keys of one object of its own with KVO, each key "
                         "a plain synthesised setter",
    "window_centre": "an app that puts a whole screen in the middle of the display with "
                     "inbound.center = [[view window] center]",
    "openfeint_nibs": "an app with OpenFeint's controller loader of 2009-10 that ships most of its landscape nibs "
                      "beside the portrait ones, leaves out the one its first screen asks for, and has no nib for "
                      "the tabbed dashboard",
    "one_character_pad": "an app that pads with -stringByPaddingToLength:withString:startingAtIndex:, a pad of one "
                         "character and [self length] - 1, on its launch path",
    "page_transition": "an app that turns its pages with UIView's +setAnimationTransition:forView:cache: and names "
                       "a duration with +setAnimationDuration:",
    "variable_bindings": "an app whose own -initWithCoder: passes NSDictionaryOfVariableBindings the CFString "
                         "literal that names one of its views",
    "built_for_ios7": "an app built against an iOS 7 SDK (DTSDKName iphoneos7...), which UIKit lays out behind its "
                      "bars; only its Info.plist is read",
    "built_for_ios6": "an app built against an iOS 6 SDK (DTSDKName iphoneos6...), which UIKit lays out below its "
                      "bars; only its Info.plist is read",
    "empty_banner": "an app with an ad banner across the bottom of its window whose server is gone: a UIView of its "
                    "own class, never filled in, that answers no touch method",
    "starts_at_0x1000": "an app whose image's first segment starts at 0x1000, so that the host's 16 KB page drags "
                        "the null page in under it",
    "parent_getter": "an app with a view controller of its own that overrides -parentViewController with a plain "
                     "getter for an ivar of its own",
    "nibs_named_both_ways": "an app whose main nib's tabs are controllers UIKit builds out of nibs: one whose nib "
                            "is named for its class without \"Controller\", another's after its class",
    "system_item_tabs": "an app whose main nib's tabs are UITabBarSystemItems, under a controller that sets a title "
                        "of its own meant for the navigation bar",
    "titled_grouped_sections": "an app with a grouped table out of a nib that archives 10-point section headers, "
                               "under a controller that titles its sections and names no height",
    "dispatch_sources": "an app that imports all five dispatch source calls and binds two of the three source "
                        "types, vnode among them",
    "exclusives": "an app whose own code contains an exclusive instruction (LDREX/STREX), rather than reaching "
                  "every atomic through libSystem",
    "mutex_trylock": "an app that imports pthread_mutex_trylock",
    "cfnetwork": "an app that imports every import of the CFNetwork group m32run --cfnet drives, and the "
                 "percent-escaping functions",
    "large_image": "an app whose image is many times the primary's, so that the room the primary's image leaves "
                   "is too short for it",
    "rb_tree_imports": "an app built against libstdc++ that imports std::_Rb_tree_increment and _decrement in both "
                       "spellings",
    "imports_allocator_null": "an app that imports kCFAllocatorNull beside other CoreFoundation allocator constants",
    # The checks of threads, objects, classes, stand-ins, libc and graphics (objc_threads, objc_objects,
    # objc_classes, objc_standins, libc, graphics).
    "init_without_super": "an app with a view controller subclass whose -init never sends to super",
    "dealloc_sets_a_target": "an app with a UIView subclass that has a -dealloc of its own, and that sends "
                             "-addTarget:action:forControlEvents:",
    "saves_only_on_terminate": "an app whose delegate saves to NSUserDefaults in -applicationWillTerminate: and has "
                               "no -applicationDidEnterBackground:",
    "turns_after_launch": "an app that declares one landscape orientation and no array, and carries code whose "
                          "layout follows the status bar, which it sets upright after launch",
    "names_all_four_orientations": "an app whose UISupportedInterfaceOrientations names all four and whose "
                                   "UIInterfaceOrientation is LandscapeRight (only its Info.plist is read)",
    "names_fewer_orientations": "an app whose UISupportedInterfaceOrientations names fewer than four (only its "
                                "Info.plist is read)",
    "draws_textures_with_the_extension": "an ES 1.1 app that draws with GL_OES_draw_texture, importing glDrawTexiOES "
                                         "and glTexParameteriv",
    "glkit_view": "an app whose view is a GLKView subclass, imported as a superclass rather than named",
    "film_player": "an app that plays films with MPMoviePlayerController, sending -initWithContentURL: and "
                   "-setScalingMode:",
    "second_film_player": "a second app that plays films with MPMoviePlayerController, read beside film_player",
    "search_display_nib": "an app with a nib that carries a UISearchDisplayController wired to its search bar and "
                          "table, with a scope bar",
    "framework_loader": "an app whose SDK's DynamicFrameworkLoader resolves Security by name with dlsym",
    "framework_loader_2": "a second app with that DynamicFrameworkLoader",
    "framework_loader_3": "a third app with that DynamicFrameworkLoader",
    "scans_sql_with_n": "an app that reads an SQL file of its bundle with fscanf's `%4095[^\\n]%n%*c` inside "
                        "`while (!feof(f))`",
    "libcxx_streams_compiled_in": "an app that links libc++ and instantiates basic_stringbuf, basic_ostringstream "
                                  "and basic_stringstream in its own image, with Realm's File::Streambuf beside them",
    "swept_it_blocks": "an app whose built image has IT blocks only the linear sweep reaches (only the image "
                       "`make apps` builds is read)",
    "swept_it_blocks_2": "a second app whose built image has IT blocks only the linear sweep reaches",
    "own_stringbuf": "an app that links libstdc++ and carries its own instantiation of basic_stringbuf, so that its "
                     "vtable is in its symbol table",
    "own_stringbuf_2": "a second app that carries its own instantiation of basic_stringbuf",
    # The checks of the runtime, the image builder, the interpreter and the tools (runtime, image, interpreter,
    # tooling).
    "sec_key_import": "an app that imports Security's SecKeyGetBlockSize, which m32run --tokens calls through its "
                      "import",
    "legacy_lproj": "an app whose localisations are named after the language in English (Japanese.lproj), one of "
                    "them with an InfoPlist.strings",
    "stb_image": "an app that carries stb_image v1, whose zlib entry point the stand-in table names, with PNGs of "
                 "its own",
    "code_hash_standins": "an app whose stripped hot functions the stand-ins match by the hash of their code: a "
                          "cascade's evaluation, a row resample, a plane test and a hash lookup",
    "landscape_key_turned_by_uikit": "an app that declares the older landscape UIInterfaceOrientation and no "
                                     "array, whose own view controller nib archives a landscape full-screen view "
                                     "and whose controller tests its argument: UIKit turned it",
    "landscape_key_turns_itself": "an app that declares the older landscape key and no array, whose own view "
                                  "controller nib archives a portrait view and whose controller refuses every "
                                  "rotation: it turns its own world",
    "landscape_key_nibarchive": "an app that declares what landscape_key_turns_itself does, whose own view "
                                "controller nib is a NIBArchive of a portrait 320x460 view: it lays a landscape "
                                "world out flat",
    "no_orientation_declared": "an app that declares no orientation of either generation, whose own nib archives "
                               "a landscape full-screen view among more than a hundred nibs not its own",
    "orientation_array_answers": "an app that declares an orientation array beside the older landscape key, whose "
                                 "controller does not refuse a rotation",
    "damaged_dump": "a decrypted dump whose linkedit disagrees with its load commands, which both Mach-O readers "
                    "refuse while the corpus holds the damaged copy",
    "picsymbolstub4_off_boundary": "an app whose __picsymbolstub4 begins eight past a sixteen-byte boundary, with "
                                   "an initialiser m32run --bench runs with the stub hop and without",
    "vshl_owed": "an app whose screen was black on a `vshl.u32` the lowering owed, and which owes it nothing now",
    "adr_named_constant": "an app with a vector constant just after a literal pool, which an `adr` names and the "
                          "walk is not to enter",
}

FILE_NAME = "fixtures.toml"

# What a check knows of the staged app it is about -- addresses, symbol and
# class names, sizes, strings -- which nothing in the tree may name: a table a
# check, by the name it reads it under. Read with tomllib alone (Python 3.11 and
# later, which the checks have); nothing make runs reads it.
VALUES_FILE = "fixture-values.toml"


def private_root() -> Path:
    """The private overlay: IOS32_PRIVATE if the environment names one, else private/ in the tree."""
    named = os.environ.get("IOS32_PRIVATE")
    return Path(named).expanduser() if named else ROOT / "private"


def config_path(root: Path | None = None) -> Path:
    return (root if root is not None else private_root()) / FILE_NAME


def _read_toml(text: str, name: str) -> dict:
    """The file as tomllib reads it, or as _read_simple does on a Python older than 3.11, which has no
    tomllib and is what make may find first on a Mac."""
    try:
        import tomllib  # noqa: PLC0415
    except ModuleNotFoundError:
        return _read_simple(text, name)
    try:
        return tomllib.loads(text)
    except tomllib.TOMLDecodeError as e:
        raise ValueError(f"{name}: {e}") from None


def _read_simple(text: str, name: str) -> dict:
    """The few forms of TOML this file is written in -- [tables], `key = "string"` and comments -- read as
    tomllib reads them. Anything else is refused with its line, rather than read some other way."""
    out: dict = {}
    table = out
    string = r'"((?:[^"\\]|\\["\\])*)"'
    for n, line in enumerate(text.splitlines(), 1):
        bare = re.sub(r'^((?:[^"#]|' + string + r')*)#.*$', r"\1", line).strip()
        if not bare:
            continue
        head = re.fullmatch(r"\[\s*([A-Za-z0-9_-]+)\s*\]", bare)
        pair = re.fullmatch(r"([A-Za-z0-9_-]+)\s*=\s*" + string, bare)
        if head:
            if head[1] in out:
                raise ValueError(f"{name}:{n}: [{head[1]}] is there twice")
            table = out[head[1]] = {}
        elif pair:
            if pair[1] in table:
                raise ValueError(f"{name}:{n}: {pair[1]} is there twice")
            table[pair[1]] = re.sub(r'\\(["\\])', r"\1", pair[2])
        else:
            raise ValueError(f"{name}:{n}: not a form this Python can read without tomllib: {line.strip()}")
    return out


def load(root: Path | None = None) -> dict:
    """What the overlay's fixtures.toml says, or nothing when there is no such file."""
    path = config_path(root)
    try:
        text = path.read_text(encoding="utf-8")
    except FileNotFoundError:
        return {}
    return _read_toml(text, str(path))


def where(part: str, root: Path | None = None) -> Path | None:
    """The executable fixtures.toml names for a part, under apps/, whether or not it is there; None when the
    file or the part is not there. A part that is not one of PARTS is a mistake, and refused."""
    if part not in PARTS:
        raise KeyError(f"{part!r} is no part: {', '.join(PARTS)}")
    entry = load(root).get(part)
    if entry is None:
        return None
    path = config_path(root)
    if not isinstance(entry, dict) or not isinstance(entry.get("bundle"), str):
        raise ValueError(f"{path}: [{part}] has no bundle = \"Name.app\"")
    bundle = entry["bundle"]
    executable = entry.get("executable", Path(bundle).stem)
    for value in (bundle, executable):
        if not isinstance(value, str) or not value or "/" in value or value in (".", ".."):
            raise ValueError(f"{path}: [{part}] names {value!r}, which is not one name under apps/")
    return APPS / bundle / executable


def app(part: str, root: Path | None = None) -> Path | None:
    """The part's executable, if fixtures.toml names one and it is there; None otherwise."""
    found = where(part, root)
    return found if found is not None and found.is_file() else None


def values(name: str, root: Path | None = None) -> dict | None:
    """The table `name` of the overlay's fixture-values.toml, or None when the file or the table is not there,
    which a check takes as it takes an app that is not there: it skips. A name that is not a table, and a
    file that is not TOML, are refused naming the file."""
    import tomllib  # noqa: PLC0415
    path = (root if root is not None else private_root()) / VALUES_FILE
    try:
        text = path.read_text(encoding="utf-8")
    except FileNotFoundError:
        return None
    try:
        data = tomllib.loads(text)
    except tomllib.TOMLDecodeError as e:
        raise ValueError(f"{path}: {e}") from None
    table = data.get(name)
    if table is None:
        return None
    if not isinstance(table, dict):
        raise ValueError(f"{path}: {name} is not a table")
    return table


def mix_file(name: str = "primary_mix", root: Path | None = None) -> Path | None:
    """The file `m32run --mix` reads -- an image's own functions, one a line (core/host/m32run.cpp,
    MixEntry) -- written to a temporary directory from the `file` of the overlay's fixture-values.toml
    table `name`, once a process; None when the table is not there, which a check takes as a skip."""
    table = values(name, root)
    if table is None:
        return None
    text = table.get("file")
    if not isinstance(text, str) or not text.strip():
        raise ValueError(f"{(root if root is not None else private_root()) / VALUES_FILE}: [{name}] has no file")
    key = (name, text)
    if key not in _mix_files:
        import atexit  # noqa: PLC0415
        import shutil  # noqa: PLC0415
        import tempfile  # noqa: PLC0415
        where = Path(tempfile.mkdtemp(prefix="ios32-mix-"))
        atexit.register(shutil.rmtree, where, ignore_errors=True)
        path = where / f"{name}.mix"
        path.write_text(text, encoding="utf-8")
        _mix_files[key] = path
    return _mix_files[key]


_mix_files: dict[tuple[str, str], Path] = {}


def image(part: str) -> Path:
    """Where the part's image is built (by `make image` for primary): build/fixtures/<part>.i32."""
    if part not in PARTS:
        raise KeyError(f"{part!r} is no part: {', '.join(PARTS)}")
    return ROOT / "build" / "fixtures" / f"{part}.i32"


def main(argv: list[str] | None = None) -> int:
    args = sys.argv[1:] if argv is None else argv
    if args == ["parts"]:
        for part, what in PARTS.items():
            print(f"{part:<22} {what}")
        return 0
    if len(args) != 2 or args[0] not in ("where", "app") or args[1] not in PARTS:
        print("usage: python3 -m tools.fixtures {where|app} PART, or parts; a part is one of "
              + ", ".join(PARTS), file=sys.stderr)
        return 2
    try:
        found = (where if args[0] == "where" else app)(args[1])
    except ValueError as e:
        print(f"tools/fixtures.py: {e}", file=sys.stderr)
        return 2
    if found is None:
        return 1
    print(found.relative_to(ROOT).as_posix())
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
