"""The launcher app: the Swift sources, its strings, the crawler."""

from __future__ import annotations

from pathlib import Path
import json
import os
import platform
import plistlib
import re
import subprocess
import tempfile

from tests.harness import M32RUN, ROOT, check, launcher_info, launcher_model, launcher_view, read_source
from tests.harness import tier  # noqa: E402


@tier("anywhere")
def check_the_project_names_no_signing_team() -> None:
    """The team that signs a device build is a person's: the project names none.

    Every build configuration of ios32.xcodeproj has ios32/Signing.xcconfig as
    its base, which includes Signing.local.xcconfig beside it when it is there
    (`#include?`), and git ignores that file; project.pbxproj sets no
    DEVELOPMENT_TEAM of its own.
    """
    print("\nthe project names no signing team")
    project = (ROOT / "ios32.xcodeproj/project.pbxproj").read_text()
    configurations = re.findall(r"(?m)^\t\t[0-9A-F]{24} /\* [^*]+ \*/ = \{\n\t\t\tisa = XCBuildConfiguration;\n"
                                r"(?:\t\t\tbaseConfigurationReference = ([0-9A-F]{24}) /\* ([^*]+) \*/;\n)?", project)
    reference = re.search(r"(?m)^\t\t([0-9A-F]{24}) /\* Signing\.xcconfig \*/ = \{isa = PBXFileReference;[^\n]*"
                          r"path = ios32/Signing\.xcconfig;", project)
    check("no configuration sets a team, and each has ios32/Signing.xcconfig as its base",
          (re.findall(r"DEVELOPMENT_TEAM = \S+;", project), len(configurations),
           sorted({(ref, name) for ref, name in configurations}),
           reference.group(1) if reference else None),
          ([], 6, [(reference.group(1) if reference else "?", "Signing.xcconfig")],
           reference.group(1) if reference else "?"))
    xcconfig = (ROOT / "ios32/Signing.xcconfig").read_text() if (ROOT / "ios32/Signing.xcconfig").exists() else ""
    ignored = subprocess.run(["git", "check-ignore", "-q", "ios32/Signing.local.xcconfig"], cwd=ROOT).returncode
    check("...which includes Signing.local.xcconfig when it is there, a file git ignores",
          ('#include? "Signing.local.xcconfig"\n' in xcconfig, "DEVELOPMENT_TEAM = " in xcconfig.replace("//     DEVELOPMENT_TEAM", ""),
           ignored), (True, False, 0))


@tier("anywhere")
def check_settings_says_which_build() -> None:
    """The phone can say which build it is running, without a cable.

    A fix that is on the Mac and a fix that is on the phone are two different
    things, and from the phone there was no way to tell them apart: the icon
    and the name are the same either way, so "the build installed on the
    device" means whatever was last installed -- which is not always what the
    person testing believes. A whole round trip was spent on that, with a fix
    verified six ways on the simulator and reported not to work on a phone
    nobody could reach.

    Read from the executable's own modification date rather than from a version
    string, because a version string is only as fresh as the last time somebody
    remembered to change it, and this is exactly the question nobody wants to
    have to remember.
    """
    src = read_source("ios32/LauncherView.swift")
    check("Settings ends with the build", "buildSection" in src, True)
    body = src[src.index("private var buildSection: some View {"):]
    body = body[:body.index("\n    }\n")]
    check("...shown as a labelled row", "LabeledContent" in body, True)
    check("...and selectable, because it is a thing to quote back",
          ".textSelection(.enabled)" in body, True)
    stamp = src[src.index("private static let builtAt: String = {"):]
    stamp = stamp[:stamp.index("\n    }()")]
    check("...taken from the executable's own date, not a version string",
          "Bundle.main.executableURL" in stamp
          and "modificationDate" in stamp, True)
    check("...to the minute", '"yyyy-MM-dd HH:mm"' in stamp, True)

    # ...and which source it was built from, on the same line. A date says
    # which build is on the phone; a hash says which tree it came from, and
    # neither substitutes for the other -- but they answer one question
    # between them, and somebody reading it off a phone to somebody else reads
    # it as one string: "2026-09-01 12:34 (deadbee+)".
    # ...out of a file in the bundle, not out of Info.plist. The key was
    # where this used to live and it stopped arriving the day the target
    # started generating its plist: ProcessInfoPlistFile is scheduled after
    # the last script phase now, so it writes the merged plist over the
    # stamp. The phase printed "stamped 0a89941" on every build and the key
    # was not in the product -- the stamp exists to settle which build is on
    # a phone, and it had been answering nothing but a date for a day.
    check("...beside the commit it was built from",
          'Bundle.main.url(forResource: "ios32-commit",' in stamp, True)
    check("...and the plist key only as a fallback, for a build already out",
          stamp.index('forResource: "ios32-commit"')
          < stamp.index('forInfoDictionaryKey: "Ios32Commit"'), True)
    check("...on the same line, in brackets",
          '"\\(stamp) (\\(commit))"' in stamp, True)
    check("...as one row and not two", body.count("LabeledContent"), 1)
    # Seven, which is what git prints when it is asked for a short hash and
    # what a person can read back over the phone without losing their place.
    check("...seven characters of it", "commit.prefix(7)" in stamp, True)
    check("...keeping the mark for a tree with edits in it",
          'commit.hasSuffix("+")' in stamp, True)
    # One commit is two builds, the App Store's without the JIT and the one
    # with it, and which is on a phone is the next question: a build with the
    # JIT ends the hash with -JIT, after the mark, and one without says
    # nothing more. Said where it is shown, not stamped: the stamp is the
    # commit, and make_ipa.sh compares it with the tree's.
    check("...and ending with -JIT in a build with the JIT, and only there",
          ('#if IOS32_JIT\n        commit += "-JIT"\n#endif\n' in stamp,
           stamp.index("commit.prefix(7)") < stamp.index('commit += "-JIT"')
           < stamp.index('return "\\(stamp) (\\(commit))"'),
           stamp.count('"-JIT"')), (True, True, 1))
    proj = (ROOT / "ios32.xcodeproj/project.pbxproj").read_text()
    check("...and the stamp itself is seven", "--short=7" in proj, True)
    check("a build phase stamps it into the product",
          "Stamp the commit" in proj and "ios32-commit.txt" in proj, True)
    # Into the resources folder, which CodeSign seals a moment later and
    # which nothing merges with anything.
    check("...as a file in the bundle, which nothing overwrites",
          "$TARGET_BUILD_DIR/$UNLOCALIZED_RESOURCES_FOLDER_PATH" in proj, True)
    check("...last of the phases, after Process Info.plist has run",
          proj.index("5185AFF23021B991002D7EF2 /* Resources */,")
          < proj.index("5100AD02000000000000AD02 /* Stamp the commit */,"), True)
    check("...never into the plist in the tree",
          "$TARGET_BUILD_DIR/$INFOPLIST_PATH" in proj, True)
    check("...with a mark for a tree that has edits the commit does not name",
          "git status --porcelain" in proj, True)

    # ...and the logs, off the device without a cable. The log of a failing run
    # is the whole of the evidence and it has been reachable only through
    # devicectl, so a phone that cannot be plugged in is a phone whose failure
    # cannot be looked at at all.
    # A UIKit share sheet rather than ShareLink, which did nothing on an iPad
    # on iOS 16; see check_what_a_testflight_build_carries.
    check("...beside a way to send the logs", "LogShareButton(urls:" in body, True)
    check("...every run that is kept, not just the live one",
          "Ios32Runtime.logPaths()" in src, True)
    runtime = read_source("core/host/guest_runtime.mm")
    paths = runtime[runtime.index("+ (NSArray<NSString*>*)logPaths {"):]
    paths = paths[:paths.index("\n}\n")]
    check("...the live one first and the history behind it",
          paths.index("logFilePath()") < paths.index('@"ios32.%d.log"'), True)
    check("...named the way redirectLogToFile numbers them",
          '@"ios32.%d.log"' in paths and "n <= 8" in paths, True)
    check("...and only the ones that are there",
          paths.count("fileExistsAtPath:") , 2)

    # The row's name is in the catalog. A missing key falls back to the English
    # it is spelled as, which reads as a working translation and is not one.
    words = catalog_words()
    check("...and 'Build' is translated", words.get("Build"), "ビルド")
    # And no footer: the line said what the row says by itself, and that the
    # logs of the runs before this one are sent too. Section and rows alone,
    # and the two sentences gone from the catalog with it.
    check("...with no footer under the two rows, and neither of its sentences left in the catalog",
          ("footer" in body, [w for w in words.values() if w and w.startswith(("この端末に入っているビルド", "ログは今の実行と"))]),
          (False, []))


@tier("anywhere")
def check_a_mod_directory_is_made_from_the_menu() -> None:
    """The long-press menu makes mods/<id>, and greys the button once it is there.

    A launch no longer makes it, so this is the one place it comes from. The
    model keeps which apps have one and reads it again with the catalog, since
    a person can make or delete one in the Files app while the launcher is up.
    """
    print("\na mod directory is made from the menu")
    view = read_source("ios32/LauncherView.swift")
    i = view.index("private func menu(for app: Ios32AppEntry) -> some View {")
    menu = view[i:view.index("\n    }\n", i)]
    check("the menu offers it, greyed once the directory is there",
          ('Button { model.makeModDirectory(for: app) } label: {' in menu,
           'Label("Create mod folder", systemImage: "folder.badge.plus")' in menu,
           ".disabled(model.hasModDirectory(app))" in menu),
          (True, True, True))
    model = read_source("ios32/LauncherModel.swift")
    i = model.index("    func refresh() {")
    refresh = model[i:model.index("\n    }\n", i)]
    check("...the model reads which apps have one with the catalog",
          ("let modded = Self.modDirectories(of: apps)" in refresh,
           "Ios32Runtime.hasModDirectory(for: $0)" in model),
          (True, True))
    i = model.index("    func makeModDirectory(for app: Ios32AppEntry) {")
    make = model[i:model.index("\n    }\n", i)]
    check("...and making one greys the button at once",
          ("Ios32Runtime.makeModDirectory(for: app, error: &error)" in make,
           "modDirectories.insert(app.identifier)" in make),
          (True, True))
    words = catalog_words()
    check("...and its words are translated", [words.get(k) for k in ("Create mod folder", "Could not create the mod folder")],
          ["modディレクトリを作成", "modディレクトリを作成できませんでした"])


# The catalogs of the launcher's words, and the Swift each is the words of: the
# launcher's, those only a build with the JIT has, for the files only such a build
# compiles (each whole under `#if IOS32_JIT`), and the add-on's own page's.
_CATALOGS = ("ios32/Localizable.xcstrings", "ios32/JIT.xcstrings", "tweak/settings/Addon.xcstrings")


def catalog_words(name: str = _CATALOGS[0]) -> dict[str, str | None]:
    """Each key of a catalog, which is its English, and the Japanese of it."""
    import json
    return {k: v.get("localizations", {}).get("ja", {}).get("stringUnit", {}).get("value")
            for k, v in json.loads((ROOT / name).read_text())["strings"].items()}


@tier("anywhere")
def check_english_is_the_base_language() -> None:
    """What a phone set to neither Japanese nor English gets, and what a word is written as.

    A system in a third language falls back to the app's development region,
    and that used to be ja, which put a Korean phone's launcher in Japanese
    while the app names beside it were coming out right (measured with
    `-AppleLanguages "(ko-KR)"`). English is the conventional last resort for
    an app that speaks two languages and this is not one of them.

    The words are written in English too: a key of a catalog is the English
    itself, and what the catalog holds is the Japanese of it. They were the
    other way round, so a line that had missed the catalog was a Japanese
    sentence in front of everybody.

    The region is the project's developmentRegion, which Xcode writes into the
    Info.plist it generates; a CFBundleDevelopmentRegion of the file's own
    could disagree with it.
    """
    print("\nEnglish is the base language")
    import json
    check("the bundle does not pin a development region of its own",
          "CFBundleDevelopmentRegion" in launcher_info(), False)
    pbx = (ROOT / "ios32.xcodeproj/project.pbxproj").read_text()
    check("...and the project says English, which is what the bundle gets",
          "developmentRegion = en;" in pbx
          and "developmentRegion = ja;" not in pbx, True)
    japanese = re.compile(r"[\u3040-\u30ff\u3400-\u9fff]")
    catalogs = {name: json.loads((ROOT / name).read_text()) for name in (*_CATALOGS, "ios32/InfoPlist.xcstrings")}
    check("every catalog is written in English, and says so",
          ({name: c["sourceLanguage"] for name, c in catalogs.items() if c["sourceLanguage"] != "en"},
           [k for c in catalogs.values() for k in c["strings"] if japanese.search(k)]), ({}, []))
    check("...a key being its own English, and Japanese the one language it is put into",
          sorted({lang for name in _CATALOGS for v in catalogs[name]["strings"].values()
                  for lang in v.get("localizations", {})}), ["ja"])
    # An .app's name is one of these, and without a value a catalog gives the key for it.
    check("...but for the Info.plist's, whose keys are not words",
          [k for k, v in catalogs["ios32/InfoPlist.xcstrings"]["strings"].items()
           if k.startswith(("NS", "CF")) and not v["localizations"].get("en", {}).get("stringUnit", {}).get("value")], [])


# Names, which are the same in both languages, and a number with its unit.
_THE_SAME_IN_BOTH = {"OK", "libxml2", "%@ ms", "Purple Addon"}

# What SwiftUI looks up by itself where it is given a literal.
_LOOKED_UP_BY_SWIFTUI = (r"\b(?:Text|Button|Label|Toggle|Picker|Section|Link|LabeledContent|navigationTitle|launcherTitle"
                         r"|alert|confirmationDialog)\(\s*$")


def _words_shown(source: str) -> tuple[list[str], list[str]]:
    """The strings of some Swift that are looked up in a catalog, each run of literals joined as the
    compiler joins it, with %@ for what is put into it; and those that read as words shown to somebody
    and are looked up nowhere."""
    code = re.sub(r"(?m)^\s*//.*$", "", source)
    literal = r'"(?:[^"\\\n]|\\.)*"'
    looked_up, forgotten = [], []
    for m in re.finditer(rf"{literal}(?:\s*\+\s*{literal})*", code):
        said = "".join(p[1:-1] for p in re.findall(literal, m[0])).replace('\\"', '"')
        before, after = code[max(0, m.start() - 200):m.start()], code[m.end():m.end() + 40]
        kept = re.search(r"\blet (\w+)(?:: String)? =\s*$", before)
        if (re.match(r"\)?\.(?:localised|ofTheAddOn)", after) or re.search(_LOOKED_UP_BY_SWIFTUI, before)
                or kept and re.search(rf"\b{kept[1]}\.localised", code)):
            looked_up.append(re.sub(r"\\\((?:[^()]|\([^()]*\))*\)", "%@", said))
        # A title or a message is somebody's to read, wherever it is on its way to.
        elif re.search(r"\b(?:title|message|said|words)(?::| =)\s*\(?$", before) and re.match(r"[.A-Z][a-z]", said):
            forgotten.append(said)
    return looked_up, forgotten


@tier("anywhere")
def check_ui_is_translated() -> None:
    """Every word the launcher and the add-on's page show, in the catalog that translates it.

    A key is its own English, so a line that never reached the catalog is not
    an error: it is English in the middle of a Japanese screen, and nothing
    says so. The build succeeds, the view renders, and the only way to find
    out is to run the app in the other language and look. It had happened
    three times before this check existed, the other way round.

    Two idioms reach a catalog and both are read here: a bare literal passed
    to a SwiftUI view, which SwiftUI looks up as a LocalizedStringKey, and an
    explicit `.localised`, of a literal or of a `let` that is one. And a title
    or a message that is neither is a word that was forgotten.
    """
    print("\nthe launcher's own words")
    japanese = re.compile(r"[\u3040-\u30ff\u3400-\u9fff]")
    launcher, jit, addon = (catalog_words(name) for name in _CATALOGS)
    shown, missing, forgotten, written = 0, [], [], []
    for path in [*sorted((ROOT / "ios32").glob("*.swift")), ROOT / "tweak/settings/PurpleAddonSettings.swift"]:
        source = path.read_text()
        words = {k.replace("%lld", "%@"): v for k, v in
                 {**launcher, **(jit if source.startswith("#if IOS32_JIT\n") else {}),
                  **(addon if path.parent.name == "settings" else {})}.items()}
        looked_up, unasked = _words_shown(source)
        shown += len(looked_up)
        missing += [(path.name, w[:60]) for w in looked_up if not words.get(w) and w not in _THE_SAME_IN_BOTH]
        forgotten += [(path.name, w[:60]) for w in unasked if w not in _THE_SAME_IN_BOTH]
        # GuestCrawler's patterns match the words of a guest's own interface.
        written += [(path.name, w[:60]) for w in re.findall(r'"((?:[^"\\\n]|\\.)*)"', re.sub(r"(?m)^\s*//.*$", "", source))
                    if japanese.search(w) and path.name != "GuestCrawler.swift"]
    check("each word the launcher shows is a key of the catalog, and has its Japanese there",
          (shown > 120, missing), (True, []))
    check("...no title or message goes to somebody without being looked up", forgotten, [])
    check("...and no Japanese is written in the Swift", written, [])


def _sources_said(paths: list) -> str:
    """The string literals of some sources, each run of them joined as the compiler joins it: Swift's
    `"a" + "b"` and Objective-C's and C's `"a" "b"`, line comments of either left out."""
    said: list[str] = []
    piece = re.compile(r'"((?:[^"\\\n]|\\.)*)"')
    run = re.compile(r'@?"((?:[^"\\\n]|\\.)*)"(?:\s*\+?\s*"((?:[^"\\\n]|\\.)*)")*')
    for path in paths:
        text = "\n".join(line if not line.lstrip().startswith("//") else "" for line in
                         path.read_text(errors="replace").splitlines())
        for m in run.finditer(text):
            said.append("".join(piece.findall(m.group(0))))
    return "\x00".join(said)


@tier("anywhere")
def check_every_catalog_key_is_said_by_the_code() -> None:
    """Every key of the launcher's catalogs is a string its code says, so the catalog holds no sentence nobody is shown.

    check_ui_is_translated asks the one way round: each Japanese string the
    launcher shows is a key. This is the other. A sentence reworded in the code
    and not in the catalog leaves its old key behind, translated and shown to
    nobody -- eight had built up, among them four explanations of the audio
    and screen settings in words the settings no longer use, and two reasons
    the runtime gave before it was reworded, which left the sentence it does
    give untranslated.

    What the code says is read from the launcher's Swift, the Objective-C++
    of the bridge and the runtime, and the Rust of the converter, whose
    reasons the launcher translates; each run of literals is joined as the
    compiler joins it. A key with a format in it (%@, %d, %lld, %1$@) is
    said where each piece between the formats is said, interpolation in the
    Swift being where the format stands. And the licence screen's list has
    words of its own to translate, a licence no SPDX expression names, which
    licenses/licenses.toml says (`license_name`) and a build puts in the list.
    """
    print("\nevery catalog key is said by the code")
    import json as _json
    import tomllib as _tomllib
    paths = sorted((ROOT / "ios32").glob("*.swift")) + sorted((ROOT / "core").rglob("*.mm")) \
        + sorted((ROOT / "rust/crates").rglob("*.rs"))
    listed = _tomllib.loads((ROOT / "licenses/licenses.toml").read_text())["component"]
    said = "\x00".join([_sources_said(paths)] + [c["license_name"] for c in listed if "license_name" in c])
    unsaid = []
    for catalog in ("ios32/Localizable.xcstrings", "ios32/JIT.xcstrings"):
        for key in _json.loads((ROOT / catalog).read_text())["strings"]:
            pieces = [p for p in re.split(r"%(?:\d\$)?(?:@|d|lld)", key) if p.strip()]
            if not all(p in said for p in pieces or [key]):
                unsaid.append(f"{catalog.split('/')[-1]}: {key[:50]}")
    for k in unsaid:
        print(f"  \033[31msaid nowhere\033[0m  {k}")
    check("each key is a string the code says, whole or piece by piece around its formats",
          (len(paths) > 100, unsaid), (True, []))


@tier("anywhere")
def check_every_reason_the_runtime_gives_is_translated() -> None:
    """Each reason the runtime gives the launcher in words of its own is a key of the catalog in both languages, and the launcher shows it through the catalog.

    The runtime says why it would not convert, launch, delete or make a mod
    directory in a short English sentence -- `*error = @"..."`, or the words
    a completion is handed with NO -- and the launcher looks the sentence up
    before it shows it, so that a Japanese phone reads it in Japanese. One
    reworded in the runtime and not in the catalog is English in the middle
    of a Japanese alert, and nothing fails: that is what "another app here
    already has this bundle identifier" was, after the catalog's key had
    been an older wording of it. And the mod directory's alert showed its
    reason as it came, so "the app has no bundle identifier" was English on
    every phone.

    Read here from the runtime's sources: every literal of such an
    assignment or completion, the arms of a ?: among them. Then the
    launcher's four sites that show one: the build's detail, the launch's
    error, the deletion's and the mod directory's.
    """
    print("\nevery reason the runtime gives is translated")
    catalog = catalog_words()
    files = sorted((ROOT / "core/host/guest_runtime").glob("*.mm")) + [ROOT / "core/host/guest_runtime.mm"]
    reasons: dict[str, list[str]] = {}
    for path in files:
        text = "\n".join("" if line.lstrip().startswith("//") else line
                         for line in path.read_text().splitlines())
        for m in re.finditer(r"(?:\*error\s*=|completion\(NO,\s*\w+,)\s*([^;]*?);", text):
            for said in re.findall(r'@"((?:[^"\\]|\\.)*)"', m.group(1)):
                reasons.setdefault(said, []).append(f"{path.name}:{text[:m.start()].count(chr(10)) + 1}")

    unanswered = {r: where for r, where in sorted(reasons.items()) if not catalog.get(r)}
    for r, where in unanswered.items():
        print(f"  \033[31mnot in the catalog\033[0m  {r} ({', '.join(where)})")
    check("the runtime gives reasons in words of its own, and each is a key with its Japanese",
          (len(reasons) >= 10, unanswered), (True, {}))
    check("...the shadowed app's, the one that was missing, among them",
          catalog.get("another app here already has this bundle identifier"),
          "同じバンドル ID のアプリがすでに一覧にあります")
    model = read_source("ios32/LauncherModel.swift")
    check("...and the launcher looks each up before it shows it: the build's detail, the launch's error, the "
          "deletion's and the mod directory's",
          ("return [said, detail?.localised].compactMap { $0 }" in model,
           "message: (error as String?)?.localised\n" in model,
           'message = LauncherMessage(title: "Could not delete".localised,\n'
           "                                      message: (error as String?)?.localised ?? \"\")" in model,
           'message = LauncherMessage(title: "Could not create the mod folder".localised,\n'
           "                                      message: (error as String?)?.localised ?? \"\")" in model),
          (True, True, True, True))


@tier("anywhere")
def check_the_bridges_own_words_come_from_the_catalog() -> None:
    """What the bridge says to a person in the launcher's own voice is a key of the launcher's catalog, looked up in the host's bundle.

    The Game Center notice and the music library's were spelt out in the
    bridge, in one language, on every phone. A string of core/ that somebody
    reads is a key looked up in the host's bundle (hostWords), or a stage of
    the launch, which the launcher looks up as it shows it
    (`stage.localised`), and either way the catalog has the Japanese of it.
    What an alert is made of is asked for besides, so that one with words of
    its own does not go up without them. The probes are not read: the suite
    runs them and nobody is shown them.
    """
    print("\nthe bridge's own words come from the catalog")
    catalog = catalog_words()
    literal = r'@"(?:[^"\\\n]|\\.)*"(?:\s*"(?:[^"\\\n]|\\.)*")*'
    found: list[tuple[str, str]] = []
    bare: list[str] = []
    written: list[str] = []
    for path in sorted((ROOT / "core").rglob("*.mm")):
        if path.name.endswith("_probe.mm"):
            continue
        text = "\n".join(line if not line.lstrip().startswith("//") else ""
                         for line in path.read_text(errors="replace").splitlines())
        for m in re.finditer(rf"\b(?:hostWords|stage)\(\s*({literal})", text):
            found.append((path.name, "".join(re.findall(r'"((?:[^"\\\n]|\\.)*)"', m[1]))))
        bare += [f"{path.name}: {m[1][:60]}" for m in re.finditer(
            rf"\b(?:alertControllerWithTitle|message|actionWithTitle):\s*({literal})", text)
            if re.search(r"[A-Za-z]{2}", m[1])]
        written += [f"{path.name}: {m[0][:60]}" for m in re.finditer(literal, text)
                    if re.search(r"[\u3040-\u30ff\u3400-\u9fff]", m[0])]
    check("each is a key of the catalog, with its Japanese",
          (len(found) >= 12, [w for w in found if not catalog.get(w[1]) and w[1] != "OK"]), (True, []))
    check("...the two notices among them",
          [w for w in ("Game Center is not available", "The music library is not available")
           if w not in {said for _, said in found}], [])
    check("...and no alert is made of words that are not looked up, nor is any Japanese written there",
          (bare, written), ([], []))


@tier("anywhere")
def check_a_missing_version_or_architecture_is_a_dash() -> None:
    """The long-press menu's version and architecture lines say `-` for what is not known, in the line they have when it is.

    An app that names no version, and one that has not been converted yet,
    had a sentence of their own in each place. They are the same line with a
    dash now, `Version: -` and `Architecture: -`, asked for so the rows keep
    one shape; and the two sentences are gone from the catalog.
    """
    print("\na missing version or architecture is a dash")
    view = read_source("ios32/LauncherView.swift")
    catalog = catalog_words()
    version = view[view.index("private func versionLine(for app: Ios32AppEntry) -> String {"):]
    version = version[:version.index("\n    }\n")]
    arch = view[view.index("private func archLine(for app: Ios32AppEntry) -> String {"):]
    arch = arch[:arch.index("\n    }\n")]
    check("each line is its label, a colon and the value, or a dash where there is none",
          ('return "Version: %@".localised("-")' in version, 'return "Version: %@".localised(version)' in version,
           'return "Architecture: %@".localised("-")' in arch, 'return "Architecture: %@".localised(arch)' in arch),
          (True, True, True, True))
    check("...in Japanese as in English, and the two sentences are gone",
          (catalog.get("Version: %@"), catalog.get("Architecture: %@"),
           [w for w in ("バージョンの記載がありません", "アーキテクチャは変換すると分かります", "バージョン %@",
                        "アーキテクチャ %@") if w in catalog.values()]),
          ("バージョン: %@", "アーキテクチャ: %@", []))


@tier("anywhere")
def check_app_grid() -> None:
    """The screen of icons, and what about it was decided rather than drawn.

    None of these is the layout restated. Each is a rule that a later edit
    would break without the screen looking wrong on the phone it was edited on:

      * the tap target is the icon and nothing else, which is the home
        screen's own rule. The name is drawn by the Tile, outside the Button,
        because a two-character title and a thirty-character one inside it
        would be two different sizes of thing to aim at.
      * one line of name, and an ellipsis where it will not fit. A grid whose
        cells are different heights is not a grid, and wrapping is what makes
        them different.
      * four across a phone held upright, and the floor is what delivers it.
        The division gives four on an iPhone 17 Pro and three on an SE, so the
        rule that a home screen is four wide lives in the max() rather than in
        the number beside it. Each style keeps that floor: see HomeLook.
      * in the modern style the icon is 64 points and the cell is 90, which is
        what SpringBoard measures at rather than what an icon asset is
        specified at. The classic style's numbers are check_home_styles'.
      * an app being converted says which stage it is in where its name goes,
        the way a home screen says "Installing…" under one still arriving.
        The words are the launch card's six stages in a short form, because
        the card's are sentences written for the width of the screen.
      * the ＋ is under Edit, in the bar's trailing corner while the screen is
        being edited and nowhere the rest of the time, read off the one edit
        mode EditButton writes.
      * an app tapped on the grid grows out of its own icon and shrinks back
        into it, which is what a home screen does with an icon and what a
        sideways push plainly is not. It needs a rectangle to grow from, so
        the tile measures itself; an app with none -- one the harness starts
        -- keeps the push.
      * the screen is titled after itself rather than after the launcher.
      * the grid is the one screen. The list beside it went, with the button
        that switched between the two, its stored choice and the views only
        it drew: what it said beyond a name, the long press says too.
    """
    print("\nthe screen of icons")
    view = read_source("ios32/LauncherView.swift")
    model = read_source("ios32/LauncherModel.swift")
    check("an icon is the whole of what a tile answers",
          "Tile(name: conversion?.stage.brief ?? app.title) {" in view
          and "Button(action: tapped) {" in view
          and "AppIcon(path: AppArtwork.best(for: app), side: look.icon," in view,
          True)
    check("...and a name that will not fit loses its end rather than wrapping",
          ".lineLimit(1)" in view and ".truncationMode(truncation)" in view, True)
    styles = read_source("ios32/HomeStyle.swift")
    check("...four across a phone, however narrow the phone, in either style",
          styles.count("columns = known ? max(4, Int((width - 2 * margin) / cell)) : 4"),
          2)
    # At the size SpringBoard draws one, which was measured rather than taken
    # from the 60x60 an icon *asset* has been specified at since 2013: a home
    # screen screenshot on the simulator, iPhone 17e on iOS 26.5, puts the
    # opaque square of an icon at 192 pixels at 3x -- 64 points -- with the
    # four column centres 90 points apart. The report was that the grid's icons
    # are smaller than the home screen's; they were, by those four points.
    modern = styles[styles.index("case .modern:\n            // Measured"):]
    modern = modern[:modern.index("columns =")]
    check("...at the size and pitch a modern home screen actually uses",
          "icon = 64" in modern and "cell = 90" in modern, True)
    # And while an app is being converted the label under it says which stage
    # it is in, the way a home screen says "Installing…" under an app that
    # is still arriving. The list's own wording is a sentence written for a
    # full-width row; under an icon there is one line across about ninety
    # points, so the same six stages have a short form. Nothing is merged --
    # which stage it is in is the thing being watched.
    check("...and a tile being converted says so where its name goes",
          "var brief: String {" in model
          and 'case .disassembling: return "Disassembling...".localised' in model
          and 'case .lowering: return "Converting...".localised' in model
          and 'case .lowering: return "Converting".localised' in model, True)
    # And a stage that is still happening ends in "...", the way the home
    # screen writes "Installing…". Done does not: it is not still
    # happening, and a label that said so would be saying two things.
    check("...and a stage still happening trails off, while Done does not",
          len(re.findall(r'case \.\w+: return "[^"]*[^".]\.\.\."\.localised\n', model)) == 5
          and 'case .done: return "Done".localised\n' in model, True)
    # The plus is a toolbar item that is there only while the screen is being
    # edited, and there is only one of it, so it cannot also be sitting in the
    # bar the rest of the time.
    apps = view[view.index("    private var apps: some View {"):]
    apps = apps[:apps.index("\n    }\n")]
    check("...the ＋ is shown only while the screen is being edited",
          ('Label("Add", systemImage: "plus")' in apps, view.count('systemImage: "plus"'),
           apps.index("                if editMode.isEditing {\n                    LauncherBarItem(controls: "
                      "GuestChromeWindow.shared.controls, placement: .navigationBarTrailing) {")
           < apps.index('Label("Add", systemImage: "plus")'),
           ".disabled(model.installing != nil || model.converting != nil)" in apps),
          (True, 1, True, True))
    # The zoom, in the three places one animation written in two halves can
    # disagree with itself. The rectangle is one rectangle -- the tile measures
    # its icon in the window, the model keeps it, and both the SwiftUI backdrop
    # and the guest's own windows are given that same number -- and a launch
    # with none is the push the list has always had.
    chrome = read_source("ios32/GuestChrome.swift")
    check("...an icon hands over the rectangle its app grows out of",
          "key: IconFrame.self" in view
          and "measured: { model.noteIcon(app, at: $0) }" in view
          and "func noteIcon(_ app: Ios32AppEntry, at frame: CGRect)" in model, True)
    check("...and an app with no icon laid out keeps the push",
          "self.openedFrom = self.iconFrames[app.directory]" in model
          and "return .move(edge: .trailing)" in view, True)
    check("...and both halves of it are told the same rectangle",
          "GuestTransition.push(from: from)" in model
          and "GuestTransition.pop(to: to)" in model
          and "backdrop(model.openedFrom," in view
          and "static func push(from icon: CGRect?" in chrome
          and "static func pop(to icon: CGRect?" in chrome, True)
    # A standalone app is opened by the system, with the system's animation, and
    # has no list for its app to come in over.
    push = chrome[chrome.index("static func push(from icon: CGRect?"):]
    push = push[:push.index("static func pop(to icon: CGRect?")]
    app = read_source("ios32/Ios32App.swift")
    check("...and a standalone app waits for no animation, unless there is a turn for it to cover",
          (push.index("func arrive() {")
           < push.index("if Ios32Runtime.isStandalone(), !HostOrientation.isTurning { return arrive() }")
           < push.index("away(windows, icon)") < push.index("} completion: { _ in arrive() }"),
           "completion()" in push[push.index("func arrive() {"):push.index("if Ios32Runtime.isStandalone()")],
           "return !Ios32AppDelegate.allowed.contains(" in app[app.index("static var isTurning: Bool {"):]),
          (True, True, True))
    look = model[model.index("func lookForEnabler() {"):]
    look = look[:look.index("\n    }\n")]
    check("...nor asks for the app that enables the JIT, which it has no page to lead to",
          0 < look.find("guard !Ios32Runtime.isStandalone() else { return }") < look.index("UIApplication.shared.canOpenURL"),
          True)
    # The screen says what the tab under it says, out of the tab's own catalog
    # entry, and the rows have stopped saying it a second time in smaller
    # letters an inch below.
    check("...the screen is named after itself",
          '.launcherTitle("Apps")' in view
          and '.tabItem { Label("Apps"' in view
          and 'Text("Apps")' not in view, True)
    # And the list is gone, with everything only it had: the layout and its
    # stored choice, the button in the corner that swapped the two, the rows,
    # their swipes and their words.
    catalog = catalog_words()
    swift = "".join(re.sub(r"//[^\n]*", "", p.read_text()) for p in sorted((ROOT / "ios32").glob("*.swift")))
    check("the grid is the one screen: no list, no layout to choose, no button to swap them",
          ([w for w in ("AppsLayout", "appList", "layoutKey", "setting.appsLayout", "choose(layout:",
                        "CornerControl", "LaunchRow", "AppRow", "InstallRow", "NewLabel",
                        ".swipeActions(", ".onDelete", "switch model.layout", "layout.other") if w in swift],
           [w for w in ("グリッド表示", "リスト表示", "別のアプリと ID が同じです", "取り込んでいます")
            if w in catalog.values()]),
          ([], []))


@tier("anywhere")
def check_an_icon_answers_the_touch() -> None:
    """The dim under a finger on the grid, and where it is allowed to come from.

    An icon used to do nothing at all until what it started arrived: most of a
    second for a launch, longer for a conversion, and for that whole time a
    press that landed and a press that missed looked exactly alike. A home
    screen answers the touch first, and the report was the plain form of that
    -- the grid does not react to the tap.

    What is pinned is not that a dim exists but what it is made of:

      * the Button's own press. `isPressed` is true the moment the finger
        lands, false again when the finger leaves the icon or the touch is
        cancelled -- which is what a scroll begun on an icon is -- and it is
        set by the recogniser that also decides the tap, so the dim cannot
        claim a press the launch disagrees with. Anything with a
        minimumDuration would be a delay before the icon reacted, and a
        DragGesture beside the Button would go on tracking after the finger
        had left the icon and would argue with the scroll for the touch.
      * a style on that same Button, so the tap is the tap it always was.
        Nothing was laid in front of the icon to watch the touch, which is
        what would have taken the corner badge's own press with it.
      * and the icon alone. The name is drawn by the Tile, outside the Button,
        which is what makes that true without saying it anywhere -- so a dim
        written into the Tile instead would be a dimmed name as well, and
        SpringBoard has never dimmed the name.
      * an icon that answers nothing does not dim, which is the rule the
        shadowed copy is already drawn by: something that cannot be tapped
        should not look like it can. Under Edit a tap on an icon is refused,
        and so is a press.
    """
    print("\nan icon under a finger")
    view = read_source("ios32/LauncherView.swift")
    style = view[view.index("private struct IconPress"):]
    style = style[:style.index("\n}\n")]
    check("an icon dims while a finger is on it",
          "private struct IconPress: ButtonStyle" in style
          and "configuration.isPressed" in style
          and ".buttonStyle(IconPress(side: look.icon, responds: responds, look: look))"
          in view, True)
    # And the one placement that silently undoes all of it. A context menu
    # attached to a button installs an interaction that takes the touch before
    # the button sees it, and the button's pressed state then never becomes
    # true: the tap still works, the icon never darkens, and nothing anywhere
    # says why. It was written on the button first and shipped to a phone
    # that way, and the report was "the colour does not change".
    #
    # Measured rather than reasoned about: with the menu on the button the
    # icon's brightness does not move for the length of a nine-hundred-
    # millisecond press; one level out it drops for as long as the finger is
    # down. So the menu goes on the Tile, which takes the name into the long
    # press as well -- what the home screen does anyway, and it is the *tap*
    # that is the icon's alone.
    tile = view[view.index("        Tile(name: conversion?.stage.brief"):]
    tile = tile[:tile.index("\n    }\n")]
    button = tile[:tile.index(".contextMenu")]
    check("...and the context menu is not on the button, which would end it",
          ".contextMenu" in tile and "Button(action: tapped)" in button
          and ".buttonStyle(IconPress" in button, True)
    check("...it is outside the closure the button is in",
          tile.index("        }\n") < tile.index(".contextMenu"), True)
    # And the beat between the finger landing and the dim, which is the scroll
    # view holding the touch back so that a drag which becomes a scroll never
    # lights anything up. The home screen does not wait: it dims on contact and
    # takes the dim back when the finger travels. There is no SwiftUI spelling
    # for it and the appearance proxy is the whole process -- a guest's own
    # scroll views included, which are none of the launcher's business -- so it
    # is turned off on this one scroll view by walking up to it.
    relax = view[view.index("private struct UnhurriedTouches"):]
    relax = relax[:relax.index("\n}\n")]
    check("the grid's scroll view is told not to hold touches back",
          "delaysContentTouches = false" in relax, True)
    check("...that one and not every scroll view in the process",
          [ln for ln in view.splitlines()
           if "UIScrollView.appearance(" in ln and not ln.lstrip().startswith("//")
           and not ln.lstrip().startswith("///")], [])
    # Written the wrong way round first: at the moment SwiftUI updates a
    # representable the view it made is not where it will end up, the walk
    # reaches two or three views and stops, and nothing says so.
    check("...found on the turn after the update, when the layout has settled",
          "DispatchQueue.main.async { relax(from: view) }" in relax, True)
    check("...and it says so when it finds nothing, because a silent no-op "
          "is what shipped",
          "beat late" in relax, True)
    # Inside the scroll view's content, because a background is a sibling and
    # what is being looked for has to be an ancestor.
    grid = view[view.index("            ScrollView {"):]
    grid = grid[:grid.index("\n        }\n")]
    check("...from inside the scroll view's own content", "UnhurriedTouches()" in grid, True)
    check("...from the press itself, and not from anything timed",
          "minimumDuration" not in style
          and "DragGesture" not in style
          and ".delay(" not in style, True)
    # The style dims what the Button was given to draw, which is the icon and
    # the two things drawn on it -- and the tap is untouched: one Button, the
    # same action, and the badge that removes an app still overlaid outside it
    # with a press of its own.
    check("...over the icon the Button already had",
          "configuration.label" in style
          and view.count("Button(action: tapped) {") == 1
          and "guard !editing, app.state != .shadowed else { return }\n        launch()"
          in view
          and ".overlay(alignment: .topLeading) { remove }" in view, True)
    # And not over the name, which is outside the Button in the first place:
    # the Tile draws it, and the Tile knows nothing about any of this.
    tile = view[view.index("private struct Tile<Icon: View>"):]
    tile = tile[:tile.index("\n}\n")]
    check("...and never over the name under it",
          "isPressed" not in tile and "IconPress" not in tile
          and "opacity" not in tile, True)
    check("...and not at all where a tap would be refused",
          "!editing && app.state != .shadowed" in view
          and "configuration.isPressed && responds" in style, True)


@tier("anywhere")
def check_home_styles() -> None:
    """The grid is drawn after a home screen, and which one is a choice.

    The apps here were made for the screen of iPhone OS 3 to iOS 6, and their
    artwork was drawn to be cut by its small circular corner and given its
    gloss. In a modern squircle with no shine the same picture reads as a copy.
    So the grid is drawn after that screen -- an iPhone 4 on iOS 5 -- and the
    iOS 26 style it was drawn after first is kept as a second case, because
    iOS 7's style is a third one wanted later. What is pinned:

      * the styles are cases of one enum with numbers, and the classic one is
        what a person gets. Stored by number, so a case keeps its number.
      * classic is the iPhone 4's own geometry scaled to the width: a 57-point
        icon on a 76-point pitch, 8 at each side, rows 88 apart, a 10-point
        circular corner. Scaled up to a large phone and no further, so a tablet
        gets more icons rather than bigger ones.
      * the gloss is drawn by the launcher, as SpringBoard drew it, and left
        off an app that said UIPrerenderedIcon in either place iOS read it.
      * modern keeps the numbers it was measured at: 64 on 90, continuous.
      * every part of a tile asks the same look: the icon, the press, the ring
        and the badges. One corner, one size.
      * where nobody set a look, the environment answers the modern style,
        which nothing draws with now that the list's rows are gone.
    """
    print("\nthe home screen the grid is drawn after")
    styles = read_source("ios32/HomeStyle.swift")
    view = launcher_view()
    model = launcher_model()
    check("the styles are cases of one enum, classic and modern, by number",
          ("enum HomeStyle: Int, CaseIterable, Identifiable {" in styles,
           "case classic = 0" in styles, "case modern = 1" in styles,
           "static let standard: HomeStyle = .classic" in styles), (True,) * 4)
    check("...stored and loaded like the layout, and left alone by a reset",
          ('homeStyle = Self.saved(Self.homeStyleKey, or: HomeStyle.standard)' in model,
           'private static let homeStyleKey = "setting.homeStyle"' in model,
           "homeStyle" not in model[model.index("func resetSettings()"):
                                    model.index("var settingsAreDefault")]),
          (True, True, True))
    classic = styles[styles.index("case .classic:\n            // The iPhone 4"):]
    classic = classic[:classic.index("case .modern:")]
    check("classic is the iPhone 4's geometry, scaled to the width",
          ("icon = 57 * scale" in classic, "cell = 76 * scale" in classic,
           "margin = 8 * scale" in classic,
           "labelGap = 3.5 * scale" in classic and "rowSpacing = 14.5 * scale" in classic),
          (True, True, True, True))
    check("...up to a large phone and no further",
          "min(max(width, 320), 440) / 320" in classic, True)
    check("...cut by a circular corner of 10 on 57, where modern is continuous",
          ("case .classic: return side * 10 / 57" in styles,
           "case .modern: return side * 0.225" in styles,
           "style == .classic ? .circular : .continuous" in styles), (True,) * 3)
    check("...and the gloss on top, unless the app drew its own",
          ("gloss: !AppArtwork.prerendered(for: app)" in view,
           "if gloss && look.glosses { ClassicGloss(side: side) }" in view,
           'said(info?["UIPrerenderedIcon"]) || said(primary?["UIPrerenderedIcon"])' in view),
          (True, True, True))
    check("every part of a tile asks the same look",
          (".environment(\\.homeLook, look)" in view,
           "look.shape(side)" in view[view.index("private struct IconPress"):],
           "look.shape(side)" in view[view.index("private struct TileProgress"):],
           "NewBadge(look: look)" in view and "DeleteBadge(look: look)" in view),
          (True,) * 4)
    check("...and where nobody set one, the modern style, which no rows are drawn with any more",
          ("static let defaultValue = HomeLook.fallback" in styles,
           "static let fallback = HomeLook(style: .modern, width: 0)" in styles,
           "HomeLook.rows" in styles), (True, True, False))
    check("classic icons shake under Edit, and modern ones do not",
          ("private var shaking: Bool { editing && look.jiggles }" in view,
           "var jiggles: Bool { style == .classic }" in styles), (True, True))


@tier("anywhere")
def check_a_tile_is_measured_and_lifted_whole() -> None:
    """A classic tile has the iPhone 4's numbers, and a long press lifts all of it.

    Three things were reported on the grid, and each is pinned here:

      * the New badge looked too big. Measured off a screenshot of an iPhone 4
        on iOS 5, the red badge beside a 57-point icon is 22.5 points across
        with its rim, the rim 1.75, its centre 3.9 in from the icon's top and
        right edges. The first drawing was 23.9 with a rim of 2.2. So the
        badge is drawn in those points, the rim inside the circle so that the
        diameter is the whole badge.
      * the name sat too close to the icon. On the same screenshot the
        capitals start 6 points under the icon; a 2-point gap put them 4.4
        under. The gap is 3.5 now, and the air under the name gave up what
        the gap took, so a row is still 88 -- the icon, the gap, a 13-point
        line of name and the air.
      * a long press cut the top off the badge. The menu lifts the tile's
        frame and cuts its preview to it, and the badges hang above the
        icon's top edge, where the tile starts. The frame the menu is given
        reaches as high as a badge, and the same is taken off outside it so
        the grid does not move. The reach covers the farther of the two
        badges, rim and shadow included.
    """
    print("\na classic tile is measured, and a long press lifts all of it")
    import re
    styles = read_source("ios32/HomeStyle.swift")
    view = read_source("ios32/LauncherView.swift")
    badge = styles[styles.index("struct NewBadge: View {"):]
    badge = badge[badge.index("case .classic:"):badge.index("case .modern:")]
    check("the New badge is the measured one: 22.5 across, rim 1.75, 3.9 in",
          ("let u = look.icon / 57" in badge, "let d = 22.5 * u" in badge,
           "let rim = 1.75 * u" in badge, "let inset = 3.9 * u" in badge,
           ".overlay(Circle().strokeBorder(Color.white, lineWidth: rim))" in badge,
           ".offset(x: d / 2 - inset, y: -(d / 2 - inset))" in badge,
           "look.icon * 0.38" in badge, "stroke(Color.white" in badge),
          (True,) * 6 + (False, False))
    classic = styles[styles.index("case .classic:\n            // The iPhone 4"):]
    classic = classic[:classic.index("case .modern:")]
    gap = float(re.search(r"labelGap = ([0-9.]+) \* scale", classic).group(1))
    air = float(re.search(r"rowSpacing = ([0-9.]+) \* scale", classic).group(1))
    reach = float(re.search(r"badgeReach = ([0-9.]+) \* scale", classic).group(1))
    check("the name starts 3.5 under the icon, and a row is still 88",
          (gap, 57 + gap + 13 + air), (3.5, 88.0))
    # How far each badge reaches above the icon, in points beside a 57-point
    # icon. The New badge: half of it, less the inset. The delete badge: 0.3
    # of its side out, half its centred rim, and the top of its shadow, which
    # is its radius less its drop.
    delete = styles[styles.index("struct DeleteBadge: View {"):]
    delete = delete[delete.index("case .classic:"):delete.index("case .modern:")]
    side = float(re.search(r"let d = look\.icon \* ([0-9.]+)", delete).group(1)) * 57
    out = float(re.search(r"\.offset\(x: -d \* ([0-9.]+), y: -d \* \1\)", delete).group(1))
    rim = float(re.search(r"lineWidth: max\(2, d \* ([0-9.]+)\)", delete).group(1))
    lift = re.search(r"radius: d \* ([0-9.]+), y: d \* ([0-9.]+)\)", delete)
    shadow = float(lift.group(1)) - float(lift.group(2))
    deleting = side * (out + rim / 2 + shadow)
    fresh = 22.5 / 2 - 3.9 + 22.5 * shadow
    check("...the menu's frame reaches past both badges, and the sides hold them",
          (reach >= max(deleting, fresh), round(deleting, 1), round(fresh, 1),
           (76 - 57) / 2 >= side * (out + rim / 2)),
          (True, 9.7, 7.8, True))
    menu = view[view.index("private struct AppTile<Actions: View>: View {"):]
    menu = menu[:menu.index("    /// Starts the shake, or stops it.")]
    check("...given the reach above the tile, and given it back outside",
          ("        .padding(.top, look.badgeReach)\n"
           "        .contextMenu { actions() }\n"
           "        .padding(.top, -look.badgeReach)\n" in menu,
           menu.count(".contextMenu"), "let badgeReach: CGFloat" in styles,
           "badgeReach = 8" in styles),
          (True, 1, True, True))


@tier("anywhere")
def check_a_new_app_converts_on_launch() -> None:
    """An app that has never been converted is converted by starting it.

    It used to wait behind a Convert button: an arrow on its icon, a row that said
    it had to be converted, and nothing a person could do with it until they had found
    the button. Converting is part of starting it now, the way installing was
    part of tapping an app in the App Store, and the card that says the app is
    starting says what is happening first:

      * the launch goes through one step between the transition and the boot,
        which converts an app with no image and hands the rest to the boot.
      * the card says it in two goes: "Converting …" over a bar of its
        own from empty to full, then "Starting …" over a fresh one
        for the boot. It was one bar the two shared under the starting title,
        which said the app was starting through the whole conversion.
      * a failure, or the way out pressed during the build, goes back to the
        list with the card down; the build is not boot-ed afterwards.
      * a new app is marked as new rather than as work to do: a blue badge in
        the icon's top right corner.
    """
    print("\na new app converts on the way to starting")
    view = read_source("ios32/LauncherView.swift")
    model = read_source("ios32/LauncherModel.swift")
    chrome = read_source("ios32/GuestChrome.swift")
    prepare = model[model.index("private func prepare(_ app: Ios32AppEntry"):]
    prepare = prepare[:prepare.index("\n    }\n")]
    check("the launch converts between the transition and the boot",
          ("MainActor.assumeIsolated { self.prepare(app, then: then) }" in model,
           "guard app.state == .notLowered else {\n            boot(app, then: then)" in prepare,
           "MainActor.assumeIsolated { self.boot(built, then: then) }" in prepare),
          (True, True, True))
    card = chrome[chrome.index("enum LaunchIndicatorWindow"):]
    begin = card[card.index("static func begin(_ phase: Phase)"):]
    begin = begin[:begin.index("\n    }\n")]
    catalogue = (ROOT / "ios32/Localizable.xcstrings").read_text()
    check("...under its own title and bar, and the boot under a fresh one",
          ("phase: app.state == .notLowered\n"
           "                                                   ? .converting : .starting"
           in model,
           'case .converting: return "Converting %@".localised(app)' in card,
           'case .starting: return "Starting %@".localised(app)' in card,
           '"value" : "%@ を変換しています"' in catalogue,
           "label.text = phase.title(title)" in card
           and "stage.text = phase.opening" in card,
           "titleLabel?.text = phase.title(appTitle)" in begin
           and "bar?.setProgress(0, animated: false)" in begin,
           prepare.index("LaunchIndicatorWindow.begin(.starting)")
           < prepare.index("self.boot(built, then: then)"),
           "bar?.setProgress(min(max(fraction, 0), 1), animated: false)" in card,
           "conversionShare" in model, "static var span" in card),
          (True,) * 8 + (False, False))
    check("...and goes back to the list when it fails or is stopped",
          ("guard running?.directory == app.directory else {" in prepare,
           "LaunchIndicatorWindow.hide()\n" in prepare and "stop(then: {" in prepare,
           "LaunchIndicatorWindow.hide()"
           in model[model.index("func stop(then:"):model.index("func restart(")]),
          (True, True, True))
    check("...then boots the entry with the image, so a restart does not convert again",
          "running = built" in prepare, True)
    # The builder's last report is "done", and the card used to print it:
    # Done, over an app that had not started yet. It is a conversion's
    # ending, which the card does not have -- the boot carries on from it.
    # Writing ends where done begins, so skipping it leaves the bar alone.
    image = read_source("rust/crates/ios32-core/src/image.rs")
    stages = model[model.index("enum BuildStage"):model.index("struct Conversion")]
    check("...and the card does not say Done between the two",
          ('tell_c(b"done", 1.0);' in image,
           "guard conversion.stage != .done else { return }\n"
           "            LaunchIndicatorWindow.progress(stage: conversion.stage.label,"
           in prepare,
           "case .writing: return (0.98, 1.00)" in stages,
           "case .done: return (1.00, 1.00)" in stages),
          (True,) * 4)
    # Adding an app said to press "Convert", a button that is not there any more,
    # and then that it converts when first opened. It says that it went in,
    # and nothing of the conversion, which the first start's card says.
    welcome = model[model.index("private static func welcome("):]
    welcome = welcome[:welcome.index("\n    }\n")]
    check("...and adding an app says it went in, and neither to press Convert nor when it converts",
          ('? "The %@ that was already here has been replaced. Its save data is kept.".localised(bundle)' in welcome,
           ': "%@ was added.".localised(bundle)' in welcome,
           "onver" in welcome, "Press “Convert”" in model, "「変換」を押すと" in catalogue,
           "the first time it is opened" in catalogue),
          (True, True, False, False, False, False))
    # The harness still converts ahead of the launch, so what it times is the
    # boot -- unless it is asked to start an app the way a tap does, which is
    # how this path is watched on a simulator nobody is touching.
    check("...and the autolaunch queue takes the tap's path only when asked",
          'if app.state == .notLowered,\n'
          '           ProcessInfo.processInfo.environment["IOS32_AUTOLAUNCH_AS_TAP"] == nil {'
          in model, True)
    check("a new app is tapped like any other",
          ("guard !editing, app.state != .shadowed else { return }" in view,
           'Button("Convert"' not in view, "canConvert" not in view), (True,) * 3)
    check("...and marked new in the corner where badges go",
          (".overlay(alignment: .topTrailing) { fresh }" in view,
           "arrow.down.circle.fill" not in view),
          (True, True))


@tier("anywhere")
def check_guest_screen() -> None:
    """The screen a guest gets, and the strip it does not.

    There used to be a navigation bar across the top -- back, title, frame
    counter -- and then no bar at all, with the two controls left over sitting
    in whatever letterbox band the picture happened to leave. Neither survives.
    A strip inside the safe area is kept for the launcher's own controls, and
    the guest is given the rest of the safe area and none of what is outside
    it -- unless the screen setting tells it the safe area itself, when it is
    given all of that and the way out is over its picture
    (check_the_wide_screen_is_the_safe_area).

    Seven facts, and none of them is the layout restated:

      * the strip is made rather than found. Found was the previous answer and
        it depended on the guest: one that ships a 568h launch image is told
        320x568 and leaves eighteen points above the safe area -- which cannot
        hold a forty-point control, and the control sat on the game's own back
        button.
      * two thicknesses, because what has to fit is not the same. Across the
        top it is a disc with room to be padded off the edge of the glass;
        down the trailing edge it is the disc itself, which sits hard against
        the safe area there. It used to be the counter's pill down that edge,
        sixty points so that "60 fps" fitted inside the strip as well -- and
        that was twenty points of every landscape app's picture spent on an
        instrument. The counter overhangs the strip onto the guest now.
      * the room is the safe area *less* that strip, and it is what the
        placement is measured from.
      * the picture is centred on the display wherever that still leaves it
        inside the room. The strip is at one end of the screen and nothing is
        at the other, so centring in what is left would push every guest away
        from it by half its thickness, visibly and for no reason a person
        looking at the screen could see. Two facts under that one, because a
        first version had the rule and did not deliver it: the axes are
        decided separately, and the room a picture may move within is the
        *playfield* rather than the shape it was fitted to.
      * the way out asks before it acts. There is nothing to go back to in the
        middle of a game -- leaving is stopping the app -- and the control is
        two centimetres from a picture people are playing in.
      * while it is asking, the window claims everything. The alert is
        presented into that same window, and a hit test that went on letting
        all but one rectangle through would have handed the taps meant for its
        buttons to the guest underneath. The long press's menu is drawn in it
        and claims the same thing, which is also what lets a tap beside the
        menu dismiss it instead of reaching the game.
      * the question has Restart beside Stop, and says what each does. A
        restart is a real one: the session is stopped and the same app is
        launched again, in that order, because the runtime refuses a launch
        while a session is up -- but with nothing of the list between them
        and neither the pop nor the push: it goes straight to the launch card
        (check_a_restart_goes_straight_to_the_launch_card).
    """
    print("\nthe guest's screen")
    src = read_source("ios32/GuestChrome.swift")
    check("the strip is made, not found",
          "static let bandAcross: CGFloat = 44" in src
          and "static let bandDown: CGFloat = GuestChromeOverlay.side" in src
          and "barHeight" not in src and "safeBottom" not in src, True)
    # Across the top upright and down the trailing side turned, decided by the
    # safe area's own shape -- which is the rectangle everything else here is
    # measured in.
    check("...across the top upright, down the trailing edge turned",
          "if safe.height >= safe.width {" in src
          and "return CGRect(x: safe.maxX - side, y: safe.minY," in src, True)
    # The whole of the rule, in one function: nothing of the guest in the
    # system's insets and nothing under the launcher's controls.
    check("...and the guest's room is the safe area less that strip",
          "static func playfield(_ w: UIWindow) -> CGRect?" in src
          and "let band = controlBand(w)" in src
          and "whole(CGRect(x: safe.minX, y: band.maxY, width: safe.width," in src,
          True)
    # In whole points, and never a point larger. The guest is told this
    # rectangle's size, as an integer -- guestScreen writes "402x734" -- and is
    # then fitted into the rectangle itself: a room that kept a fraction the
    # size did not is a scale of 0.9997 and a guest no longer drawing one pixel
    # to one point.
    check("...in whole points, so the size it is told is the room it gets",
          "private static func whole(_ r: CGRect) -> CGRect" in src
          and "let x = r.minX.rounded(.up), y = r.minY.rounded(.up)" in src, True)
    check("...which is what the picture is fitted into",
          "return playfield(w) ?? CGRect(origin: .zero, size: screenSize(w))"
          in src, True)
    # And on the middle of the display rather than of the room, wherever that
    # still fits. Half a point of slack, because a picture that exactly fills
    # the room is the ordinary case and the two rectangles are arrived at by
    # different arithmetic.
    check("...and centred on the display when the room still holds it",
          "func middleOf(_ low: CGFloat, _ high: CGFloat," in src
          and "x: middleOf(room.minX, room.maxX, glass.x, size.width)" in src,
          True)
    # One axis at a time. A single test for both failed in the ordinary case:
    # a turned picture can fill the room's height exactly, so it cannot sit on
    # the middle of the glass vertically -- and the horizontal answer fell back
    # with it, thirty points from the display's middle with the room's own slack
    # unused.
    check("...one axis at a time, because they do not constrain each other",
          "y: middleOf(room.minY, room.maxY, glass.y, size.height)" in src, True)
    # And measured against the playfield rather than against the shape the
    # picture was fitted to. For the automatic fit those are one rectangle; for
    # 3:2 the stage is a frame already centred in the room, so a picture that
    # fills it exactly is being asked whether it can move within itself. The
    # answer is always no, and 3:2 could never be centred at all.
    check("...against the room, which for 3:2 is not the shape it was fitted to",
          "let room = room(w)" in src and "let into = stage(w)" in src
          and "let k = min(into.width / extent.width, into.height / extent.height)"
          in src, True)
    # The display, asked through a scene. UIScreen.main under a scene session
    # answers the upright screen whichever way the interface is.
    check("...and the display is asked of a scene, not of UIScreen.main",
          "let scene = w.windowScene ?? GuestChromeWindow.shared.window?.windowScene"
          in src, True)
    # Of the scene, which is the screen on a phone and the narrower window a
    # tablet in Split View gives. See check_the_launcher_measures_its_scene.
    check("...the window over it is the size of the scene",
          "w.frame = CGRect(origin: .zero, size: scene.windowSize)" in src, True)
    check("...and claims only what is its own",
          "guard claims().contains(where: { $0.contains(point) }) else { return nil }"
          in src, True)
    # One rectangle, worked out once and read by the window that claims it and
    # the view that draws it. Working it out twice put a claim sixty-two points
    # from its control: SwiftUI measures padding from the safe area, and for a
    # guest that turns itself the scene is rotated, so the window's axes are
    # not the display's.
    check("...the control is one rectangle, claimed and drawn",
          "return [controls.close]" in src
          and ".position(x: controls.close.midX, y: controls.close.midY)" in src,
          True)
    # The counter moves out of the corner the way out is in: top left upright,
    # bottom right turned.
    check("...and the counter is at the other end of the strip",
          "? CGRect(x: strip.minX + pad, y: strip.midY - pill.height / 2," in src
          and "y: strip.maxY - pad - pill.height," in src, True)
    # The strip down the trailing edge is exactly the way out's own disc and
    # both controls are placed from the safe area on that side. Turned, the
    # side insets are sixty-two points of sensor housing, so a control hard
    # against that inset still has an inch of glass beside it; upright they are
    # zero and the padding is what keeps it off the edge of the phone.
    #
    # The readout is placed from the same edge and is wider than the strip, so
    # its left end is over the guest's picture -- which is the trade: a corner
    # of the picture behind a readout somebody asked for, rather than a strip
    # that wide taken from every landscape app whether they asked or not. It
    # answers no touch, so nothing of the guest's is unreachable behind it.
    # Its size, and the three lines it is turned, are
    # check_the_system_information_readout's.
    check("...and turned, the controls are against the safe area",
          "static let bandDown: CGFloat = GuestChromeOverlay.side" in src
          and ": CGRect(x: band.maxX - side, y: band.minY + pad," in src
          and ": CGRect(x: strip.maxX - pill.width," in src, True)
    check("...and the readout overhangs it, drawn to be read over artwork",
          "static let readoutFields: [CGFloat] = [54, 68, 68]" in src
          and ".background(Self.readoutShape.fill(Color.black.opacity(0.45)))" in src,
          True)
    # And the display can change shape under a running guest, which on a
    # tablet it does: requestGeometryUpdate is refused there for an app iPadOS
    # considers resizable, so the guest is wherever the person has the iPad.
    check("...and a display that changes shape is fitted again",
          "private func watchTheScreen(_ w: UIWindow)" in src
          and "GuestTransition.settleGuestWindows()" in src, True)
    # And it asks about *this* app by name. The strip carries no title and
    # the picture under it is whatever the app is showing, so the question is
    # the only place the launcher says which one is being stopped.
    check("...the way out asks, by name, before it stops the app",
          "controls.asking = true" in src
          and '.alert("Stop %@?".localised(title),' in src
          and "GuestChromeWindow.shared.show(named: app.title," in src, True)
    # What it says is where the person will be, and nothing about saving. An
    # app of this era writes as it goes and hardly any of them have a save
    # command, so a desktop's unsaved-changes warning names a thing which
    # mostly does not exist -- and a line promising the save is kept raised
    # the doubt it meant to settle: a person closing an app assumes it. The
    # app is still told it is closing (tellGuestItIsGoingAway), which is what
    # keeps a guest's scores.
    check("...and says where stopping leaves you, not what it saves",
          'Text(("Choose “Stop” to go back to the list of apps. "\n'
          '                  + "Choose “Restart” to stop the app and start it again.").localised)' in src
          and not [w for w in catalog_words().values() if w and ("失われます" in w or "保存できます" in w)], True)
    # Cancel is the cancel role, which is what puts it last and bold and
    # makes it the answer a hardware keyboard's escape gives.
    check("...and its Cancel is the cancel role",
          'Button("Cancel".localised, role: .cancel) { }' in src, True)
    # Restart is the default button: SwiftUI makes the button with the
    # defaultAction shortcut the alert's preferred action, drawn with the most
    # weight.
    check("...and its Restart is the default button",
          'Button("Restart".localised) { onRestart() }\n'
          '                .keyboardShortcut(.defaultAction)\n' in src, True)
    # The delete question is an alert as well. A confirmation dialog with
    # nothing to anchor to is a narrow panel on iOS 26 and later and leaves
    # its cancel button out; an alert keeps it.
    view = launcher_view()
    check("the delete question is an alert with a Cancel of the cancel role",
          ('.alert(deleting.map { "Delete “%@”?".localised($0.title) } ?? "",' in view,
           ".confirmationDialog(deleting" in view,
           'Button("Cancel", role: .cancel) { deleting = nil }' in view),
          (True, False, True))
    again = read_source("ios32/ConvertAgainQuestion.swift")
    check("...and so is the question before converting an app again",
          (".convertAgainQuestion(reconverting?.title," in view,
           'alert(title.map { "Convert “%@” again?".localised($0) } ?? "",' in again,
           ".confirmationDialog(" in view + again,
           'Button("Cancel".localised, role: .cancel, action: cancel)' in again),
          (True, True, False, True))
    # What it says is the sentence asked for: that the app is converted
    # again, and that it can take a while.
    said = "The app is converted again. For some apps this can take a while."
    check("...whose sentence is the one asked for, in Japanese and English",
          (f'"{said}".localised' in again, catalog_words().get(said)),
          (True, "もう一度変換を行います。アプリによっては時間がかかることがあります。"))
    check("...whose 'Convert again' is the default button",
          'Button("Convert again".localised, action: convert)\n'
          "                .keyboardShortcut(.defaultAction)\n" in again, True)
    check("...and the window takes every touch while it is asking",
          "if controls.asking || controls.askingToConvert { return [w.bounds] }" in src, True)
    # The other thing a person may want of a running app is the question's
    # second answer. It used to hang off a long press as a menu under the
    # button; one alert with Stop and Restart in it is the same two choices with
    # no gesture to find, and the press itself is a hold wherever the control is
    # over the picture (check_a_way_out_over_the_picture_is_held).
    check("...and Restart is the question's second answer, with no menu",
          ('Button("Stop".localised, role: .destructive) { onStop() }' in src,
           'Button("Restart".localised) { onRestart() }' in src,
           "LongPressGesture(" in src, "controls.choosing" in src,
           "static let menu = CGSize(" in src, ".confirmationDialog" in src),
          (True, True, False, False, False, False))
    # And the restart is a session, not a view being reloaded: the session is
    # stopped and the same app booted again, with nothing of the list between.
    # check_a_restart_goes_straight_to_the_launch_card runs it.
    launcher = launcher_model()
    check("...and Restart stops the session, then starts the same app again",
          ("onRestart: { model.restart() }," in read_source("ios32/GuestChrome.swift"),
           "    func restart(convertingAgain: Bool = false) {\n        guard let app = running else { return }\n" in launcher,
           "        Ios32Runtime.stop()\n" in _swift_member(launcher, "    private func startAgain(")),
          (True, True, True))
    # The screen a guest is told it has, when the launcher offers it the room
    # it actually gets instead of the one its launch images claim. Off unless
    # asked for, and only alongside the automatic fit: a 3:2 frame is a shape,
    # and a size has nothing to say about a shape.
    model = launcher_model()
    check("...the larger screen is off unless asked for",
          'UserDefaults.launcher.bool(forKey: Self.expandedKey)' in model, True)
    check("...and only alongside the automatic fit",
          "expandedForThisDevice && screen == .automatic" in model, True)
    check("...and what it hands over is the safe area, the strip not taken out of it",
          ("GuestTransition.safeAreaSize() ?? .zero" in model,
           "static func safeAreaSize() -> CGSize? {" in src, "playfieldSize" in src + model),
          (True, True, False))
    # One switch or the other, never both: the same mechanism under each, and
    # not the same thing to the person reading it. On a phone it is a screen
    # taller than the app was drawn for; on a tablet it is the difference
    # between an iPhone app scaled up to fill the glass and one laid out at the
    # tablet's own size. Two stored answers, because they are two decisions.
    view = launcher_view()
    check("...offered as one switch or the other, by screen",
          "if model.onTabletScreen {" in view
          and 'Toggle("Optimise iPhone apps for iPad".localised,' in view
          and 'Toggle("Use the whole screen".localised,' in view, True)
    check("...and remembered apart",
          'setting.padOptimised' in model and 'setting.expanded' in model, True)
    # An iPhone Duo is a phone closed and a tablet open, and asks the question
    # each of them asks. Opened, the launcher is on a 951x669 display, nearly
    # an iPad mini's; closed, on the 466x678 cover, a phone's screen like any
    # other. So the tablet's switch -- and the tablet's stored answer -- go
    # with the open display, under a name that does not call it an iPad.
    # Measured from the screen the scene is on, not the deprecated main screen,
    # which on a phone with two displays does not say which one that is; and
    # from no iOS 27.1 API, which the release Xcode the project still builds
    # with does not have.
    check("...and an open iPhone Duo gets the tablet's, under its own name",
          "if model.isPad {" in view
          and 'Toggle("Optimise iPhone apps for the open screen".localised, isOn: optimised)' in view
          and "model.onTabletScreen ? (model.isPad ? pad : open) : phone"
          in view, True)
    tablet = model[model.index("private static func screenIsATablets() -> Bool {"):]
    tablet = tablet[:tablet.index("\n    }\n")]
    check("...which is a screen at least 560 points on its short side",
          "if UIDevice.current.userInterfaceIdiom == .pad { return true }" in tablet
          and "scene?.screen.bounds.size" in tablet
          and "min(size.width, size.height) >= tabletShortSide" in tablet
          and "private static let tabletShortSide: CGFloat = 560" in model
          and "UIScreen.main" not in tablet and "UIHinge" not in tablet, True)
    check("...measured again at each launch and whenever the room changes",
          "Self.screenIsATablets() ? padOptimised : expanded" in model
          and ".onChange(of: room.size) { _ in model.noteScreen() }" in view,
          True)
    # And an iPhone app is told it is on a phone, which is the other half of
    # what a tablet needs: the host's own UIKit still asks the real UIDevice,
    # so the app keeps its phone layout and the system keeps its iPad keyboard.
    objc = read_source("core/src/bridge/objc_bridge.mm")
    # (Unless it is an iPad app and nothing else; see
    # check_an_ipad_app_is_told_it_is_on_an_ipad.)
    check("...and the guest is told it is on a phone",
          'strcmp(sel_name, "userInterfaceIdiom") == 0' in objc
          and ": UIUserInterfaceIdiomPhone));" in objc, True)
    # And so is UIKit, which is the other half and the one that bites. UIKit
    # builds its own furniture from the traits of the view it is in rather than
    # from anything the app says: on a tablet a UITabBarController takes the
    # tablet presentation, and in iOS 26 that is a container over the content
    # which answers the hit test itself. A guest's whole form is then under it
    # -- drawn, because the container is clear, and unreachable, because a touch
    # stops there. On the window and at adoption, because the guest builds its
    # interface inside that window and a trait arriving afterwards is one the
    # views were not laid out against.
    check("...and so is UIKit, on the window the guest builds in",
          "w.traitOverrides.userInterfaceIdiom = pad ? UIUserInterfaceIdiomPad\n"
          in objc and ": UIUserInterfaceIdiomPhone;" in objc
          and ": UIUserInterfaceSizeClassCompact;" in objc, True)
    # Which is iOS 17 and later, and the fault it answers is older than that.
    # Setting a root on a visible window wraps the new root's view in a
    # transition view and a drop shadow on a tablet, and putting back every
    # view that was "not in the window any more" pulled the guest's own view
    # back out of that wrapper -- leaving the wrapper empty, clear, the size of
    # the guest and on top of it. On iOS 16.4 every touch stopped there. Only
    # what UIKit *removed* goes back.
    check("...and only what UIKit removed is put back",
          "for (i, v) in had.enumerated() where v.superview == nil {" in src,
          True)
    # And every view goes back into the guest's order, the wrapper standing in
    # for the view it wraps. UIKit adds the wrapper on top and putting back by
    # index lands views an index off; a guest that had sent two clear, full-size
    # views behind its GL view found each in turn taking every tap.
    check("...and the window's views are put back in the guest's order",
          "for v in had {\n                        var top: UIView? = v\n" in src
          and "if let top, top.superview === w { w.bringSubviewToFront(top) }" in src,
          True)
    # And the orientation an app of this era actually draws in, which is not
    # always the one its supported-orientations array names: an app may list
    # Portrait alone and declare UIInterfaceOrientationLandscapeRight.
    runtime = read_source("core/host/guest_runtime.mm")
    check("...and a landscape app that lists only portrait is still landscape",
          "NSString* starts = guestOrientationName(app.directory);" in runtime
          and "&& !(mask & UIInterfaceOrientationMaskLandscape)) {" in runtime,
          True)
    rt = read_source("core/host/guest_runtime.mm")
    check("...and it is what guestScreen answers when it is set",
          "if (g_expanded_screen.width > 0 && g_expanded_screen.height > 0) {"
          in rt, True)
    for prop, want in (("prefersHomeIndicatorAutoHidden", "true"),
                       ("preferredScreenEdgesDeferringSystemGestures", ".all")):
        check(f"...and {prop} is the overlay controller's",
              f"override var {prop}" in src and want in src, True)
    # The margin is not painted any more. It was the system's background, then
    # the picture's own edge colours carried outwards, and both were the same
    # idea; what a margin is, though, is the part of the display the app was
    # never drawn for. Nothing there, so the picture's edge is its own.
    check("...and the margin around it is painted with nothing",
          "Color.black" in view and "LetterboxFillView" not in view
          and "letterboxEdges" not in view, True)
    metal = read_source("core/src/metal_gl.mm")
    check("...which the renderer no longer samples for",
          "sampleEdges" not in metal and "g_letterbox_fill" not in metal, True)


@tier("anywhere")
def check_the_readout_publishes_from_the_queue() -> None:
    """SwiftUI state must not be set from inside a nested turn of the run loop.

    The readout's timer is in the common modes on purpose: the guest holds the
    main thread for most of every frame and the run loop is serviced from the
    bridge's pump. That is also what makes it dangerous -- it can fire inside a
    turn this side took while a guest callback was running, and a guest callback
    runs inside UIKit's update cycle. Setting a @Published there mutates
    SwiftUI's state in the middle of SwiftUI's own display-list walk.

    The crash it leads to is in SwiftUICore's DisplayList.ViewUpdater, reading
    an NSAttributedString whose isa fails pointer authentication, and Guard
    Malloc never traps -- which is the shape of a re-entered walk rather than a
    wild write. libdispatch does not drain the main queue re-entrantly, so the
    change is published from there.
    """
    print("\nthe system information readout publishes from the main queue")
    src = read_source("ios32/GuestChrome.swift")
    at = src.index("Only when the drawn characters change")
    body = src[at:at + 1800]
    check("the tick hops to the queue",
          "DispatchQueue.main.async { [weak self] in self?.publish(next) }"
          in body, True)
    check("...and the publish is the only place the sample is set",
          "private func publish(_ next: SystemInfoSample)" in body
          and src.count("sample = next") == 1, True)


@tier("anywhere")
def check_landscape_only_apps() -> None:
    """An app UIKit used to rotate, and the two halves of doing it here.

    Until iOS 8, an app whose Info.plist named only landscape orientations kept
    a portrait window and UIKit gave its root controller's view the swapped
    bounds and a quarter turn. So the app read a portrait UIScreen, swapped it
    itself, and drew a landscape scene into a landscape layer.

    Both halves are needed and each was wrong on its own. The screen the app is
    told used to be gated on the link-time line -- which is the right line for
    what UIScreen *answered* and the wrong one for what shape the drawing
    surface is: apps linked against iphoneos7.1 were excluded. And with the
    window landscape the root view still came out of its nib portrait, because
    nothing here rotates a guest's view.

    What that cost, measured: a guest that set glViewport 0 0 1136 640 and
    glOrthof -88 1048 640 0 into a 640x1136 drawable had everything past the
    first 640 pixels fall off, the picture sit a quarter turn from the
    interface and touches land where nothing was drawn.

    The test is the plist and nothing else -- the same one UIKit applied. It
    takes exactly the apps it should: an app with no array at all and one that
    names Portrait among its orientations turn their own world and still do.
    """
    print("\nlandscape-only apps")
    rt = read_source("core/host/guest_runtime.mm")
    # The plist still decides *whether* an app is landscape-only. What it does
    # not decide is which of the two landscape screens such an app is told
    # about, and that is asked of the guest itself. Both places the pair is
    # decided are check_a_guest_that_turns_its_own_view's.
    #
    # The link-time line is back for the third question, which is the one it
    # was always right for: not what shape the surface is, but what number
    # `-[UIScreen bounds]` answers. iOS gave a binary linked before iOS 8 the
    # fixed portrait rectangle whatever orientation it ran in, so a guest's
    # `size.height == 568` test answered yes on an iPhone 5 while its view was
    # 568x320. Told 568x320 here it answers no and runs its 3:2 layout inside
    # the 16:9 surface -- 480 points of picture and eighty-eight of black down
    # one side, with its own touch offset shifted to match.
    check("the link-time line is the line for what -[UIScreen bounds] answers",
          "setScreenBoundsUpright(turning_for_it &&" in rt
          and "static bool guestLinkedBeforeIOS8(NSString* directory)" in rt
          and "return linkedSdkOf([NSDictionary dictionaryWithContentsOfFile:path]);" in rt
          and "return guestLinkedBefore(directory, 8.0);" in rt
          and "return guestLinkedSdk(directory) < version;" in rt, True)
    bridge = read_source("core/src/bridge/objc_bridge.mm")
    # And only that answer and the screen mode's, which iOS fixed upright for
    # the same binaries: the surface's own spec goes on being what a window, a
    # view or a renderbuffer is framed against, so the two differ by a
    # transpose and by nothing else.
    check("...and only that answer, with the surface left landscape",
          "const char* screenBoundsOverride() {" in bridge
          and "const char* bounds = screenBoundsOverride();" in bridge
          and 'sscanf(screenBoundsOverride(), "%ux%u", &w, &h) == 2' in bridge
          # ...and -statusBarFrame, which is laid on the same rectangle, for a
          # turn as for the send (statusBarFrameIn); and the screen a nib's
          # view is fitted to in a guest built before 4.0
          # (fitArchivedViewToScreen), whose UIKit knew the upright one only;
          # and the view of a plain UIViewController in a guest built before
          # iOS 6 (fitControllerView), which -loadView made at the upright
          # application frame and never turned; and the screen's fixed
          # coordinate space (Ios32FixedCoordinateSpace), which is turned from
          # the screen -bounds answers.
          and bridge.count("screenBoundsOverride()") == 8
          and "const char* upright = screenBoundsOverride();" in bridge
          and "if (!spec || !g_screen_bounds_upright) return spec;" in bridge,
          True)
    # Per launch, like every other answer that belongs to the running app.
    check("...cleared with the override it rides on",
          "    g_screen_follows_orientation = false;\n"
          "    g_screen_bounds_upright = false;\n" in bridge, True)
    # And the array has to name landscape and nothing else, which is what
    # leaves alone an app that names Portrait or names nothing.
    check("...and landscape-only means the array names no portrait",
          "NSArray* want = guestSupportedOrientations(d);" in rt
          and '[(NSString*)o rangeOfString:@"Landscape"].location == NSNotFound'
          in rt, True)
    # And the array is read from the key that applies to a phone. Info.plist
    # keys carry a device suffix and NSBundle resolves it by the device the
    # *host* is; a guest is a phone app on every device this runs on. An app
    # with only the suffixed form -- ~iphone and ~ipad both name LandscapeLeft
    # and the plain key is absent -- otherwise reads as one with no declared
    # orientation at all and comes up upright with its logo on its side.
    check("...read from the key that applies to a phone",
          'guestInfoKeys(info, @"UISupportedInterfaceOrientations")' in rt
          and "static NSArray* guestSupportedOrientations(NSDictionary* info)"
          in rt, True)
    # Or to an iPad, for an app that is told it is on one. One such app lists
    # all four in the plain key and only the landscapes under ~ipad; read the
    # plain one, it runs upright and its landscape-only controllers raise "no
    # common orientation with the application".
    check("...or to an iPad, for a guest that runs as one, starting key and all",
          ('NSString* device = guestInfoRunsAsPad(info) ? @"~ipad" : @"~iphone";' in rt,
           '[key stringByAppendingString:device]' in rt,
           'd[@"UIInterfaceOrientation"]' in rt,
           'info[@"UIInterfaceOrientation"]' in rt),
          (True, True, False, False))
    # And the platform's -iphoneos, CFBundle's other suffix, between the
    # device's and none -- an app may spell its main nib that way.
    check("...with the platform's -iphoneos suffix between the device's and none",
          '@[[key stringByAppendingFormat:@"-iphoneos%@", device],' in rt
          and '[key stringByAppendingString:device], [key stringByAppendingString:@"-iphoneos"],' in rt,
          True)
    src = read_source("ios32/GuestChrome.swift")
    check("...and the root view is given the shape its window has",
          "v.frame = CGRect(origin: .zero, size: around)" in src
          and "turnToTheWindow(rootView, in: w)" in src, True)
    # A root whose -loadView failed in the guest has a nil view, and the
    # implicitly unwrapped reads trapped in the launcher.
    check("...asked as an optional, so a root with no view is skipped",
          ("guard let rootView = rootView(of: vc, in: w) else { continue }" in src,
           "w.isHidden ? vc.viewIfLoaded : vc.view as UIView?" in src), (True, True))
    # And an iPad-only guest's root is told it is on an iPad, as the guest is.
    check("...with the traits of the device the guest was told it is on",
          "vc.traitOverrides.userInterfaceIdiom = pad ? .pad : .phone" in src
          and "let pad = Ios32Runtime.guestIsPad()" in src, True)
    # Only a transpose. A guest whose root view is deliberately smaller than
    # its window -- a menu over a background, a controller added at a frame of
    # its own -- is left alone.
    check("...only when the two are transposes of each other",
          "abs(inside.width - around.height) < 0.5," in src
          and "abs(inside.width - inside.height) > 0.5," in src, True)
    # And never a view that turned itself. A Unity view can arrive
    # 320x568 inside a 568x320 window -- a transpose by every measure -- and
    # carries a quarter turn of its own, so it is already the right way up and
    # turning it again would put it back on its side.
    check("...and never one that has already turned itself",
          "guard v.transform.isIdentity else { return }" in src, True)
    # A view no controller owns is turned like any other -- most apps of the
    # kind follow the shape of their surface -- but noted with the shape it had,
    # and the renderer gives it back to a guest that goes on drawing portrait
    # into it, setting a 768x1024 viewport into the turned 1024x768 drawable.
    turn = src[src.index("private static func turnToTheWindow(_ v: UIView, in w: UIWindow) {"):]
    turn = turn[:turn.index("\n    }\n")]
    check("...a view no controller owns is turned too, and noted with its old shape",
          ("if around.width > around.height && !aTurnedControllerOwns(v, below: w) {" in turn,
           'v.layer.setValue(nil, forKey: "ios32TurnedFrom")' in turn,
           'v.layer.setValue(NSValue(cgSize: inside), forKey: "ios32TurnedFrom")' in turn,
           "if view.next is UIViewController { return true }" in src,
           turn.index('forKey: "ios32TurnedFrom"')
           < turn.index("v.frame = CGRect(origin: .zero, size: around)")),
          (True, True, True, True, True))
    gl = read_source("core/src/metal_gl.mm")
    watch = gl[gl.index("static void watchTheTurn() {"):]
    watch = watch[:watch.index("\n}\n")]
    present = gl[gl.index("void metalGlPresent() {\n    State& s = S();\n    if (!s.active) return;"):]
    present = present[:present.index("\n}\n")]
    # How long the guest has to go on is aTurnedDrawingIsGivenBack's to say,
    # and the give-back is a function of its own since the main queue makes it
    # too: see check_a_turned_storage_is_given_back_after_a_time. Before, both
    # were written out in watchTheTurn, behind `if (++s.turn_frames < 30) return;`.
    give = gl[gl.index("static bool giveAViewItsShapeBack(CAMetalLayer* layer) {"):]
    give = give[:give.index("\n}\n")]
    check("...and given it back when the guest draws portrait into the turned surface",
          ("const bool viewport_turned = fw != fh && s.drawn_vp_w == fh && s.drawn_vp_h == fw;" in watch,
           "if (!ios32::aTurnedDrawingIsGivenBack(s.turn_frames, now - s.turn_since, viewport_turned," in watch,
           '[s.layer valueForKey:@"ios32TurnedFrom"]' in watch,
           "v.transform = CGAffineTransformMakeRotation(left ? M_PI_2 : -M_PI_2);" in give,
           "S().restorage_owed.store(true);" in give,
           "watchTheTurn();" in present,
           "if (s.restorage_owed.exchange(false)) {" in gl),
          (True, True, True, True, True, True, True))
    # And a guest whose viewport follows its surface but whose face-on
    # projection turns the picture: one projects glOrthof 0 768 0 1024 with a
    # quarter turn on it, and a cocos2d director a perspective from straight
    # above. Face-on only, so no 3D camera looking anywhere else is read as a
    # turn. See check_a_face_on_perspective_turned_a_quarter_reads_as_turned.
    note = gl[gl.index("void metalGlNoteFixedFunctionMvp(const float* m) {"):]
    note = note[:note.index("\n}\n")]
    bridge = read_source("core/src/bridge/gles_bridge.mm")
    check("...or when its face-on fixed-function projection swaps the axes",
          ("if (fabsf(m[3]) > 1e-4f || fabsf(m[7]) > 1e-4f) return;" in note,
           "if (turned_back && vx == 0 && vy == 0 && vw == s.turned_w && vh == s.turned_h)" in gl,
           "const bool projection_turned = fw != fh && ff_turned;" in watch,
           "metalGlNoteFixedFunctionMvp(mvp);" in bridge),
          (True, True, True, True))
    # The other half of the same rotation, which is what UIKit did *not* turn.
    # A landscape app's window stayed portrait and only its root controller's
    # view was turned, so anything else the app hung on that window was laid
    # out in the screen's own coordinates and drawn without a quarter turn --
    # which means the artwork in it lies on its side in the file, exactly as a
    # landscape app's Default.png does.
    #
    # The case is a main nib that holds a 320x480 window with a 320x480 image
    # view in it, the picture reading up the side of the file. Autoresized into
    # the landscape window it came out a quarter turn from the game drawn over
    # it and stretched 3:2 the wrong way.
    check("...and the furniture the window kept is turned with it",
          "turnWhatTheWindowKept(w, resizingTo: want)" in src
          and "private static func turnWhatTheWindowKept(_ w: UIWindow, "
              "resizingTo want: CGSize)" in src
          and _in_order(src, "let quarter = furnitureTurn", "v.transform = Landscape.quarters(quarter)",
                        "Ios32Runtime.setTurnOfOurs(quarter, on: v)"), True)
    # Which is asked before the resize and acted on after it. Setting the
    # window's frame runs every subview's autoresizing mask, so "it filled the
    # window" is a question that has to be asked first or all of them say yes.
    check("...asked before the mask stretches them and acted on after",
          src.index("let kept = furnitureToTurn(w, from: was, to: want)")
          < src.index("w.frame = CGRect(origin: .zero, size: want)")
          < src.index("for v in kept {")
          and src.count("w.frame = CGRect(origin: .zero, size: want)") == 1,
          True)
    # Never the root controller's view -- that one UIKit did turn, and
    # turnToTheWindow gives it the window's shape a moment later. Reached
    # through the responder chain because the window has no rootViewController
    # yet: adoptGuestRoots runs after the fit.
    # Never the root view, which the line above already has -- and never what
    # UIKit has wrapped it in either. Setting a root on a window that is
    # already visible puts that view inside a UITransitionView and a
    # UIDropShadowView, and the wrapper is then the window's subview: it fills
    # the window and passes every other test here, so the settle after the
    # adoption turned the whole app on its side.
    check("...never the root view, nor whatever UIKit wrapped it in",
          "if let root, root.isDescendant(of: v) { return false }" in src
          and "?? asTheyCame(w.subviews).first {\n"
              "            ($0.next as? UIViewController)?.view === $0 && !wasInBeforeItsController($0)\n"
          in src, True)
    # Only a transpose, and only a subview that filled the window it was in.
    check("...only a transpose, and only what filled the window",
          "abs(was.width - want.height) < 0.5," in src
          and "return abs(v.bounds.width - was.width) < 0.5" in src, True)
    # And never a window the launcher turns itself. That one gets the person's
    # quarter turn whole, so its furniture has had it already -- and a
    # transpose says nothing there anyway: the window carries a rotation,
    # -[UIView setFrame:] divides by it, and a frame written back comes out
    # with the sides swapped. A guest forced to the pre-landscape geometry with
    # IOS32_TURN=1 came back 480x320.0000000000001 against a wanted 320x480, and
    # the background that was already upright was turned.
    furniture = src[src.index("    private static func furnitureToTurn("):]
    furniture = furniture[:furniture.index("\n    }\n") + 6]
    check("...and never a window the launcher turns as a whole",
          "guard !Ios32Runtime.guestTurnsItself() else { return [] }" in furniture
          and furniture.index("guard !Ios32Runtime.guestTurnsItself() else { return [] }")
          < furniture.index("abs(was.width - want.height) < 0.5,"), True)
    # The mask is what stretched it, so it goes: nothing may take the size
    # back on the next layout pass.
    check("...with the autoresizing that stretched it taken off",
          "v.autoresizingMask = []" in src, True)


@tier("anywhere")
def check_an_adopted_root_is_told_it_appeared() -> None:
    """A controller UIKit starts an appearance cycle for and never finishes.

    An app of this era ends its delegate with
    `[window addSubview:controller.view]` and leaves rootViewController nil, so
    the launcher adopts the root itself. There are two shapes of that and they
    need opposite treatment.

    When the window is not on screen yet, UIKit runs no cycle at all and the
    controller is left in the state it starts in -- "not visible" -- which
    makes a navigation controller under it push without animating;
    beginAppearanceTransition/endAppearanceTransition is what answers it.

    When the window is already on screen the assignment starts a cycle of
    UIKit's own: it lifts the view into a transition view and a drop shadow and
    sends viewWillDisappear: and viewWillAppear: around the move. UIKit then
    says "Unbalanced calls to begin/end appearance transitions" and the
    viewDidAppear: it owed is never sent.

    What that costs is whatever the app does there. One takes down the
    full-screen image view it hangs over its own scene only from
    -viewDidAppear:, so its title artwork stayed on the glass for ever with the
    game running at sixty frames a second underneath it.

    Sent as a transition and not as a bare -viewDidAppear:. Calling the method
    runs the app's code and nothing else: UIKit's own idea of whether the
    controller has appeared does not move, and a UINavigationController that
    has not appeared runs no appearance transitions for anything pushed onto
    it. A menu that hides the bar in -viewWillAppear: and pushes a detail
    screen that puts it back in its own, which never arrives, leaves that
    screen with no bar and no way back. The pair is balanced by this turn
    because UIKit's count is already zero here; an unmatched `end` alone was
    tried first and took the warning from one to two, which is what said the
    count was zero.

    Two other answers were tried before either of those and neither works:
    making the pair conditional changed nothing on its own, and the root cannot
    be set before the window is shown, because giving a window a scene is what
    shows it.

    Sent after UIKit's move has finished, and only down this path -- a window
    whose root the launcher adopted. An app that sets its own root never comes
    through here and UIKit completes its cycle for that one normally.

    "After the move" is after UIKit's second flush of the blocks it keeps for
    after a Core Animation commit, not a turn of the main queue. The move
    leaves two such blocks -- the -viewDidDisappear: of the view it took out,
    and the end of the presentation that put it back -- and a pair sent ahead
    of the first is undone by it: the controller is marked gone once it was
    told it appeared, and neither end sends the -viewDidAppear:. A block queued
    from a timer can run before UIKit flushes at all, so the next-turn pair
    held on one build and not the next, and on a phone some launches and not
    others. A guest left with a view half-open and its buttons off is that:
    its -viewDidAppear: is what starts the timer that closes the one and turns
    the other back on.

    The view still sitting straight in the window is what tells the two shapes
    apart, and it can only be asked after the put-back loop, which is where the
    pair of the first shape is.
    """
    print("\nan adopted root is told it appeared")
    src = read_source("ios32/GuestChrome.swift")
    check("a window UIKit ran no cycle for gets the pair, conditional on UIKit having run nothing",
          "if vc.view.superview === w {\n"
          "                        vc.beginAppearanceTransition(true, animated: false)\n"
          "                        vc.endAppearanceTransition()\n"
          "                    }" in src, True)
    check("...and after whatever the assignment removed is back",
          src.index("w.insertSubview(v, at: min(i, w.subviews.count))")
          < src.index("vc.beginAppearanceTransition(true, animated: false)"),
          True)
    check("...and one it did gets a balanced pair of its own, not a bare call",
          "vc.viewDidAppear(false)" in src, False)
    check("...after UIKit has run what the move left for after its commit",
          "afterUIKitFlushes(2, then: complete)" in src, True)
    check("...which is UIKit's own run loop observer, so this one is ordered after it",
          "kCFAllocatorDefault, activities, true, 3_000_000," in src
          and "CFRunLoopActivity.beforeWaiting.rawValue" in src, True)
    check("...and not a bare turn of the main queue, which can come before UIKit flushes",
          "DispatchQueue.main.async { [weak vc] in" in src, False)
    check("...and only while the view is actually in a window",
          "guard let vc, vc.viewIfLoaded?.window != nil else { return }" in src,
          True)
    # Both shapes end the same way, and neither leaves a `begin` open.
    check("...with as many ends as begins",
          src.count("vc.beginAppearanceTransition(true, animated: false)")
          == src.count("vc.endAppearanceTransition()"), True)
    check("...twice over: once for each shape of adopted root",
          src.count("vc.endAppearanceTransition()"), 2)


@tier("anywhere")
def check_the_launcher_reads_children_unchecked() -> None:
    """The launcher's controller walk reads children through UIKit's own
    getter and checks each element, never through Swift's checked bridge.

    A non-controller in the array is a fatal error inside swift_getTypeName,
    and a guest's launch took the launcher down there.
    """
    print("\nthe launcher reads children unchecked")
    src = read_source("ios32/GuestChrome.swift")
    check("childControllers(of:) uses UIViewController's own IMP and compactMap",
          ('class_getMethodImplementation(UIViewController.self, sel)' in src,
           "return list.compactMap { $0 as? UIViewController }" in src,
           "for child in childControllers(of: vc) { walk(child) }" in src,
           "for child in vc.children" in src),
          (True, True, True, False))


@tier("anywhere")
def check_a_guest_window_turns_back_the_way_it_was_told() -> None:
    """The window is turned back by the landscape the guest is told it is in.

    It was always a quarter anticlockwise, which is LandscapeRight's turn.
    Every app told LandscapeLeft turned its world the other way inside it and
    came up upside down, with each tap landing on the far side of what was
    drawn under it.
    """
    print("\na guest's window turns back the way it was told")
    chrome = read_source("ios32/GuestChrome.swift")
    turn = chrome[chrome.index("    static var quarterTurn: CGFloat {"):]
    turn = turn[:turn.index("\n    }\n")]
    # Which landscape is Landscape.ofTheGuestsWorld's, which
    # check_a_picture_is_turned_for_the_landscape_it_was_drawn_for runs.
    check("resting turns by the guest's own landscape",
          # Through the window's own question, which falls back to this one
          # where its guest turned no view of its own; see
          # check_a_window_is_turned_back_for_the_guests_own_turn.
          ("return scale.rotated(by: quarterTurn(for: w))" in chrome,
           "Landscape.ofTheGuestsWorld(" in turn,
           "told: Ios32Runtime.guestInterfaceOrientation()," in turn,
           "turnedFor: Ios32Runtime.orientations(for: Ios32Runtime.runningApp()).rawValue" in turn,
           ").turnBack" in turn),
          (True, True, True, True, True))
    rt = read_source("core/host/guest_runtime.mm")
    check("...asked of the same answer the guest is given",
          "+ (NSInteger)guestInterfaceOrientation {\n"
          "    return ios32::hostInterfaceOrientation();" in rt, True)


_LANDSCAPE_DRIVER = r"""// Written by tests/checks/launcher.py,
// check_a_picture_is_turned_for_the_landscape_it_was_drawn_for: ios32/Landscape.swift,
// asked a table.
import CoreGraphics

func named(_ l: Landscape?) -> String {
    guard let l else { return "none" }
    return l == .left ? "LandscapeLeft" : "LandscapeRight"
}

func degrees(_ a: CGFloat) -> String {
    abs(a - .pi / 2) < 1e-9 ? "+90" : abs(a + .pi / 2) < 1e-9 ? "-90" : "\(a)"
}

// Which edge of a frame a turn about its middle takes `edge` to, on a screen
// whose y runs down, as UIKit's does: an edge's midpoint, turned.
let edges: [(String, CGPoint)] = [("top", CGPoint(x: 0, y: -1)), ("right", CGPoint(x: 1, y: 0)),
                                  ("bottom", CGPoint(x: 0, y: 1)), ("left", CGPoint(x: -1, y: 0))]
func whereGoes(_ edge: String, turnedBy angle: CGFloat) -> String {
    let p = edges.first { $0.0 == edge }!.1.applying(CGAffineTransform(rotationAngle: angle))
    return edges.first { abs($0.1.x - p.x) < 1e-6 && abs($0.1.y - p.y) < 1e-6 }?.0 ?? "?"
}

for l in [Landscape.right, .left] {
    // UIKit's turn put the top of a picture drawn for `l` along this edge of
    // the upright frame; the turn back brings that edge to the top.
    let along = whereGoes("top", turnedBy: l.uikitsTurn)
    print("\(named(l)): interface \(l.rawValue), mask 0x\(String(l.mask, radix: 16)), "
          + "device \(l.deviceOrientation), UIKit's turn \(degrees(l.uikitsTurn)) "
          + "puts the picture's top along the frame's \(along) edge, "
          + "the turn back \(degrees(l.turnBack)) brings that edge to the \(whereGoes(along, turnedBy: l.turnBack))")
}
print("interface: " + (0...5).map { "\($0) \(named(Landscape(interface: $0)))" }.joined(separator: ", "))
print("mask: " + [0x2, 0x4, 0x8, 0x10, 0x18, 0x1e, 0x0].map {
    "0x\(String($0, radix: 16)) \(named(Landscape(mask: UInt($0))))" }.joined(separator: ", "))
for (told, mask) in [(4, 0x10), (3, 0x8), (4, 0x8), (3, 0x10), (1, 0x10), (2, 0x10), (1, 0x8), (2, 0x8),
                     (0, 0x10), (0, 0), (1, 0x2), (2, 0x18)] {
    print("the guest's world told \(told), turned for 0x\(String(mask, radix: 16)): "
          + named(Landscape.ofTheGuestsWorld(told: told, turnedFor: UInt(mask))))
}
for (launch, stated, told) in [(4, 0, 0), (3, 0, 0), (4, 0, 3), (3, 0, 4), (4, 0x8, 3), (3, 0x10, 3),
                               (4, 0x2, 1), (1, 0, 4), (1, 0, 3), (1, 0, 1), (2, 0, 0)] {
    print("the app's artwork launched in \(launch), stated 0x\(String(stated, radix: 16)), told \(told): "
          + named(Landscape.ofTheAppsArtwork(launch: launch, stated: UInt(stated), told: told)))
}
// A guest that turns its own root view by the orientation it is answered, as
// UIKit of the day turned one, inside a window the launcher turns back for
// the orientation it is told: where the view's top ends up on the glass.
for told in [Landscape.right, .left] {
    for answered in [Landscape.right, .left] {
        let both = CGAffineTransform(rotationAngle: answered.uikitsTurn)
            .concatenating(CGAffineTransform(rotationAngle: told.turnBack))
        let top = whereGoes("top", turnedBy: atan2(both.b, both.a))
        print("a view turned for \(named(answered)) in a window turned back for \(named(told)): "
              + (top == "top" ? "upright" : "its top at the \(top)"))
    }
}
// Which landscape a view's own transform is UIKit's turn for, and the window
// of a guest that turned its picture so turned back for it.
let transforms: [(String, CGAffineTransform)] = [
    ("[0,1,-1,0]", CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: 0, ty: 0)),
    ("[0,-1,1,0]", CGAffineTransform(a: 0, b: -1, c: 1, d: 0, tx: 0, ty: 0)),
    ("a float's +pi/2", CGAffineTransform(rotationAngle: .pi / 2)),
    ("a float's -pi/2 moved", CGAffineTransform(rotationAngle: -.pi / 2).translatedBy(x: 10, y: 20)),
    ("identity", .identity), ("a half turn", CGAffineTransform(rotationAngle: .pi)),
    ("a scaled quarter", CGAffineTransform(a: 0, b: 2, c: -2, d: 0, tx: 0, ty: 0)),
    ("a sheared one", CGAffineTransform(a: 0, b: 1, c: -0.5, d: 0, tx: 0, ty: 0)),
]
print("UIKit's turn for: " + transforms.map { "\($0.0) \(named(Landscape(uikitsTurn: $0.1)))" }
    .joined(separator: ", "))
for (viewTurn, told) in [(Landscape.right, 4), (.left, 4), (.right, 3), (.left, 3)] {
    let window = Landscape.ofTheGuestsWindow(viewTurnedFor: viewTurn, told: told, turnedFor: 0x10)
    let both = CGAffineTransform(rotationAngle: viewTurn.uikitsTurn)
        .concatenating(CGAffineTransform(rotationAngle: window.turnBack))
    let top = whereGoes("top", turnedBy: atan2(both.b, both.a))
    print("a guest told \(told) that turned its picture for \(named(viewTurn)): its window is turned back for "
          + "\(named(window)), the picture " + (top == "top" ? "upright" : "its top at the \(top)"))
}
for (told, mask) in [(4, 0x10), (3, 0x8), (1, 0x10)] {
    print("a guest told \(told) that turned no view: its window is turned back for "
          + named(Landscape.ofTheGuestsWindow(viewTurnedFor: nil, told: told, turnedFor: UInt(mask))))
}
"""

_LANDSCAPE_TABLE = [
    "LandscapeRight: interface 3, mask 0x8, device 3, UIKit's turn +90 puts the picture's top along the "
    "frame's right edge, the turn back -90 brings that edge to the top",
    "LandscapeLeft: interface 4, mask 0x10, device 4, UIKit's turn -90 puts the picture's top along the "
    "frame's left edge, the turn back +90 brings that edge to the top",
    "interface: 0 none, 1 none, 2 none, 3 LandscapeRight, 4 LandscapeLeft, 5 none",
    "mask: 0x2 none, 0x4 none, 0x8 LandscapeRight, 0x10 LandscapeLeft, 0x18 none, 0x1e none, 0x0 none",
    "the guest's world told 4, turned for 0x10: LandscapeLeft",
    "the guest's world told 3, turned for 0x8: LandscapeRight",
    "the guest's world told 4, turned for 0x8: LandscapeLeft",
    "the guest's world told 3, turned for 0x10: LandscapeRight",
    "the guest's world told 1, turned for 0x10: LandscapeLeft",
    "the guest's world told 2, turned for 0x10: LandscapeLeft",
    "the guest's world told 1, turned for 0x8: LandscapeRight",
    "the guest's world told 2, turned for 0x8: LandscapeRight",
    "the guest's world told 0, turned for 0x10: LandscapeLeft",
    "the guest's world told 0, turned for 0x0: LandscapeRight",
    "the guest's world told 1, turned for 0x2: LandscapeRight",
    "the guest's world told 2, turned for 0x18: LandscapeRight",
    "the app's artwork launched in 4, stated 0x0, told 0: LandscapeLeft",
    "the app's artwork launched in 3, stated 0x0, told 0: LandscapeRight",
    "the app's artwork launched in 4, stated 0x0, told 3: LandscapeLeft",
    "the app's artwork launched in 3, stated 0x0, told 4: LandscapeRight",
    "the app's artwork launched in 4, stated 0x8, told 3: LandscapeRight",
    "the app's artwork launched in 3, stated 0x10, told 3: LandscapeLeft",
    "the app's artwork launched in 4, stated 0x2, told 1: LandscapeLeft",
    "the app's artwork launched in 1, stated 0x0, told 4: LandscapeLeft",
    "the app's artwork launched in 1, stated 0x0, told 3: LandscapeRight",
    "the app's artwork launched in 1, stated 0x0, told 1: LandscapeRight",
    "the app's artwork launched in 2, stated 0x0, told 0: LandscapeRight",
    "a view turned for LandscapeRight in a window turned back for LandscapeRight: upright",
    "a view turned for LandscapeLeft in a window turned back for LandscapeRight: its top at the bottom",
    "a view turned for LandscapeRight in a window turned back for LandscapeLeft: its top at the bottom",
    "a view turned for LandscapeLeft in a window turned back for LandscapeLeft: upright",
    "UIKit's turn for: [0,1,-1,0] LandscapeRight, [0,-1,1,0] LandscapeLeft, a float's +pi/2 LandscapeRight, "
    "a float's -pi/2 moved LandscapeLeft, identity none, a half turn none, a scaled quarter none, "
    "a sheared one none",
    "a guest told 4 that turned its picture for LandscapeRight: its window is turned back for LandscapeRight, "
    "the picture upright",
    "a guest told 4 that turned its picture for LandscapeLeft: its window is turned back for LandscapeLeft, "
    "the picture upright",
    "a guest told 3 that turned its picture for LandscapeRight: its window is turned back for LandscapeRight, "
    "the picture upright",
    "a guest told 3 that turned its picture for LandscapeLeft: its window is turned back for LandscapeLeft, "
    "the picture upright",
    "a guest told 4 that turned no view: its window is turned back for LandscapeLeft",
    "a guest told 3 that turned no view: its window is turned back for LandscapeRight",
    "a guest told 1 that turned no view: its window is turned back for LandscapeLeft",
]


@tier("mac")
def check_a_picture_is_turned_for_the_landscape_it_was_drawn_for() -> None:
    """A landscape picture is turned back for the landscape it was drawn for: the launch image for the plist's, a guest's world for the one it is told.

    iOS put an iPhone app's launch image on the glass as the file is, a
    portrait file whatever the app, with the phone already held the way the
    app starts; a landscape app's artwork lies in the file a quarter round
    for that landscape, its top along the file's left edge for
    LandscapeLeft (the home button on the left, the phone a quarter
    clockwise) and along its right edge for LandscapeRight. The launcher
    turned every such file a quarter anticlockwise, LandscapeRight's turn
    back, so an app whose plist starts it in LandscapeLeft had its launch
    image upside down behind the card and the right way up once it arrived --
    with the scene, for a plist naming both landscapes, settled in
    LandscapeRight all the same. It is now turned for the plist's own
    landscape (+launchOrientationFor:), and so is a picture a main nib hangs
    on its window.

    And a guest that turns its own world is turned back for the landscape it
    is told it is in, where that is a landscape, and otherwise for the one
    the launcher turns the host for: told portrait or upside down by its own
    -setStatusBarOrientation: that did not turn the host -- a root of iOS 6
    that does not allow it, a phone with no upside down -- it draws for the
    landscape it had. Read as "not LandscapeLeft", that was LandscapeRight's
    turn, and a LandscapeLeft app came round upside down at the next
    placement.

    ios32/Landscape.swift needs nothing but CoreGraphics, so this compiles it
    with a table: the numbers and turns of each landscape, where the turn
    back takes the edge UIKit's turn put a picture's top along, and the two
    choices. Then where each is asked from, and that no quarter turn is
    written anywhere else in the launcher.
    """
    print("\na picture is turned for the landscape it was drawn for")
    with tempfile.TemporaryDirectory() as tmp:
        (Path(tmp) / "main.swift").write_text(_LANDSCAPE_DRIVER)
        try:
            r = subprocess.run(["xcrun", "--sdk", "macosx", "swiftc", "-module-cache-path",
                                str(Path(tmp) / "modules"), str(ROOT / "ios32/Landscape.swift"),
                                str(Path(tmp) / "main.swift"), "-o", str(Path(tmp) / "landscape")],
                               capture_output=True, text=True, timeout=600)
            ran = (subprocess.run([str(Path(tmp) / "landscape")], capture_output=True, text=True, timeout=60)
                   if r.returncode == 0 else None)
        except subprocess.TimeoutExpired:
            r, ran = None, None
    said = ran.stdout.splitlines() if ran else []
    check("compiled: each landscape's numbers, and the turn back bringing to the top the edge UIKit's turn "
          "put a picture's top along",
          (r.returncode if r else "timed out", (r.stderr.strip()[:600] if r else ""), said[:4]),
          (0, "", _LANDSCAPE_TABLE[:4]))
    # Before: told 1 or 2 was "not 4", LandscapeRight, whatever the host was
    # turned for.
    check("...a guest's world is the landscape it is told, else the one the host is turned for",
          [line for line in said if line.startswith("the guest's world")],
          [line for line in _LANDSCAPE_TABLE if line.startswith("the guest's world")])
    # Before: every launch image was turned LandscapeRight's way back.
    check("...and the app's artwork the landscape its plist starts it in, unless its own word turned the "
          "host to the other",
          [line for line in said if line.startswith("the app's artwork")],
          [line for line in _LANDSCAPE_TABLE if line.startswith("the app's artwork")])
    # Why a controller is answered the orientation the guest is told: a guest
    # that turns its own view by the answer is upright in its window only when
    # the two are the same landscape. See
    # check_a_controller_is_told_the_orientation_the_guest_is_told.
    check("...and a view a guest turns for one landscape is upright in a window turned back for the same and "
          "upside down in one turned back for the other",
          [line for line in said if line.startswith("a view turned")],
          [line for line in _LANDSCAPE_TABLE if line.startswith("a view turned")])
    # Before: a window was turned back for the orientation the guest is told
    # whatever its picture was turned for -- told 4 with its picture turned
    # for LandscapeRight, upside down.
    check("...so the window of a guest that turned its picture is turned back for that picture's landscape, "
          "and it is upright whatever the guest is told; with no such view, for the guest's world",
          [line for line in said if line.startswith(("UIKit's turn for", "a guest told"))],
          [line for line in _LANDSCAPE_TABLE if line.startswith(("UIKit's turn for", "a guest told"))])

    chrome = read_source("ios32/GuestChrome.swift")
    place = chrome[chrome.index("    static func splashPlacement("):]
    place = place[:place.index("\n    }\n")]
    splash = chrome[chrome.index("    private static func splash(for app: Ios32AppEntry, in w: UIWindow)"):]
    splash = splash[:splash.index("\n    }\n")]
    check("the launch image is turned back for the landscape its plist starts it in, and no other",
          ("Landscape.ofTheAppsArtwork(launch: Ios32Runtime.launchOrientation(for: app))" in splash,
           "let drawnFor: Landscape? = sideways && art.size.height > art.size.width" in splash,
           "GuestTransition.splashPlacement(art.size, drawnFor: drawnFor, in: w)" in splash,
           "return (f.centre, scale.rotated(by: drawnFor.turnBack))" in place,
           "-.pi" in place or ".pi /" in place),
          (True, True, True, True, False))
    art = chrome[chrome.index("    static var artworkTurn: CGFloat {"):]
    art = art[:art.index("\n    }\n")]
    check("...as is a picture a window kept, with the guest's own word that turned the host first",
          ("let quarter = furnitureTurn" in chrome and "else { return artworkTurn > 0 ? 1 : -1 }" in chrome,
           "launch: Ios32Runtime.launchOrientation(for: app)," in art,
           "stated: Ios32Runtime.guestStatedOrientation().rawValue," in art,
           "told: Ios32Runtime.guestInterfaceOrientation()" in art),
          (True, True, True, True))
    rt = read_source("core/host/guest_runtime.mm")
    launch = rt[rt.index("+ (NSInteger)launchOrientationFor:(Ios32AppEntry*)app {"):]
    launch = launch[:launch.index("\n}\n")]
    check("...read from the plist by the core's one reading of an orientation's name",
          ("return ios32::interfaceOrientationNamed(guestOrientationName(app.directory).UTF8String);"
           in launch, "g_declared_mask" in launch, "hostInterfaceOrientation" in launch),
          (True, False, False))
    # Said once: every quarter turn of the launcher's is Landscape's, the hold
    # ring's start at the top of its circle aside.
    turns = {}
    for f in sorted((ROOT / "ios32").glob("*.swift")):
        if f.name == "Landscape.swift":
            continue
        text = read_source(f"ios32/{f.name}")
        found = re.findall(r"\.pi\s*/\s*2|M_PI_2", text)
        if found:
            turns[f.name] = len(found)
    ring = chrome.count("startAngle: -.pi / 2, endAngle: 1.5 * .pi,")
    check("...and no quarter turn is written in the launcher outside ios32/Landscape.swift",
          (turns, ring), ({"GuestChrome.swift": 1}, 1))


@tier("anywhere")
def check_a_window_that_slipped_is_settled() -> None:
    """A guest window whose bounds is no longer the screen it was told about.

    -[UIView setFrame:] divides by the transform a window carries, so a guest
    that writes a frame back gets a bounds it never chose. The iPhone 5
    adaptation every app of that year carries does it -- read window.frame,
    replace the height with [UIScreen mainScreen].bounds.size.height, write it
    back -- and `frame` answers in the host's display coordinates while
    UIScreen answers in the guest's, so what it writes back is half of each.
    Divided by the fitting transform one such window ended at 320x290.914.

    isScreenSized then rejected it -- 290.914 is under 320 -- so the settle
    pass skipped it and it stayed that way for the whole session, with the
    guest laying out and drawing against 51% of the height it was made for.
    There was one `fitted a guest window` line in the log and never a second.

    Only a window carrying a transform of ours, and only one whose bounds is
    neither the screen nor screen-shaped: a guest that genuinely wants a small
    window has no transform of ours on it.
    """
    print("\na window that slipped is settled")
    src = read_source("ios32/GuestChrome.swift")
    check("a slipped window is recognised",
          "private static func slipped(_ w: UIWindow) -> Bool {" in src, True)
    check("...only where we put a transform on it",
          "guard !w.transform.isIdentity else { return false }" in src, True)
    check("...and only where the bounds is not the screen it was told about",
          "return !nearly(w.bounds.size, want) && !isScreenSized(w.bounds.size)" in src,
          True)
    # Through settlePlaces since a window a placement gave the guest's screen
    # is placed whatever its size (check_a_window_uikit_carries_through_a_turn_is_placed_again).
    check("...and the settle pass reaches it",
          ("for w in Ios32Runtime.guestWindows() where settlePlaces(w) {" in src,
           "return given || (want.width > 0 && want.height > 0 && !nearly(size, want))" in src),
          (True, True))


@tier("anywhere")
def check_a_placed_window_is_left_alone() -> None:
    """A window that is already where it would be put is not put there again.

    settleGuestWindows places every screen-sized window when launch: returns
    and again a transition later. The second placement took the transform off
    and put it back, and a window whose transform changes has its safe area
    change too, so UIKit laid the guest's views out a second time. A guest that
    starts its whole engine from -layoutSubviews with no guard is started over
    by the second pass, and one that finds the orientation unchanged the second
    time leaves its canvas at 0x0.
    """
    print("\na placed window is left alone")
    src = read_source("ios32/GuestChrome.swift")
    place = src[src.index("private static func place(_ w: UIWindow, resizing: Bool) {"):]
    place = place[:place.index("NSLog(\"ios32: fitted a guest window")]
    # The comparison is GuestTransition.isWhereItWouldBePut, of where the
    # window is drawn on its scene (isInPlace), since a window UIKit moves as
    # it finishes a turn is asked the same question by the follower
    # (check_a_window_uikit_carries_through_a_turn_is_placed_again).
    near = _swift_member(src, "    nonisolated static func isWhereItWouldBePut(centre: CGPoint, at: CGPoint,")
    inplace = _swift_member(src, "    private static func isInPlace(_ w: UIWindow, at: CGPoint, turn: CGAffineTransform) -> Bool {")
    check("a window already turned and centred is not placed again",
          ("if !resizes, isInPlace(w, at: at, turn: resting(w)) { return }" in place,
           "abs(now.a - turn.a) < 1e-6" in near,
           "abs(centre.x - at.x) < 0.01 && abs(centre.y - at.y) < 0.01" in near,
           "isWhereItWouldBePut(centre: drawnMiddle(w) ?? w.center, at: at, transform: w.transform, turn: turn)"
           in inplace,
           "let at = fitted(w).centre" in place,
           place.index("{ return }") < place.index("layout(w, resizing: resizing)")),
          (True, True, True, True, True, True))


@tier("anywhere")
def check_a_turn_on_furniture_is_taken_back() -> None:
    """Furniture turned for the landscape screen loses the turn once the app
    turns out to turn itself.

    An app that names only landscape in its plist and has no view controller is
    given the landscape screen at boot, and the settle turns the view that
    fills its window a quarter. When its -layoutSubviews then sets the status
    bar to landscape, reconsiderGuestRotation decides it turns its own world,
    and the window goes back to the upright screen with the whole window
    turned. A view that kept its own turn as well hangs half off the window,
    and the safe area change from that lays it out a second time.
    """
    print("\na turn on furniture is taken back")
    src = read_source("ios32/GuestChrome.swift")
    body = src[src.index("private static func turnWhatTheWindowKept("):]
    body = body[:body.index("/// Which of a window's subviews the turn above is for")]
    check("turned furniture is remembered",
          ("turnedFurniture.add(v)" in body,
           "private static let turnedFurniture = NSHashTable<UIView>.weakObjects()" in src),
          (True, True))
    check("...and loses its turn when the app turns itself after all",
          ("if Ios32Runtime.guestTurnsItself() {" in body,
           "turnFurniture(v, to: 0, in: w)" in body,
           0 < body.find("turnFurniture(v, to: 0, in: w)") < body.index("for v in kept {")),
          (True, True, True))
    # A window the guest raises is placed inside its own send, and a weak
    # table reads back what it finds as a retain and an autorelease, into the
    # guest's pool otherwise.
    check("...the weak list of it asked and written in pools of its own",
          ("autoreleasepool {\n                for v in w.subviews where turnedFurniture.contains(v) {"
           in body, "autoreleasepool { turnedFurniture.add(v) }" in body),
          (True, True))


@tier("anywhere")
def check_a_walk_that_leaves_the_app_is_brought_back() -> None:
    """A press that puts another app in front is followed by the launcher's return.

    A text view's link opens in Safari and directions go to Maps, neither
    through the guest's openURL:; the launcher is suspended in the background
    and the walk ends as no-progress.
    """
    print("\na walk that leaves the app is brought back")
    walk = read_source("ios32/GuestCrawler.swift")
    driver = read_source("tools/compat/crawl.py")
    check("the walk says when the launcher goes to the background",
          ("forName: UIApplication.didEnterBackgroundNotification" in walk,
           'self.emit(["event": "left", "step": self.step])' in walk),
          (True, True))
    def method(cls: str) -> str:
        body = driver[driver.index(cls):]
        body = body[body.index("    def bring_back(self, host: str) -> None:"):]
        return body[:body.index("\n\n")]
    back, box = method("class Simctl("), method("class Simbox:")
    check("the driver activates the running launcher again rather than restarting it",
          ('elif ev.get("event") == "left":' in driver,
           "sim.bring_back(args.host)" in driver,
           'self.simctl("launch", self.udid, host)' in back,
           "--terminate-running-process" in back.split('"""')[-1],
           'self.boxed(self.x86sim("launch", host))' in box,
           "--terminate-running-process" in box.split('"""')[-1]),
          (True, True, True, False, True, False))


@tier("anywhere")
def check_the_walk_presses_a_web_pages_links() -> None:
    """The links of a page are things to press, and each page is a screen.

    A guest that is one web view with a toolbar had the toolbar's buttons
    pressed and the middle of the page, and was given up on at its first page:
    the walk reads views, and a page is one. The links are read by a script in
    a world the page does not share. Not pressed: what is in a form, which may
    be sent to somebody, and what leaves for the phone, the mail or a store.
    """
    print("\nthe walk presses a web page's links")
    walk = read_source("ios32/GuestCrawler.swift")
    script = walk[walk.index('private static let linksOnPage = """'):]
    script = script[:script.index("})()")]
    links = walk[walk.index("    private func addLinks(to snap: inout Snapshot) async {"):]
    links = links[:links.index("\n    }\n")]
    ask = walk[walk.index("    private static func ask(_ page: WKWebView,"):]
    ask = ask[:ask.index("\n    }\n")]
    check("the pages the walk can press into are asked, before the screen has its name",
          ("if let page = v as? WKWebView { snap.pages.append((page, w)) }" in walk,
           walk.index("await addLinks(to: &snap)") < walk.index("let key = stateKey(snap, picture: picture)"),
           'snap.tree += "page:" + name + ";"' in links),
          (True, True, True))
    check("what is in a form is not offered, nor what leaves for another app",
          ("e.closest('form')" in script,
           all(f"{w}" in script for w in ("tel", "mailto", "sms", "itms", "(itunes|apps|phobos)"))),
          (True, True))
    check("...nor what something else covers, or a word the walk never presses",
          ("document.elementFromPoint(x, y)" in script,
           "!done.contains($0.key) && !Self.dangerous($0.label)" in walk), (True, True))
    check("a page is asked in a world of the walk's own, and for two seconds",
          ("in: .defaultClient" in ask, "deadline: .now() + 2) { answer(nil) }" in ask), (True, True))


@tier("anywhere")
def check_a_drawn_menu_is_pressed_twice_over() -> None:
    """Where each place on a drawn screen was pressed once and none led on, two presses.

    A menu a game draws takes the first touch as a choice and the second as
    the answer. The walk pressed each place once, moved the frame from item
    to item, and ended at a role-playing game's choice of language.
    """
    print("\na drawn menu is pressed twice over")
    walk = read_source("ios32/GuestCrawler.swift")
    loop = walk[walk.index("            var pick = choose(snap, key)\n"):]
    check("only when there is nothing else to press here and no way back, before the app is started again",
          ("            if pick == nil, !young(key) {\n"
           "                pick = chooseTwice(snap, key)\n" in loop,
           loop.index("chooseTwice(snap, key)") < loop.index("await restart()")), (True, True))
    check("...the second press only where the first left the place as it was",
          "                await pause(0.6)\n"
          '                if stillThere(pick) { via += ", " + (await press(pick)) }\n' in loop, True)
    twice = walk[walk.index("    private func chooseTwice("):]
    twice = twice[:twice.index("\n    }\n")]
    check("...four places to a screen, each once, and none that buys or deletes",
          ("guard done.count < 4 else { return nil }" in twice,
           "Self.pressedByPlace(c.kind) && !Self.dangerous(c.label)" in twice,
           "&& !done.contains { hypot($0.x - c.point.x, $0.y - c.point.y) < 12 }" in twice),
          (True, True, True))


@tier("anywhere")
def check_a_view_in_front_of_a_modal_is_pressed() -> None:
    """The walk offers what the guest put in front of a presentation.

    With something presented, only views under the presented view were
    offered. A view the guest adds to the same window above the transition
    view takes the touches first on a device (a game network's dashboard
    over a game's modal), and the walk could never press it.
    """
    print("\na view in front of a modal is pressed")
    walk = read_source("ios32/GuestCrawler.swift")
    snap = walk[walk.index("private func snapshot(candidates collect: Bool = true) -> Snapshot {"):]
    snap = snap[:snap.index("\n    }\n")]
    fn = walk[walk.index("private func walk(_ v: UIView, in w: UIWindow, depth: Int, interactive: Bool,"):]
    fn = fn[:fn.index("\n    }\n")]
    check("the window's subviews above the presented view's are offered with it",
          ("while let up = top.superview, up !== w { top = up }" in snap,
           "aboveModal = Array(w.subviews[(at + 1)...])" in snap,
           "above: modalWindow === w ? aboveModal : []" in snap,
           "let inside = insideModal || v === modal || above.contains(where: { $0 === v })" in fn,
           "above: depth == 0 ? above : []" in fn),
          (True, True, True, True, True))


@tier("anywhere")
def check_an_alert_in_front_is_answered_again() -> None:
    """A screen whose alert's buttons were all pressed before presses one again.

    The screen key is the tree and the modal, so an alert that comes back is
    the screen it was, with its one button already tried. A store that says
    "Okay" after each unlock it cannot buy raises the same alert each time; the
    walk waited out its dwell in front of the third one and ended as exhausted.
    """
    print("\nan alert in front is answered again")
    walk = read_source("ios32/GuestCrawler.swift")
    fn = walk[walk.index("private func choose(_ snap: Snapshot, _ key: String) -> Candidate? {"):]
    fn = fn[:fn.index("\n    }\n")]
    gate = fn.index("if !exhausted.contains(key) {")
    fresh = fn.index("return pool[Int(next() % UInt64(pool.count))]")
    again = fn.index("let answers = snap.candidates.filter { $0.kind == .alert && !Self.dangerous($0.label) }")
    back = fn.index("if (backs[key] ?? 0) < 3, let back = snap.candidates.first(where: { $0.back }) {")
    check("an alert's buttons are offered again once nothing new is left, before a way back, "
          "and not on an exhausted screen",
          (gate < fresh < again < back,
           fn.count("if !exhausted.contains(key) {"),
           fn[again:back].count("}") >= 2,
           "return answers[Int(next() % UInt64(answers.count))]" in fn[again:back]),
          (True, 1, True, True))


@tier("anywhere")
def check_a_restarted_walk_does_not_wait_for_the_launch_to_return() -> None:
    """A walk started again begins without the launch's return, as the first did.

    An app whose launch is its main loop never returns from
    -applicationDidFinishLaunching:, so the completion model.launch runs is
    not run until the session ends. The first walk of such an app is begun by
    the autolaunch's fallback; restart() awaited the completion alone, and the
    second walk waited for the end of the session it was to walk while the
    crawl counted five quiet minutes and called it no progress. restart()
    races the completion against the same wait, for the app still running,
    and resumes its continuation once whichever comes first.
    """
    print("\na restarted walk does not wait for the launch to return")
    walk = read_source("ios32/GuestCrawler.swift")
    fn = walk[walk.index("private func restart() async -> Bool {"):]
    fn = fn[:fn.index("\n    }\n")]
    check("the launch's completion is not handed the continuation itself",
          ("model.launch(app, then: { done.resume() })" in fn,
           "model.launch(app, then: once)" in fn), (False, True))
    once = fn[fn.find("let once = {"):fn.find("model.launch(app, then: once)")]
    check("the continuation is resumed once, whoever asks",
          ("guard !resumed else { return }" in once,
           -1 < once.find("resumed = true") < once.find("done.resume()"),
           fn.count("done.resume()")), (True, True, 2))
    late = fn[fn.find("DispatchQueue.main.asyncAfter(deadline: .now() + GuestCrawler.launchFallback)"):]
    check("the wait the first walk had is raced against it, for the app that is still the one running",
          ("guard let model, model.running === app, Ios32Runtime.isRunning() else { return }"
           in late, -1 < late.find("Ios32Runtime.isRunning()") < late.find("once()")),
          (True, True))
    model = read_source("ios32/LauncherModel.swift")
    check("...and it is one number for both walks",
          ("static let launchFallback: TimeInterval = 45" in walk,
           "DispatchQueue.main.asyncAfter(deadline: .now() + GuestCrawler.launchFallback) {\n"
           "                [weak self] in\n"
           "                guard let self, self.running != nil, Ios32Runtime.isRunning() else { return }\n"
           "                GuestCrawler.start(model: self, app: app, spec: spec)" in model,
           ".now() + 45)" in model), (True, True, False))


@tier("anywhere")
def check_a_big_guest_tap_view_is_a_grid() -> None:
    """A big view whose taps the guest's own code answers is a drawn menu too.

    A guest's picker can be a view with a tap recognizer over a scroll view
    of CALayer cards. Offered only as itself, at its middle, it was named by the
    first text inside it, a purchase control's, which is never pressed, and the
    walk had nothing on its first screen. Decided by the recognizer's target
    and action, not the view's class: today's UIKit puts recognizers of its own
    on every window and table, the guest's subclasses included, and a grid over
    each of those would be a grid over 40 apps' whole windows.
    """
    print("\na big guest tap view is a grid")
    walk = read_source("ios32/GuestCrawler.swift")
    arm = walk[walk.index("$0.isEnabled && ($0 is UITapGestureRecognizer || $0 is UILongPressGestureRecognizer)"):]
    arm = arm[:arm.index("} else if Self.handlesItsOwnTouches(type(of: v))")]
    fn = walk[walk.index("private static func guestAnswersTaps(on v: UIView) -> Bool {"):]
    fn = fn[:fn.index("\n    }\n")]
    check("the gesture arm adds a grid for a big view after the view itself, when the guest answers its taps",
          (arm.index("add(.gesture, Self.label(of: v), at: centre)") < arm.index("grid(.custom)"),
           "seen.width * seen.height >= w.bounds.width * w.bounds.height / 4," in arm,
           "Self.guestAnswersTaps(on: v) || " in arm,
           "isGuestClass(type(of: v))" in arm),
          (True, True, True, False))
    check("...read from the recognizer's targets: a guest action on the target's class",
          ('class_getInstanceVariable(UIGestureRecognizer.self, "_targets")' in fn,
           'class_getInstanceVariable(kind, "_target")' in fn,
           'class_getInstanceVariable(kind, "_action")' in fn,
           "if guestImplements(targetClass, action) { return true }" in fn,
           "guestImplements(cls, #selector(UIResponder.touchesBegan(_:with:)))" in walk),
          (True, True, True, True, True))


@tier("anywhere")
def check_a_big_tap_view_that_reads_its_touches_is_a_grid() -> None:
    """A big view with a tap recognizer whose class reads its own touches is a grid too.

    The walk asks whether a view has a tap recognizer before it asks whether
    the view's class takes its own touches, and today's UIKit puts tap
    recognizers of its own on every window. A game whose window is a
    subclass that takes -touchesBegan: and draws the whole screen into one
    picture came to the recognizer arm, where a grid is offered only when the
    guest's code answers the recognizer, and was offered at its middle alone.
    A game that asks "Sound on?" with the yes and the no to either side
    waited for an answer the walk never gave.

    The recognizer arm offers the grid when the guest answers the taps or the
    view's class wrote the touch methods itself -- not for any guest class,
    which would be a grid over every app's window.
    """
    print("\na big tap view that reads its own touches is a grid")
    walk = read_source("ios32/GuestCrawler.swift")
    arm = walk[walk.index("$0.isEnabled && ($0 is UITapGestureRecognizer || $0 is UILongPressGestureRecognizer)"):]
    arm = arm[:arm.index("} else if Self.handlesItsOwnTouches(type(of: v))")]
    check("the gesture arm offers the grid for either, on a big view, after the view itself",
          ("if seen.width * seen.height >= w.bounds.width * w.bounds.height / 4,\n"
           "                   Self.guestAnswersTaps(on: v) || Self.handlesItsOwnTouches(type(of: v)) {\n"
           "                    grid(.custom)" in arm,
           arm.index("add(.gesture, Self.label(of: v), at: centre)") < arm.index("grid(.custom)"),
           arm.count("grid("), "controllerReadsTouches" in arm, "isGuestClass" in arm),
          (True, True, 1, False, False))
    fn = walk[walk.index("private static func handlesItsOwnTouches(_ cls: AnyClass) -> Bool {"):]
    fn = fn[:fn.index("\n    }\n")]
    impl = walk[walk.index("private static func guestImplements(_ cls: AnyClass, _ selector: Selector) -> Bool {"):]
    impl = impl[:impl.index("\n    }\n")]
    check("...its own touches: a guest class that wrote touchesBegan or touchesEnded itself",
          ("guestImplements(cls, #selector(UIResponder.touchesBegan(_:with:)))" in fn,
           "guestImplements(cls, #selector(UIResponder.touchesEnded(_:with:)))" in fn,
           "guard isGuestClass(cls) else { return false }" in impl,
           "!= class_getMethodImplementation(base, selector)" in impl),
          (True, True, True, True))


@tier("mac")
def check_the_only_drawn_screen_is_pressed_to_the_last() -> None:
    """A drawn screen that is all the walk has found is not given up on early.

    Six presses that change nothing give up on a screen, so that another is
    tried. On a game's title screen there is no other: the coarse grid was
    pressed, the close one over the small buttons was not, and the app was
    started again to the same screen, already given up on. Half the games that
    ended with one screen ended so.
    """
    print("\nthe only drawn screen is pressed to the last")
    walk = read_source("ios32/GuestCrawler.swift")
    fn = walk[walk.index("private func allThereIsToPress(_ snap: Snapshot) -> Bool {"):]
    fn = fn[:fn.index("\n    }\n")]
    check("it is one that is mostly drawn, with no more than one other found",
          "visits.count < 3 && snap.glShare >= 0.5" in fn, True)
    turns = _swift_member(walk, "    private func turnsBack() -> Bool {")
    why, said = _run_swift_on_catalyst(
        "var visits: [String: Int] = [:]\nvar exhausted: Set<String> = []\nvar turnedBack = false\n"
        + turns.replace("private func", "func")
        + """
func walk(_ screens: Int, _ gaveUp: Int) -> String {
    visits = Dictionary(uniqueKeysWithValues: (0..<screens).map { ("\\($0)", 1) })
    exhausted = Set((0..<gaveUp).map { "\\($0)" })
    turnedBack = false
    let first = turnsBack(), left = exhausted.count
    exhausted = ["again"]
    return "\\(first) \\(left) \\(turnsBack())"
}
print("few | \\(walk(3, 2))")
print("many | \\(walk(6, 2))")
print("none given up | \\(walk(3, 0))")
""")
    check("a walk at its end goes back, once, to what it gave up on, where it has found few screens",
          (why, said), ("", {"few": "true 0 false", "many": "false 2 false", "none given up": "false 0 true"}))
    check("...once there is no other way on, and gives up on no screen after it",
          ("if restartsLeft > 0, await restart() { continue }\n                if turnsBack() { continue }\n"
           '                return await finish("exhausted")\n' in walk, "turnedBack || " in fn), (True, True))
    check("...and is the one screen `stuck` presses do not exhaust",
          "if unchanged >= config.stuck && !young(key) && !allThereIsToPress(snap) {\n"
          "                exhausted.insert(key)" in walk and walk.count("exhausted.insert(key)") == 1, True)


# The walk's choice over three small apps: a table of what each part of a screen
# leads to, walked with the walk's own `choose` and `Ways` until it has nothing
# to press. A part with "<" is a way back.
_WAYS_SWIFT = r"""
import CoreGraphics
enum Kind: String { case alert, control, text, custom, gl
    var rank: Int { self == .alert ? 0 : self == .control ? 1 : self == .text ? 6 : 7 } }
struct Candidate { let key: String; let kind: Kind; let label: String; let point: CGPoint; let back: Bool }
struct Snapshot { var candidates: [Candidate] = [] }
final class Walk {
    var tried: [String: Set<String>] = [:], wordsPressed: [String: [CGPoint]] = [:]
    var backs: [String: Int] = [:], exhausted: Set<String> = [], ways = Ways()
    static func pressedByPlace(_ k: Kind) -> Bool { false }
    static func dangerous(_ s: String) -> Bool { false }
    static func gridIsDue(_ done: Set<String>) -> Bool { false }
    func next() -> UInt64 { 0 }
CHOOSE
    func through(_ app: [String: [(String, String)]], from start: String, givenUp: Set<String> = []) -> String {
        var here = start, out: [String] = []
        exhausted = givenUp
        while out.count < 40 {
            ways.arrive(at: here)
            let snap = Snapshot(candidates: app[here]!.map {
                Candidate(key: $0.0, kind: .control, label: $0.0, point: .zero, back: $0.0.hasPrefix("<")) })
            guard let pick = choose(snap, here) else { break }
            tried[here, default: []].insert(pick.key)
            ways.press(pick.key, on: here)
            if pick.back { backs[here, default: 0] += 1 }
            out.append(pick.key)
            here = app[here]!.first { $0.0 == pick.key }!.1
        }
        return out.joined(separator: " ")
    }
}
// A title with one button, over a board whose menu button leaves it.
let board = ["title": [("start", "board")],
             "board": [("menu", "title"), ("a", "board"), ("b", "board"), ("c", "board")]]
print("a board | " + Walk().through(board, from: "title"))
print("a board given up on | " + Walk().through(board, from: "title", givenUp: ["board"]))
// What is left lies two screens on, and the way through the first is longer.
let deep = ["title": [("play", "mode")],
            "mode": [("far", "hall"), ("near", "level")],
            "hall": [("door", "title")],
            "level": [("quit", "title"), ("x", "level")]]
print("two screens on | " + Walk().through(deep, from: "title"))
// A way is followed by where it led last.
var w = Ways()
w.see(3, on: "b"); w.press("p", on: "a"); w.arrive(at: "b")
let first = w.on(from: "a", by: ["q", "p"], givenUp: []).map(String.init) ?? "none"
print("given up on | " + (w.on(from: "a", by: ["q", "p"], givenUp: ["b"]).map(String.init) ?? "none"))
w.press("p", on: "a"); w.arrive(at: "c")
let moved = w.on(from: "a", by: ["q", "p"], givenUp: []).map(String.init) ?? "none"
w.press("p", on: "a"); w.arrive(at: "b"); w.press("p", on: "a"); w.arrive(at: "a")
let nowhere = w.on(from: "a", by: ["q", "p"], givenUp: []).map(String.init) ?? "none"
print("led | \(first) \(moved) \(nowhere)")
// The second of two parts leads there, through a screen between.
var two = Ways()
for (part, from, to) in [("p", "a", "hall"), ("q", "a", "yard"), ("r", "yard", "b")] {
    two.press(part, on: from); two.arrive(at: to)
}
two.see(1, on: "b")
print("by the second | " + (two.on(from: "a", by: ["p", "q"], givenUp: []).map(String.init) ?? "none"))
var again = Ways()
again.see(3, on: "b"); again.press("p", on: "a"); again.startOver(); again.arrive(at: "b")
print("across a restart | " + (again.on(from: "a", by: ["p"], givenUp: []).map(String.init) ?? "none"))
"""


@tier("mac")
def check_the_walk_goes_back_to_what_it_left() -> None:
    """A walk with nothing to press presses what led to a screen that has something.

    A puzzle's title has one button, and the board it opens has a button back
    to the title. The walk pressed the one, the other, and was over after five
    presses with the whole board unpressed.
    """
    print("\nthe walk goes back to what it left")
    walk = read_source("ios32/GuestCrawler.swift")
    choose = _swift_member(walk, "    private func choose(_ snap: Snapshot, _ key: String) -> Candidate? {")
    ways = _swift_member(walk, "    struct Ways {")
    why, said = _run_swift_on_catalyst(
        ways + _WAYS_SWIFT.replace("CHOOSE", choose.replace("private func", "func")))
    check("the program ran", why, "")
    check("a board left by its menu button is gone back to, and pressed to the last",
          said.get("a board"), "start menu start a b c")
    check("...and one that was given up on is not",
          (said.get("a board given up on"), said.get("given up on")), ("start", "none"))
    check("...by the part that leads there, whichever it is",
          said.get("by the second"), "1")
    check("what lies further on is gone to through the screens between, the short way",
          said.get("two screens on"), "play far door play near quit play near x")
    check("a press that leads elsewhere now, or nowhere, is no way there any more",
          said.get("led"), "1 none none")
    check("what comes after the app was started again is no press's doing",
          said.get("across a restart"), "none")
    run = walk[walk.index("private func run() async {"):walk.index("private var alive: Bool {")]
    check("the walk notes each screen it comes to and each press, and forgets one at a restart",
          (_in_order(run, "visits[key, default: 0] += 1", "ways.arrive(at: key)", "choose(snap, key)",
                     "ways.press(pick.key, on: key)", "await press(pick)"),
           "ways.startOver()" in _swift_member(walk, "    private func restart() async -> Bool {")),
          (True, True))


@tier("anywhere")
def check_a_screenshot_answer_names_its_request() -> None:
    """The walk takes only the driver's answer to the request it just made.

    Answers named the step. The step stays the same while a young screen is
    waited on and across a restart, so the last answer, still in the file,
    was taken at once: a game's first screen after its restart was keyed by the
    picture taken while the app was being closed, with the launcher's own words
    offered as words to press.
    """
    print("\na screenshot answer names its request")
    walk = read_source("ios32/GuestCrawler.swift")
    shot = walk[walk.index("    private func screenshot(_ snap: Snapshot) async"):]
    shot = shot[:shot.index("\n    }\n") + 6]
    driver = read_source("tools/compat/crawl.py")
    answer = driver[driver.index('elif ev.get("event") == "shot":'):]
    answer = answer[:answer.index('(crawl / "ack").write_text(answer)')]
    check("each request carries a number of its own and only that number's answer is taken",
          ("shotsAsked += 1" in shot,
           '"shot": ticket' in shot,
           "Int(first) == ticket" in shot,
           "Int(first) == step" in shot),
          (True, True, True, False))
    check("the driver answers with the request's number, and with the step for an older walk",
          ('ticket = ev.get("shot", step)' in answer,
           answer.count("{ticket}"),
           "{step} {" in answer or 'f"{step}\\n"' in answer),
          (True, 2, False))


@tier("anywhere")
def check_a_gl_screen_is_told_by_where_the_guest_drew() -> None:
    """Two GL screens are told apart by the guest's picture, cell by cell.

    The hash was of the whole screen, shrunk by sips to 9x8. An app scaled into
    the middle of the scene has black on both sides, which fixed half the bits,
    and sips's shrink takes a few pixels per cell: a game's menu and its rules
    page came out the same hash, the walk took the rules page for the menu with
    everything on it pressed, and ended having never pressed Play.
    """
    print("\na GL screen is told by where the guest drew")
    from tools.compat import crawl  # noqa: PLC0415
    # A 90x40 scene, the guest in its middle third: black either side, and on
    # the right a bright close button of the launcher's own.
    def scene(middle):
        rows = []
        for y in range(40):
            row = [0.0] * 30 + [middle(x, y) for x in range(30)] + [0.0] * 30
            if y < 6:
                row[80:86] = [255.0] * 6
            rows.append(row)
        return rows
    menu = scene(lambda x, y: 230.0 if x < 12 else 60.0)
    rules = scene(lambda x, y: 40.0 if y < 6 or y > 33 else 200.0)
    box = crawl.content_box([30, 0, 30, 40], [90, 40], 90, 40)
    check("the drawn surface's points become the picture's pixels, the whole without one",
          (box, crawl.content_box(None, [90, 40], 90, 40),
           crawl.content_box([30, 0, 30, 40], [180, 80], 90, 40),
           crawl.content_box([500, 0, 30, 40], [90, 40], 90, 40)),
          ((30, 0, 60, 40), (0, 0, 90, 40), (15, 0, 30, 20), (0, 0, 90, 40)))
    whole = (0, 0, 90, 40)
    def apart(a, b, at):
        ga, gb = crawl.box_grid(a, at), crawl.box_grid(b, at)
        flat_a = [v for line in ga for v in line]
        flat_b = [v for line in gb for v in line]
        return (bin(crawl.difference_hash(ga) ^ crawl.difference_hash(gb)).count("1"),
                round(sum(abs(p - q) for p, q in zip(flat_a, flat_b)) / len(flat_a)))
    check("the cells are means of where the guest drew, and its edges are not in them",
          (crawl.box_grid(menu, box)[0][:4], crawl.box_grid(menu, box)[0][-2:],
           max(v for line in crawl.box_grid(rules, box) for v in line)),
          ([230.0, 230.0, 230.0, 230.0 * 2 / 3 + 60.0 / 3], [60.0, 60.0], 200.0))
    check("...and so a menu and its rules page are far apart there, and the black either side "
          "is two thirds of what the whole screen's cells would compare",
          (apart(menu, rules, box)[1] > 14,
           apart(menu, rules, box)[1] > 2 * apart(menu, rules, whole)[1]),
          (True, True))
    check("the 64 bits are each cell against the one to its right, by row",
          (crawl.difference_hash([[3, 2, 1, 0, 0, 0, 0, 0, 0]] + [[0] * 9] * 7) >> 56,
           crawl.difference_hash([[0] * 9] * 8)),
          (0b11100000, 0))
    driver = read_source("tools/compat/crawl.py")
    answer = driver[driver.index('elif ev.get("event") == "shot":'):]
    answer = answer[:answer.index('(crawl / "ack").write_text(answer)')]
    check("the driver answers with the grid of where the guest drew, shrunk by averaging",
          ('picture(path, ev.get("content"), ev.get("screen", []))' in answer,
           'answer = f"{ticket} {bits:016x} {grid}\\n"' in answer,
           '"-z", "8", "9"' in driver,
           'def picture_hash(' in driver),
          (True, True, False, False))

    walk = read_source("ios32/GuestCrawler.swift")
    shot = walk[walk.index("    private func screenshot(_ snap: Snapshot) async"):]
    shot = shot[:shot.index("\n    }\n") + 6]
    key = walk[walk.index("    private func stateKey(_ snap: Snapshot, picture: Picture?) -> String {"):]
    key = key[:key.index("\n    }\n")]
    alike = walk[walk.index("        func alike(_ other: Picture) -> Bool {"):]
    alike = alike[:alike.index("\n        }\n")]
    check("the walk sends the drawn surface in the scene's points and reads the grid back",
          ("let f = view.convert(view.bounds, to: scene.screen.coordinateSpace)" in shot,
           'asked["content"] = [Double(f.minX), Double(f.minY), Double(f.width), Double(f.height)]'
           in shot,
           "Picture(hash: parts[1], grid: parts.count > 2 ? parts[2] : nil)" in shot,
           "self.grid = cells.count == 72 ? cells : nil" in walk),
          (True, True, True, True))
    check("...and two pictures are one screen by their cells' mean difference, the bits only without grids",
          ("<= 14 * a.count" in alike,
           alike.index("if let a = grid, let b = other.grid {")
           < alike.index("return (hash ^ other.hash).nonzeroBitCount <= 10"),
           "known.firstIndex(where: { $0.alike(picture) })" in key,
           "nonzeroBitCount" in key),
          (True, True, True, False))
    check("...and a second screen whose first picture has the same hash has a key of its own",
          ('let shared = known[..<at].contains { $0.hash == first.hash }' in key,
           '(shared ? "." + String(at) : "")' in key),
          (True, True))
    check("a drawn page's way back is read whatever its length; a long title is not",
          (crawl.pressable_text("Return To Menu", 0.9), crawl.pressable_text("Back to Main Menu", 0.9),
           crawl.pressable_text("PLAY", 0.9), crawl.pressable_text("Return of the Long Title", 0.9),
           crawl.pressable_text("LONG TITLE 3D", 0.9), crawl.pressable_text("Return To Menu", 0.1),
           crawl.pressable_text("12", 0.9)),
          (True, True, True, False, False, False, False))


@tier("anywhere")
def check_a_slow_screenshot_is_waited_on_longer() -> None:
    """A driver that has answered is waited on longer after a miss, not given up on.

    Two answers that came after eight seconds each, while a GL game busy on
    every core was finishing its load, ended the pictures for the rest of the
    walk, and its menus were all one screen from then on.
    """
    print("\na slow screenshot is waited on longer")
    walk = read_source("ios32/GuestCrawler.swift")
    shot = walk[walk.index("    private func screenshot(_ snap: Snapshot) async"):]
    shot = shot[:shot.index("\n    }\n") + 6]
    check("each miss lengthens the next wait, up to four times the first",
          "let deadline = Date().addingTimeInterval(config.shot * Double(min(shotsMissed + 1, 4)))"
          in shot, True)
    check("...an answer is counted as the driver being there",
          shot.index("shotsAnswered += 1") > shot.index("if let first = parts.first, Int(first) == ticket {"),
          True)
    check("...and the asking ends after two misses with no answer ever, four once there was one",
          ("if shotsAnswered == 0 ? shotsMissed >= 2 : shotsMissed >= 4 {" in shot,
           "if shotsMissed >= 2 {" in shot),
          (True, False))


@tier("anywhere")
def check_a_press_is_aimed_at_what_is_still_there() -> None:
    """A pick that went away while the screenshot was taken is not pressed.

    The walk reads the screen, waits for the driver's picture of it, and
    presses from what it read. The picture takes a second and a half on a
    quiet host and several seconds on a busy one, and a guest that hides its
    toolbars three seconds after showing them had hidden them by then: every
    press meant for a toolbar button landed on the page under it, and the
    crawl saw two screens where it had seen thirteen and forty-one, on the
    same build, when the pictures came back sooner. So a pick is pressed only
    while what it was read from is still where it was read; one that is not
    marks the screen as one that does not last as long as its picture, and
    the next time that screen comes it is pressed as soon as it holds still,
    with the words of its first picture.
    """
    print("\na press is aimed at what is still there")
    walk = read_source("ios32/GuestCrawler.swift")
    run = walk[walk.index("    private func run() async {"):]
    run = run[:run.index("\n    }\n")]
    chosen = run.index("guard let pick else {")
    gate = run.index("if fleeting[key] == nil, !stillThere(pick) {")
    tried = run.index("tried[key, default: []].insert(pick.key)")
    pressed = run.index("var via = await press(pick)")
    skip = run[gate:tried]
    check("the pick is looked for again after it is chosen and before anything counts it pressed",
          chosen < gate < tried < pressed, True)
    check("...and one that has gone is not pressed: the screen is remembered with its words, "
          "and the walk goes round without a step",
          ("fleeting[key] = seen" in skip, "continue" in skip, "step += 1" in skip,
           "await press(" in skip),
          (True, True, False, False))
    shot = run[run.index("var snap = snapshot()"):run.index("let read = addWords(seen, to: &snap)")]
    check("a screen that went by itself is read without waiting for a picture, "
          "where its tree alone is its key",
          ("let kept = snap.glShare < 0.5 ? fleeting[stateKey(snap, picture: nil)] : nil" in shot,
           "if kept == nil { shot = await screenshot(snap) }" in shot,
           "await screenshot(snap)" in shot.replace("if kept == nil { shot = await screenshot(snap) }", "")),
          (True, True, False))
    there = walk[walk.index("    private func stillThere(_ c: Candidate) -> Bool {"):]
    there = there[:there.index("\n    }\n")]
    check("what is still there is in its window, shown and taking touches up to the window, "
          "and under the point",
          ("windows().contains(where: { $0 === w })" in there,
           "if u.isHidden || u.alpha <= 0.01 || !u.isUserInteractionEnabled { return false }" in there,
           "return up === w && v.convert(v.bounds, to: w).contains(c.point)" in there),
          (True, True, True))
    check("...and is only read: nothing is set and nothing is sent to the guest",
          (re.search(r"\.\w+\s*=[^=]", there.replace("var up: UIView? = v", "")) is None,
           "perform" in there, "hitTest" in there),
          (True, False, False))


@tier("anywhere")
def check_a_press_waits_for_the_guests_animations() -> None:
    """The walk presses once the guest's animations have ended, not only once its tree holds.

    The tree the walk reads is the model's, where an animation puts things from
    its first frame, so a page sliding in reads as still while it slides, and
    UIKit gives a view an animation without .allowUserInteraction is moving no
    touches. A guest began animations of 1.5 and 3 seconds when its board was
    tapped; the walk pressed a button on the arriving page 2.5 seconds after
    the tap, nothing happened, and it ended in a page it could not leave after
    22 presses and 8 screens. Waiting for the animations, the same button
    opened its page and the walk saw 19 screens in 44 presses.
    """
    print("\na press waits for the guest's animations")
    walk = read_source("ios32/GuestCrawler.swift")
    settle = walk[walk.index("    private func settle() async {"):]
    settle = settle[:settle.index("\n    }\n")]
    still = settle.index("} else if Date().timeIntervalSince(since) >= config.settle {")
    asked = settle.index("guard animating() else { return }")
    capped = settle.index("if Date().timeIntervalSince(still) >= config.motion {")
    check("once the tree has held for settle, the walk asks whether an animation is still running, "
          "and presses at once when none is",
          still < asked < capped, True)
    check("...waits at most motion seconds after the tree held, says so when it gives up, "
          "and a tree that moves again starts the count again",
          ("\"event\": \"note\"" in settle[capped:], "stillAt = nil" in settle,
           "while Date().timeIntervalSince(start) < config.patience {" in settle),
          (True, True, True))
    config = walk[walk.index("    struct Config {"):walk.index("        var asJSON: [String: Any] {")]
    check("motion is a setting, three seconds unless the crawl says otherwise, and on the start line",
          ("var motion = 3.0" in config,
           'case "motion": motion = Double(kv[1]) ?? motion' in config,
           '"motion": motion' in walk,
           "///     motion " in walk),
          (True, True, True, True))
    anim = walk[walk.index("    private func animating() -> Bool {"):]
    anim = anim[:anim.index("\n    }\n")]
    check("an animation that repeats, or lasts ten seconds or more, is not waited for",
          ("if a.repeatCount > 1 || a.repeatDuration > 0 { continue }" in anim,
           "if length >= 10 { continue }" in anim),
          (True, True))
    check("...one left on its layer after its time is over, and one not yet begun is",
          ("if layer.convertTime(now, from: nil) < a.beginTime + length { return true }" in anim,
           "if a.beginTime == 0 { return true }" in anim),
          (True, True))
    check("...the guest's windows are the ones looked through, every layer below them, a bounded number",
          ("windows().map(\\.layer)" in anim, "layer.sublayers" in anim, "looked < 20_000" in anim),
          (True, True, True))
    check("...and it only reads: no layer is changed and the guest is not asked",
          (re.search(r"\b(layer|a)\.\w+\s*=[^=]", anim) is None,
           "removeAnimation" in anim, "perform" in anim),
          (True, False, False))


@tier("anywhere")
def check_a_popover_is_left_by_a_tap_outside_it() -> None:
    """The walk's way back from a popover is a tap outside it.

    A page in a popover was a link and the bar UIKit puts at the top, both
    pressed; nothing in it was a way back, so the walk sat out its dwell in
    front of it and started the app again.
    """
    print("\na popover is left by a tap outside it")
    walk = read_source("ios32/GuestCrawler.swift")
    snap = walk[walk.index("    private func snapshot(candidates collect: Bool = true) -> Snapshot {"):]
    snap = snap[:snap.index("\n    }\n")]
    offer = snap.index("if collect, let shown = modalShown, shown.modalPresentationStyle == .popover,")
    check("the topmost presented controller is kept with its view and window",
          ("modalShown = shown" in snap,
           snap.index("modalShown = shown") < snap.index("snap.modal = Self.name(of: shown)")),
          (True, True))
    check("...and a popover the guest lets go of offers the tap outside as its way back",
          ("!shown.isModalInPresentation, let w = shown.viewIfLoaded?.window ?? modalWindow," in snap,
           "let at = Self.outside(shown.view, in: w)" in snap,
           'key: "control|outside|\\(snap.modal)", kind: .control, label: "outside the popover",' in snap,
           "cls: \"popover\", window: w, point: at, view: nil, back: true, alert: nil," in snap),
          (True, True, True, True))
    check("...before an alert in front takes the candidates over",
          offer < snap.index("if collect, let alert = Self.alert(in: modalRoot) {"), True)
    out = walk[walk.index("    private static func outside(_ content: UIView, in w: UIWindow) -> CGPoint? {"):]
    out = out[:out.index("\n    }\n")]
    check("...at the middle of the widest margin past what it draws, when a finger fits there",
          ("if f.width * f.height >= b.width * b.height * 0.9 { break }" in out,
           "drawn = drawn.union(f)" in out,
           "guard let widest = margins.max(by: { $0.0 < $1.0 }), widest.0 >= 44 else { return nil }"
           in out,
           out.count("CGPoint(x: ") == 4),
          (True, True, True, True))
    # The way back is chosen once what is forward has been pressed: it is a
    # control like the page's own, and a control that goes forward is first.
    choose = walk[walk.index("    private func choose(_ snap: Snapshot, _ key: String) -> Candidate? {"):]
    choose = choose[:choose.index("\n    }\n")]
    check("...after what goes forward in it",
          "let forward = tier.filter { !$0.back }" in choose, True)


@tier("anywhere")
def check_a_walk_touch_is_a_turn_of_the_run_loop() -> None:
    """The walk's touches are delivered from run loop timers, not the main queue.

    A sign-in button can spin CFRunLoopRunInMode until its dialog closes; a
    touch delivered in a main-queue block held the queue for the whole spin,
    and the walk -- which runs on the main queue -- never ran again.
    """
    print("\na walk touch is a turn of the run loop")
    src = read_source("ios32/CrawlTouch.m")
    tap = src[src.index("+ (BOOL)tapAt:(CGPoint)point"):]
    tap = tap[:tap.index("\n@end")]
    check("both phases go through a timer in the common modes and the walk hears before the lift",
          ("[NSRunLoop.mainRunLoop addTimer:timer forMode:NSRunLoopCommonModes];" in src,
           "dispatch_get_main_queue()" in tap,
           tap.count("onRunLoop("),
           tap.index("if (finish) finish();") < tap.index("deliver(touch, UITouchPhaseEnded, point);")),
          (True, False, 2, True))


@tier("anywhere")
def check_a_walk_touch_is_placed_for_each_phase() -> None:
    """The walk's touch is put where the walk pressed for its lift as for its press.

    UIKit sets a touch's place in its window from the HID event of each phase.
    The walk set it once, before the press. A guest whose -touchesBegan:
    writes "locationInWindow" on the touch through KVC, scaled by its content
    scale, read its own point back in -touchesEnded:, and every tap of the
    walk was a drag from the pressed point to twice it. No process here has an
    application to send an event through: the order is read.
    """
    print("\na walk touch is placed for each phase")
    src = read_source("ios32/CrawlTouch.m")
    press = src[src.index("+ (void)ios32Press:(CGPoint)point"):]
    press = press[:press.index("\n@end")]
    began = press[:press.index("    onRunLoop(hold, ^{")]
    lift = press[press.index("    onRunLoop(hold, ^{"):]
    lift = lift[:lift.index("\n    });")]
    check("the touch's place has one writer, given the point and whether the place before it goes",
          ("static void place(UITouch* touch, CGPoint p, BOOL fresh) {\n"
           "    ((void (*)(id, SEL, CGPoint, BOOL))objc_msgSend)(\n"
           "        touch, sel(@\"_setLocationInWindow:resetPrevious:\"), p, fresh);\n}" in src,
           src.count("sel(@\"_setLocationInWindow:resetPrevious:\")")),
          (True, 1))
    check("the press is placed afresh before it is delivered",
          (began.count("place(touch, point, YES);"),
           -1 < began.find("place(touch, point, YES);")
           < began.index("deliver(touch, UITouchPhaseBegan, point);")),
          (1, True))
    check("...and the lift is placed at the pressed point again, the place before it kept, "
          "before it is delivered",
          (lift.count("place(touch, point, NO);"),
           -1 < lift.find("place(touch, point, NO);")
           < lift.index("deliver(touch, UITouchPhaseEnded, point);")),
          (1, True))
    check("...and no phase is delivered without its place",
          (press.count("deliver(touch, "), press.count("place(touch, ")), (2, 2))


@tier("anywhere")
def check_the_walk_types_into_a_text_input() -> None:
    """A first responder that takes keys is typed into once and returned.

    A player's name or a profile sat behind a keyboard nothing the walk pressed
    could answer.
    """
    print("\nthe walk types into a text input")
    walk = read_source("ios32/GuestCrawler.swift")
    check("a key-taking first responder gets a name and the return key, once each",
          ("if let input = textInput(), !typedInto.contains(ObjectIdentifier(input)) {" in walk,
           'for c in "ios32" { key(String(c)) }' in walk,
           "field.delegate?.textFieldShouldReturn?(field) ?? true" in walk,
           "field.sendActions(for: .editingDidEndOnExit)" in walk),
          (True, True, True, True))


@tier("anywhere")
def check_the_walk_types_only_into_what_a_keyboard_types_into() -> None:
    """The walk types into a first responder that conforms to UIKeyInput.

    A keyboard is only given to such a responder. -insertText: is an older
    name than the protocol: an app of the 3.1 SDK has a scroll view whose own
    -insertText: takes one of the app's objects, and the walk's two strings
    stayed in its document, where every later read of them raised. Which
    responder a keyboard reaches is UIKit's to say and no process here has a
    first responder: the condition is read.
    """
    print("\nthe walk types only into what a keyboard types into")
    walk = read_source("ios32/GuestCrawler.swift")
    fn = walk[walk.index("    private func textInput() -> UIResponder? {"):]
    fn = fn[:fn.index("\n    }\n")]
    check("the first responder is typed into when it conforms to UIKeyInput, not merely "
          "when it answers -insertText:",
          ("return r.conforms(to: UIKeyInput.self) && !Self.asksForASignIn(r) &&\n"
           "                r.responds(to: #selector(UIKeyInput.insertText(_:))) ? r : nil" in fn,
           "return r.responds(to: #selector(UIKeyInput.insertText(_:))) ? r : nil" in fn,
           fn.count("return r.")),
          (True, False, 1))
    # A class of the guest's that declares the protocol is the host's protocol
    # on the host's class, so the question above is answered for it as UIKit
    # answers it for a text field: by the runtime, UITextInput incorporating
    # UIKeyInput.
    protocols = read_source("core/src/bridge/objc_bridge/trampoline_entry_protocols.mm")
    host = protocols[protocols.index("void* ObjCBridge::hostProtocolForGuest(uint32_t entry, int depth) {"):]
    host = host[:host.index("\n}\n")]
    add = protocols[protocols.index("void ObjCBridge::addGuestProtocols(void* cls_v, uint32_t ro) {"):]
    add = add[:add.index("\n}\n")]
    check("...which a guest's class does by the protocols it declares, the host's own "
          "where the host has one of that name",
          ("if (Protocol* known = objc_getProtocol(name.c_str())) return (void*)known;" in host,
           "if (p) class_addProtocol(cls, p);" in add),
          (True, True))


_SIGN_IN_DRIVER = r"""// Written by tests/checks/launcher.py,
// check_the_walk_types_into_no_sign_in: asksForASignIn, cut from
// ios32/GuestCrawler.swift, asked of fields in and beside a web view.
import SwiftUI
import UIKit
import WebKit
enum Walk {
//@@CUT@@
    static func ask(_ r: UIResponder) -> String { asksForASignIn(r) ? "left" : "typed" }
}
@main struct Driver: App {
    init() {
        let box = UIView(), page = WKWebView(), inner = UIView()
        let plain = UITextField(), hidden = UITextField(), within = UITextView(), beside = UITextField()
        hidden.isSecureTextEntry = true
        page.scrollView.addSubview(inner); inner.addSubview(within)
        [plain, beside, page].forEach(box.addSubview)
        print("plain: \(Walk.ask(plain))")
        print("hidden: \(Walk.ask(hidden))")
        // An app's own dialogue: the name's field, and the password's in a view of its own.
        let dialogue = UIView(), row = UIView(), name = UITextField()
        row.addSubview(hidden)
        [name, row].forEach(dialogue.addSubview)
        print("beside a hidden one: \(Walk.ask(name))")
        row.isHidden = true
        print("beside one not shown: \(Walk.ask(name))")
        print("in a page: \(Walk.ask(within))")
        print("beside a page: \(Walk.ask(beside))")
        print("a controller: \(Walk.ask(UIViewController()))")
        // A page of a service's own, which asks for one thing at a time.
        func asked(_ says: String, held: Bool = false, _ change: (UILabel, UITextField) -> Void = { _, _ in }) -> String {
            let window = UIView(), shown = held ? UIViewController() : nil, view = shown?.view ?? UIView()
            let title = UILabel(), row = UIView(), field = UITextField()
            title.text = says
            row.addSubview(field)
            [title, row].forEach(view.addSubview)
            window.addSubview(view)
            change(title, field)
            return withExtendedLifetime((window, shown)) { Walk.ask(field) }
        }
        for says in ["Choose a Gamer Name", "ゲーマーネームの選択", "メールアドレス", "Your e-mail", "User name", "Sign up",
                     "Enter your name", "名前を入力", "ハイスコア！", "Blogging", "Game name"] {
            print("\(says): \(asked(says))")
        }
        print("not shown: \(asked("Sign in") { title, _ in title.isHidden = true })")
        print("in the field itself: \(asked("") { _, field in field.placeholder = "Username" })")
        print("an address's keyboard: \(asked("") { _, field in field.keyboardType = .emailAddress })")
        print("on the field's own page: \(asked("Log in", held: true))")
        let below = asked("", held: true) { _, field in
            let menu = UILabel()
            menu.text = "Log in"
            field.superview?.superview?.superview?.addSubview(menu)
        }
        print("on the page below it: \(below)")
        exit(0)
    }
    var body: some Scene { WindowGroup { EmptyView() } }
}
"""


@tier("mac")
def check_the_walk_types_into_no_sign_in() -> None:
    """A password's field and a web page's are left by the walk.

    A social SDK's dialogue shows the service's own sign-in page, and the walk
    typed its name into the field with the keyboard and sent the return key,
    which is a sign-in tried at the service. So is the name an app's own dialogue
    asks for beside a password. And a score network's pages ask for one thing
    each: the walk pressed the link of a forgotten password there and typed its
    name as the address to write to.
    """
    print("\nthe walk types into no sign-in")
    walk = read_source("ios32/GuestCrawler.swift")
    rule = _swift_member(walk, "    private static func asksForASignIn(_ input: UIResponder) -> Bool {")
    words = walk[walk.index("    private static let account = try! NSRegularExpression("):]
    rule += "\n" + words[:words.index("options: [.caseInsensitive])") + len("options: [.caseInsensitive])")]
    why, lines = _run_catalyst_driver("SignInProbe", _SIGN_IN_DRIVER.replace("//@@CUT@@", rule))
    check("the rule builds and runs with Mac Catalyst's UIKit", why, "")
    check("a hidden field, one beside it and one in a web page are left, the others typed into", lines,
          ["plain: typed", "hidden: left", "beside a hidden one: left", "beside one not shown: typed",
           "in a page: left", "beside a page: typed", "a controller: typed",
           *(f"{says}: left" for says in ("Choose a Gamer Name", "ゲーマーネームの選択", "メールアドレス", "Your e-mail",
                                          "User name", "Sign up")),
           *(f"{says}: typed" for says in ("Enter your name", "名前を入力", "ハイスコア！", "Blogging", "Game name")),
           "not shown: typed", "in the field itself: left", "an address's keyboard: left",
           "on the field's own page: left", "on the page below it: typed"])


@tier("anywhere")
def check_the_walk_grids_a_view_its_controller_reads() -> None:
    """A controller's view whose touches the controller reads is a drawn menu.

    Some guests draw their buttons as image layers under a plain UIView and
    read the touches in the view controller's -touchesBegan:; the walk pressed
    the middle of the window and had nothing else to press.
    """
    print("\nthe walk grids a view its controller reads")
    walk = read_source("ios32/GuestCrawler.swift")
    check("the controller's own view is offered as a grid when the controller reads touches",
          ("Self.handlesItsOwnTouches(type(of: v)) || Self.controllerReadsTouches(of: v)" in walk,
           "guard let vc = v.next as? UIViewController, vc.viewIfLoaded === v else { return false }" in walk,
           "return handlesItsOwnTouches(type(of: vc))" in walk),
          (True, True, True))


@tier("anywhere")
def check_the_walk_keys_a_control_not_its_value() -> None:
    """A control whose label is a number is the same control after a press.

    A stepper labelled with its value gets a new key from each press: the walk
    pressed one twenty times.
    """
    print("\nthe walk keys a control, not its value")
    walk = read_source("ios32/GuestCrawler.swift")
    check("a label that is only a number is left out of the candidate's key",
          ('let named = Self.isValueLabel(label) ? "#" : label' in walk,
           '"\\(kind.rawValue)|\\(cls)|\\(named)|' in walk,
           'private static func isValueLabel(_ s: String) -> Bool {' in walk),
          (True, True, True))


@tier("anywhere")
def check_the_walk_turns_a_page_control() -> None:
    """A page control is offered once a page, at the dot that leads on.

    A first-run pager keeps its shape from page to page, so the screen's key
    does not change. The walk pressed the control once in the middle, which
    leads on only from the first page. It then sat on the second page with
    nothing left to press.
    """
    print("\nthe walk turns a page control")
    walk = read_source("ios32/GuestCrawler.swift")
    fn = walk[walk.index("private func walk(_ v: UIView, in w: UIWindow, depth: Int, interactive: Bool,"):]
    fn = fn[:fn.index("\n    }\n")]
    pager = fn.index("if let pager = v as? UIPageControl {")
    control = fn.index("} else if let control = v as? UIControl {")
    branch = fn[pager:control]
    label = re.search(r'add\(\.control, "([^"]*)",', branch)
    # The Swift rule that drops a value from a key (isValueLabel), on the
    # label as it reads on the second of four pages.
    value_chars = re.search(r'\$0\.isNumber \|\| "([^"]*)"\.contains\(\$0\)', walk).group(1)
    shown = (label.group(1).replace("\\(pager.currentPage + 1)", "2")
             .replace("\\(pages)", "4")) if label else ""
    is_value = (any(c.isdigit() for c in shown.strip())
                and all(c.isdigit() or c in value_chars for c in shown.strip()))
    check("the pager is taken before other controls and named by its page",
          (pager < control, label is not None, "currentPage" in (label.group(1) if label else ""),
           shown, is_value),
          (True, True, True, "page 2 of 4", False))
    check("it is pressed at the last dot, and not at all from the last page",
          ("pager.currentPage + 1 < pages" in branch,
           "pager.size(forNumberOfPages: pages).width" in branch,
           "b.midX + dots / 2 - dots / CGFloat(2 * pages)" in branch,
           "at: pager.convert(last, to: w))" in branch,
           "descend = false" in branch),
          (True, True, True, True, True))


@tier("anywhere")
def check_the_walk_keys_a_read_word_by_where_it_is() -> None:
    """A word read off a GL picture is the word already pressed where that one was.

    One logo was read ten different ways, each a new candidate: the walk
    pressed it eleven times and never reached the grid.
    """
    print("\nthe walk keys a read word by where it is")
    walk = read_source("ios32/GuestCrawler.swift")
    choose = walk[walk.index("private func choose(_ snap: Snapshot, _ key: String) -> Candidate? {"):]
    choose = choose[:choose.index("private func restart()")]
    run = walk[walk.index("private func run() async {"):walk.index("private var alive: Bool {")]
    check("a pressed word's point is kept, and a word or fine point near it is left out",
          ("private var wordsPressed: [String: [CGPoint]] = [:]" in walk,
           "wordsPressed[key, default: []].append(pick.point)" in run
           and "if Self.pressedByPlace(pick.kind) {" in run,
           "guard Self.pressedByPlace(c.kind) else { return false }" in choose
           and "k == .text || k == .custom || k == .gl || k == .under || k == .fine" in walk,
           "hypot($0.x - c.point.x, $0.y - c.point.y) < 12" in choose,
           "!done.contains($0.key) && !Self.dangerous($0.label) && !pressedNear($0)" in choose),
          (True, True, True, True, True))


@tier("anywhere")
def check_the_walk_grids_a_gl_surface_twice() -> None:
    """A GL surface gets a fine grid, tried once the coarse one has all been pressed.

    One check mark is 50 points across and sat 48 points below the nearest
    point of the three-across grid.
    """
    print("\nthe walk grids a GL surface twice")
    walk = read_source("ios32/GuestCrawler.swift")
    check("fine ranks after all others, is five across and at most six down, and is pressed by touch only",
          ("case .fine: return 9" in walk,
           "case alert, control, cell, link, gesture, text, custom, gl, under, fine" in walk,
           "let across = kind == .fine ? 5 : 3" in walk,
           "? min(6, max(3, Int((seen.height / seen.width * 5).rounded())))" in walk,
           "grid(.gl)\n                grid(.fine)" in walk,
           "case .link, .gesture, .text, .custom, .gl, .under, .fine:" in walk),
          (True, True, True, True, True, True))


@tier("anywhere")
def check_the_walk_presses_under_a_word_as_well() -> None:
    """A word read off a drawn page is offered a second time a little below itself.

    A score network's page has its buttons painted 35 points of 768 above the
    places it takes a touch in; pressed at the word, five apps stayed there.
    """
    print("\nthe walk presses under a word as well")
    walk = read_source("ios32/GuestCrawler.swift")
    words = walk[walk.index("    private func addWords("):]
    words = words[:words.index("\n    }\n")]
    check("after the coarse grid, and before the closer one",
          ("case .gl: return 7\n            case .under: return 8\n            case .fine: return 9\n" in walk), True)
    share = re.search(r"to: scene\.screen\.coordinateSpace\)\.height \* (0\.\d+)\n", words)
    # The page: 768 high, the word's middle at 636, the button's place 641 to 704.
    check("the place under the word lies in that page's button",
          (641 < 636 + 768 * float(share.group(1)) < 704,
           "for (p, label) in seen where offer(p, label, .text) {" in words,
           "offer(CGPoint(x: p.x, y: p.y + lower), label, .under)" in words), (True, True, True))


_KEYS_SWIFT = r"""// Written by tests/checks/launcher.py, check_the_walk_types_as_a_keyboard_does:
// typeName, cut from ios32/GuestCrawler.swift, on Mac Catalyst's UIKit.
import UIKit
//@@CUT@@
final class Asked: NSObject, UITextViewDelegate, UITextFieldDelegate {
    var said: [String] = []
    var refuses = ""
    func hear(_ r: NSRange, _ s: String) -> Bool {
        said.append("\(r.location)+\(r.length)\(s == "\n" ? "return" : s)")
        return !refuses.contains(s)
    }
    func textView(_ v: UITextView, shouldChangeTextIn r: NSRange, replacementText s: String) -> Bool { hear(r, s) }
    func textField(_ f: UITextField, shouldChangeCharactersIn r: NSRange, replacementString s: String) -> Bool {
        hear(r, s)
    }
}
final class Plain: UIView, UIKeyInput {
    var text = ""
    var hasText: Bool { true }
    override var canBecomeFirstResponder: Bool { true }
    func insertText(_ s: String) { text += s }
    func deleteBackward() {}
}
func shown(_ s: String?) -> String { (s ?? "none").replacingOccurrences(of: "\n", with: "/") }
let asked = Asked()
let view = UITextView(frame: CGRect(x: 0, y: 0, width: 100, height: 100))
view.delegate = asked
print("a text view | \(typeName(into: view)): \(shown(view.text)), \(asked.said.joined(separator: " "))")
asked.said = []
asked.refuses = "s\n"
view.text = "ab"
view.selectedRange = NSRange(location: 0, length: 2)
print("one that refuses | \(typeName(into: view)): \(shown(view.text)), \(asked.said.joined(separator: " "))")
asked.said = []
let field = UITextField(frame: CGRect(x: 0, y: 0, width: 100, height: 30))
field.delegate = asked
print("a field that refuses | \(typeName(into: field)): \(shown(field.text)), \(asked.said.joined(separator: " "))")
asked.said = []
field.text = "ab"
field.selectedTextRange = field.textRange(from: field.beginningOfDocument, to: field.endOfDocument)
print("a field with its text chosen | \(typeName(into: field)): \(shown(field.text)), \(asked.said[0])")
view.delegate = nil
view.text = ""
print("no delegate | \(typeName(into: view)): \(shown(view.text))")
let plain = Plain()
print("one that takes keys | \(typeName(into: plain)): \(shown(plain.text))")
"""


@tier("mac")
def check_the_walk_types_as_a_keyboard_does() -> None:
    """The walk's typing asks the delegate before each key, the return key among them.

    -insertText: tells a delegate that its text changed and never asks. A game
    with a text view off the screen draws the name from what it is asked, and
    goes on at the return key: a walk never got past its first question.
    """
    print("\nthe walk types as a keyboard does")
    walk = read_source("ios32/GuestCrawler.swift")
    cut = _swift_member(walk, "    private func typeName(into input: UIResponder) -> String {")
    why, said = _run_swift_on_catalyst(_KEYS_SWIFT.replace("//@@CUT@@", cut.replace("private func", "func")))
    check("the typing builds and runs with Mac Catalyst's UIKit", why, "")
    check("a text view's delegate is asked about each key and about the return key",
          said.get("a text view"), "typed and a newline: ios32/, 0+0i 1+0o 2+0s 3+03 4+02 5+0return")
    check("...and what it refuses is not put in",
          said.get("one that refuses"), "typed and a newline: io32, 0+2i 1+0o 2+0s 2+03 3+02 4+0return")
    check("a field's is asked too", said.get("a field that refuses"), "typed and returned: io32, 0+0i 1+0o 2+0s 2+03 3+02")
    check("...with what is chosen in it as the range", said.get("a field with its text chosen"),
          "typed and returned: io32, 0+2i")
    check("without a delegate, or in a view of the guest's own, the keys go in",
          (said.get("no delegate"), said.get("one that takes keys")),
          ("typed and a newline: ios32/", "typed and a newline: ios32/"))


_COVERED_SWIFT = r"""// Written by tests/checks/launcher.py, check_the_walk_leaves_what_is_covered:
// isCovered, cut from ios32/GuestCrawler.swift, on Mac Catalyst's UIKit. The
// window is a plain view: the rule reads no more of one than a view has.
import UIKit
typealias UIWindow = UIView
//@@CUT@@
final class Through: UIView {
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? { nil }
}
final class Elsewhere: UIView {
    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool { false }
}
func asked(_ front: UIView, _ change: (UIView, UIView, UIView) -> Void = { _, _, _ in }) -> Bool {
    let w = UIView(frame: CGRect(x: 0, y: 0, width: 320, height: 480))
    let page = UIView(frame: w.bounds)
    let button = UIButton(frame: CGRect(x: 100, y: 100, width: 80, height: 40))
    button.addSubview(UIView(frame: button.bounds))
    page.addSubview(button)
    w.addSubview(page)
    front.frame = w.bounds
    w.addSubview(front)
    change(w, page, button)
    return isCovered(button, at: CGPoint(x: 140, y: 120), in: w)
}
print("in front | \(asked(UIView()))")
print("behind | \(asked(UIView()) { w, page, _ in w.bringSubviewToFront(page) })")
print("in its own page | \(asked(UIView()) { w, page, _ in w.bringSubviewToFront(page); page.addSubview(UIView(frame: page.bounds)) })")
print("hidden | \(asked(UIView()) { w, _, _ in w.subviews[1].isHidden = true })")
print("clear | \(asked(UIView()) { w, _, _ in w.subviews[1].alpha = 0 })")
print("without touches | \(asked(UIView()) { w, _, _ in w.subviews[1].isUserInteractionEnabled = false })")
print("to one side | \(asked(UIView()) { w, _, _ in w.subviews[1].frame.origin.x = 200 })")
print("passes touches on | \(asked(Through()))")
print("says where it is | \(asked(Elsewhere()))")
"""


@tier("mac")
def check_the_walk_leaves_what_is_covered() -> None:
    """A part with a view in front of it is not offered: a touch there is the front view's.

    A game keeps its controllers' pages under its GL view, and thirty presses
    of a walk's forty were on their buttons.
    """
    print("\nthe walk leaves what is covered")
    walk = read_source("ios32/GuestCrawler.swift")
    cut = _swift_member(walk, "    private static func isCovered(_ v: UIView, at p: CGPoint, in w: UIWindow) -> Bool {")
    why, said = _run_swift_on_catalyst(_COVERED_SWIFT.replace("//@@CUT@@", cut.replace("private static func", "func")))
    check("the rule builds and runs with Mac Catalyst's UIKit", why, "")
    check("a part under a view that takes touches is covered, and one in front of it is not",
          [said.get(k) for k in ("in front", "in its own page", "behind")], ["true", "true", "false"])
    check("...nor under one that is not seen, takes none, or lies elsewhere",
          [said.get(k) for k in ("hidden", "clear", "without touches", "to one side")], ["false"] * 4)
    check("...nor under one whose class says itself what touches it",
          [said.get(k) for k in ("passes touches on", "says where it is")], ["false"] * 2)
    check("...and nothing covered is offered", "                if Self.isCovered(v, at: p, in: w) { return }\n" in walk, True)


@tier("mac")
def check_the_walk_leaves_words_that_never_end() -> None:
    """After eight words on one screen the walk presses a point of the grid for each word more.

    A baseball game's menu stands on a ground of its own drifting name, and is
    moved by a pad drawn beside it. Each picture of it had other pieces of the
    name to read, and the walk pressed forty of them and never the pad.
    """
    print("\nthe walk leaves words that never end")
    walk = read_source("ios32/GuestCrawler.swift")
    program = "\n".join((
        "enum Kind: String { case alert, control, cell, link, gesture, text, custom, gl, under, fine }",
        "enum Walk {", _swift_member(walk, "    private static func gridIsDue(_ done: Set<String>) -> Bool {")
        .replace("private static", "static"), "}",
        "var done: Set<String> = [\"control|a\"], out = \"\"",
        "for i in 0..<24 {",
        "    let grid = Walk.gridIsDue(done)",
        "    out += grid ? \"g\" : \"w\"",
        "    done.insert(grid ? (i % 3 == 0 ? \"gl|\\(i)\" : \"custom|\\(i)\") : \"text|\\(i)\")",
        "}",
        'print("presses | " + out)'))
    check("eight words, then a point and a word by turns", _run_swift_on_catalyst(program),
          ("", {"presses": "wwwwwwww" + "gw" * 8}))
    choose = _swift_member(walk, "    private func choose(_ snap: Snapshot, _ key: String) -> Candidate? {")
    check("...where words are next and the grid has a point left",
          _in_order(choose, "let grid = open.filter { $0.kind == .custom || $0.kind == .gl }",
                    "best == Kind.text.rank && !grid.isEmpty && Self.gridIsDue(done)",
                    "? grid : open.filter { $0.kind.rank == best }"), True)


@tier("anywhere")
def check_the_launchers_slide_is_not_the_guests_animation() -> None:
    """The launcher's own transitions do not go through +[UIView animate...].

    A guest's category over those class methods is installed while the guest
    runs, and the launcher's slide at the stop ran the guest's code; it kept
    the animations block Swift had handed over as non-escaping, and the stop
    ended in "non-escaping closure has escaped".
    """
    print("\nthe launcher's slide is not the guest's animation")
    chrome = read_source("ios32/GuestChrome.swift")
    check("push and pop animate with a property animator, and nothing calls UIView.animate",
          (chrome.count("UIViewPropertyAnimator.runningPropertyAnimator(") >= 2,
           [f for f in ("ios32/GuestChrome.swift", "ios32/LauncherModel.swift",
                        "ios32/LauncherView.swift", "ios32/GuestCrawler.swift")
            if "UIView.animate(" in read_source(f)]),
          (True, []))

# HostTurnWait whole and HostFollow.allow, .allowNow and .guestSaid, as
# ios32/Ios32App.swift has them, with a scene and a runtime that only note what
# they are told: a guest whose picker is going down puts the bar to landscape
# while the follower ticks.
_TURN_WAIT_DRIVER = r"""
import Foundation
struct UIInterfaceOrientationMask: OptionSet {
    let rawValue: UInt
    init(rawValue: UInt) { self.rawValue = rawValue }
    static let portrait = Self(rawValue: 2), portraitUpsideDown = Self(rawValue: 4)
    static let landscapeRight = Self(rawValue: 8), landscapeLeft = Self(rawValue: 16)
    static let landscape = Self(rawValue: 24)
}
struct Orientation { var rawValue = 1 }
@MainActor final class UIViewController {
    func setNeedsUpdateOfSupportedInterfaceOrientations() { UIWindowScene.one.settle() }
}
@MainActor final class UIWindow { var rootViewController: UIViewController? = UIViewController() }
@MainActor final class UIWindowScene {
    enum Preferences { case iOS(interfaceOrientations: UIInterfaceOrientationMask) }
    static let one = UIWindowScene()
    var interfaceOrientation = Orientation()
    let windows = [UIWindow()]
    // As UIKit: a scene in none of what it is allowed is turned into one.
    func settle() {
        let allowed = Ios32AppDelegate.allowed
        if allowed.contains(.init(rawValue: 1 << UInt(interfaceOrientation.rawValue))) { return }
        interfaceOrientation.rawValue = allowed.contains(.landscapeRight) ? 3 : 1
        print("turned to \(interfaceOrientation.rawValue) \(Ios32Runtime.changing ? "during" : "after") the change")
    }
    func requestGeometryUpdate(_ p: Preferences, errorHandler: (Error) -> Void) { settle() }
}
@MainActor final class UIDevice {
    enum Idiom { case pad, phone }
    static let current = UIDevice()
    let userInterfaceIdiom = Idiom.phone
    var orientation = Orientation()
}
@MainActor enum Ios32AppDelegate { static var allowed = UIInterfaceOrientationMask.portrait }
@MainActor enum HostOrientation { static func adopt(_ m: UIInterfaceOrientationMask) {} }
@MainActor enum GuestTransition { static func settleGuestWindows() {} }
@MainActor enum Ios32Runtime {
    struct App { let directory = "one" }
    static var changing = true, told = 1
    static func isRunning() -> Bool { true }
    static func runningApp() -> App? { App() }
    static func guestModalChangeUnderWay() -> Bool { changing }
    static func hostTurnHasWaitedLongEnough(_ ms: UInt64) -> Bool { ms > 2000 }
    static func guestInterfaceOrientation() -> Int { told }
    static func orientationsToFollow() -> UIInterfaceOrientationMask { told == 1 ? .portrait : .landscapeRight }
}
@MainActor enum HostFollow {
    static var following = true
    private static var allowedNow: UIInterfaceOrientationMask? = .portrait
    private static var turnedItself: (to: Int, held: Int)?
    static func scene() -> UIWindowScene? { .one }
    static func names(_ m: UIInterfaceOrientationMask) -> String { "\(m.rawValue)" }
    static func mask(told: Int, follows: UInt, pad: Bool) -> UIInterfaceOrientationMask {
        told == 1 ? .portrait : .landscape
    }
    static func tick() { allow(.one) }
@FOLLOW@
}
@WAIT@
func pass(_ ms: Double) { RunLoop.main.run(until: Date(timeIntervalSinceNow: ms / 1000)) }
MainActor.assumeIsolated {
    for says in [true, false] {
        print(says ? "the guest says so" : "the guest only turns")
        Ios32Runtime.changing = true
        Ios32Runtime.told = 3
        if says { HostTurnWait.turn(to: .landscapeRight) }
        for _ in 0..<4 { HostFollow.tick(); pass(30) }
        Ios32Runtime.changing = false
        pass(200)
        Ios32Runtime.told = 1
        HostFollow.tick()
    }
    print("the guest turns itself")
    @MainActor func allowed(_ what: String) { print("\(what): allowed \(Ios32AppDelegate.allowed.rawValue)") }
    Ios32Runtime.told = 3
    HostFollow.guestSetItsDevice(to: 3)
    pass(100)
    HostFollow.tick()
    allowed("held upright")
    UIDevice.current.orientation.rawValue = 3
    HostFollow.tick()
    allowed("turned to it")
    UIDevice.current.orientation.rawValue = 1
    HostFollow.tick()
    allowed("and back")
}
"""


@tier("mac")
def check_the_follower_waits_for_a_guest_modal_change() -> None:
    """What a followed guest's scene is allowed waits for a presentation or a
    dismissal in the guest's windows, as the turn the guest asks for does."""
    print("\nwhat the scene is allowed waits for a guest modal change")
    app = read_source("ios32/Ios32App.swift")
    at = app.index("@MainActor\nenum HostTurnWait {")
    follow = app[app.index("enum HostFollow {"):]
    program = _TURN_WAIT_DRIVER.replace("@WAIT@", app[at:app.index("\n}\n", at) + 3]).replace(
        "@FOLLOW@", "\n".join(_swift_member(follow, start) for start in (
            "    static func guestSaid(_ said: UIInterfaceOrientationMask) {",
            "    static func guestSetItsDevice(to: Int) {",
            "    nonisolated static func mask(turnedItself: (to: Int, held: Int)?, told: Int, held: Int) "
            "-> UIInterfaceOrientationMask? {",
            "    static func allowNow() {",
            "    private static func allow(_ scene: UIWindowScene, waited: Bool = false) {")))
    with tempfile.TemporaryDirectory() as tmp:
        source = Path(tmp) / "main.swift"
        source.write_text(program)
        built = subprocess.run(["xcrun", "swiftc", "-module-cache-path", str(Path(tmp) / "cache"), "-o",
                                str(Path(tmp) / "a"), str(source)], capture_output=True, text=True)
        said = subprocess.run([str(Path(tmp) / "a")], capture_output=True, text=True).stdout \
            if not built.returncode else built.stderr[:600]
    said, _, itself = said.partition("the guest turns itself\n")
    check("a guest that turned itself has the scene turned there and held, until the device is held another way",
          itself.splitlines(), ["turned to 3 after the change", "held upright: allowed 8", "turned to it: allowed 24",
                                "and back: allowed 24"])
    check("the scene turns once the change is over, whether the guest says which way it draws or not",
          said.splitlines(),
          ["the guest says so", "turned to 3 after the change", "turned to 1 after the change",
           "the guest only turns", "turned to 3 after the change", "turned to 1 after the change"])


@tier("mac")
def check_a_host_turn_waits_for_a_guest_modal_change() -> None:
    """A turn of the host the guest asks for waits for a presentation or a
    dismissal under way in the guest's windows.

    A guest that turns itself says which way it draws by setting the status
    bar's orientation, and the host turns to it. A game said so while its
    opening film's controller was being dismissed: the scene turned, the
    guest's window stayed upright, and the frame the launcher fitted it into
    -- worked out for the turned scene -- was read in the window's upright
    coordinates. Its picture was on its side in the top left from then on.

    So the handler no longer turns at once. It asks the runtime, which asks
    UIKit, whether a modal change is under way in a guest window, and while
    one is it keeps the latest mask and looks again, no longer than a queued
    modal change of the guest's waits. Read from the source: the launcher is
    built by Xcode, and the host has no UIKit. The bound is asked of **m32run
    --modal-wait**.
    """
    print("\na host turn waits for a guest modal change")
    model = read_source("ios32/LauncherModel.swift")
    at = model.index("Ios32Runtime.setOrientationHandler { mask in")
    handler = model[at:model.index("\n        }\n", at)]
    check("the orientation handler does not turn the host itself; it hands the mask to the wait",
          ("HostOrientation.adopt(" in handler,
           "HostTurnWait.turn(to: mask)" in handler,
           "guard Ios32Runtime.isRunning() else { return }" in handler),
          (False, True, True))
    app = read_source("ios32/Ios32App.swift")
    at = app.find("enum HostTurnWait {")
    wait = app[at:app.index("\n}\n", at)] if at >= 0 else ""
    turn = wait[wait.find("static func turn(to mask: UIInterfaceOrientationMask) {"):
                wait.find("private static func look() {")]
    begin = turn[turn.find("private static func begin() {"):]
    look = wait[wait.find("private static func look() {"):]
    check("...which keeps the latest mask, and starts one look however many are asked for",
          ("waiting = mask\n" in turn,
           "if looking { return }" in begin,
           begin.find("if looking { return }") < begin.find("looking = true") < begin.find("look()"),
           "since = nowMs" in begin),
          (True, True, True, True))
    order = [look.find(line) for line in (
        "guard Ios32Runtime.isRunning(), Ios32Runtime.runningApp()?.directory == app else {",
        "let underWay = Ios32Runtime.guestModalChangeUnderWay()",
        "if underWay, !Ios32Runtime.hostTurnHasWaitedLongEnough(waited) {",
        "DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(50)) {",
        "guard let mask = said else {",
        "HostOrientation.adopt(mask)",
        "GuestTransition.settleGuestWindows()")]
    check("...the look asks whether the session is this one and a change is under way before it turns, "
          "and looks again in 50 ms while one is",
          (min(order) >= 0 and order == sorted(order),
           "MainActor.assumeIsolated { HostTurnWait.look() }" in look,
           look.count("HostOrientation.adopt("), app.count("HostOrientation.adopt(")),
          (True, True, 1, 1))
    check("...and nothing but the wait turns the host for the guest's word",
          [f for f in ("ios32/LauncherModel.swift", "ios32/GuestChrome.swift",
                       "ios32/GuestCrawler.swift", "ios32/LauncherView.swift")
           if "HostOrientation.adopt(mask)" in read_source(f)], [])
    # The reconsidered rotation question reaches the same handler.
    runtime = read_source("core/host/guest_runtime.mm")
    check("the runtime's own turn goes through the handler too",
          # The fourth is the turn to the landscape a controller accepts
          # where it refuses the one its plist names.
          (runtime.count("handler(mask);"), "g_orientation_handler = " in runtime), (4, True))
    at = runtime.find("+ (BOOL)guestModalChangeUnderWay {")
    under = runtime[at:runtime.index("\n}\n", at)] if at >= 0 else ""
    check("a change under way is UIKit's own account of each guest window's controllers "
          "and what they have presented",
          ("for (void* p : g_session->bridge->guestWindows()) {" in under,
           "if (UIViewController* root = w.rootViewController) [from addObject:root];" in under,
           "UIResponder* next = v.nextResponder;" in under,
           "vc = vc.presentedViewController, ++depth) {" in under,
           "if (vc.transitionCoordinator || vc.isBeingPresented || vc.isBeingDismissed)" in under,
           "if (!g_session) return NO;" in under),
          (True, True, True, True, True, True))
    header = read_source("core/host/guest_runtime.h")
    check("...declared where the launcher reads the runtime, with the bound",
          ("+ (BOOL)guestModalChangeUnderWay;" in header,
           "+ (BOOL)hostTurnHasWaitedLongEnough:(uint64_t)waitedMs;" in header,
           '#import "guest_runtime.h"' in read_source("ios32/ios32-Bridging-Header.h")),
          (True, True, True))
    at = runtime.find("+ (BOOL)hostTurnHasWaitedLongEnough:(uint64_t)waitedMs {")
    bound = runtime[at:runtime.index("\n}\n", at)] if at >= 0 else ""
    check("...which is the bound a queued modal change waits by, and no second one",
          ("return ios32::modalTurnHasWaitedLongEnough(waitedMs);" in bound,
           "4000" in wait or "4_000" in wait),
          (True, False))
    waits = ["0", "3999", "4000"]
    r = subprocess.run([str(M32RUN), "--modal-wait", *waits],
                       capture_output=True, text=True, timeout=30)
    got = {line.split("\t")[0]: line.split("\t")[1]
           for line in r.stdout.strip().splitlines() if "\t" in line}
    check("a turn that has waited under four seconds waits, and at four it is made",
          [got.get(a) for a in waits], ["waits", "waits", "goes on"])
    chrome = read_source("ios32/GuestChrome.swift")
    place = chrome[chrome.index("private static func place(_ w: UIWindow, resizing: Bool) {"):]
    place = place[:place.index("\n    }\n")]
    check("a placed window that is somewhere else on its scene by a point or more is said",
          ("let put = w.frame, seen = w.convert(w.bounds, to: scene.coordinateSpace)" in place,
           "abs(seen.minX - put.minX) >= 1" in place,
           place.find("w.transform = resting(w)") < place.find("if let scene = w.windowScene {")),
          (True, True, True))


def _m32run_table(flag: str, asked: list[str], env: dict | None = None) -> list[str | None]:
    """m32run's answers to a probe that prints one argument and its answer a line."""
    r = subprocess.run([str(M32RUN), flag, *asked], capture_output=True, text=True, timeout=60,
                       env=dict(os.environ, **(env or {})))
    got = {line.split("\t")[0]: line.split("\t", 1)[1]
           for line in r.stdout.strip().splitlines() if "\t" in line}
    return [got.get(a) for a in asked]


@tier("mac")
def check_the_rule_a_running_guest_turns_by() -> None:
    """Which orientations a running guest is turned to with the device, era by era.

    A phone of the guest's day turned an app after its launch whenever it was
    turned and the app had said it would turn, and the launcher held every
    guest to the orientation it started in. The rule is the core's
    (ios32::orientationsTheGuestTurnsTo), asked through **m32run
    --turn-rule** with a table:

    - a guest whose window the launcher turns turned its own world, and is
      turned to nothing: told the device had turned, it would turn its world
      as it decided, which nothing here can see -- one that reads the device
      every frame turned without a word and came up upside down -- so it is
      told nothing, listening or not, and the scene's half turn keeps its
      picture upright;
    - before iOS 6 the top controller's -shouldAutorotateToInterfaceOrientation:
      decided alone, the plist did not;
    - from iOS 6 the plist -- or the delegate's
      -application:supportedInterfaceOrientationsForWindow: -- with the top
      controller's -supportedInterfaceOrientations, and nothing where
      -shouldAutorotate says no; a plist that names nothing leaves it to the
      controller;
    - no controller, nothing; upside down only on an iPad; the orientation it
      is told always; IOS32_ROTATE_AFTER_LAUNCH=0, nothing but that.

    The inputs are read from the runtime as the guest's UIKit read them: the
    era's answer for a controller with no method of the guest's, a root the
    launcher adopted being no root from iOS 6.
    """
    print("\nthe rule a running guest turns by")
    table = [
        # A guest that turns its own world: to nothing, listening or not, and
        # whatever its controller says.
        ("own:1,listens:1,told:3", "0x8"),
        ("own:1,listens:0,told:3", "0x8"),
        ("own:1,listens:1,told:4,sdk:6.1", "0x10"),
        ("own:1,listens:1,told:3,ctl:1,accepts:0x1e", "0x8"),
        # Before iOS 6: the controller's question, the plist not asked.
        ("sdk:4.3,told:1,ctl:1,accepts:0x1a,plist:0x2", "0x1a"),
        ("sdk:4.3,told:1,ctl:1,accepts:0x2,plist:0x1e", "0x2"),
        ("sdk:3.1,told:1,ctl:1,accepts:0x1e", "0x1a"),
        ("sdk:3.1,told:1,ctl:1,accepts:0x1e,pad:1", "0x1e"),
        ("sdk:0,told:3,ctl:1,accepts:0x18", "0x18"),
        # A controller that refuses the one it is told keeps it all the same.
        ("sdk:4.3,told:3,ctl:1,accepts:0x10", "0x18"),
        ("sdk:4.3,told:1,ctl:0,accepts:0x1e", "0x2"),
        # From iOS 6: the plist with the controller's mask.
        ("sdk:6.1,told:1,ctl:1,plist:0x1a,supported:0x1e", "0x1a"),
        ("sdk:6.1,told:1,ctl:1,plist:0x1a,supported:0x2", "0x2"),
        ("sdk:7.0,told:3,ctl:1,plist:0x1a,supported:0x18", "0x18"),
        ("sdk:6.1,told:1,ctl:1,plist:0x1a,supported:0x1e,rotates:0", "0x2"),
        ("sdk:6.1,told:1,ctl:1,plist:0x2,supported:0x1e,window:0x1a", "0x1a"),
        ("sdk:8.0,told:1,ctl:1,plist:0x0,supported:0x1a", "0x1a"),
        ("sdk:9.0,told:1,ctl:1,plist:0x1e,supported:0x1e,pad:1", "0x1e"),
        ("sdk:9.0,told:1,ctl:1,plist:0x1e,supported:0x1e", "0x1a"),
        ("sdk:9.0,told:1,ctl:0,plist:0x1e,supported:0x1e", "0x2"),
    ]
    asked = [a for a, _ in table]
    check("m32run --turn-rule: by the SDK, the plist, the controller, the device and how it is shown",
          _m32run_table("--turn-rule", asked), [w for _, w in table])
    told = {"own:1,listens:1,told:3": "0x8", "own:1,listens:1,told:4,sdk:6.1": "0x10",
            "sdk:4.3,told:1,ctl:1,accepts:0x1a,plist:0x2": "0x2", "sdk:0,told:3,ctl:1,accepts:0x18": "0x8",
            "sdk:9.0,told:1,ctl:1,plist:0x1e,supported:0x1e,pad:1": "0x2"}
    check("...and IOS32_ROTATE_AFTER_LAUNCH=0 turns it to nothing but what it is told",
          _m32run_table("--turn-rule", list(told), {"IOS32_ROTATE_AFTER_LAUNCH": "0"}), list(told.values()))
    rt = read_source("core/host/guest_runtime.mm")
    try:
        era = rt[rt.index("static bool eraAcceptsTheTurn("):]
        era = era[:era.index("\n}\n")]
        rule = rt[rt.index("static bool turnRuleNow("):]
        rule = rule[:rule.index("\n}\n")]
    except ValueError:
        check("the runtime reads the rule's inputs where the check looks for them", False, True)
        return
    check("before iOS 6 the guest's own answer, the top or selected child's for UIKit's containers, and "
          "portrait alone for UIViewController's own",
          (_in_order(era, "if (b->guestImplements((__bridge void*)c, sel_getName(asks)))",
                     "return askGuestController(c, asks, o) != NO;",
                     "[c isKindOfClass:UINavigationController.class]", ").topViewController, o, depth + 1);",
                     "[c isKindOfClass:UITabBarController.class]", ").selectedViewController, o,",
                     "\n    return o == UIInterfaceOrientationPortrait;"),),
          (True,))
    said = rt[rt.index("void onGuestOrientation(int orientation) {"):]
    said = said[:said.index("\n}\n")]
    check("...before iOS 6 each of the four once for the controller that answers, the one it is told last, and "
          "what it says of the bar as it is asked not heard",
          ("const long asked = o <= UIInterfaceOrientationLandscapeLeft ? o : told;" in rule,
           "if (asked == told && o <= UIInterfaceOrientationLandscapeLeft) continue;" in rule,
           _in_order(rule, "NSNumber* const kept = answerer ? objc_getAssociatedObject(answerer, &kFollowAccepts) : nil;",
                     "g_asking_the_turn = true;", "if (eraAcceptsTheTurn(b, top, asked, 0)) r.accepts |= 1u << asked;",
                     "g_asking_the_turn = false;", "objc_setAssociatedObject(answerer, &kFollowAccepts, @(r.accepts),"),
           _in_order(said, "if (!ios32::aGuestOrientationIsHeard(orientation)) return;", "if (g_asking_the_turn) {",
                     "\"which way up it turns; that is not heard\", orientation);\n        return;",
                     "g_declared_mask = mask;")),
          (True, True, True, True))
    check("...asked of the top controller; from iOS 6 its mask, its -shouldAutorotate and "
          "the delegate's window mask, with the idiom's default; and no root the launcher adopted from iOS 6",
          ("GuestTurn turn(*b, 0.25);" in rule,
           "__block unsigned supported = [Ios32Runtime guestIsPad] ? 0x1eu : 0x1au;" in rule,
           '"supportedInterfaceOrientations"' in rule, '"shouldAutorotate"' in rule,
           "@selector(application:supportedInterfaceOrientationsForWindow:)" in rule,
           "r.has_controller = top && (before_6 || !adopted || top != root);" in rule,
           "r.listens = b->listensToTheDevice() || (r.plist & 0x18u) == 0x18u ||" in rule,
           "r.turned_by_launcher = [Ios32Runtime guestTurnsItself];" in rule),
          (True,) * 8)
    doc = (ROOT / "docs" / "debugging.md").read_text()
    check("...and docs/debugging.md says what the switch does",
          "- `IOS32_ROTATE_AFTER_LAUNCH=0` turns no running app with the device" in doc, True)


_TURN_ORDER_DRIVER = r"""// Written by tests/checks/launcher.py, check_a_turn_is_told_in_its_eras_order:
// runTheTurn as core/host/guest_runtime/runtime_rotation.mm has it, over a bridge
// that says which methods are the guest's own, run on Mac Catalyst's UIKit with
// controllers, a delegate and observers that say what they are sent, in order.
#import <UIKit/UIKit.h>
#import <objc/message.h>
#import <objc/runtime.h>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <map>
#include <string>
#include <vector>

static std::vector<std::string> g_said;
static void say(const std::string& s) { g_said.push_back(s); }
static std::string n(long v) { return std::to_string(v); }

namespace ios32 {
enum class TurnStep : int {
    kDevice = 0, kQuestion, kWillRotate, kWillChangeBar, kBar, kShape, kDidChangeBar,
    kWillAnimate, kDeviceNotification, kDidRotate,
};
void noteTheDeviceWasTurnedTo(int o) { say("device " + n(o)); }
void noteTheGuestWasTurnedTo(int o) { say("bar " + n(o)); }
}

// A method is the guest's own where a class below UIKit's has it.
struct ObjCBridge {
    std::map<const void*, long> turned;
    bool bar = false;
    bool statusBarFrameIn(int o, float out[4]) const {
        const float upright[4] = {0, 0, 320, 20}, right[4] = {300, 0, 20, 480}, left[4] = {0, 0, 20, 480};
        memcpy(out, o == 3 ? right : o == 4 ? left : upright, sizeof upright);
        return bar;
    }
    bool guestImplements(void* obj, const char* name) const {
        SEL s = sel_registerName(name);
        for (Class c = object_getClass((id)obj);
             c && c != [UIViewController class] && c != [UINavigationController class] &&
             c != [NSObject class];
             c = class_getSuperclass(c)) {
            unsigned count = 0;
            Method* m = class_copyMethodList(c, &count);
            bool has = false;
            for (unsigned i = 0; i < count; ++i) has = has || method_getName(m[i]) == s;
            free(m);
            if (has) return true;
        }
        return false;
    }
    long noteControllerTurnedWithTheDevice(const void* c, long was, long to) {
        auto it = turned.find(c);
        const long from = it != turned.end() ? it->second : was;
        turned[c] = to;
        return from;
    }
};

// Who tells the controllers since iOS 8: tests/checks/turns.py has it.
@interface Ios32TurnCoordinator : NSObject
- (void)ios32Begins;
- (void)ios32RunsBeside;
- (void)ios32Ends;
@end

//@@CUT@@

@interface Root : UIViewController
@end
@implementation Root
- (void)willRotateToInterfaceOrientation:(UIInterfaceOrientation)o duration:(NSTimeInterval)d {
    say("Root will-rotate " + n(o));
}
- (void)willAnimateRotationToInterfaceOrientation:(UIInterfaceOrientation)o duration:(NSTimeInterval)d {
    say("Root will-animate " + n(o));
}
- (void)didRotateFromInterfaceOrientation:(UIInterfaceOrientation)o {
    say("Root did-rotate from " + n(o));
}
@end
// The two halves of iOS 3 and nothing else.
@interface Halves : UIViewController
@end
@implementation Halves
- (void)willAnimateFirstHalfOfRotationToInterfaceOrientation:(UIInterfaceOrientation)o duration:(NSTimeInterval)d {
    say("Halves first half " + n(o));
}
- (void)didAnimateFirstHalfOfRotationToInterfaceOrientation:(UIInterfaceOrientation)o {
    say("Halves between " + n(o));
}
- (void)willAnimateSecondHalfOfRotationFromInterfaceOrientation:(UIInterfaceOrientation)o duration:(NSTimeInterval)d {
    say("Halves second half from " + n(o));
}
@end
@interface Plain : UIViewController
@end
@implementation Plain
@end
// A controller of a UIKit app that lays itself out as one of its day did:
// its view made at the upright size, a panel in it that its autoresizing
// grows with the view, and a strip across the top it lays out itself in
// -willAnimate, from the bounds it has then.
static std::string sized(CGSize s) { return n(lround(s.width)) + "x" + n(lround(s.height)); }
@interface Laid : UIViewController {
@public
    UIView* panel;
    UIView* strip;
}
@end
@implementation Laid
- (void)loadView { self.view = [[[UIView alloc] initWithFrame:CGRectMake(0, 0, 320, 480)] autorelease]; }
- (void)viewDidLoad {
    panel = [[UIView alloc] initWithFrame:self.view.bounds];
    panel.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [self.view addSubview:panel];
    strip = [[UIView alloc] initWithFrame:CGRectMake(0, 0, self.view.bounds.size.width, 44)];
    [self.view addSubview:strip];
}
- (void)willRotateToInterfaceOrientation:(UIInterfaceOrientation)o duration:(NSTimeInterval)d {
    say("will-rotate " + n(o) + ": view " + sized(self.view.bounds.size));
}
- (void)willAnimateRotationToInterfaceOrientation:(UIInterfaceOrientation)o duration:(NSTimeInterval)d {
    strip.frame = CGRectMake(0, 0, self.view.bounds.size.width, 44);
    say("will-animate " + n(o) + ": view " + sized(self.view.bounds.size));
}
- (void)didRotateFromInterfaceOrientation:(UIInterfaceOrientation)o {
    say("did-rotate from " + n(o) + ": panel " + sized(panel.frame.size) + ", strip " +
        n(lround(strip.frame.size.width)));
}
@end
static std::string placed(CGRect r) { return n(lround(r.origin.x)) + "+" + n(lround(r.origin.y)) + " " + sized(r.size); }
@interface Delegate : NSObject
@end
@implementation Delegate
- (void)application:(UIApplication*)a willChangeStatusBarOrientation:(UIInterfaceOrientation)o
           duration:(NSTimeInterval)d {
    say("delegate will-bar " + n(o));
}
- (void)application:(UIApplication*)a didChangeStatusBarOrientation:(UIInterfaceOrientation)o {
    say("delegate did-bar from " + n(o));
}
- (void)application:(UIApplication*)a willChangeStatusBarFrame:(CGRect)r { say("delegate will-frame " + placed(r)); }
- (void)application:(UIApplication*)a didChangeStatusBarFrame:(CGRect)r { say("delegate did-frame from " + placed(r)); }
@end
@interface Listener : NSObject
@end
@implementation Listener
- (void)willBar:(NSNotification*)note {
    say("note will-bar " + n([note.userInfo[UIApplicationStatusBarOrientationUserInfoKey] longValue]));
}
- (void)device:(NSNotification*)note { say("note device"); }
- (void)didBar:(NSNotification*)note {
    say("note did-bar from " + n([note.userInfo[UIApplicationStatusBarOrientationUserInfoKey] longValue]));
}
- (void)willFrame:(NSNotification*)note {
    say("note will-frame " + placed([note.userInfo[UIApplicationStatusBarFrameUserInfoKey] CGRectValue]));
}
- (void)didFrame:(NSNotification*)note {
    say("note did-frame from " + placed([note.userInfo[UIApplicationStatusBarFrameUserInfoKey] CGRectValue]));
}
@end

static std::vector<ios32::TurnStep> stepsNamed(const char* text) {
    static const char* const names[] = {"device", "question", "will-rotate", "will-bar", "bar", "shape",
                                        "did-bar", "will-animate", "device-note", "did-rotate"};
    std::vector<ios32::TurnStep> steps;
    std::string all = text;
    size_t at = 0;
    while (at < all.size()) {
        size_t end = all.find(' ', at);
        if (end == std::string::npos) end = all.size();
        const std::string one = all.substr(at, end - at);
        for (int i = 0; i < 10; ++i)
            if (one == names[i]) steps.push_back(static_cast<ios32::TurnStep>(i));
        at = end + 1;
    }
    return steps;
}

int main(int argc, char** argv) {
    @autoreleasepool {
        Listener* listener = [Listener new];
        NSNotificationCenter* centre = [NSNotificationCenter defaultCenter];
        [centre addObserver:listener selector:@selector(willBar:)
                       name:UIApplicationWillChangeStatusBarOrientationNotification object:nil];
        [centre addObserver:listener selector:@selector(device:)
                       name:UIDeviceOrientationDidChangeNotification object:nil];
        [centre addObserver:listener selector:@selector(didBar:)
                       name:UIApplicationDidChangeStatusBarOrientationNotification object:nil];
        [centre addObserver:listener selector:@selector(willFrame:)
                       name:UIApplicationWillChangeStatusBarFrameNotification object:nil];
        [centre addObserver:listener selector:@selector(didFrame:)
                       name:UIApplicationDidChangeStatusBarFrameNotification object:nil];
        ObjCBridge bridge;
        NSArray<UIViewController*>* controllers = @[[Root new], [Halves new], [Plain new]];
        Delegate* delegate = [Delegate new];
        // And a UIKit app launched upright: its view made in a window of the
        // upright screen, which the turn's shape gives the new screen's size
        // and lays its root's view out to, as the launcher's settle does.
        ObjCBridge laid_bridge;
        UIView* window = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 320, 480)];
        Laid* laid = [Laid new];
        laid.view.frame = window.bounds;
        [window addSubview:laid.view];
        // Each argument a turn: name;sdk;from;to;yes|no;steps. A name that
        // begins "layout:" is a turn of the app launched upright.
        for (int i = 1; i < argc; ++i) {
            NSArray<NSString*>* f = [@(argv[i]) componentsSeparatedByString:@";"];
            if (f.count != 6) continue;
            g_said.clear();
            const bool yes = [f[4] isEqualToString:@"yes"];
            const bool layout = [f[0] hasPrefix:@"layout:"];
            bridge.bar = [f[0] hasPrefix:@"the bar is up"];
            const long to = f[3].integerValue;
            const bool ran = runTheTurn(stepsNamed(f[5].UTF8String), layout ? &laid_bridge : &bridge,
                                        f[2].integerValue, to, layout ? @[laid] : controllers,
                                        f[1].doubleValue >= 8.0 ? @[] : nil, layout ? nil : delegate,
                                        ^bool { say("question"); return yes; },
                                        ^{
                                            if (!layout) {
                                                say("shape");
                                                return;
                                            }
                                            const bool wide = to == 3 || to == 4;
                                            window.bounds = CGRectMake(0, 0, wide ? 480 : 320,
                                                                       wide ? 320 : 480);
                                            laid.view.frame = window.bounds;
                                            say("shape " + sized(window.bounds.size));
                                        });
            std::string line = std::string(f[0].UTF8String) + (ran ? "" : " (stopped)") + " |";
            for (const std::string& s : g_said) line += " " + s + ",";
            if (line.back() == ',') line.pop_back();
            printf("%s\n", line.c_str());
        }
    }
    return 0;
}
"""


_HIDDEN_ROOT_SWIFT = """// Written by tests/checks/launcher.py, check_a_hidden_windows_root_is_left_unmade.
import UIKit
class UIWindow { var isHidden = true }  // a tool has no windows
class Root: UIViewController {
    var loads = 0
    override func viewDidLoad() { loads += 1 }
}
MainActor.assumeIsolated {
    enum Launcher {
@@MEMBER@@
        static func say(_ what: String, _ vc: Root, _ w: UIWindow) {
            let view = rootView(of: vc, in: w)
            print(what, "|", view == nil ? "none" : view === vc.viewIfLoaded ? "its view" : "another", vc.loads)
        }
    }
    let w = UIWindow(), vc = Root()
    Launcher.say("hidden", vc, w)
    w.isHidden = false
    Launcher.say("shown", vc, w)
    w.isHidden = true
    Launcher.say("hidden again", vc, w)
}
"""


@tier("mac")
def check_a_hidden_windows_root_is_left_unmade() -> None:
    """The settle leaves the controller of a window the guest keeps hidden without a view.

    UIKit makes a root's view as its window is shown. The settle after the launch asked every
    window's root for its view, and the controller of a main storyboard whose window the app had
    put one of its own in the place of ran its -viewDidLoad for a screen nobody sees: an iPhone 5
    says that never happens (tests/data/device_main_storyboard_iphone5_ios9.txt, "own").
    """
    print("\na hidden window's root is left unmade")
    member = _swift_member(read_source("ios32/GuestChrome.swift"),
                           "    private static func rootView(of vc: UIViewController, in w: UIWindow) -> UIView? {")
    error, said = _run_swift_on_catalyst(_HIDDEN_ROOT_SWIFT.replace("@@MEMBER@@", member.replace("private ", "")))
    check("the member builds and runs", error, "")
    check("no view is made for a hidden window, and one that is there is found",
          said, {"hidden": "none 0", "shown": "its view 1", "hidden again": "its view 1"})
    phone = dict(line.split("\t") for line in
                 (ROOT / "tests/data/device_main_storyboard_iphone5_ios9.txt").read_text().splitlines()
                 if line and not line.startswith("#"))
    after = phone["unshown"].split("; ")
    check("the phone never loaded that of a storyboard's window that was not shown",
          (after.count("controller made"), after.count("viewDidLoad")), (2, 1))


@tier("mac")
def check_a_turn_is_told_in_its_eras_order() -> None:
    """A turn of the device is told to the guest in the order its UIKit told it, and only where its rule allows it.

    The device turned and UIKit heard it before the app did: it asked the top
    controller and, where that said yes, began the turn --
    -willRotateToInterfaceOrientation:duration:, the status bar turned between
    the delegate's -application:willChangeStatusBarOrientation:duration: and its
    -application:didChangeStatusBarOrientation:, each before its notification and
    with the bar's frame after it, and the root view inside an animation that began
    with -willAnimateRotationToInterfaceOrientation:duration: (or, before iOS 8,
    the two halves of iOS 3 for a controller with only those); the app's own
    observers of the device's notification heard it after UIKit's, as the
    animation ran; -didRotateFromInterfaceOrientation: with where it was came when
    it ended. A turn between portrait and landscape gives the guest the new screen's
    shape before the animation, and before the bar's did-change to an app linked
    against iOS 8 or later. The order is an iPhone 5's (tests/data/
    device_turn_order_iphone5_ios9.txt). Nothing at all is told where the rule
    refuses the turn, nor to a guest that turns its own world.

    The steps are the core's (ios32::stepsOfATurn, **m32run --turn-steps**);
    runTheTurn, which runs them, is cut from the runtime and run on Mac
    Catalyst's UIKit with controllers, a delegate and observers that say what
    they are sent: a second turn is told from where the first left each
    controller, a controller with no method of the guest's is sent nothing,
    and a no at the question ends the turn there. And a UIKit app launched
    upright, its view made at the upright size, is turned to a landscape at
    once, back to portrait and to the other landscape: its view is the
    turned size by -willAnimate, and a panel its autoresizing sizes is the
    whole of it after each turn -- which is what an app of iOS 6 started on
    the landscape screen did not have, its views made half for the one size
    and half for the other.
    """
    print("\na turn is told in its era's order")
    full = "device question will-rotate will-bar bar did-bar shape will-animate device-note did-rotate"
    late = "device question will-rotate will-bar bar shape did-bar will-animate device-note did-rotate"
    flat = "device question will-rotate will-bar bar did-bar will-animate device-note did-rotate"
    table = [
        # allowed/own/from/to/sdk
        ("1/0/1/3/4.3", full),
        ("1/0/3/4/4.3", flat),
        ("1/0/3/1/7.1", full),
        ("1/0/1/4/8.0", late),
        ("1/0/4/3/9.0", flat),
        ("1/0/1/2/0", flat),
        ("1/0/4/1/0", full),
        # Refused, or where it is already, or no orientation: nothing.
        ("0/0/1/3/4.3", "none"),
        ("1/0/3/3/4.3", "none"),
        ("1/0/3/0/4.3", "none"),
        # A guest that turns its own world: nothing, whatever its rule says.
        ("1/1/3/4/4.3", "none"),
        ("1/1/4/3/4.3", "none"),
        ("1/1/3/1/4.3", "none"),
    ]
    asked = [a for a, _ in table]
    check("m32run --turn-steps: the era's order, the shape only between portrait and landscape, and nothing "
          "refused or to a guest that turns its own world",
          _m32run_table("--turn-steps", asked), [w for _, w in table])
    check("...and nothing at all under IOS32_ROTATE_AFTER_LAUNCH=0",
          _m32run_table("--turn-steps", asked[:6], {"IOS32_ROTATE_AFTER_LAUNCH": "0"}), ["none"] * 6)

    # The phone's own words for each step. The two it has none for are seen in what it adds to each: the bar's new
    # orientation, and the view's new size.
    words = {"controller asked": "question", "controller willRotate": "will-rotate", "delegate willOrientation": "will-bar",
             "delegate didOrientation": "did-bar", "controller willAnimate": "will-animate",
             "notification device": "device-note", "controller didRotate": "did-rotate"}

    def steps_of(told: str) -> str:
        steps, bar, view = [], None, None
        for one in told.split("; "):
            m = re.fullmatch(r"(\w+ \w+)(.*) \(bar (\d) \S+, view (\S+)\)", one)
            if bar not in (None, m[3]):
                steps.append("bar")
            if view not in (None, m[4]):
                steps.append("shape")
            bar, view = m[3], m[4]
            if m[1] in words:
                steps.append(words[m[1]])
        return " ".join(steps)

    phone = [line.split("\t") for line in (ROOT / "tests/data/device_turn_order_iphone5_ios9.txt").read_text().splitlines()
             if not line.startswith("#")]
    turn_of = {"toLandscape": "1/3", "toTheOther": "3/4", "toPortrait": "4/1"}
    ours = _m32run_table("--turn-steps", [f"1/0/{turn_of[name.split()[1]]}/{name.split()[0]}" for name, _ in phone])
    check("an iPhone 5 turned apps linked against four SDKs, each three times", len(phone), 12)
    check("...and told them so: it asks -shouldAutorotateToInterfaceOrientation: of the one from before iOS 6 alone",
          [o.removeprefix("device ").removeprefix("" if name.startswith("4.3") else "question ")
           for o, (name, _) in zip(ours, phone)],
          [steps_of(told) for _, told in phone])
    check("...the delegate always before the notification, the orientation before the frame",
          {tuple(re.findall(r"(?:delegate|notification) (?:will|did)(?:Orientation|Frame)", told)) for _, told in phone},
          {tuple(f"{who} {half}{what}" for half in ("will", "did") for what in ("Orientation", "Frame")
                 for who in ("delegate", "notification"))})
    rt = read_source("core/host/guest_runtime.mm")
    try:
        at = rt.index("static bool runTheTurn(")
        cut = rt[at:rt.index("\n}\n", at) + 3]
        at = rt.index("static double secondsOfATurn(")
        cut = rt[at:rt.index("\n}\n", at) + 3] + cut
    except ValueError:
        check("runTheTurn is where the cut looks for it", False, True)
        return
    turns = [
        ("portrait to landscape, SDK 4.3", "4.3", 1, 3, "yes", full),
        ("and back to portrait", "4.3", 3, 1, "yes", full),
        ("upright to the other landscape, SDK 8.0", "8.0", 1, 4, "yes", late),
        ("the bar is up, SDK 4.3", "4.3", 4, 3, "yes", flat),
        ("the controller says no at the turn", "4.3", 4, 3, "no", flat),
        ("layout: launched upright, turned at once to 3", "6.1", 1, 3, "yes", full),
        ("layout: back to portrait", "6.1", 3, 1, "yes", full),
        ("layout: to the other landscape", "6.1", 1, 4, "yes", full),
        ("layout: from that landscape to the first", "6.1", 4, 3, "yes", flat),
    ]
    sdk = subprocess.run(["xcrun", "--sdk", "macosx", "--show-sdk-path"],
                         capture_output=True, text=True).stdout.strip()
    frameworks = f"{sdk}/System/iOSSupport/System/Library/Frameworks"
    with tempfile.TemporaryDirectory() as tmp:
        program = Path(tmp) / "turn.mm"
        program.write_text(_TURN_ORDER_DRIVER.replace("//@@CUT@@", cut))
        exe = Path(tmp) / "turn"
        try:
            built = subprocess.run(
                ["xcrun", "clang++", "-std=c++17", "-fno-objc-arc", "-fblocks", "-w",
                 "-target", f"{platform.machine()}-apple-ios17.0-macabi", "-isysroot", sdk,
                 "-iframework", frameworks, "-F", frameworks,
                 "-framework", "UIKit", "-framework", "Foundation",
                 "-o", str(exe), str(program)], capture_output=True, text=True, timeout=600)
            ran = (subprocess.run([str(exe), *(";".join(map(str, t)) for t in turns)],
                                  capture_output=True, text=True, timeout=120)
                   if built.returncode == 0 else None)
        except subprocess.TimeoutExpired:
            built, ran = None, None
    check("run on Mac Catalyst's UIKit: the delegate, the observers and each controller with a method of its own, "
          "in the steps' order, none of them since iOS 8; from where each was turned; stopped by a no; "
          "and an app launched upright laid out whole at each turn, landscape to portrait and back",
          (built.returncode if built else "timed out", built.stderr.strip()[-1500:] if built else "",
           ran.stdout.splitlines() if ran else None),
          (0, "", [
              "portrait to landscape, SDK 4.3 | device 3, question, Root will-rotate 3, delegate will-bar 3, "
              "note will-bar 3, bar 3, delegate did-bar from 1, note did-bar from 1, shape, Root will-animate 3, "
              "Halves first half 3, Halves between 3, Halves second half from 1, note device, Root did-rotate from 1",
              "and back to portrait | device 1, question, Root will-rotate 1, delegate will-bar 1, note will-bar 1, "
              "bar 1, delegate did-bar from 3, note did-bar from 3, shape, Root will-animate 1, Halves first half 1, "
              "Halves between 1, Halves second half from 3, note device, Root did-rotate from 3",
              "upright to the other landscape, SDK 8.0 | device 4, question, delegate will-bar 4, note will-bar 4, "
              "bar 4, shape, delegate did-bar from 1, note did-bar from 1, note device",
              "the bar is up, SDK 4.3 | device 3, question, Root will-rotate 3, delegate will-bar 3, note will-bar 3, "
              "delegate will-frame 300+0 20x480, note will-frame 300+0 20x480, bar 3, delegate did-bar from 4, "
              "note did-bar from 4, delegate did-frame from 0+0 20x480, note did-frame from 0+0 20x480, "
              "Root will-animate 3, Halves first half 3, Halves between 3, Halves second half from 4, note device, "
              "Root did-rotate from 4",
              "the controller says no at the turn (stopped) | device 3, question",
              "layout: launched upright, turned at once to 3 | device 3, question, will-rotate 3: view 320x480, "
              "note will-bar 3, bar 3, note did-bar from 1, shape 480x320, will-animate 3: view 480x320, note device, "
              "did-rotate from 1: panel 480x320, strip 480",
              "layout: back to portrait | device 1, question, will-rotate 1: view 480x320, note will-bar 1, bar 1, "
              "note did-bar from 3, shape 320x480, will-animate 1: view 320x480, note device, "
              "did-rotate from 3: panel 320x480, strip 320",
              "layout: to the other landscape | device 4, question, will-rotate 4: view 320x480, note will-bar 4, "
              "bar 4, note did-bar from 1, shape 480x320, will-animate 4: view 480x320, note device, "
              "did-rotate from 1: panel 480x320, strip 480",
              "layout: from that landscape to the first | device 3, question, will-rotate 3: view 480x320, "
              "note will-bar 3, bar 3, note did-bar from 4, will-animate 3: view 480x320, note device, "
              "did-rotate from 4: panel 480x320, strip 480",
          ]))
    turn = rt[rt.index("static void turnWithTheDevice(int to, int before, uint64_t session, int tries) {"):]
    turn = turn[:turn.index("\n}\n")]
    check("the runtime asks the rule at the turn, as UIKit asked, runs the core's steps with the guest's turn "
          "held, and says each turn in the log with its reason",
          _in_order(turn, "if (!turnRuleNow(before, &r, &top)) {",
                    "ios32::stepsOfATurn(allowed, r.turned_by_launcher, before, to, r.sdk);",
                    "if (steps.empty()) {", 'logf("ios32: the device turned to %d; %s is left told %d',
                    "GuestTurn turn(*b, 0.5);",
                    "runTheTurn(steps, b, before, to, told, since8, delegate, question, shape)",
                    'logf("ios32: turned %s from %d to %d with the device'), True)


_TURN_WITH_THE_DEVICE_SWIFT = r"""// Written by tests/checks/launcher.py, check_a_landscape_guest_turns_between_the_landscapes:
// HostFollow.mask and .names as ios32/Ios32App.swift has them, ios32/Landscape.swift,
// and GuestTransition.quarterTurn as ios32/GuestChrome.swift has it, over a
// stand-in for the runtime's two answers it reads, on Mac Catalyst's UIKit.
import UIKit

//@@LANDSCAPE@@

final class Ios32AppEntry {}
enum Ios32Runtime {
    nonisolated(unsafe) static var told = 3
    nonisolated(unsafe) static var turnedFor: UInt = 1 << 3
    nonisolated(unsafe) static var declared: UInt = 0
    nonisolated(unsafe) static var launch = 1
    nonisolated(unsafe) static var rotates = true
    static func guestInterfaceOrientation() -> Int { told }
    static func runningApp() -> Ios32AppEntry? { nil }
    static func orientations(for app: Ios32AppEntry?) -> UIInterfaceOrientationMask {
        UIInterfaceOrientationMask(rawValue: turnedFor)
    }
    static func guestStatedOrientation() -> UIInterfaceOrientationMask { [] }
    static func declaredOrientations(for app: Ios32AppEntry) -> UIInterfaceOrientationMask {
        UIInterfaceOrientationMask(rawValue: declared)
    }
    static func launchOrientation(for app: Ios32AppEntry?) -> Int { launch }
    static func rotatesAfterLaunch() -> Bool { rotates }
}
@MainActor
enum HostOrientation {
    static var current: UIInterfaceOrientation = .portrait
//@@HOSTMASK@@
}
@MainActor
enum HostFollow {
//@@MASK@@
}
@MainActor
enum GuestTransition {
//@@QUARTER@@
}

func r(_ v: CGFloat) -> Int { Int(v.rounded()) }

// The launcher's types are the main actor's, as the app's are.
MainActor.assumeIsolated {
    let masks: [(String, Int, UInt, Bool)] = [
        ("a landscape app that does not listen, told 3", 3, 1 << 3, false),
        ("...told 4", 4, 1 << 4, false),
        ("a landscape app that listens, told 3", 3, 0x18, false),
        ("a portrait app, its rule portrait alone", 1, 1 << 1, false),
        ("a portrait app whose rule allows all four, on a phone", 1, 0x1e, false),
        ("...on an iPad", 1, 0x1e, true),
        ("an app of portrait and landscape told 3", 3, 0x1a, false),
        ("nothing at all", 0, 0, false),
    ]
    for (name, told, follows, pad) in masks {
        print("allowed | \(name) | \(HostFollow.names(HostFollow.mask(told: told, follows: follows, pad: pad)))")
    }
    // The guest draws its 480x320 world into its upright window turned as its
    // era turned it for the landscape it draws for (Landscape.uikitsTurn), and
    // the launcher turns the window by quarterTurn, which asks what the guest is
    // told and the mask the host was turned by. The scene is the way the device
    // is held in either landscape, so the picture is upright where the two turns
    // cancel, and a press at the top right of the scene lands at the top right
    // of the world.
    let turns: [(String, Int, Int, UInt)] = [
        ("drawn for 3, told 3", 3, 3, 1 << 3),
        ("the device turned, the guest told nothing: drawn for 3, told 3", 3, 3, 1 << 3),
        ("the guest said 4 of itself: drawn for 4, told 4", 4, 4, 1 << 4),
        ("were it told, and drew for 4 without a word: drawn for 4, told 3", 4, 3, 1 << 3),
        ("it said portrait and the host was not turned: drawn for 4, told 1", 4, 1, 1 << 4),
    ]
    // Which orientation the host is turned to for an app about to run, held
    // one way or the other: HostOrientation.mask(for:).
    let starts: [(String, UInt, Int, UIInterfaceOrientation, Bool)] = [
        ("both landscapes, starts LandscapeLeft, held upright", 0x18, 4, .portrait, true),
        ("...and not turned with the device after its launch", 0x18, 4, .portrait, false),
        ("both landscapes, starts LandscapeLeft, held LandscapeRight", 0x18, 4, .landscapeRight, true),
        ("both landscapes, starts LandscapeRight, held upright", 0x18, 3, .portrait, true),
        ("LandscapeLeft alone, held LandscapeRight", 0x10, 4, .landscapeRight, true),
        ("portrait and landscape, held LandscapeRight", 0x1a, 1, .landscapeRight, true),
        ("portrait and landscape, held upright", 0x1a, 1, .portrait, true),
        ("portrait alone, held LandscapeLeft", 0x02, 1, .landscapeLeft, true),
    ]
    for (name, declared, launch, held, rotates) in starts {
        Ios32Runtime.declared = declared
        Ios32Runtime.launch = launch
        Ios32Runtime.rotates = rotates
        HostOrientation.current = held
        print("starts | \(name) | \(HostFollow.names(HostOrientation.mask(for: Ios32AppEntry())))")
    }
    for (name, draws, told, turnedFor) in turns {
        Ios32Runtime.told = told
        Ios32Runtime.turnedFor = turnedFor
        let world = CGAffineTransform(rotationAngle: Landscape(interface: draws)!.uikitsTurn)
        let window = CGAffineTransform(rotationAngle: GuestTransition.quarterTurn)
        let up = CGPoint(x: 0, y: -1).applying(world).applying(window)
        let press = CGPoint(x: 240, y: -160).applying(window.inverted()).applying(world.inverted())
        print("\(name) | up \(r(up.x)),\(r(up.y)) | a press at the top right lands at \(r(press.x)),\(r(press.y))")
    }
    // A window's axis on its scene against the one its transform gives it:
    // turned with its scene, or half a turn behind it.
    let axes: [(String, CGVector, CGVector)] = [
        ("unturned, with its scene", CGVector(dx: 0.84, dy: 0), CGVector(dx: 0.84, dy: 0)),
        ("unturned, left behind", CGVector(dx: -0.84, dy: 0), CGVector(dx: 0.84, dy: 0)),
        ("turned for 3, with its scene", CGVector(dx: 0, dy: -1.19), CGVector(dx: 0, dy: -1.19)),
        ("turned for 3, left behind", CGVector(dx: 0, dy: 1.19), CGVector(dx: 0, dy: -1.19)),
    ]
    for (name, seen, meant) in axes {
        print("window | \(name) | \(GuestTransition.halfATurnBehind(seen: seen, meant: meant) ? "behind" : "with")")
    }
}
"""


_TURNED_ACCELERATION_DRIVER = r"""// Written by tests/checks/launcher.py, check_a_landscape_guest_turns_between_the_landscapes:
// newTurnedAcceleration, cut from core/src/bridge/objc_bridge/trampoline_helpers.mm, handed a
// reading of the device's.
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <objc/message.h>
#include <cstdio>

//@@CUT@@

int main() {
    @autoreleasepool {
        Class base = objc_getClass("UIAcceleration");
        if (!base) {
            printf("no UIAcceleration\n");
            return 0;
        }
        Class c = objc_allocateClassPair(base, "DeviceReading", 0);
        const double values[] = {0.25, -0.5, -0.75, 12.5};
        const char* const names[] = {"x", "y", "z", "timestamp"};
        for (int i = 0; i < 4; ++i) {
            const double v = values[i];
            class_addMethod(c, sel_registerName(names[i]),
                            imp_implementationWithBlock(^double(id) { return v; }), "d16@0:8");
        }
        objc_registerClassPair(c);
        id device = [[c alloc] init];
        auto get = (double (*)(id, SEL))objc_msgSend;
        for (int i = 0; i < 2; ++i) {
            id turned = newTurnedAcceleration(device);
            printf("%s | a UIAcceleration %d | %g %g %g at %g | the device's %g %g %g\n",
                   class_getName(object_getClass(turned)), [turned isKindOfClass:base] ? 1 : 0,
                   get(turned, sel_registerName("x")), get(turned, sel_registerName("y")),
                   get(turned, sel_registerName("z")), get(turned, sel_registerName("timestamp")),
                   get(device, sel_registerName("x")), get(device, sel_registerName("y")),
                   get(device, sel_registerName("z")));
            id weak = nil;
            objc_storeWeak(&weak, turned);
            { ReleasedAfterTheCall call; call.held = turned; }
            printf("after the call | %s\n", objc_loadWeak(&weak) ? "still held" : "freed");
            objc_storeWeak(&weak, nil);
        }
        printf("not a reading | %s\n", newTurnedAcceleration((id)@"no") ? "turned" : "nil");
    }
    return 0;
}
"""


@tier("mac")
def check_a_landscape_guest_turns_between_the_landscapes() -> None:
    """A landscape guest turns between the two landscapes as the device does: the scene, the picture, the touches and the way out.

    The host allows the scene both landscapes while a landscape guest is
    followed, whatever the guest is told: the scene is then the way the
    device is held, and a picture is upright in it where the guest's own
    turn of its world and the launcher's turn of its window cancel. For a
    guest that turns its own world, that turn is GuestTransition.quarterTurn,
    asked of the orientation the guest is told at every placement. Such a
    guest is told nothing of the device's turn: it keeps drawing for the
    landscape it has, keeps its window's turn, and the scene's half turn
    alone keeps it upright. Told, one that reads the device every frame drew
    for the other without a word and came up upside down, which is the row
    that shows why. What it says of itself with the bar is still what it is
    told from then on (**m32run --told-after-turns**), and its window's
    quarter turns with it. A press goes back through the same two turns and
    lands on what is drawn under it. The way out is placed in the scene's own
    coordinates by the follower, which hears the turn first; and after a half
    turn the follower says, of each of the guest's windows, whether UIKit
    turned it with its scene (GuestTransition.halfATurnBehind, a row a
    case). Held upright, a landscape app whose
    plist names both landscapes is started in the one its plist starts it in
    (HostOrientation.mask(for:)), where the system chose LandscapeRight, and
    as before under IOS32_ROTATE_AFTER_LAUNCH=0.

    HostOrientation.mask(for:), HostFollow.mask, ios32/Landscape.swift -- the one place the two
    landscapes are told apart, and the turn the era gave a world drawn for
    each -- and quarterTurn, over a stand-in for the two answers of the
    runtime it reads, are run on Mac Catalyst's UIKit; the rest is read where
    it is.
    """
    print("\na landscape guest turns between the landscapes")
    app = read_source("ios32/Ios32App.swift")
    chrome = read_source("ios32/GuestChrome.swift")
    try:
        follow = app[app.index("enum HostFollow {"):]
        follow = follow[:follow.index("\n}\n")]
        mask = _swift_member(follow, "    nonisolated static func mask(told: Int, follows: UInt, pad: Bool)")
        mask += "\n" + _swift_member(follow, "    nonisolated static func names(_ m: UIInterfaceOrientationMask)")
        quarter = _swift_member(chrome, "    static var quarterTurn: CGFloat {")
        quarter += "\n" + _swift_member(chrome, "    nonisolated static func halfATurnBehind(seen: CGVector, meant: CGVector) -> Bool {")
        hostmask = _swift_member(app, "    static func mask(for app: Ios32AppEntry) -> UIInterfaceOrientationMask {")
        landscape = read_source("ios32/Landscape.swift").replace("import CoreGraphics\n", "")
    except ValueError:
        check("HostFollow.mask, quarterTurn and Landscape are where the cut looks for them", False, True)
        return
    sdk = subprocess.run(["xcrun", "--sdk", "macosx", "--show-sdk-path"],
                         capture_output=True, text=True).stdout.strip()
    frameworks = f"{sdk}/System/iOSSupport/System/Library/Frameworks"
    with tempfile.TemporaryDirectory() as tmp:
        main = Path(tmp) / "main.swift"
        main.write_text(_TURN_WITH_THE_DEVICE_SWIFT.replace("//@@MASK@@", mask).replace("//@@QUARTER@@", quarter)
                        .replace("//@@LANDSCAPE@@", landscape).replace("//@@HOSTMASK@@", hostmask))
        exe = Path(tmp) / "turns"
        try:
            built = subprocess.run(
                ["xcrun", "--sdk", "macosx", "swiftc", "-target", f"{platform.machine()}-apple-ios17.0-macabi",
                 "-sdk", sdk, "-Fsystem", frameworks, "-module-cache-path", str(Path(tmp) / "modules"),
                 str(main), "-o", str(exe)], capture_output=True, text=True, timeout=600)
            ran = (subprocess.run([str(exe)], capture_output=True, text=True, timeout=60)
                   if built.returncode == 0 else None)
        except subprocess.TimeoutExpired:
            built, ran = None, None
    check("run on Mac Catalyst's UIKit: both landscapes for any landscape guest, upside down only on an iPad; "
          "held upright, the landscape the plist starts it in; the picture upright and a press on what is under "
          "it where the window is turned for what the guest draws, and a half turn out where it is not",
          (built.returncode if built else "timed out", built.stderr.strip()[-1500:] if built else "",
           ran.stdout.splitlines() if ran else None),
          (0, "", [
              "allowed | a landscape app that does not listen, told 3 | landscape right, landscape left",
              "allowed | ...told 4 | landscape right, landscape left",
              "allowed | a landscape app that listens, told 3 | landscape right, landscape left",
              "allowed | a portrait app, its rule portrait alone | portrait",
              "allowed | a portrait app whose rule allows all four, on a phone | portrait, landscape right, "
              "landscape left",
              "allowed | ...on an iPad | portrait, upside down, landscape right, landscape left",
              "allowed | an app of portrait and landscape told 3 | portrait, landscape right, landscape left",
              "allowed | nothing at all | portrait",
              "starts | both landscapes, starts LandscapeLeft, held upright | landscape left",
              "starts | ...and not turned with the device after its launch | landscape right, landscape left",
              "starts | both landscapes, starts LandscapeLeft, held LandscapeRight | landscape right",
              "starts | both landscapes, starts LandscapeRight, held upright | landscape right",
              "starts | LandscapeLeft alone, held LandscapeRight | landscape left",
              "starts | portrait and landscape, held LandscapeRight | landscape right",
              "starts | portrait and landscape, held upright | portrait",
              "starts | portrait alone, held LandscapeLeft | portrait",
              "drawn for 3, told 3 | up 0,-1 | a press at the top right lands at 240,-160",
              "the device turned, the guest told nothing: drawn for 3, told 3 | up 0,-1 | "
              "a press at the top right lands at 240,-160",
              "the guest said 4 of itself: drawn for 4, told 4 | up 0,-1 | "
              "a press at the top right lands at 240,-160",
              "were it told, and drew for 4 without a word: drawn for 4, told 3 | up 0,1 | "
              "a press at the top right lands at -240,160",
              "it said portrait and the host was not turned: drawn for 4, told 1 | up 0,-1 | "
              "a press at the top right lands at 240,-160",
              "window | unturned, with its scene | with",
              "window | unturned, left behind | behind",
              "window | turned for 3, with its scene | with",
              "window | turned for 3, left behind | behind",
          ]))
    # What the guest is told: the device alone, as a turn's first step
    # before the bar, the bar staying its own until it says the other; the
    # bar too for a turn UIKit made; the later of a turn and its word; a
    # launch forgets.
    runs = ["p3?d4?s4?", "s3?d4?s4?d3?", "@3?t4?", "s3?t4?s3?", "p1?t3?@4?", "t3?n?", "@3?t3@4?"]
    check("m32run --told-after-turns: the bar and the device a guest is answered from, turn by turn",
          _m32run_table("--told-after-turns", runs),
          ["3/3 3/4 4/4", "3/3 3/4 4/4 4/3", "3/3 4/4", "3/3 4/4 3/3", "1/1 3/3 3/3", "3/3 1/1", "3/3 3/3"])
    # And the accelerometer of a guest told no turn between the landscapes:
    # it steers by the device as held the way it draws.
    pairs = ["3/4", "4/3", "1/2", "2/1", "3/3", "3/1", "1/4", "0/3", "3/0"]
    check("m32run --accel-half-turn: half round where the guest draws for the one landscape and the device is "
          "held in the other, or upright and upside down; as it is where they agree or are a quarter apart",
          _m32run_table("--accel-half-turn", pairs),
          ["turned", "turned", "turned", "turned", "as it is", "as it is", "as it is", "as it is", "as it is"])
    check("...and as it is under IOS32_ROTATE_AFTER_LAUNCH=0",
          _m32run_table("--accel-half-turn", pairs[:4], {"IOS32_ROTATE_AFTER_LAUNCH": "0"}), ["as it is"] * 4)
    helpers = read_source("core/src/bridge/objc_bridge/trampoline_helpers.mm")
    try:
        at = helpers.index("static id newTurnedAcceleration(id reading) {")
        cut = helpers[at:helpers.index("\n};\n", helpers.index("struct ReleasedAfterTheCall {", at)) + 4]
    except ValueError:
        check("newTurnedAcceleration is where the cut looks for it", False, True)
        return
    with tempfile.TemporaryDirectory() as tmp:
        program = Path(tmp) / "turned.mm"
        program.write_text(_TURNED_ACCELERATION_DRIVER.replace("//@@CUT@@", cut))
        exe = Path(tmp) / "turned"
        try:
            built = subprocess.run(
                ["xcrun", "clang++", "-std=c++17", "-fno-objc-arc", "-fblocks", "-w",
                 "-target", f"{platform.machine()}-apple-ios17.0-macabi", "-isysroot", sdk,
                 "-iframework", frameworks, "-F", frameworks,
                 "-framework", "UIKit", "-framework", "Foundation",
                 "-o", str(exe), str(program)], capture_output=True, text=True, timeout=600)
            ran = (subprocess.run([str(exe)], capture_output=True, text=True, timeout=60)
                   if built.returncode == 0 else None)
        except subprocess.TimeoutExpired:
            built, ran = None, None
    check("run on Mac Catalyst's UIKit: the reading handed over is a UIAcceleration of x and y the other way "
          "round and z and the time as they were, a new one each time, freed when the call is over and not left "
          "in a pool; nothing for what is not a reading",
          (built.returncode if built else "timed out", built.stderr.strip()[-1500:] if built else "",
           ran.stdout.splitlines() if ran else None),
          (0, "", [
              "Ios32TurnedAcceleration | a UIAcceleration 1 | -0.25 0.5 -0.75 at 12.5 | the device's 0.25 -0.5 -0.75",
              "after the call | freed",
              "Ios32TurnedAcceleration | a UIAcceleration 1 | -0.25 0.5 -0.75 at 12.5 | the device's 0.25 -0.5 -0.75",
              "after the call | freed",
              "not a reading | nil",
          ]))
    call = read_source("core/src/bridge/objc_bridge/trampoline_call.mm")
    check("...handed to the guest's -accelerometer:didAccelerate: in place of the device's, before its arguments "
          "are given to it, where the two are half a turn apart",
          _in_order(call, "ReleasedAfterTheCall turned_reading;",
                    't->selector == "accelerometer:didAccelerate:"',
                    "const int told = hostInterfaceOrientation(), scene = sceneInterfaceOrientation();",
                    "const bool half = accelerationIsTurnedHalfRound(told, scene);",
                    "turned_reading.held = newTurnedAcceleration(*static_cast<id*>(avalues[3]));",
                    "if (turned_reading.held) *static_cast<id*>(avalues[3]) = turned_reading.held;",
                    "nativeStructToGuest(b->memory(), f, static_cast<const uint8_t*>(avalues[i]),"), True)
    look = app[app.index("    private static func look() {"):]
    look = look[:look.index("\n    }\n")]
    turned = _swift_member(follow, "    static func sceneTurned() {")
    place = chrome[chrome.index("    private func place(_ w: UIWindow) {"):]
    place = place[:place.index("\n    }\n")]
    check("the window is placed again after the guest's word and after a turn of the scene, the follower "
          "hears a turn before it places the way out, and the overlay's controller hears UIKit's own turn",
          (_in_order(look, "if HostFollow.following {", "HostFollow.guestSaid(mask)",
                     "GuestTransition.settleGuestWindows()"),
           _in_order(turned, "Ios32Runtime.theDeviceTurned(to: now.rawValue, from: was.rawValue)",
                     "GuestTransition.settleGuestWindows()",
                     "if (Landscape(interface: was.rawValue) != nil) == (Landscape(interface: now.rawValue) != nil) {",
                     "GuestTransition.sayWhetherTheWindowsTurnedWithTheScene(scene)", "allow(scene)"),
           _in_order(place, "HostFollow.tick()", "let turned = watchTheTurn(w)", "placeTheControls(w)"),
           "coordinator.animate(alongsideTransition: nil) { _ in\n"
           "            MainActor.assumeIsolated { HostFollow.transitionEnded() }" in chrome,
           "told: Ios32Runtime.guestInterfaceOrientation()," in quarter),
          (True, True, True, True, True))
    said = _swift_member(follow, "    static func guestSaid(_ said: UIInterfaceOrientationMask) {")
    check("...and the guest's word turns the host to its shape alone -- either landscape for a landscape -- "
          "never pinning it to one",
          ("let shape: UIInterfaceOrientationMask = said.isDisjoint(with: .landscape) ? said : .landscape" in said,
           "HostOrientation.adopt(" in follow, "Ios32AppDelegate.allowed = m" in follow),
          (True, False, True))


_CARRIED_THROUGH_A_TURN_SWIFT = r"""// Written by tests/checks/launcher.py, check_a_window_uikit_carries_through_a_turn_is_placed_again:
// GuestTransition.isWhereItWouldBePut as ios32/GuestChrome.swift has it and
// HostFollow.settlingFor and .stillSettling as ios32/Ios32App.swift has them,
// over a real UIView on Mac Catalyst's UIKit -- a window's frame, centre and
// transform are a view's, and a window cannot be made with no application --
// placed as a placement places a window, then carried through a half turn of
// a 874x402 scene as UIKit carries a window with a root controller: its frame
// mirrored across the scene.
import UIKit

enum GuestTransition {
//@@NEAR@@
}
enum HostFollow {
//@@SETTLING@@
}

MainActor.assumeIsolated {
    let scene = CGSize(width: 874, height: 402)
    let w = UIView(frame: CGRect(x: 0, y: 0, width: 568, height: 320))
    let turn = CGAffineTransform(scaleX: 1.19375, y: 1.19375)
    let at = CGPoint(x: 417, y: 191)
    // To a thousandth, and never a minus zero: a turn worked out leaves
    // 1e-14 in an edge that is nought.
    func f(_ v: CGFloat) -> String {
        let x = (Double(v) * 1000).rounded() / 1000
        return String(format: "%.3f", x == 0 ? 0 : x)
    }
    func say(_ name: String) {
        let r = w.frame
        let there = GuestTransition.isWhereItWouldBePut(centre: w.center, at: at, transform: w.transform, turn: turn)
        print("\(name) | frame \(f(r.minX)),\(f(r.minY)) \(f(r.width))x\(f(r.height)) | "
              + (there ? "where it would be put" : "moved"))
    }
    w.transform = turn
    w.center = at
    say("placed")
    // UIKit's carry: the window keeps its place on the glass, turned about its
    // own middle, so in the turned scene its frame is mirrored.
    let r = w.frame
    w.center = CGPoint(x: scene.width - r.maxX + r.width / 2, y: scene.height - r.maxY + r.height / 2)
    say("carried through a half turn")
    w.transform = turn
    w.center = at
    say("placed again")
    w.center = CGPoint(x: at.x + 1e-11, y: at.y - 1e-11)
    say("a placement worked out again")
    w.center = at
    w.transform = turn.rotated(by: .pi)
    say("turned half round about its middle")
    for since in [nil, 0, 0.5, 2.9, 3, 10, -1] as [TimeInterval?] {
        print("settling | \(since.map { String($0) } ?? "no turn") | \(HostFollow.stillSettling(since: since))")
    }

    // A window drawn elsewhere than its centre: the view it is in carried by
    // the half turn's distance, as UIKit may draw a window it carried while
    // its centre reads where it was put. Measured on the scene, moved by the
    // difference, measured again.
    let sceneView = UIView(frame: CGRect(origin: .zero, size: scene))
    let carrier = UIView(frame: sceneView.bounds)
    sceneView.addSubview(carrier)
    let drawnWindow = UIView(frame: CGRect(x: 0, y: 0, width: 568, height: 320))
    carrier.addSubview(drawnWindow)
    drawnWindow.transform = turn
    drawnWindow.center = at
    func drawn() -> CGRect { drawnWindow.convert(drawnWindow.bounds, to: sceneView) }
    func mid(_ r: CGRect) -> CGPoint { CGPoint(x: r.midX, y: r.midY) }
    func sayDrawn(_ name: String) {
        let r = drawn()
        let there = GuestTransition.isWhereItWouldBePut(centre: mid(r), at: at, transform: drawnWindow.transform,
                                                        turn: turn)
        print("drawn | \(name) | centre \(f(drawnWindow.center.x)),\(f(drawnWindow.center.y)) | drawn at "
              + "\(f(r.minX)),\(f(r.minY)) | " + (there ? "in place" : "out of place"))
    }
    sayDrawn("put, nothing carried")
    print("drawn | its shift then | " + (GuestTransition.shiftToBeDrawn(at: at, drawn: mid(drawn())).map {
        "\(f($0.dx)),\(f($0.dy))" } ?? "none"))
    carrier.transform = CGAffineTransform(translationX: 40, y: 20)
    sayDrawn("carried")
    if let shift = GuestTransition.shiftToBeDrawn(at: at, drawn: mid(drawn())) {
        print("drawn | its shift | \(f(shift.dx)),\(f(shift.dy))")
        drawnWindow.center = CGPoint(x: drawnWindow.center.x + shift.dx, y: drawnWindow.center.y + shift.dy)
    }
    sayDrawn("moved by it")
    print("drawn | within half a point | " + (GuestTransition.shiftToBeDrawn(
        at: at, drawn: CGPoint(x: at.x + 0.4, y: at.y - 0.4)) == nil ? "none" : "a shift"))

    // UIKit's view around a root, left by a turn at the scene's distance
    // inside a window that is where it was put, and given its holder's bounds.
    let window = UIView(frame: CGRect(x: 0, y: 0, width: 568, height: 320))
    let holder = UIView(frame: window.bounds.offsetBy(dx: 33.5, dy: 16.75))
    window.addSubview(holder)
    print("holder | left by the turn | fills \(GuestTransition.fills(holder.frame, window.bounds))")
    holder.frame = window.bounds
    print("holder | given its holder's bounds | fills \(GuestTransition.fills(holder.frame, window.bounds))")
    print("holder | 0.4 off | fills \(GuestTransition.fills(window.bounds.offsetBy(dx: 0.4, dy: 0), window.bounds))")

    // Which windows a settle places. A window UIKit carried upright has the
    // frame it set divided by our transform for its bounds: 319.99999999999994
    // wide, under 320.
    let carried = CGSize(width: 319.99999999999994, height: 567.99999999999989)
    let upright = CGSize(width: 320, height: 568)
    let rows: [(String, CGSize, CGSize, Bool, Bool)] = [
        ("carried upright by UIKit, ours and given the screen", carried, upright, true, true),
        ("the same size alone", carried, upright, false, false),
        ("the landscape size with the upright screen told, ours", CGSize(width: 568, height: 320), upright, true, false),
        ("ours and given the screen, a size no screen is", CGSize(width: 300, height: 450),
         CGSize(width: 300, height: 450), true, true),
        ("ours and never given it, the size it was told", CGSize(width: 300, height: 450),
         CGSize(width: 300, height: 450), true, false),
        ("ours, slipped to 320x290.914", CGSize(width: 320, height: 290.914), upright, true, false),
        ("the guest's own small window", CGSize(width: 200, height: 100), upright, false, false),
    ]
    for (name, size, want, transformed, given) in rows {
        print("settles | \(name) | \(GuestTransition.aSettlePlaces(size: size, want: want, transformed: transformed, given: given))")
    }
    // The window the follower found 1.2 s after the turn upright: the right
    // size, centred at 211,417 with LandscapeLeft's 1.194 where the fit puts
    // it at 201,473 with 1.256.
    let places = GuestTransition.aSettlePlaces(size: carried, want: upright, transformed: true, given: true)
    let there = GuestTransition.isWhereItWouldBePut(
        centre: CGPoint(x: 211, y: 417), at: CGPoint(x: 201, y: 473),
        transform: CGAffineTransform(scaleX: 1.19375, y: 1.19375),
        turn: CGAffineTransform(scaleX: 1.25625, y: 1.25625))
    print("settles | the right size, the wrong centre and turn | "
          + (places && !there ? "placed" : places ? "left where it is" : "never reached"))
}
"""


@tier("mac")
def check_a_window_uikit_carries_through_a_turn_is_placed_again() -> None:
    """A guest window UIKit moves as it finishes a turn of the scene is placed again.

    UIKit carries a window with a root controller through a turn of its
    scene: turned half round, from one landscape to the other, the window
    keeps its place on the glass and is turned about its own middle, so its
    frame comes out mirrored across the scene. The window the launcher fits
    does not fill the scene -- the room leaves the way out's strip and the
    home indicator's -- and an app of iOS 6 placed at 77.975,0 in a 874x402
    scene came out at 117.975,20 after LandscapeLeft to LandscapeRight, its
    picture forty points right and twenty down with its foot cut off. The
    turn had been heard and the windows settled before UIKit moved it, and a
    turn between the landscapes changes no size, so nothing placed it again.

    The follower notes when it heard a turn (HostFollow.sceneTurned) and,
    for three seconds after it (HostFollow.settling), asks whether a window a
    placement gave the guest's screen is no longer where a placement would
    put it (GuestTransition.aPlacedWindowWasMoved, by the comparison the
    placement itself leaves a window alone by, isWhereItWouldBePut): at the
    end of UIKit's transition (HostFollow.transitionEnded) and at each tick
    (GuestControls.place), and settles the windows where it is, which places
    it by the fit every placement uses.

    That was not enough: turned LandscapeLeft, upright and LandscapeRight
    within half a second, the same app came out at the same place and
    nothing said it had moved -- the window's centre read where it had been
    put. So where a window is, for a placement and for the follower, is where
    it is drawn on its scene by UIKit's account (its bounds carried into the
    scene's coordinate space), and a placement moves a window by however far
    UIKit draws it from where it was put, measuring again and putting it back
    where the picture did not follow (keepDrawnWhereItIsPut). The follower
    looks as the turn is heard, as UIKit's transition ends, and 0.4 and 1.2
    seconds after the last turn, gives UIKit's views between a window and its
    root their holder's bounds where a turn left one elsewhere
    (fillTheRootsHolders), and says where each window is, a few times a turn
    (sayWhereTheWindowsAre). The comparison, the shift and the holder's fill
    are run on Mac Catalyst's UIKit with real views -- one placed as a window
    is, carried, measured where it is drawn, moved by the difference; a
    holder left at the scene's distance and filled; the rest is read where it
    is.
    """
    print("\na window UIKit carries through a turn is placed again")
    chrome = read_source("ios32/GuestChrome.swift")
    app = read_source("ios32/Ios32App.swift")
    try:
        follow = app[app.index("enum HostFollow {"):]
        follow = follow[:follow.index("\n}\n")]
        near = (_swift_member(chrome, "    nonisolated static func isWhereItWouldBePut(centre: CGPoint, at: CGPoint,")
                + "\n" + _swift_member(chrome, "    nonisolated static func shiftToBeDrawn(at: CGPoint, drawn: CGPoint) -> CGVector? {")
                + "\n" + _swift_member(chrome, "    nonisolated static func fills(_ frame: CGRect, _ bounds: CGRect) -> Bool {")
                + "\n" + _swift_member(chrome, "    nonisolated private static func isScreenSized(_ size: CGSize) -> Bool {")
                + "\n" + _swift_member(chrome, "    nonisolated private static func nearly(_ a: CGSize, _ b: CGSize) -> Bool {")
                + "\n" + _swift_member(chrome, "    nonisolated static func aSettlePlaces(size: CGSize, want: CGSize, transformed: Bool, given: Bool) -> Bool {"))
        settling = (follow[follow.index("    nonisolated static let settlingFor: TimeInterval"):].split("\n", 1)[0]
                    + "\n" + _swift_member(follow, "    nonisolated static func stillSettling(since: TimeInterval?) -> Bool {"))
        moved = _swift_member(chrome, "    static func aPlacedWindowWasMoved() -> String? {")
        tick = _swift_member(chrome, "    private func place(_ w: UIWindow) {")
        turned = _swift_member(follow, "    static func sceneTurned() {")
        ended = _swift_member(follow, "    static func transitionEnded() {")
        end = _swift_member(follow, "    static func end() {")
        settle = _swift_member(chrome, "    static func settleGuestWindows() {")
        place = _swift_member(chrome, "    private static func place(_ w: UIWindow, resizing: Bool) {")
    except ValueError:
        check("the members are where the cut looks for them", False, True)
        return
    sdk = subprocess.run(["xcrun", "--sdk", "macosx", "--show-sdk-path"],
                         capture_output=True, text=True).stdout.strip()
    frameworks = f"{sdk}/System/iOSSupport/System/Library/Frameworks"
    with tempfile.TemporaryDirectory() as tmp:
        main = Path(tmp) / "main.swift"
        main.write_text(_CARRIED_THROUGH_A_TURN_SWIFT.replace("//@@NEAR@@", near).replace("//@@SETTLING@@", settling))
        exe = Path(tmp) / "carried"
        try:
            built = subprocess.run(
                ["xcrun", "--sdk", "macosx", "swiftc", "-target", f"{platform.machine()}-apple-ios17.0-macabi",
                 "-sdk", sdk, "-Fsystem", frameworks, "-module-cache-path", str(Path(tmp) / "modules"),
                 str(main), "-o", str(exe)], capture_output=True, text=True, timeout=600)
            ran = (subprocess.run([str(exe)], capture_output=True, text=True, timeout=60)
                   if built.returncode == 0 else None)
        except subprocess.TimeoutExpired:
            built, ran = None, None
    check("run on Mac Catalyst's UIKit: a window placed is where it would be put, carried through a half turn "
          "it is mirrored across the scene -- 77.975,0 to 117.975,20 -- and moved, placed again it is back, a "
          "placement 1e-11 off is no move and a half turn of its own is one; a turn settles for three seconds",
          (built.returncode if built else "timed out", built.stderr.strip()[-1500:] if built else "",
           ran.stdout.splitlines() if ran else None),
          (0, "", [
              "placed | frame 77.975,0.000 678.050x382.000 | where it would be put",
              "carried through a half turn | frame 117.975,20.000 678.050x382.000 | moved",
              "placed again | frame 77.975,0.000 678.050x382.000 | where it would be put",
              "a placement worked out again | frame 77.975,0.000 678.050x382.000 | where it would be put",
              "turned half round about its middle | frame 77.975,0.000 678.050x382.000 | moved",
              "settling | no turn | false",
              "settling | 0.0 | true",
              "settling | 0.5 | true",
              "settling | 2.9 | true",
              "settling | 3.0 | false",
              "settling | 10.0 | false",
              "settling | -1.0 | false",
              "drawn | put, nothing carried | centre 417.000,191.000 | drawn at 77.975,0.000 | in place",
              "drawn | its shift then | none",
              "drawn | carried | centre 417.000,191.000 | drawn at 117.975,20.000 | out of place",
              "drawn | its shift | -40.000,-20.000",
              "drawn | moved by it | centre 377.000,171.000 | drawn at 77.975,0.000 | in place",
              "drawn | within half a point | none",
              "holder | left by the turn | fills false",
              "holder | given its holder's bounds | fills true",
              "holder | 0.4 off | fills true",
              "settles | carried upright by UIKit, ours and given the screen | true",
              "settles | the same size alone | true",
              "settles | the landscape size with the upright screen told, ours | true",
              "settles | ours and given the screen, a size no screen is | true",
              "settles | ours and never given it, the size it was told | false",
              "settles | ours, slipped to 320x290.914 | true",
              "settles | the guest's own small window | false",
              "settles | the right size, the wrong centre and turn | placed",
          ]))
    check("the follower notes when it heard a turn, before it tells the guest, and forgets it with the session",
          (_in_order(turned, "seen = now", "turnedAt = ProcessInfo.processInfo.systemUptime",
                     "Ios32Runtime.theDeviceTurned(to: now.rawValue, from: was.rawValue)"),
           "turnedAt = nil" in end,
           "stillSettling(since: turnedAt.map { ProcessInfo.processInfo.systemUptime - $0 })" in follow),
          (True, True, True))
    check("a moved window is one a settle places, given the guest's screen, not where a placement would put "
          "it by the fit every placement uses",
          ('w.layer.value(forKey: "ios32GivenTheScreen") != nil' in moved,
           "settlePlaces(w) {" in moved,
           "for w in Ios32Runtime.guestWindows() where settlePlaces(w) {" in settle,
           "let at = fitted(w).centre" in moved,
           "guard !isInPlace(w, at: at, turn: resting(w)) else { continue }" in moved,
           "if !resizes, isInPlace(w, at: at, turn: resting(w)) { return }" in place,
           "w.transform = resting(w)" in place),
          (True, True, True, True, True, True, True))
    inplace = _swift_member(chrome, "    private static func isInPlace(_ w: UIWindow, at: CGPoint, turn: CGAffineTransform) -> Bool {")
    drawn = _swift_member(chrome, "    private static func drawnAt(_ w: UIWindow) -> CGRect? {")
    keep = _swift_member(chrome, "    private static func keepDrawnWhereItIsPut(_ w: UIWindow, at: CGPoint) {")
    check("where a window is is where it is drawn on its scene, and a placement moves it by however far UIKit "
          "draws it from where it was put, puts it back where the picture did not follow, and says which",
          ("return w.convert(w.bounds, to: scene.coordinateSpace)" in drawn,
           "drawnAt(w).map { CGPoint(x: $0.midX - w.transform.tx, y: $0.midY - w.transform.ty) }" in chrome and
           "centre: drawnMiddle(w) ?? w.center" in inplace,
           _in_order(place, "w.transform = resting(w)", 'NSLog("ios32: fitted a guest window into',
                     "keepDrawnWhereItIsPut(w, at: fitted(w).centre)"),
           _in_order(keep, "let shift = shiftToBeDrawn(at: at, drawn: middle)",
                     "w.center = CGPoint(x: was.x + shift.dx, y: was.y + shift.dy)",
                     "so that it is drawn where it was put", "w.center = was", "did not move it there")),
          (True, True, True, True))
    look = _swift_member(follow, "    static func lookAfterATurn(_ number: Int, _ when: String) {")
    holders = _swift_member(chrome, "    static func fillTheRootsHolders() -> Int {")
    check("...looked at as the turn is heard, at the end of UIKit's transition, 0.4 and 1.2 seconds after it "
          "for the last turn alone, and at each tick while a turn settles; UIKit's views around a root given "
          "their holder's bounds, and the windows settled where one was moved",
          (_in_order(turned, "turnNumber += 1", "saysLeft = saysAfterATurn", "for after in looksAfterATurn {",
                     "lookAfterATurn(number,", "Ios32Runtime.theDeviceTurned(to: now.rawValue, from: was.rawValue)",
                     "allow(scene)", "lookAfterATurn(turnNumber,"),
           "nonisolated static let looksAfterATurn: [TimeInterval] = [0.4, 1.2]" in follow,
           _in_order(ended, "sceneTurned()", 'lookAfterATurn(turnNumber, "as UIKit finished turning the scene")'),
           _in_order(look, "guard number == turnNumber, following, settling, Ios32Runtime.isRunning() else { return }",
                     "if saysLeft > 0 {", "GuestTransition.sayWhereTheWindowsAre(when)",
                     "let filled = GuestTransition.fillTheRootsHolders()",
                     "let shifted = GuestTransition.aPlacedWindowWasMoved()",
                     "if shifted != nil || filled > 0 { GuestTransition.settleGuestWindows() }"),
           "coordinator.animate(alongsideTransition: nil) { _ in\n"
           "            MainActor.assumeIsolated { HostFollow.transitionEnded() }" in chrome,
           _in_order(tick, "HostFollow.tick()",
                     "let shifted = past && HostFollow.settling ? GuestTransition.aPlacedWindowWasMoved() : nil",
                     "shifted != nil {", "GuestTransition.settleGuestWindows()"),
           _in_order(holders, '(name.hasPrefix("UI") || name.hasPrefix("_UI")), h.transform.isIdentity,',
                     "!fills(h.frame, around.bounds) {", "h.frame = around.bounds")),
          (True, True, True, True, True, True, True))


@tier("mac")
def check_no_turn_to_an_orientation_the_rule_refuses() -> None:
    """A guest is not turned to an orientation its rule refuses: the host does not turn there, and what the guest is told stays.

    On a phone the host allows the scene only what the rule allows -- with
    both landscapes for a guest told a landscape, which is the same picture
    either way -- so the scene does not turn to anything else, and never
    upside down. Where the scene turns all the same -- an iPad turns with the
    device whatever an app allows, and a landscape guest is followed between
    the landscapes whatever it says -- the guest is told nothing: the steps
    are none, and what it was told before the scene turned is kept as its
    answer before anything is decided, so -statusBarOrientation and
    -[UIDevice orientation] do not move with the scene for a guest that is
    otherwise answered from it (**m32run --told-after-turns**). And a turn
    whose controller says no when it is asked at the turn stops there.
    """
    print("\nno turn to an orientation the rule refuses")
    check("m32run --turn-rule and --turn-steps: refused, and nothing told",
          (_m32run_table("--turn-rule", ["sdk:4.3,told:1,ctl:1,accepts:0x2",
                                         "sdk:6.1,told:1,ctl:1,plist:0x2,supported:0x1e",
                                         "sdk:4.3,told:1,ctl:1,accepts:0x6"]),
           _m32run_table("--turn-steps", ["0/0/1/3/4.3", "0/0/1/4/6.1", "0/0/1/2/4.3"])),
          (["0x2", "0x2", "0x2"], ["none", "none", "none"]))
    # Answered from the scene, a guest's bar followed the scene as it turned;
    # kept, it does not.
    check("m32run --told-after-turns: a turn refused keeps what the guest was told before the scene turned",
          _m32run_table("--told-after-turns", ["@3?@4?", "@3?t3@4?"]), ["3/3 4/4", "3/3 3/3"])
    rt = read_source("core/host/guest_runtime.mm")
    told = rt[rt.index("+ (void)theDeviceTurnedTo:(NSInteger)to from:(NSInteger)from {"):]
    told = told[:told.index("\n}\n")]
    check("the runtime keeps what the guest was told before it decides anything",
          _in_order(told, "const int before = ios32::interfaceOrientationTold((int)from);",
                    "if (before == to) {", "ios32::noteTheGuestWasTurnedTo(before);",
                    "turnWithTheDevice((int)to, before, g_session_number, 8);"), True)
    app = read_source("ios32/Ios32App.swift")
    allow = app[app.index("    private static func allow(_ scene: UIWindowScene, waited: Bool = false) {"):]
    allow = allow[:allow.index("\n    }\n")]
    check("the host allows the scene what the rule allows and asks for no turn of its own",
          ("let follows = UInt(Ios32Runtime.orientationsToFollow().rawValue)" in allow,
           "requestGeometryUpdate" in allow, "setNeedsUpdateOfSupportedInterfaceOrientations()" in allow),
          (True, False, True))


@tier("mac")
def check_an_app_of_both_is_turned_the_way_the_device_is_held() -> None:
    """An app that starts upright and names a landscape is turned at once after its launch to the way the device is held.

    On a phone of its day such an app launched upright and UIKit turned it at
    once to the way the phone was held; an iPad of 3.2 did the same for the
    template's four. It was left in its plist's first, whichever way the
    device was. Started on the landscape screen instead, an app of iOS 6
    could make half its views at the landscape size and half from its own idea of the
    orientation, and showed a content view 320 wide in a 568-wide window. So
    it starts upright, as it did, and the launcher says the way the device is
    held -- its scene's orientation -- before anything asks; where its plist
    starts it upright and names that one too, and is not the template's four
    on a phone (**m32run --launch-turn**), it is turned there from the
    launch's last settle by a turn like any other: its rule asked, its
    controllers told in their era's order, its screen given the landscape's
    shape between the bar and -willAnimate. That the views it made upright
    are then the landscape's size is check_a_turn_is_told_in_its_eras_order's
    to show. One that turns its own view (Unity 3) is left as it was.
    """
    print("\nan app of both is turned the way the device is held")
    # plist/all_four/first/held/as_pad/host_pad
    table = [
        ("0x1a/0/1/3/0/0", "3"),     # portrait and both landscapes, held LandscapeRight
        ("0x1a/0/1/4/0/0", "4"),     # ...held LandscapeLeft
        ("0x0a/0/1/3/0/0", "3"),     # portrait and LandscapeRight, held that way
        ("0x0a/0/1/4/0/0", "0"),     # held the landscape it does not name
        ("0x1a/0/3/1/0/0", "0"),     # its plist starts it in a landscape: not this rule's
        ("0x1a/0/3/4/0/0", "0"),
        ("0x02/0/1/3/0/0", "0"),     # portrait alone
        ("0x1e/1/1/3/0/0", "0"),     # the template's four, on a phone
        ("0x1e/1/1/3/1/1", "3"),     # ...on an iPad, which required it
        ("0x1e/1/1/2/1/1", "2"),     # an iPad held upside down
        ("0x1e/0/1/2/0/0", "0"),     # a phone never turns upside down
        ("0x1a/0/1/1/0/0", "0"),     # held upright
        ("0x1a/0/1/0/0/0", "0"),     # nothing said
    ]
    asked = [a for a, _ in table]
    check("m32run --launch-turn: the way the device is held for an app that starts upright and names it, "
          "none for any other",
          _m32run_table("--launch-turn", asked), [w for _, w in table])
    check("...and none under IOS32_ROTATE_AFTER_LAUNCH=0",
          _m32run_table("--launch-turn", asked, {"IOS32_ROTATE_AFTER_LAUNCH": "0"}), ["0"] * len(asked))
    model = read_source("ios32/LauncherModel.swift")
    launch = _swift_member(model, "    func launch(_ app: Ios32AppEntry, then: (() -> Void)?) {")
    again = _swift_member(model, "    private func startAgain(")
    check("the launcher says the way the device is held before it turns the host for the app, and before the "
          "shape worked out before the boot asks",
          (_in_order(launch, "Ios32Runtime.setHeldOrientation(HostOrientation.current.rawValue)",
                     "HostOrientation.adopt(HostOrientation.mask(for: app))",
                     "self.shapeBeforeTheBoot(of: app)"),
           _in_order(again, "Ios32Runtime.setHeldOrientation(HostOrientation.current.rawValue)",
                     "HostOrientation.adopt(HostOrientation.mask(for: app))")),
          (True, True))
    rt = read_source("core/host/guest_runtime.mm")
    boot = rt[rt.index("    g_launch_turn = guestLaunchTurn(app.directory);"):]
    boot = boot[:boot.index("    // Each app speaks for itself; the last one's word must not outlive it.")]
    check("the launch keeps the turn for later and starts the app as its plist does: its own screen, and its "
          "plist's orientation as its answer",
          (_in_order(boot, "if (g_launch_turn && guestTurnsItsOwnView(app.directory)) g_launch_turn = 0;",
                     "forgetWhatTheLastGuestSaid();",
                     "const int which =\n            ios32::interfaceOrientationNamed(",
                     "setGuestDeclaredOrientation(which);"),
           "giveTheGuestTheScreenOf" in boot),
          (True, False))
    at = rt.index("+ (void)turnWithTheDeviceAtTheLaunch {")
    turn = rt[at:rt.index("\n}\n", at)]
    check("the turn at the launch is made once, to where the device is now, from what the guest is told, as "
          "any turn of the device is",
          _in_order(turn, "const int to = g_launch_turn;\n    g_launch_turn = 0;",
                    "const int scene = ios32::sceneInterfaceOrientation();",
                    "const int told = ios32::hostInterfaceOrientation();",
                    "if (scene < 1 || scene > 4 || scene == told) return;",
                    "ios32::noteTheGuestWasTurnedTo(told);",
                    "turnWithTheDevice(scene, told, g_session_number, 8);"), True)
    app = read_source("ios32/Ios32App.swift")
    begin = app[app.index("    static func begin(tries: Int = 12) {"):]
    begin = begin[:begin.index("\n    }\n")]
    check("...from the launch's last settle, once the scene is where the launch put it and before the host "
          "is allowed what the rule allows",
          _in_order(begin, "seen = now", "Ios32Runtime.turnWithTheDeviceAtTheLaunch()",
                    "GuestTransition.settleGuestWindows()", "allow(scene)"), True)
    check("m32run --turn-screen: the screen a turn gives, following its orientation, upright bounds before iOS 8",
          _m32run_table("--turn-screen", ["320x480/3/1", "320x568/4/0", "480x320/1/1", "768x1024@1/3/1",
                                          "480x320/4/1"]),
          ["480x320 1 1 1", "568x320 1 0 1", "320x480 1 1 1", "1024x768@1 1 1 1", "480x320 1 1 0"])


@tier("anywhere")
def check_a_press_lands_inside_the_window() -> None:
    """A press point is taken from the part of a view inside the window.

    A view some 1e20 points across passed the on-screen test, and its grid
    points went into a candidate key as Int(p.x / 8): past Int's range, the
    conversion trapped and took the launcher with it.
    """
    print("\na press lands inside the window")
    walk = read_source("ios32/GuestCrawler.swift")
    arm = walk[walk.index("if collect, inside, pressable, onScreen {"):]
    arm = arm[:arm.index("guard descend else { return }")]
    check("centre, grid points, grid rows and the big-view test all read the visible part",
          ("let seen = frame.intersection(w.bounds)" in arm,
           "let centre = CGPoint(x: seen.midX, y: seen.midY)" in arm,
           "let p = CGPoint(x: seen.minX + seen.width * (Double(i) + 0.5) / Double(across)," in arm,
           ": max(2, Int((seen.height / seen.width * 3).rounded()))" in arm,
           "frame.width * frame.height >=" not in arm,
           "frame.min" not in arm and "frame.mid" not in arm),
          (True, True, True, True, True, True))

@tier("anywhere")
def check_a_guest_button_keeps_its_colours() -> None:
    """A rounded-rect button draws its picture, not a silhouette of it.

    UIButtonTypeRoundedRect is what a nib of 2010 archives for a button with
    artwork on it, and modern UIKit answers that archived type with a system
    button -- which since iOS 7 draws its image as a template: every pixel
    replaced by the tint colour, keeping only the alpha. A close button that is
    a red rounded square with a white cross in it reaches the screen as a plain
    blue square.

    In settleControls, which is the sweep that already keeps a guest's bars in
    their own era, and for the same reason it gives: these objects are made by
    guest code calling UIKit directly, so there is nowhere to intercept.
    """
    print("\na guest's button keeps its colours")
    src = read_source("ios32/GuestChrome.swift")
    check("the controls sweep reaches buttons",
          "case let button as UIButton: keepItsOwnColours(button)" in src, True)
    # A custom button never templated anything, so there is nothing to undo.
    check("...only the types UIKit tints",
          "guard button.buttonType != .custom else { return }" in src, True)
    check("...and the image is asked, so a deliberate mode is left alone",
          "image.renderingMode == .automatic" in src
          and "image.withRenderingMode(.alwaysOriginal)" in src, True)
    # -imageForState: answers the normal image for a state with none of its
    # own, so writing it back would turn one inherited image into four
    # explicit ones and take the system's own highlight with it.
    check("...and a state that has no image of its own is left inheriting one",
          "state == .normal || image !== plainImage," in src
          and "state == .normal || back !== plainBack," in src, True)


@tier("anywhere")
def check_what_a_testflight_build_carries() -> None:
    """Three things a TestFlight build got wrong that a Debug build on the
    bench never showed.

    - The Info.plist is Xcode's to generate. GENERATE_INFOPLIST_FILE was
      turned off once from the target's Info tab, and the archive that
      followed had no CFBundleIdentifier, executable, version, display name
      or usage strings -- ios32/Info.plist only holds what a build setting
      cannot say (dictionaries, arrays, and keys Xcode does not know), so
      generation off means the basics are simply absent. The Organizer said
      "Archive Missing Bundle Identifier". The note explaining this used to
      be a comment in ios32/Info.plist, and Xcode drops comments from that
      file every time it rewrites it, so it lives here, where it is checked.
    - The bundle name in the ja catalog. An extracted entry in state "new"
      is overwritten with the extracted value on every build, and
      CFBundleName's extracted value is PRODUCT_NAME, "ios32". Manual and
      translated, as the camera and microphone strings already were, it stays
      "Purple Emu".
    - "Send the logs" did nothing on an iPad on iOS 16. It was a SwiftUI
      ShareLink, which finds its own presenter and popover anchor; it is a
      UIActivityViewController now, presented from the row's own window and
      anchored to the row's own view.

    And the export compliance answer, ITSAppUsesNonExemptEncryption NO, in the
    bundle, so that an upload is not held for the question every time. A build
    setting like the rest: Xcode knows the key, and the generated plist comes
    out holding false.
    """
    print("\nwhat a TestFlight build carries")
    pbx = (ROOT / "ios32.xcodeproj/project.pbxproj").read_text()
    # Three configurations: Debug, Release, and Release-JIT, which is Release
    # with the JIT (tests/checks/jit.py, check_the_app_is_built_two_ways).
    check("Xcode generates the Info.plist in every configuration",
          (pbx.count("GENERATE_INFOPLIST_FILE = YES;"),
           pbx.count("GENERATE_INFOPLIST_FILE = NO;")), (3, 0))
    check("...and says in every configuration that the app uses no non-exempt "
          "encryption",
          (pbx.count("INFOPLIST_KEY_ITSAppUsesNonExemptEncryption = NO;"),
           launcher_info().get("ITSAppUsesNonExemptEncryption")), (3, False))
    import json
    cat = json.loads((ROOT / "ios32/InfoPlist.xcstrings").read_text())
    for key in ("CFBundleDisplayName", "CFBundleName"):
        e = cat["strings"][key]
        said = {lang: (v["stringUnit"]["state"], v["stringUnit"]["value"]) for lang, v in e["localizations"].items()}
        check(f"the {key} is Purple Emu, the same in every language, and no build rewrites it",
              (e["extractionState"], said), ("manual", {"en": ("translated", "Purple Emu")}))
    view = read_source("ios32/LauncherView.swift")
    check("the logs go out through UIKit's share sheet, not ShareLink",
          ("ShareLink(" in view, "LogShareButton(urls:" in view,
           "UIActivityViewController(activityItems:" in view), (False, True, True))
    share = view[view.index("private struct LogShareButton: View {"):]
    share = share[:share.index("private struct ShareAnchor")]
    check("...anchored to the row on an iPad",
          ("pop.sourceView = view" in share, "pop.sourceRect = view.bounds" in share),
          (True, True))
    model = read_source("ios32/LauncherModel.swift")
    auto = model[model.index("    private func autolaunch(_ queue: [String], dwell: Double) {"):]
    auto = auto[:auto.index("        launch(app) {")]
    check("autolaunch converts an app that has no image before launching it",
          ("app.state == .notLowered" in auto, "convert(app) {" in auto), (True, True))


@tier("anywhere")
def check_a_guest_bar_keeps_its_picture() -> None:
    """A guest's bars as the guest dressed them, under a floating tab bar.

    Two faults, both reported of a guest's shop screen.

    Its navigation bars are pictures set through
    -setBackgroundImage:forBarMetrics:. Since iOS 15 that is kept apart from
    the appearance objects, and the launcher's opaque appearance knew nothing
    of it: at a scroll edge the picture was faded out, and a bar the sweep had
    reached first came up plain white. Others were never reached at all,
    because the store is a UITabBarController whose view the guest put inside
    another controller's view, where no containment leads.

    And its tables scrolled their last row under the tab bar and stopped there.
    The launcher made the tab bar opaque, and on the floating bar that tells
    UIKit the screen stops above it, so the children got no inset for it --
    measured with a plain UITabBarController built the same way in the same
    window: a bottom inset of 83 translucent, 0 opaque. UIKit does not look
    again when the flag changes later, so the controller is made to.
    """
    print("\na guest's bar keeps its picture")
    src = read_source("ios32/GuestChrome.swift")
    nav = src[src.index("private static func makeOpaque(_ bar: UINavigationBar) {"):]
    nav = nav[:nav.index("\n    }\n")]
    check("the opaque appearance is dressed the way the guest dressed the bar",
          "keepItsOwnLook(bar, in: flat)" in nav
          and nav.index("keepItsOwnLook(bar, in: flat)")
          < nav.index("bar.standardAppearance = flat"), True)
    look = src[src.index("private static func keepItsOwnLook("):]
    look = look[:look.index("\n    }\n")]
    check("...with the era's own picture, tint and title",
          ("backgroundImage(for: .any, barMetrics: .default)" in look,
           "bar.barTintColor" in look, "bar.titleTextAttributes" in look),
          (True, True, True))
    foot = src[src.index("private static func standingOnItsFoot("):]
    foot = foot[:foot.index("\n    }\n")]
    # Drawn once at its own height along the bottom: a 44-point picture in a
    # taller bar was tiled, the lettering twice over.
    check("...drawn once, at its own height, along the bottom of the bar",
          "UIEdgeInsets(top: 0, left: 0, bottom: picture.size.height," in foot
          and "resizingMode: .stretch" in foot, True)
    tab = src[src.index("private static func makeOpaque(_ bar: UITabBar) {"):]
    tab = tab[:tab.index("\n    }\n")]
    floating = tab[tab.index("if #available(iOS 26.0, *) {"):tab.index("} else {")]
    check("the floating tab bar is left translucent",
          ("bar.isTranslucent = false" not in floating,
           "bar.isTranslucent = true" in floating,
           "insetsAgain(under: bar)" in floating), (True, True, True))
    again = src[src.index("private static func insetsAgain(under bar: UITabBar) {"):]
    again = again[:again.index("\n    }\n")]
    check("...and its controller made to hand the insets out again, ending as it was",
          "tabs.additionalSafeAreaInsets = had" in again
          and again.count("layoutIfNeeded()") == 2, True)
    walk = src[src.index("private static func controllers(in w: UIWindow)"):]
    walk = walk[:walk.index("return found")]
    check("controllers are found at every depth of the window",
          "while let v = views.popLast()" in walk
          and "views.append(contentsOf: v.subviews)" in walk, True)
    bridge = read_source("core/src/bridge/objc_bridge.mm")
    check("a guest dressing a bar brings the sweep round",
          ('is("setBackgroundImage:forBarMetrics:")' in bridge,
           "    if (cs.flags & CachedSel::kBarLook) {\n"
           "        noteABarsWord(receiver, sel_name, cpu.r[2]);\n"
           "        settleGuestChrome(receiver);\n" in bridge),
          (True, True))
    settle = bridge[bridge.index("void ObjCBridge::settleGuestChrome(void* receiver) {"):]
    settle = settle[:settle.index("\n}\n")]
    check("...for the bars and items as well as the two controllers",
          all(k in settle for k in ("[UINavigationBar class]", "[UITabBar class]",
                                    "[UIToolbar class]", "[UINavigationItem class]")),
          True)


_BARS_SWIFT = r"""// Written by tests/checks/launcher.py,
// check_an_old_bar_is_drawn_in_the_colour_the_app_gave_it: GuestChrome's bars, cut
// from ios32/GuestChrome.swift, on Mac Catalyst's UIKit.
import UIKit

enum Ios32Runtime {
    nonisolated(unsafe) static var seen = false
    nonisolated(unsafe) static var seven = false
    static func barIsSeenThrough(_ bar: UIView) -> Bool { seen }
    static func guestDrawsBehindItsBars() -> Bool { seven }
    /// The first of a bar's parts, which the bridge makes; nil for one the app has taken out.
    nonisolated(unsafe) static var ground: UIView?
    static func ground(ofABar bar: UIView) -> UIView? { ground }
    static func isAFixedSpace(_ item: UIBarButtonItem) -> Bool { item is Space }
}
final class Space: UIBarButtonItem {}
/// A toolbar as apps of the era made one to put two buttons at an end of a bar.
final class Cleared: UIToolbar { override func draw(_ rect: CGRect) {} }
/// As a window answers that nobody gave a tint.
final class Untinted: UIView { override var tintColor: UIColor! { get { nil } set {} } }

@MainActor enum GuestTransition {
//@@CUT@@
    static func ask(_ bar: UINavigationBar) { makeOpaque(bar) }
    static func ask(_ bar: UIToolbar, of holder: UINavigationController? = nil) { makeOpaque(bar, of: holder) }
    static func ask(_ bar: UISearchBar) { makeOpaque(bar) }
}

@MainActor func run() {
    let green = UIColor(red: 0, green: 0.4, blue: 0, alpha: 1)
    func word(_ c: UIColor?) -> String {
        guard let c else { return "none" }
        if c == .systemBackground { return "plain" }
        if c.cgColor.pattern != nil { return "picture" }
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        c.getRed(&r, green: &g, blue: &b, alpha: &a)
        if a == 0 { return "none" }
        let name = (r, g, b) == (0, 0, 0) ? "black" : (r, g, b) == (1, 1, 1) ? "white" : g > r ? "green" : "other"
        return a == 1 ? name : "\(name) at \(Int((a * 10).rounded()))"
    }
    func picture() -> UIImage {
        UIGraphicsImageRenderer(size: CGSize(width: 8, height: 44)).image { green.setFill(); $0.fill($0.format.bounds) }
    }
    var around = UIView(frame: CGRect(x: 0, y: 0, width: 320, height: 480))
    func nav(_ what: String, seen: Bool = false, seven: Bool = false, done: Bool = false,
             _ dress: (UINavigationBar) -> Void) {
        Ios32Runtime.seen = seen
        Ios32Runtime.seven = seven
        let bar = UINavigationBar(frame: CGRect(x: 0, y: 0, width: 320, height: 44))
        around.addSubview(bar)
        let title = UINavigationItem(title: "t"), item = UIBarButtonItem(title: "i", style: .plain, target: nil, action: nil)
        title.rightBarButtonItem = item
        bar.items = [title]
        dress(bar)
        GuestTransition.ask(bar)
        if done { bar.tintColor = nil; GuestTransition.ask(bar) }
        let look = bar.standardAppearance
        let written = look.titleTextAttributes[.foregroundColor] as? UIColor
        print("\(what) | \(word(look.backgroundColor)), title \(written == .white ? "white" : "plain"), "
              + "item \(word(item.tintColor)), \(bar.isTranslucent ? "behind" : "below")")
        bar.removeFromSuperview()
    }
    nav("untouched") { _ in }
    nav("tinted") { $0.tintColor = green }
    nav("tinted with no strength") { $0.tintColor = green.withAlphaComponent(0) }
    nav("black") { $0.barStyle = .black }
    nav("black, seen through", seen: true) { $0.barStyle = .black }
    nav("tinted, seen through", seen: true) { $0.tintColor = green }
    nav("a picture") { $0.setBackgroundImage(picture(), for: .default) }
    nav("a picture, seen through", seen: true) { $0.setBackgroundImage(picture(), for: .default) }
    nav("tinted and then not", done: true) { $0.tintColor = green }
    nav("tinted, built against iOS 7", seen: true, seven: true) { $0.tintColor = green }
    around.tintColor = green
    nav("in a tinted view") { _ in }
    around.tintColor = nil
    around = Untinted(frame: around.frame)
    nav("in a window with no tint") { _ in }
    nav("tinted, in a window with no tint") { $0.tintColor = green }

    func tool(_ what: String, _ bar: UIToolbar = UIToolbar(), seen: Bool = false, seven: Bool = false, held: Bool = false,
              _ dress: (UIToolbar) -> Void = { _ in }) {
        Ios32Runtime.seen = seen
        Ios32Runtime.seven = seven
        Ios32Runtime.ground = UIView()
        let holder = held ? UINavigationController(rootViewController: UIViewController()) : nil
        bar.frame = CGRect(x: 0, y: 0, width: 320, height: 44)
        if holder == nil { around.addSubview(bar) }
        dress(bar)
        GuestTransition.ask(bar, of: holder)
        // Up to iOS 26 the bar draws its appearance itself.
        var ground = Ios32Runtime.ground?.backgroundColor
        if #unavailable(iOS 26.0) {
            ground = bar is Cleared || !(0...2).contains(bar.barStyle.rawValue) ? nil
                : bar.standardAppearance.backgroundImage.map { UIColor(patternImage: $0) }
                ?? bar.standardAppearance.backgroundColor
        }
        print("tool \(what) | \(word(ground)), \(bar.isTranslucent ? "behind" : "above")"
              + (bar.standardAppearance.backgroundImage != nil ? ", drawn by UIKit too" : "")
              + (bar.backgroundColor != nil ? ", its own \(word(bar.backgroundColor))" : ""))
        bar.removeFromSuperview()
    }
    tool("tinted") { $0.tintColor = green }
    tool("black, seen through", seen: true) { $0.barStyle = .black }
    tool("held, seen through", seen: true, held: true)
    tool("held, seen through, built against iOS 7", seen: true, seven: true, held: true)
    tool("a picture") { $0.setBackgroundImage(picture(), forToolbarPosition: .any, barMetrics: .default) }
    tool("one that draws nothing", Cleared()) { $0.tintColor = green }
    tool("a style of none") { $0.barStyle = UIBarStyle(rawValue: -1)! }
    tool("a ground of its own") { $0.backgroundColor = green }
    tool("a ground of its own, built against iOS 7", seven: true) { $0.backgroundColor = green }

    Ios32Runtime.seven = false
    let search = UISearchBar(frame: CGRect(x: 0, y: 0, width: 320, height: 44))
    around.addSubview(search)
    search.tintColor = green
    GuestTransition.ask(search)
    print("search tinted | \(word(search.barTintColor))")

    /// "v" a view of the app's, "w" words, a number a space so wide; the numbers a bar leaves out at
    /// either end of it.
    func spaces(_ row: String) {
        func items() -> [UIBarButtonItem] {
            row.split(separator: " ").map { one in
                if one == "v" { return UIBarButtonItem(customView: UIView()) }
                guard let width = Double(one) else { return UIBarButtonItem(title: "w", style: .plain, target: nil, action: nil) }
                let space = Space(barButtonSystemItem: .fixedSpace, target: nil, action: nil)
                space.width = width
                return space
            }
        }
        let bar = UINavigationBar(frame: CGRect(x: 0, y: 0, width: 320, height: 44)), title = UINavigationItem(title: "")
        title.leftBarButtonItems = items()
        title.rightBarButtonItems = items()
        bar.items = [title]
        GuestTransition.ask(bar)
        let out = [title.leftBarButtonItems, title.rightBarButtonItems].map { end in
            (end ?? []).filter { item in
                guard #available(iOS 26.0, *), item is Space else { return false }
                return item.hidesSharedBackground
            }.map { String(Int($0.width)) }.joined(separator: " ")
        }
        print("spaces \(row) | \(out[0] == out[1] ? out[0] : "\(out)")")
    }
    for row in ["-10 v", "12 v", "13 v", "-10 w", "1 w", "v 36 v", "v 37 v", "v 24 w", "w 24 v", "v 25 w", "w -10 w",
                "-10 13 v", "v 30 5 v", "v 10"] { spaces(row) }
}
MainActor.assumeIsolated { run() }
"""


@tier("mac")
def check_an_old_bar_is_drawn_in_the_colour_the_app_gave_it() -> None:
    """The bars of an app of before iOS 7 wear its tint, with white on them, and lie over the page where it asked.

    Such an app gave a bar its colour as `tintColor`, which has been the colour of
    what is written on the bar since: a red bar came up white, and one whose tint
    had an alpha of 0, which the era did not look at, with its button blank. A
    toolbar has had no ground at all since iOS 26. Run, on Mac Catalyst's UIKit,
    with an iPhone 5's answers (fw.barcolours.* and fw.seethrough.* in
    tools/devprobe).
    """
    print("\nan old bar is drawn in the colour the app gave it")
    chrome = read_source("ios32/GuestChrome.swift")
    cut = "".join(_swift_member(chrome, f"    private static func {start}") + "\n" for start in (
        "settleItems(", "settleSpaces(", "makeOpaque(_ bar: UIToolbar, of", "standOnItsGround(", "eraTint(", "letThrough(",
        "makeOpaque(_ bar: UISearchBar) {", "makeOpaque(_ bar: UINavigationBar) {",
        "keepItsOwnLook(_ bar: UINavigationBar,", "keepItsOwnLook(_ bar: UIToolbar,", "picture(of bar: UIToolbar)",
        "standingOnItsFoot(")) + next(
            line for line in chrome.splitlines(True) if "private static func isBlack(" in line) + "".join(
            line for line in chrome.splitlines(True) if line.startswith(("    private static let whitened = ", "    private static let systemsTint")))
    why, said = _run_swift_on_catalyst(_BARS_SWIFT.replace("//@@CUT@@", cut))
    check("the bars build and are dressed with Mac Catalyst's UIKit", why, "")
    check("a navigation bar wears the tint at its full strength, its title and items white",
          [said.get(k) for k in ("tinted", "tinted with no strength")], ["green, title white, item white, below"] * 2)
    check("...and a black one the same, where one the app gave no colour is left plain",
          [said.get(k) for k in ("black", "untouched")],
          ["black, title white, item white, below", "plain, title plain, item none, below"])
    check("one the page is behind is as strong as the device draws it",
          [said.get(k) for k in ("black, seen through", "tinted, seen through")],
          ["black at 6, title white, item white, behind", "green at 9, title white, item white, behind"])
    check("...a picture of the app's with nothing behind it",
          [said.get(k) for k in ("a picture", "a picture, seen through")],
          ["plain, title white, item white, below", "none, title white, item white, behind"])
    check("the white goes with the tint", said.get("tinted and then not"), "plain, title plain, item none, below")
    check("a tint the bar has from the view around it is not its own",
          said.get("in a tinted view"), "plain, title plain, item none, below")
    check("...nor is the system's, right in a window that answers none",
          [said.get(k) for k in ("in a window with no tint", "tinted, in a window with no tint")],
          ["plain, title plain, item none, below", "green, title white, item white, below"])
    check("the tint of an app built against iOS 7 is its items'",
          said.get("tinted, built against iOS 7"), "plain, title plain, item none, behind")
    check("a toolbar has its colour or its picture for a ground",
          [said.get(f"tool {k}") for k in ("tinted", "black, seen through", "a picture")],
          ["green, above", "black at 6, behind", "picture, above, drawn by UIKit too"])
    check("...but for one the app cleared", [said.get(f"tool {k}") for k in ("one that draws nothing", "a style of none")],
          ["none, above"] * 2)
    check("...under which a colour of the bar's own is not seen, until iOS 7, which has it for the ground",
          [said.get(f"tool a ground of its own{k}") for k in ("", ", built against iOS 7")],
          ["plain, above, its own green", "none, above, its own green"])
    check("a navigation controller's page ends above its toolbar until iOS 7, whatever the toolbar asked",
          [said.get(f"tool {k}") for k in ("held, seen through", "held, seen through, built against iOS 7")],
          ["plain, above", "plain, behind"])
    check("a search bar wears its tint too", said.get("search tinted"), "green")
    left_out = {row: said.get(f"spaces {row}") for row in (
        "-10 v", "12 v", "13 v", "-10 w", "1 w", "v 36 v", "v 37 v", "v 24 w", "w 24 v", "v 25 w", "w -10 w",
        "-10 13 v", "v 30 5 v", "v 10")}
    check("a space at the end of a navigation bar is left out where it would take more than it says too much",
          [left_out.get(k) for k in ("-10 v", "12 v", "13 v", "-10 w", "1 w")], ["-10", "12", "", "-10", ""])
    check("...and one between two items, 12 a view's side more than it says, where that is further off than none",
          [left_out.get(k) for k in ("v 36 v", "v 37 v", "v 24 w", "w 24 v", "v 25 w", "w -10 w")],
          ["36", "", "24", "24", "", ""])
    check("...by the items beside it, whatever spaces are between, or none",
          [left_out.get(k) for k in ("-10 13 v", "v 30 5 v", "v 10")], ["-10", "30 5", "10"])


_NEW_ROOTS_SWIFT = r"""// Written by tests/checks/launcher.py,
// check_a_controller_put_up_later_is_kept_out_of_the_safe_area: GuestChrome's
// safe area, cut from ios32/GuestChrome.swift, on Mac Catalyst's UIKit. A window is
// a plain view, and a controller's view answers the insets a phone's scene hands it.
import UIKit

typealias UIWindow = UIView
final class Page: UIView {
    weak var by: UIViewController?
    var handed: CGFloat = 62
    var covered: UIEdgeInsets?
    var onceMeasured: CGFloat?
    override var safeAreaInsets: UIEdgeInsets {
        if let covered { return covered }
        let more = by?.additionalSafeAreaInsets ?? .zero
        if let now = onceMeasured, more != .zero { handed = now }
        return UIEdgeInsets(top: handed + more.top, left: 0, bottom: 34 + more.bottom, right: 0)
    }
}
final class Presented: UIViewController {
    override var presentingViewController: UIViewController? { self }
}
@MainActor enum Ios32Runtime {
    static var bars: [ObjectIdentifier: CGFloat] = [:]
    static func insetForTheBar(of vc: UIViewController) -> CGFloat { bars[ObjectIdentifier(vc)] ?? 0 }
}
@MainActor enum GuestTransition {
    static var guestIsStarting = false
    static func hostSafeAreaInsets(_ w: UIWindow) -> UIEdgeInsets? { nil }
//@@CUT@@
    static func ask(_ all: [UIViewController], in w: UIWindow) { takeBackTheSafeArea(ofNewOnesAmong: all, in: w) }
}

@MainActor func run() {
    func made(_ vc: UIViewController = UIViewController()) -> UIViewController {
        let page = Page(frame: CGRect(x: 0, y: 0, width: 320, height: 480))
        page.by = vc
        vc.view = page
        return vc
    }
    func say(_ what: String, _ all: UIViewController...) {
        print("\(what) | " + all.map { "\(Int($0.view.safeAreaInsets.top))/\(Int($0.view.safeAreaInsets.bottom))" }
            .joined(separator: " "))
    }
    let w = UIView(frame: CGRect(x: 0, y: 0, width: 320, height: 480))
    let root = made(), inside = made(), child = made(), shown = made(Presented()), away = made(), its = made()
    its.additionalSafeAreaInsets = UIEdgeInsets(top: 10, left: 0, bottom: 0, right: 0)
    root.addChild(child)
    for vc in [root, shown, its] { w.addSubview(vc.view) }
    for vc in [inside, child] { root.view.addSubview(vc.view) }
    let all = [root, inside, child, shown, away, its]
    GuestTransition.guestIsStarting = true
    GuestTransition.ask(all, in: w)
    say("while it starts", root, inside)
    GuestTransition.guestIsStarting = false
    w.isHidden = true
    GuestTransition.ask(all, in: w)
    say("in a hidden window", root, inside)
    w.isHidden = false
    GuestTransition.ask(all, in: w)
    GuestTransition.ask(all, in: w)
    say("a root and one inside it", root, inside)
    say("a child, one presented, one that is nowhere, one with insets of its own", child, shown, away, its)
    let bar = made()
    bar.additionalSafeAreaInsets = UIEdgeInsets(top: 10, left: 0, bottom: 0, right: 0)
    Ios32Runtime.bars[ObjectIdentifier(bar)] = 10
    w.addSubview(bar.view)
    GuestTransition.ask(all + [bar], in: w)
    GuestTransition.ask(all + [bar], in: w)
    say("one with an inset for its bar", bar)
    for handed in [0, 62] as [CGFloat] {
        for vc in [root, bar, its] { (vc.view as? Page)?.handed = handed }
        GuestTransition.ask(all + [bar], in: w)
        say("handed \(Int(handed)) since", root, bar, its)
    }
    let late = made()
    w.addSubview(late.view)
    (late.view as? Page)?.covered = UIEdgeInsets(top: 62, left: 0, bottom: 34, right: 0)
    for _ in 0..<3 { GuestTransition.ask(all + [late], in: w) }
    (late.view as? Page)?.covered = nil
    say("one that says its insets late", late)
    let none = made()
    w.addSubview(none.view)
    (none.view as? Page)?.covered = UIEdgeInsets(top: 62, left: 0, bottom: 34, right: 0)
    GuestTransition.ask([none], in: w)
    (none.view as? Page)?.covered = nil
    (none.view as? Page)?.handed = 0
    GuestTransition.ask([none], in: w)
    say("one that was handed nothing by then", none)
    let old = made()
    w.addSubview(old.view)
    (old.view as? Page)?.onceMeasured = 0
    for _ in 0..<3 { GuestTransition.ask([old], in: w) }
    say("one that said what it was handed before", old)
    root.additionalSafeAreaInsets.top += 5
    GuestTransition.ask(all, in: w)
    say("and then given five by the app", root)
}
MainActor.assumeIsolated { run() }
"""


@tier("mac")
def check_a_controller_put_up_later_is_kept_out_of_the_safe_area() -> None:
    """A controller the app puts into a window after its launch has its bar at the top of its view.

    The safe area is the display's, whose place the launcher has seen to with the
    window's. Only the root adopted at the launch was kept out of it: the
    navigation bar of a second screen stood 62 points down its window.
    """
    print("\na controller put up later is kept out of the safe area")
    chrome = read_source("ios32/GuestChrome.swift")
    kept = chrome[chrome.index("    private final class SafeAreaCancelled {"):]
    kept = kept[:kept.index(".weakToStrongObjects()\n") + len(".weakToStrongObjects()\n")]
    later = _swift_member(chrome, "    private static func takeBackTheSafeArea(ofNewOnesAmong")
    check("a view is asked for its window", later.count("view.window === w"), 1)
    # A window needs an app under Catalyst.
    less = chrome[chrome.index("extension UIEdgeInsets {"):]
    less = less[:less.index("\n}\n") + 3].replace("fileprivate ", "")
    cut = "\n".join((_swift_member(chrome, "    private static func forItsBar("),
                     _swift_member(chrome, "    private static func takeBackTheSafeArea(of vc"),
                     later.replace("view.window === w", "view.isDescendant(of: w)"), kept))
    why, said = _run_swift_on_catalyst(_NEW_ROOTS_SWIFT.replace("//@@CUT@@", cut) + less)
    check("the part builds and runs with Mac Catalyst's UIKit", why, "")
    check("a root and a controller whose view is inside its view have none of it",
          said.get("a root and one inside it"), "0/0 0/0")
    check("...the launch's own settle and a window that is not shown apart",
          [said.get(k) for k in ("while it starts", "in a hidden window")], ["62/34 62/34"] * 2)
    check("a child is its parent's to inset, a presented one the bridge's, and insets of the app's own stand",
          said.get("a child, one presented, one that is nowhere, one with insets of its own"), "62/34 62/34 62/34 72/34")
    check("what a navigation controller has for its own bar is left to it", said.get("one with an inset for its bar"),
          "10/0")
    # As UIKit does when it has asked the controller about the status bar: with it hidden nothing is handed down.
    check("one that is handed another inset later is measured again, but for one with insets of the app's",
          [said.get(f"handed {k} since") for k in (0, 62)], ["0/0 10/0 10/34", "0/0 10/0 72/34"])
    check("...nor is what one says before it has worked them out taken for another inset",
          said.get("one that says its insets late"), "0/0")
    check("...where one that says others when it has is measured by those",
          [said.get(k) for k in ("one that was handed nothing by then", "one that said what it was handed before")],
          ["0/0"] * 2)
    check("...and is not once the app has given it some", said.get("and then given five by the app"), "5/0")
    settle = _swift_member(chrome, "    static func settleGuestBars() {")
    check("every window's are asked before its bars are dressed",
          _in_order(settle, "let all = controllers(in: w)", "takeBackTheSafeArea(ofNewOnesAmong: all, in: w)",
                    "for vc in all { settleBars(of: vc) }"), True)
    bridge = read_source("core/src/bridge/objc_bridge.mm")
    arrival = bridge[bridge.index("void ObjCBridge::loadVisibleChildOnArrival("):]
    arrival = arrival[:arrival.index("\n}\n")]
    root = bridge[bridge.index("            // And its place in the window, which UIKit works out from the scene."):][:400]
    check("...once a new root is given and once a navigation or tab controller's view goes into any view",
          ("if (!empty) settleGuestBarsSoon();" in root,
           _in_order(arrival, "[owner isKindOfClass:[UITabBarController class]])\n            settleGuestBarsSoon();",
                     "if (![(id)receiver isKindOfClass:[UIWindow class]]) return;")), (True, True))


@tier("mac")
def check_the_first_controller_put_in_is_the_windows() -> None:
    """A window that was given no root takes the controller whose view went in first, wherever that lies now.

    A game puts its GL view's controller into the window, then that of its
    pages, and brings the GL view to the front. The pages' controller was the
    first by where the views lie, and it knows no landscape: the window was
    laid across for a controller that was not the one turned, and the GL view
    given a quarter turn as if it were the window's furniture. An iPhone 5 turns
    the first one's view in all of these (fw.second.front.* in tools/devprobe).
    """
    print("\nthe first controller put in is the window's")
    chrome = read_source("ios32/GuestChrome.swift")
    program = "\n".join((
        "import UIKit",
        "@MainActor enum Ios32Runtime {",
        "    static var came: [ObjectIdentifier: UInt64] = [:]",
        "    static func whenTheGuestPutIn(_ vc: UIViewController) -> UInt64 { came[ObjectIdentifier(vc)] ?? 0 }",
        "}",
        "@MainActor enum Chrome {",
        _swift_member(chrome, "    private static func asTheyCame(_ views: [UIView]) -> [UIView] {")
        .replace("private static", "static"),
        "}",
        "@MainActor func run() {",
        "    let names = [\"first\", \"second\", \"third\", \"unknown\"]",
        "    let all = names.map { _ in UIViewController() }",
        "    for (n, vc) in all.enumerated() { vc.view = UIView(); if n < 3 { Ios32Runtime.came[ObjectIdentifier(vc)] = UInt64(n + 7) } }",
        "    let plain = UIView()",
        "    func say(_ what: String, _ views: [UIView]) {",
        "        print(what + \" | \" + Chrome.asTheyCame(views).map { v in",
        "            v === plain ? \"plain\" : names[all.firstIndex { $0.view === v }!] }.joined(separator: \" \"))",
        "    }",
        "    let v = all.map { $0.view! }",
        "    say(\"as they lie\", [v[0], v[1], v[2]])",
        "    say(\"the first in front\", [v[1], plain, v[0]])",
        "    say(\"the third below\", [v[2], v[0], v[1]])",
        "    say(\"one nobody saw go in\", [v[3], v[1], v[0]])",
        "    say(\"none\", [plain])",
        "}",
        "MainActor.assumeIsolated { run() }"))
    why, said = _run_swift_on_catalyst(program)
    check("the part builds and runs with Mac Catalyst's UIKit", why, "")
    check("the views of controllers are asked in the order they came, and any other's place is kept", said,
          {"as they lie": "first second third", "the first in front": "first plain second",
           "the third below": "first second third", "one nobody saw go in": "unknown first second", "none": "plain"})
    check("a root is adopted, and furniture told from it, in that order",
          ("for sub in asTheyCame(had) {" in _swift_member(chrome, "    static func adoptGuestRoots() {"),
           "?? asTheyCame(w.subviews).first {" in chrome), (True, True))
    bridge = read_source("core/src/bridge/objc_bridge.mm")
    note = bridge[bridge.index("void ObjCBridge::noteAControllerViewInItsWindow("):]
    note = note[:note.index("\n}\n")]
    def body(src: str, start: str) -> str:
        at = src.index(start)
        return src[at:src.index("\n}\n", at)]
    first = body(bridge, "void* ObjCBridge::firstControllerIn(void* window) const {")
    runtime = read_source("core/host/guest_runtime.mm")
    asks = "->firstControllerIn((__bridge void*)w)"
    check("the controller whose word turns the app is the first one put in as well",
          (_in_order(first, "const uint64_t when = whenAControllerCame((const void*)c);",
                     "if (first && !(when && when < came)) continue;", "came = when;", "if (!when) break;"),
           [asks in body(runtime, start) for start in (
               "static UIViewController* guestRootController() {",
               "static UIViewController* guestTopController(UIWindow** in,",
               "static void turnTheControllerWhoseViewWentIntoItsTurnedWindow(UIWindow* w,")]),
          (True, [True] * 3))
    check("one put in again keeps its place, one stacked by -insertSubview: has one, and one taken out has none",
          (_in_order(note, "// Out of the window, if it was in it.", "aViewIsTakenOut((void*)arg);",
                     "if (!as_root && guestLinkedSdkTold() < 6.0) {") and
           _in_order(note, 'const bool inserted = strncmp(sel_name, "insertSubview:", 14) == 0;',
                     "if (!came) came = ++controllers_came_;", "if (inserted) return;",
                     "g_controller_view_in_window_hook(receiver, (void*)controller);"),
           _in_order(bridge[bridge.index("struct GuestMovesARoot {"):], 'strcmp(sel, "removeFromSuperview") != 0',
                     "b.aViewIsTakenOut((void*)v);", "if (!roots || w.hidden")), (True, True))


@tier("anywhere")
def check_a_guest_tab_keeps_its_icon() -> None:
    """A tab with an icon for one state gets it for the other as well.

    The report is of tabs that, when not showing, have their labels and nothing
    above them. The guest sets its icons through the era's
    -setFinishedSelectedImage:withFinishedUnselectedImage: and passes nil for
    the unselected half, which lands as `selectedImage` set and `image` nil --
    and this design draws the unselected state from `image`.

    Only the missing side, and the rendering mode left alone. Both halves of
    that are measured, with IOS32_BARWATCH and against iOS 16.4:

      - an app can file one object in both properties, so it has an icon for
        both states already. Its unselected icons are a different colour from
        the chosen one on iOS 16 too -- grey against the app's own colour. That is
        UIKit colouring a template, not a picture going missing.
      - an icon can be light artwork that is only visible because UIKit
        tints it. An earlier version of this forced
        .alwaysOriginal on every one-picture item and took that icon away
        entirely -- a fix that made a second app worse than the first one was.
    """
    print("\na guest's tab keeps its icon")
    src = read_source("ios32/GuestChrome.swift")
    body = src[src.index("private static func keepItsOwnIcon("):]
    body = body[:body.index("\n    private static func place(")]
    check("the bar sweep reaches its items",
          "for item in bar.items ?? [] { keepItsOwnIcon(item) }" in src, True)
    # tabBar.items holds the five that fit on the bar; a guest may have ten.
    check("...and the tabs with no slot on the bar as well",
          "for child in tabs.viewControllers ?? [] {" in src
          and "keepItsOwnIcon(child.tabBarItem)" in src, True)
    check("...the side with no picture is given the side that has one",
          "case (let one?, nil): item.selectedImage = one" in body
          and "case (nil, let one?): item.image = one" in body, True)
    check("...an item with both is left alone", "default: return" in body, True)
    # The regression this had and no longer has: recolouring is UIKit's, and
    # an icon that is only visible as a template must stay one.
    # (`renderingMode` is still read by the IOS32_BARWATCH line, which is how
    # both of those were established; what must not be here is a rewrite.)
    check("...and no rendering mode is written here",
          "withRenderingMode" in body, False)


@tier("anywhere")
def check_a_gl_view_beside_its_controller_turns_itself() -> None:
    """On the landscape screen, a pre-iOS 8 GL view beside the root controller is the app's to turn.

    UIKit turned only the controller's view. Where a GL view is the main nib's,
    straight in the window, and the engine rotates the projection by the
    device's orientation, turning the view on the landscape screen brings the
    picture up on its side. And turned furniture says "turned already" only
    when the app draws in it: a turned splash had stood for an upright GL view.
    """
    print("\na GL view beside its controller turns itself")
    gr = read_source("core/host/guest_runtime.mm")
    other = gr[gr.index("    if (screenFollowsOrientation()) {\n        bool built = false;"):]
    other = other[:other.index("    if (![self guestTurnsItself]) return;")]
    check("a pre-iOS 8 controller with a GL view of the window's own beside it turns itself",
          ("UIView* const beside = old_binary && owner ? guestGLViewBesideTheController(owner) : nil;" in other,
           "if (root && !refused && !beside && !stays) return;" in other,
           'beside ? "a GL view of the window\'s own beside its controller"' in other),
          (True, True, True))
    chrome = read_source("ios32/GuestChrome.swift")
    check("...and turned furniture counts only when nothing unturned is drawn with GL",
          ("!w.subviews.contains { drawsUnturned($0) }" in chrome,
           "turnedFurniture.contains($0) && Ios32Runtime.turnOfOurs(on: $0) != 0 && !($0 is UIImageView)" in chrome,
           "if turnedFurniture.contains(v) || !v.transform.isIdentity { return false }" in chrome,
           "if v.layer is CAMetalLayer || v.layer is CAEAGLLayer { return true }" in chrome),
          (True, True, True, True))


@tier("anywhere")
def check_a_self_turning_view_in_a_landscape_window_is_noted_portrait() -> None:
    """A GL view the shape of a landscape window, of a guest that set the bar landscape, is noted with its portrait shape.

    Windows never turned before iOS 8, so a view made from the window's
    bounds was portrait on a device. A cocos2d view made from the landscape
    window here and drawn turned comes up on its side.
    """
    print("\na self-turning view in a landscape window is noted portrait")
    chrome = read_source("ios32/GuestChrome.swift")
    fn = chrome[chrome.index("    private static func turnToTheWindow(_ v: UIView, in w: UIWindow) {"):]
    fn = fn[:fn.index("    /// Whether `v` is a controller's view or inside one")]
    # No controller's, or -- since a root that refuses to autorotate was found
    # to own such a view -- the view of a controller UIKit left upright.
    check("only a GL view filling a landscape window, of no controller UIKit turned, once the guest has said landscape",
          ("abs(inside.width - around.width) < 0.5, abs(inside.height - around.height) < 0.5," in fn,
           "Ios32Runtime.guestSaidLandscape(), !aTurnedControllerOwns(v, below: w)," in fn,
           'v.layer.value(forKey: "ios32TurnedFrom") == nil {' in fn,
           "NSValue(cgSize: CGSize(width: inside.height, height: inside.width))" in fn),
          (True, True, True, True))
    src = read_source("core/src/bridge/objc_bridge.mm")
    arm = src[src.index("        // A GL view the guest puts straight into one of its windows, which the"):]
    arm = arm[:arm.index("        // Where an image comes from, and whether it arrived.")]
    check("...and a GL view added to a guest window later asks the chrome to look",
          ('strcmp(sel_name, "addSubview:") == 0 &&' in arm,
           "[((UIView*)sub).layer isKindOfClass:metal_layer] && g_chrome_hook &&" in arm,
           "g_chrome_hook();" in arm),
          (True, True, True))
    mg = read_source("core/src/metal_gl.mm")
    check("...and a view the renderer turned answers -frame as it was before the turn",
          ('[layer setValue:@YES forKey:@"ios32TurnedByLauncher"];' in mg,
           '[[((UIView*)receiver).layer valueForKey:@"ios32TurnedByLauncher"] boolValue] &&' in src,
           "float r[4] = {0.0f, 0.0f, static_cast<float>(b.width), static_cast<float>(b.height)};" in src),
          (True, True, True))
    check("...and the backend turns it for the landscape the guest says it draws",
          "const BOOL left = ios32::hostInterfaceOrientation() ==" in mg, True)
    rt = read_source("core/host/guest_runtime.mm")
    check("...and a screen decided late keeps what the guest had said",
          (rt.count("const bool said = guestSaidLandscape();") == 3,
           rt.count("keepGuestSaidLandscape(said);") == 3,
           "void keepGuestSaidLandscape(bool said) { g_guest_turns_itself = said; }" in src),
          (True, True, True))
    check("...the runtime answers it from the guest's own statement",
          "+ (BOOL)guestSaidLandscape {\n    return guestSaidLandscape() ? YES : NO;\n}" in rt, True)


@tier("anywhere")
def check_a_view_of_a_controller_uikit_left_upright_is_noted() -> None:
    """A GL view whose controller UIKit never turned is noted with its portrait shape, as one no controller owns is.

    Before iOS 6 UIKit turned a controller's view only when the controller
    accepted the orientation, and a controller with no
    -shouldAutorotateToInterfaceOrientation: accepted portrait alone. A game
    whose menus hang from a navigation controller that accepts landscape put
    the GL view of a second controller, which has no such method, straight
    into the window and drew its world a quarter round into the 320x480
    surface. "A controller owns it" was read as "UIKit turned it": the view
    was laid 480x320 with the note of its old shape cleared, the renderer had
    nothing to give back, and the picture came up on its side in two thirds
    of the window.

    Read, because the launcher is Swift and the runtime's half needs UIKit.
    """
    print("\na view of a controller UIKit left upright is noted")
    chrome = read_source("ios32/GuestChrome.swift")
    turn = chrome[chrome.index("private static func turnToTheWindow(_ v: UIView, in w: UIWindow) {"):]
    turn = turn[:turn.index("\n    }\n")]
    # Before: `!aControllerOwns(v, below: w)`, which any owner at all made false.
    check("the note is kept unless a controller UIKit would have turned owns the view, and is set before the frame",
          ("if around.width > around.height && !aTurnedControllerOwns(v, below: w) {" in turn,
           "if around.width > around.height && !aControllerOwns(v, below: w) {" in turn,
           0 <= turn.find("!aTurnedControllerOwns(v, below: w) {")
           < turn.find('v.layer.setValue(NSValue(cgSize: inside), forKey: "ios32TurnedFrom")')
           < turn.find("v.frame = CGRect(origin: .zero, size: around)")),
          (True, False, True))
    owns = chrome[chrome.index(
        "private static func aTurnedControllerOwns(_ v: UIView, below w: UIWindow) -> Bool {"):]
    owns = owns[:owns.index("\n    }\n")]
    check("...asked of every controller between the view and its window, any one of which turned what is inside it",
          ("while let view = at, view !== w {" in owns,
           re.sub(r"\s+", " ", owns).count(
               "if let vc = view.next as? UIViewController, "
               "Ios32Runtime.controllerTurnsItsView(vc, in: w) { return true }"),
           "at = view.superview" in owns,
           owns.count("return "),
           owns.rstrip().endswith("return false")),
          (True, 1, True, 2, True))
    header = read_source("core/host/guest_runtime.h")
    rt = read_source("core/host/guest_runtime.mm")
    name = "+ (BOOL)controllerTurnsItsView:(UIViewController*)controller inWindow:(UIWindow*)window"
    fn = rt[rt.index(name + " {"):]
    fn = fn[:fn.index("\n}\n")]
    check("...which is the runtime's to say", (name + ";" in header, rt.count(name + " {")), (True, 1))

    def at(line: str) -> int:
        return fn.index(line) if line in fn else -1

    # Whose turn it is by the SDK, the root and who set that root is asked
    # first: see check_a_root_the_launcher_adopted_is_not_one_uikit_turned.
    root = at("const bool root = window.rootViewController == controller;")
    whose = at("const ios32::ViewsTurn whose = ios32::whoseTurnAControllersViewIs(")
    era = at("if (whose == ios32::ViewsTurn::kUIKits) return YES;")
    host = at("if (asked_then) {")
    level = at("if (now != UIInterfaceOrientationLandscapeLeft && now != UIInterfaceOrientationLandscapeRight)\n"
               "        return YES;")
    told = at("if (b->controllerTurnedTo((__bridge const void*)controller, now)) return YES;")
    kept = at("if (kept && kept.longValue / 2 == now) return kept.longValue % 2 ? YES : NO;")
    asked = at("turns = askGuestController(controller, asks, now);")
    check("the root the guest set is one UIKit turned, as before, and so is what a guest linked from iOS 6 presented",
          (0 < root < whose < era, era < asked,
           "guestLinkedBefore(g_session->app.directory, 6.0),\n"
           "        guestLinkedBefore(g_session->app.directory, 8.0), root, adopted,\n"
           "        controller.presentingViewController != nil);" in fn),
          (True, True, True))
    check("...and one of no class of the guest's, an interface in no landscape, and a controller the bridge has turned",
          ("of_the_guest = strncmp(class_getName(c), prefix.c_str(), prefix.size()) == 0;" in fn,
           "const std::string& prefix = b->classPrefix();" in fn,
           "const long now = ios32::hostInterfaceOrientation();" in fn,
           0 < era < host < at("if (!of_the_guest) return YES;") < level < told < kept < asked),
          (True, True, True, True))
    # The answer starts as a no, and only a controller that answers is asked:
    # one with no opinion keeps the no.
    check("a controller with no -shouldAutorotateToInterfaceOrientation: is one UIKit never turned",
          ("SEL asks = asked_since ? @selector(shouldAutorotate)\n"
           "                           : @selector(shouldAutorotateToInterfaceOrientation:);" in fn,
           "asked_since || (asked_then && [controller respondsToSelector:asks]);" in fn,
           0 < at("BOOL turns = NO;") < at("if (has_an_opinion) {") < asked
           < at("return turns;"),
           fn.rstrip().endswith("return turns;")),
          (True, True, True, True))
    check("...and so is one that refuses the landscape the interface is in, asked as every rotation question is",
          ("static BOOL askGuestController(UIViewController* vc, SEL asks, long orientation) {" in rt,
           rt.index("static BOOL askGuestController(UIViewController* vc, SEL asks, long orientation) {")
           < rt.index(name + " {")),
          (True, True))
    unanswered = at("if (unanswered) return YES;")
    keeps = at("objc_setAssociatedObject(controller, answer, @(now * 2 + (turns ? 1 : 0)),")
    check("a question the guest could not take is no answer: yes for now, nothing kept, the settle's own mark put back",
          ("const bool pending = g_rotation_unanswered;" in fn,
           "const bool unanswered = g_rotation_unanswered && !pending;" in fn,
           "g_rotation_unanswered = pending;" in fn,
           0 < asked < unanswered < keeps),
          (True, True, True, True))
    check("an answer is kept with the controller, for the orientation it was given for",
          ("NSNumber* const kept = objc_getAssociatedObject(controller, answer);" in fn,
           "const void* const answer = asked_since ? &kAutorotatesAnswer : &kTurnsItsViewAnswer;" in fn,
           0 < kept < at("SEL asks = asked_since ? @selector(shouldAutorotate)")),
          (True, True, True))
    off = at("if (off) return YES;")
    check("IOS32_TURN_OWNER=0 takes every owner for one UIKit turned, and is written down",
          ('const char* v = getenv("IOS32_TURN_OWNER");' in fn,
           "return v && *v == '0';" in fn,
           0 < off < root,
           "`IOS32_TURN_OWNER=0`" in read_source("docs/debugging.md")),
          (True, True, True, True))
    # The view that fills a landscape window already asks the same question:
    # see check_a_root_that_refuses_to_autorotate_is_not_one_uikit_turned.
    # Before: the plain one, `!aControllerOwns(v, below: w)`.
    check("the view already the window's shape asks whether a controller UIKit turned owns it too",
          ("Ios32Runtime.guestSaidLandscape(), !aTurnedControllerOwns(v, below: w)," in turn,
           "Ios32Runtime.guestSaidLandscape(), !aControllerOwns(v, below: w)," in turn,
           "if view.next is UIViewController { return true }" in chrome),
          (True, False, True))


@tier("anywhere")
def check_a_view_already_the_new_shape_keeps_it() -> None:
    """A window turned to a view's own shape leaves that view the shape it was.

    Resizing a window runs its subviews' autoresizing masks by the change of
    size, and a transpose is a change of -256 across and +256 down. A GL view
    made 768x1024 from the upright screen, sitting in a landscape window that
    the launcher then turned back upright for the app, came out 512x1280 -- a
    drawable that put most of the picture off the window.
    """
    print("\na view already the new shape keeps it")
    src = read_source("ios32/GuestChrome.swift")
    body = src[src.index("    private static func turnWhatTheWindowKept("):]
    body = body[:body.index("        // And the turn taken back from furniture that had it")]
    check("the views that fill the new shape are found before the window is resized",
          0 < body.index("let shaped = alreadyTheNewShape(w, from: was, to: want)")
          < body.index("        w.frame = CGRect(origin: .zero, size: want)\n"), True)
    after = body[body.index("        w.frame = CGRect(origin: .zero, size: want)\n"):]
    check("...and put back to the frames they had after it",
          "for (v, frame) in shaped where" in after and "            v.frame = frame\n" in after, True)
    fn = src[src.index("    private static func alreadyTheNewShape("):]
    fn = fn[:fn.index("\n    }\n") + 6]
    check("...only on a transpose, through untransformed views, parents first",
          ("abs(was.width - want.height) < 0.5, abs(was.height - want.width) < 0.5" in fn,
           "guard v.transform.isIdentity else { return }" in fn,
           fn.index("found.append((v, v.frame))") < fn.index("for sub in v.subviews")),
          (True, True, True))


@tier("anywhere")
def check_a_failing_exit_ends_the_session() -> None:
    """exit() ends the process on a device, so a failing one ends the session.

    What this side used to do with exit() was stop the call and leave the
    session up, which is right for the only exit anyone had measured: ten of
    sixteen apps call exit(0) once UIApplicationMain has returned, and they go
    on working afterwards. A non-zero exit is a different thing in a different
    place -- it arrives in the middle of a launch, from an app that has decided
    it cannot go on -- and leaving the session up there means this side keeps
    calling the render callback of a guest that will never draw again.

    The case is a Unity game whose script throws as it wakes. Mono exits 1, and
    Unity's loop flag is left set: "PlayerLoop called recursively!" every frame
    for as long as anyone waits, on a frozen screen with nothing in the log
    after it to say the app is gone.

    So: non-zero ends the session and says so, zero is left exactly as it was.
    Three things have to line up -- the bridge has to notice, the runtime has
    to carry it to the launcher off the guest's own thread, and the launcher
    has to wait for the guest to leave the screen before putting words on it.
    """
    print("\na failing exit ends the session")
    libc = read_source("core/src/bridge/libc_bridge.mm")
    objc = read_source("core/src/bridge/objc_bridge.mm")
    hdr = read_source("core/include/ios32/objc_bridge.h")
    rt = read_source("core/host/guest_runtime.mm")
    model = read_source("ios32/LauncherModel.swift")
    # And since UIApplicationMain stopped returning into main(), a zero one
    # between the launch and the stop too: a quit button's exit(0) and one made
    # from a display link ran on past the call.
    check("a non-zero exit is noticed, and a zero one only between the launch and the stop",
          "if (status != 0 || objc.cleanExitEndsSession()) ios32::noteGuestExited(status);" in libc,
          True)
    check("...and it is a hook, so m32run and the tests still just run",
          "void setGuestExitedHook(void (*hook)(int status));" in hdr
          and "void (*g_exited_hook)(int) = nullptr;" in objc, True)
    check("...said in the log whether or not anyone is listening",
          "the guest called exit(%d); ending the session" in objc, True)
    check("...carried to the launcher on the main queue, not the guest's thread",
          "void onGuestExited(int status)" in rt
          and "dispatch_async(dispatch_get_main_queue()" in rt
          and "setGuestExitedHook(onGuestExited);" in rt, True)
    # The alert cannot go up while the guest is still on screen -- it would go
    # up underneath a whole UIKit app's key window. The crash path already knew
    # that; this one does not get to learn it again.
    # And it was watched working, which is the only reason to believe any of
    # the above. A guest cannot be made to exit 1 to order, so the crash test
    # grew a fourth mode and the path was driven from there.
    rt_h = read_source("core/host/guest_runtime.mm")
    check("...and there is a way to make it happen on purpose",
          'sscanf(w, "exit:%lf", &after) == 1' in rt_h
          and "ios32::noteGuestExited(1);" in rt_h, True)
    check("the launcher stops first and speaks after, through one path",
          "private func say(_ words: LauncherMessage, afterStopping: Bool)" in model
          and "Ios32Runtime.setGuestExitedHandler" in model
          and model.count("stop(then: { self.message = words })") == 1, True)


@tier("anywhere")
def check_the_way_out_and_the_splash() -> None:
    """The order of the windows over a guest, and the picture behind the card.

    Both are about the same minute: the one where an app of 2011 is starting or
    has just started and its server has been gone for a decade.

    The order first. The launcher's way out has to be in front of everything,
    the guest's own dialogues included, and it was not: the bridge's dialogue
    window sat a level above it, so a guest's alert that its server cannot be
    reached covered it and a tap at the ✕ went to the alert's dimming view.
    Such alerts cannot be answered -- their one button opens the App Store or a
    web page -- so the app could not be left at all. The three levels are in
    one header for exactly this reason and the test is on the numbers rather
    than on the prose.

    Then the splash. Every one of these bundles carries a picture of itself,
    drawn to be on the glass for precisely the wait the progress card now
    covers, and nothing was showing it. What makes it worth doing is an app
    that spends sixty seconds inside
    -application:didFinishLaunchingWithOptions: waiting on
    sendSynchronousRequest: to a dead server, with a half-fitted logo on the
    screen for all of it.

    Which image is not a free choice. The guest is told a 568-point screen if
    and only if the bundle ships a 568-point launch image -- that was the whole
    of the 2012 contract and it is what guestSupports568 decides the guest's
    screen by -- so the launcher has to answer the same question the same way,
    or the picture and the app that replaces it are different shapes.
    """
    print("\nthe way out, and the launch image behind the card")
    h = read_source("core/include/ios32/host_windows.h")
    levels = {
        name: int(off or 0)
        for name, off in re.findall(
            r"Ios32(\w+?)WindowLevel\(void\)\s*\{\s*"
            r"return UIWindowLevelAlert(?:\s*\+\s*(\d+))?;", h)
    }
    check("the launcher's way out is in front of the guest's dialogues",
          levels.get("Chrome", -1) > levels.get("Dialogue", 0), True)
    check("...and a dialogue is still over the guest and over the spinner",
          levels.get("Dialogue", -1) > levels.get("Launching", 0), True)
    src = read_source("ios32/GuestChrome.swift")
    # And the hit test is unchanged, which is what keeps the alert underneath
    # working: the overlay refuses every point but the ones it claims, so a
    # dialogue window below it goes on taking its own buttons and its dimming.
    check("...while the overlay still refuses every point it does not claim",
          "guard claims().contains(where: { $0.contains(point) })"
          " else { return nil }" in src, True)
    # Except while the question is up, when it takes the lot: the alert is
    # presented into this same window.
    check("...and takes the whole window while it is asking",
          "if controls.asking || controls.askingToConvert { return [w.bounds] }" in src, True)

    rt = read_source("core/host/guest_runtime.mm")
    check("the launcher looks for a 568-point image the way the runtime does",
          '$0.hasSuffix("-568h@2x.png")' in src
          and '[name hasSuffix:@"-568h@2x.png"]' in rt, True)
    check("...and skips the other device's: a phone app's ~ipad, an iPad app's ~iphone",
          '!name.contains(pad ? "~iphone" : "~ipad")' in src, True)
    # An iPad-only app is told 768x1024 and reads its bundle as an iPad does:
    # one may ship its launch images only as Default-*~ipad.png. Both of an iPad
    # app's pictures are the screen once compared upright, so the one the app
    # stands in wins, then a ~ipad name over the plain one.
    check("...an iPad guest's picture is an iPad's, the way up the app stands",
          ("guard let art = launchImage(in: app.directory, pad: app.runsAsPad," in src,
           "let want = pad ? CGSize(width: 768, height: 1024)" in src,
           "shape: pad && (size.width > size.height) == landscape," in src,
           'named: pad && name.contains("~ipad"),' in src,
           "@property(nonatomic, readonly) BOOL runsAsPad;"
           in read_source("core/host/guest_runtime.h"),
           "return guestRunsAsPad(_directory);" in rt),
          (True, True, True, True, True, True))
    # Turned only when both halves say so. iOS put an iPhone app's launch image
    # on the glass as the file is, so a landscape app of this era ships a
    # portrait file with the artwork lying on its side; one that ships a
    # genuinely landscape file has already done it. Which way it is turned is
    # check_a_picture_is_turned_for_the_landscape_it_was_drawn_for's.
    check("...and turns the picture only for a landscape app with an upright "
          "file",
          "let drawnFor: Landscape? = sideways && art.size.height > art.size.width" in src,
          True)
    # Placed by the same arithmetic the guest's own window is, so the picture
    # does not move when the app arrives underneath it. Measured: an app's
    # Default.png is drawn into {{144.5, 0}, {555, 370}} and its window is
    # fitted into {{144.5, 0}, {555, 370}}.
    check("...and is placed where the guest's own window will be",
          "GuestTransition.splashPlacement(art.size, drawnFor: drawnFor, in: w)"
          in src and "let f = fitted(w, have: stored, turning: drawnFor != nil)" in src,
          True)


@tier("anywhere")
def check_a_way_out_over_the_picture_is_held() -> None:
    """The way out over a guest that has no room for the strip.

    The strip the launcher keeps for its close button is free on most displays
    -- a phone app of 320x480 on a phone of today is held by the display's
    width, and the strip is part of the black above it -- but not for a guest
    that is the display's own shape. An iPad app on an iPad Pro 9.7 is told
    768x1024 on a 768x1024 display, and the forty-four points taken off the top
    drew it smaller than any iPad ever did. So where the strip would cost the
    picture its scale, the picture has the whole safe area and the button sits
    over it.

    A control over a game must not take the game's taps -- the corner is where
    a game's pause button tends to be -- so over the picture the window does
    not claim it and the press is a hold of two seconds, watched by a
    recogniser on the guest's own windows that receives only a touch that
    begins on the control, delays nothing, recognises alongside the game's own
    recognisers, and on recognising has UIKit cancel the touch in the game's
    views. A ring fills round the control from a third of a second in; the
    control is drawn at half strength until then. With room for the strip,
    nothing about it changes: a tap is the press, as it always was.
    """
    print("\nthe way out over the picture")
    src = read_source("ios32/GuestChrome.swift")
    check("the strip is given up only where it costs the picture its scale",
          ("static func controlsOverlap(_ w: UIWindow) -> Bool {" in src,
           "return scale(kept) < scale(whole(safe)) * 0.999" in src,
           "let want = Ios32Runtime.guestScreenSize()" in src,
           "let into = stage(in: room, w)" in src),
          (True, True, True, True))
    check("...and then the picture has the whole safe area",
          "if controlsOverlap(w), let safe = safeArea(w), safe.width > 0, safe.height > 0 {"
          "\n            return whole(safe)" in src
          and "let room = room(w)" in src, True)
    # The size a guest is told by the screen setting is the safe area, so the
    # strip would cost it its size as well: it overlaps, and is held. See
    # check_the_wide_screen_is_the_safe_area, which runs it.
    check("...and so does a guest the screen setting tells the safe area",
          ("              let safe = safeArea(w), safe.width > 0, safe.height > 0 else { return nil }\n"
           "        let r = whole(safe)\n" in src,
           "let r = playfield(w), r.width > 0, r.height > 0 else { return nil }" in src),
          (True, False))
    check("over the picture, the window does not claim the control",
          "if controls.overlapping { return [] }" in src
          and src.index("if controls.asking || controls.askingToConvert { return [w.bounds] }")
          < src.index("if controls.overlapping { return [] }")
          < src.index("return [controls.close]"), True)
    check("...the hold is watched on every guest window",
          src.count("GuestHoldToLeave.watch(Ios32Runtime.guestWindows())") >= 3
          and "w.addGestureRecognizer(GuestHoldToLeave())" in src, True)
    check("...receives only a touch that begins on the control, while it is over the picture",
          "return controls.overlapping && !controls.asking && tracked == nil && onControl(t)"
          in src, True)
    check("...delays nothing and recognises alongside the game",
          ("delaysTouchesBegan = false" in src, "delaysTouchesEnded = false" in src,
           "shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {\n        true"
           in src),
          (True, True, True))
    check("...and takes the touch back from the game when it is one",
          "cancelsTouchesInView = true" in src
          and "state = .recognized\n        GuestChromeWindow.shared.controls.asking = true" in src,
          True)
    check("...after two seconds, the ring and the light from a third of one",
          ("static let hold: TimeInterval = 2" in src,
           "static let quiet: TimeInterval = 0.3" in src,
           "chrome.ring.begin(round: chrome.controls.close, after: Self.quiet, lasting: Self.hold)"
           in src),
          (True, True, True))
    check("...a finger that slides off or lifts lets go",
          src.count("letGo()\n        state = .failed") == 3, True)
    # The ring is the render server's: the guest has the main thread most of
    # the time, and a ring drawn a frame at a time by SwiftUI would stall with
    # the game under it.
    check("...the ring is Core Animation's, hidden until it starts by its own fill",
          ('let grow = CABasicAnimation(keyPath: "strokeEnd")' in src,
           "appear.fillMode = .backwards" in src,
           "if ring.superview !== w { w.addSubview(ring) }" in src),
          (True, True, True))
    check("...and the control is half lit over the picture until it is held (and not drawn at all where the way "
          "out is an item of the launcher's vertical bar: check_the_way_out_is_an_item_of_the_vertical_bar)",
          ".opacity(controls.inTheBar != nil ? 0 : controls.overlapping && !controls.holding ? 0.5 : 1)" in src, True)


@tier("anywhere")
def check_the_way_out_is_held_for_two_seconds() -> None:
    """Over the picture, the way out asks its question after a hold of two seconds, where it was three.

    The hold is GuestHoldToLeave.hold, and it is the one length of the press:
    the timer that recognises the hold and asks is set to it, and the ring is
    told to fill for it from the third of a second at which it appears, so the
    ring is full at the moment the question comes. Nothing else times the
    press -- no second number for the ring, no literal beside the timer --
    and what describes the press says two seconds, here and in the docs. Two
    is four times the half second of the system's long press, which is what a
    game's own button in that corner is pressed with.
    """
    print("\nthe way out is held for two seconds")
    src = read_source("ios32/GuestChrome.swift")
    hold = src[src.index("final class GuestHoldToLeave:"):]
    hold = hold[:hold.index("\n}\n")]
    check("the hold is two seconds, and the light and the ring come at a third of one",
          (re.findall(r"static let hold: TimeInterval = (\S+)", src),
           re.findall(r"static let quiet: TimeInterval = (\S+)", hold)),
          (["2"], ["0.3"]))
    check("...the one length of the press: the timer that asks is set to it and the ring fills for it, and no "
          "other timer is",
          (hold.count("Self.hold"), "let done = Timer(timeInterval: Self.hold, repeats: false)" in hold,
           "chrome.ring.begin(round: chrome.controls.close, after: Self.quiet, lasting: Self.hold)" in hold,
           re.findall(r"Timer\(timeInterval: (?!Self\.(?:hold|quiet),)[^,]+", hold)),
          (2, True, True, []))
    ring = src[src.index("final class GuestHoldRing:"):]
    ring = ring[:ring.index("\n}\n")]
    check("...so the ring is full when the question comes: it fills from its delay to the end of the hold",
          ("grow.beginTime = fill.convertTime(CACurrentMediaTime(), from: nil) + delay" in ring,
           "grow.duration = max(total - delay, 0.1)" in ring),
          (True, True))
    words = {p: read_source(p) for p in ("ios32/GuestChrome.swift", "docs/using.md", "docs/architecture.md")}
    check("...and what describes the press says two seconds, and nothing says three",
          ("held for\n/// two seconds" in words["ios32/GuestChrome.swift"],
           "pressed by a hold of two seconds" in " ".join(words["docs/using.md"].split()),
           "held two seconds" in words["docs/architecture.md"],
           [p for p, t in words.items() if re.search(r"hold\s+of\s+three|held\s+for\s+three|three\s+seconds\s+on\s+the",
                                                     t)]),
          (True, True, True, []))


def _run_catalyst_driver_with_objc(name: str, swift: str, header: str, objc: dict[str, str],
                                   envs: list[list[str]]) -> tuple[str, list[list[str]]]:
    """Builds `swift`, with `header` as its bridging header and each of `objc` (a file's name and its text,
    compiled without ARC, as the launcher's target is) linked in, for Mac Catalyst as an app called `name`;
    opens it without bringing it forward once for each of `envs` (the environment variables that run is given);
    and returns (why it could not be built or run, empty when it was; what each run printed).
    """
    sdk = subprocess.run(["xcrun", "--sdk", "macosx", "--show-sdk-path"], capture_output=True, text=True).stdout.strip()
    frameworks = f"{sdk}/System/iOSSupport/System/Library/Frameworks"
    target = f"{platform.machine()}-apple-ios17.0-macabi"
    includes = ["-I", str(ROOT / "core/include"), "-I", str(ROOT / "ios32")]
    with tempfile.TemporaryDirectory() as tmp:
        tmp = Path(tmp)
        (tmp / "main.swift").write_text(swift)
        (tmp / "driver.h").write_text(header)
        objects = []
        try:
            for file, text in objc.items():
                (tmp / file).write_text(text)
                built = subprocess.run(["xcrun", "--sdk", "macosx", "clang", "-c", "-fno-objc-arc", "-fobjc-weak",
                                        "-target", target, "-isysroot", sdk, "-iframework", frameworks, *includes,
                                        str(tmp / file), "-o", str(tmp / (file + ".o"))],
                                       capture_output=True, text=True, timeout=600)
                if built.returncode != 0:
                    return f"{file} does not build: " + built.stderr.strip()[-2000:], []
                objects.append(str(tmp / (file + ".o")))
            app = tmp / f"{name}.app"
            (app / "Contents/MacOS").mkdir(parents=True)
            built = subprocess.run(
                ["xcrun", "--sdk", "macosx", "swiftc", "-parse-as-library", "-swift-version", "5",
                 "-target", target, "-sdk", sdk, "-Fsystem", frameworks, "-module-cache-path", str(tmp / "modules"),
                 "-import-objc-header", str(tmp / "driver.h"), *[a for i in includes for a in ("-Xcc", i)],
                 str(tmp / "main.swift"), *objects, "-o", str(app / f"Contents/MacOS/{name}")],
                capture_output=True, text=True, timeout=600)
        except subprocess.TimeoutExpired:
            return "the driver took more than ten minutes to build", []
        if built.returncode != 0:
            return "the driver does not build: " + built.stderr.strip()[-2000:], []
        with open(app / "Contents/Info.plist", "wb") as f:
            plistlib.dump({"CFBundleExecutable": name, "CFBundleIdentifier": f"test.ios32.{name.lower()}",
                           "CFBundleName": name, "CFBundlePackageType": "APPL",
                           "CFBundleShortVersionString": "1.0", "CFBundleVersion": "1", "UIDeviceFamily": [2]}, f)
        subprocess.run(["codesign", "-s", "-", "--force", str(app)], capture_output=True, text=True)
        said = []
        for i, env in enumerate(envs):
            out, err = tmp / f"out{i}", tmp / f"err{i}"
            try:
                ran = subprocess.run(["open", "-g", "-j", "-W", "-n", "--stdout", str(out), "--stderr", str(err),
                                      *[a for e in env for a in ("--env", e)], str(app)],
                                     capture_output=True, text=True, timeout=180)
            except subprocess.TimeoutExpired:
                return "the driver did not finish in three minutes", said
            text = out.read_text() if out.exists() else ""
            if ran.returncode != 0 and not text:
                return ("there is no window server to open an app in here (open says: "
                        + (ran.stderr.strip() or f"exit {ran.returncode}") + ")"), said
            said.append(text.splitlines())
        return "", said


_WAY_OUT_OVER_HOST_HEADER = r"""// Written by tests/checks/launcher.py,
// check_the_way_out_over_a_screen_of_the_hosts_is_held.
#import <UIKit/UIKit.h>
#import "ios32/host_windows.h"
#import "CrawlTouch.h"

// The bridge's dialogue window, as the cut in dialogue_window.m makes it.
@interface Ios32HostWindow : UIWindow
@end
"""

_WAY_OUT_OVER_HOST_OBJC = r"""// Written by tests/checks/launcher.py,
// check_the_way_out_over_a_screen_of_the_hosts_is_held:
// the dialogue window, cut from core/src/bridge/objc_bridge/standins_alerts_popovers.mm.
#import <UIKit/UIKit.h>
#include "ios32/host_windows.h"

//@@DIALOGUE@@
"""

_WAY_OUT_OVER_HOST_DRIVER = r"""// Written by tests/checks/launcher.py,
// check_the_way_out_over_a_screen_of_the_hosts_is_held:
// the way out's window, its claims, the question whether a screen of the host's
// is over it, the hold and the watch on the dialogue window, cut from
// ios32/GuestChrome.swift, over the bridge's dialogue window cut from the
// bridge and a window standing for the guest's, pressed with real touches
// (ios32/CrawlTouch.m) sent to the window UIKit would give them to.
import UIKit

/// No standalone app, which has no way out of its own to press.
enum Ios32Runtime { static func isStandalone() -> Bool { false } }

func say(_ line: String) { print(line); fflush(stdout) }

final class Log {
    nonisolated(unsafe) static var pressed: [String] = []
    nonisolated(unsafe) static var rings = 0
}

/// The ring a hold draws round the way out, counted.
final class GuestHoldRing {
    func begin(round control: CGRect, after delay: TimeInterval, lasting total: TimeInterval) { Log.rings += 1 }
    func end() {}
}

/// Where the way out would be an item of the launcher's vertical bar, which it
/// never is here. See check_the_way_out_is_an_item_of_the_vertical_bar.
enum WayOutInTheBar {
    enum Edge { case leading, trailing }
}

/// What of GuestControls the cut reads and writes, and the cut itself.
@MainActor final class GuestControls {
    var close: CGRect = .zero
    var overlapping = false
    var overThePicture = false
    var underTheControl: String?
    var holding = false
    var asking = false, askingToConvert = false
    var inTheBar: WayOutInTheBar.Edge?
    func reconsiderTheBar(_ w: UIWindow) {}
//@@RECONSIDER@@
}

@MainActor final class GuestChromeWindow {
    static let shared = GuestChromeWindow()
    var window: UIWindow?
    let controls = GuestControls()
    let ring = GuestHoldRing()
    var dialogueWatch: NSObjectProtocol?
    /// What GuestChromeWindow.show does for the dialogue window.
    func listen() {
//@@LISTEN@@
    }
//@@CHANGED@@
}

//@@OVERLAY@@

//@@SCREENS@@

//@@HOLD@@

/// A view with a control at one place, which says when it is pressed: the
/// game's button in the corner, the camera's switch, the way out itself.
final class Pane: UIViewController {
    let what: String
    let control: CGRect
    init(_ what: String, control: CGRect, colour: UIColor) {
        self.what = what
        self.control = control
        super.init(nibName: nil, bundle: nil)
        view.backgroundColor = colour
    }
    required init?(coder: NSCoder) { nil }
    override func viewDidLoad() {
        let b = UIButton(type: .system)
        b.frame = control
        b.addTarget(self, action: #selector(press), for: .touchUpInside)
        view.addSubview(b)
    }
    @objc func press() { Log.pressed.append(what) }
}

/// A screen of the host's, full screen: the camera, whose switch is at its top
/// right, under the way out.
@objc(Ios32TestCamera) final class Camera: UIViewController {
    override func viewDidLoad() {
        view.backgroundColor = .black
        let b = UIButton(type: .system)
        b.frame = CGRect(x: view.bounds.width - 52, y: 12, width: 40, height: 40)
        b.autoresizingMask = [.flexibleLeftMargin]
        b.addTarget(self, action: #selector(press), for: .touchUpInside)
        view.addSubview(b)
    }
    @objc func press() { Log.pressed.append("the camera's switch") }
}

/// A sheet whose frame is the driver's to say: the lower half, then grown over
/// the way out.
@objc(Ios32TestSheet) final class Sheet: UIViewController, UIViewControllerTransitioningDelegate {
    var frame = CGRect(x: 0, y: 300, width: 600, height: 200)
    init() {
        super.init(nibName: nil, bundle: nil)
        modalPresentationStyle = .custom
        transitioningDelegate = self
    }
    required init?(coder: NSCoder) { nil }
    override func viewDidLoad() {
        view.backgroundColor = .gray
        let b = UIButton(type: .system)
        b.frame = view.bounds
        b.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        b.addTarget(self, action: #selector(press), for: .touchUpInside)
        view.addSubview(b)
    }
    @objc func press() { Log.pressed.append("the sheet") }
    func presentationController(forPresented presented: UIViewController, presenting: UIViewController?,
                                source: UIViewController) -> UIPresentationController? {
        Placed(presentedViewController: presented, presenting: presenting)
    }
}

final class Placed: UIPresentationController {
    override var frameOfPresentedViewInContainerView: CGRect { (presentedViewController as? Sheet)?.frame ?? .zero }
    override func containerViewWillLayoutSubviews() { presentedView?.frame = frameOfPresentedViewInContainerView }
}

@main final class AppDelegate: UIResponder, UIApplicationDelegate {
    var window: UIWindow?
    let frame = CGRect(x: 0, y: 0, width: 600, height: 500)
    /// Where the way out is, in all three windows' coordinates: the top right.
    let close = CGRect(x: 548, y: 12, width: 40, height: 40)
    var guest: UIWindow!
    var dialogue: Ios32HostWindow!
    var overlay: GuestOverlayWindow!
    var heard = 0
    let camera: Camera = {
        let c = Camera()
        c.modalPresentationStyle = .fullScreen
        return c
    }()
    let sheet = Sheet()

    func application(_ a: UIApplication,
                     didFinishLaunchingWithOptions o: [UIApplication.LaunchOptionsKey: Any]?) -> Bool {
        guest = UIWindow(frame: frame)
        guest.rootViewController = Pane("the game's button", control: close, colour: .blue)
        guest.makeKeyAndVisible()
        window = guest
        dialogue = Ios32HostWindow(frame: frame)
        dialogue.windowLevel = Ios32DialogueWindowLevel()
        dialogue.backgroundColor = .clear
        let root = UIViewController()
        root.view.backgroundColor = .clear
        dialogue.rootViewController = root
        dialogue.isHidden = false
        overlay = GuestOverlayWindow(frame: frame)
        overlay.windowLevel = Ios32ChromeWindowLevel()
        overlay.backgroundColor = .clear
        let way = Pane("the way out", control: close, colour: .clear)
        overlay.rootViewController = way
        overlay.isHidden = false
        let chrome = GuestChromeWindow.shared
        chrome.window = overlay
        chrome.controls.close = close
        let w: GuestOverlayWindow = overlay
        let controls = chrome.controls
//@@CLAIMS@@
        NotificationCenter.default.addObserver(forName: Ios32DialogueWindowChangedNotification(), object: nil,
                                               queue: .main) { [weak self] _ in self?.heard += 1 }
        GuestHoldToLeave.watch([guest])
        chrome.listen()
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { self.run(0) }
        return true
    }

    /// The window UIKit gives a touch at `p` to: the first, front to back by
    /// level, whose hit test answers.
    func front(_ p: CGPoint) -> UIWindow? {
        [overlay!, dialogue!, guest!].sorted { $0.windowLevel > $1.windowLevel }
            .first { $0.hitTest(p, with: nil) != nil }
    }

    /// A finger at the way out for `hold` seconds; says what was pressed and
    /// whether the question was asked.
    func press(_ hold: TimeInterval, then: @escaping (String) -> Void) {
        let p = CGPoint(x: close.midX, y: close.midY)
        Log.pressed = []
        Log.rings = 0
        GuestChromeWindow.shared.controls.asking = false
        guard let w = front(p) else { return then("no window") }
        guard Ios32CrawlTouch.tap(at: p, in: w, hold: hold, done: nil) else {
            return then("no touch: " + Ios32CrawlTouch.missingPieces().joined(separator: ", "))
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + hold + 0.4) {
            let c = GuestChromeWindow.shared.controls
            then("pressed \(Log.pressed.isEmpty ? "nothing" : Log.pressed.joined(separator: ", ")), "
                 + "asked \(c.asking), ring \(Log.rings)")
            c.asking = false
        }
    }

    var state: String {
        let c = GuestChromeWindow.shared.controls
        return "over \(c.overlapping) \(c.underTheControl ?? "-")"
    }

    var holds: Int { (dialogue.gestureRecognizers ?? []).filter { $0 is GuestHoldToLeave }.count }

    func run(_ i: Int) {
        let root = dialogue.rootViewController!
        let camera = self.camera
        let sheet = self.sheet
        let steps: [(String, TimeInterval, (@escaping (String) -> Void) -> Void)] = [
            ("the windows, front to back", 0, { done in
                done("\(self.front(CGPoint(x: 10, y: 10)) === self.guest) "
                     + "\(WayOutOverHostScreens.dialogueWindows(beside: self.overlay).count) \(self.holds)")
            }),
            ("in its strip, nothing up", 0, { done in
                self.press(0.1) { done("\(self.state) | \($0)") }
            }),
            ("the camera comes up, full screen", 1, { done in
                root.present(camera, animated: true)
            }),
            ("...before any touch", 0, { done in
                done("\(self.state) | the dialogue window said so \(self.heard > 0) and holds \(self.holds)")
            }),
            ("...a tap at the way out", 0, { done in self.press(0.1) { done($0) } }),
            ("...a finger kept there a moment", 0, { done in self.press(0.6) { done($0) } }),
            ("...a hold of two seconds", 0, { done in self.press(2.2) { done($0) } }),
            ("...the dialogue window narrowed away from the way out", 0.5, { done in
                self.dialogue.frame = CGRect(x: 0, y: 0, width: 300, height: 500)
            }),
            ("...before any touch", 0, { done in done(self.state) }),
            ("...and widened again", 0.5, { done in self.dialogue.frame = self.frame }),
            ("...before any touch", 0, { done in done(self.state) }),
            ("the camera goes down", 1, { done in root.dismiss(animated: true) }),
            ("...before any touch", 0, { done in done(self.state) }),
            ("...a tap at the way out", 0, { done in self.press(0.1) { done("\(self.state) | \($0)") } }),
            ("a centred alert", 1, { done in
                let alert = UIAlertController(title: "Alert", message: "centred", preferredStyle: .alert)
                alert.addAction(UIAlertAction(title: "OK", style: .default))
                root.present(alert, animated: true)
            }),
            ("...a tap at the way out", 0, { done in self.press(0.1) { done("\(self.state) | \($0)") } }),
            ("...over the picture, a hold of two seconds", 0, { done in
                GuestChromeWindow.shared.controls.overThePicture = true
                GuestChromeWindow.shared.controls.reconsiderTheHostsScreens(self.overlay)
                self.press(2.2) { done("\(self.state) | \($0)") }
            }),
            ("...taken down", 1, { done in
                GuestChromeWindow.shared.controls.overThePicture = false
                root.dismiss(animated: true)
            }),
            ("a sheet in the lower half", 0.5, { done in root.present(sheet, animated: false) }),
            ("...a tap at the way out", 0, { done in self.press(0.1) { done("\(self.state) | \($0)") } }),
            ("...grown over the way out, then a tap there", 0, { done in
                sheet.frame = self.frame
                sheet.view.frame = self.frame
                self.press(0.1) { done("\($0) | \(self.state)") }
            }),
            ("...back in the lower half, the camera over it", 1, { done in
                sheet.frame = CGRect(x: 0, y: 300, width: 600, height: 200)
                sheet.view.frame = sheet.frame
                sheet.present(camera, animated: true)
            }),
            ("...a tap at the way out", 0, { done in self.press(0.1) { done("\(self.state) | \($0)") } }),
            ("...both taken down", 1, { done in root.dismiss(animated: true) }),
            ("over the picture, nothing up", 0, { done in
                GuestChromeWindow.shared.controls.overThePicture = true
                GuestChromeWindow.shared.controls.reconsiderTheHostsScreens(self.overlay)
                self.press(0.1) { done("\(self.state) | \($0)") }
            }),
            ("...the camera comes up", 1, { done in root.present(camera, animated: true) }),
            ("...a tap at the way out", 0, { done in self.press(0.1) { done("\(self.state) | \($0)") } }),
            ("...the camera on its way down", 0, { done in
                root.dismiss(animated: true)
                GuestChromeWindow.shared.controls.reconsiderTheHostsScreens(self.overlay)
                let line = "being dismissed \(camera.isBeingDismissed) | \(self.state)"
                DispatchQueue.main.asyncAfter(deadline: .now() + 1) { done(line) }
            }),
            ("...a tap at the way out", 0, { done in self.press(0.1) { done("\(self.state) | \($0)") } }),
        ]
        guard i < steps.count else { exit(0) }
        let (name, wait, step) = steps[i]
        var said = false
        let next = { (line: String) in
            guard !said else { return }
            said = true
            say("\(name) | \(line)")
            self.run(i + 1)
        }
        step(next)
        if wait > 0 {
            DispatchQueue.main.asyncAfter(deadline: .now() + wait) { next("done") }
        }
    }
}
"""


# local: it reads what a Mac Catalyst app of its own shows and answers on this Mac; on a CI runner, a
# virtual Mac of macOS 27, it read otherwise or nothing.
@tier("local")
def check_the_way_out_over_a_screen_of_the_hosts_is_held() -> None:
    """A screen of the host's over the way out is something it is over: held two seconds to ask, its tap the screen's.

    The way out is in front of the bridge's dialogue window, and the screens of
    the host's a guest presents go up in that window at the host's size. The
    camera comes up full screen, over the strip the way out sits in as well as
    the guest's picture, with its switch between the two cameras at its top
    right, under the cross. The way out was judged against the guest's picture
    alone, so it stayed as in its strip -- lit, claimed by the window over the
    guest, pressed by a tap -- and a tap meant for the switch asked whether to
    quit. The rule stays: over something, a hold; over nothing, a tap. So a
    screen the dialogue window has up whose view reaches the way out's
    rectangle is something it is over: half lit, not claimed, so the tap is
    the screen's, and pressed by a hold of two seconds watched on the dialogue
    window, which takes the touch there. Asked when the dialogue window says
    what it holds changed, at every touch the overlay is asked about, and at
    the follower's tick; it goes back to what it was when the screen goes.

    The overlay window, the claims, WayOutOverHostScreens, the hold, the
    answer and the watch of the dialogue window are cut from
    ios32/GuestChrome.swift, and the dialogue window from the bridge, and run
    by Mac Catalyst's UIKit over a window standing for the guest's, with real
    touches (ios32/CrawlTouch.m) sent to the window UIKit would give them to,
    front to back by level. With no follower ticking, so what moves the answer
    before a touch is the dialogue window's word. Then again under
    IOS32_WAY_OUT_OVER_HOST_SCREENS=0, which is the old way: the camera's tap
    is the way out's, and the defect is back.
    """
    print("\nthe way out over a screen of the host's")
    src = read_source("ios32/GuestChrome.swift")
    bridge = read_source("core/src/bridge/objc_bridge.mm")

    def block(text: str, start: str, end: str) -> str:
        at = text.index(start)
        return text[at:text.index(end, at) + len(end)]

    try:
        overlay = block(src, "final class GuestOverlayWindow: UIWindow {", "\n}\n")
        screens = block(src, "@MainActor\nenum WayOutOverHostScreens {", "\n}\n")
        hold = block(src, "final class GuestHoldToLeave:", "\n}\n")
        reconsider = _swift_member(src, "    func reconsiderTheHostsScreens(_ w: UIWindow) {")
        changed = _swift_member(src, "    func dialogueWindowChanged() {")
        listen = block(src, "        if dialogueWatch == nil {", "\n        }\n")
        claims = block(src, "        w.claims = { [weak w, controls] in", "\n        }\n")
        dialogue = block(bridge, "@interface Ios32HostWindow : UIWindow {", "\n@end\n")
        dialogue += block(bridge, "@implementation Ios32HostWindow\n", "\n@end\n")
    except ValueError:
        check("what the driver cuts is where it looks for it", False, True)
        return
    swift = (_WAY_OUT_OVER_HOST_DRIVER.replace("//@@RECONSIDER@@", reconsider).replace("//@@LISTEN@@", listen)
             .replace("//@@CHANGED@@", changed).replace("//@@OVERLAY@@", overlay).replace("//@@SCREENS@@", screens)
             .replace("//@@HOLD@@", hold).replace("//@@CLAIMS@@", claims))
    why, runs = _run_catalyst_driver_with_objc(
        "WayOutProbe", swift, _WAY_OUT_OVER_HOST_HEADER,
        {"dialogue_window.m": _WAY_OUT_OVER_HOST_OBJC.replace("//@@DIALOGUE@@", dialogue),
         "CrawlTouch.m": read_source("ios32/CrawlTouch.m")},
        [[], ["IOS32_WAY_OUT_OVER_HOST_SCREENS=0"]])
    if why.startswith("there is no window server"):
        print(f"  \033[33mskip\033[0m {why}")
    else:
        check("the driver builds and runs, twice", (why, len(runs)), ("", 2))
    if len(runs) == 2:
        said = [[line for line in run if not line.endswith(" | done")] for run in runs]
        on = [
            "the windows, front to back | true 1 1",
            "in its strip, nothing up | over false - | pressed the way out, asked false, ring 0",
            "...before any touch | over true Ios32TestCamera | the dialogue window said so true and holds 1",
            "...a tap at the way out | pressed the camera's switch, asked false, ring 1",
            "...a finger kept there a moment | pressed the camera's switch, asked false, ring 1",
            "...a hold of two seconds | pressed nothing, asked true, ring 1",
            "...before any touch | over false -",
            "...before any touch | over true Ios32TestCamera",
            "...before any touch | over false -",
            "...a tap at the way out | over false - | pressed the way out, asked false, ring 0",
            "...a tap at the way out | over false - | pressed the way out, asked false, ring 0",
            "...over the picture, a hold of two seconds | over true - | pressed nothing, asked true, ring 1",
            "...a tap at the way out | over false - | pressed the way out, asked false, ring 0",
            "...grown over the way out, then a tap there | pressed the sheet, asked false, ring 1 | over true "
            "Ios32TestSheet",
            "...a tap at the way out | over true Ios32TestCamera | pressed the camera's switch, asked false, ring 1",
            "over the picture, nothing up | over true - | pressed the game's button, asked false, ring 1",
            "...a tap at the way out | over true Ios32TestCamera | pressed the camera's switch, asked false, ring 1",
            "...the camera on its way down | being dismissed true | over true -",
            "...a tap at the way out | over true - | pressed the game's button, asked false, ring 1",
        ]
        off = [
            "the windows, front to back | true 1 0",
            "in its strip, nothing up | over false - | pressed the way out, asked false, ring 0",
            "...before any touch | over false - | the dialogue window said so true and holds 0",
            "...a tap at the way out | pressed the way out, asked false, ring 0",
            "...a finger kept there a moment | pressed the way out, asked false, ring 0",
            "...a hold of two seconds | pressed the way out, asked false, ring 0",
            "...before any touch | over false -",
            "...before any touch | over false -",
            "...before any touch | over false -",
            "...a tap at the way out | over false - | pressed the way out, asked false, ring 0",
            "...a tap at the way out | over false - | pressed the way out, asked false, ring 0",
            "...over the picture, a hold of two seconds | over true - | pressed nothing, asked false, ring 0",
            "...a tap at the way out | over false - | pressed the way out, asked false, ring 0",
            "...grown over the way out, then a tap there | pressed the way out, asked false, ring 0 | over false -",
            "...a tap at the way out | over false - | pressed the way out, asked false, ring 0",
            "over the picture, nothing up | over true - | pressed the game's button, asked false, ring 1",
            "...a tap at the way out | over true - | pressed the camera's switch, asked false, ring 0",
            "...the camera on its way down | being dismissed true | over true -",
            "...a tap at the way out | over true - | pressed the game's button, asked false, ring 1",
        ]
        rows = [
            ("the dialogue window is found beside the way out's window, in front of the guest's, and in its strip "
             "with nothing up a tap at the way out is the way out's", slice(0, 2)),
            ("the camera up full screen in the dialogue window is over the way out before any touch, from the "
             "dialogue window's word alone, and the hold is on that window; a tap at the way out is the camera's "
             "switch, a finger kept there a moment is too, and a hold of two seconds takes the touch back from "
             "the switch and asks", slice(2, 6)),
            ("...the dialogue window laid out narrower, so the camera no longer reaches the way out, and wider "
             "again: the way out follows before any touch", slice(6, 8)),
            ("...the camera taken down: the way out is in its strip again before any touch, and a tap there "
             "asks", slice(8, 10)),
            ("a centred alert in the dialogue window, whose dimming takes every touch, does not reach the way out: "
             "a tap there still asks", slice(10, 11)),
            ("...and over the picture with that alert up, a hold of two seconds asks, watched on the dialogue "
             "window", slice(11, 12)),
            ("a sheet in the lower half leaves the way out as it was; grown over it, the next tap at the way out "
             "is the sheet's, asked at the touch with no word from the window; the camera over a sheet that does "
             "not reach it is found up the chain", slice(12, 15)),
            ("over the picture, the way out goes back to the picture when the camera goes, which it has from the "
             "moment the camera starts down: the game's button, the camera's switch, the game's button",
             slice(15, 19)),
        ]
        for name, part in rows:
            check(name, said[0][part], on[part])
        check("IOS32_WAY_OUT_OVER_HOST_SCREENS=0 is the old way: the camera, the grown sheet and the camera over "
              "the sheet leave the way out lit and claimed, so their tap and hold are the way out's; no hold is on "
              "the dialogue window, so over the picture with an alert up a hold asks nothing; and over the picture "
              "the camera's switch has its tap by the picture's rule, with no ring", said[1], off)
    check("...the follower asks at every tick, after the control is placed, with the picture's half kept for it",
          _in_order(src, "        let nextOverlap = way.over\n",
                    "        if nextClose != close { close = nextClose }\n",
                    "        overThePicture = nextOverlap\n",
                    "        reconsiderTheHostsScreens(w)\n    }\n"), True)
    show = src[src.index("    func show(named title: String"):]
    show = show[:show.index("\n    }\n")]
    check("...and the overlay, as it is shown, hears the dialogue window for the process and asks at once",
          ("        if dialogueWatch == nil {\n" in show,
           "MainActor.assumeIsolated { GuestChromeWindow.shared.dialogueWindowChanged() }" in show,
           show.rstrip().endswith("dialogueWindowChanged()")),
          (True, True, True))
    stop = src[src.index("        follower?.invalidate()\n        follower = nil\n"):]
    stop = stop[:stop.index("\n    }\n")]
    check("...forgets both halves when the session ends, and says each change in the log",
          ("        overlapping = false\n        overThePicture = false\n        underTheControl = nil\n" in stop,
           '"ios32: %@, a screen on the host\'s side, is over the way out: a tap there is the "' in src,
           '"ios32: no screen on the host\'s side is over the way out any more: %@"' in src),
          (True, True, True))
    check("...and the dialogue window says so at a presentation's container coming and going and at its layout, a "
          "turn of the main queue later, once a turn",
          (dialogue.count("[self ios32SayWhatItHoldsChanged];"),
           "    if (_ios32ChangeToSay) return;\n    _ios32ChangeToSay = YES;\n"
           "    dispatch_async(dispatch_get_main_queue()" in dialogue,
           "    if (!self.rootViewController.presentedViewController) return nil;\n" in dialogue),
          (3, True, True))
    check("...the switch is in docs/debugging.md",
          "IOS32_WAY_OUT_OVER_HOST_SCREENS=0" in read_source("docs/debugging.md"), True)


@tier("anywhere")
def check_the_launcher_measures_its_scene() -> None:
    """The display the launcher measures is its scene's, not the screen's.

    On a phone the two are the same rectangle. On a tablet in Split View or
    Stage Manager the scene is a window narrower than the screen, and every
    rectangle the launcher took from the screen -- the overlay's frame, the
    window the safe area is read from, the middle of the glass a guest is
    centred on, the width a guest slides off by -- reached past the edge the
    person sees into the app beside this one: the guest was scaled to fill the
    whole screen inside a smaller window, and the safe area found no window of
    the screen's size and gave up. All of it is measured from the scene's
    coordinate space now, through one property on the Swift side and one
    function on the bridge's.
    """
    print("\nthe launcher measures its scene")
    src = read_source("ios32/GuestChrome.swift")
    size = src[src.index("extension UIWindowScene {"):]
    size = size[:size.index("\n}\n")]
    check("a scene's window size is its coordinate space, the screen only without one",
          ("var windowSize: CGSize {" in size,
           "let own = coordinateSpace.bounds.size" in size,
           "return own.width > 0 && own.height > 0 ? own : screen.bounds.size" in size),
          (True, True, True))
    # The fallback above is the one place the screen is still read; anywhere
    # else it is a rectangle that is wrong on a tablet beside another app.
    check("...and nothing else in the chrome reads the screen's bounds",
          src.count("screen.bounds"), 1)
    check("...which sizes the overlay, the launch window and the safe area's search",
          (src.count("w.frame = CGRect(origin: .zero, size: scene.windowSize)"),
           "let screen = scene.windowSize\n        guard let host = scene.windows.first(where: {"
           in src,
           "return scene?.windowSize ?? UIScreen.main.bounds.size" in src),
          (3, True, True))
    check("...and the size a running guest is refitted on a change of",
          "let now = w.windowScene?.windowSize ?? .zero" in src, True)
    header = read_source("core/include/ios32/objc_bridge.h")
    bridge = read_source("core/src/bridge/objc_bridge/selectors_slots_settings.mm")
    body = bridge[bridge.index("bool hostSceneSize(double* width, double* height) {"):]
    body = body[:body.index("\n}\n")]
    check("the bridge asks the same of the scene in front",
          ("bool hostSceneSize(double* width, double* height);" in header,
           "host.coordinateSpace.bounds.size" in body,
           "UISceneActivationStateForegroundActive" in body,
           "screen" not in body),
          (True, True, True, True))
    chrome = read_source("core/src/bridge/objc_bridge/run_loop_chrome.mm")
    scale = read_source("core/src/bridge/objc_bridge/msgsend_body_6.mm")
    probe = read_source("core/src/bridge/objc_bridge/standins_webview.mm")
    check("...for a root view UIKit sized, a guest window scaled to fill, and the probes",
          ("if (!either_way(screen) && !either_way(scene)) return;" in chrome,
           "CGSize screen = hostSceneSize(&scene_w, &scene_h)" in scale,
           "const CGSize screen = scene.coordinateSpace.bounds.size;" in probe),
          (True, True, True))


def _swift_member(src: str, start: str) -> str:
    """One member of a Swift type, from the line that opens it to the brace that closes it."""
    text = src[src.index(start):]
    return text[:text.index("\n    }\n") + 6]


def _run_swift_on_catalyst(source: str) -> tuple[str, dict[str, str]]:
    """A Swift program built against Mac Catalyst's UIKit and run as a tool, which has no windows:
    (why it could not be, its "key | value" lines)."""
    sdk = subprocess.run(["xcrun", "--sdk", "macosx", "--show-sdk-path"], capture_output=True, text=True).stdout.strip()
    frameworks = f"{sdk}/System/iOSSupport/System/Library/Frameworks"
    with tempfile.TemporaryDirectory() as tmp:
        main, exe = Path(tmp) / "main.swift", Path(tmp) / "tool"
        main.write_text(source)
        built = subprocess.run(
            ["xcrun", "--sdk", "macosx", "swiftc", "-swift-version", "5",
             "-target", f"{platform.machine()}-apple-ios17.0-macabi", "-sdk", sdk, "-Fsystem", frameworks,
             "-module-cache-path", str(Path(tmp) / "modules"), str(main), "-o", str(exe)],
            capture_output=True, text=True, timeout=600)
        if built.returncode != 0:
            return "it does not build: " + built.stderr.strip()[-2000:], {}
        ran = subprocess.run([str(exe)], capture_output=True, text=True, timeout=60)
    said = dict(line.split(" | ", 1) for line in ran.stdout.splitlines() if " | " in line)
    return "" if ran.returncode == 0 else f"it exited {ran.returncode}: " + ran.stderr.strip()[-1500:], said


def _code_of(src: str) -> str:
    """Swift with its line comments out, for asking whether a name is used rather than written about."""
    return re.sub(r"//[^\n]*", "", src)


def _in_order(text: str, *parts: str) -> bool:
    """Whether every part is in the text, each after the one before it."""
    at = [text.find(p) for p in parts]
    return min(at) >= 0 and at == sorted(at)


_STILL_TO_BE_TURNED_SWIFT = r"""// Written by tests/checks/launcher.py,
// check_a_view_inside_one_still_to_be_turned_is_left: GuestChrome's
// turnToTheWindow and what it asks, cut from ios32/GuestChrome.swift, on Mac
// Catalyst's UIKit. A window is a plain view: the rule reads no more of one
// than a view has.
import UIKit

typealias UIWindow = UIView
final class CAEAGLLayer: CALayer {}  // Mac Catalyst has none.
enum Ios32Runtime {
    nonisolated(unsafe) static var turns = true
    nonisolated(unsafe) static var screen = CGSize(width: 320, height: 480)
    static func guestScreenSize() -> CGSize { screen }
    static func guestSaidLandscape() -> Bool { false }
    static func controllerTurnsItsView(_ vc: UIViewController, in w: UIWindow) -> Bool { turns }
    static func aViewWasShapedForItsWindow() {}
    static func resize(_ v: UIView, to: CGSize, keepingWhatFits: () -> Void) { keepingWhatFits() }
}
@MainActor enum GuestTransition {
//@@CUT@@
    static func ask(_ v: UIView, in w: UIWindow) { turnToTheWindow(v, in: w) }
}

@MainActor func run() {
    func box(_ w: CGFloat, _ h: CGFloat) -> UIView { UIView(frame: CGRect(x: 0, y: 0, width: w, height: h)) }
    func say(_ what: String, _ v: UIView) { print("\(what) | \(Int(v.bounds.width))x\(Int(v.bounds.height))") }
    /// A window, a controller whose view is its content -- in a holder of the
    /// window's size or straight in it -- and the game's 480x320 view in that.
    func asked(_ what: String, turns: Bool = true, own: UIView, holder: UIView? = nil, turned: Bool = false,
               controller: Bool = true, between: UIView? = nil) {
        Ios32Runtime.turns = turns
        let w = box(320, 480), vc = UIViewController(), game = box(480, 320)
        own.autoresizesSubviews = false
        if controller { vc.view = own }
        if let holder { w.addSubview(holder); holder.addSubview(own) } else { w.addSubview(own) }
        if let between { own.addSubview(between); between.addSubview(game) } else { own.addSubview(game) }
        if turned { own.transform = CGAffineTransform(rotationAngle: .pi / 2) }
        GuestTransition.ask(game, in: w)
        say(what, game)
        withExtendedLifetime(vc) {}
    }
    asked("in the upright view of a controller to be turned", own: box(320, 480))
    asked("...in a holder of the window's size", own: box(320, 480), holder: box(320, 480))
    asked("...a view between them", own: box(320, 480), between: box(320, 480))
    asked("...the controller's view turned", own: box(320, 480), turned: true)
    asked("in the view of a controller UIKit left upright", turns: false, own: box(320, 480))
    asked("in the view of no controller", own: box(320, 480), controller: false)
    asked("in a controller's view that is no content of the window", own: box(320, 480), holder: box(200, 300))
    asked("in a controller's view that is the long side across", own: box(480, 320))

    Ios32Runtime.turns = true
    let w = box(320, 480), vc = UIViewController(), own = box(480, 320)
    vc.view = own
    w.addSubview(own)
    GuestTransition.ask(own, in: w)
    say("the controller's own view", own)
    let across = box(480, 320), upright = box(320, 480), holds = UIViewController()
    holds.view = box(320, 480)
    across.addSubview(holds.view)
    holds.view.addSubview(upright)
    Ios32Runtime.screen = across.bounds.size
    GuestTransition.ask(upright, in: across)
    say("an upright view in a landscape window", upright)
    withExtendedLifetime((vc, holds)) {}
}
MainActor.assumeIsolated { run() }
"""


@tier("mac")
def check_a_view_inside_one_still_to_be_turned_is_left() -> None:
    """A landscape view inside a controller's upright one is not made upright before the controller's is turned.

    A guest window held upright gives its shape to a guest's landscape view
    that nobody turned (turnToTheWindow). A game built against 4.3 puts its
    480x320 GL view into its controller's as it launches; UIKit turned the
    controller's view there and then, and the bridge does it at a later
    settle. Asked in between, the GL view was made 320x480, and in the
    480x320 view the turn made of the controller's its picture was squeezed
    into two thirds of the width, its lower third cut off.
    """
    print("\na view inside one still to be turned is left")
    chrome = read_source("ios32/GuestChrome.swift")
    try:
        cut = "\n".join(_swift_member(chrome, "    private static func " + name) for name in (
            "turnToTheWindow(_ v: UIView, in w: UIWindow) {", "isInsideAViewStillToBeTurned(",
            "aControllerOwns(_ v: UIView, below w: UIWindow) -> Bool {",
            "aTurnedControllerOwns(_ v: UIView, below w: UIWindow) -> Bool {"))
    except ValueError:
        check("turnToTheWindow and what it asks are where the cut looks for them", False, True)
        return
    sdk = subprocess.run(["xcrun", "--sdk", "macosx", "--show-sdk-path"], capture_output=True, text=True).stdout.strip()
    frameworks = f"{sdk}/System/iOSSupport/System/Library/Frameworks"
    with tempfile.TemporaryDirectory() as tmp:
        main = Path(tmp) / "main.swift"
        main.write_text(_STILL_TO_BE_TURNED_SWIFT.replace("//@@CUT@@", cut))
        exe = Path(tmp) / "turned"
        built = subprocess.run(
            ["xcrun", "--sdk", "macosx", "swiftc", "-swift-version", "5",
             "-target", f"{platform.machine()}-apple-ios17.0-macabi", "-sdk", sdk, "-Fsystem", frameworks,
             "-module-cache-path", str(Path(tmp) / "modules"), str(main), "-o", str(exe)],
            capture_output=True, text=True, timeout=600)
        ran = (subprocess.run([str(exe)], capture_output=True, text=True, timeout=60)
               if built.returncode == 0 else None)
    check("the rule builds and runs with Mac Catalyst's UIKit",
          (built.returncode, "" if built.returncode == 0 else built.stderr.strip()[-1500:],
           ran.returncode if ran else None), (0, "", 0))
    said = dict(line.split(" | ") for line in ran.stdout.splitlines() if " | " in line) if ran else {}
    check("a landscape view keeps its shape in a controller's upright view UIKit turned, turned yet or not",
          [said.get(k) for k in ("in the upright view of a controller to be turned",
                                 "...in a holder of the window's size", "...a view between them",
                                 "...the controller's view turned")], ["480x320"] * 4)
    check("...and is given the upright window's where no turn is to come",
          [said.get(k) for k in ("in the view of a controller UIKit left upright", "in the view of no controller",
                                 "in a controller's view that is no content of the window",
                                 "in a controller's view that is the long side across",
                                 "the controller's own view")], ["320x480"] * 5)
    check("...as an upright one is given a landscape window's",
          said.get("an upright view in a landscape window"), "480x320")


_FURNITURE_SWIFT = r"""// Written by tests/checks/launcher.py,
// check_only_a_window_laid_across_turns_what_it_kept: GuestChrome's
// furnitureToTurn, cut from ios32/GuestChrome.swift, on Mac Catalyst's UIKit,
// with a plain view for a window.
import UIKit

final class PlainWindow: UIView { var rootViewController: UIViewController? }
typealias UIWindow = PlainWindow
enum Ios32Runtime {
    nonisolated(unsafe) static var turnsItself = false
    static func guestTurnsItself() -> Bool { turnsItself }
    nonisolated(unsafe) static var came: [UIViewController] = []
    static func whenTheGuestPutIn(_ vc: UIViewController) -> UInt64 {
        came.firstIndex(of: vc).map { UInt64($0 + 1) } ?? 0
    }
}
@MainActor enum GuestTransition {
//@@CUT@@
    static func ask(_ w: UIWindow, to want: CGSize) -> [UIView] { furnitureToTurn(w, from: w.bounds.size, to: want) }
}

@MainActor func run() {
    let upright = CGSize(width: 320, height: 480), across = CGSize(width: 480, height: 320)
    func asked(_ what: String, _ size: CGSize, to want: CGSize, itself: Bool = false, took: CGSize? = nil) {
        Ios32Runtime.turnsItself = itself
        let w = PlainWindow(frame: CGRect(origin: .zero, size: size))
        w.layer.setValue(took.map { NSValue(cgSize: $0) }, forKey: "ios32SizeBeforeUIKits")
        let fills = UIView(frame: w.bounds), part = UIView(frame: CGRect(x: 0, y: 0, width: 100, height: 60))
        let root = UIViewController()
        root.view = UIView(frame: w.bounds)
        w.rootViewController = root
        for v in [root.view!, fills, part] { w.addSubview(v) }
        let turned = GuestTransition.ask(w, to: want)
        print("\(what) | \(turned.contains(fills) ? "the page" : "-") \(turned.count)")
    }
    asked("laid across", upright, to: across)
    asked("upright again", across, to: upright)
    asked("laid across, turned whole", upright, to: across, itself: true)
    asked("grown", upright, to: CGSize(width: 320, height: 568))
    asked("given back what UIKit took", upright, to: across, took: across)
    asked("laid across after UIKit took another size", upright, to: across, took: upright)
    // No root yet, and the first controller put in brought to the front.
    let w = PlainWindow(frame: CGRect(origin: .zero, size: upright)), first = UIViewController(), later = UIViewController()
    for vc in [later, first] {
        vc.view = UIView(frame: w.bounds)
        w.addSubview(vc.view)
    }
    Ios32Runtime.turnsItself = false
    Ios32Runtime.came = [first, later]
    print("two controllers | \(GuestTransition.ask(w, to: across).map { $0 === first.view ? "the first" : "the later" })")
}
MainActor.assumeIsolated { run() }
"""


@tier("mac")
def check_only_a_window_laid_across_turns_what_it_kept() -> None:
    """A view that fills a window is turned a quarter as the window is laid across, and not as it is stood up.

    A picture a main nib hangs on its upright window lies on its side in the
    file, and is turned as a landscape app's window is given the landscape
    screen. A window going back upright has nothing like it. UIKit gives an
    upright window the landscape shape for a moment as the host turns, and the
    launcher gives its size back: a landscape game had said portrait for a
    social library's upright page, which followed the window by its mask there,
    and it was taken for such a picture and turned on its side.
    """
    print("\nonly a window laid across turns what it kept")
    chrome = read_source("ios32/GuestChrome.swift")
    cut = (_swift_member(chrome, "    private static func furnitureToTurn(") + "\n"
           + _swift_member(chrome, "    private static func wasInBeforeItsController(") + "\n"
           + _swift_member(chrome, "    private static func asTheyCame(") + "\n"
           + _swift_member(chrome, "    nonisolated private static func nearly("))
    sdk = subprocess.run(["xcrun", "--sdk", "macosx", "--show-sdk-path"], capture_output=True, text=True).stdout.strip()
    frameworks = f"{sdk}/System/iOSSupport/System/Library/Frameworks"
    with tempfile.TemporaryDirectory() as tmp:
        main = Path(tmp) / "main.swift"
        main.write_text(_FURNITURE_SWIFT.replace("//@@CUT@@", cut))
        exe = Path(tmp) / "furniture"
        built = subprocess.run(
            ["xcrun", "--sdk", "macosx", "swiftc", "-swift-version", "5",
             "-target", f"{platform.machine()}-apple-ios17.0-macabi", "-sdk", sdk, "-Fsystem", frameworks,
             "-module-cache-path", str(Path(tmp) / "modules"), str(main), "-o", str(exe)],
            capture_output=True, text=True, timeout=600)
        ran = (subprocess.run([str(exe)], capture_output=True, text=True, timeout=60)
               if built.returncode == 0 else None)
    check("the rule builds and runs with Mac Catalyst's UIKit",
          (built.returncode, "" if built.returncode == 0 else built.stderr.strip()[-1500:],
           ran.returncode if ran else None), (0, "", 0))
    said = dict(line.split(" | ") for line in ran.stdout.splitlines() if " | " in line) if ran else {}
    check("what fills an upright window is turned as it is laid across, the root's view and a part of it not",
          said.get("laid across"), "the page 1")
    check("...and nothing as it is stood up again, turned whole or made longer",
          [said.get(k) for k in ("upright again", "laid across, turned whole", "grown")], ["- 0"] * 3)
    # A social library's page, put level into a window laid across as the host
    # was turning, was turned on its side over a game that lay level.
    check("...nor as a window is given back the landscape size UIKit took from it for a moment",
          [said.get(k) for k in ("given back what UIKit took", "laid across after UIKit took another size")],
          ["- 0", "the page 1"])
    turn = _swift_member(chrome, "    private static func turnWhatTheWindowKept(")
    check("...which is forgotten once it has it",
          _in_order(turn, "let kept = furnitureToTurn(w, from: was, to: want)",
                    "w.frame = CGRect(origin: .zero, size: want)",
                    'w.layer.setValue(nil, forKey: "ios32SizeBeforeUIKits")'), True)
    check("...the view of the first controller put in is the root's, wherever it lies", said.get("two controllers"),
          '["the later"]')


_KEPT_TO_THE_GLASS_SWIFT = r"""// Written by tests/checks/launcher.py,
// check_what_a_window_kept_stays_where_it_was_on_the_glass: the turn of what a window
// kept, cut from ios32/GuestChrome.swift, on Mac Catalyst's UIKit. A window is a plain view.
import UIKit

typealias UIWindow = UIView
enum Ios32Runtime {
    nonisolated(unsafe) static var turnsItself = false, turned = true, orientation = 3
    static func guestTurnsItself() -> Bool { turnsItself }
    static func guestWasTurned() -> Bool { turned }
    static func guestInterfaceOrientation() -> Int { orientation }
    /// As the bridge keeps it, with the view's layer.
    @MainActor static func turnOfOurs(on v: UIView) -> Int { v.layer.value(forKey: "turn") as? Int ?? 0 }
    @MainActor static func setTurnOfOurs(_ quarter: Int, on v: UIView) { v.layer.setValue(quarter, forKey: "turn") }
}
@MainActor enum GuestTransition {
    private static let turnedFurniture = NSHashTable<UIView>.weakObjects()
    /// As of a game launched for LandscapeRight.
    static var artworkTurn: CGFloat { -.pi / 2 }
//@@CUT@@
    /// As turnWhatTheWindowKept turns it.
    static func turn(_ v: UIView) {
        turnedFurniture.add(v)
        v.transform = Landscape.quarters(furnitureTurn)
        v.center = CGPoint(x: v.superview!.bounds.midX, y: v.superview!.bounds.midY)
        Ios32Runtime.setTurnOfOurs(furnitureTurn, on: v)
    }
    static func keep(_ w: UIWindow) { keepFurnitureToTheGlass(w) }
}

@MainActor func run() {
    let w = UIView(), kept = UIView(), other = UIView()
    var said = false
    kept.bounds = CGRect(x: 0, y: 0, width: 320, height: 568)
    other.bounds = kept.bounds
    other.transform = CGAffineTransform(rotationAngle: .pi / 2)
    w.addSubview(kept)
    w.addSubview(other)
    /// The window across or upright, the guest told `orientation`, and how the one it kept lies.
    func asked(_ what: String, _ orientation: Int, across: Bool = true, first: Bool = false) {
        Ios32Runtime.orientation = orientation
        w.bounds = CGRect(x: 0, y: 0, width: across ? 568 : 320, height: across ? 320 : 568)
        if first { GuestTransition.turn(kept) }
        GuestTransition.keep(w)
        let t = kept.transform, c = kept.center
        print("\(what) | \(Int(t.a.rounded())) \(Int(t.b.rounded())) at \(Int(c.x)),\(Int(c.y))")
    }
    Ios32Runtime.turned = false
    asked("at the launch", 4, first: true)
    Ios32Runtime.turned = true
    asked("turned to 4", 4)
    asked("over to 3", 3)
    asked("back to 4", 4)
    asked("upright", 1, across: false)
    asked("across again, and not turned", 4)
    asked("across again", 4, first: true)
    Ios32Runtime.turnsItself = true
    asked("one that turns its own world", 3)
    Ios32Runtime.turnsItself = false
    // As the bridge makes it of a scale and a place 20 points below the
    // middle, which the guest gives it in the upright window.
    kept.transform = CGAffineTransform(scaleX: 2, y: 3).concatenating(Landscape.quarters(1))
    kept.center.x -= 20
    asked("with a transform of the guest's", 3)
    asked("...and upright", 1, across: false)
    print("as it was | \(kept.transform == CGAffineTransform(scaleX: 2, y: 3))")
    // Taken out by the app, which takes the turn off it, and put back: as it was, and turned by the
    // app itself to fill the upright window, which is level here.
    kept.transform = .identity
    asked("once more", 4, first: true)
    for level in [false, true, false] {
        kept.transform = .identity
        Ios32Runtime.setTurnOfOurs(0, on: kept)
        kept.center = level ? CGPoint(x: 284, y: 160) : CGPoint(x: 160, y: 284)
        kept.layer.setValue(level ? true : nil, forKey: "ios32TurnUndone")
        asked(level ? "put back level" : said ? "put back after that" : "put back", 4)
        said = true
    }
    print("another view of the window | \(Landscape(uikitsTurn: other.transform)?.rawValue ?? 0)")
}
MainActor.assumeIsolated { run() }
"""


@tier("mac")
def check_what_a_window_kept_stays_where_it_was_on_the_glass() -> None:
    """A view straight in the window beside the controller's has the turn of the landscape the app is in.

    Before iOS 8 the device turned a controller's view and left the rest of the
    window where it was on the glass. Here the window lies across and the rest has a
    quarter turn of its own, which it was given once: a game that puts its GL view
    beside its controller's and turns its own world was upside down in the other
    landscape, and on its side as it was upright again. Run, on Mac Catalyst's
    UIKit, against an iPhone 5's answers (fw.asked.gl and .any in tools/devprobe).
    """
    print("\nwhat a window kept stays where it was on the glass")
    chrome = read_source("ios32/GuestChrome.swift")
    cut = "\n".join(_swift_member(chrome, "    private static " + name) for name in (
        "var furnitureTurn: Int {", "func keepFurnitureToTheGlass(_ w: UIWindow) {",
        "func turnFurniture(_ v: UIView, to quarter: Int, in w: UIWindow) {"))
    error, said = _run_swift_on_catalyst(
        read_source("ios32/Landscape.swift") + _KEPT_TO_THE_GLASS_SWIFT.replace("//@@CUT@@", cut))
    check("the part builds and runs with Mac Catalyst's UIKit", error, "")
    right, left = "0 -1 at 284,160", "0 1 at 284,160"
    check("as the app is launched it has its artwork's turn", said.get("at the launch"), right)
    check("...and after that the one of the landscape it is turned to, each time",
          [said.get(k) for k in ("turned to 4", "over to 3", "back to 4", "across again")], [left, right, left, left])
    check("...and none in the upright window, where it is no more one of them",
          [said.get(k) for k in ("upright", "across again, and not turned")],
          ["1 0 at 160,284"] * 2)
    check("...in an app that turns its own world it is left to be", said.get("one that turns its own world"), left)
    check("...and a transform and a place of the app's go with it, and are all it has once it is upright",
          [said.get(k) for k in ("with a transform of the guest's", "...and upright", "as it was")],
          ["0 -2 at 304,160", "2 0 at 160,304", "true"])
    check("...and so is a view the window did not keep", said.get("another view of the window"), "3")
    check("one the app took out and put back as it was is turned again, and one it turned itself is no more one of them",
          [said.get(k) for k in ("put back", "put back level", "put back after that")],
          [left, "1 0 at 284,160", "1 0 at 160,284"])
    settle = _swift_member(chrome, "    static func settleGuestWindows(")
    check("asked as the windows settle, once they have their places",
          _in_order(settle, "place(", "keepFurnitureToTheGlass(w)", "Ios32Runtime.settleViewsLeftUpright(in: w)"), True)


@tier("anywhere")
def check_a_placed_guest_window_is_kept_out_of_the_scenes_resize() -> None:
    """A guest window is measured again by UIKit at every place it is put.

    UIKit marks a window whose frame is its scene's size when it enters the
    scene, and on -setFrame: and -setBounds:, and puts a marked window with a
    root back to the scene's rectangle whenever it works the scene's metrics
    out again -- a turn, a return from the background. A placement moves a
    window by its centre and its transform, which UIKit does not measure, so
    an iPad app's window that entered a 768x1024 scene at 768x1024 kept the
    mark: a half turn gave it the scene's frame under the 0.98 fit, the
    picture went over the status bar with a margin right and below, and
    turning back wrote the same frame again. Writing the bounds it has, after
    every placement, is a -setBounds: of the same size, which UIKit measures
    where the window now is. Both returns of place, through one defer, and
    the push's last loop; never the overlay; IOS32_SCENE_SIZED_WINDOWS=1 is
    the old way; one line a window. What UIKit does with it is
    check_uikit_resizes_a_rooted_scene_sized_window's to show.
    """
    print("\na placed guest window is kept out of the scene's resize")
    src = read_source("ios32/GuestChrome.swift")
    place = _swift_member(src, "    private static func place(_ w: UIWindow, resizing: Bool) {")
    defer = place[place.index("        defer {"):]
    defer = defer[:defer.index("\n        }\n")]
    code = re.sub(r"//[^\n]*", "", place)
    check("place writes the bounds back on the way out by either return, through a defer before both",
          ("keepOutOfTheScenesResize(w)" in defer,
           _in_order(place, "let want = guestScreen(for: w)", "        defer {", "return }",
                     "layout(w, resizing: resizing)"),
           place.count("keepOutOfTheScenesResize(w)"), re.findall(r"\breturn\b[^\n]*", code)),
          (True, True, 1, ["return }"]))
    push = _swift_member(src, "    static func push(from icon: CGRect?, completion: @escaping () -> Void) {")
    done = push[push.index("        func arrive() {"):push.index("        if Ios32Runtime.isStandalone()")]
    check("...and so does the push's last placement, for every window it slid in",
          "            for w in windows {\n                layout(w); w.transform = resting(w); w.alpha = 1\n"
          "                keepOutOfTheScenesResize(w)\n            }\n" in done, True)
    helper = _swift_member(src, "    private static func keepOutOfTheScenesResize(_ w: UIWindow) {")
    check("the helper writes the bounds the window has, to every window but the overlay, unless the switch says",
          ("guard placedWindowsLeaveTheScenesSize, w !== GuestChromeWindow.shared.window else { return }"
           in helper,
           "let bounds = w.bounds" in helper,
           helper.rstrip().endswith("w.bounds = bounds\n    }"),
           'environment["IOS32_SCENE_SIZED_WINDOWS"] != "1"' in src),
          (True, True, True, True))
    check("...and says so once a window, for one it takes off the scene's size",
          ("nearly(bounds.size, scene.windowSize)" in helper,
           "!nearly(w.frame.size, scene.windowSize)" in helper,
           'w.layer.value(forKey: "ios32SceneSizeSaid") == nil' in helper,
           _in_order(helper, 'w.layer.setValue(true, forKey: "ios32SceneSizeSaid")',
                     "is kept out of UIKit's resize to its"),
           src.count("keepOutOfTheScenesResize(w)")),
          (True, True, True, True, 2))
    debugging = " ".join(read_source("docs/debugging.md").split())
    uikit = " ".join(read_source("docs/uikit.md").split())
    check("the switch and the line are in the debugging notes, the rule in the UIKit notes",
          ("`IOS32_SCENE_SIZED_WINDOWS=1`" in debugging,
           "is kept out of UIKit's resize to its scene" in debugging,
           "_sceneBoundsDidChange" in uikit and "w.bounds = w.bounds" in uikit),
          (True, True, True))


_SCENE_SIZED_DRIVER = r"""// Written by tests/checks/launcher.py, check_uikit_resizes_a_rooted_scene_sized_window:
// a guest's windows as the bridge and the launcher make them, in a scene of
// Mac Catalyst's UIKit, and what UIKit does to each when it works the scene's
// metrics out again. The launcher's own write-back is cut from
// ios32/GuestChrome.swift below, with the measure of a scene it uses.
import UIKit

func say(_ line: String) {
    print(line)
    fflush(stdout)
}

@MainActor final class GuestChromeWindow {
    static let shared = GuestChromeWindow()
    var window: UIWindow?
}

//@@SCENE@@

@MainActor enum GuestTransition {
//@@CUT@@
    static func keep(_ w: UIWindow) { keepOutOfTheScenesResize(w) }
}

var layouts = 0
final class CountingView: UIView {
    override func layoutSubviews() {
        layouts += 1
        super.layoutSubviews()
    }
}
final class CountingController: UIViewController {
    override func loadView() { view = CountingView(frame: .zero) }
}

@objc(ProbeSceneDelegate) final class ProbeSceneDelegate: UIResponder, UIWindowSceneDelegate {
    var window: UIWindow?
    var probes: [(String, UIWindow, CGRect)] = []

    func scene(_ scene: UIScene, willConnectTo session: UISceneSession,
               options: UIScene.ConnectionOptions) {
        guard let ws = scene as? UIWindowScene else { return }
        // The launcher's own window, first in the scene as it is there.
        let root = UIWindow(windowScene: ws)
        root.rootViewController = UIViewController()
        root.makeKeyAndVisible()
        window = root
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { self.begin(ws) }
    }

    /// A guest's window: -initWithFrame: from the screen it was told, then
    /// the host's scene, as adoptWindowOnScreen hands it one; placed as
    /// GuestTransition.layout and place place it, by a centre and the fit.
    func make(_ name: String, _ size: CGSize, rooted: Bool, in ws: UIWindowScene, keep: Bool) {
        let w = UIWindow(frame: CGRect(origin: .zero, size: size))
        w.windowScene = ws
        if rooted { w.rootViewController = CountingController() }
        w.isHidden = false
        let s = ws.windowSize
        w.transform = .identity
        w.center = CGPoint(x: s.width / 2, y: s.height / 2 + 10)
        w.transform = CGAffineTransform(scaleX: 0.98, y: 0.98)
        w.layoutIfNeeded()
        if keep {
            let before = layouts
            GuestTransition.keep(w)
            GuestTransition.keep(w)
            w.layoutIfNeeded()
            say("\(name) layouts: \(layouts - before)")
        }
        probes.append((name, w, w.frame))
    }

    func report(_ when: String, _ ws: UIWindowScene) {
        let s = ws.windowSize
        for (name, w, placed) in probes {
            let f = w.frame
            let scene = abs(f.minX) < 0.5 && abs(f.minY) < 0.5 && abs(f.width - s.width) < 0.5
                && abs(f.height - s.height) < 0.5
            let still = abs(f.minX - placed.minX) < 0.5 && abs(f.minY - placed.minY) < 0.5
                && abs(f.width - placed.width) < 0.5 && abs(f.height - placed.height) < 0.5
            say("\(when) \(name): \(scene ? "the scene's rectangle" : still ? "where it was put" : "elsewhere")")
        }
    }

    func begin(_ ws: UIWindowScene) {
        let s = ws.windowSize
        say("scene: \(s.width > 300 && s.height > 300 ? "measured" : "too small")")
        make("rooted", s, rooted: true, in: ws, keep: false)
        make("rootless", s, rooted: false, in: ws, keep: false)
        make("smaller", CGSize(width: s.width - 40, height: s.height - 40), rooted: true, in: ws, keep: false)
        make("kept", s, rooted: true, in: ws, keep: true)
        // The recomputation a turn and a return from the background make,
        // asked by name and with no change of size.
        let sel = NSSelectorFromString("_computeMetrics:")
        guard ws.responds(to: sel) else {
            say("no _computeMetrics:")
            exit(0)
        }
        typealias Compute = @convention(c) (AnyObject, Selector, Bool) -> Void
        let compute = unsafeBitCast(ws.method(for: sel), to: Compute.self)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            compute(ws, sel, false)
            for (_, w, _) in self.probes { w.layoutIfNeeded() }
            self.report("recomputed", ws)
            exit(0)
        }
    }
}

@objc(ProbeAppDelegate) final class ProbeAppDelegate: UIResponder, UIApplicationDelegate {
    func application(_ application: UIApplication,
                     configurationForConnecting session: UISceneSession,
                     options: UIScene.ConnectionOptions) -> UISceneConfiguration {
        let c = UISceneConfiguration(name: "Default", sessionRole: session.role)
        c.delegateClass = ProbeSceneDelegate.self
        return c
    }
}

// Never left running, whatever happens -- even where no scene ever connects:
// armed before UIApplicationMain, and the main queue is served from its run
// loop.
DispatchQueue.main.asyncAfter(deadline: .now() + 60) { exit(3) }
UIApplicationMain(CommandLine.argc, CommandLine.unsafeArgv, nil, NSStringFromClass(ProbeAppDelegate.self))
"""


def _scene_sized_probe() -> tuple[str, dict[str, list[str]]]:
    """What Mac Catalyst's UIKit does to a guest's windows, with the launcher's write-back as written.

    Builds _SCENE_SIZED_DRIVER, with the write-back and the scene's measure
    cut from ios32/GuestChrome.swift, into an app with a scene of its own,
    and opens it twice without bringing it forward: as it is, and with
    IOS32_SCENE_SIZED_WINDOWS=1. Returns (why it could not be asked, empty
    when it was; what each run printed, stdout and stderr together).
    """
    src = read_source("ios32/GuestChrome.swift")
    try:
        scene = src[src.index("extension UIWindowScene {"):]
        scene = scene[:scene.index("\n}\n") + 3]
        cut = src[src.index("    static let placedWindowsLeaveTheScenesSize ="):]
        cut = cut[:cut.index("\n    }\n", cut.index("private static func keepOutOfTheScenesResize")) + 7]
        cut += _swift_member(src, "    nonisolated private static func nearly(_ a: CGSize, _ b: CGSize) -> Bool {")
    except ValueError:
        return "the write-back is not where the cut looks for it", {}
    sdk = subprocess.run(["xcrun", "--sdk", "macosx", "--show-sdk-path"],
                         capture_output=True, text=True).stdout.strip()
    frameworks = f"{sdk}/System/iOSSupport/System/Library/Frameworks"
    out: dict[str, list[str]] = {}
    with tempfile.TemporaryDirectory() as tmp:
        main = Path(tmp) / "main.swift"
        main.write_text(_SCENE_SIZED_DRIVER.replace("//@@SCENE@@", scene).replace("//@@CUT@@", cut))
        app = Path(tmp) / "SceneSizedProbe.app"
        (app / "Contents/MacOS").mkdir(parents=True)
        exe = app / "Contents/MacOS/SceneSizedProbe"
        try:
            built = subprocess.run(
                ["xcrun", "--sdk", "macosx", "swiftc", "-target", f"{platform.machine()}-apple-ios17.0-macabi",
                 "-sdk", sdk, "-Fsystem", frameworks, "-module-cache-path", str(Path(tmp) / "modules"),
                 str(main), "-o", str(exe)], capture_output=True, text=True, timeout=600)
        except subprocess.TimeoutExpired:
            return "the probe took more than ten minutes to build", {}
        if built.returncode != 0:
            return "the probe does not build: " + built.stderr.strip()[-3000:], {}
        with open(app / "Contents/Info.plist", "wb") as f:
            plistlib.dump({
                "CFBundleExecutable": "SceneSizedProbe",
                "CFBundleIdentifier": "test.ios32.scene-sized-probe",
                "CFBundleName": "SceneSizedProbe",
                "CFBundlePackageType": "APPL",
                "CFBundleShortVersionString": "1.0",
                "CFBundleVersion": "1",
                "UIDeviceFamily": [2],
                "UIApplicationSceneManifest": {"UIApplicationSupportsMultipleScenes": False},
            }, f)
        subprocess.run(["codesign", "-s", "-", "--force", str(app)], capture_output=True, text=True)
        for name, env in (("as written", []), ("with the switch", ["--env", "IOS32_SCENE_SIZED_WINDOWS=1"])):
            said, err = Path(tmp) / f"{len(out)}.out", Path(tmp) / f"{len(out)}.err"
            try:
                ran = subprocess.run(["open", "-g", "-j", "-W", "-n", "--stdout", str(said), "--stderr", str(err),
                                      *env, str(app)], capture_output=True, text=True, timeout=120)
            except subprocess.TimeoutExpired:
                return f"the probe did not finish in two minutes ({name})", out
            text = (said.read_text() if said.exists() else "") + (err.read_text() if err.exists() else "")
            if ran.returncode != 0 and not text:
                return ("there is no window server to open an app in here (open says: "
                        + (ran.stderr.strip() or f"exit {ran.returncode}") + ")"), out
            out[name] = text.splitlines()
    return "", out


@tier("mac")
def check_uikit_resizes_a_rooted_scene_sized_window() -> None:
    """UIKit's rule, and the write-back, run against Mac Catalyst's UIKit.

    A window made the size of its scene, given a root, then placed as the
    launcher places a guest's -- a centre and a 0.98 fit -- is put back to
    the scene's rectangle when the scene's metrics are worked out again
    (-[UIWindowScene _computeMetrics:], asked by name, with no change of
    size): that is UIKit's rule, and this says so if a later UIKit drops it.
    One with no root is left alone, and so is one smaller than its scene.
    The same window put through the launcher's keepOutOfTheScenesResize,
    cut from ios32/GuestChrome.swift as it stands, stays where it was put,
    the write lays its root's view out no times, and its line is said once
    for two writes; with IOS32_SCENE_SIZED_WINDOWS=1 it is put back like the
    first. Skipped, with the reason, where no app can be opened (no window
    server).
    """
    print("\nUIKit resizes a rooted window the scene's size, and the write-back keeps it out")
    why, runs = _scene_sized_probe()
    if why.startswith("there is no window server"):
        print(f"  ({why}: UIKit is not asked)")
        return
    check("the probe builds and runs", why, "")
    if why:
        return
    written = runs.get("as written", [])
    switched = runs.get("with the switch", [])
    check("UIKit puts a placed, rooted window of the scene's size back to the scene's rectangle; "
          "not a rootless one, nor a smaller one",
          [line for line in written if line.startswith(("scene:", "recomputed rooted", "recomputed rootless",
                                                        "recomputed smaller"))],
          ["scene: measured", "recomputed rooted: the scene's rectangle", "recomputed rootless: where it was put",
           "recomputed smaller: where it was put"])
    check("...and one the launcher wrote the bounds of stays where it was put, laid out no times by the write, "
          "said once",
          ([line for line in written if line.startswith(("kept layouts", "recomputed kept"))],
           sum("is kept out of UIKit's resize to its scene" in line for line in written)),
          (["kept layouts: 0", "recomputed kept: where it was put"], 1))
    check("...while with IOS32_SCENE_SIZED_WINDOWS=1 it is put back like the others, and nothing is said",
          ([line for line in switched if line.startswith("recomputed kept")],
           sum("is kept out of UIKit's resize to its scene" in line for line in switched)),
          (["recomputed kept: the scene's rectangle"], 0))


@tier("anywhere")
def check_the_follower_places_a_resized_guest_window_again() -> None:
    """The follower places the guest's windows again after a turn, a new safe area, or a window resized under it.

    A half turn of a tablet changes no size, which is all the follower
    watched, and it is what has UIKit put a window it counts as the scene's
    size back to the scene's rectangle. So the follower watches the scene's
    orientation too, the safe area the room is measured from, and the guest
    windows a placement gave the guest's screen: one with a transform of
    ours whose bounds are now another screen's size is said and placed
    again, four times a session at most. The three only once the guest has
    stopped starting, since a settle resizes. The turn and the resized
    window are the write-back's guard and go with it under
    IOS32_SCENE_SIZED_WINDOWS=1, which is then the whole of the old way of
    the window; the safe area is the status bar's and goes with that under
    IOS32_HOST_STATUS_BAR=shown. And the safe area is never a guest
    window's, though one can be the scene's size.
    """
    print("\nthe follower places a resized guest window again")
    src = read_source("ios32/GuestChrome.swift")
    tick = _swift_member(src, "    private func place(_ w: UIWindow) {")
    check("each tick asks the four watches, and settles once for any of them; three only past the start, the "
          "turn and the resized window not under IOS32_SCENE_SIZED_WINDOWS=1, the safe area not under "
          "IOS32_HOST_STATUS_BAR=shown",
          ("let resized = watchTheScreen(w)" in tick, "let turned = watchTheTurn(w)" in tick,
           "let moved = watchTheSafeArea(w)" in tick,
           "let past = !GuestTransition.guestIsStarting\n"
           "        let guards = past && GuestTransition.placedWindowsLeaveTheScenesSize\n"
           "        let undone = guards && GuestTransition.aPlacedWindowWasResized()" in tick,
           "if resized || (guards && turned) || (past && !GuestTransition.hostBarKept && moved) || undone ||\n"
           "            shifted != nil {\n"
           "            GuestTransition.settleGuestWindows()\n        }" in tick,
           tick.count("settleGuestWindows()"),
           "static let placedWindowsLeaveTheScenesSize =\n"
           '        ProcessInfo.processInfo.environment["IOS32_SCENE_SIZED_WINDOWS"] != "1"' in src),
          (True, True, True, True, True, 1, True))
    turn = _swift_member(src, "    private func watchTheTurn(_ w: UIWindow) -> Bool {")
    check("a turn is the scene's orientation changing, the first tick only noting it",
          ("let now = scene.interfaceOrientation" in turn, "defer { orientation = now }" in turn,
           "guard orientation != .unknown, now != .unknown, now != orientation else { return false }" in turn,
           "the scene turned to orientation %ld under a running app" in turn),
          (True, True, True, True))
    safe = _swift_member(src, "    private func watchTheSafeArea(_ w: UIWindow) -> Bool {")
    check("...and the safe area changing, said as the brief has it",
          ("guard let now = GuestTransition.hostSafeAreaInsets(w) else { return false }" in safe,
           "guard let was = insets, was != now else { return false }" in safe,
           '"ios32: the safe area became %.0f/%.0f/%.0f/%.0f under a running app"' in safe),
          (True, True, True))
    resized = _swift_member(src, "    static func aPlacedWindowWasResized() -> Bool {")
    place = _swift_member(src, "    private static func place(_ w: UIWindow, resizing: Bool) {")
    check("a window resized under us is one a resizing placement gave the guest's screen, transformed, now "
          "another screen's size, and is said and placed again four times at most",
          ('where !w.transform.isIdentity && w.layer.value(forKey: "ios32GivenTheScreen") != nil' in resized,
           "guard !nearly(size, want), isScreenSized(size) else { continue }" in resized,
           "guard times < 4 else { continue }" in resized,
           "a guest window was resized to %@ (frame %@) under a running app; placing it" in resized,
           "if resizing, want.width > 0, want.height > 0, nearly(w.bounds.size, want) {\n"
           '                w.layer.setValue(true, forKey: "ios32GivenTheScreen")' in place),
          (True, True, True, True, True))
    model = read_source("ios32/LauncherModel.swift")
    check("...the start being LauncherModel.starting, handed over as it changes",
          ("private(set) var starting = false {\n        didSet { GuestTransition.guestIsStarting = starting }"
           in model, "static var guestIsStarting = false" in src), (True, True))
    hosts = src[src.index("    private static func hostInsets(in scene: UIWindowScene)"):]
    hosts = hosts[:hosts.index("\n    }\n")]
    check("the safe area is the launcher's window's and never a guest's, which is compared by identity",
          ("let guests = Ios32Runtime.guestWindows()" in hosts,
           "!candidate.isHidden && candidate.bounds.size == screen\n"
           "                && !guests.contains(where: { $0 === candidate })" in hosts,
           "guard let host = hostInsets(w) else { return nil }"
           in _swift_member(src, "    private static func safeArea(_ w: UIWindow) -> CGRect? {")),
          (True, True, True))
    debugging = " ".join(read_source("docs/debugging.md").split())
    check("...and the three lines are in the debugging notes, with what each switch turns off",
          ("the scene turned to orientation" in debugging,
           "a guest window was resized to" in debugging,
           "the safe area became" in debugging,
           "places nothing again on a turn or for a resized window" in debugging,
           "The safe-area watch is the status bar's" in debugging), (True, True, True, True, True))


@tier("mac")
def check_a_window_with_a_turned_panel_stays_upright() -> None:
    """Which windows of a guest handed the landscape screen are kept upright and turned whole.

    On iPhone OS 3 UIScreen was 320x480 however the phone was held and UIKit
    turned a controller's view and nothing else. A social SDK puts its notice
    up in a window of its own made with -init, frames it as UIScreen's
    bounds, and turns its 300x150 panel [0,1,-1,0] for LandscapeRight at the
    right edge of that upright window -- the top of the picture, for the hand
    that held the phone. A game built for 3.0 is handed the landscape screen
    here, and only a guest that turns itself had its windows turned, so the
    window stood upright with the panel on its side at the edge of the
    picture, and the follower then made it 480x320, which moved nothing.

    Now such a window -- no root and no controller's view in it, framed as
    the upright screen, a view straight in it turned for the orientation the
    guest is told and neither the window's size nor its transpose -- is kept
    upright and given the launcher's quarter turn. Which windows is one
    function in the core, asked through **m32run --upright-window**;
    IOS32_UPRIGHT_WINDOWS=0 keeps none, as before.
    """
    print("\na window with a turned panel stays upright")
    quarter = "-4.3711388286737929e-08,1,-1,-4.3711388286737929e-08"
    upright = [
        # The SDK's own: a game built for 3.0 handed 480x320, the window framed
        # 320x480, the panel 300x150 turned for LandscapeRight; and the turn as
        # a float quarter gives it.
        "3.0/480x320/320x480@3/0,1,-1,0/300x150",
        f"3.0/480x320/320x480@3/{quarter}/300x150",
        # LandscapeLeft, with the other quarter.
        "3.0/480x320/320x480@4/0,-1,1,0/300x150",
        # A bundle that names no SDK, older than the key; the 4-inch phone and
        # the iPad, each the upright screen it is told; a window that has been
        # through a turn and back; a panel already the other way round.
        "0/480x320/320x480@3/0,1,-1,0/300x150",
        "6.1/568x320/320x568@3/0,1,-1,0/300x150",
        "4.3/1024x768/768x1024@4/0,-1,1,0/540x300",
        "3.0/480x320/319.99999999999994x479.99999999999994@3/0,1,-1,0/300x150",
        "3.0/480x320/320x480@3/0,1,-1,0/150x300",
    ]
    laid = [
        # The wrong sign for the orientation told, either way.
        "3.0/480x320/320x480@3/0,-1,1,0/300x150",
        "3.0/480x320/320x480@4/0,1,-1,0/300x150",
        # A window with a controller in it.
        "3.0/480x320/320x480@3/0,1,-1,0/300x150/controlled",
        # A view the window's size, or its transpose: the content of a screen,
        # which undoEraTurns and unturnWindowOverlay answer for.
        "3.0/480x320/320x480@3/0,1,-1,0/320x480",
        "3.0/480x320/320x480@3/0,1,-1,0/480x320",
        # No turn, a half turn, a scaled turn, a slant.
        "3.0/480x320/320x480@3/1,0,0,1/300x150",
        "3.0/480x320/320x480@3/-1,0,0,-1/300x150",
        "3.0/480x320/320x480@3/0,2,-2,0/300x150",
        "3.0/480x320/320x480@3/0.7071,0.7071,-0.7071,0.7071/300x150",
        # A guest linked on iOS 8 or later.
        "8.0/480x320/320x480@3/0,1,-1,0/300x150",
        "9.1/568x320/320x568@3/0,1,-1,0/300x150",
        # A window laid the long side across, and one of a size of its own.
        "3.0/480x320/480x320@3/0,1,-1,0/300x150",
        "3.0/480x320/150x300@3/0,1,-1,0/300x150",
        # The upright screen, which a guest that turns itself is given.
        "3.0/320x480/320x480@3/0,1,-1,0/300x150",
        # Told portrait.
        "3.0/480x320/320x480@1/0,1,-1,0/300x150",
    ]

    def asked(rows: list[str], **env: str) -> list[str | None]:
        base = {k: v for k, v in os.environ.items() if k != "IOS32_UPRIGHT_WINDOWS"}
        r = subprocess.run([str(M32RUN), "--upright-window", *rows],
                           capture_output=True, text=True, timeout=30, env={**base, **env})
        got = {line.split("\t")[0]: line.split("\t")[1]
               for line in r.stdout.strip().splitlines() if "\t" in line}
        return [got.get(row) for row in rows]

    check("a rootless window framed as the upright screen, a panel in it turned for the orientation told: upright",
          asked(upright), ["upright"] * len(upright))
    check("...and no other sign, window, view, SDK or screen",
          asked(laid), ["laid"] * len(laid))
    check("IOS32_UPRIGHT_WINDOWS=0: every window is laid as before",
          asked(upright, IOS32_UPRIGHT_WINDOWS="0"), ["laid"] * len(upright))
    debugging = " ".join(read_source("docs/debugging.md").split())
    check("...and the switch and its line are in docs/debugging.md, the rule in docs/uikit.md",
          ("`IOS32_UPRIGHT_WINDOWS=0`" in debugging,
           "the window is kept upright and turned as a whole" in debugging,
           "m32run --upright-window" in " ".join(read_source("docs/uikit.md").split())),
          (True, True, True))

    # Where it is asked, read, because the bridge's half is UIKit's and the
    # launcher is Swift.
    chrome = read_source("core/src/bridge/objc_bridge/run_loop_chrome.mm")
    ask = chrome[chrome.index("bool reconsiderUprightWindow(void* window) {"):]
    ask = ask[:ask.index("\n}\n")]
    check("the core asks it of each view straight in the window, with the surface, the SDK and the orientation",
          ("aWindowStaysUpright(sdk, sw, sh, controlled, around.width, around.height," in ask,
           "const char* told = screenOverride();" in ask,
           "const double sdk = guestLinkedSdkTold();" in ask,
           "const int orientation = hostInterfaceOrientation();" in ask,
           "bool controlled = w.rootViewController != nil;" in ask,
           "[v.nextResponder isKindOfClass:[UIViewController class]]" in ask,
           '@"ios32UprightWindow"' in ask),
          (True, True, True, True, True, True, True))
    sends = {name: read_source(f"core/src/bridge/objc_bridge/{name}.mm")
             for name in ("msgsend_body_3", "msgsend_body_5", "msgsend_body_6")}
    check("...again as the guest turns a view straight in one of its windows, frames one or adds a view to one",
          tuple(text.count("Ios32AWindowMayStandUpright(") for text in sends.values()), (1, 1, 1))
    src = read_source("ios32/GuestChrome.swift")
    fit = _swift_member(src, "    private static func launchersFit(_ w: UIWindow) -> CGAffineTransform {")
    fitted = src[src.index("    private static func fitted(_ w: UIWindow, have: CGSize? = nil,"):]
    fitted = fitted[:fitted.index("\n    }\n")]
    check("the launcher reads the answer from the layer: the quarter turn, the sides swapped, the upright screen",
          ('(w.layer.value(forKey: "ios32UprightWindow") as? Bool) == true' in src,
           "guard Ios32Runtime.guestTurnsItself() || staysUpright(w) else { return scale }" in fit,
           "let turned = turning ?? (Ios32Runtime.guestTurnsItself() || staysUpright(w))" in fitted,
           "return staysUpright(w) || isUnderAPage(w) ? CGSize(width: want.height, height: want.width) : want" in src,
           # One more since a settle's choice of windows asks it too (settlePlaces).
           src.count("guestScreen(for: w)")),
          (True, True, True, True, 5))
    settle = _swift_member(src, "    static func settleGuestWindows() {")
    check("...asked again at every fit and settle, and placed at once when the guest changes it",
          ("reconsiderUprightWindows()" in _swift_member(src, "    static func fitNewWindows(mayResize: Bool) {"),
           _in_order(settle, "Ios32Runtime.reconsiderGuestRotation(",
                     "_ = Ios32Runtime.reconsiderUprightWindows()", "place(w, resizing: true)"),
           "GuestTransition.placeAgain(w)" in read_source("ios32/LauncherModel.swift"),
           "setGuestUprightWindowHook(onGuestUprightWindow);"
           in read_source("core/host/guest_runtime/runtime_launch.mm")),
          (True, True, True, True))


_UPRIGHT_DRIVER = r"""// Written by tests/checks/launcher.py, check_a_window_kept_upright_is_turned_whole:
// a guest's window as a social SDK of iPhone OS 3 makes its notice's, placed
// in a scene of Mac Catalyst's UIKit by the launcher's own placement, cut
// from ios32/GuestChrome.swift below, for a guest handed 480x320 and told
// LandscapeRight -- once with the core's answer that it is kept upright on
// its layer, and once without.
import UIKit

func say(_ line: String) {
    print(line)
    fflush(stdout)
}

@MainActor final class GuestChromeWindow {
    static let shared = GuestChromeWindow()
    var window: UIWindow?
}

// What the placement asks the runtime, answered as the run that had the
// notice on its side: the landscape screen, a guest that does not turn
// itself, told LandscapeRight. The core's answer about which windows are
// kept upright is put on each window's layer below, where the core keeps it.
@MainActor enum Ios32Runtime {
    static var windows: [UIWindow] = []
    static func guestScreenSize() -> CGSize { CGSize(width: 480, height: 320) }
    static func guestSaysUprightOverItsLandscape() -> Bool { false }
    static func guestTurnsItself() -> Bool { false }
    static func guestInterfaceOrientation() -> Int { 3 }
    static func guestWindows() -> [UIWindow] { windows }
    static func reconsiderUprightWindows() -> Bool { false }
    static func guestWindowsLieUpright() -> Bool { false }
    // The rest of what the turns ask (ios32/Landscape.swift is built in):
    // the host turned for LandscapeRight, the plist's too, nothing said.
    static func runningApp() -> AnyObject? { nil }
    static func orientations(for app: AnyObject?) -> UIInterfaceOrientationMask { .landscapeRight }
    static func launchOrientation(for app: AnyObject?) -> Int { 3 }
    static func guestStatedOrientation() -> UIInterfaceOrientationMask { [] }
    static func guestWasTurned() -> Bool { false }
    static func turnOfOurs(on v: UIView) -> Int { 0 }
    static func setTurnOfOurs(_ quarter: Int, on v: UIView) {}
}

//@@SCENE@@

@MainActor enum GuestTransition {
//@@CUT@@
    // What the cut asks of the rest of the launcher: the picture fitted to
    // the whole scene, and a resize that is only a resize.
    static func room(_ w: UIWindow) -> CGRect {
        CGRect(origin: .zero, size: w.windowScene?.windowSize ?? .zero)
    }
    static func stage(_ w: UIWindow) -> CGRect { room(w) }
    static func screenSize(_ w: UIWindow) -> CGSize { w.windowScene?.windowSize ?? .zero }
    static func turnWhatTheWindowKept(_ w: UIWindow, resizingTo want: CGSize) {
        w.frame = CGRect(origin: .zero, size: want)
    }
    static func put(_ w: UIWindow, resizing: Bool) { place(w, resizing: resizing) }
    static func undoEraTurns() {}
}

func near(_ a: CGFloat, _ b: CGFloat) -> Bool { abs(a - b) < 0.5 }

@objc(ProbeSceneDelegate) final class ProbeSceneDelegate: UIResponder, UIWindowSceneDelegate {
    var window: UIWindow?

    func scene(_ scene: UIScene, willConnectTo session: UISceneSession,
               options: UIScene.ConnectionOptions) {
        guard let ws = scene as? UIWindowScene else { return }
        let root = UIWindow(windowScene: ws)
        root.rootViewController = UIViewController()
        root.makeKeyAndVisible()
        window = root
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { self.begin(ws) }
    }

    /// The notice's window: -init, given the 480x320 it is told and placed
    /// as it is shown, then framed as UIScreen's upright bounds and a 300x150
    /// panel turned for LandscapeRight at the upright window's right edge,
    /// with a button and a text field in it. `kept` is the core's answer.
    func probe(_ name: String, kept: Bool, in ws: UIWindowScene) -> CGRect {
        let w = UIWindow(frame: CGRect(x: 0, y: 0, width: 480, height: 320))
        w.windowScene = ws
        w.isHidden = false
        Ios32Runtime.windows = [w]
        GuestTransition.put(w, resizing: true)
        // The guest's -setFrame:, which the bridge makes the bounds under the
        // launcher's transform; then its panel.
        w.bounds = CGRect(x: 0, y: 0, width: 320, height: 480)
        let panel = UIView(frame: CGRect(x: 0, y: 0, width: 300, height: 150))
        w.addSubview(panel)
        panel.transform = CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: 0, ty: 0)
        panel.center = CGPoint(x: 245, y: 240)
        let button = UIButton(type: .custom)
        button.frame = CGRect(x: 20, y: 100, width: 80, height: 40)
        panel.addSubview(button)
        let field = UITextField(frame: CGRect(x: 120, y: 20, width: 160, height: 30))
        panel.addSubview(field)
        if kept { w.layer.setValue(true, forKey: "ios32UprightWindow") }
        // The launcher told the answer changed; then the follower's tick and
        // a settle, as they come.
        GuestTransition.placeAgain(w)
        w.layoutIfNeeded()
        let again = GuestTransition.aPlacedWindowWasResized()
        say("\(name) follow-up: \(again ? "places it again" : "leaves it")")
        GuestTransition.put(w, resizing: true)
        w.layoutIfNeeded()

        let b = w.bounds.size, t = w.transform
        let k = (t.a * t.a + t.b * t.b).squareRoot()
        let turn = k > 0 ? [t.a, t.b, t.c, t.d].map { Int(($0 / k).rounded()) } : []
        say("\(name) bounds: \(Int(b.width.rounded()))x\(Int(b.height.rounded()))")
        say("\(name) turn: \(turn)")
        // Where the panel is on the scene, against the picture the window
        // covers there.
        let picture = w.frame
        let seen = w.convert(panel.frame, to: ws.coordinateSpace)
        let wide = seen.width > seen.height
        let top = near(seen.minY, picture.minY) && near(seen.midX, picture.midX)
        say("\(name) panel: \(wide ? "wide" : "tall"), \(top ? "at the top centre" : "elsewhere")")
        // Where the button is when the panel is upright at the top centre --
        // its own place in the panel, at the window's scale -- pressed there.
        let at = CGPoint(x: seen.minX + 60 * k, y: seen.minY + 120 * k)
        let hit = w.hitTest(w.convert(at, from: ws.coordinateSpace), with: nil)
        say("\(name) press: \(hit === button || hit?.isDescendant(of: button) == true ? "the button" : "missed")")
        w.makeKey()
        let first = field.becomeFirstResponder()
        field.insertText("abc")
        say("\(name) field: \(first && field.text == "abc" ? "takes the text" : "does not")")
        field.resignFirstResponder()
        w.isHidden = true
        return picture
    }

    func begin(_ ws: UIWindowScene) {
        let s = ws.windowSize
        say("scene: \(s.width > 300 && s.height > 300 ? "measured" : "too small")")
        let kept = probe("kept", kept: true, in: ws)
        let laid = probe("laid", kept: false, in: ws)
        // The picture a window of the guest's 480x320 is fitted to, which the
        // window kept upright covers turned.
        let same = near(kept.minX, laid.minX) && near(kept.minY, laid.minY)
            && near(kept.width, laid.width) && near(kept.height, laid.height)
        say("picture: \(same ? "the same for both" : "not the same")")
        exit(0)
    }
}

@objc(ProbeAppDelegate) final class ProbeAppDelegate: UIResponder, UIApplicationDelegate {
    func application(_ application: UIApplication,
                     configurationForConnecting session: UISceneSession,
                     options: UIScene.ConnectionOptions) -> UISceneConfiguration {
        let c = UISceneConfiguration(name: "Default", sessionRole: session.role)
        c.delegateClass = ProbeSceneDelegate.self
        return c
    }
}

// Never left running, whatever happens -- even where no scene ever connects.
DispatchQueue.main.asyncAfter(deadline: .now() + 60) { exit(3) }
UIApplicationMain(CommandLine.argc, CommandLine.unsafeArgv, nil, NSStringFromClass(ProbeAppDelegate.self))
"""


def _upright_probe(driver: str = _UPRIGHT_DRIVER, name: str = "UprightProbe",
                   env: list[str] | None = None) -> tuple[str, list[str]]:
    """What the launcher's placement does with a guest's window, in Mac Catalyst's UIKit.

    Builds `driver` (_UPRIGHT_DRIVER unless another is given) with the
    placement cut from ios32/GuestChrome.swift -- place to fitted, the
    layout, and the measure of a scene -- and ios32/Landscape.swift into an
    app called `name` with a scene of its own, and opens it once without
    bringing it forward, with `env` (--env K=V pairs for open) if given.
    Returns (why it could not be asked, empty when it was; what it printed,
    stdout and stderr together).
    """
    src = read_source("ios32/GuestChrome.swift")
    try:
        scene = src[src.index("extension UIWindowScene {"):]
        scene = scene[:scene.index("\n}\n") + 3]
        cut = src[src.index("    private static func place(_ w: UIWindow, resizing: Bool) {"):
                  src.index("    /// The shape a guest's picture is fitted to.")]
        cut += _swift_member(src, "    private static func layout(_ w: UIWindow, resizing: Bool = true) {")
        cut += "\n" + _swift_member(src, "    private static func screensCorner(in w: UIWindow) -> CGPoint? {")
    except ValueError:
        return "the placement is not where the cut looks for it", []
    sdk = subprocess.run(["xcrun", "--sdk", "macosx", "--show-sdk-path"],
                         capture_output=True, text=True).stdout.strip()
    frameworks = f"{sdk}/System/iOSSupport/System/Library/Frameworks"
    with tempfile.TemporaryDirectory() as tmp:
        main = Path(tmp) / "main.swift"
        main.write_text(driver.replace("//@@SCENE@@", scene).replace("//@@CUT@@", cut))
        app = Path(tmp) / f"{name}.app"
        (app / "Contents/MacOS").mkdir(parents=True)
        exe = app / f"Contents/MacOS/{name}"
        try:
            built = subprocess.run(
                ["xcrun", "--sdk", "macosx", "swiftc", "-target", f"{platform.machine()}-apple-ios17.0-macabi",
                 "-sdk", sdk, "-Fsystem", frameworks, "-module-cache-path", str(Path(tmp) / "modules"),
                 str(main), str(ROOT / "ios32/Landscape.swift"), "-o", str(exe)],
                capture_output=True, text=True, timeout=600)
        except subprocess.TimeoutExpired:
            return "the probe took more than ten minutes to build", []
        if built.returncode != 0:
            return "the probe does not build: " + built.stderr.strip()[-3000:], []
        with open(app / "Contents/Info.plist", "wb") as f:
            plistlib.dump({
                "CFBundleExecutable": name,
                "CFBundleIdentifier": f"test.ios32.{name.lower()}",
                "CFBundleName": name,
                "CFBundlePackageType": "APPL",
                "CFBundleShortVersionString": "1.0",
                "CFBundleVersion": "1",
                "UIDeviceFamily": [2],
                "UIApplicationSceneManifest": {"UIApplicationSupportsMultipleScenes": False},
            }, f)
        subprocess.run(["codesign", "-s", "-", "--force", str(app)], capture_output=True, text=True)
        said, err = Path(tmp) / "out", Path(tmp) / "err"
        try:
            ran = subprocess.run(["open", "-g", "-j", "-W", "-n", "--stdout", str(said), "--stderr", str(err),
                                  *(env or []), str(app)], capture_output=True, text=True, timeout=120)
        except subprocess.TimeoutExpired:
            return "the probe did not finish in two minutes", []
        text = (said.read_text() if said.exists() else "") + (err.read_text() if err.exists() else "")
        if ran.returncode != 0 and not text:
            return ("there is no window server to open an app in here (open says: "
                    + (ran.stderr.strip() or f"exit {ran.returncode}") + ")"), []
        return "", text.splitlines()


@tier("mac")
def check_a_window_kept_upright_is_turned_whole() -> None:
    """A window kept upright is placed turned, keeps its bounds, and takes presses and text, in Mac Catalyst's UIKit.

    The launcher's placement -- place, the fit, the turn, the follower's
    question and the layout, cut from ios32/GuestChrome.swift as it stands --
    is run on a window made as a social SDK of iPhone OS 3 makes its notice's:
    given the 480x320 it is told and placed as it is shown, then framed
    320x480 with a 300x150 panel in it turned [0,1,-1,0] and centred at
    (245,240), the right edge of the upright window. With the core's answer
    that it is kept upright on its layer, the window stays 320x480 with the
    launcher's quarter turn through the follower's tick and a settle, and the
    follower does not place it again; the panel is wide on the scene, at the
    top centre of the picture, which is the one a window of the guest's
    480x320 covers; a press where the panel's button is, drawn upright,
    reaches the button through UIKit's own hit test; and a text field in the
    panel takes the text it is given. Without the answer it is laid 480x320
    as before, and the panel is not where the press lands. Skipped,
    with the reason, where no app can be opened (no window server).
    """
    print("\na window kept upright is turned whole, in Mac Catalyst's UIKit")
    why, said = _upright_probe()
    if why.startswith("there is no window server"):
        print(f"  ({why}: UIKit is not asked)")
        return
    check("the probe builds and runs", why, "")
    if why:
        return
    lines = [line for line in said if line.startswith(("scene:", "kept ", "laid "))]
    check("kept upright: no second placement, the upright screen with the quarter turn, the panel wide at the "
          "top centre, the press on its button, the text in its field",
          [line for line in lines if line.startswith(("scene:", "kept "))],
          ["scene: measured", "kept follow-up: leaves it", "kept bounds: 320x480", "kept turn: [0, -1, 1, 0]",
           "kept panel: wide, at the top centre", "kept press: the button", "kept field: takes the text"])
    check("...and without the answer, laid 480x320 by the follower as before, the panel not where the press is",
          [line for line in lines if line.startswith(("laid follow-up", "laid bounds", "laid turn", "laid press"))],
          ["laid follow-up: places it again", "laid bounds: 480x320", "laid turn: [1, 0, 0, 1]",
           "laid press: missed"])
    check("...which the follower says once, for that window alone",
          sum("placing it again" in line for line in said), 1)
    check("...and the window kept upright covers the picture the laid one does, at the same scale and middle",
          [line for line in said if line.startswith("picture:")], ["picture: the same for both"])


_OWN_TURN_DRIVER = r"""// Written by tests/checks/launcher.py, check_a_window_is_turned_back_for_the_guests_own_turn:
// the window of a guest that turns its own world, told LandscapeLeft, holding
// a picture the guest turns itself as a Unity 3 game turns its GL view --
// for LandscapeLeft as it starts, for LandscapeRight after its splash --
// placed in a scene of Mac Catalyst's UIKit by the launcher's own placement,
// cut from ios32/GuestChrome.swift below.
import UIKit

func say(_ line: String) {
    print(line)
    fflush(stdout)
}

@MainActor final class GuestChromeWindow {
    static let shared = GuestChromeWindow()
    var window: UIWindow?
}

// What the placement asks the runtime, answered as the game's run: the
// upright 320x568 screen, a guest that turns its own world, told 4 by its
// plist and turned for it, nothing said.
@MainActor enum Ios32Runtime {
    static var windows: [UIWindow] = []
    static func guestScreenSize() -> CGSize { CGSize(width: 320, height: 568) }
    static func guestSaysUprightOverItsLandscape() -> Bool { false }
    static func guestTurnsItself() -> Bool { true }
    static func guestInterfaceOrientation() -> Int { 4 }
    static func guestWindows() -> [UIWindow] { windows }
    static func reconsiderUprightWindows() -> Bool { false }
    static func guestWindowsLieUpright() -> Bool { false }
    static func runningApp() -> AnyObject? { nil }
    static func orientations(for app: AnyObject?) -> UIInterfaceOrientationMask { .landscapeLeft }
    static func launchOrientation(for app: AnyObject?) -> Int { 4 }
    static func guestStatedOrientation() -> UIInterfaceOrientationMask { [] }
    static func guestWasTurned() -> Bool { false }
    static func turnOfOurs(on v: UIView) -> Int { 0 }
    static func setTurnOfOurs(_ quarter: Int, on v: UIView) {}
}

//@@SCENE@@

@MainActor enum GuestTransition {
//@@CUT@@
    static func room(_ w: UIWindow) -> CGRect {
        CGRect(origin: .zero, size: w.windowScene?.windowSize ?? .zero)
    }
    static func stage(_ w: UIWindow) -> CGRect { room(w) }
    static func screenSize(_ w: UIWindow) -> CGSize { w.windowScene?.windowSize ?? .zero }
    static func turnWhatTheWindowKept(_ w: UIWindow, resizingTo want: CGSize) {
        w.frame = CGRect(origin: .zero, size: want)
    }
    static func put(_ w: UIWindow, resizing: Bool) { place(w, resizing: resizing) }
    static func undoEraTurns() {}
}

let leftTurn = CGAffineTransform(a: 0, b: -1, c: 1, d: 0, tx: 0, ty: 0)   // UIKit's for 4
let rightTurn = CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: 0, ty: 0)  // UIKit's for 3

@objc(ProbeSceneDelegate) final class ProbeSceneDelegate: UIResponder, UIWindowSceneDelegate {
    var window: UIWindow?

    func scene(_ scene: UIScene, willConnectTo session: UISceneSession,
               options: UIScene.ConnectionOptions) {
        guard let ws = scene as? UIWindowScene else { return }
        let root = UIWindow(windowScene: ws)
        root.rootViewController = UIViewController()
        root.makeKeyAndVisible()
        window = root
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { self.begin(ws) }
    }

    /// The window's turn, unscaled, and which way up the picture's top is on
    /// the scene: a mark at the top centre of the picture, against its middle.
    func report(_ name: String, _ w: UIWindow, _ picture: UIView, _ button: UIButton?, in ws: UIWindowScene) {
        w.layoutIfNeeded()
        let t = w.transform
        let k = (t.a * t.a + t.b * t.b).squareRoot()
        let turn = k > 0 ? [t.a, t.b, t.c, t.d].map { Int(($0 / k).rounded()) } : []
        let b = picture.bounds
        let middle = picture.convert(CGPoint(x: b.midX, y: b.midY), to: ws.coordinateSpace)
        let top = picture.convert(CGPoint(x: b.midX, y: b.minY + 10), to: ws.coordinateSpace)
        let way = top.y < middle.y - 20 && abs(top.x - middle.x) < 5 ? "upright"
            : top.y > middle.y + 20 && abs(top.x - middle.x) < 5 ? "upside down" : "on its side"
        var line = "\(name): window turn \(turn), picture \(way)"
        if let button {
            // Pressed where it is drawn, at the picture's top left on the scene
            // when upright: the hit test goes through both turns.
            let at = button.convert(CGPoint(x: button.bounds.midX, y: button.bounds.midY), to: ws.coordinateSpace)
            let hit = w.hitTest(w.convert(at, from: ws.coordinateSpace), with: nil)
            line += ", press \(hit === button ? "the button" : "missed")"
        }
        say(line)
    }

    func begin(_ ws: UIWindowScene) {
        let s = ws.windowSize
        say("scene: \(s.width > 300 && s.height > 300 ? "measured" : "too small")")
        // The game's: a window of the upright screen, its root controller's
        // view the GL picture, 568x320 turned into the 320x568 window by the
        // game itself, with a button at the picture's top left.
        let w = UIWindow(frame: CGRect(x: 0, y: 0, width: 320, height: 568))
        w.windowScene = ws
        let controller = UIViewController()
        let picture = UIView(frame: CGRect(x: 0, y: 0, width: 320, height: 568))
        controller.view = picture
        w.rootViewController = controller
        w.isHidden = false
        Ios32Runtime.windows = [w]
        picture.transform = leftTurn
        picture.bounds = CGRect(x: 0, y: 0, width: 568, height: 320)
        picture.center = CGPoint(x: 160, y: 284)
        let button = UIButton(type: .custom)
        button.frame = CGRect(x: 20, y: 20, width: 80, height: 40)
        picture.addSubview(button)
        GuestTransition.put(w, resizing: true)
        report("as it starts, its picture turned for LandscapeLeft", w, picture, button, in: ws)
        // After its splash, by its own setting, the other way; the bridge has
        // the window placed again.
        picture.transform = rightTurn
        picture.bounds = CGRect(x: 0, y: 0, width: 568, height: 320)
        picture.center = CGPoint(x: 160, y: 284)
        GuestTransition.placeAgain(w)
        report("after its splash, its picture turned for LandscapeRight", w, picture, button, in: ws)
        // A guest that draws its world turned in GL and turns no view.
        picture.transform = .identity
        picture.frame = CGRect(x: 0, y: 0, width: 320, height: 568)
        GuestTransition.placeAgain(w)
        say("turning no view: window turn \(GuestTransition.quarterTurn(for: w) > 0 ? "clockwise" : "anticlockwise"), "
            + "told 4")
        w.isHidden = true
        exit(0)
    }
}

@objc(ProbeAppDelegate) final class ProbeAppDelegate: UIResponder, UIApplicationDelegate {
    func application(_ application: UIApplication,
                     configurationForConnecting session: UISceneSession,
                     options: UIScene.ConnectionOptions) -> UISceneConfiguration {
        let c = UISceneConfiguration(name: "Default", sessionRole: session.role)
        c.delegateClass = ProbeSceneDelegate.self
        return c
    }
}

// Never left running, whatever happens -- even where no scene ever connects.
DispatchQueue.main.asyncAfter(deadline: .now() + 60) { exit(3) }
UIApplicationMain(CommandLine.argc, CommandLine.unsafeArgv, nil, NSStringFromClass(ProbeAppDelegate.self))
"""


@tier("mac")
def check_a_window_is_turned_back_for_the_guests_own_turn() -> None:
    """A guest's window is turned back for the landscape of the guest's own turn of its picture, in Mac Catalyst's UIKit.

    A phone of the day never turned such a window: a guest that turns its
    own world turned its root view itself, a quarter one way or the other as
    UIKit turned a controller's, and the person held the phone the way that
    made it upright. A Unity 3 game told LandscapeLeft by its plist turns its
    GL view for LandscapeLeft as it starts and, by its own setting, for
    LandscapeRight after its splash, and tells nothing of it to the status
    bar; the launcher turned its window back for the orientation it is told,
    and from the splash on the picture was upside down. The window is now
    turned back for the landscape of the guest's own turn of the view that
    fills it, where it turned one, and placed again when the guest turns a
    view in it (the bridge's Ios32AGuestTurnsAView); with no such view, for
    the orientation it is told, as before.

    The launcher's placement -- cut from ios32/GuestChrome.swift as it
    stands, with ios32/Landscape.swift -- is run in Mac Catalyst's UIKit on
    such a game's window: 320x568, its root controller's view 568x320 turned
    for LandscapeLeft with a button at its top left, then turned for
    LandscapeRight and placed again as the bridge has it placed, then a view
    the guest leaves level. The window's turn, where the picture's top is on
    the scene, and whether a press where the button is drawn reaches it. With
    IOS32_OWN_ROOT_TURN=0, the turn of the orientation told whatever the
    picture is turned for, as before. Skipped, with the reason, where no app
    can be opened (no window server).
    """
    print("\na window is turned back for the guest's own turn, in Mac Catalyst's UIKit")
    lines = {}
    for name, env in (("as written", None), ("with the switch", ["--env", "IOS32_OWN_ROOT_TURN=0"])):
        why, said = _upright_probe(_OWN_TURN_DRIVER, "OwnTurnProbe", env)
        if why.startswith("there is no window server"):
            print(f"  ({why}: UIKit is not asked)")
            return
        check(f"the probe builds and runs ({name})", why, "")
        if why:
            return
        lines[name] = [line for line in said if line.startswith(("scene:", "as it starts", "after its",
                                                                    "turning no view"))]
    # Before: the second row's window turn was [0, 1, -1, 0] and the picture
    # upside down, as the switch's run shows.
    check("its picture's own turn decides: the window clockwise for LandscapeLeft's, anticlockwise for "
          "LandscapeRight's, the picture upright and pressed where it is drawn; no turned view, the orientation told",
          lines["as written"],
          ["scene: measured",
           "as it starts, its picture turned for LandscapeLeft: window turn [0, 1, -1, 0], picture upright, "
           "press the button",
           "after its splash, its picture turned for LandscapeRight: window turn [0, -1, 1, 0], picture upright, "
           "press the button",
           "turning no view: window turn clockwise, told 4"])
    check("IOS32_OWN_ROOT_TURN=0: the orientation told whatever the picture is turned for, as before",
          lines["with the switch"],
          ["scene: measured",
           "as it starts, its picture turned for LandscapeLeft: window turn [0, 1, -1, 0], picture upright, "
           "press the button",
           "after its splash, its picture turned for LandscapeRight: window turn [0, 1, -1, 0], picture upside down, "
           "press the button",
           "turning no view: window turn clockwise, told 4"])
    src = read_source("ios32/GuestChrome.swift")
    fit = _swift_member(src, "    private static func launchersFit(_ w: UIWindow) -> CGAffineTransform {")
    check("...which the launcher's fit asks of each window",
          ("return scale.rotated(by: quarterTurn(for: w))" in fit,
           "guard !staysUpright(w), followsTheGuestsOwnTurn, let own = guestsOwnTurn(of: w)" in src),
          (True, True))
    bridge = read_source("core/src/bridge/objc_bridge.mm")
    arm = bridge[bridge.index("        // A quarter turn the guest gives a view in one of its windows that"):]
    arm = arm[:arm.index("        // The guest's own quarter turn of a view the launcher gave its")]
    turns = bridge[bridge.index("void Ios32AGuestTurnsAView(UIWindow* window) {"):]
    turns = turns[:turns.index("\n}\n")]
    check("...and the bridge has a window placed again when the guest turns a view in it a quarter, and says so",
          ("const bool quarter = fabsf(m[0]) < 1e-3f && fabsf(m[3]) < 1e-3f &&" in arm,
           "std::find(guest_windows_.begin(), guest_windows_.end(), (void*)w)" in arm,
           "Ios32AGuestTurnsAView(w);" in arm,
           '@"ios32: the guest turns its %s a quarter %s' in arm,
           "guestCallChain(cpu.r[7])" in arm,
           "if (fabs(turn.b) < 1e-6) return;" in turns,
           "dispatch_async(dispatch_get_main_queue(), ^{" in turns,
           "g_upright_window_hook((void*)window);" in turns,
           "GuestTransition.placeAgain(w)" in read_source("ios32/LauncherModel.swift")),
          (True,) * 9)


_GUESTS_PLACES_DRIVER = r"""// Written by tests/checks/launcher.py, check_a_window_is_placed_where_the_guest_put_it:
// windows a guest turned itself or made smaller than its screen, placed in a
// scene of Mac Catalyst's UIKit by the launcher's own placement, cut from
// ios32/GuestChrome.swift below. What the bridge keeps on a window's layer
// (window_places.mm) is put there by hand.
import UIKit

func say(_ line: String) {
    print(line)
    fflush(stdout)
}

@MainActor final class GuestChromeWindow {
    static let shared = GuestChromeWindow()
    var window: UIWindow?
}

@MainActor enum Ios32Runtime {
    static var windows: [UIWindow] = []
    static var screen = CGSize(width: 320, height: 480)
    static func guestSaysUprightOverItsLandscape() -> Bool { false }
    static var turnsItself = true
    static var told = 3
    static var liesUpright = false
    static func guestScreenSize() -> CGSize { screen }
    static func guestTurnsItself() -> Bool { turnsItself }
    static func guestInterfaceOrientation() -> Int { told }
    static func guestWindows() -> [UIWindow] { windows }
    static func reconsiderUprightWindows() -> Bool { false }
    static func guestWindowsLieUpright() -> Bool { liesUpright }
    static func runningApp() -> AnyObject? { nil }
    static func orientations(for app: AnyObject?) -> UIInterfaceOrientationMask { .landscapeRight }
    static func launchOrientation(for app: AnyObject?) -> Int { 3 }
    static func guestStatedOrientation() -> UIInterfaceOrientationMask { [] }
    static func guestWasTurned() -> Bool { false }
    static func turnOfOurs(on v: UIView) -> Int { 0 }
    static func setTurnOfOurs(_ quarter: Int, on v: UIView) {}
}

//@@SCENE@@

@MainActor enum GuestTransition {
//@@CUT@@
    static func room(_ w: UIWindow) -> CGRect {
        CGRect(origin: .zero, size: w.windowScene?.windowSize ?? .zero)
    }
    static func stage(_ w: UIWindow) -> CGRect { room(w) }
    static func screenSize(_ w: UIWindow) -> CGSize { w.windowScene?.windowSize ?? .zero }
    static func turnWhatTheWindowKept(_ w: UIWindow, resizingTo want: CGSize) {
        w.frame = CGRect(origin: .zero, size: want)
    }
    static func put(_ w: UIWindow, resizing: Bool) { place(w, resizing: resizing) }
    static func undoEraTurns() {}
    static func settles(_ w: UIWindow) -> Bool { settlePlaces(w) }
    // As fitNewWindows asks of each window.
    static func isPlacedAsItComes(_ w: UIWindow) -> Bool {
        !isPlaced(w) && (isScreenSized(w.bounds.size) || isSmall(w))
    }
}

let rightTurn = CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: 0, ty: 0)  // UIKit's for 3

@objc(ProbeSceneDelegate) final class ProbeSceneDelegate: UIResponder, UIWindowSceneDelegate {
    var window: UIWindow?

    func scene(_ scene: UIScene, willConnectTo session: UISceneSession,
               options: UIScene.ConnectionOptions) {
        guard let ws = scene as? UIWindowScene else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { MainActor.assumeIsolated { self.begin(ws) } }
    }

    /// A window as the guest made it, `turn` its own.
    func made(_ frame: CGRect, _ turn: CGAffineTransform? = nil, in ws: UIWindowScene) -> UIWindow {
        let w = UIWindow(frame: frame)
        w.windowScene = ws
        w.isHidden = false
        if let turn {
            w.layer.setValue(NSValue(cgAffineTransform: turn), forKey: "ios32GuestTurn")
            w.transform = turn
        }
        return w
    }

    func whole(_ p: CGPoint) -> String { "\(Int(p.x.rounded())),\(Int(p.y.rounded()))" }

    /// Where the middle of `w` and a point 40 to the right of it are in
    /// `other`, in the guest's points.
    func seen(_ name: String, _ w: UIWindow, in other: UIWindow, _ ws: UIWindowScene) {
        let b = w.bounds
        func at(_ x: CGFloat) -> CGPoint {
            other.convert(w.convert(CGPoint(x: b.midX + x, y: b.midY), to: ws.coordinateSpace), from: ws.coordinateSpace)
        }
        say("\(name): \(Int(b.width))x\(Int(b.height)), middle \(whole(at(0))), right of it \(whole(at(40)))")
    }

    func begin(_ ws: UIWindowScene) {
        let s = ws.windowSize
        say("scene: \(s.width > 300 && s.height > 300 ? "measured" : "too small")")
        // A game's window turned a quarter by the game, with its bounds the
        // other way round and a button at its picture's top left.
        for told in [3, 4] {
            Ios32Runtime.told = told
            let game = made(CGRect(x: 0, y: 0, width: 480, height: 320), rightTurn, in: ws)
            let button = UIButton(type: .custom)
            button.frame = CGRect(x: 20, y: 20, width: 80, height: 40)
            game.addSubview(button)
            GuestTransition.put(game, resizing: false)
            GuestTransition.put(game, resizing: true)
            let middle = game.convert(CGPoint(x: 240, y: 160), to: ws.coordinateSpace)
            let top = game.convert(CGPoint(x: 240, y: 10), to: ws.coordinateSpace)
            let across = game.convert(CGPoint(x: 480, y: 160), to: ws.coordinateSpace)
            let at = button.convert(CGPoint(x: 40, y: 20), to: ws.coordinateSpace)
            let hit = game.hitTest(game.convert(at, from: ws.coordinateSpace), with: nil)
            let fills = abs((across.x - middle.x) * 2 - min(s.width, s.height * 1.5)) < 1
            say("turned by the game, told \(told): \(Int(game.bounds.width))x\(Int(game.bounds.height)), "
                + "\(top.y < middle.y - 20 && abs(top.x - middle.x) < 5 ? "upright" : "not upright"), "
                + "\(fills ? "fills the stage" : "is \(Int((across.x - middle.x) * 2)) wide"), "
                + "press \(hit === button ? "the button" : "missed")")
            game.isHidden = true
        }
        Ios32Runtime.told = 3
        // Small ones beside a game's window, in its points.
        let main = made(CGRect(x: 0, y: 0, width: 320, height: 480), in: ws)
        GuestTransition.put(main, resizing: true)
        let notice = made(CGRect(x: 10, y: 20, width: 100, height: 60), in: ws)
        say("a small window is placed as it comes: \(GuestTransition.isPlacedAsItComes(notice))")
        GuestTransition.put(notice, resizing: true)
        seen("a small window", notice, in: main, ws)
        say("a settle places it: \(GuestTransition.settles(notice)), again: \(GuestTransition.isPlaced(notice))")
        GuestTransition.put(notice, resizing: true)
        seen("and again", notice, in: main, ws)
        let across = made(CGRect(x: 10, y: 20, width: 100, height: 60), rightTurn, in: ws)
        GuestTransition.put(across, resizing: true)
        seen("one the guest turned", across, in: main, ws)
        // One the guest moved by its transform is not put back.
        let moved = made(CGRect(x: 0, y: 0, width: 320, height: 480), CGAffineTransform(translationX: 30, y: 50), in: ws)
        GuestTransition.put(moved, resizing: true)
        GuestTransition.put(moved, resizing: true)
        seen("one the guest shifted", moved, in: main, ws)
        // One made larger than the screen, to begin above it, with a view as
        // large and as far up in it: a button at the screen's lower end.
        let beyond = made(CGRect(x: 0, y: -10, width: 320, height: 500), in: ws)
        let picture = UIView(frame: CGRect(x: 0, y: -10, width: 320, height: 500))
        beyond.addSubview(picture)
        let last = UIButton(type: .custom)
        last.frame = CGRect(x: 280, y: 460, width: 40, height: 40)
        picture.addSubview(last)
        for resizing in [false, true, true] {
            GuestTransition.put(beyond, resizing: resizing)
            let seen = last.convert(CGPoint(x: 20, y: 20), to: ws.coordinateSpace)
            let at = main.convert(seen, from: ws.coordinateSpace)
            let hit = beyond.hitTest(beyond.convert(seen, from: ws.coordinateSpace), with: nil)
            say("one that begins above the screen: \(Int(beyond.bounds.width))x\(Int(beyond.bounds.height)), "
                + "its last button at \(whole(at)), press \(hit === last ? "it" : "missed")")
        }
        // A guest handed the landscape screen: its own window that shape, a
        // small one where it is in the upright screen of its day.
        Ios32Runtime.screen = CGSize(width: 480, height: 320)
        Ios32Runtime.turnsItself = false
        Ios32Runtime.liesUpright = true
        let wide = made(CGRect(x: 0, y: 0, width: 480, height: 320), in: ws)
        GuestTransition.put(wide, resizing: true)
        let kept = made(CGRect(x: 10, y: 20, width: 100, height: 60), in: ws)
        kept.layer.setValue(true, forKey: "ios32UprightWindow")
        GuestTransition.put(kept, resizing: true)
        seen("in the landscape, kept upright", kept, in: wide, ws)
        let held = made(CGRect(x: 10, y: 20, width: 100, height: 60), in: ws)
        GuestTransition.put(held, resizing: true)
        seen("in the landscape, with a controller", held, in: wide, ws)
        exit(0)
    }
}

@objc(ProbeAppDelegate) final class ProbeAppDelegate: UIResponder, UIApplicationDelegate {
    func application(_ application: UIApplication,
                     configurationForConnecting session: UISceneSession,
                     options: UIScene.ConnectionOptions) -> UISceneConfiguration {
        let c = UISceneConfiguration(name: "Default", sessionRole: session.role)
        c.delegateClass = ProbeSceneDelegate.self
        return c
    }
}

// Never left running, whatever happens -- even where no scene ever connects.
DispatchQueue.main.asyncAfter(deadline: .now() + 60) { exit(3) }
UIApplicationMain(CommandLine.argc, CommandLine.unsafeArgv, nil, NSStringFromClass(ProbeAppDelegate.self))
"""


@tier("mac")
def check_a_window_is_placed_where_the_guest_put_it() -> None:
    """A window the guest turned itself is its picture, and a small one is where the guest put it, in Mac Catalyst's UIKit.

    A game of iPhone OS 2 turned its window a quarter and gave it 480x320
    bounds; the launcher gave it the upright screen's bounds and its own quarter
    turn alone, and the picture lay on its side with a third of it cut off. A
    window smaller than the screen -- a notice of 160x160, a strip of 320x20
    over the status bar -- was not placed at all: unscaled, at the guest's
    numbers on the display, up and to the left of the picture it belonged over.
    An iPhone 5 has such a window at its frame in the first window's points,
    whatever is done to it (Devprobe's fw_window_turn).

    The launcher's placement, cut from ios32/GuestChrome.swift as it stands, is
    run on such windows in a scene. The game's keeps its bounds, is upright,
    fills the stage and takes a press where its button is drawn, whichever
    landscape the guest is told; the small ones are in the first window's
    points where the guest put them, at every placement. One larger than the
    screen that begins 10 points above it, with a view as far up in it, has the
    screen's size from the placement that may resize, and a button at the view's
    lower end stays where the guest had it on the screen. In a guest handed
    the landscape screen those points are the upright screen's: (60,50), the
    middle of 10,20 100x60, is (50,260) of a landscape held for
    LandscapeRight, the window on its side there or, with a controller in it,
    level. Skipped, with the reason, where no app can be opened (no window
    server).
    """
    print("\na window is placed where the guest put it, in Mac Catalyst's UIKit")
    lines = {}
    for name, env in (("as written", None), ("with the switch", ["--env", "IOS32_WINDOW_TURN=0"])):
        why, said = _upright_probe(_GUESTS_PLACES_DRIVER, "GuestsPlacesProbe", env)
        if why.startswith("there is no window server"):
            print(f"  ({why}: UIKit is not asked)")
            return
        check(f"the probe builds and runs ({name})", why, "")
        if why:
            return
        lines[name] = [line for line in said
                       if line.startswith(("scene:", "turned by", "a small", "a settle", "and again", "one th",
                                           "in the landscape"))]
    check("the game's window is its picture whichever landscape is told, small windows and shifted ones are where "
          "the guest has them, one that begins above the screen shows what is on it, and a landscape guest's are "
          "the upright screen's",
          lines["as written"],
          ["scene: measured",
           "turned by the game, told 3: 480x320, upright, fills the stage, press the button",
           "turned by the game, told 4: 480x320, upright, fills the stage, press the button",
           "a small window is placed as it comes: true",
           "a small window: 100x60, middle 60,50, right of it 100,50",
           "a settle places it: true, again: true",
           "and again: 100x60, middle 60,50, right of it 100,50",
           "one the guest turned: 100x60, middle 60,50, right of it 60,90",
           "one the guest shifted: 320x480, middle 190,290, right of it 230,290",
           "one that begins above the screen: 320x500, its last button at 294,451, press it",
           "one that begins above the screen: 320x480, its last button at 300,460, press it",
           "one that begins above the screen: 320x480, its last button at 300,460, press it",
           "in the landscape, kept upright: 100x60, middle 50,260, right of it 50,220",
           "in the landscape, with a controller: 100x60, middle 50,260, right of it 90,260"])
    check("IOS32_WINDOW_TURN=0: a small window is left where it came, as before",
          [line for line in lines["with the switch"] if line.startswith("a small window is")],
          ["a small window is placed as it comes: false"])
    src = read_source("ios32/GuestChrome.swift")
    new = _swift_member(src, "    static func fitNewWindows(mayResize: Bool) {")
    check("...and a new window of either kind is placed as it comes",
          "where !isPlaced(w) && (isScreenSized(w.bounds.size) || isSmall(w)) {" in new, True)


_SHAPE_GATE_DRIVER = r"""// Written by tests/checks/launcher.py, check_the_display_shape_gate: the
// decision and the room in ios32/HostStatusBar.swift, asked a table.
import CoreGraphics

func size(_ w: CGFloat, _ h: CGFloat) -> CGSize { CGSize(width: w, height: h) }

func hide(_ name: String, _ guest: CGSize, on display: CGSize, turned: Bool = false, shows: Bool = false,
          automatic: Bool = true, kept: Bool = false) {
    let why = HostStatusBar.whyShown(guest: guest, turned: turned, display: display, guestShowsItsBar: shows,
                                     automaticFit: automatic, kept: kept)
    let hides = HostStatusBar.hides(guest: guest, turned: turned, display: display, guestShowsItsBar: shows,
                                    automaticFit: automatic, kept: kept)
    print("hide \(name): \(hides ? "hidden" : "shown, \(why ?? "for no reason")")"
          + "\(hides == (why == nil) ? "" : " (the two answers disagree)")")
}

func room(_ name: String, top: CGFloat, bottom: CGFloat = 0, bar: CGFloat, _ guest: CGSize, on display: CGSize,
          turned: Bool = false, shows: Bool, automatic: Bool = true, kept: Bool = false) {
    let r = HostStatusBar.room(insets: HostStatusBar.Insets(top: top, left: 0, bottom: bottom, right: 0),
                               band: bar, guest: guest, turned: turned, display: display,
                               guestShowsItsBar: shows, automaticFit: automatic, kept: kept)
    let rect = r.rect.map { "\(Int($0.minX)),\(Int($0.minY)) \(Int($0.width))x\(Int($0.height))" } ?? "the old rule"
    print("room \(name): \(rect), bar \(r.barHidden ? "hidden" : "shown")\(r.displaysShape ? "" : ", not the shape")"
          + "\(r.barTooTall ? ", too tall" : "")\(r.barOverTheGuest ? ", over the guest's" : "")")
}

func look(_ name: String, behindBars: Bool, pad: Bool, style: Int) {
    let l = HostStatusBar.look(behindBars: behindBars, pad: pad, style: style)
    let band: String
    switch l.band {
    case .none: band = "no band"
    case .black: band = "a black band"
    case .translucentBlack: band = "a translucent black band"
    case .grey: band = "a grey band"
    }
    print("look \(name): \(band), \(l.lightText ? "light" : "dark") text")
}

func follows(_ name: String, _ guest: CGSize, on display: CGSize, turned: Bool = false, automatic: Bool = true,
             kept: Bool = false) {
    let f = HostStatusBar.follows(guest: guest, turned: turned, display: display, automaticFit: automatic,
                                  kept: kept)
    print("follows \(name): \(f ? "yes" : "no")")
}

func band(_ name: String, top: CGFloat, scale: CGFloat, bar: CGFloat) {
    let h = HostStatusBar.eraBandHeight(pictureTop: top, scale: scale, hostBar: bar)
    print("band \(name): \((h * 100).rounded() / 100)")
}

hide("768x1024 on 768x1024", size(768, 1024), on: size(768, 1024))
hide("768x1024 on 810x1080", size(768, 1024), on: size(810, 1080))
hide("768x1024 on 1024x1366", size(768, 1024), on: size(1024, 1366))
hide("768x1024 on 834x1194", size(768, 1024), on: size(834, 1194))
hide("320x480 on 768x1024", size(320, 480), on: size(768, 1024))
hide("320x568 on 768x1024", size(320, 568), on: size(768, 1024))
hide("320x568 on 375x667", size(320, 568), on: size(375, 667))
hide("320x568 on 402x874", size(320, 568), on: size(402, 874))
hide("768x1024 turned on 1024x768", size(768, 1024), on: size(1024, 768), turned: true)
hide("768x1024 turned on 768x1024", size(768, 1024), on: size(768, 1024), turned: true)
hide("1024x768 on 1024x768", size(1024, 768), on: size(1024, 768))
hide("320x568 turned on 667x375", size(320, 568), on: size(667, 375), turned: true)
hide("768x1024 on 768x1024 showing its bar", size(768, 1024), on: size(768, 1024), shows: true)
hide("320x568 on 375x667 showing its bar", size(320, 568), on: size(375, 667), shows: true)
hide("768x1024 on 768x1024 with the switch", size(768, 1024), on: size(768, 1024), kept: true)
hide("768x1024 on 768x1024 fitted to 3:2", size(768, 1024), on: size(768, 1024), automatic: false)
hide("no guest", size(0, 0), on: size(768, 1024))
hide("1000x1000 on 1010x1000, 0.99% apart", size(1000, 1000), on: size(1010, 1000))
hide("1000x1000 on 1011x1000, 1.09% apart", size(1000, 1000), on: size(1011, 1000))

room("9.7-inch, bar up, hiding", top: 20, bar: 20, size(768, 1024), on: size(768, 1024), shows: false)
room("9.7-inch, bar gone, hiding", top: 0, bar: 20, size(768, 1024), on: size(768, 1024), shows: false)
room("9.7-inch, bar up, showing", top: 20, bar: 20, size(768, 1024), on: size(768, 1024), shows: true)
room("9.7-inch, bar fading, showing", top: 0, bar: 20, size(768, 1024), on: size(768, 1024), shows: true)
room("12.9-inch, 24-point bar, showing", top: 24, bar: 24, size(768, 1024), on: size(1024, 1366), shows: true)
room("12.9-inch, indicator, hiding", top: 24, bottom: 20, bar: 24, size(768, 1024), on: size(1024, 1366),
     shows: false)
room("24-point bar at a scale of 1, showing", top: 24, bar: 24, size(768, 1024), on: size(768, 1024), shows: true)
room("24-point bar at a scale of 1, hiding", top: 24, bar: 24, size(768, 1024), on: size(768, 1024), shows: false)
room("4-inch on 16:9, showing", top: 20, bar: 20, size(320, 568), on: size(375, 667), shows: true)
room("turned on a landscape 9.7-inch, showing", top: 20, bar: 20, size(768, 1024), on: size(1024, 768),
     turned: true, shows: true)
room("320x480 on 768x1024", top: 20, bar: 20, size(320, 480), on: size(768, 1024), shows: false)
room("9.7-inch with the switch", top: 20, bar: 20, size(768, 1024), on: size(768, 1024), shows: false, kept: true)
room("9.7-inch fitted to 3:2", top: 20, bar: 20, size(768, 1024), on: size(768, 1024), shows: false,
     automatic: false)
room("no safe area at all, showing", top: 1024, bar: 0, size(768, 1024), on: size(768, 1024), shows: true)

look("before iOS 7, a phone, the default style", behindBars: false, pad: false, style: 0)
look("before iOS 7, a phone, black translucent", behindBars: false, pad: false, style: 1)
look("before iOS 7, a phone, black opaque", behindBars: false, pad: false, style: 2)
look("before iOS 7, an iPad, the default style", behindBars: false, pad: true, style: 0)
look("iOS 7, the default style", behindBars: true, pad: false, style: 0)
look("iOS 7, light content", behindBars: true, pad: true, style: 1)
look("iOS 7, black opaque", behindBars: true, pad: false, style: 2)
look("iOS 7, dark content", behindBars: true, pad: false, style: 3)

follows("768x1024 on 768x1024", size(768, 1024), on: size(768, 1024))
follows("320x568 on 375x667", size(320, 568), on: size(375, 667))
follows("320x568 on 768x1024", size(320, 568), on: size(768, 1024))
follows("768x1024 turned on 1024x768", size(768, 1024), on: size(1024, 768), turned: true)
follows("768x1024 on 768x1024 with the switch", size(768, 1024), on: size(768, 1024), kept: true)
follows("768x1024 on 768x1024 fitted to 3:2", size(768, 1024), on: size(768, 1024), automatic: false)
follows("no guest", size(0, 0), on: size(768, 1024))

band("9.7-inch at a scale of 1", top: 0, scale: 1, bar: 20)
band("4-inch on 16:9, the picture 0.7 down at 1.1719", top: 0.7, scale: 375.0 / 320.0, bar: 20)
band("12.9-inch with a home button at 1.334", top: 0, scale: 1366.0 / 1024.0, bar: 20)
band("a host bar taller than the guest's band", top: 0, scale: 1, bar: 24)
"""

_SHAPE_GATE_TABLE = [
    "hide 768x1024 on 768x1024: hidden",
    "hide 768x1024 on 810x1080: hidden",
    "hide 768x1024 on 1024x1366: hidden",
    "hide 768x1024 on 834x1194: shown, the guest's screen is not the display's shape",
    "hide 320x480 on 768x1024: shown, the guest's screen is not the display's shape",
    "hide 320x568 on 768x1024: shown, the guest's screen is not the display's shape",
    "hide 320x568 on 375x667: hidden",
    "hide 320x568 on 402x874: shown, the guest's screen is not the display's shape",
    "hide 768x1024 turned on 1024x768: hidden",
    "hide 768x1024 turned on 768x1024: shown, the guest's screen is not the display's shape",
    "hide 1024x768 on 1024x768: hidden",
    "hide 320x568 turned on 667x375: hidden",
    "hide 768x1024 on 768x1024 showing its bar: shown, the guest shows its own",
    "hide 320x568 on 375x667 showing its bar: shown, the guest shows its own",
    "hide 768x1024 on 768x1024 with the switch: shown, IOS32_HOST_STATUS_BAR=shown",
    "hide 768x1024 on 768x1024 fitted to 3:2: shown, the picture is fitted to the 3:2 frame",
    "hide no guest: shown, no guest",
    "hide 1000x1000 on 1010x1000, 0.99% apart: hidden",
    "hide 1000x1000 on 1011x1000, 1.09% apart: shown, the guest's screen is not the display's shape",
    "room 9.7-inch, bar up, hiding: 0,0 768x1024, bar hidden",
    "room 9.7-inch, bar gone, hiding: 0,0 768x1024, bar hidden",
    "room 9.7-inch, bar up, showing: 0,0 768x1024, bar shown, over the guest's",
    "room 9.7-inch, bar fading, showing: 0,0 768x1024, bar shown, over the guest's",
    "room 12.9-inch, 24-point bar, showing: 0,0 1024x1366, bar shown, over the guest's",
    "room 12.9-inch, indicator, hiding: 0,0 1024x1346, bar hidden",
    "room 24-point bar at a scale of 1, showing: the old rule, bar shown, too tall",
    "room 24-point bar at a scale of 1, hiding: 0,0 768x1024, bar hidden",
    "room 4-inch on 16:9, showing: 0,0 375x667, bar shown, over the guest's",
    "room turned on a landscape 9.7-inch, showing: 0,0 1024x768, bar shown, over the guest's",
    "room 320x480 on 768x1024: the old rule, bar shown, not the shape",
    "room 9.7-inch with the switch: the old rule, bar shown, not the shape",
    "room 9.7-inch fitted to 3:2: the old rule, bar shown, not the shape",
    "room no safe area at all, showing: the old rule, bar shown",
    "look before iOS 7, a phone, the default style: a grey band, dark text",
    "look before iOS 7, a phone, black translucent: a translucent black band, light text",
    "look before iOS 7, a phone, black opaque: a black band, light text",
    "look before iOS 7, an iPad, the default style: a black band, light text",
    "look iOS 7, the default style: no band, dark text",
    "look iOS 7, light content: no band, light text",
    "look iOS 7, black opaque: no band, light text",
    "look iOS 7, dark content: no band, dark text",
    "follows 768x1024 on 768x1024: yes",
    "follows 320x568 on 375x667: yes",
    "follows 320x568 on 768x1024: no",
    "follows 768x1024 turned on 1024x768: yes",
    "follows 768x1024 on 768x1024 with the switch: no",
    "follows 768x1024 on 768x1024 fitted to 3:2: no",
    "follows no guest: no",
    "band 9.7-inch at a scale of 1: 20.0",
    "band 4-inch on 16:9, the picture 0.7 down at 1.1719: 24.14",
    "band 12.9-inch with a home button at 1.334: 26.68",
    "band a host bar taller than the guest's band: 24.0",
]


@tier("mac")
def check_the_display_shape_gate() -> None:
    """The host's bar is hidden only over a guest the display's shape that hides its own; such a guest is placed as on its device.

    The shape is the guest's screen, the way round it lies on the display,
    against the whole scene, within a hundredth: 768x1024 on the 9.7-inch,
    10.2-inch and 12.9-inch iPads, 320x568 on a 16:9 phone; not on an
    11-inch iPad, not a phone app on an iPad, not on a phone with a sensor
    housing, and not with the 3:2 fit, which leaves margins whatever the
    guest's shape. A guest that shows its bar keeps the host's, and
    IOS32_HOST_STATUS_BAR=shown keeps it for every guest.

    The room of such a guest is the safe area with the status bar's band
    given back, the same with the bar up and gone -- the whole of a
    home-button iPad, a scale of one -- and for a guest that shows its bar
    only while the host's bar fits in the twenty points of the guest's own
    at the picture's scale: a 24-point bar over a picture at 1.333 does, one
    over a picture at 1 does not, and that guest is placed by the old rule.
    Any other inset still counts. No guest that is not the shape, and none
    under the switch, is given one; a safe area of nothing gives none and is
    not taken for a bar too tall. The shape's hundredth is a hundredth: 0.99%
    apart is the shape, 1.09% is not.

    And the look of the host's bar laid over a guest that shows its own is
    the era's: before iOS 7 a band, black with light text on an iPad or for
    BlackOpaque, black and half see-through for BlackTranslucent, grey with
    dark text otherwise; from iOS 7 no band, light text for light content or
    black, dark otherwise. The band is the guest's own bar as drawn: from the
    display's top to twenty of the guest's points below the picture's top,
    and never shorter than the host's bar.

    Whether the host's bar follows a guest at all -- and so whether the guest
    is asked anything about its bar -- is the shape alone: the display's
    shape, fitted to the display, and not under IOS32_HOST_STATUS_BAR=shown,
    where nothing is asked.

    ios32/HostStatusBar.swift needs nothing but CoreGraphics, so this
    compiles it with a table of its own for the Mac. The decision takes no
    safe area, so hiding the bar cannot move it.
    """
    print("\nthe display shape gate")
    own = read_source("ios32/HostStatusBar.swift")
    with tempfile.TemporaryDirectory() as tmp:
        (Path(tmp) / "main.swift").write_text(_SHAPE_GATE_DRIVER)
        try:
            r = subprocess.run(["xcrun", "--sdk", "macosx", "swiftc", "-module-cache-path",
                                str(Path(tmp) / "modules"), str(ROOT / "ios32/HostStatusBar.swift"),
                                str(Path(tmp) / "main.swift"), "-o", str(Path(tmp) / "gate")],
                               capture_output=True, text=True, timeout=600)
            ran = (subprocess.run([str(Path(tmp) / "gate")], capture_output=True, text=True, timeout=60)
                   if r.returncode == 0 else None)
        except subprocess.TimeoutExpired:
            r, ran = None, None
    check("compiled with a table: hidden for the display's shape alone, shown for a guest that shows its bar, "
          "under the switch and with the 3:2 fit; the room the safe area with the bar's band given back while "
          "the bar fits",
          (r.returncode if r else "timed out", (r.stderr.strip()[:600] if r else ""),
           ran.stdout.splitlines() if ran else None),
          (0, "", _SHAPE_GATE_TABLE))
    decide = own[own.index("    static func whyShown("):]
    decide = decide[:decide.index("\n    }\n")]
    hides = own[own.index("    static func hides("):]
    hides = hides[:hides.index("\n    }\n")]
    check("the decision takes no safe area and no bar: the guest's screen, its turn, the whole display, its word, "
          "the fit and the switch",
          ("insets" in decide or "insets" in hides, "band" in decide or "band" in hides,
           "static let shapeSlack: CGFloat = 0.01" in own, "static let guestsBar: CGFloat = 20" in own,
           "import CoreGraphics\n" in own, re.findall(r"(?m)^import (\w+)", own)),
          (False, False, True, True, True, ["CoreGraphics"]))


@tier("anywhere")
def check_the_host_status_bar_follows_a_display_shaped_guest() -> None:
    """The overlay's controller hides the host's bar as HostStatusBar says, and a guest the display's shape is placed in its device's room.

    GuestOverlayHost answers prefersStatusBarHidden from the published
    decision and fades it; the decision is asked at every tick of the
    follower and when the guest hides or shows its own bar, from the guest's
    screen, its turn, its word and the scene's whole size -- never the safe
    area -- and UIKit is told through a property animator when it changes,
    never through +[UIView animate...], which a guest's category may
    replace. The list's controllers are told as the overlay goes, and again
    once the runtime has stopped and the guest's windows are down, so the
    next boot measures the room a phone app is told under a bar that is
    there. Before the boot the shape is the launcher's own reading of the
    app -- the screen it will be told, by the runtime's own two rules (an
    iPad's for an app that runs as one, 568 points for a bundle with a
    568-point image), turned as +guestTurnsItself will turn it (its
    +orientationsFor: naming a landscape, never how the device is held),
    its Info.plist's UIStatusBarHidden and style and SDK -- so the bar is
    already right while the push plays; none for a phone app told the room
    it is given; forgotten after the pop. A second after each change a line
    says what UIKit did: the scene's bar and frame, and how many times it
    asked the overlay's controller.

    The room of a guest the display's shape is HostStatusBar.room's, from
    the launcher window's safe area and the bar's height as it is when
    shown, asked before the old rule, which stays for every other guest and
    under IOS32_HOST_STATUS_BAR=shown. A root's cancelled safe area is
    measured again when the scene's insets change under a window that has
    not moved, which is what the bar coming back does to such a guest. Where
    the host's bar is laid over a guest that shows its own, it looks as the
    guest's own did (HostStatusBar.look): its text through
    preferredStatusBarStyle, and the era's opaque band under it drawn in the
    overlay, taking no touch. A tick measures the guest's shape and the safe
    area once.
    """
    print("\nthe host's status bar follows a guest the display's shape")
    src = read_source("ios32/GuestChrome.swift")
    host = src[src.index("final class GuestOverlayHost<Content: View>: UIHostingController<Content> {"):]
    host = host[:host.index("\n}\n")]
    check("the overlay's controller hides the bar as the controls publish, counts the asks, fades it, and takes "
          "its text from the look",
          ("override var prefersStatusBarHidden: Bool {\n        GuestControls.overlayAsked += 1\n"
           "        return GuestChromeWindow.shared.controls.hidesStatusBar\n    }" in host,
           "override var preferredStatusBarUpdateAnimation: UIStatusBarAnimation { .fade }" in host,
           "guard let look = GuestChromeWindow.shared.controls.barLook else { return .default }\n"
           "        return look.lightText ? .lightContent : .darkContent" in host,
           "@Published private(set) var hidesStatusBar = false" in src),
          (True, True, True, True))
    decide = _swift_member(src, "    private func decideTheHostsBar(_ w: UIWindow) {")
    check("the decision is published and told to UIKit only when it changes, through a property animator",
          ("let asked = GuestTransition.whyTheHostsBarIsShown(w)" in decide,
           "guard next != hidesStatusBar else { return }" in decide,
           _in_order(decide, "guard next != hidesStatusBar else { return }", "hidesStatusBar = next",
                     "host.setNeedsStatusBarAppearanceUpdate()"),
           "UIViewPropertyAnimator.runningPropertyAnimator(withDuration: 0.25, delay: 0, options: []) {\n"
           "            host.setNeedsStatusBarAppearanceUpdate()" in decide,
           "UIView.animate" in decide,
           "the host's status bar is hidden for a guest the display's shape (guest %@, " in decide,
           '"ios32: the host\'s status bar is shown again (%@)"' in decide),
          (True, True, True, True, False, True, True))
    said = _swift_member(src, "    private func sayWhatUIKitDid(hidden: Bool, in w: UIWindow) {")
    check("...and a second later what UIKit did is said: the scene's bar, its frame, and the asks of the overlay",
          (decide.rstrip().endswith("sayWhatUIKitDid(hidden: next, in: w)\n    }"),
           "let later = Timer(timeInterval: 1, repeats: false)" in said,
           "RunLoop.main.add(later, forMode: .common)" in said,
           "m?.isStatusBarHidden == true" in said, "m?.statusBarFrame ?? .zero" in said,
           "GuestControls.overlayAsked - before" in said),
          (True, True, True, True, True, True))
    tick = _swift_member(src, "    private func place(_ w: UIWindow) {")
    again = _swift_member(src, "    func reconsiderTheHostsBar() {")
    model = read_source("ios32/LauncherModel.swift")
    boot = model[model.index("Ios32Runtime.setStatusBarHandler { _ in"):][:400]
    check("...asked at every tick and as soon as the guest changes its word, from one measure of each",
          ("GuestTransition.measuringOnce(w) {\n            decideTheHostsBar(w)\n            dressTheHostsBar(w)\n"
           "            placeTheControls(w)\n        }" in tick,
           "GuestTransition.measuringOnce(w) {\n            decideTheHostsBar(w)\n            dressTheHostsBar(w)\n"
           "        }" in again,
           "GuestChromeWindow.shared.controls.reconsiderTheHostsBar()" in boot,
           "guard Ios32Runtime.isRunning() else { return }" in boot),
          (True, True, True, True))
    once = _swift_member(src, "    static func measuringOnce(_ w: UIWindow, _ body: () -> Void) {")
    inner = _swift_member(src, "    private static func hostInsets(_ w: UIWindow) -> (insets: UIEdgeInsets, "
                               "screen: CGSize)? {")
    check("...which a tick measures once, the shape and the safe area, and nothing outside one",
          ("tick = (guestShape(), ObjectIdentifier(scene), hostInsets(in: scene))" in once,
           "defer { tick = nil }" in once,
           "if let tick { return tick.shape }" in _swift_member(src, "    static func guestShape() -> GuestShape? {"),
           "if let tick, tick.scene == ObjectIdentifier(scene) { return tick.host }" in inner),
          (True, True, True, True))
    why = _swift_member(src, "    static func whyTheHostsBarIsShown(_ w: UIWindow)")
    check("...from the guest's screen, its turn and word, the scene's whole size, the fit and the switch -- never "
          "the safe area",
          ("let display = screenSize(w)" in why, "guard let shape = guestShape() else" in why,
           "HostStatusBar.whyShown(guest: shape.screen, turned: shape.turned, display: display," in why,
           "automaticFit: fit == .automatic, kept: hostBarKept)" in why,
           "safeArea" in why or "hostInsets" in why or "Insets" in why,
           'environment["IOS32_HOST_STATUS_BAR"] == "shown"' in src),
          (True, True, True, True, False, True))
    shape = _swift_member(src, "    static func guestShape() -> GuestShape? {")
    check("the guest's shape is the runtime's while it runs, and the launcher's reading before",
          ("if Ios32Runtime.isRunning() {" in shape,
           "return GuestShape(screen: told, turned: Ios32Runtime.guestTurnsItself(),\n"
           "                                  showsItsBar: Ios32Runtime.guestShowsTheStatusBarNow(),\n"
           "                                  behindBars: Ios32Runtime.guestDrawsBehindItsBars(),\n"
           "                                  pad: Ios32Runtime.guestIsPad(),\n"
           "                                  style: Ios32Runtime.guestStatusBarStyleNow())" in shape,
           shape.rstrip().endswith("return shapeBeforeTheBoot\n    }")),
          (True, True, True))
    launch = model[model.index("    func launch(_ app: Ios32AppEntry, then: (() -> Void)?) {"):]
    launch = launch[:launch.index("\n    }\n")]
    stop = model[model.index("    func stop(then: (() -> Void)?) {"):]
    stop = stop[:stop.index("\n    }\n")]
    # Worked out by one function, which a restart asks at the same point of
    # its own start (check_a_restart_goes_straight_to_the_launch_card).
    preboot = _swift_member(model, "    private func shapeBeforeTheBoot(of app: Ios32AppEntry) -> "
                                   "GuestTransition.GuestShape? {")
    check("...worked out before the running app is set, from the screen it will be told and its plist; none for "
          "a phone app told its room; forgotten after the pop unless the next session's",
          (_in_order(launch, "GuestTransition.shapeBeforeTheBoot = self.shapeBeforeTheBoot(of: app)",
                     "withAnimation(.easeOut(duration: GuestTransition.duration)) { self.running = app }"),
           "expandedForThisDevice && screen == .automatic && !app.runsAsPad\n            ? nil" in preboot,
           "screen: LaunchIndicatorWindow.screenItIsTold(in: app.directory, pad: app.runsAsPad)," in preboot,
           "showsItsBar: !Ios32Runtime.guestHidesTheStatusBar(for: app)," in preboot,
           "behindBars: Ios32Runtime.guestDrawsBehindItsBars(for: app)," in preboot,
           "pad: app.runsAsPad," in preboot and "style: Ios32Runtime.guestStatusBarStyle(for: app))" in preboot,
           "if self.running == nil {\n                GuestTransition.shapeBeforeTheBoot = nil\n"
           "                GuestTransition.giveTheListItsBarBack()\n            }" in stop
           and _in_order(stop, "Ios32Runtime.stop()", "GuestTransition.giveTheListItsBarBack()"),
           "let want = screenItIsTold(names, pad: pad)" in src),
          (True, True, True, True, True, True, True, True))
    # Turned as the runtime turns it: +guestTurnsItself is +orientationsFor: naming a landscape (past the
    # switch and a screen that follows its orientation, which lies the same way), and never how the device
    # is held, which is what HostOrientation.mask(for:) asks.
    rotation = read_source("core/host/guest_runtime/runtime_rotation.mm")
    turns = rotation[rotation.index("+ (BOOL)guestTurnsItself {"):]
    turns = turns[:turns.index("\n}\n")]
    check("...turned as the runtime turns it, by +orientationsFor: naming a landscape, never by how the device "
          "is held",
          ("turned: !Ios32Runtime.orientations(for: app).isDisjoint(with: .landscape)," in preboot,
           "HostOrientation" in preboot,
           "[self orientationsFor:(g_session ? g_session->app : nil)];\n"
           "    return (mask & UIInterfaceOrientationMaskLandscape) != 0;" in turns),
          (True, False, True))
    # And the screen by the runtime's own two rules.
    info = read_source("core/host/guest_runtime/guest_info.mm")
    told = _swift_member(src, "    private static func screenItIsTold(_ names: [String], pad: Bool) -> CGSize {")
    check("...the screen it will be told by the runtime's own two rules: an iPad's for one that runs as an iPad, "
          "568 points for a bundle with a 568-point launch image",
          ('let tall = names.contains { $0.hasSuffix("-568h@2x.png") }' in told,
           "let want = pad ? CGSize(width: 768, height: 1024)\n"
           "            : CGSize(width: 320, height: tall ? 568 : 480)" in told,
           'if ([name hasSuffix:@"-568h@2x.png"]) return YES;' in info,
           'if (guestRunsAsPad(directory)) {' in info and 'upright = "768x1024";' in info,
           'upright = guestSupports568(directory) ? "320x568" : "320x480";' in info),
          (True, True, True, True, True))
    chrome = src[src.index("final class GuestChromeWindow {"):]
    show = _swift_member(chrome, "    func show(named title: String, onStop: @escaping () -> Void,")
    hide = _swift_member(chrome, "    func hide() {")
    give = _swift_member(src, "    static func giveTheListItsBarBack() {")
    stopped = _swift_member(src[src.index("final class GuestControls: ObservableObject {"):], "    func stop() {")
    check("the bar is measured before the overlay may hide it, and given back to the list as the overlay goes",
          (_in_order(show, "GuestTransition.noteTheBar(scene)", "let host = GuestOverlayHost(rootView: overlay)"),
           _in_order(hide, "window = nil", "GuestTransition.giveTheListItsBarBack()"),
           "for w in launcherRoots() { w.rootViewController?.setNeedsStatusBarAppearanceUpdate() }" in give,
           "hidesStatusBar = false" in stopped),
          (True, True, True, True))
    room = _swift_member(src, "    private static func room(_ w: UIWindow) -> CGRect {")
    devices = _swift_member(src, "    static func devicesRoom(_ w: UIWindow) -> HostStatusBar.Room? {")
    bar = _swift_member(src, "    private static func statusBarBand(_ scene: UIWindowScene) -> CGFloat {")
    check("a guest the display's shape is fitted into its device's room, asked before the old rule, from the "
          "launcher window's insets and the bar's height when shown",
          (_in_order(room, "if let device = devicesRoom(w)?.rect { return whole(device) }",
                     "if controlsOverlap(w), let safe = safeArea(w)"),
           "insets: HostStatusBar.Insets(top: e.top, left: e.left, bottom: e.bottom, right: e.right)," in devices,
           "band: statusBarBand(scene), guest: shape.screen, turned: shape.turned, display: host.screen," in devices,
           "guestShowsItsBar: shape.showsItsBar, automaticFit: fit == .automatic, kept: hostBarKept)" in devices,
           "let frame = scene.statusBarManager?.statusBarFrame ?? .zero\n"
           "        let now = frame.width >= frame.height ? frame.height : 0" in bar,
           "if now > 0 { bandSeen = now }" in bar, "return max(now, bandSeen)" in bar),
          (True, True, True, True, True, True, True))
    roots = src[src.index("    static func adoptGuestRoots() {"):]
    roots = roots[:roots.index("    private final class SafeAreaCancelled {")]
    check("...and a root's cancellation is measured again when the scene's insets change under it",
          ("let sceneInsets = hostSafeAreaInsets(w)" in roots,
           "last.frame == w.frame, last.transform == w.transform,\n               last.scene == sceneInsets," in roots,
           "applied: vc.additionalSafeAreaInsets.less(bar), scene: scene," in roots
           and "takeBackTheSafeArea(of: vc, view: rootView, in: w, scene: sceneInsets)" in roots),
          (True, True, True))
    dress = _swift_member(src, "    private func dressTheHostsBar(_ w: UIWindow) {")
    lay = _swift_member(chrome, "    func layTheBand(_ look: HostStatusBar.Look?, height: CGFloat) {")
    check("the host's bar laid over a guest's own takes the era's look: only there, its text told to UIKit when "
          "it changes, the band laid at the bar's height under everything and taking no touch",
          ("if let room, let shape, room.barOverTheGuest {\n"
           "            look = HostStatusBar.look(behindBars: shape.behindBars, pad: shape.pad, style: shape.style)"
           in dress,
           "GuestChromeWindow.shared.layTheBand(look, height: look == nil ? 0 : GuestTransition.eraBandHeight(w))"
           in dress,
           _in_order(dress, "if look != barLook {", "barLook = look",
                     "w.rootViewController?.setNeedsStatusBarAppearanceUpdate()"),
           "guard let w = window, let look, look.band != .none, height > 0 else {\n"
           "            if !band.isHidden { band.isHidden = true }\n            return\n" in lay,
           "let frame = CGRect(x: 0, y: 0, width: w.bounds.width, height: height)" in lay,
           "if band.superview !== w { w.insertSubview(band, at: 0) }" in show,
           "v.isUserInteractionEnabled = false" in chrome,
           "band.isHidden = true" in hide, "barLook = nil" in stopped,
           "} else if room.barTooTall {" in dress),
          (True, True, True, True, True, True, True, True, True, True))
    era = _swift_member(src, "    static func eraBandHeight(_ w: UIWindow) -> CGFloat {")
    check("...the band the guest's own bar as drawn, placed by the window's own arithmetic, across the width "
          "through a turn, half see-through for a translucent style",
          ("let f = fitted(w, have: shape.screen, turning: shape.turned)" in era,
           "HostStatusBar.eraBandHeight(pictureTop: f.centre.y - extent.height * f.scale / 2,\n"
           "                                           scale: f.scale, hostBar: statusBarBand(w))" in era,
           "v.autoresizingMask = [.flexibleWidth]" in chrome,
           "case .translucentBlack: colour = UIColor.black.withAlphaComponent(0.5)" in lay),
          (True, True, True, True))
    # Whether the bar follows the guest at all, which is the gate for every question put to the guest about
    # its bar: told to the runtime as it changes, from the shape alone, asked once as it starts to follow,
    # and taken back at the end of a session.
    check("whether the bar follows the guest is the shape alone, told to the runtime as it changes, asked once "
          "as it starts, and taken back when the session ends",
          ("let follows = HostStatusBar.follows(guest: shape.screen, turned: shape.turned, display: display,\n"
           "                                            automaticFit: fit == .automatic, kept: hostBarKept)" in why,
           "if asked.follows != barFollowsTheGuest {\n            barFollowsTheGuest = asked.follows\n"
           "            Ios32Runtime.setHostBarFollowsTheGuest(asked.follows)\n"
           "            if asked.follows { Ios32Runtime.askTheGuestAboutItsStatusBar() }\n        }" in decide,
           _in_order(decide, "if asked.follows != barFollowsTheGuest {", "let next = asked.why == nil"),
           "if barFollowsTheGuest {\n            barFollowsTheGuest = false\n"
           "            Ios32Runtime.setHostBarFollowsTheGuest(false)" in stopped),
          (True, True, True, True))
    debugging = " ".join(read_source("docs/debugging.md").split())
    uikit = " ".join(read_source("docs/uikit.md").split())
    check("the switch and the lines are in the debugging notes, the rule in the UIKit notes",
          ("`IOS32_HOST_STATUS_BAR=shown`" in debugging,
           "the host's status bar is hidden for a guest the display's shape" in debugging,
           "is placed as on its device" in debugging,
           "the guest hides its status bar now" in debugging,
           "the guest's controllers hide its status bar now" in debugging,
           "a second after the host's status bar was to be hidden" in debugging,
           "is drawn as the era's" in debugging,
           "prefersStatusBarHidden" in uikit and "childViewControllerForStatusBarHidden" in uikit),
          (True, True, True, True, True, True, True, True))


@tier("anywhere")
def check_the_settings_offer_what_the_device_has() -> None:
    """Settings offers no switch that changes nothing, and none for what was given up.

    Haptics chooses between the vibrate sound and the Taptic Engine, and an iPad or
    the simulator has no Taptic Engine: there the section is left out, and a
    saved Taptic -- which can arrive with a phone's backup -- is answered as
    the vibrate sound. ProMotion is gone, the switch and the Info.plist key
    that unlocked the panel both: a guest's display link is capped at sixty,
    which is what every one of these apps was written for and what a 120 Hz
    panel would otherwise double. The choice of threads is gone from it too, and the
    cooperative arm it chose with it (what a pump does now is
    check_a_turn_lent_from_inside_a_pump_comes_back's).
    """
    print("\nthe settings offer what the device has")
    model = launcher_model()
    view = launcher_view()
    haptics = model[model.index("enum Haptics: Int, CaseIterable, Identifiable {"):]
    haptics = haptics[:haptics.index("\n}\n")]
    check("Taptic is offered only where Core Haptics says the hardware plays it",
          ("import CoreHaptics\n" in model,
           "    static let tapticAvailable = CHHapticEngine.capabilitiesForHardware().supportsHaptics\n"
           in haptics,
           "        if Haptics.tapticAvailable {\n            hapticsSection\n        }\n" in view,
           view.count("hapticsSection")),
          (True, True, True, 2))
    check("...and a saved Taptic without it is the vibrate sound, and not a change the reset button offers",
          ("        self == .taptic && Self.tapticAvailable ? .taptic : .vibration\n" in model,
           "            && (haptics == .vibration || !Haptics.tapticAvailable)\n" in model),
          (True, True))
    plists = [read_source(p) for p in ("ios32/Info.plist", "ios32/Info-JIT.plist")]
    swift = "".join(read_source(f"ios32/{n}") for n in
                    ("SettingsModel.swift", "SettingsSections.swift", "LauncherModel.swift", "LauncherView.swift",
                     "GuestChrome.swift"))
    catalog = read_source("ios32/Localizable.xcstrings")
    runtime = read_source("core/host/guest_runtime.h") + read_source("core/include/ios32/objc_bridge.h")
    check("ProMotion is gone: no key that unlocks the panel, no switch, no word of it in the catalog",
          (["CADisableMinimumFrameDurationOnPhone" in p for p in plists],
           "proMotion" in swift or "ProMotion" in swift, "ProMotion" in catalog,
           "ProMotionAllowed" in runtime),
          ([False, False], False, False, False))
    body = read_source("core/src/bridge/objc_bridge/msgsend_body_3.mm")
    cap = body[body.index("        if ((cs.flags & CachedSel::kDisplayRate) && !stret) {"):]
    cap = cap[:cap.index("        // -[AVCaptureVideoDataOutput setSampleBufferDelegate:queue:], turned round.")]
    check("...and a guest's display link is capped at sixty whatever it asks, on every device",
          ("fps = (asked <= 0 || asked > 60) ? 60 : asked;" in cap,
           "fps = 60 / (asked < 1 ? 1 : asked);" in cap,
           "                [(CADisplayLink*)link setPreferredFramesPerSecond:fps];\n" in cap,
           cap.count("returnToGuest(interpreter, 0);"), "Allowed()" in cap),
          (True, True, True, 1, False))
    launch = read_source("core/host/guest_runtime/runtime_launch.mm")
    encodings = read_source("core/src/bridge/objc_bridge/encodings.mm")
    check("the choice of threads is gone from Settings, and no switch is left in the environment either",
          ("hreading" in view or "並行実行" in catalog, "Threading" in model,
           "hostThreads:" in runtime or "hostThreads:" in launch,
           "setGuestHostThreads" in runtime + launch + encodings,
           "IOS32_GUEST_THREADS" in encodings + launch),
          (False, False, False, False, False))


@tier("anywhere")
def check_a_placement_compares_sizes_nearly() -> None:
    """A window whose bounds drifted by a rounding error is not resized.

    One 320x568 window read 320x567.99999999999989 after a frame was set under
    the fitting transform; the settle after the launch resized it, laid the
    guest out again, and its second -layoutSubviews raised.
    """
    print("\na placement compares sizes nearly")
    src = read_source("ios32/GuestChrome.swift")
    check("place, slipped and layout compare the window's size within a hundredth of a point",
          ("!nearly(w.bounds.size, want)" in src and src.count("!nearly(w.bounds.size, want)") == 3,
           "w.bounds.size != want" in src,
           "abs(a.width - b.width) < 0.01 && abs(a.height - b.height) < 0.01" in src),
          (True, False, True))


@tier("anywhere")
def check_a_settled_root_is_not_measured_again() -> None:
    """The safe-area cancellation is not re-measured over an unmoved window.

    Re-measuring zeroes it and lays the window out, which is a layout of the
    guest's at the safe area it was never meant to see. A guest that loads its
    game in -layoutSubviews loads it again and raises.
    """
    print("\na settled root is not measured again")
    src = read_source("ios32/GuestChrome.swift")
    body = src[src.index("static func adoptGuestRoots() {"):]
    body = body[:body.index("private final class SafeAreaCancelled {")]
    skip = body.index("if let last = safeAreaCancelled.object(forKey: vc),")
    zero = body.index("vc.additionalSafeAreaInsets = forItsBar(vc)")
    check("adoptGuestRoots skips a root whose window has not moved, before zeroing its cancellation",
          (skip < zero, "last.frame == w.frame, last.transform == w.transform," in body,
           "NSMapTable<UIViewController, SafeAreaCancelled>.weakToStrongObjects()" in src),
          (True, True, True))


@tier("anywhere")
def check_a_window_without_a_root_has_no_safe_area() -> None:
    """A guest window with no root view controller answers a safe area of zero.

    A window with a root has its root's insets cancelled in adoptGuestRoots. A
    window without one has no controller to carry a cancellation: its views
    take their insets from the window, whose own are whatever part of it lies
    outside the scene's safe area and move when the window or the scene does.
    A view whose safe area changes is marked for layout, which is a
    -layoutSubviews an app of iPhone OS 2 was never sent. One that starts its
    whole game there, and names its orientation while it launches, was laid
    out a second time when the scene turned under it after the launch, opened
    a second sound device, got none, and exited.

    So the window answers zero for itself from before it is first placed.
    This reads the Swift; the launcher is not built here, and whether UIKit
    asks a window through the getter that is replaced is what a simulator has
    to show -- the code logs once if a view was given a safe area anyway, and
    that line is checked for too.
    """
    print("\na window without a root has no safe area")
    src = read_source("ios32/GuestChrome.swift")
    fn = src[src.index("static func keepRootlessWindowsOutOfTheSafeArea() {"):]
    fn = fn[:fn.index("\n    }\n")]
    check("-[UIWindow safeAreaInsets] is replaced once, around the original",
          ("let getter = #selector(getter: UIView.safeAreaInsets)" in fn,
           "class_getInstanceMethod(UIWindow.self, getter)" in fn,
           "class_replaceMethod(UIWindow.self, getter, imp_implementationWithBlock(answer)," in fn,
           "return original(window, getter)" in fn,
           0 <= fn.find("if !safeAreaAnswerInstalled {")
           < fn.find("safeAreaAnswerInstalled = true") < fn.find("class_replaceMethod(")),
          (True, True, True, True, True))
    check("zero for a window of the guest's that has no root, and for no other",
          ("if window.rootViewController == nil,\n"
           "                   autoreleasepool(invoking: { seen.contains(window) }) { return .zero }"
           in fn,
           "for w in Ios32Runtime.guestWindows() {" in fn,
           "if !safeAreaLessWindows.contains(w) { safeAreaLessWindows.add(w) }" in fn,
           "NSHashTable<UIWindow>.weakObjects()" in src),
          (True, True, True, True))
    # The getter runs inside any layout, a guest's send's included, and the
    # placing inside the guest's -makeKeyAndVisible; a weak table reads back
    # what it finds as a retain and an autorelease, into the guest's pool
    # otherwise.
    check("...the table asked and written in pools of its own",
          ("autoreleasepool {\n"
           "                if !safeAreaLessWindows.contains(w) { safeAreaLessWindows.add(w) }\n"
           "            }" in fn),
          True)
    fit = src[src.index("static func fitNewWindows(mayResize: Bool) {"):]
    fit = fit[:fit.index("\n    }\n")]
    settle = src[src.index("static func settleGuestWindows() {"):]
    settle = settle[:settle.index("\n    }\n")]
    check("a window is seen before it is first placed, and before a settle moves it",
          (0 <= fit.find("keepRootlessWindowsOutOfTheSafeArea()") < fit.find("place(w, resizing: mayResize)"),
           0 <= settle.find("keepRootlessWindowsOutOfTheSafeArea()")
           < settle.find("GuestChromeWindow.shared.fitToScreen()")
           < settle.find("place(w, resizing: true)")),
          (True, True))
    check("a view given a safe area all the same is said, once",
          ("$0.next === w && $0.safeAreaInsets != .zero" in fn,
           "safeAreaLeftSaid = true" in fn,
           "a guest window with no root answers no safe area, and its %@ has one" in fn),
          (True, True, True))
    check("...unless IOS32_ROOTLESS_SAFE_AREA=0",
          ("guard rootlessWindowsHaveNoSafeArea else { return }" in fn,
           'environment["IOS32_ROOTLESS_SAFE_AREA"] != "0"' in src,
           "`IOS32_ROOTLESS_SAFE_AREA=0`" in read_source("docs/debugging.md")),
          (True, True, True))


@tier("anywhere")
def check_a_launch_that_turns_the_loop_is_settled_there() -> None:
    """A launch that never returns still has its windows settled.

    An engine of the iPhone OS 2 years runs its whole game inside
    -applicationDidFinishLaunching:, turning the main run loop itself, so
    `launch` returns when the session ends. Everything that puts the guest's
    window the way round the app runs was below that return: one such game,
    whose Info.plist asks for a landscape, stood upright and unfitted in the
    middle of the landscape host and was played on its side.

    The first turn the guest takes of the main run loop inside its launch is
    already told to the launcher, for the card. The settle is made there too,
    by the function the return makes it with.

    The launcher is Swift and built by Xcode, so this is read.
    """
    print("\na launch that turns the loop is settled there")
    src = read_source("ios32/LauncherModel.swift")
    at = src.index("Ios32Runtime.setRunsInLaunchHandler {")
    handler = src[at:]
    handler = handler[:handler.index("\n        }\n")]
    # Before: the handler hid the card and did nothing else.
    check("the first turn inside the launch settles it, for the app that is running",
          ("guard let self, self.running === app, Ios32Runtime.isRunning() else { return }"
           in handler,
           handler.index("LaunchIndicatorWindow.hide()")
           < handler.index("settledAtItsTurn = true")
           < handler.index("self.settleTheLaunch(of: app)")),
          (True, True))
    settle = src[src.index("private func settleTheLaunch(of app: Ios32AppEntry) {"):]
    settle = settle[:settle.index("\n    }\n")]
    order = [settle.find(s) for s in (
        "starting = false",
        "HostOrientation.adopt(HostOrientation.mask(for: app))",
        "GuestTransition.settleGuestWindows()",
        "Ios32Runtime.layOutGuestWindows()",
        "DispatchQueue.main.asyncAfter(deadline: .now() + GuestTransition.duration) {")]
    check("the settle is the whole of what the return owed, in its order",
          (min(order) >= 0, order == sorted(order)), (True, True))
    # The return makes it through the same function and nowhere else, so
    # there is one settle to keep right; and a launch settled at its turn that
    # comes back with its session over is not settled again -- the host has
    # been given back to the list by then, and adopting the app's orientation
    # again would turn the list.
    boot = src[src.index("let ok = Ios32Runtime.launch(app,"):
               src.index("private func settleTheLaunch(of app: Ios32AppEntry) {")]
    check("the return settles through the same function, and nowhere else",
          (boot.count("settleTheLaunch(of: app)"),
           "GuestTransition.settleGuestWindows()" in boot,
           "Ios32Runtime.layOutGuestWindows()" in boot,
           "HostOrientation.adopt(" in boot),
          (1, False, False, False))
    over = boot.index("if settledAtItsTurn, !(running === app && Ios32Runtime.isRunning()) {")
    check("...after a failed launch has been turned away, and not for a session that ended inside it",
          boot.index("guard ok else {") < over < boot.index("settleTheLaunch(of: app)")
          and re.sub(r"\s+", " ", boot[over:over + 160]).startswith(
              "if settledAtItsTurn, !(running === app && Ios32Runtime.isRunning()) { "
              "then?() return }"), True)


@tier("anywhere")
def check_an_adopted_root_is_told_which_way_up() -> None:
    """A controller the launcher makes its window's root is told the turn.

    The era's rotation callbacks are sent by the bridge, when the guest asks
    a controller for its -view. A game can give its controller a view with
    -setView:, add that view to its window by reference and never send
    -view; the launcher adopted the controller as the window's root and
    nobody told it anything. Its -willAnimateRotationToInterfaceOrientation:
    is where it lines its touch receiver up with its GL picture, so the
    receiver stayed upright in a window laid the long side across and every
    press landed a quarter turn from the button it was aimed at. The window
    of the day told the controller of the first controller-backed view put
    into it, however the view came to be there.

    Read, because the launcher is Swift and the host has no UIKit to turn.
    """
    print("\nan adopted root is told which way up it is")
    src = read_source("ios32/GuestChrome.swift")
    body = src[src.index("static func adoptGuestRoots() {"):]
    body = body[:body.index("private final class SafeAreaCancelled {")]
    # Before: only a controller whose -view the guest sent was told the turn,
    # so one given its view with -setView: and adopted here heard nothing.
    told_way = body.find("Ios32Runtime.tellAdoptedRootWhichWayUp(vc)")
    runtime = read_source("core/host/guest_runtime.mm")
    at = runtime.find("+ (void)tellAdoptedRootWhichWayUp:(UIViewController*)controller {")
    entry = runtime[at:runtime.index("\n}\n", at)] if at >= 0 else ""
    sends = read_source("core/include/ios32/objc_bridge/sends_classes.h")
    check("the controller a window is given as its root is told which way up it is, as it is adopted",
          (body.index("w.rootViewController = vc") < told_way
           < body.index("for (i, v) in had.enumerated() where v.superview == nil {"),
           body.count("Ios32Runtime.tellAdoptedRootWhichWayUp(vc)"),
           "g_session->bridge->tellAdoptedRootWhichWayUp((__bridge void*)controller);" in entry,
           "void tellAdoptedRootWhichWayUp(void* controller) { "
           "tellControllerWhichWayUp(controller); }" in sends,
           "+ (void)tellAdoptedRootWhichWayUp:(UIViewController*)controller;"
           in read_source("core/host/guest_runtime.h")),
          (True, 1, True, True, True))
    # A view the guest turned itself is passed over before that, and is not
    # made the root or told.
    check("...and not a controller whose view carries the guest's own turn, which is no root",
          body.index("guard !carriesItsOwnTurn(sub) else {") < told_way, True)
    bridge = read_source("core/src/bridge/objc_bridge.mm")
    tell = bridge[bridge.index("void ObjCBridge::tellControllerWhichWayUp(void* receiver, bool came_again) {"):]
    tell = tell[:tell.index("tellDelegateWhichWayUp();")]
    check("...by the telling a -view send makes, which is once a controller between the two",
          (0 < tell.find("if (rotation_told_.count((const void*)receiver) && !came_again) return;")
           < tell.find("rotation_told_.insert((const void*)receiver);"),
           "if (![vc respondsToSelector:@selector(shouldAutorotateToInterfaceOrientation:)])" in tell),
          (True, True))


@tier("anywhere")
def check_a_gl_view_is_left_while_its_window_is_not_put_back() -> None:
    """A guest's GL view is not turned to a window the settle has yet to put back.

    A guest on an upright screen has an upright window, turned by the launcher
    where the host is turned. As the launcher hands that window a root
    controller, UIKit lays it out for its landscape scene, the long side
    across, and the next settle gives it the guest screen's shape again. In
    between the guest's upright GL view is the window's transpose, and
    turnToTheWindow laid it the long side across; a settle later it was
    upright again. A view that starts its engine's thread from
    -layoutSubviews was laid out twice where a device, whose window never
    left the upright shape, laid it out once, and raised starting the thread
    a second time. The bridge already waits the same state out before it
    turns a controller's view.

    Read, because the launcher is Swift and the host has no UIKit to turn.
    """
    print("\na GL view is left while its window is not put back")
    src = read_source("ios32/GuestChrome.swift")
    turn = src[src.index("private static func turnToTheWindow(_ v: UIView, in w: UIWindow) {"):]
    turn = turn[:turn.index("\n    }\n")]
    # Before: nothing asked what screen the guest was told, and a transpose of
    # the window was turned to it whatever state the window was in.
    told = turn.find("let told = Ios32Runtime.guestScreenSize()")
    leave = turn.find("if told.height > told.width, around.width > around.height + 0.5 {")
    left = turn[leave:turn.find("\n        }\n", leave)] if leave >= 0 else ""
    check("turnToTheWindow reads the screen the guest was told and returns where it is upright and the window the long side across",
          (0 <= told < leave, left.rstrip().endswith("return"), turn.count("guestScreenSize()")),
          (True, True, 1))
    check("...after a view that carries a turn, or stands under one, has been passed over",
          (0 <= turn.find("guard v.transform.isIdentity else { return }")
           < turn.find("if !a.transform.isIdentity { return }") < leave),
          True)
    check("...and before anything is noted on the view's layer or its frame is set",
          (0 <= leave < turn.find('forKey: "ios32TurnedFrom"'),
           0 <= leave < turn.find("v.frame = CGRect(origin: .zero, size: around)"),
           "v.frame =" in left, "setValue(" in left),
          (True, True, False, False))
    # The same state, as the bridge reads it before it turns a controller's view.
    bridge = read_source("core/src/bridge/objc_bridge.mm")
    tell = bridge[bridge.index("void ObjCBridge::tellControllerWhichWayUp(void* receiver, bool came_again) {"):]
    tell = tell[:tell.index("\nvoid ObjCBridge::noteRegistration(")]
    check("...which is the state tellControllerWhichWayUp waits out",
          "if (sh > sw && shape.width > shape.height + 0.5) {" in tell, True)
    runtime = read_source("core/host/guest_runtime.mm")
    at = runtime.index("+ (CGSize)guestScreenSize {")
    check("...the told screen being the screen override, and no size where there is none",
          ("const char* spec = screenOverride();" in runtime[at:runtime.index("\n}\n", at)],
           "return CGSizeZero;" in runtime[at:runtime.index("\n}\n", at)]),
          (True, True))


@tier("mac")
def check_a_view_with_its_own_turn_is_no_root() -> None:
    """A controller whose view the guest turned itself is not made its
    window's root.

    A game of the time made its own controller's view landscape by hand -- a
    square of 480x480 with a quarter turn on it, added to its upright key
    window -- and a library put its dashboard beside it the same way, 480x320
    turned. With the game's controller adopted as that window's root, UIKit
    transposed the window for what it took to be a landscape controller, and
    the settle that put the window back left the dashboard beside it 160x640
    and the prompt in it 640x160: an approval prompt whose buttons were
    outside their own view.

    And a view the guest turned and left the upright size of its window is
    given the window's size transposed as it is passed over, which is the
    other half of what a window of the day did for the controller it rotated
    and what adoption used to do by the way: a library's panel framed with
    the window's 320x480 and turned for the interface orientation stayed
    320x480, and its content, autoresized from an upright nib, hung off the
    bottom of the screen. Which views are owed that is one function in the
    core, asked through **m32run --turned-bounds**; the square and the
    480x320 dashboard above are not.

    Read, because the launcher is Swift.
    """
    print("\na view with its own turn is no root")
    src = read_source("ios32/GuestChrome.swift")
    body = src[src.index("static func adoptGuestRoots() {"):]
    body = body[:body.index("private final class SafeAreaCancelled {")]
    passed = body.index("guard !carriesItsOwnTurn(sub) else {")
    # Before: the first shown subview a controller owned was adopted, turned
    # or not.
    check("a controller's view that carries its own turn is passed over, before the window is given a root",
          body.index("guard let vc = sub.next as? UIViewController else { continue }")
          < passed < body.index("w.rootViewController = vc"), True)
    skip = body[passed:body.index("Ios32Runtime.quietGuestDisappearance(true)")]
    check("...and the views behind it are still looked at, the first of them marked",
          skip.index("passOverItsOwnTurn(sub, of: vc, first: !passedOne, in: w)")
          < skip.index("passedOne = true") < skip.index("continue"), True)
    told = src[src.index("private static func passOverItsOwnTurn("):]
    told = told[:told.index("\n    }\n")]
    check("...told it appeared, once, and only the one that would have been adopted",
          ("guard first, !toldOwnTurns.contains(view) else { return }" in told,
           told.index("toldOwnTurns.add(view)")
           < told.index("controller.beginAppearanceTransition(true, animated: false)")
           < told.index("controller.endAppearanceTransition()"),
           "private static let toldOwnTurns = NSHashTable<UIView>.weakObjects()" in src),
          (True, True, True))
    own = src[src.index("private static func carriesItsOwnTurn(_ v: UIView) -> Bool {"):]
    own = own[:own.index("\n    }\n")]
    check("the guest's own turn is a transform that is neither the bridge's nor the launcher's",
          ("!v.transform.isIdentity" in own,
           '(v.layer.value(forKey: "ios32EraTurned") as? Bool) != true' in own,
           "!turnedFurniture.contains(v)" in own),
          (True, True, True))
    # Before: passed over with its bounds as the guest framed it, 320x480
    # under a quarter turn, where adoption had left it 480x320.
    given = told[told.index("let transposed = Ios32Runtime.turnedBounds(of: view, in: w)"):]
    check("the one told is first given its window's size transposed, where the guest left that to the window",
          (told.index("toldOwnTurns.add(view)")
           < told.index("let transposed = Ios32Runtime.turnedBounds(of: view, in: w)")
           < told.index("if transposed != .zero {")
           < told.index("view.bounds = CGRect(origin: .zero, size: transposed)")
           < told.index("view.center = CGPoint(x: w.bounds.midX, y: w.bounds.midY)")
           < told.index("controller.beginAppearanceTransition(true, animated: false)"),
           given.count("view.bounds = "), given.count("view.center = ")),
          (True, 1, 1))
    runtime = read_source("core/host/guest_runtime.mm")
    asks = runtime[runtime.index(
        "+ (CGSize)turnedBoundsOfView:(UIView*)view inWindow:(UIWindow*)window {"):]
    asks = asks[:asks.index("\n}\n")]
    check("...which is the core's to say, of the view's transform and bounds, the window's bounds and the guest's orientation",
          (re.sub(r"\s+", " ", asks).count(
              "ios32::boundsOfAViewTurnedInItsWindow( t.a, t.b, t.c, t.d, t.tx, t.ty, "
              "had.width, had.height, around.width, around.height, "
              "ios32::hostInterfaceOrientation());"),
           "const CGAffineTransform t = view.transform;" in asks,
           "const CGSize had = view.bounds.size;" in asks,
           "const CGSize around = window.bounds.size;" in asks,
           "return to.transposed ? CGSizeMake(to.width, to.height) : CGSizeZero;" in asks,
           'getenv("IOS32_TURNED_BOUNDS")' in asks),
          (1, True, True, True, True, True))
    # The decision itself. A guest's quarter turn is made of floats, so the
    # cosine reads -4.4e-08; orientation 3 is LandscapeRight, a positive
    # quarter, and 4 LandscapeLeft, a negative one.
    quarter = "-4.3711388286737929e-08,1,-1,-4.3711388286737929e-08,0,0"
    back = "0,-1,1,0,0,0"
    asked = [
        # The panel: framed with the window's bounds, turned for the
        # orientation the guest is told it is in.
        f"{quarter}/320x480@320x480/3",
        f"{back}/320x480@320x480/4",
        "0,1,-1,0,0,0/768x1024@768x1024/3",
        "0,1,-1,0,0,0/320x479.99999999999994@320x480/3",
        # A view the guest gave landscape bounds itself, and a square it
        # turns inside the window: finished arrangements.
        f"{quarter}/480x320@320x480/3",
        f"{quarter}/480x480@320x480/3",
        # No turn, a half turn, a slant, a turn scaled or moved.
        "1,0,0,1,0,0/320x480@320x480/3",
        "-1,0,0,-1,0,0/320x480@320x480/3",
        "0.7071,0.7071,-0.7071,0.7071,0,0/320x480@320x480/3",
        "0,2,-2,0,0,0/320x480@320x480/3",
        "0,1,-1,0,10,0/320x480@320x480/3",
        # A turn that is not the interface's: the other landscape, and a
        # guest told it is upright.
        f"{quarter}/320x480@320x480/4",
        f"{back}/320x480@320x480/3",
        f"{quarter}/320x480@320x480/1",
        f"{quarter}/320x480@320x480/2",
        # A view of a size of its own, a window the launcher has already
        # laid the long side across, and a square window.
        f"{quarter}/300x400@320x480/3",
        f"{quarter}/480x320@480x320/3",
        f"{quarter}/480x480@480x480/3",
    ]
    r = subprocess.run([str(M32RUN), "--turned-bounds", *asked],
                       capture_output=True, text=True, timeout=30)
    got = {line.split("\t")[0]: line.split("\t")[1]
           for line in r.stdout.strip().splitlines() if "\t" in line}
    check("...and it is the view the guest turned for its orientation and left the upright window's size, and no other",
          [got.get(a) for a in asked],
          ["480x320", "480x320", "1024x768", "480x320",
           "kept", "kept",
           "kept", "kept", "kept", "kept", "kept",
           "kept", "kept", "kept", "kept",
           "kept", "kept", "kept"])


@tier("mac")
def check_a_guests_own_turn_comes_off_in_a_landscape_window() -> None:
    """A quarter turn the guest put on its window's content view comes off
    once the window is the long side across and the view has its bounds.

    A guest that was not rotated through a root controller made its view
    landscape by hand: the window's size transposed for its bounds, 480x320
    in a window of 320x480, and a quarter turn for the orientation the device
    reported. On a device the window stayed upright, and UIKit's turn of a
    controller that accepted the orientation set the view's transform to
    that very turn. A window the launcher has laid on the landscape screen
    is 480x320 itself: the guest's turn on top of that drew the menu on its
    side, a 320x320 corner of it in the window and a third of the glass
    black. Nothing took it off -- undoEraTurns knew only the turns the bridge
    marked, and the controller was passed over for the turn it carried.

    Now it comes off at the settle, before the roots are adopted, so the
    controller behind the view is adopted as any other is. Not for a guest
    that turns itself, whose window is turned as a whole. Which views are
    owed it is one function in the core, asked through **m32run
    --turn-too-many**; IOS32_TURN_TOO_MANY=0 keeps them all.

    Read, because the launcher is Swift.
    """
    print("\na guest's own turn comes off in a landscape window")
    src = read_source("ios32/GuestChrome.swift")
    settle = src[src.index("static func settleGuestWindows() {"):]
    settle = settle[:settle.index("\n    }\n")]
    fn = src[src.index("static func undoEraTurns() {"):]
    fn = fn[:fn.index("\n    }\n")]
    arm = fn[fn.index("if landscapeScreen, carriesItsOwnTurn(v), let holder = v.superview,"):]
    arm = arm[:arm.index("continue")]
    # Before: only a turn the bridge marked was looked at.
    check("the settle takes a guest's own quarter turn off its window's content, before the roots are adopted",
          (settle.index("place(w, resizing: true)") < settle.index("undoEraTurns()")
           < settle.index("adoptGuestRoots()"),
           "Ios32Runtime.turnOneTooMany(of: v, in: w) {" in arm,
           arm.index("Ios32Runtime.turnOneTooMany(of: v, in: w) {")
           < arm.index("v.transform = .identity")
           < arm.index("v.frame = CGRect(origin: .zero, size: around)"),
           fn.index("if landscapeScreen, carriesItsOwnTurn(v), let holder = v.superview,")
           < fn.index('if (v.layer.value(forKey: "ios32EraTurned") as? Bool) == true {')),
          (True, True, True, True))
    check("...only for a guest that does not turn itself, and only a turn of the guest's own",
          ("let landscapeScreen = !Ios32Runtime.guestTurnsItself()" in fn,
           "guard around.width > around.height else { continue }" in fn),
          (True, True))
    check("...and only the window's own subview, or what a holder the window's size contains",
          re.sub(r"\s+", " ", arm).count(
              "holder === w || (abs(holder.bounds.width - around.width) < 0.5 && "
              "abs(holder.bounds.height - around.height) < 0.5),"), 1)
    runtime = read_source("core/host/guest_runtime.mm")
    asks = runtime[runtime.index(
        "+ (BOOL)turnOneTooManyOfView:(UIView*)view inWindow:(UIWindow*)window {"):]
    asks = asks[:asks.index("\n}\n")]
    check("...which is the core's to say, of the view's transform and bounds and the window's bounds",
          (re.sub(r"\s+", " ", asks).count(
              "ios32::isAQuarterTurnOneTooMany(t.a, t.b, t.c, t.d, t.tx, t.ty, had.width, "
              "had.height, around.width, around.height)"),
           "const CGAffineTransform t = view.transform;" in asks,
           "const CGSize had = view.bounds.size;" in asks,
           "const CGSize around = window.bounds.size;" in asks),
          (1, True, True, True))
    # The decision itself. A guest's quarter turn is made of floats, so the
    # cosine reads -4.4e-08.
    quarter = "-4.3711388286737929e-08,1,-1,-4.3711388286737929e-08,0,0"
    back = "0,-1,1,0,0,0"
    asked = [
        # The view the guest made landscape by hand, in a window that is that
        # shape already; either quarter, a tablet's, and a window that has
        # been through a turn and back.
        f"{quarter}/480x320@480x320",
        f"{back}/480x320@480x320",
        "0,1,-1,0,0,0/1024x768@1024x768",
        "0,-1,1,0,0,0/1024x768@1024x768",
        f"{quarter}/480x320@479.99999999999994x319.99999999999994",
        # An upright window, which is the arrangement the guest finished, and
        # a square one.
        f"{quarter}/480x320@320x480",
        f"{quarter}/320x480@320x480",
        f"{quarter}/480x480@480x480",
        # The window's transpose, which unturnWindowOverlay and
        # turnWhatTheWindowKept answer for.
        f"{quarter}/320x480@480x320",
        # No turn, a slant, a half turn, a turn scaled or moved, a shear.
        "1,0,0,1,0,0/480x320@480x320",
        "0.7071,0.7071,-0.7071,0.7071,0,0/480x320@480x320",
        "-1,0,0,-1,0,0/480x320@480x320",
        "0,2,-2,0,0,0/480x320@480x320",
        "0,1,-1,0,10,0/480x320@480x320",
        "0,1,1,0,0,0/480x320@480x320",
        # A view of a size of its own.
        f"{quarter}/300x200@480x320",
        f"{quarter}/480x300@480x320",
    ]
    r = subprocess.run([str(M32RUN), "--turn-too-many", *asked],
                       capture_output=True, text=True, timeout=30)
    got = {line.split("\t")[0]: line.split("\t")[1]
           for line in r.stdout.strip().splitlines() if "\t" in line}
    check("...and it is the quarter-turned view with the bounds of a window the long side across, and no other",
          [got.get(a) for a in asked], ["off"] * 5 + ["kept"] * (len(asked) - 5))
    env = dict(os.environ, IOS32_TURN_TOO_MANY="0")
    r = subprocess.run([str(M32RUN), "--turn-too-many", *asked],
                       capture_output=True, text=True, timeout=30, env=env)
    got = {line.split("\t")[0]: line.split("\t")[1]
           for line in r.stdout.strip().splitlines() if "\t" in line}
    check("...and IOS32_TURN_TOO_MANY=0 keeps every one",
          [got.get(a) for a in asked], ["kept"] * len(asked))


@tier("mac")
def check_a_root_view_turned_by_hand_is_level_in_a_landscape_window() -> None:
    """A root view the guest turned itself, level once its controller says yes.

    An engine's controller can read the status bar's orientation in -loadView
    and turn its GL view by hand: bounds the long side across, a quarter
    rotation, and a drawable made 480x320 on the spot. On its device that was
    the whole of it -- the window stayed upright, and UIKit's turn of the
    controller set the view's transform and bounds outright to that very
    arrangement.

    Here its plist names landscape alone, so the window is laid on the
    landscape screen, and today's UIKit keeps a root view to its window's
    frame: under a quarter turn that leaves the bounds upright, 320x480 turned
    inside 480x320. The controller's turn took a quarter turn off only where
    the bounds were the window's, called this one "turned already", and the
    480x320 drawable was drawn squeezed into an upright layer lying on its
    side -- with every button a quarter turn from where a press landed.

    The controller has accepted the landscape its window is in, so UIKit's
    turn is owed, and it set the transform outright: the view is level and
    has its holder's bounds. Which views is one function in the core, asked
    through **m32run --root-turn**. The launcher's settle still asks
    --turn-too-many, which keeps a transposed view: there it may be an
    overlay or furniture that is right as it is.
    """
    print("\na root view the guest turned by hand is level in a landscape window")
    src = read_source("core/src/bridge/objc_bridge.mm")
    fn = src[src.index("void ObjCBridge::tellControllerWhichWayUp(void* receiver, bool came_again) {"):]
    fn = fn[:fn.index("\nvoid ObjCBridge::noteRegistration(")]
    arm = fn[fn.index("} else if (screenFollowsOrientation() &&"):]
    arm = arm[:arm.index("NSLog(")]
    # Before: isAQuarterTurnOneTooMany was asked here, and a transposed view
    # was "turned already".
    check("the controller's turn asks which turns UIKit's own wrote over, and levels the view to its holder",
          ("isARootTurnUIKitSetOutright(" in arm,
           "isAQuarterTurnOneTooMany(" in arm,
           "view.transform = CGAffineTransformIdentity;" in arm,
           "view.frame = holder.bounds;" in arm,
           fn.index("if (!asks(vc, @selector(shouldAutorotateToInterfaceOrientation:), want))")
           < fn.index("isARootTurnUIKitSetOutright(")),
          (True, False, True, True, True))
    runtime = read_source("core/host/guest_runtime.mm")
    asks = runtime[runtime.index(
        "+ (BOOL)turnOneTooManyOfView:(UIView*)view inWindow:(UIWindow*)window {"):]
    asks = asks[:asks.index("\n}\n")]
    check("...and the settle's question is the one it was",
          ("ios32::isAQuarterTurnOneTooMany(" in asks,
           "isARootTurnUIKitSetOutright" in asks),
          (True, False))
    quarter = "-4.3711388286737929e-08,1,-1,-4.3711388286737929e-08,0,0"
    back = "0,-1,1,0,0,0"
    asked = [
        # The window's transpose under a quarter turn, either quarter, a
        # tablet's, and a window that has been through a turn and back.
        f"{quarter}/320x480@480x320",
        f"{back}/320x480@480x320",
        f"{quarter}/768x1024@1024x768",
        f"{quarter}/320x480@479.99999999999994x319.99999999999994",
        # And what --turn-too-many takes off already: the window's bounds.
        f"{quarter}/480x320@480x320",
        "0,-1,1,0,0,0/1024x768@1024x768",
        # An upright window, either way round, and a square one.
        f"{quarter}/480x320@320x480",
        f"{quarter}/320x480@320x480",
        f"{quarter}/480x480@480x480",
        # No turn, a slant, a half turn, a turn scaled or moved, a shear.
        "1,0,0,1,0,0/320x480@480x320",
        "0.7071,0.7071,-0.7071,0.7071,0,0/320x480@480x320",
        "-1,0,0,-1,0,0/320x480@480x320",
        "0,2,-2,0,0,0/320x480@480x320",
        "0,1,-1,0,10,0/320x480@480x320",
        "0,1,1,0,0,0/320x480@480x320",
        # A view of a size of its own.
        f"{quarter}/200x300@480x320",
        f"{quarter}/320x460@480x320",
        f"{quarter}/300x480@480x320",
    ]
    r = subprocess.run([str(M32RUN), "--root-turn", *asked],
                       capture_output=True, text=True, timeout=30)
    got = {line.split("\t")[0]: line.split("\t")[1]
           for line in r.stdout.strip().splitlines() if "\t" in line}
    check("...which is a quarter turn on the bounds of a window the long side across or on their transpose, and no other",
          [got.get(a) for a in asked], ["off"] * 6 + ["kept"] * (len(asked) - 6))
    r = subprocess.run([str(M32RUN), "--turn-too-many", *asked[:4]],
                       capture_output=True, text=True, timeout=30)
    got = {line.split("\t")[0]: line.split("\t")[1]
           for line in r.stdout.strip().splitlines() if "\t" in line}
    check("...while the settle keeps the transpose, as it did",
          [got.get(a) for a in asked[:4]], ["kept"] * 4)
    env = dict(os.environ, IOS32_TURN_TOO_MANY="0")
    r = subprocess.run([str(M32RUN), "--root-turn", *asked],
                       capture_output=True, text=True, timeout=30, env=env)
    got = {line.split("\t")[0]: line.split("\t")[1]
           for line in r.stdout.strip().splitlines() if "\t" in line}
    check("...and IOS32_TURN_TOO_MANY=0 keeps every one",
          [got.get(a) for a in asked], ["kept"] * len(asked))


@tier("mac")
def check_the_upright_screen_as_a_frame_keeps_a_landscape_view() -> None:
    """A root view given the upright screen as its frame stays landscape.

    A landscape guest from before iOS 8 on the landscape screen is still told
    the upright rectangle by -[UIScreen bounds]. One lays its root view out
    with `self.view.frame = [[UIScreen mainScreen] bounds]` whenever it is
    rotated or laid out. On a device that changed nothing: the window was
    upright, the view lay in it under UIKit's quarter turn with bounds the
    long side across, and the upright rectangle is the box it already filled.
    Here the window is the long side across itself, so the frame stood the
    view upright in it, 320x568 in 568x320: the engine sized its screen from
    those bounds and the window showed the corner the two shapes share, the
    right of the glass black. The launcher's corrections were undone by the
    guest's next layout.

    The send is answered with the view at its holder's bounds and middle. The
    decision is one function in the core, asked through **m32run
    --upright-frame**.
    """
    print("\nthe upright screen as a frame keeps a landscape root view")
    src = read_source("core/src/bridge/objc_bridge.mm")
    arm = src[src.index("    if (embedded_ && !super && !stret && (cs.flags & CachedSel::kWindowFrame) &&\n"
                        "        sel_name[0] == 's' && screenFollowsOrientation() && screenBoundsUpright() &&"):]
    arm = arm[:arm.index("    if (embedded_ && !super && (cs.flags & CachedSel::kWindowFrame) &&\n"
                         "        [NSThread isMainThread] &&\n"
                         "        std::find(guest_windows_.begin(), guest_windows_.end(), (void*)receiver) !=")]
    flat = re.sub(r"\s+", " ", arm)
    check("only a -setFrame: on the landscape screen with upright screen bounds, and not a window's",
          ("sel_name[0] == 's' && screenFollowsOrientation() && screenBoundsUpright() &&" in arm,
           "![(id)receiver isKindOfClass:[UIWindow class]]) {" in arm,
           "bool screenBoundsUpright() { return g_screen_bounds_upright; }" in src),
          (True, True, True))
    check("...only the window's content view, with no transform, given the holder's transpose at the origin",
          ("const bool content = holder && window && (holder == window || "
           "(fabs(holder.bounds.size.width - window.bounds.size.width) < 0.5 && "
           "fabs(holder.bounds.size.height - window.bounds.size.height) < 0.5));" in flat,
           "if (content && CGAffineTransformIsIdentity(view.transform) &&" in arm,
           "fabs(x) < 0.5 && fabs(y) < 0.5 &&" in arm,
           "isTheUprightScreenOfALandscapeHolder(fw, fh, holder.bounds.size.width, "
           "holder.bounds.size.height)) {" in flat),
          (True, True, True, True))
    check("...which is given its holder's bounds and middle, not a frame, outside the section",
          ("b.size = around.size;" in arm,
           arm.index("HostCall outside(*this);") < arm.index("view.bounds = b;")
           < arm.index("view.center = CGPointMake(CGRectGetMidX(around), CGRectGetMidY(around));")
           < arm.index("returnToGuest(interpreter, 0);"),
           "view.frame =" not in arm and ".frame = " not in arm),
          (True, True, True))
    asked = [
        # The upright screen in a holder the long side across: a 4-inch
        # phone's and a 3.5-inch one's.
        "320x568@568x320",
        "320x480@480x320",
        # The holder's own size; an upright holder; a width of the guest's
        # own; the application frame less its status bar.
        "568x320@568x320",
        "320x568@320x568",
        "300x568@568x320",
        "320x548@568x320",
    ]
    r = subprocess.run([str(M32RUN), "--upright-frame", *asked],
                       capture_output=True, text=True, timeout=30)
    got = {line.split("\t")[0]: line.split("\t")[1]
           for line in r.stdout.strip().splitlines() if "\t" in line}
    check("...and it is the holder's exact transpose in a landscape holder, and no other",
          [got.get(a) for a in asked], ["turned"] * 2 + ["kept"] * 4)


@tier("mac")
def check_a_level_root_view_answers_the_upright_box() -> None:
    """A root view UIKit turned on a device answers -frame as its upright box.

    Before iOS 8 a window never turned: it stayed the upright screen, and the
    root controller's view lay in it under UIKit's quarter turn with bounds
    the long side across. -frame of a view under a transform is its bounding
    box, so that view read {0, 0, 320, 480} where its bounds read
    {0, 0, 480, 320}. A guest handed the landscape screen has a window that is
    the long side across itself and the view level in it, so the two were one
    rectangle. A game can make its landscape bitmap from the frame with the
    sides swapped, as it had to on a device; here that made an upright
    bitmap, 320 pixels to the row, copied row for row into a store 480 to the
    row, and each screen showed its left 320 columns sheared across the glass.

    The send is answered with the upright box for a controller's own view that
    is the content of its window, level, with its holder's bounds and middle.
    The geometry is one function in the core, asked through **m32run
    --content-frame**; IOS32_UPRIGHT_ROOT_FRAME=0 is the arm of it where every
    view reads as UIKit reads it.
    """
    print("\na level root view answers the upright box as its frame")
    src = read_source("core/src/bridge/objc_bridge.mm")
    head = ("    if (embedded_ && !super && stret && (cs.flags & CachedSel::kWindowFrame) &&\n"
            "        sel_name[0] == 'f' && screenFollowsOrientation() && screenBoundsUpright() &&")
    arm = src[src.index(head):]
    arm = arm[:arm.index("    if (embedded_ && !super && !stret && (cs.flags & CachedSel::kWindowFrame) &&\n"
                         "        sel_name[0] == 's' && screenFollowsOrientation() && screenBoundsUpright() &&")]
    flat = re.sub(r"\s+", " ", arm)
    condition = arm[:arm.index(") {\n")]
    check("only a -frame on the landscape screen with upright screen bounds, written to the caller's buffer",
          (src.count(head),
           "memory_.isWritable(cpu.r[0]) && memory_.isWritable(cpu.r[0] + 15)" in flat,
           "memory_.writeBytes(cpu.r[0], r, sizeof answered.r);" in arm),
          (1, True, True))
    check("...from any thread: judged on the main one, with no main thread asked for first",
          ("[NSThread isMainThread]" not in condition,
           "if ([NSThread isMainThread]) { judge(); } else { runOnMainThread(judge); }" in flat),
          (True, True))
    check("...only a controller's own view, not a window, with no transform",
          ("if (![asked isKindOfClass:[UIView class]] || [asked isKindOfClass:[UIWindow class]]) return;"
           in flat,
           "if (!holder || !window || !CGAffineTransformIsIdentity(view.transform)) return;" in arm,
           "class_getMethodImplementation([UIView class], @selector(nextResponder));" in flat,
           "if (![owner isKindOfClass:[UIViewController class]]) return;" in arm),
          (True, True, True, True))
    check("...that is the content of its window: in it, or its root controller's in a holder its size",
          ("const bool content = holder == window || (window.rootViewController == owner && "
           "aHolderIsItsWindowsSize(holder.bounds.size.width, holder.bounds.size.height, "
           "window.bounds.size.width, window.bounds.size.height));" in flat,
           "if (!content) return;" in arm),
          (True, True))
    # The last of the first three is the moment the host's turn is on its way:
    # the holder level already, the window's own bounds still upright.
    holders = ["480x320@480x320", "1024x768@1024x768", "480x320@320x480",
               "480x300@480x320", "240x160@480x320", "480x320@320x568"]
    r = subprocess.run([str(M32RUN), "--content-holder", *holders],
                       capture_output=True, text=True, timeout=30)
    check("...which is the same size whichever way up the window's bounds are yet",
          [line.split("\t")[-1] for line in r.stdout.strip().splitlines()],
          ["its window's"] * 3 + ["another's"] * 3)
    check("...with its holder's bounds and middle, which one function says",
          ("theUprightBoxOfALevelContentView(b.width, b.height, around.size.width, "
           "around.size.height, c.x - CGRectGetMidX(around), c.y - CGRectGetMidY(around), found.r)"
           in flat,
           'getenv("IOS32_UPRIGHT_ROOT_FRAME")' in src),
          (True, True))
    setter = src[src.index("    // And the upright screen given as its frame to the content view of a\n"):]
    setter = setter[:setter.index("sel_name[0] == 's' && screenFollowsOrientation()")]
    check("...and the -setFrame: beside it no longer says -frame is left to UIKit",
          ("-frame is left to" in setter, "writes back what it read changes nothing" in
           re.sub(r"\s*//\s*", " ", setter)),
          (False, True))
    asked = [
        # A level view with its landscape holder's bounds: a 3.5-inch phone's,
        # a 4-inch one's and an iPad's.
        "480x320@480x320",
        "568x320@568x320",
        "1024x768@1024x768",
        # An upright holder; a view a status bar shorter than its holder; an
        # upright view in a landscape holder; one moved off the middle.
        "320x480@320x480",
        "480x300@480x320",
        "320x480@480x320",
        "480x320@480x320+0,10",
    ]
    want = ["upright 320x480 at 0,0", "upright 320x568 at 0,0", "upright 768x1024 at 0,0"] + \
           ["UIKit's"] * 4

    def answers(switch: str | None) -> list[str | None]:
        env = {k: v for k, v in os.environ.items() if k != "IOS32_UPRIGHT_ROOT_FRAME"}
        if switch is not None:
            env["IOS32_UPRIGHT_ROOT_FRAME"] = switch
        r = subprocess.run([str(M32RUN), "--content-frame", *asked],
                           capture_output=True, text=True, timeout=30, env=env)
        got = {line.split("\t")[0]: line.split("\t")[1]
               for line in r.stdout.strip().splitlines() if "\t" in line}
        return [got.get(a) for a in asked]

    check("...the holder's transpose at the origin for those, and UIKit's answer for the rest",
          answers(None), want)
    check("...and IOS32_UPRIGHT_ROOT_FRAME=0 leaves every one of them to UIKit",
          answers("0"), ["UIKit's"] * len(asked))


@tier("anywhere")
def check_a_turned_view_keeps_its_shape_through_a_resize() -> None:
    """Resizing a guest window leaves the turned views in it as they are.

    A resize runs each subview's autoresizing mask, and for a view under a
    rotation that is done on its frame and divided back through the turn: a
    480x320 view turned a quarter, in a window going from 480x320 to 320x480,
    came out 640x160. Whoever turned a view placed it, and its mask was
    written for the view upright.

    Read, because the launcher is Swift.
    """
    print("\na turned view keeps its shape through a resize")
    src = read_source("ios32/GuestChrome.swift")
    turn = src[src.index("private static func turnWhatTheWindowKept("):]
    turn = turn[:turn.index("\n    }\n")]
    # Before: the frame was set straight, with every mask in the window live.
    # It is the only place a guest window is given a size here -- the other
    # frames this file sets are the launcher's own windows' -- so the one line
    # inside the hold is all of them.
    check("the settle's resize is made with the turned views held",
          (re.sub(r"\s+", " ", turn).count(
              "holdingItsTurnedViews(w, and: turnedForTheUprightWindow(w, to: want)) "
              "{ w.frame = CGRect(origin: .zero, size: want) }"),
           src.count("w.frame = CGRect(origin: .zero, size: want)")),
          (1, 1))
    body = src[src.index(
        "private static func holdingItsTurnedViews(_ w: UIWindow, but rooted: UIView? = nil, and turned: UIView? = nil,"):]
    body = body[:body.index("\n    }\n")]
    check("the turned subviews are found before the resize, the root's view apart",
          "let held = (w.subviews.filter { !$0.transform.isIdentity && $0 !== root && $0 !== rooted }" in body
          and body.index("let held = ") < body.index("        resize()\n"),
          True)
    check("...their masks are off while the window changes size, and put back after",
          body.index("for h in held { h.view.autoresizingMask = [] }")
          < body.index("        resize()\n")
          < body.index("h.view.autoresizingMask = h.mask"), True)
    check("...and the bounds and the centre are put back where they moved all the same",
          ("if h.view.bounds != h.bounds { h.view.bounds = h.bounds }" in body,
           "if h.view.center != h.centre { h.view.center = h.centre }" in body),
          (True, True))


_ROOTS_TURN_SWIFT = r"""// Written by tests/checks/launcher.py,
// check_a_root_view_the_bridge_turned_keeps_its_shape_as_its_window_is_laid_across:
// GuestChrome's turnedForTheUprightWindow and holdingItsTurnedViews, cut from
// ios32/GuestChrome.swift, on Mac Catalyst's UIKit, with a plain view for a window.
import UIKit

final class PlainWindow: UIView { var rootViewController: UIViewController? }
typealias UIWindow = PlainWindow
extension UIView {
    var plainWindow: PlainWindow? { superview as? PlainWindow ?? superview?.plainWindow }
}
@MainActor enum GuestTransition {
//@@CUT@@
    static func lay(_ w: UIWindow, to want: CGSize) {
        holdingItsTurnedViews(w, and: turnedForTheUprightWindow(w, to: want)) { w.frame = CGRect(origin: .zero, size: want) }
    }
}

@MainActor func run() {
    let upright = CGSize(width: 320, height: 480), across = CGSize(width: 480, height: 320)
    func laid(_ what: String, marked: Bool, bounds: CGSize, from was: CGSize, to want: CGSize) {
        let w = PlainWindow(frame: CGRect(origin: .zero, size: was)), root = UIViewController()
        let v = UIView(frame: CGRect(origin: .zero, size: bounds))
        v.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        v.transform = CGAffineTransform(rotationAngle: .pi / 2)
        v.center = CGPoint(x: 160, y: 240)
        if marked { v.layer.setValue(true, forKey: "ios32EraTurned") }
        root.view = v
        // As UIKit has it, in a holder of its own.
        let holder = UIView(frame: w.bounds)
        holder.autoresizingMask = v.autoresizingMask
        holder.addSubview(v)
        w.addSubview(holder)
        w.rootViewController = root
        GuestTransition.lay(w, to: want)
        print("\(what) | \(Int(v.bounds.width.rounded()))x\(Int(v.bounds.height.rounded()))"
            + (v.autoresizingMask == holder.autoresizingMask ? "" : " another mask"))
    }
    laid("turned by the bridge", marked: true, bounds: across, from: upright, to: across)
    laid("turned by the app", marked: false, bounds: across, from: upright, to: across)
    laid("of another size", marked: true, bounds: CGSize(width: 480, height: 300), from: upright, to: across)
    laid("given the upright shape back", marked: true, bounds: across, from: across, to: upright)
    laid("the upright size under its turn", marked: true, bounds: upright, from: upright, to: across)
}
MainActor.assumeIsolated { run() }
"""


@tier("mac")
def check_a_root_view_the_bridge_turned_keeps_its_shape_as_its_window_is_laid_across() -> None:
    """The root's view with the bridge's quarter turn has the landscape size still once its window has it.

    UIKit keeps a root's view to its window by its frame, and under a quarter
    turn that is the bounds transposed. A game that names no orientation gave
    its root to a window its main nib had shown; the view, turned 480x320 in an
    upright window, came out 320x480 as the window was laid across, was not
    known again by undoEraTurns, which goes by the size, and the game lay on its
    side for good.
    """
    print("\na root view the bridge turned keeps its shape as its window is laid across")
    chrome = read_source("ios32/GuestChrome.swift")
    cut = "\n".join(_swift_member(chrome, f"    {how} static func {name}(") for how, name in (
        ("private", "holdingItsTurnedViews"), ("private", "turnedForTheUprightWindow"),
        ("nonisolated private", "nearly"))).replace("v.window ===", "v.plainWindow ===")
    why, said = _run_swift_on_catalyst(_ROOTS_TURN_SWIFT.replace("//@@CUT@@", cut))
    check("the hold builds and runs with Mac Catalyst's UIKit", why, "")
    check("the view the bridge turned is as it was, with its mask", said.get("turned by the bridge"), "480x320")
    # The same UIKit makes it the other shape by its mask alone.
    check("...and one the app turned itself, or of another size, is UIKit's to size",
          [said.get(k) for k in ("turned by the app", "of another size")], ["320x480", "320x460"])
    # A game that sets the bar to the other landscape has its window turned as a
    # whole, the view still turned in it: UIKit had laid it across in passing.
    check("...the bridge's is held as the window is given the upright shape back, and at the landscape size alone",
          [said.get(k) for k in ("given the upright shape back", "the upright size under its turn")],
          ["480x320", "160x640"])


_UPRIGHT_PAGE_SWIFT = r"""// Written by tests/checks/launcher.py,
// check_an_upright_page_over_a_landscape_game_has_its_window_upright: GuestChrome's
// layUnderPages with what it asks, and HostFollow's turnBackAfterAPage, cut from
// ios32/GuestChrome.swift and ios32/Ios32App.swift, on Mac Catalyst's UIKit, with a plain
// view for a window and what the runtime answers written down.
import UIKit

final class PlainWindow: UIView { var rootViewController: UIViewController? }
typealias UIWindow = PlainWindow
final class PlainScene { var interfaceOrientation = UIInterfaceOrientation.landscapeLeft }
final class Presents: UIViewController {
    var presents: UIViewController?
    override var presentedViewController: UIViewController? { presents }
}
enum Landscape: Int {
    case right = 3
    case left = 4
    init?(interface: Int) { self.init(rawValue: interface) }
//@@LANDSCAPE@@
}
@MainActor enum Ios32Runtime {
    static var windows: [PlainWindow] = [], screen = CGSize.zero, says = true, told = 1, heard: [String] = []
    static func guestWindows() -> [PlainWindow] { windows }
    static func guestScreenSize() -> CGSize { screen }
    static func guestSaysUprightOverItsLandscape() -> Bool { says }
    static func guestInterfaceOrientation() -> Int { told }
    static func guestTurnsItself() -> Bool { false }
    static func turnOneTooMany(of: UIView, in: PlainWindow) -> Bool { false }
    static func guestIs(backInItsLandscape to: Int) { heard.append("told \(to)"); told = to }
}
@MainActor enum GuestTransition {
    static func isPlaced(_ w: UIWindow) -> Bool { true }
    static func staysUpright(_ w: UIWindow) -> Bool { false }
    static func guestsTurn(of w: UIWindow) -> CGAffineTransform? { nil }
    static func carriesItsOwnTurn(_ v: UIView) -> Bool { false }
    static var placed = 0
    static func place(_ w: UIWindow, resizing: Bool) {
        placed += 1
        let s = Ios32Runtime.screen
        let want = isUnderAPage(w) ? CGSize(width: s.height, height: s.width) : s
        holdingItsTurnedViews(w, and: turnedForTheUprightWindow(w, to: want)) { w.frame = CGRect(origin: .zero, size: want) }
    }
//@@CHROME@@
}
@MainActor enum HostFollow {
    static func guestSetItsDevice(to: Int) { Ios32Runtime.heard.append("turned \(to)") }
    static func tick(_ scene: PlainScene) -> String {
        Ios32Runtime.heard = []
        turnBackAfterAPage(scene)
        return Ios32Runtime.heard.isEmpty ? "nothing" : Ios32Runtime.heard.joined(separator: ", ")
    }
//@@FOLLOW@@
}

@MainActor func stands(_ v: UIView) -> String {
    let t = v.transform
    return "\(Int(v.bounds.width.rounded()))x\(Int(v.bounds.height.rounded())) "
        + (t.isIdentity ? "level" : t.b > 0.99 ? "clockwise" : t.b < -0.99 ? "anticlockwise" : "askew")
        + " at \(Int(v.center.x.rounded())),\(Int(v.center.y.rounded()))"
}

@MainActor func run() {
    func game(_ long: CGFloat, rooted: Bool = true) -> (PlainWindow, UIView, Presents) {
        let across = CGRect(x: 0, y: 0, width: long, height: 320)
        let w = PlainWindow(frame: across), root = Presents(), v = UIView(frame: across)
        v.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        if rooted {
            root.view = v
            // As UIKit has it, in a holder of its own.
            let holder = UIView(frame: across)
            holder.autoresizingMask = v.autoresizingMask
            holder.addSubview(v)
            w.addSubview(holder)
            w.rootViewController = root
        } else {
            w.addSubview(v)
        }
        Ios32Runtime.windows = [w]
        Ios32Runtime.screen = across.size
        Ios32Runtime.says = true
        return (w, v, root)
    }
    func page(_ frame: CGRect) -> UIView { UIView(frame: frame) }
    let upright = CGRect(x: 0, y: 0, width: 320, height: 480)
    func seen(_ w: PlainWindow, _ v: UIView) -> String { "\(Int(w.bounds.width))x\(Int(w.bounds.height)), \(stands(v))" }

    for (name, long, rooted, landscape) in [("a root", 480.0, true, Landscape.right), ("a root, the other way", 480.0, true, .left),
                                            ("a taller screen", 568.0, true, .right), ("a view of its own", 480.0, false, .left)] {
        let (w, v, _) = game(CGFloat(long), rooted: rooted)
        let p = page(upright)
        w.addSubview(p)
        let up = GuestTransition.layUnderPages(landscape)
        print("\(name), under | \(up) \(seen(w, v)); page \(stands(p))")
        GuestTransition.placed = 0
        print("\(name), still | \(GuestTransition.layUnderPages(landscape)) \(seen(w, v)) \(GuestTransition.placed)")
        p.removeFromSuperview()
        print("\(name), gone | \(GuestTransition.layUnderPages(landscape)) \(seen(w, v))")
    }
    func left(_ what: String, _ change: (PlainWindow, UIView, Presents) -> Void) {
        let (w, v, root) = game(480)
        change(w, v, root)
        print("\(what) | \(GuestTransition.layUnderPages(.right)) \(seen(w, v))")
    }
    left("the bar says a landscape") { w, _, _ in w.addSubview(page(upright)); Ios32Runtime.says = false }
    left("hidden") { w, _, _ in let p = page(upright); p.isHidden = true; w.addSubview(p) }
    left("clear") { w, _, _ in let p = page(upright); p.alpha = 0; w.addSubview(p) }
    left("turned by the app") { w, _, _ in
        let p = page(upright); p.transform = CGAffineTransform(rotationAngle: .pi / 2); w.addSubview(p)
    }
    left("in the middle") { w, _, _ in w.addSubview(page(upright.offsetBy(dx: 80, dy: 0))) }
    left("below the screen") { w, _, _ in w.addSubview(page(upright.offsetBy(dx: 0, dy: 480))) }
    left("above the screen") { w, _, _ in w.addSubview(page(upright.offsetBy(dx: 0, dy: -480))) }
    left("narrower") { w, _, _ in w.addSubview(page(CGRect(x: 0, y: 0, width: 200, height: 480))) }
    left("no taller than the landscape") { w, _, _ in w.addSubview(page(CGRect(x: 0, y: 0, width: 320, height: 320))) }
    left("presented") { w, _, root in
        let shown = UIViewController()
        shown.view = UIView(frame: upright)
        root.presents = shown
        let holder = page(upright)
        holder.addSubview(shown.view)
        w.addSubview(holder)
    }

    let (own, half, _) = game(480, rooted: false)
    half.transform = CGAffineTransform(rotationAngle: .pi)
    own.addSubview(page(upright))
    _ = GuestTransition.layUnderPages(.right)
    print("a game turned by the app | \(stands(half))")

    // The host's part, a tick at a time.
    let (w, _, _) = game(480), p = page(upright), scene = PlainScene()
    var said = [HostFollow.tick(scene)]
    w.addSubview(p)
    said.append(HostFollow.tick(scene))
    scene.interfaceOrientation = .portrait
    said.append(HostFollow.tick(scene))
    p.removeFromSuperview()
    said.append(HostFollow.tick(scene))
    said.append(HostFollow.tick(scene))
    print("the host | \(said.joined(separator: "; "))")
    // One that says portrait with no page of the kind.
    Ios32Runtime.told = 1
    print("no page | \(HostFollow.tick(scene))")
    // One that sets its bar itself as it takes the page out.
    Ios32Runtime.told = 1
    w.addSubview(p)
    _ = HostFollow.tick(scene)
    p.removeFromSuperview()
    Ios32Runtime.told = 3
    print("the app says so itself | \(HostFollow.tick(scene))")
}
MainActor.assumeIsolated { run() }
"""


@tier("mac")
def check_an_upright_page_over_a_landscape_game_has_its_window_upright() -> None:
    """A game's window lies upright for as long as a page made for the upright one is in it, and the host is turned back after.

    A publisher's network page is 320x480 and goes straight into a landscape
    game's window, with the status bar set upright. On an iPhone 5 the bar
    turned nothing (tools/devprobe, fw.bar.page): the window was upright all
    along, the game's view turned inside it, and the person turned the device
    for the page and back. Here the window lay the long side across in a host
    turned upright: the page hung off its end, and the game stayed a strip
    across the upright screen once the page had gone, for it says nothing more.
    """
    print("\nan upright page over a landscape game has its window upright")
    chrome, app = read_source("ios32/GuestChrome.swift"), read_source("ios32/Ios32App.swift")
    cut = "\n".join(_swift_member(chrome, f"    {how}static func {name}(") for how, name in (
        ("", "isUnderAPage"), ("private ", "isAnUprightPage"), ("", "layUnderPages"), ("", "undoEraTurns"),
        ("private ", "holdingItsTurnedViews"), ("private ", "turnedForTheUprightWindow"),
        ("nonisolated private ", "nearly")))
    kept = "".join(re.findall(r"    private static var (?:pageWasUp|lastLandscape) = .*\n", app))
    follow = kept + _swift_member(app, "    private static func turnBackAfterAPage(").replace("UIWindowScene", "PlainScene")
    turn = re.search(r"    var uikitsTurn: CGFloat .*\n", read_source("ios32/Landscape.swift")).group(0)
    why, said = _run_swift_on_catalyst(_UPRIGHT_PAGE_SWIFT.replace("//@@CHROME@@", cut)
                                       .replace("//@@FOLLOW@@", follow).replace("//@@LANDSCAPE@@", turn))
    check("the rule builds and runs with Mac Catalyst's UIKit", why, "")
    for name, long, way in (("a root", 480, "clockwise"), ("a root, the other way", 480, "anticlockwise"),
                            ("a taller screen", 568, "clockwise"), ("a view of its own", 480, "anticlockwise")):
        lies = f"true 320x{long}, {long}x320 {way} at 160,{long // 2}"
        check(f"{name}: the window is upright, the game turned in it at its own size and the page level",
              [said.get(f"{name}, {k}") for k in ("under", "still", "gone")],
              [lies + "; page 320x480 level at 160,240", lies + " 0", f"false {long}x320, {long}x320 level at {long // 2},160"])
    left = "false 480x320, 480x320 level at 240,160"
    others = ("the bar says a landscape", "hidden", "clear", "turned by the app", "in the middle", "below the screen",
              "above the screen", "narrower", "no taller than the landscape", "presented")
    check("what is no such page leaves the window as it lies",
          {k: said.get(k) for k in others}, {k: left for k in others})
    check("a view the app turned itself keeps its turn", said.get("a game turned by the app"), "480x320 askew at 240,160")
    check("the host is turned back once, to the landscape it was in, as the page goes",
          said.get("the host"), "nothing; nothing; nothing; told 4, turned 4; nothing")
    check("...and not for an app that sets its bar itself, or that had no page up",
          [said.get(k) for k in ("the app says so itself", "no page")], ["nothing", "nothing"])
    screen = _swift_member(chrome, "    private static func screenAround(_ w: UIWindow)")
    check("a window under a page is given the upright screen, like one kept upright",
          "staysUpright(w) || isUnderAPage(w) ? CGSize(width: want.height, height: want.width) : want" in screen, True)
    tick = _swift_member(app, "    static func tick() {")
    check("it is asked at every tick, after a turn of the scene is told",
          _in_order(tick, "sceneTurned()", "allow(scene)", "turnBackAfterAPage(scene)"), True)
    check("...and forgotten with the session", "pageWasUp = false" in _swift_member(app, "    static func end() {"), True)
    runtime = read_source("core/host/guest_runtime.mm")
    says = runtime[runtime.index("+ (BOOL)guestSaysUprightOverItsLandscape {"):]
    says = says[:says.index("\n}\n")]
    check("the app has the landscape screen, has said portrait, and is from before iOS 6",
          [part in says for part in ("g_declared_mask == UIInterfaceOrientationMaskPortrait",
                                     "ios32::hostInterfaceOrientation() == UIInterfaceOrientationPortrait",
                                     "ios32::guestLinkedSdkTold() < 6.0", "ios32::screenFollowsOrientation()",
                                     "![self guestTurnsItself]")], [True] * 5)
    back = runtime[runtime.index("+ (void)guestIsBackInItsLandscape:"):]
    back = back[:back.index("\n}\n")]
    check("told its landscape again, it is heard when it next says portrait",
          _in_order(back, "g_declared_mask = static_cast<UIInterfaceOrientationMask>(1u << landscape);",
                    "ios32::noteTheGuestWasTurnedTo((int)landscape);"), True)


@tier("anywhere")
def check_the_launchers_root_is_under_the_guests_windows() -> None:
    """While a guest runs, the launcher's own window is below every one of its.

    The root paints the black behind a running guest, opaque and to every
    edge, and it was a window at UIWindowLevelNormal: a guest window below
    that level was under the black. A library of the iPhone OS 3 years shows
    its dashboard in a window at UIWindowLevelNormal - 1 and slides the app's
    own window away to uncover it; the dashboard was adopted, fitted, key and
    drawn into, and the screen was black.

    Read, because the launcher is Swift and its windows are UIKit's: m32run
    has neither a UIWindow nor a scene to stack one in.
    """
    print("\nthe launcher's root is under the guest's windows")
    h = read_source("core/include/ios32/host_windows.h")
    m = re.search(r"Ios32LauncherRootWindowLevel\(void\)\s*\{\s*"
                  r"return UIWindowLevelNormal\s*-\s*(\d+);", h)
    depth = int(m.group(1)) if m else 0
    # Below the one level under normal a guest is known to use, by more than
    # the levels UIKit names reach the other way; and a number with a
    # neighbour below it, which is what lets the root go under a guest that
    # names this level itself.
    check("the root's level in a session is far below UIWindowLevelNormal - 1",
          depth > 2000, True)
    check("...and finite, with a number one below it",
          (bool(m), float(-depth) - 1 < float(-depth)), (True, True))

    src = read_source("ios32/GuestChrome.swift")

    def body(of: str) -> str:
        text = src[src.index(of):]
        return text[:text.index("\n    }\n")]

    push = body("static func push(from icon: CGRect?, completion: @escaping () -> Void) {")
    check("the push lowers the root, before any window of the session is placed",
          "lowerLauncherRoot()" in push
          and push.index("lowerLauncherRoot()") < push.index("let windows = sliding()"),
          True)
    lower = body("static func lowerLauncherRoot() {")
    check("...to the level the header names, and only downwards",
          re.sub(r"\s+", " ", lower).count(
              "let level = Ios32LauncherRootWindowLevel() for w in launcherRoots() "
              "where w.windowLevel.rawValue > level.rawValue { w.windowLevel = level }"),
          1)
    check("...unless IOS32_ROOT_UNDER_GUEST=0",
          ("guard rootGoesUnderGuest else { return }" in lower,
           'environment["IOS32_ROOT_UNDER_GUEST"] != "0"' in src,
           "`IOS32_ROOT_UNDER_GUEST=0`" in read_source("docs/debugging.md")),
          (True, True, True))
    restore = body("static func restoreLauncherRoot() {")
    check("the restore puts it back at UIWindowLevelNormal, whatever the switch says",
          ("w.windowLevel = .normal" in restore, "rootGoesUnderGuest" in restore),
          (True, False))
    roots = body("private static func launcherRoots() -> [UIWindow] {")
    check("the root is told from the guest's windows and from the launcher's three",
          ("!(w is GuestOverlayWindow)" in roots,
           "w.windowLevel.rawValue < Ios32LaunchingWindowLevel().rawValue" in roots,
           "!guests.contains(w)" in roots),
          (True, True, True))

    # Every session ends in LauncherModel.stop, or in startAgain for a
    # restart: they are the only callers of the runtime's stop, stop the only
    # one of the pop, and the push has one caller as well, so a lowered root
    # always has the restore ahead of it.
    model = read_source("ios32/LauncherModel.swift")
    again = _swift_member(model, "    private func startAgain(")
    swift = [read_source(f) for f in ("ios32/GuestChrome.swift", "ios32/LauncherModel.swift",
                                      "ios32/LauncherView.swift", "ios32/GuestCrawler.swift",
                                      "ios32/Ios32App.swift")]
    check("one push, one pop and two stops of the runtime in the whole launcher, the other a restart's",
          (sum(s.count("GuestTransition.push(") for s in swift),
           sum(s.count("GuestTransition.pop(") for s in swift),
           sum(s.count("Ios32Runtime.stop()") for s in swift),
           again.count("Ios32Runtime.stop()")),
          (1, 1, 2, 1))
    stop = model[model.index("    func stop(then: (() -> Void)?) {"):]
    stop = stop[:stop.index("\n    }\n")]
    check("every session's end restores the root, once the guest's windows are down",
          stop.index("GuestTransition.pop(to: to) {")
          < stop.index("Ios32Runtime.stop()")
          < stop.index("GuestTransition.restoreLauncherRoot()")
          < stop.index("then?()"), True)
    check("...unless the next session's push has lowered it already",
          "if self.running == nil { GuestTransition.restoreLauncherRoot() }" in stop, True)
    # A restart ends its session as stop's pop completes and starts the next
    # as launch's push begins, the root put back once the session is stopped
    # and lowered again for the next. check_a_restart_goes_straight_to_the_
    # launch_card runs it.
    check("...and a restart's end restores it before its next start lowers it",
          _in_order(again, "Ios32Runtime.stop()", "GuestTransition.restoreLauncherRoot()",
                    "GuestTransition.lowerLauncherRoot()"), True)
    check("...and nothing else moves the root",
          (sum(s.count("lowerLauncherRoot()") for s in swift),
           sum(s.count("restoreLauncherRoot()") for s in swift),
           again.count("lowerLauncherRoot()"), again.count("restoreLauncherRoot()")),
          (3, 3, 1, 1))

    keep = body("static func keepLauncherRootUnderGuest() {")
    check("a guest window shown lower still has the root moved under it",
          ("let under = lowered ? level - 1 : root.windowLevel.rawValue" in keep,
           "if lowered, level <= root.windowLevel.rawValue, under < level {" in keep,
           "root.windowLevel = UIWindow.Level(rawValue: under)" in keep),
          (True, True, True))
    allowed = ("root.windowLevel = UIWindow.Level(rawValue: under)",
               "w.windowLevel = level", "w.windowLevel = .normal",
               "w.windowLevel = Ios32ChromeWindowLevel()",
               "w.windowLevel = Ios32LaunchingWindowLevel()")
    check("...and no level is set but the root's and the launcher's own two",
          [line.strip() for s in swift for line in s.splitlines()
           if re.search(r"\bwindowLevel\s*=[^=]", line) and line.strip() not in allowed],
          [])
    check("...a window that is under the root all the same is said to be",
          re.sub(r'"\s*\+\s*"', "", keep).count(
              "ios32: a guest window at level %g is shown at or under the "
              "launcher's root at level %g and is covered by it; no crawl "
              "should ever say this"), 1)
    check("each window shown is looked at, and each settle",
          ("keepLauncherRootUnderGuest()" in body("static func fitNewWindows(mayResize: Bool) {"),
           "keepLauncherRootUnderGuest()" in body("static func settleGuestWindows() {")),
          (True, True))

    reg = read_source("core/src/bridge/objc_bridge/camera_windows_register.mm")
    check("an adopted window's line says its level",
          'NSLog(@"ios32: adopted a %s of %.0fx%.0f at level %g%s",' in reg
          and "(double)w.windowLevel," in reg, True)


@tier("mac")
def check_a_guests_own_turn_takes_back_the_shape_its_view_had() -> None:
    """A view given its upright window's shape has its own back when the guest turns it.

    The launcher gives a view that is its window's transpose the window's
    shape (turnToTheWindow), which is right for a view the guest then leaves
    alone. A guest whose nib has a 1024x768 GL view at the middle of a
    768x1024 window turns that view a quarter itself, in its launch callback,
    after the launcher has reshaped it: the device's window was upright and
    nothing there reshaped a view, so the turn laid the landscape view over
    the window exactly. Turned in the window's shape it lay 1024x768 across
    the 768x1024 window, off to one side, a quarter of the window bare, with
    a picture drawn for the other shape.

    The launcher now keeps the shape the view had under a key of its own, in
    an upright window only, and the bridge looks at a guest's -setTransform:
    before it is forwarded: a quarter turn of a view that still has the
    window's shape gives it the kept shape back, centred at the middle of the
    window less the transform's own translation. **m32run
    --turn-takes-back-shape** says which transforms and views that is;
    IOS32_TURN_TAKES_BACK_SHAPE=0 answers no for all of them.

    The rest is read, because the launcher is Swift and the views are UIKit's.
    """
    print("\na guest's own turn takes back the shape its view had")
    back = ["0,1,-1,0/768x1024/1024x768@768x1024",
            "0,-1,1,0/768x1024/1024x768@768x1024",
            # A quarter as cos and sin of a float pi/2 give it.
            "-4.37e-08,1,-1,-4.37e-08/320x480/480x320@320x480"]
    kept = ["1,0,0,1/768x1024/1024x768@768x1024",        # the identity before the turn
            "-1,0,0,-1/768x1024/1024x768@768x1024",      # a half turn
            "0,2,-2,0/768x1024/1024x768@768x1024",       # a turn with a scale
            "0.7071,0.7071,-0.7071,0.7071/768x1024/1024x768@768x1024",
            "0,1,-1,0/480x320/320x480@320x480",          # the guest reshaped it since
            "0,1,-1,0/1024x768/768x1024@1024x768",       # a window the long side across
            "0,1,-1,0/768x1024/768x1024@768x1024",       # what was kept is no transpose
            "0,1,-1,0/480x480/480x480@480x480"]          # a square has no upright

    def asked(rows: list[str], **env: str) -> list[str | None]:
        base = {k: v for k, v in os.environ.items() if k != "IOS32_TURN_TAKES_BACK_SHAPE"}
        r = subprocess.run([str(M32RUN), "--turn-takes-back-shape", *rows],
                           capture_output=True, text=True, timeout=30, env={**base, **env})
        got = {line.split("\t")[0]: line.split("\t")[1]
               for line in r.stdout.strip().splitlines() if "\t" in line}
        return [got.get(row) for row in rows]

    check("a quarter turn of a view in the upright window's shape: its own shape back",
          asked(back), ["back"] * len(back))
    check("...and no other transform, view or window",
          asked(kept), ["kept"] * len(kept))
    check("IOS32_TURN_TAKES_BACK_SHAPE=0: every view is kept as the launcher shaped it",
          asked(back, IOS32_TURN_TAKES_BACK_SHAPE="0"), ["kept"] * len(back))
    check("...and the switch is in docs/debugging.md",
          "`IOS32_TURN_TAKES_BACK_SHAPE=0`" in read_source("docs/debugging.md"), True)

    src = read_source("ios32/GuestChrome.swift")
    turn = src[src.index("private static func turnToTheWindow(_ v: UIView, in w: UIWindow) {"):]
    turn = turn[:turn.index("\n    }\n")]
    keep = 'v.layer.setValue(NSValue(cgSize: inside), forKey: "ios32ShapedForItsWindow")'
    drop = 'v.layer.setValue(nil, forKey: "ios32ShapedForItsWindow")'
    check("the shape is kept before the frame is set, into an upright window only",
          (0 < turn.find("if around.height > around.width, v.superview === w {")
           < turn.find(keep) < turn.find("Ios32Runtime.aViewWasShapedForItsWindow()")
           < turn.find("} else {\n            " + drop)
           < turn.find("v.frame = CGRect(origin: .zero, size: around)")), True)
    check("...under a key of its own, which the renderer does not read",
          (turn.count('"ios32ShapedForItsWindow"'),
           "ios32ShapedForItsWindow" in read_source("core/src/metal_gl/api.mm")),
          (2, False))
    rot = read_source("core/host/guest_runtime/runtime_rotation.mm")
    check("...and the bridge is told one has been",
          ("+ (void)aViewWasShapedForItsWindow;" in read_source("core/host/guest_runtime.h"),
           "+ (void)aViewWasShapedForItsWindow {\n    ios32::aViewWasShapedForItsWindow();\n}"
           in rot), (True, True))

    send = read_source("core/src/bridge/objc_bridge/msgsend_body_3.mm")
    arm = send[send.index("g_ios32_shaped_for_window.load(std::memory_order_relaxed) &&"):]
    arm = arm[:arm.index("// A geometry with NaN in it")]
    check("a guest's -setTransform: of a view is looked at once a shape has been kept",
          ('strcmp(sel_name, "setTransform:") == 0 &&' in arm,
           'classDescendsFrom(receiverNativeClass(), objc_getClass("UIView"))) {' in arm,
           "Ios32AGuestTurnsAViewShapedForItsWindow(" in arm), (True, True, True))
    check("...with the six floats of its transform, two in the registers and four on the stack",
          ("const uint32_t words[6] = {cpu.r[2], cpu.r[3], memory_.read<uint32_t>(at)," in arm,
           "memory_.read<uint32_t>(at + 12)};" in arm,
           "CGAffineTransformMake(m[0], m[1], m[2], m[3], m[4], m[5])" in arm),
          (True, True, True))
    chrome = read_source("core/src/bridge/objc_bridge/run_loop_chrome.mm")
    fn = chrome[chrome.index(
        "void Ios32AGuestTurnsAViewShapedForItsWindow(id receiver, CGAffineTransform t) {"):]
    fn = fn[:fn.index("\n}\n")]
    check("the helper asks the function, for a view straight in a window",
          (0 < fn.find("if (!above || ![above isKindOfClass:[UIWindow class]]) return;")
           < fn.find("if (!aGuestTurnTakesBackItsShape(t.a, t.b, t.c, t.d,")), True)
    check("...drops what was kept as it is used, and unused once the guest has reshaped the view",
          fn.count("[layer setValue:nil forKey:kKept];"), 2)
    check("...and sets the bounds and the centre through UIView's own methods",
          ("class_getMethodImplementation([UIView class], @selector(setBounds:));" in fn,
           "class_getMethodImplementation([UIView class], @selector(setCenter:));" in fn,
           "CGPointMake(CGRectGetMidX(around) - t.tx, CGRectGetMidY(around) - t.ty);" in fn),
          (True, True, True))


_ROWS_WITH_THE_JIT = """\
not built | StikDebug installed | nothing | no button
not built | StikDebug not installed | nothing | no button
never | StikDebug installed | nothing | no button
never | StikDebug not installed | nothing | no button
waiting for a debugger | StikDebug installed | the picker, held at the interpreter | a button to stikdebug://enable-jit?bundle-id=jp.example.app&pid=4321
waiting for a debugger | StikDebug not installed | the picker, held at the interpreter | no button
waiting for a debugger that prepares the buffer | StikDebug installed | the picker, held at the interpreter | a button to stikdebug://enable-jit?bundle-id=jp.example.app&pid=4321&script-name=universal.js
waiting for a debugger that prepares the buffer | StikDebug not installed | the picker, held at the interpreter | no button
waiting while the buffer is made | StikDebug installed | the picker, held at the interpreter | no button
waiting while the buffer is made | StikDebug not installed | the picker, held at the interpreter | no button
ready | StikDebug installed | the picker | no button
ready | StikDebug not installed | the picker | no button
failed | StikDebug installed | nothing | no button
failed | StikDebug not installed | nothing | no button
"""
_ROWS_WITHOUT_THE_JIT = """\
not built | nothing
never | nothing
waiting for a debugger | the picker, held at the interpreter
waiting for a debugger that prepares the buffer | the picker, held at the interpreter
waiting while the buffer is made | the picker, held at the interpreter
ready | the picker
failed | nothing
"""


def _anywhere_in(data: bytes, word: str) -> bool:
    """Whether `word` is in `data` in any case, as ASCII or as UTF-16 of either order."""
    low = data.lower()
    return any(word.lower().encode(enc) in low for enc in ("ascii", "utf-16-le", "utf-16-be"))


@tier("local")
def check_the_button_that_opens_the_debugger_is_the_jit_builds() -> None:
    """A build with the JIT has a button that opens StikDebug, only while its JIT waits for a debugger and only where StikDebug is installed; a build without the JIT has nothing of it, nor the name.

    The JIT of a phone runs once a debugger has attached, and the app
    that does the attaching, StikDebug, takes a request from another app:
    stikdebug://enable-jit with the bundle's identifier and the process's
    number, and with script-name=universal.js where the debugger is to
    prepare the memory code runs from (TXM), which its attaching alone
    does not. So the build with the JIT has a button for it under the
    engine's picker, which is held at the interpreter while JIT waits.

    The button must not be anywhere it does not belong, and where it is
    is one function, JitState.enablerURL: an address for a JIT that is
    waiting for a debugger to come, where the system says StikDebug can be
    opened -- and nil, which is no button, for every other case. Not once
    the JIT is ready, by whatever means: the state is ready then and the
    row is the picker. Not while a debugger is attached and the buffer is
    being made. Not where the copy can never run a JIT, or failed. Not
    where StikDebug is not installed. The script is named only where the
    runtime says the wait is for a debugger that prepares.

    ios32/JitState.swift needs nothing but Foundation, so this compiles
    it with tools/jit_row_check.swift for the Mac, both ways, and reads
    the table: every state, with StikDebug installed and not.

    The App Store's build is to have nothing of this. Everything that
    names StikDebug is in the build with the JIT alone: the function
    under `#if IOS32_JIT`; the rows' view, whole under it
    (ios32/JitWaitingRows.swift), with the button and its footer, which
    the launcher's own files do not say; their words in a
    catalog of their own, JIT.xcstrings, which the build without the JIT
    excludes (EXCLUDED_SOURCE_FILE_NAMES, made of the build's number);
    and the scheme the system is asked about, LSApplicationQueriesSchemes,
    in an Info.plist of that build's own, Info-JIT.plist -- the target's
    Info.plist is chosen by the number, a key of INFOPLIST_KEY_ form not
    being honoured for this one -- which is Info.plist with that one key
    more. Whatever app a build left under build/ is read for it, every
    file of the bundle: the name in no case and no encoding in a build
    without the JIT.
    """
    print("\nthe button that opens the debugger is the JIT build's")
    own = (ROOT / "ios32/JitState.swift").read_text()
    out = ROOT / "build/tmp/jit_row_check"
    out.mkdir(parents=True, exist_ok=True)
    tables = {}
    for name, flags in (("with", ["-D", "IOS32_JIT"]), ("without", [])):
        binary = out / name
        r = subprocess.run(["xcrun", "swiftc", "-parse-as-library", *flags, "ios32/JitState.swift",
                            "tools/jit_row_check.swift", "-o", str(binary)], cwd=ROOT, capture_output=True, text=True)
        ran = subprocess.run([str(binary)], capture_output=True, text=True) if r.returncode == 0 else None
        tables[name] = (r.returncode, r.stderr.strip(), ran.stdout if ran else "")
        if name == "without" and r.returncode == 0:
            check("compiled without the condition, the file has no button to ask about, and not the name: no "
                  "symbol and no string of it",
                  (_anywhere_in(binary.read_bytes(), "stikdebug"), _anywhere_in(binary.read_bytes(), "enabler")),
                  (False, False))
    check("ios32/JitState.swift as a build with the JIT compiles it: a button only for a JIT waiting for a "
          "debugger to come, only where StikDebug is installed -- to enable-jit with the bundle and the process, "
          "and with the script only where the debugger is to prepare the buffer; ready is the picker and no "
          "button, and not built, never and failed are nothing",
          tables["with"], (0, "", _ROWS_WITH_THE_JIT))
    check("...and as a build without: the same rows, and nothing else to ask",
          tables["without"], (0, "", _ROWS_WITHOUT_THE_JIT))
    function = own[own.index("    func enablerURL(installed: Bool, bundleIdentifier: String, pid: Int32) -> URL? {"):]
    function = function[:function.index("\n    }\n")]
    check("as it is written: one function of the state and of whether StikDebug is installed, by a switch over "
          "every state and every thing a wait can be for, with no default",
          ("        case .waitingForDebugger(let wanted):\n            guard installed else { return nil }\n"
           in function,
           "            case .debugger: script = []\n"
           "            case .debuggerToPrepare: script = [URLQueryItem(name: \"script-name\", value: "
           "\"universal.js\")]\n            case .nothing: return nil\n" in function,
           "        case .notBuilt, .never, .ready, .failed:\n            return nil\n" in function,
           "default" in function, own.count("#if IOS32_JIT\n"),
           own.index("#if IOS32_JIT\n") < own.index('static let enablerScheme = "stikdebug"')),
          (True, True, True, False, 1, True))

    model = launcher_model()
    view = launcher_view()
    rows = (ROOT / "ios32/JitWaitingRows.swift").read_text()
    check("the model asks the system whether StikDebug can be opened as the launcher starts and each time it "
          "comes to the front, and hands the function that answer with this bundle and this process",
          ("        enablerInstalled = URL(string: JitState.enablerScheme + \"://\")\n"
           "            .map(UIApplication.shared.canOpenURL) ?? false\n" in model,
           "            forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main\n"
           "        ) { [weak self] _ in\n            MainActor.assumeIsolated { self?.lookForEnabler() }\n"
           "        }\n        lookForEnabler()\n" in model,
           "        jitState.enablerURL(installed: enablerInstalled,\n"
           "                            bundleIdentifier: Bundle.main.bundleIdentifier ?? \"\",\n"
           "                            pid: getpid())\n" in model, model.count("canOpenURL"),
           model.count(".enablerURL(")), (True, True, True, 1, 1))
    check("the rows are, where the model has an address, the button, which opens that address and nothing "
          "else -- the waiting line is gone; the view of Settings has them under the picker, with their one "
          "footer whether the button is there or not",
          ("    var body: some View {\n        if let address = model.enablerURL {\n"
           "            Button(\"Open StikDebug\".localisedForTheJit) {\n"
           "                model.openEnabler(address)\n            }\n        }\n    }\n" in rows,
           "        application.open(address, options: [:]) { [weak self] opened in\n" in model,
           len(re.findall(r"\.open\(", model + view + rows)), re.sub(r"//[^\n]*", "", view).count("JitWaitingRows"),
           "                Text(JitWaitingRows.footer)\n" in view,
           '"Start this app through StikDebug and “JIT” can be chosen.".localisedForTheJit' in rows,
           [w for w in ("Text(", "foregroundStyle", "aiting for", "Press the button", "button:")
            if w in re.sub(r"//[^\n]*", "", rows)]),
          (True, True, 1, 2, True, True, []))

    # ---- nothing of it in a build without the JIT
    def outside(text: str) -> str:
        """`text` without what is between `#if IOS32_JIT` and its `#else` or `#endif`, and without comments."""
        kept, skipping = [], False
        for line in text.splitlines():
            word = line.strip()
            if word == "#if IOS32_JIT":
                skipping = True
            elif word in ("#else", "#endif") and skipping:
                skipping = False
            elif not skipping:
                kept.append(re.sub(r"//.*", "", line))
        return "\n".join(kept)
    named = {}
    for path in sorted((ROOT / "ios32").glob("*.swift")) + [ROOT / "ios32/Localizable.xcstrings",
                                                            ROOT / "ios32/InfoPlist.xcstrings",
                                                            ROOT / "ios32/Info.plist"]:
        text = path.read_text()
        left = outside(text) if path.suffix == ".swift" else text
        hits = re.findall(r"(?i)stikdebug|enabler|canOpenURL|LSApplicationQueriesSchemes", left)
        if hits:
            named[path.name] = sorted(set(hits))
    check("what a build without the JIT compiles and carries does not name StikDebug, ask about a scheme or "
          "have the button: no Swift outside `#if IOS32_JIT`, not the launcher's catalog, not Info.plist",
          named, {})
    check("...the rows' file being whole under the condition, like the function",
          (rows.startswith("#if IOS32_JIT\n"), rows.rstrip().endswith("#endif"), rows.count("#if ")),
          (True, True, 1))
    import json
    import plistlib
    jit_words = json.loads((ROOT / "ios32/JIT.xcstrings").read_text())
    check("the build with the JIT's words are a catalog of their own, in both languages: the button and the "
          "footer",
          (jit_words.get("sourceLanguage"), len(jit_words["strings"]),
           [k for k in ("Open StikDebug", "Start this app through StikDebug and “JIT” can be chosen.")
            if not catalog_words("ios32/JIT.xcstrings").get(k)],
           'NSLocalizedString(self, tableName: "JIT", bundle: .host, comment: "")' in rows), ("en", 2, [], True))
    project = (ROOT / "ios32.xcodeproj/project.pbxproj").read_text()
    from tests.checks.jit import _project_settings
    settings = _project_settings(project)
    check("...which a build without the JIT leaves out, and the Info.plist is that build's or the other's, both "
          "by the build's one number, in every configuration",
          ({name: (block.get("EXCLUDED_SOURCE_FILE_NAMES"), block.get("IOS32_JIT_NOT_BUILT_0"),
                   "IOS32_JIT_NOT_BUILT_1" in block, block.get("IOS32_JIT_INFOPLIST_0"),
                   block.get("IOS32_JIT_INFOPLIST_1"))
            for (level, name), block in settings.items() if level == "project"},
           {name: block.get("INFOPLIST_FILE") for (level, name), block in settings.items() if level == "target"}),
          ({name: ('"$(IOS32_JIT_NOT_BUILT_$(IOS32_JIT)) $(IOS32_CRAWLER_NOT_BUILT_$(IOS32_CRAWLER)) '
                   '$(IOS32_ADDON_NOT_BUILT_$(IOS32_ADDON))"', "JIT.xcstrings",
                   False, "ios32/Info.plist",
                   '"ios32/Info-JIT.plist"') for name in ("Debug", "Release", "Release-JIT")},
           {name: '"$(IOS32_JIT_INFOPLIST_$(IOS32_JIT))"' for name in ("Debug", "Release", "Release-JIT")}))
    plain = plistlib.loads((ROOT / "ios32/Info.plist").read_bytes())
    with_jit = plistlib.loads((ROOT / "ios32/Info-JIT.plist").read_bytes())
    check("Info-JIT.plist is Info.plist with one key more, the scheme the system may be asked about; and neither "
          "is a resource of the synchronised folder",
          ({k: v for k, v in with_jit.items() if plain.get(k) != v}, [k for k in plain if k not in with_jit],
           '\t\t\t\t"Info-JIT.plist",\n\t\t\t\tInfo.plist,\n' in project),
          ({"LSApplicationQueriesSchemes": ["stikdebug"]}, [], True))

    # ---- what was built, where anything was
    from tests.checks.jit import _built_apps
    for app in _built_apps():
        where = str(app.relative_to(ROOT / "build"))
        library = app.parent / "libios32_core.a"
        if library.exists():
            names = subprocess.run(["xcrun", "nm", str(library)], capture_output=True, text=True).stdout
            with_the_jit = " T _ios32_jit_run\n" in names
        else:
            with_the_jit = app.parent.name.startswith("Release-JIT-")
        naming = sorted(str(f.relative_to(app)) for f in app.rglob("*")
                        if f.is_file() and _anywhere_in(f.read_bytes(), "stikdebug"))
        info = plistlib.loads((app / "Info.plist").read_bytes())
        tables_there = sorted(str(f.relative_to(app)) for f in app.rglob("JIT.strings"))
        if with_the_jit:
            check(f"{where}: the build with the JIT has the scheme in its Info.plist, the button's address in "
                  "its executable and its words in both languages",
                  (info.get("LSApplicationQueriesSchemes"), naming, tables_there),
                  (["stikdebug"], ["Info.plist", "en.lproj/JIT.strings", "ios32", "ja.lproj/JIT.strings"],
                   ["en.lproj/JIT.strings", "ja.lproj/JIT.strings"]))
        else:
            check(f"{where}: the build without the JIT names StikDebug in no file of its bundle, in no case and "
                  "no encoding, and asks about no scheme",
                  (info.get("LSApplicationQueriesSchemes"), naming, tables_there), (None, [], []))


@tier("anywhere")
def check_the_engine_row_follows_the_jit_state() -> None:
    """Settings has a "JIT / Interpreter" row where this process's JIT is ready, the same row held at Interpreter and greyed where it waits for a debugger, and nothing otherwise.

    The launcher's engine setting had two cases, the recompiler and the
    interpreter, and chose between nothing: no app carries recompiled code,
    so its picker was commented out and effectiveEngine was the constant
    `.interpreter`. The setting is JIT / Interpreter now, JIT first and JIT
    by default.

    Whether there is anything to choose is the runtime's to say, and it
    says one thing of its JIT (+[Ios32Runtime jitState]; tests/checks/jit.py,
    check_the_jit_state_is_one_answer_of_the_process). The model publishes
    it, and hears the runtime's notification when a debugger has attached.
    The row is the picker where the state is ready; the same picker held at
    Interpreter and greyed where the app waits for a debugger -- the engine
    every launch runs in until then -- which can be changed the moment the
    state changes, with nothing relaunched; and nothing
    at all, not even the section, where this build has no JIT, where this
    copy can never run one, and where it tried and failed. (The button under
    the waiting picker and its footer are the build with the JIT's alone:
    check_the_button_that_opens_the_debugger_is_the_jit_builds. The
    renderer's picker is a section of its own under it:
    check_the_engine_and_the_renderer_are_two_sections_and_the_quarantine_two_steps.)

    What a guest runs in is settled at its launch, and at no other time:
    the JIT where the setting says so and the state is ready. So a change of
    the setting, and a debugger attaching, are used by the next launch, and
    a guest that is running keeps its engine. The runtime is handed the
    answer and has the last word, and says which engine ran and why.

    The saved number keeps its meaning -- 0 was the fast engine and 1
    everything interpreted, and they are -- so nothing is migrated.
    """
    print("\nthe engine's row follows the JIT's state")
    model = launcher_model()
    view = launcher_view()
    header = (ROOT / "core/host/guest_runtime.h").read_text()

    def code(text: str) -> str:
        return re.sub(r"//[^\n]*", "", text)

    engine = model[model.index("enum Engine: Int, CaseIterable, Identifiable {"):]
    engine = engine[:engine.index("\n}\n")]
    check("the engine is the JIT or the interpreter, JIT first, by the numbers the setting was saved with",
          (re.findall(r"(?m)^    case (\w+)$", engine),
           '        case .jit: return "JIT"\n        case .interpreter: return "Interpreter".localised\n' in engine,
           "        case .jit: return .JIT\n        case .interpreter: return .interpreter\n" in model,
           "    Ios32EngineJIT = 0,\n" in header and "    Ios32EngineInterpreter = 1,\n" in header),
          (["jit", "interpreter"], True, True, True))
    swift = "".join(code(p.read_text()) for p in sorted((ROOT / "ios32").glob("*.swift")))
    check("the recompiler's case is gone from the app, with what only it used: no Swift, no header and no string "
          "of the launcher's names it",
          (re.findall(r"(?i)recompil", swift), re.findall(r"(?i)recompil", code(header)),
           [w for w in ("リコンパイラ", "ecompil") if w in (ROOT / "ios32/Localizable.xcstrings").read_text()]),
          ([], [], []))
    mk = (ROOT / "Makefile").read_text()
    check("...and the recompiler itself is where it was: the harness's, by `make RECOMPILER=1`",
          ("ifeq ($(RECOMPILER),1)\nMAC_EXTRA = $(GEN_MAC)\n" in mk, (ROOT / "tools/m32/recompiler.py").exists(),
           (ROOT / "core/src/recompiler_runtime.cpp").exists()), (True, True, True))

    # The state is in a file of its own, which needs nothing but Foundation, so that what Settings show can
    # be asked of it by itself (check_the_button_that_opens_the_debugger_is_the_jit_builds).
    own = read_source("ios32/JitState.swift")
    state = own[own.index("enum JitState: Equatable {"):]
    state = state[:state.index("\n}\n")]
    made = model[model.index("extension JitState {\n    init(_ state: Ios32JitState) {"):]
    made = made[:made.index("\n}\n")]
    check("the state is the runtime's five, read from its closed kind by a switch with each and no default; a "
          "waiting one carries what it waits for, read the same way",
          (re.findall(r"(?m)^    case (\w+)(?:\((?:String|Wanted)\))?$", state),
           [k for k in ("notBuilt: self = .notBuilt", "never: self = .never(state.runtimeWords)",
                        "ready: self = .ready(state.runtimeWords)", "failed: self = .failed(state.runtimeWords)")
            if f"        case .{k}\n" not in made],
           "        case .waitingForDebugger:\n            switch state.waitsFor {\n"
           "            case .debugger: self = .waitingForDebugger(.debugger)\n"
           "            case .debuggerToPrepare: self = .waitingForDebugger(.debuggerToPrepare)\n"
           "            case .nothing: self = .waitingForDebugger(.nothing)\n            }\n" in made,
           "default" in code(state) + code(made),
           "typedef NS_CLOSED_ENUM(NSInteger, Ios32JitStateKind) {\n" in header,
           "typedef NS_CLOSED_ENUM(NSInteger, Ios32JitWants) {\n" in header, model.count("enum JitState")),
          (["notBuilt", "never", "waitingForDebugger", "ready", "failed"], [], True, False, True, True, 0))
    check("what the settings show of it is one of three: the picker for ready, the picker held at the "
          "interpreter for waiting, and nothing for not built, never and failed; only the first can be changed",
          ("        case .ready: return .picker\n        case .waitingForDebugger: return .waiting\n"
           "        case .notBuilt, .never, .failed: return .nothing\n" in state,
           re.findall(r"(?m)^        case (\w+)$", state),
           "            case .picker: return true\n            case .waiting, .nothing: return false\n" in state),
          (True, ["debugger", "debuggerToPrepare", "nothing", "picker", "waiting", "nothing"], True))

    # The section's own shape -- the engine alone, no section on nothing, the renderer a section after it -- is
    # check_the_engine_and_the_renderer_are_two_sections_and_the_quarantine_two_steps'. What is held here is the
    # row the state chooses.
    section = view[view.index("    private var executionSection: some View {"):]
    section = section[:section.index("    /// Which half answers the guest's drawing")]
    check("the section's row is that: one segmented picker over every engine, written through choose() where "
          "the row lets it be chosen and held at the interpreter, greyed, where it does not; the same picker over "
          "the waiting rows; or nothing",
          ("        case .picker:\n            Section {\n                enginePicker(model.jitState.row)\n"
           "            } header: {\n" in section,
           "    private func enginePicker(_ row: JitState.Row) -> some View {\n"
           "        Picker(\"Engine\".localised,\n"
           "               selection: row.choosable\n"
           "                   ? Binding(get: { model.engine }, set: { model.choose(engine: $0) })\n"
           "                   : .constant(Engine.interpreter)) {\n"
           "            ForEach(Engine.allCases) { Text($0.label).tag($0) }\n        }\n"
           "        .pickerStyle(.segmented)\n        .disabled(!row.choosable)\n    }\n" in section,
           "        case .waiting:\n#if IOS32_JIT\n            Section {\n"
           "                enginePicker(model.jitState.row)\n                waiting\n"
           in section and "#else\n            EmptyView()\n#endif\n" in section,
           "        case .nothing:\n            EmptyView()\n" in section, "default" in code(section),
           section.count("switch model.jitState.row {"), code(section).count('Picker("Engine"')),
          (True, True, True, True, False, 1, 1))
    check("...under 'How apps run' wherever there is a row, and with no picker left commented out",
          (code(section).count("Text(Self.executionTitle)"),
           '    private static var executionTitle: String { "How apps run".localised }\n' in view,
           "            // Picker(" in section), (2, True, False))
    check("the model publishes the state, asks it as the launcher starts, and takes the runtime's notification on "
          "the main thread: the row changes with the app running",
          ("    @Published var jitState: JitState\n" in model,
           "        super.init(jitState: JitState(Ios32Runtime.jitState()))\n" in model,
           "            forName: .Ios32JitStateDidChange, object: nil, queue: .main\n" in model,
           "                self.jitState = JitState(Ios32Runtime.jitState())\n" in model,
           "extern NSNotificationName const Ios32JitStateDidChangeNotification;\n" in header),
          (True, True, True, True, True))
    effective = model[model.index("    func effectiveEngine(for app: Ios32AppEntry) -> Engine {"):]
    effective = effective[:effective.index("\n    }\n")]
    check("what a guest runs in is the JIT where the setting says so and the state is ready, and the interpreter "
          "for every other state by name",
          ("        case .interpreter:\n            return .interpreter\n        case .jit:\n"
           "            switch jitState {\n            case .ready: return .jit\n"
           "            case .notBuilt, .never, .waitingForDebugger, .failed: return .interpreter\n" in effective,
           "default" in effective), (True, False))
    launch = read_source("core/host/guest_runtime.mm")
    check("...read at a launch and handed to the runtime, and at no other time: a change of the setting is the "
          "next launch's, and the default is the JIT",
          (code(model).count("effectiveEngine(for: app)"),
           "                                     engine: effectiveEngine(for: app).runtimeValue,\n" in model,
           "        engine = Self.saved(Self.engineKey, or: .jit)\n" in model,
           "    func choose(engine: Engine) {\n        self.engine = engine\n"
           "        UserDefaults.launcher.set(engine.rawValue, forKey: Self.engineKey)\n" in model,
           'private static let engineKey = "setting.engine"' in model), (1, True, True, True, True))
    engine_h = (ROOT / "core/include/ios32/engine.h").read_text()
    check("...and the launch's line says which engine ran and which of the three decided: the variable, the "
          "setting, or the state",
          ("    case Ios32EngineJIT:\n        asked = EngineAsked::JIT;\n        break;\n"
           "    case Ios32EngineInterpreter:\n        break;\n" in launch,
           [w for w in ('"the setting says the interpreter"', '"the JIT is not ready to run: "',
                        '"the setting says the JIT; code buffer: "',
                        '"the setting says the JIT, and it is not ready to run: "',
                        "if (variable && *variable) return chooseEngine(built_with_jit, code_buffer);")
            if w not in engine_h],
           "    logf(\"ios32: engine: %s\", chosen.said().c_str());\n" in launch), (True, [], True))
    # What the reset button does to the engine is
    # check_the_engine_and_the_renderer_are_two_sections_and_the_quarantine_two_steps's.
    check("no migration: the saved numbers mean what they meant, and the model says so where they are",
          ("was the recompiler, and they still mean what they meant: 0 is the fast" in " ".join(model.split()),
           "MIGRATION:" in model[:model.index("final class LauncherModel")]), (True, False))
    check("the picker's words are in the launcher's catalog in both languages -- its footer -- and the waiting "
          "rows' are not: they are the build with the JIT's",
          [(k[:18], (v or "")[:32]) for k, v in catalog_words().items() if "JIT" in k],
          [("“JIT” runs the app", "「JIT」を選択すると、機械語に変換しながらアプリを実行します。")])
    check("the Swift asks the runtime's state for the row, and never the variable; the build's setting it names "
          "only as the compilation condition over what a build without the JIT is not to contain",
          (sorted({line.strip() for line in swift.splitlines() if "IOS32_JIT" in line}),
           re.findall(r"IOS32_ENGINE", swift)), (["#if IOS32_JIT"], []))


@tier("mac")
def check_the_engine_and_the_renderer_are_two_sections_and_the_quarantine_two_steps() -> None:
    """Settings' "How apps run" is the engine alone, and only where there is one; "How apps draw" is a section of its own under it; "Delayed memory reuse" is 48 or 128 MB, and a saved 16 MB reads as 48.

    "How apps run" held two rows, the engine's and the renderer's, and where there
    was no engine to show -- a build without the JIT, a copy that can never
    run one, one that failed -- it was the renderer's row alone under a
    heading that changed. They are two sections now. "How apps run" holds
    the engine's row (the picker, held at the interpreter while it waits for
    a debugger) with the engine's paragraph, and is not there at all where the row is
    nothing. "How apps draw" follows it, in every build, with the Metal / OpenGL ES
    picker and the renderer's paragraph; its name is written once, as its
    heading and its picker's label both, so a new name is one word and one
    line of the catalog. The model's renderer and engine are as they were:
    chosen through choose(), reset to Metal and the JIT, and the engine
    counted by the reset button only where its picker is shown.

    The quarantine lost its 16 MB step: what it gave back was 32 MB of a
    768 + 212 MB arena, which saves no app that fills it, and it shortened
    the protection. No 64 MB step was put between the two -- a third more
    than the standard -- and 128 MB stays the deep one. The two that remain
    keep the numbers they were saved with, 1 and 2, and a phone with the old
    0 saved reads it as the standard through the saved() every setting is
    read by: the enum and saved() are compiled here as the app has them,
    with a stand-in for UserDefaults, and asked.
    """
    print("\nthe engine and the renderer are two sections, and the quarantine two steps")
    view = launcher_view()
    model = launcher_model()

    def code(text: str) -> str:
        return re.sub(r"//[^\n]*", "", text)

    def member(text: str, start: str) -> str:
        part = text[text.index(start):]
        return part[:part.index("\n    }\n")]

    settings = code(member(view, "    var body: some View {"))
    listed = re.findall(r"(?m)^        (\w+Section)$", settings)
    check("the list begins with 'How apps run' and then 'How apps draw', each once and neither under a condition of the list's",
          (listed[:2], listed.count("executionSection"), listed.count("rendererSection"),
           re.search(r"\n {8}executionSection\n {8}rendererSection\n", settings) is not None),
          (["executionSection", "rendererSection"], 1, 1, True))
    check("...the launcher's list is those, the reset and what is about the app, and gives the waiting row its button",
          code(member(view, "    private var settings: some View {")).split("            List {\n")[1].split(
              "            .launcherTitle")[0].split(),
          "SettingsSections(model: model) { #if IOS32_JIT JitWaitingRows(model: model) #endif } "
          "SettingsReset(model: model) buildSection }".split())

    # ---- "How apps run": the engine, where there is one
    execution = member(view, "    private var executionSection: some View {")
    picker = execution[execution.index("        case .picker:\n"):execution.index("        case .waiting:\n")]
    waiting = execution[execution.index("        case .waiting:\n"):execution.index("        case .nothing:\n")]
    nothing = execution[execution.index("        case .nothing:\n"):]
    check("'How apps run' is chosen whole by the JIT's row: a switch over the row is the section's outermost view, and on "
          "nothing it is nothing -- no heading over no rows",
          ("    @ViewBuilder\n    private var executionSection: some View {\n        switch model.jitState.row {\n"
           in view, code(nothing).split(), "default" in code(execution)),
          (True, ["case", ".nothing:", "EmptyView()", "}"], False))
    check("...where it is the picker, one section of one picker, the engine's, with the engine's paragraph alone",
          (code(picker).count("Section {"), re.findall(r"enginePicker\(([^)\n]+)\)", code(picker)),
           "            } header: {\n                Text(Self.executionTitle)\n            } footer: {\n" in picker,
           '"“JIT” runs the app while turning its code into machine code. It runs faster "\n'
           '                    + "than the interpreter, with less load on the CPU."' in picker,
           [w for w in ("renderer", "Renderer", "Metal", "\\n\\n") if w in code(picker)]),
          (1, ["model.jitState.row"], True, True, []))
    check("...and where it waits, in a build with the JIT, one section of the same picker and the waiting rows "
          "with their footer alone",
          ("        case .waiting:\n#if IOS32_JIT\n            Section {\n"
           "                enginePicker(model.jitState.row)\n                waiting\n"
           "            } header: {\n                Text(Self.executionTitle)\n            } footer: {\n"
           "                Text(JitWaitingRows.footer)\n            }\n"
           "#else\n            EmptyView()\n#endif\n" in waiting,
           [w for w in ("renderer", "Renderer", "Metal", "\\n\\n") if w in code(waiting)]), (True, []))

    # ---- "How apps draw": the renderer, always
    renderer = member(view, "    private var rendererSection: some View {")
    check("'How apps draw' is one section of the renderer's picker, written through choose(), whatever the JIT's state",
          (code(renderer).count("Section {"), code(renderer).count("Picker("),
           "            Picker(Self.rendererTitle,\n"
           "                   selection: Binding(get: { model.renderer },\n"
           "                                      set: { model.choose(renderer: $0) })) {\n"
           "                ForEach(Renderer.allCases) { Text($0.label).tag($0) }\n            }\n"
           "            .pickerStyle(.segmented)\n" in renderer,
           [w for w in ("jitState", "JIT", "#if") if w in code(renderer)]), (1, 1, True, []))
    check("...headed by its name, with the renderer's paragraph as its footer and nothing else",
          ("        } header: {\n            Text(Self.rendererTitle)\n        } footer: {\n"
           "            let sentence: String =\n"
           '                "“Metal” turns the app’s OpenGL ES calls into Metal calls. If something is drawn "\n'
           '                + "wrongly, try “OpenGL ES”."\n'
           "            Text(sentence.localised)\n        }\n" in renderer + "\n"), True)
    swift = "".join(code(p.read_text()) for p in sorted((ROOT / "ios32").glob("*.swift")))
    check("its name is one word in one place, the heading and the picker's label both; 'How apps run''s likewise",
          ('    private static var rendererTitle: String { "How apps draw".localised }\n' in view,
           swift.count('"How apps draw"'), code(view).count("Self.rendererTitle"),
           '    private static var executionTitle: String { "How apps run".localised }\n' in view,
           swift.count('"How apps run"')), (True, 1, 2, True, 1))
    words = catalog_words()
    check("the old shape is gone: no footer joining the two paragraphs, and the catalog has both names, and no "
          "longer the word only the old heading used",
          ("executionFooter" in view, words.get("How apps draw"), words.get("How apps run"), "描画" in words.values()),
          (False, "描画方式", "実行方式", False))
    reset = member(model, "    func resetSettings() {")
    default = member(model, "    var settingsAreDefault: Bool {")
    check("the model is as it was: the renderer chosen through choose() and reset to Metal, the engine to the JIT "
          "and counted only where its picker is shown",
          ("    func choose(renderer: Renderer) {\n        self.renderer = renderer\n"
           "        UserDefaults.launcher.set(renderer.rawValue, forKey: Self.rendererKey)\n" in model,
           "        renderer = Self.saved(Self.rendererKey, or: .metal)\n" in model,
           "        choose(renderer: .metal)\n" in reset, "        choose(engine: .jit)\n" in reset,
           "        case .picker: engineIsDefault = engine == .jit\n"
           "        case .waiting, .nothing: engineIsDefault = true\n" in default,
           "            && renderer == .metal && audioBackend == .openAL\n" in default),
          (True, True, True, True, True, True))

    # ---- "Delayed memory reuse": two steps
    quarantine = model[model.index("enum Quarantine: Int, CaseIterable, Identifiable {"):]
    quarantine = quarantine[:quarantine.index("\n}\n") + 3]
    check("the quarantine is two steps, 48 MB and 128 MB, by the numbers they were saved with",
          (re.findall(r"(?m)^    case (\w+)(?: = (\d+))?$", quarantine),
           re.findall(r"(?m)^        case \.(\w+): return (\d+)$", quarantine), "default" in code(quarantine)),
          ([("standard", "1"), ("large", "2")], [("standard", "48"), ("large", "128")], False))
    check("...read through saved() with the standard as its fallback, reset to it and counted by the button",
          ("        quarantine = Self.saved(Self.quarantineKey, or: .standard)\n" in model,
           "        return T(rawValue: raw) ?? fallback\n" in member(model, "    static func saved<") + "\n",
           "        choose(quarantine: .standard)\n" in reset,
           "            && quarantine == .standard && !showSystemInfo\n" in default,
           "                ForEach(Quarantine.allCases, id: \\.self) { Text($0.label).tag($0) }\n"
           in member(view, "    private var quarantineSection: some View {")),
          (True, True, True, True, True))
    saved = model[model.index("    static func saved<T: RawRepresentable>"):]
    saved = saved[:saved.index("\n    }\n") + 7]
    out = ROOT / "build/tmp/quarantine_check"
    out.mkdir(parents=True, exist_ok=True)
    (out / "main.swift").write_text(
        "// Written by tests/checks/launcher.py: Quarantine and saved() as ios32/SettingsModel.swift has them.\n"
        "final class UserDefaults {\n    static let launcher = UserDefaults()\n"
        "    var stored: [String: Any] = [:]\n"
        "    func object(forKey key: String) -> Any? { stored[key] }\n}\n\n"
        + quarantine + "\nenum Model {\n" + saved
        + "    static func quarantine(_ value: Any?) -> Quarantine {\n"
          "        UserDefaults.launcher.stored[\"setting.quarantine\"] = value\n"
          "        return saved(\"setting.quarantine\", or: .standard)\n    }\n}\n\n"
          'print("steps", Quarantine.allCases.map { $0.megabytes }, Quarantine.allCases.map { $0.rawValue },\n'
          "      Quarantine.allCases.map { $0.label })\n"
          'for (name, value) in [("nothing", nil), ("0", 0), ("1", 1), ("2", 2), ("3", 3), ("a word", "two")]'
          " as [(String, Any?)] {\n"
          '    print("saved", name, Model.quarantine(value).megabytes)\n}\n')
    r = subprocess.run(["xcrun", "--sdk", "macosx", "swiftc", "-module-cache-path",
                        str(ROOT / "build/swift-module-cache"), str(out / "main.swift"),
                        "-o", str(out / "quarantine_check")], capture_output=True, text=True, timeout=300)
    ran = (subprocess.run([str(out / "quarantine_check")], capture_output=True, text=True, timeout=60)
           if r.returncode == 0 else None)
    check("...and compiled as the app has them: 48 and 128 MB at 1 and 2, and a saved 0 -- the 16 MB step's -- read "
          "as 48, as nothing saved, a number no step has and a word are",
          (r.returncode, r.stderr.strip()[:400], ran.stdout.splitlines() if ran else None),
          (0, "", ['steps [48, 128] [1, 2] ["48 MB", "128 MB"]', "saved nothing 48", "saved 0 48", "saved 1 48",
                   "saved 2 128", "saved 3 48", "saved a word 48"]))
    footer = member(view, "    private var quarantineSection: some View {")
    header = read_source("core/include/ios32/libc_bridge.h")
    check("the footer says what is held back and what it costs, and names no step; the bridge's header and the "
          "debugging notes say the default and a deeper step",
          ('apps of this era write into memory they have already released. More is safer, "' in footer, "16" in code(footer),
           "default and a deeper step rather than a number" in " ".join(header.split()),
           "either side" in header,
           "Settings offers 48 and 128 MB" in " ".join(read_source("docs/debugging.md").split())),
          (True, False, True, False, True))


SYSTEM_INFO_CHECK = ROOT / "build/system_info_check"


@tier("mac")
def check_the_system_information_readout() -> None:
    """Settings has 'Show system information', and the readout over a guest says `FPS: 60`, `CPU: 50%`, `GPU: 50%`: one line upright, three turned.

    The frame rate counter became three numbers. FPS is what it was, the
    pictures the guest finished in a second. CPU is the processor time this
    process used over the time that went by with one core as 100%, as Xcode
    shows it, so several busy threads pass 100. GPU is the share of that
    time in which the GPU was executing a command buffer this process
    committed, from Metal's own times (tests/checks/graphics.py,
    check_the_gpus_time_is_each_committed_buffer_once); where the guest is
    drawn by the framework's OpenGL ES, which nothing an app may ask can
    time, there is no GPU line (check_the_gpu_line_is_not_there_under_opengl_es).

    The words and the arithmetic are one Swift file that only computes,
    ios32/SystemInfo.swift, and tools/system_info_check.swift runs it as the
    app compiles it: the formats, the two layouts, the rounding, the GPU's
    limit of 100, and that the processor time is still counted of a thread
    that has ended (getrusage; task_info's basic answer is the ended threads
    alone). The overlay draws the rows that file makes, a row to a line.

    Nothing is sampled unless the setting is on and a guest is on the screen:
    the timer is made only then, the renderer is told to note the GPU's time
    only while the timer runs, and every read is in the timer's tick.

    The saved value keeps its key, setting.frameRate. It says what it said
    -- whether the readout is shown -- so there is nothing to migrate.
    """
    print("\nthe system information readout")
    sources = [ROOT / "tools/system_info_check.swift", ROOT / "ios32/SystemInfo.swift"]
    fresh = SYSTEM_INFO_CHECK.exists() and all(SYSTEM_INFO_CHECK.stat().st_mtime >= p.stat().st_mtime for p in sources)
    check("build/system_info_check is there and no older than what it is built from", fresh, True)
    if not fresh:
        return
    r = subprocess.run([str(SYSTEM_INFO_CHECK)], capture_output=True, text=True, timeout=120)
    got = {m[1].strip(): m[2] for m in re.finditer(r"(?m)^(.{32})(.*)$", r.stdout)}
    check("upright it is one line, `FPS: 60 CPU: 50% GPU: 50%`, and turned the three under one another",
          (r.returncode, got.get("line"), got.get("stack")),
          (0, '"FPS: 60 CPU: 50% GPU: 50%"', '"FPS: 60\\nCPU: 50%\\nGPU: 50%"'))
    check("...which are the rows the overlay draws: one row of three fields, or three rows of one",
          (got.get("rows, line"), got.get("rows, stack")),
          ('[["FPS: 60", "CPU: 50%", "GPU: 50%"]]', '[["FPS: 60"], ["CPU: 50%"], ["GPU: 50%"]]'))
    check("...each field a name and a number, which upright are drawn apart",
          (got.get("halves"), got.get("halves, nothing")),
          ('[["FPS:", "209"], ["CPU:", "22%"], ["GPU:", "3%"]]', '[["FPS:", "--"], ["CPU:", "7%"], ["GPU:", "--"]]'))
    check("whole numbers, the processor's past 100 where several cores are busy",
          (got.get("busy"), got.get("idle")), ('"FPS: 120 CPU: 180% GPU: 100%"', '"FPS: 0 CPU: 0% GPU: 0%"'))
    check("`--` for any number there is not, the GPU's under Metal included",
          (got.get("Metal, no number"), got.get("no frames"), got.get("nothing")),
          ('"FPS: 30 CPU: 95% GPU: --"', '"FPS: -- CPU: 12% GPU: 0%"', '"FPS: --\\nCPU: --\\nGPU: --"'))
    check("the frame rate is the frames over the window, to the nearest whole",
          [got.get(k) for k in ("30 frames in half a second", "31 frames in 0.52 s", "no frames in a window",
                                "frames in no window")], ["60", "60", "0", "nil"])
    check("one core for the whole window is 100%: half is 50, 1.8 cores are 180, six are 600",
          [got.get(k) for k in ("half a core", "one core", "1.8 cores", "six cores", "rounded down", "rounded up",
                                "nothing used", "no window", "less than nothing")],
          ["50", "100", "180", "600", "0", "1", "0", "nil", "nil"])
    check("the GPU's share is held to 100: an interval that ended in this window may have begun in the last",
          (got.get("GPU, 40%"), got.get("GPU, over the window")), ("40", "100"))
    check("the processor time of a thread that has ended is still counted, and the count never goes back",
          (got.get("a thread that ended is counted"), got.get("...and the count goes on")), ("true", "true"))

    # ---- as it is written
    def code(text: str) -> str:
        return re.sub(r"//[^\n]*", "", text)

    info = (ROOT / "ios32/SystemInfo.swift").read_text()
    check("the file the check runs only computes: it imports Foundation alone and asks getrusage of this process",
          (re.findall(r"(?m)^import (\w+)$", info), "getrusage(RUSAGE_SELF, &used) == 0" in info,
           "task_info(" in code(info), "IOKit" in info), (["Foundation"], True, False, False))
    chrome = read_source("ios32/GuestChrome.swift")
    check("the overlay draws those rows in the layout the strip has: a line across the top, a stack down the edge",
          ("        let nextLayout: SystemInfoLayout = across ? .line : .stack\n" in chrome
           and "        let pill = GuestChromeOverlay.readout(nextLayout, fields: SystemInfoText.fieldCount(\n"
               "            gpuShown: Ios32Runtime.gpuTimeIsMeasured()))\n" in chrome,
           "        if nextLayout != readoutLayout { readoutLayout = nextLayout }\n" in chrome,
           "            if rate.shown, let sample = rate.sample, !controls.readout.isEmpty {\n"
           "                systemInfo(SystemInfoText.rows(sample, controls.readoutLayout),\n"
           "                           controls.readoutLayout)\n"
           "                    .frame(width: controls.readout.width, height: controls.readout.height)\n" in chrome,
           "            ForEach(rows.indices, id: \\.self) { row in\n"
           "                HStack(spacing: Self.readoutGap) {\n"
           "                    ForEach(rows[row].indices, id: \\.self) { field in\n"
           "                        systemInfoField(rows[row][field], layout)\n" in chrome,
           "SystemInfoText.text(" in code(chrome) or "String(format:" in chrome[chrome.index(
               "final class SystemInfoReadout"):chrome.index("/// A window that is only where its controls are.")]),
          (True, True, True, True, False))
    drawn = chrome[chrome.index("    private func systemInfoField(_ field: SystemInfoField,"):]
    drawn = drawn[:drawn.index("\n    }\n")]
    check("upright a field's name is at its leading end and its number at its trailing one, so the line ends "
          "where the pill does; turned a field is one string, written from the leading edge",
          ("        case .line:\n            HStack(spacing: 0) {\n                Text(verbatim: field.label)\n"
           "                Spacer(minLength: Self.readoutNameGap)\n                Text(verbatim: field.value)\n"
           "            }\n" in drawn,
           "        case .stack:\n            Text(verbatim: field.text)\n" in drawn, "default" in code(drawn)),
          (True, True, False))
    sizes = chrome[chrome.index("    static func readout(_ layout: SystemInfoLayout, fields: Int) -> CGSize {"):]
    sizes = sizes[:sizes.index("\n    }\n")]
    widths = chrome[chrome.index("    private static func fieldWidth("):]
    widths = widths[:widths.index("\n    }\n")]
    check("at a size, each field at a width of its own, so that no digit moves the readout or a field in it",
          ("    static let readoutFields: [CGFloat] = [54, 68, 68]\n" in chrome,
           "        let widths = readoutFields.prefix(fields)\n        switch layout {\n"
           "        case .line:\n            return CGSize(width: 2 * readoutPad.width + widths.reduce(0, +)\n"
           in sizes,
           "        case .stack:\n            return CGSize(width: 2 * readoutPad.width + (widths.max() ?? 0),\n"
           in sizes,
           "        case .line: return readoutFields[field]\n        case .stack: return readoutFields.max() ?? 0\n"
           in widths, "default" in code(sizes) or "default" in code(widths),
           "        .font(.system(size: 12).monospacedDigit())\n" in chrome,
           ".frame(width: Self.fieldWidth(layout, field: field),\n" in chrome),
          (True, True, True, True, False, True, True))

    readout = chrome[chrome.index("final class SystemInfoReadout: ObservableObject {"):]
    readout = readout[:readout.index("\n}\n")]
    settle = readout[readout.index("    private func settle() {"):]
    settle = settle[:settle.index("\n    }\n")]
    check("nothing is sampled unless the setting is on and a guest is on the screen: the timer is made only then, "
          "and the renderer notes the GPU's time only while the timer runs",
          ("        let sampling = shown && watching\n        if sampling, timer == nil {\n" in settle,
           "        } else if !sampling, timer != nil {\n            timer?.invalidate()\n            timer = nil\n"
           "            Ios32Runtime.setGpuTimeWanted(false)\n            sample = nil\n" in settle,
           settle.index("if sampling, timer == nil {") < settle.index("Ios32Runtime.setGpuTimeWanted(true)")
           < settle.index("let t = Timer(timeInterval: 0.5, repeats: true)") < settle.index("} else if !sampling"),
           code(readout).count("Timer("), code(readout).count("settle()"),
           "    @Published private(set) var shown = false\n" in readout
           and "    private var watching = false\n" in readout),
          (True, True, True, 1, 4, True))
    tick = readout[readout.index("    private func tick() {"):]
    tick = tick[:tick.index("\n    }\n")]
    swift = "".join(code(p.read_text()) for p in sorted((ROOT / "ios32").glob("*.swift")))
    check("...and every read is the tick's: the frames, the processor's time and the GPU's are asked there, over "
          "one window, and the GPU's nowhere else",
          ("        let frames = Ios32Runtime.framesPresented()\n"
           "        let processor = SystemInfoMath.processorSeconds()\n" in tick,
           "        let gpu = Ios32Runtime.takeGpuSeconds()\n        let window = now - lastAt\n" in tick,
           "fps: frames == 0 ? nil : SystemInfoMath.rate(frames - lastFrames, over: window)," in tick,
           "cpu: SystemInfoMath.percent(processor - lastProcessor, over: window)," in tick,
           "            gpu: measured ? SystemInfoMath.percent(gpu, over: window, limit: 100) : nil,\n"
           "            gpuShown: measured)\n" in tick,
           swift.count("takeGpuSeconds()"), swift.count("setGpuTimeWanted("), swift.count("gpuTimeIsMeasured()"),
           code(readout).count("self?.tick()"), swift.count("processorSeconds()")),
          (True, True, True, True, True, 1, 2, 2, 1, 3))

    model = launcher_model()
    view = launcher_view()
    check("the setting is off unless somebody turned it on, written through choose() and straight to the bar",
          ("    @Published var showSystemInfo: Bool\n" in model,
           "        showSystemInfo = UserDefaults.launcher.bool(forKey: Self.systemInfoKey)\n" in model,
           "    func choose(showSystemInfo: Bool) {\n        self.showSystemInfo = showSystemInfo\n"
           "        UserDefaults.launcher.set(showSystemInfo, forKey: Self.systemInfoKey)\n" in model,
           "        GuestChromeWindow.shared.setSystemInfoShown(showSystemInfo)\n" in model,
           "            GuestChromeWindow.shared.setSystemInfoShown(model.showSystemInfo)\n" in chrome,
           "    func setSystemInfoShown(_ on: Bool) { rate.setShown(on) }\n" in chrome),
          (True, True, True, True, True, True))
    check("...under the key it was saved by, since the value says what it said: nothing is migrated",
          ('    private static let systemInfoKey = "setting.frameRate"\n' in model,
           "setting.frameRate" in (ROOT / "core/host/guest_runtime/migrations.mm").read_text(),
           "setting.frameRate" in (ROOT / "docs/migrations.md").read_text()), (True, False, True))
    reset = _swift_member(model, "    func resetSettings() {")
    check("the reset button turns it off and counts it",
          ("        choose(showSystemInfo: false)\n" in reset,
           "            && quarantine == .standard && !showSystemInfo\n" in
           _swift_member(model, "    var settingsAreDefault: Bool {")), (True, True))
    section = view[view.index("    private var displaySection: some View {"):]
    section = section[:section.index("\n    }\n")]
    catalog = (ROOT / "ios32/Localizable.xcstrings").read_text()
    check("Settings' switch is 'Show system information', and its footer says what it shows, that the CPU's counts a "
          "core as 100%, and that the GPU's is there only under Metal",
          ('            Toggle("Show system information".localised,\n'
           "                   isOn: Binding(get: { model.showSystemInfo },\n"
           "                                 set: { model.choose(showSystemInfo: $0) }))\n" in section,
           [w for w in ('"On, FPS, CPU usage and GPU usage are shown over the app. CPU usage counts one "',
                        '"core as 100%, so it goes past 100% when several cores are in use. GPU usage is "',
                        '"shown only when the renderer is Metal."') if w not in section],
           '"Show system information"' in catalog), (True, [], True))
    words = catalog_words()
    footers = [k for k in words if k.startswith("On, FPS, CPU usage and GPU usage are shown")]
    check("...in the catalog, in both languages, and nothing left of the footer it replaced; that the CPU's "
          "is time and not work is docs/debugging.md's to say, which sends whoever compares two engines to the "
          "census line",
          (len(footers), [k for k in footers if "GPU 使用率は、描画方式が Metal の時のみ表示されます。" not in (words[k] or "")],
           [w for w in words.values() if w and w.startswith("システム情報は、")],
           "  It is time and not work: light work that the system runs on the efficiency\n"
           "  cores or at a low clock reads higher for the same work. Two engines are\n"
           "  compared by the log's census line and not by this number\n"
           "  ([Time is not work](#time-is-not-work)).\n" in read_source("docs/debugging.md")),
          (1, [], [], True))
    check("...and nothing of the launcher's says frame rate; the one left in its Swift is the saved key's",
          ("rame rate" in catalog, "フレームレート" in catalog, re.findall(r"(?i)\w*framerate\w*", swift)),
          (False, False, ["frameRate"]))
    mk = (ROOT / "Makefile").read_text()
    check("`make` builds the check from the file the app compiles",
          ("$(BUILD)/system_info_check: tools/system_info_check.swift ios32/SystemInfo.swift\n" in mk,
           re.search(r"(?m)^all: (?:.*\\\n)*.*\$\(BUILD\)/system_info_check ", mk) is not None), (True, True))


def _home_hold_answers() -> tuple[str, dict[str, str]]:
    """ios32/HomeHold.swift and ios32/HomeTap.swift as the app compiles them, run by tools/home_hold_check.swift.

    Built into build/tmp/home_hold_check when any of the files is newer than
    what is there. Returns (why it could not be asked, empty when it was; each
    case's name and what it answered).
    """
    out = ROOT / "build/tmp/home_hold_check"
    out.mkdir(parents=True, exist_ok=True)
    binary = out / "check"
    sources = [ROOT / "ios32/HomeHold.swift", ROOT / "ios32/HomeTap.swift", ROOT / "tools/home_hold_check.swift"]
    if not binary.exists() or any(binary.stat().st_mtime < p.stat().st_mtime for p in sources):
        r = subprocess.run(["xcrun", "--sdk", "macosx", "swiftc", "-parse-as-library", "-module-cache-path",
                            str(ROOT / "build/swift-module-cache"), *map(str, sources), "-o", str(binary)],
                           capture_output=True, text=True, timeout=600)
        if r.returncode != 0:
            return "it does not build: " + r.stderr.strip()[-2000:], {}
    ran = subprocess.run([str(binary)], capture_output=True, text=True, timeout=60)
    if ran.returncode != 0:
        return f"it exited {ran.returncode}: {ran.stderr.strip()[-2000:]}", {}
    return "", {m[1].strip(): m[2] for m in re.finditer(r"(?m)^(.{44})(.*)$", ran.stdout)}


def _run_catalyst_driver(name: str, source: str, files: tuple[Path, ...] = ()) -> tuple[str, list[str]]:
    """Builds `source` for Mac Catalyst as an app called `name`, opens it without bringing it forward, and
    returns (why it could not be run, empty when it was; what it printed).

    `files` are compiled with it as they are, for a driver of the app's own files whole.
    """
    sdk = subprocess.run(["xcrun", "--sdk", "macosx", "--show-sdk-path"], capture_output=True, text=True).stdout.strip()
    frameworks = f"{sdk}/System/iOSSupport/System/Library/Frameworks"
    with tempfile.TemporaryDirectory() as tmp:
        main = Path(tmp) / "main.swift"
        main.write_text(source)
        app = Path(tmp) / f"{name}.app"
        (app / "Contents/MacOS").mkdir(parents=True)
        try:
            built = subprocess.run(
                ["xcrun", "--sdk", "macosx", "swiftc", "-parse-as-library",
                 "-target", f"{platform.machine()}-apple-ios17.0-macabi", "-sdk", sdk, "-Fsystem", frameworks,
                 "-module-cache-path", str(Path(tmp) / "modules"), *map(str, files), str(main),
                 "-o", str(app / f"Contents/MacOS/{name}")], capture_output=True, text=True, timeout=600)
        except subprocess.TimeoutExpired:
            return "the driver took more than ten minutes to build", []
        if built.returncode != 0:
            return "the driver does not build: " + built.stderr.strip()[-2000:], []
        with open(app / "Contents/Info.plist", "wb") as f:
            plistlib.dump({"CFBundleExecutable": name, "CFBundleIdentifier": f"test.ios32.{name.lower()}",
                           "CFBundleName": name, "CFBundlePackageType": "APPL",
                           "CFBundleShortVersionString": "1.0", "CFBundleVersion": "1", "UIDeviceFamily": [2]}, f)
        subprocess.run(["codesign", "-s", "-", "--force", str(app)], capture_output=True, text=True)
        said, err = Path(tmp) / "out", Path(tmp) / "err"
        try:
            ran = subprocess.run(["open", "-g", "-j", "-W", "-n", "--stdout", str(said), "--stderr", str(err),
                                  str(app)], capture_output=True, text=True, timeout=120)
        except subprocess.TimeoutExpired:
            return "the driver did not finish in two minutes", []
        text = said.read_text() if said.exists() else ""
        if ran.returncode != 0 and not text:
            return ("there is no window server to open an app in here (open says: "
                    + (ran.stderr.strip() or f"exit {ran.returncode}") + ")"), []
        return "", text.splitlines()


_EDIT_MODE_DRIVER = r"""// Written by tests/checks/launcher.py,
// check_the_edit_button_changes_the_bar_without_an_animation: a navigation
// stack shaped as LauncherView's apps is, with the edit mode binding cut from
// it, and probes in the bar and in the content that say which edit mode they
// are handed and whether the change came animated.
import UIKit
import SwiftUI

func say(_ line: String) { print(line); fflush(stdout) }

final class Log {
    nonisolated(unsafe) static var lines: [String] = []
    nonisolated(unsafe) static var bar: Binding<EditMode>?
    nonisolated(unsafe) static var grid: Binding<EditMode>?
    static func take() -> [String] { defer { lines = [] }; return Set(lines).sorted() }
}

/// In the bar, beside EditButton: what the bar is handed, and how.
struct BarProbe: View {
    @Environment(\.editMode) var mode
    var body: some View {
        let editing = mode?.wrappedValue.isEditing == true
        Text(editing ? "Done" : "Edit")
            .transaction { t in Log.lines.append("bar \(editing ? "active" : "inactive") \(t.animation == nil ? "unanimated" : "animated")") }
            .onAppear { Log.bar = mode }
    }
}

/// In the content, where the tiles and the hold are.
struct GridProbe: View {
    @Environment(\.editMode) var mode
    var body: some View {
        let editing = mode?.wrappedValue.isEditing == true
        Rectangle().frame(width: editing ? 60 : 40, height: 40)
            .transaction { t in Log.lines.append("grid \(editing ? "active" : "inactive") \(t.animation == nil ? "unanimated" : "animated")") }
            .onAppear { Log.grid = mode }
    }
}

struct Apps: View {
    @State private var editMode: EditMode = .inactive
    var body: some View {
        NavigationStack {
            GridProbe()
            //@@ANIMATION@@
            .navigationTitle("Apps")
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) { EditButton() }
                ToolbarItem(placement: .navigationBarTrailing) { BarProbe() }
            }
            //@@ENVIRONMENT@@
        }
    }
//@@BINDING@@
}

@main final class AppDelegate: UIResponder, UIApplicationDelegate {
    var window: UIWindow?
    func application(_ a: UIApplication,
                     didFinishLaunchingWithOptions o: [UIApplication.LaunchOptionsKey: Any]?) -> Bool {
        let w = UIWindow(frame: CGRect(x: 0, y: 0, width: 600, height: 500))
        w.rootViewController = UIHostingController(rootView: Apps())
        w.makeKeyAndVisible()
        window = w
        let steps: [(String, () -> Void)] = [
            // What EditButton does with a press: the write, inside withAnimation.
            ("Edit, as EditButton writes it", { withAnimation { Log.bar?.wrappedValue = .active } }),
            ("Done, as EditButton writes it", { withAnimation { Log.bar?.wrappedValue = .inactive } }),
            // What the hold does: the write, from the content, outside any animation.
            ("a hold, as HoldToEdit writes it", { Log.grid?.wrappedValue = .active }),
        ]
        func run(_ i: Int) {
            guard i < steps.count else { exit(0) }
            _ = Log.take()
            steps[i].1()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                say("\(steps[i].0) | " + Log.take().joined(separator: "; "))
                run(i + 1)
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
            say("the bar and the grid are handed a binding | \(Log.bar != nil) \(Log.grid != nil)")
            run(0)
        }
        return true
    }
}
"""


# local: it reads what a Mac Catalyst app of its own shows and answers on this Mac; on a CI runner, a
# virtual Mac of macOS 27, it read otherwise or nothing.
@tier("local")
def check_the_edit_button_changes_the_bar_without_an_animation() -> None:
    """Edit is SwiftUI's EditButton, and the bar is handed each change of edit mode with no animation, the grid with its own.

    A quick press on Edit left it answering nothing on an iPhone of iOS 27.0.1
    (not on an iPad of iOS 16, not on the iOS 27.2 simulator). EditButton sets
    the edit mode inside withAnimation, and with the navigation stack's own
    edit mode that animation reached the bar, whose items are SwiftUI's hosts
    in UIKit's bar: Edit turning into Done and the ＋ arriving were animated
    changes of the bar, and the next press came while they ran.

    The button is still EditButton, with nothing put on it. What it writes is
    the launcher's edit mode, handed to the stack's content and its bar --
    the button, the ＋, the tiles, the hold -- as the EditMode environment
    through a binding that sets it with no animation, whatever the writer
    wrapped it in; the grid animates the change by an animation of its own on
    the value. There is one edit mode: nothing else keeps whether the grid is
    edited, the tiles' shake only reads it, and the hold sets it to active
    through the same binding.

    The binding is cut from ios32/LauncherView.swift into a stack of the same
    shape, with probes in the bar and in the content, and run by Mac
    Catalyst's SwiftUI: a write as EditButton makes it (inside withAnimation)
    and as the hold makes it reaches the bar unanimated and the grid animated,
    and both are handed the one binding. The stack's own edit mode, run the
    same way, hands the bar an animated change -- the case the fix is for.
    """
    print("\nthe edit button changes the bar without an animation")
    view = read_source("ios32/LauncherView.swift")
    try:
        binding = _swift_member(view, "    private var editModeWithoutAnimation: Binding<EditMode> {")
    except ValueError:
        check("the binding is where the cut looks for it", False, True)
        return
    fixed = (_EDIT_MODE_DRIVER.replace("//@@BINDING@@", binding)
             .replace("//@@ANIMATION@@", ".animation(.default, value: editMode)")
             .replace("//@@ENVIRONMENT@@", ".environment(\\.editMode, editModeWithoutAnimation)"))
    why, lines = _run_catalyst_driver("EditModeProbe", fixed)
    if why.startswith("there is no window server"):
        print(f"  \033[33mskip\033[0m {why}")
        return
    check("the driver runs", why, "")
    if why:
        return
    check("through the binding, the bar is handed each change with no animation and the grid with its own, from "
          "EditButton's write and from the hold's, and both read the one edit mode",
          lines,
          ["the bar and the grid are handed a binding | true true",
           "Edit, as EditButton writes it | bar active unanimated; grid active animated",
           "Done, as EditButton writes it | bar inactive unanimated; grid inactive animated",
           "a hold, as HoldToEdit writes it | bar active unanimated; grid active animated"])
    why, stack = _run_catalyst_driver("EditModeProbeAsItWas",
                                      _EDIT_MODE_DRIVER.replace("//@@BINDING@@", "").replace("//@@ANIMATION@@", "")
                                      .replace("//@@ENVIRONMENT@@", ""))
    check("...where with the stack's own edit mode, EditButton's write reaches the bar animated",
          (why, any(l.startswith("Edit, as EditButton writes it | ") and "bar active animated" in l for l in stack)),
          ("", True))

    def code(text: str) -> str:
        return re.sub(r"//[^\n]*", "", text)

    apps = view[view.index("    private var apps: some View {"):]
    apps = apps[:apps.index("\n    }\n")]
    swift = "".join(code(p.read_text()) for p in sorted((ROOT / "ios32").glob("*.swift")))
    check("the button is EditButton with nothing put on it, the grid animates the value, and the environment is "
          "handed out inside the stack and outside the toolbar",
          ("                LauncherBarItem(controls: GuestChromeWindow.shared.controls, "
           "placement: .navigationBarLeading) {\n" in apps
           and "                    EditButton()\n                }\n" in apps,
           _in_order(apps, "        NavigationStack {\n            appGrid\n",
                     "            .animation(.default, value: editMode)\n", "            .toolbar {\n",
                     "            .environment(\\.editMode, editModeWithoutAnimation)\n        }\n"),
           "                if editMode.isEditing {\n                    LauncherBarItem(controls: "
           "GuestChromeWindow.shared.controls, placement: .navigationBarTrailing) {" in apps,
           "    @State private var editMode: EditMode = .inactive\n" in view,
           "                    withTransaction(Transaction(animation: nil)) { editMode = mode }\n" in binding),
          (True, True, True, True, True))
    check("...one edit mode: no state of editing beside it, no animation put on a write of it, nothing that writes "
          "it but EditButton, the hold, the tap off the icons and the change of tab -- each through the binding -- "
          "and nothing on the button",
          ([w for w in ("HomeEditing", "pressEdit", "withAnimation { editMode", ".id(", "glassEffect",
                        "matchedGeometryEffect", ".buttonStyle(.glass") if w in swift],
           re.findall(r"\b(?:editMode|mode|editModeWithoutAnimation)\??\.wrappedValue = [^\n]*", swift),
           re.findall(r"\beditMode = [^\n]*", swift),
           "EditButton()" in swift and swift.count("EditButton()") == 1,
           re.search(r"EditButton\(\)\s*\.", swift) is not None),
          ([], ["editModeWithoutAnimation.wrappedValue = .inactive }", "mode?.wrappedValue = .active }",
                "mode?.wrappedValue = .inactive }"],
           ["editMode = mode }"], True, False))
    tile = view[view.index("private struct AppTile<"):]
    tile = tile[:tile.index("\n}\n")]
    check("...and the tiles read it from the environment and never write it; the shake follows it",
          ("    @Environment(\\.editMode) private var editMode\n" in tile,
           "    private var editing: Bool { editMode?.wrappedValue.isEditing == true }\n" in tile,
           "wrappedValue =" in code(tile), "        .onChange(of: shaking) { jiggle($0) }\n" in tile),
          (True, True, False, True))


@tier("mac")
def check_a_hold_on_an_icon_edits_the_grid() -> None:
    """A finger that stays on an icon after its menu is up sets the edit mode to active, as the home screen does, 1.5 s from the touch.

    The menu is SwiftUI's .contextMenu on the tile, which is
    UIContextMenuInteraction: a firm press brings it up on a phone with 3D
    Touch and a long press on one without, the system's choice. The home
    screen goes on from there: a finger that stays after its menu has come
    up, about a second after it, closes the menu and has the icons shake.
    Here it is a second and a half from the touch (HomeHold.duration), which
    is that second after the menu's half second.

    A recogniser on the grid's scroll view watches the finger from where it
    landed on an icon -- the icon's rectangle as the grid last drew it --
    and takes nothing from anyone: it recognises alongside every recogniser,
    prevents none and is prevented by none, and delays and cancels no touch,
    so the scroll, the press and the menu go on as they were. At the time it
    is due it asks the touch itself whether it is still down and where it
    is, rather than trusting what it was told after the menu took the
    finger; a finger that lifted or drifted more than ten points is no hold.
    A hold sets the edit mode EditButton writes to active, through the same
    binding (check_the_edit_button_changes_the_bar_without_an_animation),
    and every context menu in the window is then told to go. HomeHold's rule
    is run by tools/home_hold_check.swift.
    """
    print("\na hold on an icon edits the grid")
    why, got = _home_hold_answers()
    check("tools/home_hold_check builds and runs with ios32/HomeHold.swift", why, "")
    if why:
        return
    check("a hold is 1.5 s from the touch and allows 10 points: a finger that stays or drifts 10 is due at 1.5 s "
          "and not before; one that drifted further, even back again, and one that lifted, are not",
          [got.get(k) for k in ("the hold's time and slack", "a finger that stays", "a finger that drifts 10 points",
                                "...one that drifts 10.6 and comes back", "...and one that lifts")],
          ["(1.5, 10.0)", "(true, false, true, 51.5)", "(true, false, true)", "(false, false)", "(false, false)"])

    def code(text: str) -> str:
        return re.sub(r"//[^\n]*", "", text)

    view = read_source("ios32/LauncherView.swift")
    model = read_source("ios32/LauncherModel.swift")
    grid = view[view.index("            ScrollView {"):]
    grid = grid[:grid.index("\n        }\n")]
    watch = view[view.index("private final class HomeHoldRecogniser"):]
    watch = watch[:watch.index("\n}\n")]
    hold = view[view.index("private struct HoldToEdit: UIViewRepresentable {"):]
    hold = hold[:hold.index("\n}\n")]
    check("the menu is the tile's .contextMenu, which is UIContextMenuInteraction's 3D Touch or long press, and "
          "the hold is watched from inside the grid's scroll view",
          (view.count(".contextMenu {"), "HoldToEdit(onIcon: { model.hasIcon(at: $0) })\n" in grid,
           "onLongPressGesture" in code(view), "UILongPressGestureRecognizer" in code(view)),
          (1, True, False, False))
    check("...and a hold sets the edit mode EditButton writes, read from inside the stack, to active, and is not "
          "watched while it is active",
          ("    @Environment(\\.editMode) private var editMode\n" in hold,
           "        watch.held = { mode?.wrappedValue = .active }\n" in hold,
           "        watch.editing = mode?.wrappedValue.isEditing == true\n" in hold),
          (True, True, True))
    check("the watch takes nothing from anyone: it recognises alongside all, prevents none, is prevented by none, "
          "and delays and cancels no touch",
          ("        cancelsTouchesInView = false\n        delaysTouchesBegan = false\n"
           "        delaysTouchesEnded = false\n" in watch,
           "    override func canPrevent(_ other: UIGestureRecognizer) -> Bool { false }\n" in watch,
           "    override func canBePrevented(by other: UIGestureRecognizer) -> Bool { false }\n" in watch,
           "shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {\n        true\n" in watch,
           "state = .recognized" in watch or "state = .began" in watch),
          (True, True, True, True, False))
    check("...watches a finger that lands on an icon while the grid is not edited, from where and when it landed, "
          "until HomeHold.duration, in the common modes",
          ("        !editing && touch == nil && onIcon(t.location(in: nil))\n" in watch,
           "        hold = HomeHold(from: t.location(in: nil), began: t.timestamp)\n" in watch,
           "        RunLoop.main.add(due, forMode: .common)\n" in watch,
           "HomeHold.duration - (ProcessInfo.processInfo.systemUptime - t.timestamp)" in watch,
           "    func hasIcon(at point: CGPoint) -> Bool {\n"
           "        apps.contains { iconFrames[$0.directory]?.contains(point) == true }\n" in model),
          (True, True, True, True, True))
    due = watch[watch.index("    private func due() {"):]
    due = due[:due.index("\n    }\n")]
    check("...asks the touch itself when it is due, sets the edit mode, then tells every context menu in the window "
          "to go",
          ("        switch t.phase {\n        case .began, .moved, .stationary:\n"
           "            hold.moved(to: t.location(in: nil))\n        default:\n            hold.lifted()\n" in due,
           "        let done = hold.done(at: ProcessInfo.processInfo.systemUptime) && !editing\n" in due,
           0 < due.find("        held()\n") < due.find("Self.closeMenus(in: window)"),
           "for case let menu as UIContextMenuInteraction in view.interactions {\n            menu.dismissMenu()"
           in watch),
          (True, True, True, True))
    check("...and a cancel is not the end of the watch, which the menu taking the finger may be; a lift or a "
          "drift is",
          (_swift_member(watch, "    override func touchesCancelled(").count("letGo()"),
           _swift_member(watch, "    override func touchesEnded(").count("letGo()"),
           "        if hold?.holding == false { letGo() }\n" in watch),
          (0, 1, True))


_TAP_DRIVER = r"""// Written by tests/checks/launcher.py, check_a_tap_off_the_icons_ends_the_editing:
// a grid shaped as LauncherView's is -- a scroll view of icons with their
// names under them, in a navigation stack handed the edit mode through the
// launcher's binding -- with TapOffTheIcons and its recogniser cut from it and
// HomeTap as the app compiles it, and probes in the bar and the grid that say
// which edit mode they are handed and whether the change came animated.
import UIKit
import UIKit.UIGestureRecognizerSubclass
import SwiftUI

func say(_ line: String) { print(line); fflush(stdout) }

final class Log {
    nonisolated(unsafe) static var lines: [String] = []
    nonisolated(unsafe) static var bar: Binding<EditMode>?
    nonisolated(unsafe) static var icons: [CGRect] = []
    nonisolated(unsafe) static var names: [CGRect] = []
    nonisolated(unsafe) static var iconTaps = 0
    static func take() -> [String] { defer { lines = [] }; return Set(lines).sorted() }
}

struct BarProbe: View {
    @Environment(\.editMode) var mode
    var body: some View {
        let editing = mode?.wrappedValue.isEditing == true
        Text(editing ? "Done" : "Edit")
            .transaction { t in Log.lines.append("bar \(editing ? "active" : "inactive") \(t.animation == nil ? "unanimated" : "animated")") }
            .onAppear { Log.bar = mode }
    }
}

struct GridProbe: View {
    @Environment(\.editMode) var mode
    var body: some View {
        let editing = mode?.wrappedValue.isEditing == true
        Rectangle().frame(width: editing ? 60 : 40, height: 10)
            .transaction { t in Log.lines.append("grid \(editing ? "active" : "inactive") \(t.animation == nil ? "unanimated" : "animated")") }
    }
}

struct Frames: PreferenceKey {
    static let defaultValue: [String: CGRect] = [:]
    static func reduce(value: inout [String: CGRect], nextValue: () -> [String: CGRect]) {
        value.merge(nextValue()) { $1 }
    }
}

func measured(_ key: String) -> some View {
    GeometryReader { g in Color.clear.preference(key: Frames.self, value: [key: g.frame(in: .global)]) }
}

struct Apps: View {
    @State private var editMode: EditMode = .inactive
    var body: some View {
        NavigationStack {
            ScrollView {
                HStack(alignment: .top, spacing: 30) {
                    ForEach(0..<2) { i in
                        VStack(spacing: 6) {
                            Button { Log.iconTaps += 1 } label: { Rectangle().fill(.blue).frame(width: 60, height: 60) }
                                .background(measured("icon \(i)"))
                            Text("App \(i)").background(measured("name \(i)"))
                        }
                    }
                }
                .padding(20)
                GridProbe()
                TapOffTheIcons(offTheIcons: { HomeTap.endsEditing(at: $0, icons: Log.icons, reach: 8) })
                    .frame(width: 0, height: 0)
            }
            .onPreferenceChange(Frames.self) { f in
                Log.icons = ["icon 0", "icon 1"].compactMap { f[$0] }
                Log.names = ["name 0", "name 1"].compactMap { f[$0] }
            }
            .animation(.default, value: editMode)
            .navigationTitle("Apps")
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) { EditButton() }
                ToolbarItem(placement: .navigationBarTrailing) { BarProbe() }
            }
            .environment(\.editMode, editModeWithoutAnimation)
        }
    }
//@@BINDING@@
}
//@@WATCH@@
//@@RULE@@

func everything(_ v: UIView) -> [UIView] { [v] + v.subviews.flatMap(everything) }

@main final class AppDelegate: UIResponder, UIApplicationDelegate {
    var window: UIWindow?
    func application(_ a: UIApplication,
                     didFinishLaunchingWithOptions o: [UIApplication.LaunchOptionsKey: Any]?) -> Bool {
        let w = UIWindow(frame: CGRect(x: 0, y: 0, width: 600, height: 500))
        w.rootViewController = UIHostingController(rootView: Apps())
        w.makeKeyAndVisible()
        window = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
            let watches = everything(w).flatMap { v in
                (v.gestureRecognizers ?? []).compactMap { $0 as? HomeTapRecogniser }.map { (v, $0) }
            }
            say("the watch is on the grid's scroll view, once | \(watches.count) "
                + "\(watches.allSatisfy { $0.0 is UIScrollView })")
            guard let (scroll, tap) = watches.first, Log.icons.count == 2, Log.names.count == 2 else { exit(0) }
            say("...and takes nothing from anyone | \(tap.cancelsTouchesInView) \(tap.delaysTouchesBegan) "
                + "\(tap.delaysTouchesEnded) \(tap.numberOfTapsRequired) \(tap.numberOfTouchesRequired)")
            let icon = Log.icons[0], name = Log.names[0]
            let below = scroll.convert(CGPoint(x: scroll.bounds.midX, y: scroll.bounds.maxY - 10), to: nil)
            let points: [(String, CGPoint)] = [
                ("an icon", CGPoint(x: icon.midX, y: icon.midY)),
                ("its badge", CGPoint(x: icon.minX - 5, y: icon.minY - 5)),
                ("its name", CGPoint(x: name.midX, y: name.midY)),
                ("between two icons", CGPoint(x: (Log.icons[0].maxX + Log.icons[1].minX) / 2, y: icon.midY)),
                ("the wallpaper below", below),
            ]
            let onTheGrid = scroll.convert(scroll.bounds, to: nil)
            say("every point is on the grid's scroll view | \(points.allSatisfy { onTheGrid.contains($0.1) })")
            func asked() -> String { points.map { "\($0.0) \(tap.takes($0.1))" }.joined(separator: ", ") }
            let steps: [(String, () -> String)] = [
                ("not edited, the watch is given", { asked() }),
                ("Edit, as EditButton writes it", { withAnimation { Log.bar?.wrappedValue = .active }; return "" }),
                ("edited, the watch is given", { asked() }),
                ("a tap off the icons, as UIKit sends it", { tap.recognised(); return "" }),
                ("then the watch is given", { asked() }),
                ("a tap sent while not edited", { tap.recognised(); return "" }),
            ]
            func run(_ i: Int) {
                guard i < steps.count else {
                    say("an icon's own tap was never sent | \(Log.iconTaps)")
                    exit(0)
                }
                _ = Log.take()
                let now = steps[i].1()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                    say("\(steps[i].0) | " + (now.isEmpty ? Log.take().joined(separator: "; ") : now))
                    run(i + 1)
                }
            }
            run(0)
        }
        return true
    }
}
"""


# local: it reads what a Mac Catalyst app of its own shows and answers on this Mac; on a CI runner, a
# virtual Mac of macOS 27, it read otherwise or nothing.
@tier("local")
def check_a_tap_off_the_icons_ends_the_editing() -> None:
    """While the grid is edited, a tap that lands on no app ends the editing, as the home screen's does; a tap on an icon does not.

    Beside Done, a tap off the icons is the home screen's way out of editing:
    between the icons, on a name, on the wallpaper below the last row. A tap
    on an icon still does what it did while the grid is edited, which is
    nothing (AppTile.tapped), and one on the badge over its corner still
    deletes -- so an icon keeps a tap with the reach of its badges round it
    (HomeTap, run by tools/home_hold_check.swift).

    The tap is UIKit's own, a UITapGestureRecognizer on the grid's scroll
    view found by walking up as the hold's watch is found, so a drag that
    scrolls the grid is none. It takes nothing from anyone: it recognises
    alongside every recogniser, prevents none and is prevented by none, and
    delays and cancels no touch -- and it is given no touch unless the grid is
    edited and the touch lands off the icons. Its tap sets the edit mode to
    inactive, the value Done sets, through the launcher's binding, so the bar
    is handed it with no animation and the grid animates it by its own.

    TapOffTheIcons and its recogniser are cut from ios32/LauncherView.swift
    into a grid of the same shape and run by Mac Catalyst's SwiftUI, with
    HomeTap as the app compiles it: the watch is found on the scroll view,
    once; it is given a touch on the wallpaper, between icons and on a name
    only while the grid is edited, and never one on an icon or its badge; and
    its tap ends the editing as Done does.
    """
    print("\na tap off the icons ends the editing")
    why, got = _home_hold_answers()
    check("tools/home_hold_check builds and runs with ios32/HomeTap.swift", why, "")
    if why:
        return
    check("a tap on an icon, its corner or its badge keeps the editing; one past the badges' reach, between two "
          "icons, on a name, below the last row or on a grid with no icons ends it",
          [got.get(k) for k in ("a tap on an icon, its corner, its badge", "...the other icon, and its badge's edge",
                                "a tap just past a badge's reach", "...between two icons, on a name, below",
                                "...and on a grid with no icons")],
          ["(false, false, false, false)", "(false, false)", "(true, true, true)", "(true, true, true)", "true"])

    def code(text: str) -> str:
        return re.sub(r"//[^\n]*", "", text)

    view = read_source("ios32/LauncherView.swift")
    model = read_source("ios32/LauncherModel.swift")
    try:
        binding = _swift_member(view, "    private var editModeWithoutAnimation: Binding<EditMode> {")
        watch = view[view.index("private struct TapOffTheIcons: UIViewRepresentable {"):]
        watch = watch[:watch.index("\n}\n\n/// One app on the grid.") + 3]
    except ValueError:
        check("the watch and the binding are where the cut looks for them", False, True)
        return
    rule = re.sub(r"(?m)^import .*\n", "", read_source("ios32/HomeTap.swift"))
    why, lines = _run_catalyst_driver("TapOffProbe", _TAP_DRIVER.replace("//@@BINDING@@", binding)
                                      .replace("//@@WATCH@@", watch).replace("//@@RULE@@", rule))
    if why.startswith("there is no window server"):
        print(f"  \033[33mskip\033[0m {why}")
    else:
        check("the driver runs", why, "")
        if not why:
            check("the watch is on the grid's scroll view, takes nothing from anyone, is given a touch off the icons "
                  "only while the grid is edited and never one on an icon or its badge, and its tap ends the editing "
                  "as Done does: the bar unanimated, the grid by its own animation",
                  lines,
                  ["the watch is on the grid's scroll view, once | 1 true",
                   "...and takes nothing from anyone | false false false 1 1",
                   "every point is on the grid's scroll view | true",
                   "not edited, the watch is given | an icon false, its badge false, its name false, "
                   "between two icons false, the wallpaper below false",
                   "Edit, as EditButton writes it | bar active unanimated; grid active animated",
                   "edited, the watch is given | an icon false, its badge false, its name true, "
                   "between two icons true, the wallpaper below true",
                   "a tap off the icons, as UIKit sends it | bar inactive unanimated; grid inactive animated",
                   "then the watch is given | an icon false, its badge false, its name false, "
                   "between two icons false, the wallpaper below false",
                   "a tap sent while not edited | ",
                   "an icon's own tap was never sent | 0"])
    grid = view[view.index("            ScrollView {"):]
    grid = grid[:grid.index("\n        }\n")]
    check("the watch is in the grid's scroll view, asking the icons as the grid last drew them with the badges' "
          "reach round each",
          ("TapOffTheIcons(offTheIcons: { model.endsEditing(at: $0, reach: look.badgeReach) })\n" in grid,
           "    func endsEditing(at point: CGPoint, reach: CGFloat) -> Bool {\n"
           "        HomeTap.endsEditing(at: point, icons: apps.compactMap { iconFrames[$0.directory] }, reach: reach)\n"
           in model),
          (True, True))
    check("...is given a touch where the driver's points are asked: at its place in the window, by takes, with "
          "nothing else to say no and every recogniser alongside",
          ("    func gestureRecognizer(_ g: UIGestureRecognizer, shouldReceive t: UITouch) -> Bool {\n"
           "        takes(t.location(in: nil))\n    }\n" in watch,
           "    func takes(_ point: CGPoint) -> Bool {\n        editing && offTheIcons(point)\n    }\n" in watch,
           "shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {\n        true\n" in watch,
           "    override func canPrevent(_ other: UIGestureRecognizer) -> Bool { false }\n" in watch,
           "    override func canBePrevented(by other: UIGestureRecognizer) -> Bool { false }\n" in watch),
          (True, True, True, True, True))
    check("...writes the edit mode EditButton writes, read from inside the stack, to inactive and nothing else",
          ("    @Environment(\\.editMode) private var editMode\n" in watch,
           "        watch.tapped = { mode?.wrappedValue = .inactive }\n" in watch,
           "        watch.editing = mode?.wrappedValue.isEditing == true\n" in watch,
           re.findall(r"wrappedValue = [^\n]*", code(watch))),
          (True, True, True, ["wrappedValue = .inactive }"]))
    tapped = view[view.index("    private func tapped() {"):]
    tapped = tapped[:tapped.index("\n    }\n")]
    check("...and an icon's own tap is as it was: nothing while the grid is edited, and no write of the edit mode",
          ("        guard !editing, app.state != .shadowed else { return }\n        launch()" in tapped,
           "editMode" in code(tapped)),
          (True, False))


_SETTINGS_TAB_DRIVER = r"""// Written by tests/checks/launcher.py, check_leaving_for_the_settings_ends_the_editing:
// a TabView shaped as LauncherView's is -- the grid's navigation stack and a
// settings tab, chosen by the launcher's selection -- with the edit mode's
// binding and the change of tab cut from it, and probes that say which edit
// mode the grid's bar and content are handed and how it changed.
import UIKit
import SwiftUI

func say(_ line: String) { print(line); fflush(stdout) }

final class Log {
    nonisolated(unsafe) static var lines: [String] = []
    nonisolated(unsafe) static var bar: Binding<EditMode>?
    nonisolated(unsafe) fileprivate static var tab: Binding<LauncherTab>?
    nonisolated(unsafe) static var state: () -> EditMode = { .inactive }
    static func take() -> [String] { defer { lines = [] }; return Set(lines).sorted() }
}

struct BarProbe: View {
    @Environment(\.editMode) var mode
    var body: some View {
        let editing = mode?.wrappedValue.isEditing == true
        Text(editing ? "Done" : "Edit")
            .onAppear { Log.bar = mode }
    }
}

struct GridProbe: View {
    @Environment(\.editMode) var mode
    var body: some View {
        let editing = mode?.wrappedValue.isEditing == true
        Rectangle().frame(width: editing ? 60 : 40, height: 10)
            .onAppear { Log.lines.append("the grid appears \(editing ? "active" : "inactive")") }
    }
}

/// Beside the tabs, the launcher's edit mode itself, and how each change of it came.
struct StateProbe: View {
    let mode: EditMode
    var body: some View {
        Rectangle().frame(width: mode.isEditing ? 2 : 1, height: 1)
            .transaction { t in Log.lines.append("edit mode \(mode.isEditing ? "active" : "inactive") \(t.animation == nil ? "unanimated" : "animated")") }
    }
}

struct Launcher: View {
    @State private var editMode: EditMode = .inactive
//@@TAB@@
    var body: some View {
        TabView(selection: $tab) {
            NavigationStack {
                GridProbe()
                    .animation(.default, value: editMode)
                    .navigationTitle("Apps")
                    .toolbar {
                        ToolbarItem(placement: .navigationBarLeading) { EditButton() }
                        ToolbarItem(placement: .navigationBarTrailing) { BarProbe() }
                    }
                    .environment(\.editMode, editModeWithoutAnimation)
            }
            .tabItem { Label("Apps", systemImage: "square.grid.2x2") }
            .tag(LauncherTab.apps)
            NavigationStack { Text("Settings") }
                .tabItem { Label("Settings", systemImage: "gearshape") }
                .tag(LauncherTab.settings)
        }
//@@CHANGE@@
        .background(StateProbe(mode: editMode))
        .onAppear {
            Log.tab = $tab
            Log.state = { editMode }
        }
    }
//@@BINDING@@
}
//@@TABS@@

@main final class AppDelegate: UIResponder, UIApplicationDelegate {
    var window: UIWindow?
    func application(_ a: UIApplication,
                     didFinishLaunchingWithOptions o: [UIApplication.LaunchOptionsKey: Any]?) -> Bool {
        let w = UIWindow(frame: CGRect(x: 0, y: 0, width: 600, height: 500))
        w.rootViewController = UIHostingController(rootView: Launcher())
        w.makeKeyAndVisible()
        window = w
        let steps: [(String, () -> Void)] = [
            ("Edit, as EditButton writes it", { withAnimation { Log.bar?.wrappedValue = .active } }),
            // The tab bar's own write, in an animation for good measure: the
            // edit mode's binding is what decides how its change comes.
            ("Settings, as the tab bar chooses it", { withAnimation { Log.tab?.wrappedValue = .settings } }),
            ("Apps, chosen again", { Log.tab?.wrappedValue = .apps }),
        ]
        func run(_ i: Int) {
            guard i < steps.count else { exit(0) }
            _ = Log.take()
            steps[i].1()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                let lines = Log.take().filter { !$0.hasPrefix("edit mode") || i < 2 }
                say("\(steps[i].0) | \(Log.state().isEditing ? "editing" : "not editing") | "
                    + lines.joined(separator: "; "))
                run(i + 1)
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
            say("the tab and the bar are handed a binding | \(Log.tab != nil) \(Log.bar != nil)")
            run(0)
        }
        return true
    }
}
"""


# local: it reads what a Mac Catalyst app of its own shows and answers on this Mac; on a CI runner, a
# virtual Mac of macOS 27, it read otherwise or nothing.
@tier("local")
def check_leaving_for_the_settings_ends_the_editing() -> None:
    """Choosing the Settings tab while the grid is edited ends the editing, so the grid is not edited when it is come back to.

    It was: the edit mode is the launcher's state and outlives the tab, so
    after a visit to Settings the icons were still shaking with their badges on.
    The TabView has a selection now, and a change of it to anything but Apps
    sets the edit mode to inactive, the value Done sets, through the
    launcher's binding -- so the change comes with no animation, whatever the
    tab bar wrapped its own write in. On the TabView and not inside a tab,
    where every modifier that has to answer whichever tab is showing is.

    The binding, the selection and the change are cut from
    ios32/LauncherView.swift into a TabView of the same shape and run by Mac
    Catalyst's SwiftUI: Edit, then Settings chosen inside an animation, leaves
    the edit mode inactive, changed unanimated, and Apps chosen again shows
    a grid that is not edited. Without the change, as it was, the grid comes
    back edited.
    """
    print("\nleaving for the settings ends the editing")
    view = read_source("ios32/LauncherView.swift")
    try:
        binding = _swift_member(view, "    private var editModeWithoutAnimation: Binding<EditMode> {")
        tab = re.search(r"(?m)^    @State private var tab: LauncherTab = \.apps\n", view).group(0)
        tabs = re.search(r"(?ms)^private enum LauncherTab: Hashable \{\n.*?^\}\n", view).group(0)
        change = re.search(r"(?m)^        \.onChange\(of: tab\) \{ now in\n(?:.*\n)*?^        \}\n", view).group(0)
    except (ValueError, AttributeError):
        check("the selection, the change and the binding are where the cut looks for them", False, True)
        return
    driver = (_SETTINGS_TAB_DRIVER.replace("//@@BINDING@@", binding).replace("//@@TAB@@", tab.rstrip("\n"))
              .replace("//@@TABS@@", tabs))
    why, lines = _run_catalyst_driver("SettingsTabProbe", driver.replace("//@@CHANGE@@", change.rstrip("\n")))
    if why.startswith("there is no window server"):
        print(f"  \033[33mskip\033[0m {why}")
    else:
        check("the driver runs", why, "")
        if not why:
            check("Settings chosen while the grid is edited ends the editing, unanimated whatever the tab bar's write "
                  "came in, and Apps chosen again shows a grid that is not edited",
                  lines,
                  ["the tab and the bar are handed a binding | true true",
                   "Edit, as EditButton writes it | editing | edit mode active unanimated",
                   "Settings, as the tab bar chooses it | not editing | edit mode inactive unanimated",
                   "Apps, chosen again | not editing | the grid appears inactive"])
            why, was = _run_catalyst_driver("SettingsTabProbeAsItWas", driver.replace("//@@CHANGE@@", ""))
            check("...where without the change, as it was, the grid comes back edited",
                  (why, was[-1:]), ("", ["Apps, chosen again | editing | the grid appears active"]))
    body = view[view.index("    var body: some View {\n        TabView(selection: $tab) {"):]
    body = body[:body.index("\n    }\n")]
    check("the TabView is chosen by the launcher's selection, each tab tagged, and the change is on the TabView, "
          "outside both tabs, writing through the binding",
          ("            apps\n                .tabItem { Label(\"Apps\", systemImage: \"square.grid.2x2\") }\n"
           "                .tag(LauncherTab.apps)\n" in body,
           "                .tag(LauncherTab.settings)\n        }\n" in body,
           change in body, "if now != .apps { editModeWithoutAnimation.wrappedValue = .inactive }" in change,
           view.count(".onChange(of: tab)")),
          (True, True, True, True, 1))


_RESTART_DRIVER = r"""// Written by tests/checks/launcher.py, check_a_restart_goes_straight_to_the_launch_card:
// LauncherModel's restart, startAgain and stop(then:) as ios32/LauncherModel.swift
// has them, over stand-ins for the runtime, the overlay, the launch card, the
// transition and the turn that say what they were asked, in order.
import Foundation
import CoreGraphics

enum Log {
    nonisolated(unsafe) static var events: [(at: Date, what: String)] = []
}
func note(_ what: String) { Log.events.append((Date(), what)) }

struct Animation { static func easeIn(duration: Double) -> Animation { Animation() } }
func withAnimation<R>(_ animation: Animation? = nil, _ body: () throws -> R) rethrows -> R { try body() }

final class Ios32AppEntry {
    enum State { case ready, notLowered }
    let title = "App", directory = "App"
    var state = State.ready
}
struct LauncherMessage { let message: String }
enum ScreenFit { case automatic }
struct Mask {
    let name: String
    static let allButUpsideDown = Mask(name: "the list's")
}
enum HostOrientation {
    static func mask(for app: Ios32AppEntry) -> Mask { Mask(name: "the app's") }
    static func adopt(_ mask: Mask) { note("turned to \(mask.name)") }
    struct Held { let rawValue = 3 }
    static var current: Held { Held() }
}
enum HostFollow {
    static func end() { note("followed no more") }
}
enum GuestTransition {
    struct GuestShape {}
    static let duration = 0.35
    nonisolated(unsafe) static var fit = ScreenFit.automatic { didSet { note("fit") } }
    nonisolated(unsafe) static var shapeBeforeTheBoot: GuestShape? {
        didSet { note(shapeBeforeTheBoot == nil ? "shape forgotten" : "shape worked out") }
    }
    static func restoreLauncherRoot() { note("root restored") }
    static func lowerLauncherRoot() { note("root lowered") }
    static func giveTheListItsBarBack() { note("bar given back") }
    static func push(from icon: CGRect?, completion: @escaping () -> Void) { note("push") }
    static func pop(to icon: CGRect?, completion: @escaping () -> Void) {
        note("pop")
        RunLoop.main.add(Timer(timeInterval: duration, repeats: false) { _ in completion() }, forMode: .common)
    }
}
enum LaunchIndicatorWindow {
    enum Phase { case converting, starting }
    static func show(title: String, for app: Ios32AppEntry? = nil, phase: Phase = .starting) {
        note("card up \(phase)")
    }
    static func hide() { note("card down") }
}
final class GuestChromeWindow {
    nonisolated(unsafe) static let shared = GuestChromeWindow()
    func hide() { note("overlay down") }
    func showAgain() { note("overlay up") }
}
enum Ios32Runtime {
    nonisolated(unsafe) static var sessions = 0
    static func stop() {
        note(sessions > 0 ? "session stopped" : "no session to stop")
        sessions = 0
    }
    static func settleCameraAccess(for app: Ios32AppEntry, then start: @escaping () -> Void) {
        note("camera settled")
        start()
    }
    static func setHeldOrientation(_ orientation: Int) { note("held \(orientation)") }
    // Another entry each time it is read, which says of the app what is so by then.
    nonisolated(unsafe) static var hasImage = true
    static func catalog() -> [Ios32AppEntry] {
        let app = Ios32AppEntry()
        app.state = hasImage ? .ready : .notLowered
        return [app]
    }
}

@MainActor
final class Model {
    var apps: [Ios32AppEntry] = []
    var imageStays = false
    private func discardTheImage(of app: Ios32AppEntry) -> LauncherMessage? {
        note("image taken away")
        if imageStays { return LauncherMessage(message: "it stays") }
        Ios32Runtime.hasImage = false
        return nil
    }
    var running: Ios32AppEntry? { didSet { note(running == nil ? "running nothing" : "running the app") } }
    var openedFrom: CGRect?
    var converting: Int?
    var installing: Int?
    var screen = ScreenFit.automatic
//@@RELAUNCHING@@
    func launch(_ app: Ios32AppEntry) { note("launch") }
    private func prepare(_ app: Ios32AppEntry, then: (() -> Void)?) {
        note(app.state == .notLowered ? "conversion and boot" : "boot")
        Ios32Runtime.sessions = 1
    }
    private func shapeBeforeTheBoot(of app: Ios32AppEntry) -> GuestTransition.GuestShape? { .init() }
//@@CUT@@
}

@main
enum Driver {
    @MainActor static func scenario(_ name: String, converting: Bool = false, twice: Bool = false,
                                    stopAfter: Double? = nil, again: Bool = false, imageStays: Bool = false) {
        let model = Model()
        let app = Ios32AppEntry()
        model.running = app
        model.converting = converting ? 1 : nil
        model.imageStays = imageStays
        Ios32Runtime.hasImage = true
        Ios32Runtime.sessions = 1
        Log.events = []
        if again { model.restart(convertingAgain: true) } else { model.restart() }
        if twice { model.restart() }
        print("\(name), inside the answer | " + Log.events.map(\.what).joined(separator: ", "))
        if let stopAfter {
            RunLoop.main.add(Timer(timeInterval: stopAfter, repeats: false) { _ in
                MainActor.assumeIsolated {
                    note("-- Stop")
                    model.stop(then: nil)
                }
            }, forMode: .common)
        }
        RunLoop.main.run(until: Date().addingTimeInterval(1.2))
        print("\(name) | " + Log.events.map(\.what).joined(separator: ", "))
        let at = { (what: String) in Log.events.first { $0.what == what }?.at }
        if let boot = at("boot"), let stopped = at("session stopped"), let card = at("card up starting") {
            print("\(name), the boot a push's length after the stop and the card | "
                  + "\(boot.timeIntervalSince(stopped) >= 0.34) \(boot.timeIntervalSince(card) >= 0.34)")
        }
        withExtendedLifetime(model) {}
    }

    @MainActor static func main() {
        scenario("a restart")
        scenario("two at once", twice: true)
        scenario("Stop while the card waits for the boot", stopAfter: 0.1)
        scenario("a restart during a conversion", converting: true)
        scenario("converted again", again: true)
        scenario("...where the image stays", again: true, imageStays: true)
    }
}
"""


@tier("mac")
def check_a_restart_goes_straight_to_the_launch_card() -> None:
    """Restart ends the session and boots the app again under the launch card, with no list, no pop and no push between.

    It was a quit and a launch: stop(then:) handed over to launch, so the app
    shrank back into its icon, the list was there for a moment, and the app
    grew out of the icon again before the card came up. The session is still
    ended whole and a new one booted -- the runtime's stop, then prepare and
    the boot -- but `running` stays the app throughout, so the black behind
    a guest, the hidden tab bar and the way out stay where they are; the
    overlay is taken down with the session and put up again for the next
    (GuestChromeWindow.showAgain); and the launch card comes up at once, the
    boot a push's length after the stop, which is the least there ever was
    between a stop and the next boot.

    restart, startAgain and stop(then:) are cut from ios32/LauncherModel.swift
    and run over stand-ins that say what they were asked, in order: nothing
    inside the question's answer; then the session's end and the next one's
    start, ending in the card and, 0.35 s later, the boot -- and never the pop,
    the push, `running` changed or the list's orientation. Two restarts at once
    are one. Stop while the card waits stops the session as it always does
    and nothing boots. On top of a conversion, which cannot be stopped half
    way, it is what it was: the stop, then launch.

    An app that is to be converted again is restarted the same way. Its image goes
    once the session that reads it has ended, and what boots is the app as the
    catalog has it then, which the boot converts first; with the image still
    there it starts with that.
    """
    print("\na restart goes straight to the launch card")
    model = read_source("ios32/LauncherModel.swift")
    try:
        cut = "\n".join(_swift_member(model, start) for start in (
            "    func stop(then: (() -> Void)?) {", "    func restart(convertingAgain: Bool = false) {",
            "    private func startAgain("))
        relaunching = re.search(r"(?m)^    private var relaunching: Timer\?\n", model).group(0)
    except (ValueError, AttributeError):
        check("restart, startAgain and stop(then:) are where the cut looks for them", False, True)
        return
    out = ROOT / "build/tmp/restart_check"
    out.mkdir(parents=True, exist_ok=True)
    (out / "main.swift").write_text(_RESTART_DRIVER.replace("//@@CUT@@", cut)
                                    .replace("//@@RELAUNCHING@@", relaunching.rstrip("\n")))
    # Without its warnings: the cut captures the app in the timers' @Sendable
    # closures, as the app's own code does, and says so.
    r = subprocess.run(["xcrun", "--sdk", "macosx", "swiftc", "-parse-as-library", "-suppress-warnings",
                        "-target", f"{platform.machine()}-apple-macos14.0", "-module-cache-path",
                        str(ROOT / "build/swift-module-cache"), str(out / "main.swift"), "-o", str(out / "check")],
                       capture_output=True, text=True, timeout=600)
    ran = subprocess.run([str(out / "check")], capture_output=True, text=True, timeout=60) if r.returncode == 0 else None
    check("the cut builds and runs", (r.returncode, r.stderr.strip()[-1500:], ran.returncode if ran else None),
          (0, "", 0))
    if not ran:
        return
    again = ("card down, overlay down, followed no more, session stopped, root restored, shape forgotten, "
             "bar given back, held 3, turned to the app's, camera settled, fit, shape worked out, root lowered, "
             "overlay up, card up starting")
    converted = again.replace("bar given back, ", "bar given back, image taken away, running the app, ")
    check("the session ends and the next boots under the card at once, a push's length later, with `running` the "
          "app throughout and no pop, push or list; two at once are one; Stop while the card waits boots nothing; "
          "and on top of a conversion it is the stop, then launch, as it was",
          ran.stdout.splitlines(),
          ["a restart, inside the answer | ",
           f"a restart | {again}, boot",
           "a restart, the boot a push's length after the stop and the card | true true",
           "two at once, inside the answer | ",
           f"two at once | {again}, boot",
           "two at once, the boot a push's length after the stop and the card | true true",
           "Stop while the card waits for the boot, inside the answer | ",
           f"Stop while the card waits for the boot | {again}, -- Stop, card down, running nothing, pop, "
           "no session to stop, root restored, shape forgotten, bar given back, followed no more, "
           "turned to the list's",
           "a restart during a conversion, inside the answer | card down, running nothing, pop",
           "a restart during a conversion | card down, running nothing, pop, session stopped, root restored, "
           "shape forgotten, bar given back, followed no more, turned to the list's, launch",
           "converted again, inside the answer | ",
           f"converted again | {converted.replace('card up starting', 'card up converting')}, conversion and boot",
           "...where the image stays, inside the answer | ",
           f"...where the image stays | {converted}, boot",
           "...where the image stays, the boot a push's length after the stop and the card | true true"])
    chrome = read_source("ios32/GuestChrome.swift")
    window = chrome[chrome.index("final class GuestChromeWindow {"):]
    window = window[:window.index("\n}\n")]
    check("the overlay is put up again as it was last shown, which hide() keeps",
          ("        shownWith = (title, onStop, onRestart, onConvertAgain)\n" in _swift_member(window, "    func show(named title:"),
           "shownWith" in _swift_member(window, "    func hide() {"),
           "        show(named: shownWith.title, onStop: shownWith.onStop, onRestart: shownWith.onRestart,\n"
           "             onConvertAgain: shownWith.onConvertAgain)\n"
           in _swift_member(window, "    func showAgain() {")),
          (True, False, True))
    check("...and what is booted is the app the session was, by prepare, the way a launch boots it",
          ("                    self.prepare(app, then: nil)\n" in _swift_member(model, "    private func startAgain("),
           "LaunchIndicatorWindow.show(title: app.title, for: app," in _swift_member(model, "    private func startAgain(")),
          (True, True))


_WIDE_SCREEN_DRIVER = r"""// Written by tests/checks/launcher.py, check_the_wide_screen_is_the_safe_area:
// GuestTransition's room, strip and overlap as ios32/GuestChrome.swift has
// them, over stand-ins for the scene's measures and the runtime's answers,
// on the displays of a few devices.
import Foundation
import CoreGraphics

struct UIEdgeInsets { var top, left, bottom, right: CGFloat }
final class UIWindow {}
final class UIWindowScene { var windows: [UIWindow] = [] }
final class UIApplication {
    static let shared = UIApplication()
    var connectedScenes: [AnyObject] = []
}
enum ScreenFit { case automatic, threeToTwo }
enum GuestChromeOverlay {
//@@SIDE@@
}
final class GuestChromeWindow {
    static let shared = GuestChromeWindow()
    var window: UIWindow? = UIWindow()
}
enum Ios32Runtime {
    static var told = CGSize.zero
    static var turns = false
    static var standalone = false
    static func guestScreenSize() -> CGSize { told }
    static func guestTurnsItself() -> Bool { turns }
    static func isStandalone() -> Bool { standalone }
}
struct Room { var rect: CGRect }

enum GuestTransition {
    static var fit: ScreenFit = .automatic
    static var display = CGSize.zero
    static var insets = UIEdgeInsets(top: 0, left: 0, bottom: 0, right: 0)
    static func hostInsets(_ w: UIWindow) -> (insets: UIEdgeInsets, screen: CGSize)? { (insets, display) }
    static func screenSize(_ w: UIWindow) -> CGSize { display }
    static func devicesRoom(_ w: UIWindow) -> Room? { nil }
//@@CUT@@
    static func answers(_ w: UIWindow) -> (CGRect, Bool, CGRect) {
        (whole(safeArea(w)!), controlsOverlap(w), room(w))
    }
}

func r(_ x: CGRect) -> String { "\(Int(x.minX)),\(Int(x.minY)) \(Int(x.width))x\(Int(x.height))" }

let w = GuestChromeWindow.shared.window!
let displays: [(String, CGSize, UIEdgeInsets, Bool)] = [
    ("phone upright", CGSize(width: 402, height: 874), UIEdgeInsets(top: 62, left: 0, bottom: 34, right: 0), false),
    ("phone turned", CGSize(width: 874, height: 402), UIEdgeInsets(top: 0, left: 62, bottom: 21, right: 62), true),
    ("small phone", CGSize(width: 375, height: 667), UIEdgeInsets(top: 20, left: 0, bottom: 0, right: 0), false),
    ("tablet", CGSize(width: 768, height: 1024), UIEdgeInsets(top: 20, left: 0, bottom: 0, right: 0), false),
]
for (name, display, insets, turns) in displays {
    GuestTransition.display = display
    GuestTransition.insets = insets
    Ios32Runtime.turns = turns
    let told = GuestTransition.safeAreaSize()!
    Ios32Runtime.told = told
    let (safe, over, room) = GuestTransition.answers(w)
    print("\(name) | safe area \(r(safe)) | told \(Int(told.width))x\(Int(told.height)) | over \(over) | room \(r(room))")
    Ios32Runtime.told = CGSize(width: 320, height: 480)
    let (_, over2, room2) = GuestTransition.answers(w)
    print("\(name), told 320x480 | over \(over2) | room \(r(room2))")
    // The same app put on the device by itself (docs/standalone.md).
    Ios32Runtime.standalone = true
    let (_, over3, room3) = GuestTransition.answers(w)
    print("\(name), told 320x480, standalone | over \(over3) | room \(r(room3))")
    Ios32Runtime.standalone = false
}
"""


@tier("mac")
def check_the_wide_screen_is_the_safe_area() -> None:
    """“Use the whole screen” tells an app the safe area, gives it all of it, and puts the way out over its picture, held to press.

    It told the playfield: the safe area less the launcher's strip, so the
    app filled the room with the way out in a strip of black beside it --
    forty-four points of the display no app was given. It tells the safe
    area now, the display less the system's insets, in whole points and
    upright. Told that, the strip would cost the app the size it was told, so
    the rule a guest the display's own shape already has applies
    (check_a_way_out_over_the_picture_is_held): the picture has the whole
    safe area and the way out sits over it at the same place, half lit,
    taking no tap -- the game's own control in that corner is still the
    game's -- and pressed by a hold of two seconds.

    The room, the strip and the overlap are cut from ios32/GuestChrome.swift
    and run over stand-ins for the scene's measures and the runtime's
    answers, on an upright phone, a turned one (for a guest that turns
    itself), a small phone and a tablet: the size told is the safe area,
    the overlap is so, and the room is the safe area. An app told its own
    320x480 is as it was: its strip kept on a phone, where the strip is part
    of the band its picture leaves, and given up on the tablet, where the
    picture is held by the display's height and the strip would shrink it.
    """
    print("\nthe wide screen is the safe area")
    src = read_source("ios32/GuestChrome.swift")
    try:
        side = re.search(r"(?m)^    static let side: CGFloat = \d+$", src).group(0)
        bands = re.search(r"(?m)^    static let bandAcross: CGFloat = \d+\n    static let bandDown: CGFloat = "
                          r"GuestChromeOverlay\.side$", src).group(0)
        cut = bands + "\n" + "\n".join(_swift_member(src, start) for start in (
            "    static func controlBand(_ w: UIWindow) -> CGRect {",
            "    static func strip(_ w: UIWindow) -> CGRect {",
            "    static func playfield(_ w: UIWindow) -> CGRect? {",
            "    private static func room(_ w: UIWindow) -> CGRect {",
            "    static func controlsOverlap(_ w: UIWindow) -> Bool {",
            "    private static func whole(_ r: CGRect) -> CGRect {",
            "    private static func stage(in room: CGRect, _ w: UIWindow) -> CGRect {",
            "    static func safeAreaSize() -> CGSize? {",
            "    private static func safeArea(_ w: UIWindow) -> CGRect? {"))
    except (ValueError, AttributeError):
        check("the room, the strip and the overlap are where the cut looks for them", False, True)
        return
    out = ROOT / "build/tmp/wide_screen_check"
    out.mkdir(parents=True, exist_ok=True)
    (out / "main.swift").write_text(_WIDE_SCREEN_DRIVER.replace("//@@SIDE@@", side).replace("//@@CUT@@", cut))
    r = subprocess.run(["xcrun", "--sdk", "macosx", "swiftc", "-module-cache-path",
                        str(ROOT / "build/swift-module-cache"), str(out / "main.swift"), "-o", str(out / "check")],
                       capture_output=True, text=True, timeout=600)
    ran = subprocess.run([str(out / "check")], capture_output=True, text=True, timeout=60) if r.returncode == 0 else None
    check("the cut builds and runs", (r.returncode, r.stderr.strip()[-1500:], ran.returncode if ran else None),
          (0, "", 0))
    if not ran:
        return
    check("told the safe area -- upright, in whole points -- the guest has all of it and the way out is over "
          "its picture, on every display; a guest told 320x480 keeps the strip where the strip costs it nothing, "
          "and on the tablet, where the picture is held by the display's height, does not, as before",
          [l for l in ran.stdout.splitlines() if "standalone" not in l],
          ["phone upright | safe area 0,62 402x778 | told 402x778 | over true | room 0,62 402x778",
           "phone upright, told 320x480 | over false | room 0,106 402x734",
           "phone turned | safe area 62,0 750x381 | told 381x750 | over true | room 62,0 750x381",
           "phone turned, told 320x480 | over false | room 62,0 710x381",
           "small phone | safe area 0,20 375x647 | told 375x647 | over true | room 0,20 375x647",
           "small phone, told 320x480 | over false | room 0,64 375x603",
           "tablet | safe area 0,20 768x1004 | told 768x1004 | over true | room 0,20 768x1004",
           "tablet, told 320x480 | over true | room 0,20 768x1004"])
    check("...and a standalone app, which has no way out of the launcher's, keeps no strip for one: its room is the "
          "whole safe area on every display",
          [l for l in ran.stdout.splitlines() if "standalone" in l],
          ["phone upright, told 320x480, standalone | over false | room 0,62 402x778",
           "phone turned, told 320x480, standalone | over false | room 62,0 750x381",
           "small phone, told 320x480, standalone | over false | room 0,20 375x647",
           "tablet, told 320x480, standalone | over false | room 0,20 768x1004"])
    model = read_source("ios32/LauncherModel.swift")
    check("...which is what the launcher hands the runtime when 'Use the whole screen', or the tablet's switch, is on and "
          "the fit is automatic",
          ("        let want = expandedForThisDevice && screen == .automatic\n"
           "            ? (GuestTransition.safeAreaSize() ?? .zero) : .zero\n"
           "        Ios32Runtime.setExpandedScreen(want)\n" in model), True)
    check("...and the way out over the picture is not claimed by the window, and is pressed by the hold on the "
          "guest's windows (check_a_way_out_over_the_picture_is_held)",
          ("if controls.overlapping { return [] }" in src,
           "return controls.overlapping && !controls.asking && tracked == nil && onControl(t)" in src,
           "static let hold: TimeInterval = 2" in src,
           ".opacity(controls.inTheBar != nil ? 0 : controls.overlapping && !controls.holding ? 0.5 : 1)" in src),
          (True, True, True, True))


_WAY_OUT_PLACE_DRIVER = r"""// Written by tests/checks/launcher.py,
// check_the_way_out_is_beside_the_picture_or_wholly_on_it: the way out's place
// as ios32/GuestChrome.swift works it out -- the strip, the room, the picture
// and WayOutPlace -- and the ring a hold draws round it, over stand-ins for
// the scene's measures and the runtime's answers, on the open and the closed
// Duo and a few other displays. ios32/HostStatusBar.swift is built in.
import Foundation
import CoreGraphics

struct UIEdgeInsets { var top, left, bottom, right: CGFloat }
/// The window over the guest: its bounds are never read, since the picture is
/// asked of the screen the guest was told.
final class UIWindow { var bounds: CGRect { .zero } }
final class UIWindowScene { var windows: [UIWindow] = [] }
final class UIApplication {
    static let shared = UIApplication()
    var connectedScenes: [AnyObject] = []
}
enum ScreenFit { case automatic, threeToTwo }
enum GuestChromeOverlay {
//@@SIDE@@
//@@INSET@@
}
final class GuestChromeWindow {
    static let shared = GuestChromeWindow()
    var window: UIWindow? = UIWindow()
}
enum Ios32Runtime {
    static var told = CGSize.zero
    static var turns = false
    static var standalone = false
    static func guestScreenSize() -> CGSize { told }
    static func guestTurnsItself() -> Bool { turns }
    static func isStandalone() -> Bool { standalone }
}
struct Room { var rect: CGRect }
enum GuestHoldRing {
//@@RING@@
}

//@@PLACE@@

enum GuestTransition {
    static var fit: ScreenFit = .automatic
    static var display = CGSize.zero
    static var insets = UIEdgeInsets(top: 0, left: 0, bottom: 0, right: 0)
    struct GuestShape { var screen: CGSize; var turned: Bool }
    static func guestShape() -> GuestShape? {
        Ios32Runtime.told.width > 0 ? GuestShape(screen: Ios32Runtime.told, turned: Ios32Runtime.turns) : nil
    }
    static func hostInsets(_ w: UIWindow) -> (insets: UIEdgeInsets, screen: CGSize)? { (insets, display) }
    static func screenSize(_ w: UIWindow) -> CGSize { display }
    static func devicesRoom(_ w: UIWindow) -> Room? { nil }
    static func staysUpright(_ w: UIWindow) -> Bool { false }
    // The window here is the guest's screen, and the guest turns none.
    static func isSmall(_ w: UIWindow) -> Bool { false }
    static func screenAround(_ w: UIWindow) -> CGSize { w.bounds.size }
    static func sizeOnItsScreen(_ w: UIWindow) -> CGSize { w.bounds.size }
    static func fromTheMiddleOfItsScreen(_ w: UIWindow, turnedWhole: Bool) -> CGPoint { .zero }
//@@CUT@@
}

func r(_ x: CGRect) -> String {
    "\(Int(x.minX.rounded())),\(Int(x.minY.rounded())) \(Int(x.width.rounded()))x\(Int(x.height.rounded()))"
}
/// Whether `a` is inside `b`, to a hundredth of a point.
func inside(_ a: CGRect, _ b: CGRect) -> Bool {
    a.minX >= b.minX - 0.01 && a.minY >= b.minY - 0.01 && a.maxX <= b.maxX + 0.01 && a.maxY <= b.maxY + 0.01
}
/// Whether `a` and `b` share more than an edge, by a hundredth of a point.
func overlaps(_ a: CGRect, _ b: CGRect) -> Bool {
    min(a.maxX, b.maxX) - max(a.minX, b.minX) > 0.01 && min(a.maxY, b.maxY) - max(a.minY, b.minY) > 0.01
}
func insets(_ top: CGFloat, _ left: CGFloat, _ bottom: CGFloat, _ right: CGFloat) -> UIEdgeInsets {
    UIEdgeInsets(top: top, left: left, bottom: bottom, right: right)
}

let w = GuestChromeWindow.shared.window!
// The open Duo's inner display upright is 669x951 (the device type's 2007x2853
// at 3x), with the safe area the user's screenshot of a guest told 320x568
// has: the picture exactly the safe area's height, from 82 to 917. The rest
// of the Duo's insets are assumed: turned, a status bar's 24 and an
// indicator's 20; the cover, 466x678, an island's 62 and an indicator's 34.
// A vertical bar is a trailing inset of its width, which is what iOS 27.1
// adds to the safe area for one (UIViewController.h,
// preferredVerticalBarBehavior). Told nil is told the safe area, as
// "Use the whole screen" tells it.
let cases: [(String, CGSize, UIEdgeInsets, CGSize?, Bool, CGFloat)] = [
    ("the open Duo upright, told 320x568", CGSize(width: 669, height: 951), insets(82, 0, 34, 0),
     CGSize(width: 320, height: 568), false, 0),
    ("the open Duo upright, told the safe area", CGSize(width: 669, height: 951), insets(82, 0, 34, 0),
     nil, false, 0),
    ("the open Duo upright with a vertical bar, told 320x568", CGSize(width: 669, height: 951),
     insets(82, 0, 34, 0), CGSize(width: 320, height: 568), false, 68),
    ("the open Duo turned, told 320x568", CGSize(width: 951, height: 669), insets(24, 0, 20, 0),
     CGSize(width: 320, height: 568), false, 0),
    ("the open Duo turned with a vertical bar, told 320x568", CGSize(width: 951, height: 669),
     insets(24, 0, 20, 0), CGSize(width: 320, height: 568), false, 68),
    ("the open Duo turned, a landscape app told 320x480", CGSize(width: 951, height: 669), insets(24, 0, 20, 0),
     CGSize(width: 320, height: 480), true, 0),
    ("the closed Duo, told the safe area", CGSize(width: 466, height: 678), insets(62, 0, 34, 0), nil, false, 0),
    ("the closed Duo, told 320x568", CGSize(width: 466, height: 678), insets(62, 0, 34, 0),
     CGSize(width: 320, height: 568), false, 0),
    ("a phone upright, told 320x480", CGSize(width: 402, height: 874), insets(62, 0, 34, 0),
     CGSize(width: 320, height: 480), false, 0),
    ("a phone turned, a landscape app told the safe area", CGSize(width: 874, height: 402), insets(0, 62, 21, 62),
     nil, true, 0),
    ("a tablet upright, told 320x480", CGSize(width: 768, height: 1024), insets(20, 0, 0, 0),
     CGSize(width: 320, height: 480), false, 0),
    ("a 9.7-inch iPad, an iPad app", CGSize(width: 768, height: 1024), insets(20, 0, 0, 0),
     CGSize(width: 768, height: 1024), false, 0),
]
for (name, display, e, told, turns, bar) in cases {
    GuestTransition.display = display
    GuestTransition.insets = insets(e.top, e.left, e.bottom, e.right + bar)
    Ios32Runtime.turns = turns
    Ios32Runtime.told = .zero
    Ios32Runtime.told = told ?? GuestTransition.safeAreaSize()!
    let i = GuestTransition.insets
    let safe = CGRect(x: i.left, y: i.top, width: display.width - i.left - i.right,
                      height: display.height - i.top - i.bottom)
    guard let way = GuestTransition.wayOut(w), let picture = GuestTransition.picture(w) else {
        print("\(name) | no answer")
        continue
    }
    let ring = GuestHoldRing.frame(round: way.close)
    let vertical = CGRect(x: display.width - e.right - bar, y: 0, width: bar, height: display.height)
    // What a touch anywhere on the way out reaches: beside the picture, the
    // window over the guest claims the way out's rectangle and a tap asks;
    // over it, nothing is claimed and the hold is watched on the guest's
    // windows, which are where the picture is -- so the whole way out has to
    // be on one side of the picture's edge.
    let answers = !way.over && !overlaps(way.close, picture) ? "a tap, claimed by the window over the guest"
        : way.over && inside(way.close, picture) ? "a hold, watched by the guest's windows under all of it"
        : "part of it answers nothing"
    print("\(name) | picture \(r(picture)) | way out \(r(way.close)) \(way.over ? "over it" : "beside it")"
          + " | with its ring in the safe area \(inside(ring, safe))"
          + (bar > 0 ? ", clear of the vertical bar \(!overlaps(ring, vertical))" : "") + " | \(answers)")
}
"""

_WAY_OUT_PLACE_TABLE = [
    "the open Duo upright, told 320x568 | picture 99,82 470x835 | way out 617,84 40x40 beside it"
    " | with its ring in the safe area true | a tap, claimed by the window over the guest",
    "the open Duo upright, told the safe area | picture 0,82 669x835 | way out 617,84 40x40 over it"
    " | with its ring in the safe area true | a hold, watched by the guest's windows under all of it",
    "the open Duo upright with a vertical bar, told 320x568 | picture 99,82 470x835 | way out 530,84 40x40 over it"
    " | with its ring in the safe area true, clear of the vertical bar true"
    " | a hold, watched by the guest's windows under all of it",
    "the open Duo turned, told 320x568 | picture 299,24 352x625 | way out 911,36 40x40 beside it"
    " | with its ring in the safe area true | a tap, claimed by the window over the guest",
    "the open Duo turned with a vertical bar, told 320x568 | picture 299,24 352x625 | way out 843,36 40x40 beside it"
    " | with its ring in the safe area true, clear of the vertical bar true"
    " | a tap, claimed by the window over the guest",
    "the open Duo turned, a landscape app told 320x480 | picture 7,24 938x625 | way out 904,36 40x40 over it"
    " | with its ring in the safe area true | a hold, watched by the guest's windows under all of it",
    "the closed Duo, told the safe area | picture 0,62 466x582 | way out 414,64 40x40 over it"
    " | with its ring in the safe area true | a hold, watched by the guest's windows under all of it",
    "the closed Duo, told 320x568 | picture 69,62 328x582 | way out 414,64 40x40 beside it"
    " | with its ring in the safe area true | a tap, claimed by the window over the guest",
    "a phone upright, told 320x480 | picture 0,136 402x603 | way out 350,64 40x40 beside it"
    " | with its ring in the safe area true | a tap, claimed by the window over the guest",
    "a phone turned, a landscape app told the safe area | picture 62,0 750x381 | way out 772,12 40x40 over it"
    " | with its ring in the safe area true | a hold, watched by the guest's windows under all of it",
    "a tablet upright, told 320x480 | picture 49,20 669x1004 | way out 723,22 40x40 beside it"
    " | with its ring in the safe area true | a tap, claimed by the window over the guest",
    "a 9.7-inch iPad, an iPad app | picture 8,20 753x1004 | way out 716,22 40x40 over it"
    " | with its ring in the safe area true | a hold, watched by the guest's windows under all of it",
]


@tier("mac")
def check_the_way_out_is_beside_the_picture_or_wholly_on_it() -> None:
    """The way out is pressed by a tap where it is beside the guest's picture and by a hold where it is wholly on it, and its ring stays in the safe area.

    Where the strip would cost the picture its size, the picture is given the
    whole safe area (check_a_way_out_over_the_picture_is_held), and that was
    taken to mean the way out is over the picture: half lit, its rectangle not
    claimed by the window over the guest, and a hold watched on the guest's
    windows. A phone app told 320x568 on the open Duo, upright, is held by the
    display's height -- the inner display is 669x951 -- so the strip is given
    up; but the picture, on the middle of the glass, is 470 points wide, and
    the way out in the top right corner of the safe area is in the 99 points
    of black beside it. Not claimed, and under no guest window, it answered
    neither a tap nor a hold: the user's ✕ that did nothing. Turned, the strip
    down the side costs that picture nothing and is kept; closed, told the
    safe area, the picture is under the way out.

    So the way out is placed, and judged, by where the picture is
    (WayOutPlace): beside it -- in the strip, or in the black a picture
    leaves -- a tap; reaching it, moved off it into the black where the safe
    area has room there, and wholly onto it otherwise, a hold. Never across
    its edge. The placement is cut from ios32/GuestChrome.swift -- the strip,
    the room, the overlap, the fit, the picture, wayOut and WayOutPlace -- and
    run over stand-ins for the scene's measures and the runtime's answers: the
    Duo open upright (the safe area the user's screenshot shows), open with a
    vertical bar, turned, and closed; a phone; a tablet; an iPad app on an
    iPad. On each the way out with its ring is inside the safe area and clear
    of a vertical bar's inset, and every point of it is answered.

    The ring a hold draws is on the way out's own rim (GuestHoldRing.frame),
    where it was five points outside it: turned, the way out is hard against
    the safe area's trailing edge, and the ring went five points into the
    sensor housing's inset; upright, three into the status bar's.
    """
    print("\nthe way out is beside the picture or wholly on it")
    src = read_source("ios32/GuestChrome.swift")
    try:
        side = re.search(r"(?m)^    static let side: CGFloat = \d+$", src).group(0)
        inset = re.search(r"(?m)^    static let inset: CGFloat = \d+$", src).group(0)
        ring = re.search(r"(?m)^    static func frame\(round control: CGRect\) -> CGRect \{[^\n]*\}$", src).group(0)
        place = src[src.index("enum WayOutPlace {"):]
        place = place[:place.index("\n}\n") + 3]
        bands = re.search(r"(?m)^    static let bandAcross: CGFloat = \d+\n    static let bandDown: CGFloat = "
                          r"GuestChromeOverlay\.side$", src).group(0)
        cut = bands + "\n" + "\n".join(_swift_member(src, start) for start in (
            "    static func controlBand(_ w: UIWindow) -> CGRect {",
            "    static func strip(_ w: UIWindow) -> CGRect {",
            "    static func wayOut(_ w: UIWindow) -> (close: CGRect, over: Bool)? {",
            "    static func picture(_ w: UIWindow) -> CGRect? {",
            "    private static func fitted(_ w: UIWindow, have: CGSize? = nil,",
            "    private static func stage(_ w: UIWindow) -> CGRect {",
            "    private static func stage(in room: CGRect, _ w: UIWindow) -> CGRect {",
            "    static func playfield(_ w: UIWindow) -> CGRect? {",
            "    private static func room(_ w: UIWindow) -> CGRect {",
            "    static func controlsOverlap(_ w: UIWindow) -> Bool {",
            "    private static func whole(_ r: CGRect) -> CGRect {",
            "    static func safeAreaSize() -> CGSize? {",
            "    private static func safeArea(_ w: UIWindow) -> CGRect? {"))
    except (ValueError, AttributeError):
        check("the strip, the room, the picture, the way out's place and the ring are where the cut looks for them",
              False, True)
        return
    out = ROOT / "build/tmp/way_out_place_check"
    out.mkdir(parents=True, exist_ok=True)
    (out / "main.swift").write_text(_WAY_OUT_PLACE_DRIVER.replace("//@@SIDE@@", side).replace("//@@INSET@@", inset)
                                    .replace("//@@RING@@", ring).replace("//@@PLACE@@", place)
                                    .replace("//@@CUT@@", cut))
    try:
        r = subprocess.run(["xcrun", "--sdk", "macosx", "swiftc", "-module-cache-path",
                            str(ROOT / "build/swift-module-cache"), str(out / "main.swift"),
                            str(ROOT / "ios32/HostStatusBar.swift"), "-o", str(out / "check")],
                           capture_output=True, text=True, timeout=600)
        ran = (subprocess.run([str(out / "check")], capture_output=True, text=True, timeout=60)
               if r.returncode == 0 else None)
    except subprocess.TimeoutExpired:
        check("the cut builds and runs", "timed out", "")
        return
    check("the cut builds and runs", (r.returncode, r.stderr.strip()[-1500:], ran.returncode if ran else None),
          (0, "", 0))
    if not ran:
        return
    lines = ran.stdout.splitlines()
    check("on the open Duo upright, a phone app's picture leaves the way out in the black beside it, lit and "
          "pressed by a tap; told the safe area, the picture is under it and it is held",
          lines[:2], _WAY_OUT_PLACE_TABLE[:2])
    check("...with a vertical bar's inset, upright, the way out is moved wholly onto the picture, held; turned, it "
          "is in its strip beside the bar; a landscape app filling the width has it wholly on its picture",
          lines[2:6], _WAY_OUT_PLACE_TABLE[2:6])
    check("...on the closed Duo's cover, over a picture told the safe area and beside one told 320x568; on a phone "
          "in its strip and over a landscape app told the safe area; on a tablet moved off the edge of a phone "
          "app's picture into the black; wholly over an iPad app on an iPad. Every way out with its ring in the "
          "safe area, and every point of it answered",
          lines[6:], _WAY_OUT_PLACE_TABLE[6:])
    chrome = _swift_member(src, "    private func placeTheControls(_ w: UIWindow) {")
    hold = src[src.index("final class GuestHoldRing: UIView {"):]
    hold = hold[:hold.index("\n}\n")]
    check("the follower places the way out and judges it from that one answer, says each change in the log, and "
          "the ring is drawn where frame(round:) says",
          ("guard band.width > 0, band.height > 0, let way = GuestTransition.wayOut(w) else {" in chrome,
           "        let nextClose = way.close\n        let nextOverlap = way.over\n" in chrome,
           "GuestTransition.controlsOverlap" in chrome,
           '"ios32: the way out at %@ is over the guest\'s picture (%@): a tap there is the "' in chrome,
           '"ios32: the way out at %@ is beside the guest\'s picture (%@): a tap on it asks"' in chrome,
           "        let r = Self.frame(round: control)\n" in hold,
           "insetBy" in hold),
          (True, True, False, True, True, True, False))


_WAY_OUT_BAR_PLACES = r"""
let w = GuestChromeWindow.shared.window!
// The Duo's displays as the check above has them; beside a vertical bar the
// status bar is in the bar's column and the top inset is the island's or none,
// and the column is the inset on its side -- 94 points closed, the width the
// user's screenshot of a guest on the cover shows, and 68 open and turned,
// which is assumed. Told nil is told the safe area, as "Use the whole screen" tells it.
struct Step {
    let name: String
    let display: CGSize
    let insets: UIEdgeInsets
    let trait: Int
    let rightToLeft: Bool
    let told: CGSize?
    let turns: Bool
}
let closed = CGSize(width: 466, height: 678), upright = CGSize(width: 669, height: 951)
let turned = CGSize(width: 951, height: 669)
let phone = CGSize(width: 320, height: 568)
let steps: [Step] = [
    Step(name: "closed, the bar at the trailing edge", display: closed, insets: insets(0, 0, 34, 94),
         trait: 2, rightToLeft: false, told: phone, turns: false),
    Step(name: "opened upright", display: upright, insets: insets(82, 0, 34, 0),
         trait: 0, rightToLeft: false, told: phone, turns: false),
    Step(name: "opened and turned, the bar at the trailing edge", display: turned, insets: insets(0, 0, 20, 68),
         trait: 2, rightToLeft: false, told: phone, turns: false),
    Step(name: "turned the other way, the bar at the leading edge", display: turned, insets: insets(0, 68, 20, 0),
         trait: 1, rightToLeft: false, told: phone, turns: false),
    Step(name: "...a landscape app", display: turned, insets: insets(0, 68, 20, 0),
         trait: 1, rightToLeft: false, told: phone, turns: true),
    Step(name: "closed again, an app told the safe area", display: closed, insets: insets(0, 0, 34, 94),
         trait: 2, rightToLeft: false, told: nil, turns: false),
    Step(name: "closed, written right to left", display: closed, insets: insets(0, 94, 34, 0),
         trait: 2, rightToLeft: true, told: phone, turns: false),
    Step(name: "closed, the bar preferred and not put up", display: closed, insets: insets(62, 0, 34, 0),
         trait: 2, rightToLeft: false, told: phone, turns: false),
    Step(name: "an edge a later system adds", display: closed, insets: insets(0, 0, 34, 94),
         trait: 3, rightToLeft: false, told: phone, turns: false),
    Step(name: "a phone upright", display: CGSize(width: 402, height: 874), insets: insets(62, 0, 34, 0),
         trait: 0, rightToLeft: false, told: CGSize(width: 320, height: 480), turns: false),
]
for s in steps {
    GuestTransition.display = s.display
    GuestTransition.insets = s.insets
    Ios32Runtime.turns = s.turns
    Ios32Runtime.told = .zero
    Ios32Runtime.told = s.told ?? GuestTransition.safeAreaSize()!
    let column = WayOutInTheBar.column(scene: s.display, left: s.insets.left, right: s.insets.right,
                                       edge: WayOutInTheBar.edge(s.trait), rightToLeft: s.rightToLeft)
    let room = WayOutInTheBar.room(scene: s.display, bar: column)
    guard let picture = GuestTransition.picture(w), let way = GuestTransition.wayOut(w) else {
        print("\(s.name) | no answer")
        continue
    }
    if let c = column {
        // The item, and what is in front of the launcher's window: the
        // guest's picture, and the room the dialogue window and the card are
        // given; the window over the guest claims nothing.
        print("\(s.name) | an item of the bar, in its column \(r(c)) | picture \(r(picture)), clear of the column "
              + "\(!overlaps(picture, c)) | the dialogue window and the card in \(r(room)), clear of it "
              + "\(!overlaps(room, c)) | nothing drawn over the guest")
    } else {
        print("\(s.name) | drawn over the guest at \(r(way.close)) \(way.over ? "over it, held" : "beside it, a tap")"
              + " | picture \(r(picture)) | the dialogue window and the card in \(r(room))")
    }
}
"""

_WAY_OUT_BAR_PLACES_TABLE = [
    "closed, the bar at the trailing edge | an item of the bar, in its column 372,0 94x678"
    " | picture 5,0 363x644, clear of the column true"
    " | the dialogue window and the card in 0,0 372x678, clear of it true | nothing drawn over the guest",
    "opened upright | drawn over the guest at 617,84 40x40 beside it, a tap | picture 99,82 470x835"
    " | the dialogue window and the card in 0,0 669x951",
    "opened and turned, the bar at the trailing edge | an item of the bar, in its column 883,0 68x669"
    " | picture 293,0 366x649, clear of the column true"
    " | the dialogue window and the card in 0,0 883x669, clear of it true | nothing drawn over the guest",
    "turned the other way, the bar at the leading edge | an item of the bar, in its column 0,0 68x669"
    " | picture 293,0 366x649, clear of the column true"
    " | the dialogue window and the card in 68,0 883x669, clear of it true | nothing drawn over the guest",
    "...a landscape app | an item of the bar, in its column 0,0 68x669"
    " | picture 68,86 883x497, clear of the column true"
    " | the dialogue window and the card in 68,0 883x669, clear of it true | nothing drawn over the guest",
    "closed again, an app told the safe area | an item of the bar, in its column 372,0 94x678"
    " | picture 0,0 372x644, clear of the column true"
    " | the dialogue window and the card in 0,0 372x678, clear of it true | nothing drawn over the guest",
    "closed, written right to left | an item of the bar, in its column 0,0 94x678"
    " | picture 99,0 363x644, clear of the column true"
    " | the dialogue window and the card in 94,0 372x678, clear of it true | nothing drawn over the guest",
    "closed, the bar preferred and not put up | drawn over the guest at 414,64 40x40 beside it, a tap"
    " | picture 69,62 328x582 | the dialogue window and the card in 0,0 466x678",
    "an edge a later system adds | drawn over the guest at 320,2 40x40 over it, held"
    " | picture 5,0 363x644 | the dialogue window and the card in 0,0 466x678",
    "a phone upright | drawn over the guest at 350,64 40x40 beside it, a tap | picture 0,136 402x603"
    " | the dialogue window and the card in 0,0 402x874",
]


_WAY_OUT_BAR_HEADER = r"""// Written by tests/checks/launcher.py,
// check_the_way_out_is_an_item_of_the_vertical_bar.
#import <UIKit/UIKit.h>
#import "ios32/host_windows.h"
#import "CrawlTouch.h"

// The bridge's dialogue window, as the cut in dialogue_window.m makes it,
// and the part of the scene the bridge gives it.
@interface Ios32HostWindow : UIWindow
@end
CGRect Ios32DialogueRoom(UIWindowScene* host);
"""

_WAY_OUT_BAR_OBJC = r"""// Written by tests/checks/launcher.py,
// check_the_way_out_is_an_item_of_the_vertical_bar: the dialogue window and
// the part of the scene it is given, cut from
// core/src/bridge/objc_bridge/standins_alerts_popovers.mm.
#import <UIKit/UIKit.h>
#include "ios32/host_windows.h"

//@@DIALOGUE@@
"""

_WAY_OUT_BAR_DRIVER = r"""// Written by tests/checks/launcher.py,
// check_the_way_out_is_an_item_of_the_vertical_bar: the way out's answer to
// whether it is an item of a bar of the launcher's -- a vertical bar's column
// or the band across the top -- what follows from it -- the window over the
// guest's claims, the room the dialogue window is given and the bridge's
// reading of it, the launcher's black, its own items and title, and the item
// -- cut from ios32/GuestChrome.swift and the bridge, over windows standing
// for the launcher's, the guest's and the way out's, through the Duo's
// postures, with real touches (ios32/CrawlTouch.m) sent to the window UIKit
// would give them to. Mac Catalyst puts no vertical bar up and no navigation
// bar beside the status bar, so the bar's column or band is a safe area
// inset the launcher's controller is given, and the item the system would
// put in it is a button there.
import UIKit
import SwiftUI

/// No standalone app, which has no way out of its own to press.
enum Ios32Runtime { static func isStandalone() -> Bool { false } }

func say(_ line: String) { print(line); fflush(stdout) }

final class Log {
    nonisolated(unsafe) static var pressed: [String] = []
}

extension String {
    func localised(_ args: CVarArg...) -> String { String(format: self, arguments: args) }
}

/// The scene the windows are the size of.
let sceneSize = CGSize(width: 466, height: 678)
extension UIWindowScene {
    var windowSize: CGSize { sceneSize }
}

/// What the trait and the safe area say, posture by posture: the window's
/// insets, and where the system put the navigation bar's top.
struct Posture {
    var name: String
    var edge: WayOutInTheBar.Edge?
    var left: CGFloat
    var right: CGFloat
    var top: CGFloat = 0
    var barTop: CGFloat? = 0
    var picture: CGRect
    nonisolated(unsafe) static var now = Posture(name: "", edge: nil, left: 0, right: 0, picture: .zero)
}

enum LaunchIndicatorWindow {
    nonisolated(unsafe) static var kept: CGRect?
    static func keep(in frame: CGRect) { kept = frame }
}

@MainActor enum GuestTransition {
    static func launcherBar() -> (bar: WayOutInTheBar.Bar, rect: CGRect)? {
        let p = Posture.now
        return WayOutInTheBar.bar(scene: sceneSize, top: p.top, left: p.left, right: p.right, edge: p.edge,
                                  rightToLeft: false, barTop: p.barTop)
    }
//@@UNDER@@
}

//@@BAR@@

/// What of GuestControls the cut reads and writes, and the cut itself.
@MainActor final class GuestControls: ObservableObject {
    var close: CGRect = .zero
    var overlapping = false
    var overThePicture = false
    var underTheControl: String?
    @Published var asking = false
    @Published var askingToConvert = false
    @Published private(set) var inTheBar: WayOutInTheBar.Bar?
    private(set) var room: CGRect?
    private var barSaid: String?
//@@RECONSIDER@@
//@@RECONSIDERBAR@@
}

@MainActor final class GuestChromeWindow {
    static let shared = GuestChromeWindow()
    static let barWanted = true
//@@ROOMKEY@@
    var window: UIWindow?
    let controls = GuestControls()
//@@KEEP@@
}

//@@OVERLAY@@

//@@SCREENS@@

extension View {
//@@ITEM@@
}

//@@BACKDROP@@

//@@BARITEM@@

//@@COLUMN@@

/// The launcher's window as LauncherView has it, as far as the way out goes:
/// a stack whose content is white with a red square in it, titled, Edit in its
/// bar as the launcher's own item, the way out's item on it, and the backdrop
/// over the lot.
struct Launcher: View {
    var body: some View {
        ZStack {
            NavigationStack {
                ZStack {
                    Color.white.ignoresSafeArea()
                    Color.red.frame(width: 60, height: 60)
                }
                .launcherTitle("Apps")
                .toolbar {
                    LauncherBarItem(controls: GuestChromeWindow.shared.controls, placement: .navigationBarLeading) {
                        EditButton()
                    }
                }
                .wayOutBarItem(title: "Test")
            }
            GuestBackdrop(controls: GuestChromeWindow.shared.controls, running: true) { _ in .identity }
        }
    }
}

/// The backdrop alone over the same content, with nothing on the content: what
/// it leaves of the column is the content's own white.
struct Backdrop: View {
    var body: some View {
        ZStack {
            Color.white.ignoresSafeArea()
            GuestBackdrop(controls: GuestChromeWindow.shared.controls, running: true) { _ in .identity }
        }
    }
}

/// A view with a control at one place, which says when it is pressed.
final class Pane: UIViewController {
    let what: String
    let control: CGRect
    init(_ what: String, control: CGRect, colour: UIColor) {
        self.what = what
        self.control = control
        super.init(nibName: nil, bundle: nil)
        view.backgroundColor = colour
    }
    required init?(coder: NSCoder) { nil }
    override func viewDidLoad() {
        let b = UIButton(type: .system)
        b.frame = control
        b.addTarget(self, action: #selector(press), for: .touchUpInside)
        view.addSubview(b)
    }
    @objc func press() { Log.pressed.append(what) }
}

/// A screen of the host's, full screen in the dialogue window: the camera,
/// whose switch is at its top right.
final class Camera: UIViewController {
    override func viewDidLoad() {
        view.backgroundColor = .darkGray
        let b = UIButton(type: .system)
        b.frame = CGRect(x: view.bounds.width - 52, y: 12, width: 40, height: 40)
        b.autoresizingMask = [.flexibleLeftMargin]
        b.addTarget(self, action: #selector(press), for: .touchUpInside)
        view.addSubview(b)
    }
    @objc func press() { Log.pressed.append("the camera's switch") }
}

/// The item the system puts in the bar's column, standing in for it: a
/// button in the launcher's window, in the column, over everything there.
final class Item: UIButton {
    @objc func press() { Log.pressed.append("the bar's item") }
}

@main final class AppDelegate: UIResponder, UIApplicationDelegate {
    var window: UIWindow?
    var root: UIWindow!
    var host: UIHostingController<Launcher>!
    var bare: UIWindow!
    var bareHost: UIHostingController<Backdrop>!
    var guest: UIWindow!
    var dialogue: Ios32HostWindow!
    var overlay: GuestOverlayWindow!
    let item = Item(frame: .zero)
    let whole = CGRect(origin: .zero, size: sceneSize)
    /// The way out over the guest, where the follower would put it: over the
    /// top right of the picture, where the game's own button is.
    let close = CGRect(x: 322, y: 8, width: 40, height: 40)

    func application(_ a: UIApplication,
                     didFinishLaunchingWithOptions o: [UIApplication.LaunchOptionsKey: Any]?) -> Bool {
        root = UIWindow(frame: whole)
        root.windowLevel = Ios32LauncherRootWindowLevel()
        host = UIHostingController(rootView: Launcher())
        root.rootViewController = host
        root.isHidden = false
        item.addTarget(item, action: #selector(Item.press), for: .touchUpInside)
        root.addSubview(item)
        bare = UIWindow(frame: whole)
        bare.windowLevel = UIWindow.Level(rawValue: Ios32LauncherRootWindowLevel().rawValue - 1)
        bareHost = UIHostingController(rootView: Backdrop())
        bare.rootViewController = bareHost
        bare.isHidden = false
        guest = UIWindow(frame: whole)
        guest.rootViewController = Pane("the game's button", control: close, colour: .blue)
        guest.makeKeyAndVisible()
        window = guest
        dialogue = Ios32HostWindow(frame: whole)
        dialogue.windowLevel = Ios32DialogueWindowLevel()
        dialogue.backgroundColor = .clear
        let empty = UIViewController()
        empty.view.backgroundColor = .clear
        dialogue.rootViewController = empty
        dialogue.isHidden = false
        overlay = GuestOverlayWindow(frame: whole)
        overlay.windowLevel = Ios32ChromeWindowLevel()
        overlay.backgroundColor = .clear
        overlay.rootViewController = Pane("the way out over the guest", control: close, colour: .clear)
        overlay.isHidden = false
        let chrome = GuestChromeWindow.shared
        chrome.window = overlay
        chrome.controls.close = close
        let w: GuestOverlayWindow = overlay
        let controls = chrome.controls
//@@CLAIMS@@
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { self.run(0) }
        return true
    }

    /// Puts the Duo in `p`: the trait and the safe area the launcher's
    /// window has, the guest's picture, and the item where the system would
    /// put it -- in the column, or at the trailing end of the band; then the
    /// follower's question.
    func turn(_ p: Posture) {
        Posture.now = p
        host.additionalSafeAreaInsets = UIEdgeInsets(top: p.top, left: p.left, bottom: 0, right: p.right)
        bareHost.additionalSafeAreaInsets = host.additionalSafeAreaInsets
        guest.frame = p.picture
        let bar = GuestTransition.launcherBar()
        item.isHidden = bar == nil
        if case let (kind, c)? = bar {
            item.frame = kind == .band ? CGRect(x: c.maxX - 52, y: c.midY - 22, width: 44, height: 44)
                                       : CGRect(x: c.midX - 22, y: 180, width: 44, height: 44)
        }
        GuestChromeWindow.shared.controls.reconsiderTheBar(overlay)
    }

    /// The window UIKit gives a touch at `p`, in the scene, to: the first,
    /// front to back by level, whose frame holds it and whose hit test
    /// answers; and the point in that window.
    func front(_ p: CGPoint) -> (UIWindow, CGPoint)? {
        for w in [overlay!, dialogue!, guest!, root!].sorted(by: { $0.windowLevel > $1.windowLevel })
        where !w.isHidden {
            let q = CGPoint(x: p.x - w.frame.minX, y: p.y - w.frame.minY)
            guard w.bounds.contains(q) else { continue }
            if w.hitTest(q, with: nil) != nil { return (w, q) }
        }
        return nil
    }

    var name: [ObjectIdentifier: String] {
        [ObjectIdentifier(overlay): "the way out's", ObjectIdentifier(dialogue): "the dialogue",
         ObjectIdentifier(guest): "the guest's", ObjectIdentifier(root): "the launcher's"]
    }

    /// A tap at `p`, in the scene; says which window had it and what was
    /// pressed.
    func tap(_ p: CGPoint, then: @escaping (String) -> Void) {
        Log.pressed = []
        guard let (w, q) = front(p) else { return then("no window") }
        guard Ios32CrawlTouch.tap(at: q, in: w, hold: 0.1, done: nil) else {
            return then("no touch: " + Ios32CrawlTouch.missingPieces().joined(separator: ", "))
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            then("\(self.name[ObjectIdentifier(w)] ?? "?") window, pressed "
                 + (Log.pressed.isEmpty ? "nothing" : Log.pressed.joined(separator: ", ")))
        }
    }

    /// Where in the bar the item is: the column's middle, the band's trailing
    /// end, or the scene's right edge's middle where there is neither.
    var columnMiddle: CGPoint {
        guard case let (kind, c)? = GuestTransition.launcherBar() else {
            return CGPoint(x: sceneSize.width - 47, y: 202)
        }
        return kind == .band ? CGPoint(x: c.maxX - 30, y: c.midY) : CGPoint(x: c.midX, y: 202)
    }

    func r(_ x: CGRect?) -> String {
        guard let x else { return "none" }
        if x == whole { return "the whole scene" }
        return "\(Int(x.minX.rounded())),\(Int(x.minY.rounded())) \(Int(x.width.rounded()))x\(Int(x.height.rounded()))"
    }

    /// The colours of the launcher's window, from its own layers: at the
    /// middle of the column, and at the middle of what is beside it, and
    /// whether any of the content's red or white shows anywhere; and of the
    /// backdrop alone over white.
    var drawn: String { "\(colours(root)); the backdrop alone: \(colours(bare))" }

    func colours(_ window: UIWindow) -> String {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let image = UIGraphicsImageRenderer(size: sceneSize, format: format).image { c in
            window.layer.render(in: c.cgContext)
        }
        guard let cg = image.cgImage, let data = cg.dataProvider?.data,
              let bytes = CFDataGetBytePtr(data) else { return "no picture" }
        let row = cg.bytesPerRow, step = cg.bitsPerPixel / 8
        func colour(_ x: Int, _ y: Int) -> String {
            let at = y * row + x * step
            let (r, g, b) = (Int(bytes[at]), Int(bytes[at + 1]), Int(bytes[at + 2]))
            if r < 30 && g < 30 && b < 30 { return "black" }
            if r > 200 && g < 80 && b < 80 { return "red" }
            if r > 220 && g > 220 && b > 220 { return "white" }
            return "other"
        }
        var seen = Set<String>()
        for y in stride(from: 240, to: Int(sceneSize.height), by: 9) {
            for x in stride(from: 1, to: Int(sceneSize.width), by: 9) { seen.insert(colour(x, y)) }
        }
        let m = columnMiddle
        if case let (kind, c)? = GuestTransition.launcherBar(), kind == .band {
            return "the band \(colour(100, Int(c.midY))), beside it \(colour(186, 400)), "
                + "red shown \(seen.contains("red")), white shown \(seen.contains("white"))"
        }
        return "the column \(colour(Int(m.x), 400)), beside it \(colour(186, 400)), "
            + "red shown \(seen.contains("red")), white shown \(seen.contains("white"))"
    }

    /// Whether the launcher's bar shows its title: a label of its saying
    /// Apps, in the window and not hidden, nor any view it is in.
    var titleShown: Bool {
        var shown = false
        func visible(_ v: UIView) -> Bool {
            var at: UIView? = v
            while let u = at {
                if u.isHidden || u.alpha < 0.01 { return false }
                at = u.superview
            }
            return v.window != nil
        }
        func walk(_ v: UIView) {
            if let l = v as? UILabel, l.text == "Apps", visible(l) { shown = true }
            v.subviews.forEach(walk)
        }
        walk(root)
        return shown
    }

    /// The launcher's navigation bar: where the launcher reads its top
    /// (GuestTransition.navigationBarTop), and, as found in the window, its
    /// top, its height, whether a large title is shown in it, and where the
    /// safe area under it starts.
    var navigationBar: (read: CGFloat?, top: CGFloat?, height: CGFloat?, large: Bool, under: CGFloat?) {
        let read = GuestTransition.navigationBarTop(in: root)
        var bar: UINavigationBar?
        func walk(_ v: UIView) {
            if let b = v as? UINavigationBar, bar == nil { bar = b }
            v.subviews.forEach(walk)
        }
        walk(root)
        var large = false
        func title(_ v: UIView) {
            if String(describing: type(of: v)).contains("LargeTitleView"), !v.isHidden, v.alpha > 0.01,
               v.bounds.height > 1 {
                large = true
            }
            v.subviews.forEach(title)
        }
        if let bar { title(bar) }
        func stack(_ c: UIViewController?) -> UINavigationController? {
            guard let c else { return nil }
            if let n = c as? UINavigationController { return n }
            for k in c.children { if let n = stack(k) { return n } }
            return nil
        }
        var under: CGFloat?
        if let v = stack(root.rootViewController)?.topViewController?.viewIfLoaded {
            under = v.convert(CGPoint(x: 0, y: v.safeAreaInsets.top), to: root).y
        }
        let frame = bar.map { $0.convert($0.bounds, to: root) }
        return (read, frame?.minY, frame?.height, large, under)
    }
    /// The bar's height and where the safe area under it starts, when the
    /// Duo was first closed.
    var first: (height: CGFloat?, under: CGFloat?) = (nil, nil)

    /// The bar, said: read where it is, a large title in it, and as it was
    /// when first closed.
    func said(_ b: (read: CGFloat?, top: CGFloat?, height: CGFloat?, large: Bool, under: CGFloat?)) -> String {
        let read = b.read != nil && b.top != nil && abs(b.read! - b.top!) < 0.5
        let tall = b.height != nil && b.height == first.height
        return "read at its top \(read), a large title \(b.large), as tall as when first closed \(tall)"
    }

    /// How many items the launcher's bar has: Edit, and the way out's.
    var items: Int {
        var n = 0
        func walk(_ v: UIView) {
            if String(describing: type(of: v)).contains("BarItemHost") { n += 1 }
            v.subviews.forEach(walk)
        }
        walk(root)
        return n
    }

    var state: String {
        let c = GuestChromeWindow.shared.controls
        let key = overlay.layer.value(forKey: GuestChromeWindow.roomKey) as? NSValue
        let bar: String
        switch c.inTheBar {
        case .column(let edge)?: bar = "\(edge)"
        case .band?: bar = "the band"
        case nil: bar = "no"
        }
        return "in the bar \(bar), claimed \(overlay.claims().map { r($0) })"
            + ", the dialogue window \(r(dialogue.frame)), the bridge would give it "
            + "\(r(Ios32DialogueRoom(dialogue.windowScene!).intersection(whole))), on the overlay \(r(key?.cgRectValue))"
            + ", the card \(r(LaunchIndicatorWindow.kept))"
    }

    let closed = Posture(name: "closed", edge: .trailing, left: 0, right: 94,
                         picture: CGRect(x: 10, y: 0, width: 362, height: 644))
    let open = Posture(name: "open", edge: nil, left: 0, right: 0,
                       picture: CGRect(x: 52, y: 60, width: 362, height: 600))
    let leading = Posture(name: "leading", edge: .leading, left: 94, right: 0,
                          picture: CGRect(x: 104, y: 0, width: 362, height: 644))
    let unput = Posture(name: "unput", edge: .trailing, left: 0, right: 0,
                        picture: CGRect(x: 52, y: 60, width: 362, height: 600))
    /// The open Duo upright: no vertical bar, the safe area from 82 and the
    /// navigation bar from 24, in the status bar's row, as the Duo has them.
    /// Catalyst puts no bar beside the status bar: the hosting controller is
    /// given the inset, the bar it draws is under it with its large title,
    /// and the follower is given the Duo's 24.
    let band = Posture(name: "band", edge: nil, left: 0, right: 0, top: 82, barTop: 24,
                       picture: CGRect(x: 52, y: 82, width: 362, height: 588))

    func run(_ i: Int) {
        let presenter = dialogue.rootViewController!
        let camera = Camera()
        camera.modalPresentationStyle = .fullScreen
        let middle = CGPoint(x: 186, y: 400)
        let steps: [(String, TimeInterval, (@escaping (String) -> Void) -> Void)] = [
            ("closed: the bar at the trailing edge", 0.8, { done in self.turn(self.closed) }),
            ("...the follower's answer", 0, { done in done(self.state) }),
            ("...the launcher's window", 0, { done in
                done("\(self.drawn), items in its bar \(self.items), the title shown \(self.titleShown)")
            }),
            ("...the navigation bar", 0, { done in
                let b = self.navigationBar
                self.first = (b.height, b.under)
                done(self.said(b))
            }),
            ("...a tap in the column", 0, { done in self.tap(self.columnMiddle, then: done) }),
            ("...a tap where the way out over the guest would be", 0, { done in
                self.tap(CGPoint(x: self.close.midX, y: self.close.midY), then: done)
            }),
            ("...the guest's notice, as the app starts", 1, { done in
                self.dialogue.frame = Ios32DialogueRoom(self.dialogue.windowScene!).intersection(self.whole)
                let alert = UIAlertController(title: "Notice", message: "The service has ended.",
                                              preferredStyle: .alert)
                alert.addAction(UIAlertAction(title: "App Store", style: .default))
                presenter.present(alert, animated: true)
            }),
            ("...the follower's answer", 0, { done in done(self.state) }),
            ("...a tap in the column", 0, { done in self.tap(self.columnMiddle, then: done) }),
            ("...a tap on the picture", 0, { done in
                self.tap(middle) { done("\($0), the notice still up \(presenter.presentedViewController != nil)") }
            }),
            ("opened upright, the notice up", 0.8, { done in self.turn(self.open) }),
            ("...the follower's answer", 0, { done in done(self.state) }),
            ("...the launcher's window", 0, { done in
                done("\(self.drawn), items in its bar \(self.items), the title shown \(self.titleShown)")
            }),
            ("...a tap at the way out over the guest", 0, { done in
                self.tap(CGPoint(x: self.close.midX, y: self.close.midY), then: done)
            }),
            ("...a tap at the right edge", 0, { done in self.tap(self.columnMiddle, then: done) }),
            ("closed again, the notice up", 0.8, { done in self.turn(self.closed) }),
            ("...the follower's answer", 0, { done in done(self.state) }),
            ("...a tap in the column", 0, { done in self.tap(self.columnMiddle, then: done) }),
            ("...the notice answered, the camera up full screen", 1.2, { done in
                presenter.dismiss(animated: false) {
                    self.dialogue.frame = Ios32DialogueRoom(self.dialogue.windowScene!).intersection(self.whole)
                    presenter.present(camera, animated: true)
                }
            }),
            ("...a tap in the column", 0, { done in self.tap(self.columnMiddle, then: done) }),
            ("...a tap at the camera's switch", 0, { done in
                self.tap(CGPoint(x: self.dialogue.frame.maxX - 32, y: 32), then: done)
            }),
            ("the bar at the leading edge, the camera up", 0.8, { done in self.turn(self.leading) }),
            ("...the follower's answer", 0, { done in done(self.state) }),
            ("...the launcher's window", 0, { done in
                done("\(self.drawn), items in its bar \(self.items), the title shown \(self.titleShown)")
            }),
            ("...a tap in the column", 0, { done in self.tap(self.columnMiddle, then: done) }),
            ("the bar preferred and not put up", 0.8, { done in self.turn(self.unput) }),
            ("...the follower's answer", 0, { done in done(self.state) }),
            ("...the launcher's window", 0, { done in
                done("\(self.drawn), items in its bar \(self.items), the title shown \(self.titleShown)")
            }),
            ("...the camera over the way out over the guest, a tap there", 0, { done in
                self.tap(CGPoint(x: self.close.midX, y: self.close.midY), then: done)
            }),
            ("opened upright, the navigation bar beside the status bar", 0.8, { done in self.turn(self.band) }),
            ("...the follower's answer", 0, { done in done(self.state) }),
            ("...the launcher's window", 0, { done in
                done("\(self.drawn), items in its bar \(self.items), the title shown \(self.titleShown)")
            }),
            ("...the navigation bar", 0, { done in
                let b = self.navigationBar
                done(self.said(b) + ", drawn under the inset \(b.top != nil && b.top! >= 82 - 0.5)")
            }),
            ("...a tap in the band", 0, { done in self.tap(self.columnMiddle, then: done) }),
            ("...a tap where the way out over the guest would be", 0, { done in
                self.tap(CGPoint(x: self.close.midX, y: self.close.midY), then: done)
            }),
            ("...the camera put away and a guest's notice up", 1.2, { done in
                presenter.dismiss(animated: false) {
                    self.dialogue.frame = Ios32DialogueRoom(self.dialogue.windowScene!).intersection(self.whole)
                    let alert = UIAlertController(title: "Notice", message: "The service has ended.",
                                                  preferredStyle: .alert)
                    alert.addAction(UIAlertAction(title: "App Store", style: .default))
                    presenter.present(alert, animated: true)
                }
            }),
            ("...the follower's answer", 0, { done in done(self.state) }),
            ("...a tap in the band", 0, { done in self.tap(self.columnMiddle, then: done) }),
            ("...a tap on the picture", 0, { done in
                self.tap(middle) { done("\($0), the notice still up \(presenter.presentedViewController != nil)") }
            }),
            ("closed once more", 0.8, { done in self.turn(self.closed) }),
            ("...the follower's answer", 0, { done in done(self.state) }),
            ("...the launcher's window", 0, { done in
                done("\(self.drawn), items in its bar \(self.items), the title shown \(self.titleShown)")
            }),
            ("...the navigation bar", 0, { done in
                let b = self.navigationBar
                done(self.said(b) + ", the safe area under it where it was when first closed "
                     + "\(b.under != nil && b.under == self.first.under)")
            }),
            ("...a tap in the column", 0, { done in self.tap(self.columnMiddle, then: done) }),
            ("the session ends", 0.3, { done in
                GuestChromeWindow.shared.keepOutOfTheBar(nil, over: self.overlay)
            }),
            ("...what is left", 0, { done in
                let key = self.overlay.layer.value(forKey: GuestChromeWindow.roomKey)
                done("the dialogue window \(self.r(self.dialogue.frame)), on the overlay \(key == nil ? "nothing" : "something")"
                     + ", the card \(self.r(LaunchIndicatorWindow.kept))")
            }),
        ]
        guard i < steps.count else { exit(0) }
        let (name, wait, step) = steps[i]
        var said = false
        let next = { (line: String) in
            guard !said else { return }
            said = true
            say("\(name) | \(line)")
            self.run(i + 1)
        }
        step(next)
        if wait > 0 {
            DispatchQueue.main.asyncAfter(deadline: .now() + wait) { next("done") }
        }
    }
}
"""


# local: it reads what a Mac Catalyst app of its own shows and answers on this Mac; on a CI runner, a
# virtual Mac of macOS 27, it read otherwise or nothing.
@tier("local")
def check_the_way_out_is_an_item_of_the_vertical_bar() -> None:
    """Beside iOS 27.1's vertical bar the way out is an item of the launcher's toolbar, in the bar's column, and nothing is over it.

    On the iPhone Duo closed, and open and turned, iOS 27.1 stands the status
    bar on its side in a column at the leading or trailing edge and puts the
    launcher's ＋ there. The way out is then a button of the launcher's own
    toolbar, made as the ＋ is, and the system puts it in that column; the one
    drawn over the guest is not drawn. Which of the two is decided by one
    answer -- the trait UITraitCollection.verticalBarEdge and the column the
    launcher's safe area has on that side -- so there is always exactly one.
    For a touch in the column to reach the item, nothing in front of the
    launcher's window may be over it: the guest's picture is placed in the
    safe area, which the column is outside of; the window over the guest
    claims nothing; and the bridge's dialogue window, whose dimming takes every
    touch while a guest's notice is up, and the launch card are given the rest
    of the scene, not the column. The launcher's black covers everything but
    the column, and under the bar, in the column, the content is black: the
    item is over black, nothing is cut round it, and the list, its title, Edit
    and the tab bar are under the black.

    Two drivers. The first cuts WayOutInTheBar with the placement of the check
    above and runs it on the Mac through the Duo's postures: where the bar
    holds the way out, the column, the picture clear of it and the room the
    dialogue window and the card are given clear of it; elsewhere, the column
    alone asked, the way out over the guest as before (the band across the top
    the open Duo upright has is check_the_way_out_is_an_item_of_the_band_across_the_top's).
    The second runs on Mac Catalyst's UIKit: the follower's answer
    (reconsiderTheBar), the window over the guest's claims, the room put on
    its layer and the dialogue window (keepOutOfTheBar), the bridge's reading
    of it (Ios32DialogueRoom) and its dialogue window, and the launcher's black,
    its own items and title and the item (GuestBackdrop, WayOutBarItem,
    LauncherBarItem, WayOutBarGround) in a hosting controller given the column
    or the band as a safe area inset -- Catalyst puts no vertical bar up and
    no navigation bar beside the status bar, so the item the system would put
    there is a button, and in the band the follower is given the Duo's
    numbers (the safe area from 82, the bar from 24) while the bar Catalyst
    draws is under the inset -- through closed, opened with a guest's notice
    up, closed again with the notice and then the camera up, the bar at the
    leading edge, a bar preferred and not put up, opened upright with the
    navigation bar beside the status bar, the camera put away and a notice up,
    closed once more and the session's end, with real touches
    (ios32/CrawlTouch.m) sent to the window UIKit would give them to. The
    launcher's stack has a large title, as the launcher's have, and where the
    launcher reads its bar's top (GuestTransition.navigationBarTop) is where
    the bar is. In the band the black covers everything below it, the band is
    black under the bar, and the bar shows the item alone: neither Edit nor
    the title's words, the large title kept as tall. Closed again, the title
    is back, the bar as tall and the safe area under it where it was when
    first closed: the title has its shape.
    """
    print("\nthe way out is an item of the vertical bar")
    src = read_source("ios32/GuestChrome.swift")
    view = read_source("ios32/LauncherView.swift")
    bridge = read_source("core/src/bridge/objc_bridge.mm")

    def block(text: str, start: str, end: str) -> str:
        at = text.index(start)
        return text[at:text.index(end, at) + len(end)]

    try:
        side = re.search(r"(?m)^    static let side: CGFloat = \d+$", src).group(0)
        inset = re.search(r"(?m)^    static let inset: CGFloat = \d+$", src).group(0)
        ring = re.search(r"(?m)^    static func frame\(round control: CGRect\) -> CGRect \{[^\n]*\}$", src).group(0)
        place = block(src, "enum WayOutPlace {", "\n}\n")
        bar = block(src, "enum WayOutInTheBar {", "\n}\n")
        bands = re.search(r"(?m)^    static let bandAcross: CGFloat = \d+\n    static let bandDown: CGFloat = "
                          r"GuestChromeOverlay\.side$", src).group(0)
        cut = bands + "\n" + "\n".join(_swift_member(src, start) for start in (
            "    static func controlBand(_ w: UIWindow) -> CGRect {",
            "    static func strip(_ w: UIWindow) -> CGRect {",
            "    static func wayOut(_ w: UIWindow) -> (close: CGRect, over: Bool)? {",
            "    static func picture(_ w: UIWindow) -> CGRect? {",
            "    private static func fitted(_ w: UIWindow, have: CGSize? = nil,",
            "    private static func stage(_ w: UIWindow) -> CGRect {",
            "    private static func stage(in room: CGRect, _ w: UIWindow) -> CGRect {",
            "    static func playfield(_ w: UIWindow) -> CGRect? {",
            "    private static func room(_ w: UIWindow) -> CGRect {",
            "    static func controlsOverlap(_ w: UIWindow) -> Bool {",
            "    private static func whole(_ r: CGRect) -> CGRect {",
            "    static func safeAreaSize() -> CGSize? {",
            "    private static func safeArea(_ w: UIWindow) -> CGRect? {"))
        overlay = block(src, "final class GuestOverlayWindow: UIWindow {", "\n}\n")
        screens = block(src, "@MainActor\nenum WayOutOverHostScreens {", "\n}\n")
        reconsider = _swift_member(src, "    func reconsiderTheHostsScreens(_ w: UIWindow) {")
        reconsider_bar = _swift_member(src, "    func reconsiderTheBar(_ w: UIWindow) {")
        keep = _swift_member(src, "    func keepOutOfTheBar(_ room: CGRect?, over: UIWindow) {")
        room_key = re.search(r"(?m)^    static let roomKey: String = Ios32DialogueRoomKey\(\)$", src).group(0)
        claims = block(src, "        w.claims = { [weak w, controls] in", "\n        }\n")
        item = _swift_member(src, "    func wayOutBarItem(title: String?) -> some View {")
        backdrop = block(src, "struct GuestBackdrop: View {", "\n}\n")
        bar_item = block(src, "struct WayOutBarItem: ViewModifier {", "\n}\n")
        bar_item += "\n" + block(src, "extension View {\n    /// The title of one of the launcher's stacks", "\n}\n")
        bar_item += "\n" + block(src, "struct LauncherTitle: ViewModifier {", "\n}\n")
        bar_item += "\n" + block(src, "struct LauncherBarItem<Content: View>: ToolbarContent {", "\n}\n")
        column = block(src, "private struct WayOutBarGround: View {", "\n}\n")
        under = "\n".join(_swift_member(src, start) for start in (
            "    static func navigationBarTop(in root: UIWindow) -> CGFloat? {",
            "    private static func stackOnTheScreen(_ c: UIViewController?, in root: UIWindow) "
            "-> UINavigationController? {"))
        dialogue = block(bridge, "@interface Ios32HostWindow : UIWindow {", "\n@end\n")
        dialogue += block(bridge, "@implementation Ios32HostWindow\n", "\n@end\n")
        dialogue += block(bridge, "static CGRect Ios32DialogueRoom(UIWindowScene* host) {", "\n}\n").replace(
            "static CGRect Ios32DialogueRoom(", "CGRect Ios32DialogueRoom(")
    except (ValueError, AttributeError):
        check("what the drivers cut is where they look for it", False, True)
        return

    # The first driver: the placement and WayOutInTheBar, on the Mac.
    prefix = _WAY_OUT_PLACE_DRIVER[:_WAY_OUT_PLACE_DRIVER.index("let w = GuestChromeWindow.shared.window!")]
    out = ROOT / "build/tmp/way_out_bar_check"
    out.mkdir(parents=True, exist_ok=True)
    (out / "main.swift").write_text(
        prefix.replace("//@@SIDE@@", side).replace("//@@INSET@@", inset).replace("//@@RING@@", ring)
        .replace("//@@PLACE@@", place + "\n" + bar).replace("//@@CUT@@", cut) + _WAY_OUT_BAR_PLACES)
    try:
        built = subprocess.run(["xcrun", "--sdk", "macosx", "swiftc", "-module-cache-path",
                                str(ROOT / "build/swift-module-cache"), str(out / "main.swift"),
                                str(ROOT / "ios32/HostStatusBar.swift"), "-o", str(out / "check")],
                               capture_output=True, text=True, timeout=600)
        ran = (subprocess.run([str(out / "check")], capture_output=True, text=True, timeout=60)
               if built.returncode == 0 else None)
    except subprocess.TimeoutExpired:
        check("the placement's cut builds and runs", "timed out", "")
        ran = None
    else:
        check("the placement's cut builds and runs",
              (built.returncode, built.stderr.strip()[-1500:], ran.returncode if ran else None), (0, "", 0))
    if ran:
        lines = ran.stdout.splitlines()
        check("closed, the way out is an item of the bar in its column at the trailing edge, the picture and the "
              "room the dialogue window and the card are given clear of it; opened upright, with no column, drawn "
              "over the guest beside the picture as far as the column goes; opened and turned, in the column at the "
              "trailing edge and then at the leading "
              "edge, with a phone app and a landscape app", lines[:5], _WAY_OUT_BAR_PLACES_TABLE[:5])
        check("...closed again with an app told the safe area, and written right to left, the column on the left; "
              "a bar the trait prefers with no column in the safe area, an edge a later system adds and a phone "
              "with none have the way out drawn over the guest, and the dialogue window and the card the whole "
              "scene", lines[5:], _WAY_OUT_BAR_PLACES_TABLE[5:])

    # The second driver: the windows, the touches and the launcher's black, on Mac Catalyst.
    swift = (_WAY_OUT_BAR_DRIVER.replace("//@@BAR@@", bar).replace("//@@RECONSIDER@@", reconsider)
             .replace("//@@RECONSIDERBAR@@", reconsider_bar).replace("//@@ROOMKEY@@", room_key)
             .replace("//@@KEEP@@", keep).replace("//@@OVERLAY@@", overlay).replace("//@@SCREENS@@", screens)
             .replace("//@@ITEM@@", item).replace("//@@BACKDROP@@", backdrop).replace("//@@BARITEM@@", bar_item)
             .replace("//@@COLUMN@@", column.replace("private struct WayOutBarGround", "struct WayOutBarGround"))
             .replace("//@@UNDER@@", under).replace("//@@CLAIMS@@", claims))
    why, runs = _run_catalyst_driver_with_objc(
        "WayOutBarProbe", swift, _WAY_OUT_BAR_HEADER,
        {"dialogue_window.m": _WAY_OUT_BAR_OBJC.replace("//@@DIALOGUE@@", dialogue),
         "CrawlTouch.m": read_source("ios32/CrawlTouch.m")},
        [[]])
    if why.startswith("there is no window server"):
        print(f"  \033[33mskip\033[0m {why}")
    else:
        check("the windows' driver builds and runs", (why, len(runs)), ("", 1))
    if len(runs) == 1:
        said = [line for line in runs[0] if not line.endswith(" | done")]
        column = ("the dialogue window 0,0 372x678, the bridge would give it 0,0 372x678, on the overlay 0,0 372x678, "
                  "the card 0,0 372x678")
        band = ("the dialogue window 0,82 466x596, the bridge would give it 0,82 466x596, on the overlay 0,82 466x596, "
                "the card 0,82 466x596")
        whole = ("the dialogue window the whole scene, the bridge would give it the whole scene, on the overlay none, "
                 "the card the whole scene")
        beside = ("the column black, beside it black, red shown false, white shown false; the backdrop alone: the "
                  "column white, beside it black, red shown false, white shown true, items in its bar 2, the title "
                  "shown true")
        over = ("the column black, beside it black, red shown false, white shown false; the backdrop alone: the "
                "column black, beside it black, red shown false, white shown false, items in its bar 1, the title "
                "shown true")
        want = [
            "...the follower's answer | in the bar trailing, claimed [], " + column,
            "...the launcher's window | " + beside,
            "...the navigation bar | read at its top true, a large title true, as tall as when first closed true",
            "...a tap in the column | the launcher's window, pressed the bar's item",
            "...a tap where the way out over the guest would be | the guest's window, pressed the game's button",
            "...the follower's answer | in the bar trailing, claimed [], " + column,
            "...a tap in the column | the launcher's window, pressed the bar's item",
            "...a tap on the picture | the dialogue window, pressed nothing, the notice still up true",
            "...the follower's answer | in the bar no, claimed [\"322,8 40x40\"], " + whole,
            "...the launcher's window | " + over,
            "...a tap at the way out over the guest | the way out's window, pressed the way out over the guest",
            "...a tap at the right edge | the dialogue window, pressed nothing",
            "...the follower's answer | in the bar trailing, claimed [], " + column,
            "...a tap in the column | the launcher's window, pressed the bar's item",
            "...a tap in the column | the launcher's window, pressed the bar's item",
            "...a tap at the camera's switch | the dialogue window, pressed the camera's switch",
            "...the follower's answer | in the bar leading, claimed [], " + column.replace("0,0 372x678", "94,0 372x678"),
            "...the launcher's window | " + beside,
            "...a tap in the column | the launcher's window, pressed the bar's item",
            "...the follower's answer | in the bar no, claimed [], " + whole,
            "...the launcher's window | " + over,
            "...the camera over the way out over the guest, a tap there | the dialogue window, pressed nothing",
            "...the follower's answer | in the bar the band, claimed [], " + band,
            "...the launcher's window | the band black, beside it black, red shown false, white shown false; the "
            "backdrop alone: the band white, beside it black, red shown false, white shown false, items in its bar 1, "
            "the title shown false",
            "...the navigation bar | read at its top true, a large title true, as tall as when first closed true, "
            "drawn under the inset true",
            "...a tap in the band | the launcher's window, pressed the bar's item",
            "...a tap where the way out over the guest would be | the launcher's window, pressed nothing",
            "...the follower's answer | in the bar the band, claimed [], " + band,
            "...a tap in the band | the launcher's window, pressed the bar's item",
            "...a tap on the picture | the dialogue window, pressed nothing, the notice still up true",
            "...the follower's answer | in the bar trailing, claimed [], " + column,
            "...the launcher's window | " + beside,
            "...the navigation bar | read at its top true, a large title true, as tall as when first closed true, "
            "the safe area under it where it was when first closed true",
            "...a tap in the column | the launcher's window, pressed the bar's item",
            "...what is left | the dialogue window the whole scene, on the overlay nothing, the card the whole scene",
        ]
        rows = [
            ("closed, the bar at the trailing edge: the way out is the bar's, the window over the guest claims "
             "nothing, and the dialogue window and the card are given the scene less the column, on the overlay's "
             "layer where the bridge reads it; the launcher's black covers everything but the column, which is "
             "black under the bar, the backdrop alone leaving it to the content, and the bar has the item beside "
             "Edit and its title, a large one; the bar's top is read where it is; a tap in the column is the "
             "item's and one where the way out over the guest would be is the game's", slice(0, 5)),
            ("...a guest's notice as the app starts, in the dialogue window the bridge fits to that room: a tap in "
             "the column is still the item's, and one on the picture the notice's dimming's", slice(5, 8)),
            ("opened upright with the notice up and no band: the way out is drawn over the guest and claimed, the "
             "dialogue window and the card have the whole scene again, the black covers all of it and the bar has "
             "Edit alone; a tap at the way out is the way out's, and one at the edge the notice's", slice(8, 12)),
            ("closed again with the notice up, and then the camera full screen: the column's taps are the item's "
             "and the camera's switch beside it is the camera's", slice(12, 16)),
            ("the bar at the leading edge: the column on the left, the rest of the scene beside it", slice(16, 19)),
            ("a bar the trait prefers and the system has not put up: the way out over the guest, the camera over "
             "it, the whole scene for the dialogue window, the bar with Edit alone", slice(19, 22)),
            ("opened upright with the navigation bar beside the status bar, from 24 above the safe area's 82 (the "
             "follower is given the Duo's numbers; Catalyst draws the bar under the inset, with its large title): "
             "the way out is the band's, the window over the guest claims nothing, the dialogue window and the card "
             "are given the scene below the band; the black covers everything below it, the band is black under "
             "the bar, the backdrop alone leaving it to the content, and the bar has the item and neither Edit nor "
             "the title's words, its large title kept as tall; a tap in the band is the item's, and where the way "
             "out over the guest would be nothing is", slice(22, 27)),
            ("...the camera put away and a guest's notice up, in the dialogue window below the band: a tap in the "
             "band is still the item's, and one on the picture the notice's dimming's", slice(27, 30)),
            ("closed once more: the column again, Edit and the title back, the bar as tall and the safe area under "
             "it where it was when first closed -- the title has its shape -- and the column's tap the item's",
             slice(30, 34)),
            ("the session's end gives the dialogue window and the card the whole scene and takes the room off the "
             "overlay", slice(34, 35)),
        ]
        for name, part in rows:
            check(name, said[part], want[part])

    # What runs only in the app, read as text.
    overlay_view = block(src, "private struct GuestChromeOverlay: View {", "\n}\n")
    place_member = _swift_member(src, "    private func place(_ w: UIWindow) {")
    show = _swift_member(src, "    func show(named title: String, onStop: @escaping () -> Void,")
    changed = _swift_member(src, "    func dialogueWindowChanged() {")
    hide = _swift_member(src, "    func hide() {")
    launcher_bar = _swift_member(src, "    static func launcherBar() -> (bar: WayOutInTheBar.Bar, rect: CGRect)? {")
    watch = _swift_member(src, "    private func watchTheBar() {")
    card = _swift_member(src, "    static func show(title: String, for app: Ios32AppEntry? = nil,")
    band = _swift_member(src, "    private static func statusBarBand(_ scene: UIWindowScene) -> CGFloat {")
    presenter = block(bridge, "static UIViewController* Ios32HostPresenter(void) {", "\n}\n")
    apps = view[view.index("            .launcherTitle(\"Apps\")"):]
    apps = apps[:apps.index("        .toolbar(model.running != nil ? .hidden : .visible, for: .tabBar)")]
    settings = view[view.index("            .launcherTitle(\"Settings\")"):]
    settings = settings[:settings.index("        .toolbar(model.running != nil ? .hidden : .visible, for: .tabBar)")]
    check("the way out over the guest is not drawn, not pressed and not read out while the way out is the bar's, "
          "the one answer the item, the black and the claims are made from",
          (".opacity(controls.inTheBar != nil ? 0 : controls.overlapping && !controls.holding ? 0.5 : 1)"
           in overlay_view,
           ".allowsHitTesting(controls.inTheBar == nil)" in overlay_view,
           ".accessibilityHidden(controls.inTheBar != nil)" in overlay_view,
           "                if controls.inTheBar != nil {\n                    ToolbarItem(placement: "
           ".navigationBarTrailing) {" in bar_item,
           'Label("Stop", systemImage: "xmark")' in bar_item,
           "            if controls.inTheBar != nil { return [] }\n" in claims,
           ".ignoresSafeArea(.all, edges: Self.edges(controls.inTheBar))" in backdrop),
          (True, True, True, True, True, True, True))
    check("the launcher's black is the backdrop, and both tabs' stacks have the item, before the edit mode, with "
          "the titles as they were",
          ("GuestBackdrop(controls: GuestChromeWindow.shared.controls, running: model.running != nil) {\n"
           "                backdrop(model.openedFrom, in: $0)\n            }" in view,
           _in_order(apps, ".wayOutBarItem(title: model.running?.title)",
                     ".environment(\\.editMode, editModeWithoutAnimation)"),
           ".wayOutBarItem(title: model.running?.title)" in settings,
           "navigationBarTitleDisplayMode" in view, ".principal" in view),
          (True, True, True, False, False))
    check("the follower asks first at every tick, the overlay hears the launcher's window's traits from when it "
          "goes up and the dialogue window's word asks too, and the end of the session gives the whole scene back",
          (_in_order(place_member, "        HostFollow.tick()\n", "        reconsiderTheBar(w)\n",
                     "        let resized = watchTheScreen(w)\n"),
           _in_order(show, "        controls.follow(w)\n", "        window = w\n", "        watchTheBar()\n"),
           "registerForTraitChanges(UITraitCollection.systemTraitsAffectingVerticalBarEdge)" in watch,
           "chrome.controls.reconsiderTheBar(w)" in watch,
           _in_order(changed, "        controls.reconsiderTheBar(w)\n",
                     "        guard WayOutOverHostScreens.wanted else { return }\n"),
           _in_order(hide, "        if let w = window { keepOutOfTheBar(nil, over: w) }\n",
                     "        unwatchTheBar()\n", "        controls.stop()\n")),
          (True, True, True, True, True, True))
    check("the trait and the safe area are read of the launcher's window, the launch card is put in the room as "
          "it comes up, the bridge fits its dialogue window to the room, and a status bar on its side is no band "
          "across the top",
          ("WayOutInTheBar.edge(root.traitCollection.verticalBarEdge.rawValue)" in launcher_bar,
           "        let safe = root.safeAreaInsets\n" in launcher_bar
           and "scene: root.bounds.size, top: safe.top, left: safe.left, right: safe.right," in launcher_bar,
           "guard GuestChromeWindow.barWanted, #available(iOS 27.1, *), let root = launcherRoot() else { return nil }"
           in launcher_bar,
           "if let room = GuestChromeWindow.shared.controls.room { keep(in: room) }" in card,
           "    over.frame = Ios32DialogueRoom(host);\n" in presenter,
           "over.frame = host.coordinateSpace.bounds;" in presenter,
           "let now = frame.width >= frame.height ? frame.height : 0" in band),
          (True, True, True, True, True, False, True))
    check("the log says each answer, the switch and the lines are in the debugging notes, the rule in the UIKit "
          "notes",
          ('"the way out is an item of the launcher\'s vertical bar, in its column at "' in reconsider_bar,
           '"the way out is drawn over the guest: there is no vertical bar\'s column beside the launcher, "'
           in reconsider_bar,
           "static let barWanted = ProcessInfo.processInfo.environment[\"IOS32_WAY_OUT_IN_THE_BAR\"] != \"0\""
           in src,
           "`IOS32_WAY_OUT_IN_THE_BAR=0`" in read_source("docs/debugging.md"),
           "## The way out in the launcher's vertical bar or across the top\n" in read_source("docs/uikit.md")),
          (True, True, True, True, True))


_WAY_OUT_BAND_PLACES = r"""
let w = GuestChromeWindow.shared.window!
// The displays, the safe areas and where the system put the navigation bar.
// The open Duo upright as the caller read it on the user's simulator (iOS
// 27.3, a scene of 669x951): the safe area from 82, the launcher's navigation
// bar from 24 -- its row of items 24 to 82, beside the status bar, its large
// title 82 to 134.67, so 110.67 tall, and what is under it from 134.67; an
// inline title would leave the bar 24 to 82 and what is under it from 82.
// The Duo turned and closed with a vertical bar's column as the check above
// has them; a phone of 393x852 whose safe area and navigation bar both start
// at 59, under the status bar; the phone turned, with no status bar, both at
// 0; a tablet of 820x1180, both at 24. `barTop` is where the bar starts, in
// the window; nil where there is no bar to ask, as hidden. `under` is where
// what is under the bar has its safe area start, which the answer does not
// ask and which is printed for the large title's sake.
struct Step {
    let name: String
    let display: CGSize
    let insets: UIEdgeInsets
    let trait: Int
    let barTop: CGFloat?
    let under: CGFloat?
    let told: CGSize?
    let turns: Bool
}
let upright = CGSize(width: 669, height: 951), turned = CGSize(width: 951, height: 669)
let closed = CGSize(width: 466, height: 678)
let app = CGSize(width: 320, height: 568), older = CGSize(width: 320, height: 480)
let phone = CGSize(width: 393, height: 852), phoneTurned = CGSize(width: 852, height: 393)
let open = insets(82, 0, 34, 0)
let steps: [Step] = [
    Step(name: "the open Duo upright, a large title", display: upright, insets: open, trait: 0, barTop: 24,
         under: 134.67, told: app, turns: false),
    Step(name: "...an inline title", display: upright, insets: open, trait: 0, barTop: 24, under: 82, told: app,
         turns: false),
    Step(name: "...an app told the safe area", display: upright, insets: open, trait: 0, barTop: 24, under: 134.67,
         told: nil, turns: false),
    Step(name: "...a landscape app", display: upright, insets: open, trait: 0, barTop: 24, under: 134.67,
         told: older, turns: true),
    Step(name: "...the bar a third of a point lower", display: upright, insets: open, trait: 0, barTop: 24.33,
         under: 135, told: app, turns: false),
    Step(name: "...a navigation bar under the status bar", display: upright, insets: open, trait: 0, barTop: 82,
         under: 192.67, told: app, turns: false),
    Step(name: "...the navigation bar hidden", display: upright, insets: open, trait: 0, barTop: nil, under: nil,
         told: app, turns: false),
    Step(name: "the open Duo turned, the bar at the trailing edge", display: turned, insets: insets(0, 0, 20, 68),
         trait: 2, barTop: 0, under: 50, told: app, turns: false),
    Step(name: "the closed Duo, the bar at the trailing edge", display: closed, insets: insets(0, 0, 34, 94),
         trait: 2, barTop: 0, under: 50, told: app, turns: false),
    Step(name: "the closed Duo, the bar preferred and not put up", display: closed, insets: insets(62, 0, 34, 0),
         trait: 2, barTop: 62, under: 116, told: app, turns: false),
    Step(name: "a phone upright, a large title", display: phone, insets: insets(59, 0, 34, 0), trait: 0, barTop: 59,
         under: 155, told: older, turns: false),
    Step(name: "...an inline title", display: phone, insets: insets(59, 0, 34, 0), trait: 0, barTop: 59, under: 113,
         told: older, turns: false),
    Step(name: "...the bar a third of a point higher", display: phone, insets: insets(59, 0, 34, 0), trait: 0,
         barTop: 58.67, under: 112.67, told: older, turns: false),
    Step(name: "a phone turned, a landscape app", display: phoneTurned, insets: insets(0, 59, 21, 59), trait: 0,
         barTop: 0, under: 32, told: older, turns: true),
    Step(name: "a tablet upright", display: CGSize(width: 820, height: 1180), insets: insets(24, 0, 20, 0), trait: 0,
         barTop: 24, under: 74, told: CGSize(width: 768, height: 1024), turns: false),
]
func at(_ y: CGFloat?) -> String { y.map { "\(($0 * 100).rounded() / 100)" } ?? "none" }
for s in steps {
    GuestTransition.display = s.display
    GuestTransition.insets = s.insets
    Ios32Runtime.turns = s.turns
    Ios32Runtime.told = .zero
    Ios32Runtime.told = s.told ?? GuestTransition.safeAreaSize()!
    let found = WayOutInTheBar.bar(scene: s.display, top: s.insets.top, left: s.insets.left, right: s.insets.right,
                                   edge: WayOutInTheBar.edge(s.trait), rightToLeft: false, barTop: s.barTop)
    let room = WayOutInTheBar.room(scene: s.display, bar: found?.rect)
    guard let picture = GuestTransition.picture(w), let way = GuestTransition.wayOut(w) else {
        print("\(s.name) | no answer")
        continue
    }
    let given = "the bar from \(at(s.barTop)), the safe area from \(at(s.insets.top)), under the bar from \(at(s.under))"
    switch found {
    case let (.band, b)?:
        print("\(s.name) | \(given) | an item of the navigation bar, in its band \(r(b)) | picture \(r(picture)), "
              + "clear of the band \(!overlaps(picture, b)) | the dialogue window and the card in \(r(room)), clear "
              + "of it \(!overlaps(room, b)) | nothing drawn over the guest")
    case let (.column(edge), c)?:
        print("\(s.name) | an item of the vertical bar, in its column \(r(c)) at the \(edge) edge | picture "
              + "\(r(picture)), clear of the column \(!overlaps(picture, c)) | the dialogue window and the card in "
              + "\(r(room)), clear of it \(!overlaps(room, c)) | nothing drawn over the guest")
    case nil:
        print("\(s.name) | \(given) | drawn over the guest at \(r(way.close)) "
              + "\(way.over ? "over it, held" : "beside it, a tap") | picture \(r(picture)) | the dialogue window and "
              + "the card in \(r(room))")
    }
}
"""

_WAY_OUT_BAND_TABLE = [
    "the open Duo upright, a large title"
    " | the bar from 24.0, the safe area from 82.0, under the bar from 134.67"
    " | an item of the navigation bar, in its band 0,0 669x82"
    " | picture 99,82 470x835, clear of the band true"
    " | the dialogue window and the card in 0,82 669x869, clear of it true | nothing drawn over the guest",
    "...an inline title | the bar from 24.0, the safe area from 82.0, under the bar from 82.0"
    " | an item of the navigation bar, in its band 0,0 669x82"
    " | picture 99,82 470x835, clear of the band true"
    " | the dialogue window and the card in 0,82 669x869, clear of it true | nothing drawn over the guest",
    "...an app told the safe area | the bar from 24.0, the safe area from 82.0, under the bar from 134.67"
    " | an item of the navigation bar, in its band 0,0 669x82"
    " | picture 0,82 669x835, clear of the band true"
    " | the dialogue window and the card in 0,82 669x869, clear of it true | nothing drawn over the guest",
    "...a landscape app | the bar from 24.0, the safe area from 82.0, under the bar from 134.67"
    " | an item of the navigation bar, in its band 0,0 669x82"
    " | picture 0,253 669x446, clear of the band true"
    " | the dialogue window and the card in 0,82 669x869, clear of it true | nothing drawn over the guest",
    "...the bar a third of a point lower"
    " | the bar from 24.33, the safe area from 82.0, under the bar from 135.0"
    " | an item of the navigation bar, in its band 0,0 669x82"
    " | picture 99,82 470x835, clear of the band true"
    " | the dialogue window and the card in 0,82 669x869, clear of it true | nothing drawn over the guest",
    "...a navigation bar under the status bar"
    " | the bar from 82.0, the safe area from 82.0, under the bar from 192.67"
    " | drawn over the guest at 617,84 40x40 beside it, a tap | picture 99,82 470x835"
    " | the dialogue window and the card in 0,0 669x951",
    "...the navigation bar hidden | the bar from none, the safe area from 82.0, under the bar from none"
    " | drawn over the guest at 617,84 40x40 beside it, a tap | picture 99,82 470x835"
    " | the dialogue window and the card in 0,0 669x951",
    "the open Duo turned, the bar at the trailing edge"
    " | an item of the vertical bar, in its column 883,0 68x669 at the trailing edge"
    " | picture 293,0 366x649, clear of the column true"
    " | the dialogue window and the card in 0,0 883x669, clear of it true | nothing drawn over the guest",
    "the closed Duo, the bar at the trailing edge"
    " | an item of the vertical bar, in its column 372,0 94x678 at the trailing edge"
    " | picture 5,0 363x644, clear of the column true"
    " | the dialogue window and the card in 0,0 372x678, clear of it true | nothing drawn over the guest",
    "the closed Duo, the bar preferred and not put up"
    " | the bar from 62.0, the safe area from 62.0, under the bar from 116.0"
    " | drawn over the guest at 414,64 40x40 beside it, a tap | picture 69,62 328x582"
    " | the dialogue window and the card in 0,0 466x678",
    "a phone upright, a large title"
    " | the bar from 59.0, the safe area from 59.0, under the bar from 155.0"
    " | drawn over the guest at 341,61 40x40 beside it, a tap | picture 0,131 393x590"
    " | the dialogue window and the card in 0,0 393x852",
    "...an inline title | the bar from 59.0, the safe area from 59.0, under the bar from 113.0"
    " | drawn over the guest at 341,61 40x40 beside it, a tap | picture 0,131 393x590"
    " | the dialogue window and the card in 0,0 393x852",
    "...the bar a third of a point higher"
    " | the bar from 58.67, the safe area from 59.0, under the bar from 112.67"
    " | drawn over the guest at 341,61 40x40 beside it, a tap | picture 0,131 393x590"
    " | the dialogue window and the card in 0,0 393x852",
    "a phone turned, a landscape app | the bar from 0.0, the safe area from 0.0, under the bar from 32.0"
    " | drawn over the guest at 753,12 40x40 beside it, a tap | picture 147,0 558x372"
    " | the dialogue window and the card in 0,0 852x393",
    "a tablet upright | the bar from 24.0, the safe area from 24.0, under the bar from 74.0"
    " | drawn over the guest at 768,43 40x40 over it, held | picture 0,43 820x1093"
    " | the dialogue window and the card in 0,0 820x1180",
]


@tier("mac")
def check_the_way_out_is_an_item_of_the_band_across_the_top() -> None:
    """Where the launcher's navigation bar takes none of the picture's room, the way out is an item of it, in the band across the top beside the status bar.

    On the iPhone Duo open and upright, iOS 27 puts the launcher's navigation
    bar -- Edit on the left, the title in the middle, the ＋ on the right -- in
    the row the status bar is in, above the safe area: on the user's
    simulator (iOS 27.3, a scene of 669x951) the bar starts at 24, its row of
    items is 24 to 82, the safe area starts at 82, and the launcher's large
    title is 82 to 134.67. A navigation bar there costs the guest's picture
    nothing, as a vertical bar's column does not, and the way out is an item
    of it, the item the column has (WayOutBarItem), where the system puts it:
    at the trailing end of the band. On a phone the bar is under the status
    bar and starts where the safe area does (59), and putting the way out
    there would cost the picture the bar; there, on a tablet (24), turned (0),
    with the bar hidden and before iOS 27.1 the way out is drawn over the
    guest as before.

    So the answer is where the bar starts against the window's safe area, in
    the window's coordinates (WayOutInTheBar.band,
    GuestTransition.navigationBarTop), after the column, which comes first:
    above it by more than half a point, the band. Never the safe area under
    the bar, which the first form of this compared with the window's: the
    launcher's titles are large, the large title is below the row of items
    inside the safe area, and what is under the bar starts at 134.67 on the
    open Duo -- so the band was never found there, and the way out was drawn
    over the guest (the caller saw it on the Duo). Nothing else of the bar or
    its items is measured. The driver cuts WayOutInTheBar with the placement
    of the checks above and runs WayOutInTheBar.bar through the postures: the
    open Duo upright with a large and an inline title, an app told the safe
    area, a landscape app, the bar a third of a point lower (the band); a bar
    under the status bar and one hidden (the way out over the guest); turned
    and closed with a vertical bar (the column); closed with the bar
    preferred and not put up, a phone upright with a large and an inline
    title and the bar a third of a point higher than the safe area, a phone
    turned, a tablet (the way out over the guest). Where the band holds the
    way out, the picture is clear of it and the dialogue window and the
    launch card are given the scene below it.

    The rest is read as text: the follower reads the window's top inset and
    where its navigation bar starts after the switch and iOS 27.1, and
    nothing else of the bar -- not its height, not the safe area under it;
    Edit and the ＋ are LauncherBarItems, which the band does not offer, and
    the stacks' titles are LauncherTitles, empty for the band alone; the
    black stops at the band, which is black under the bar; the log says the
    band; the notes say it. The windows, the touches, the black in the band
    and the bar's top as the launcher reads it under a large title are
    check_the_way_out_is_an_item_of_the_vertical_bar's Catalyst driver's.
    """
    print("\nthe way out is an item of the band across the top")
    src = read_source("ios32/GuestChrome.swift")
    view = read_source("ios32/LauncherView.swift")

    def block(text: str, start: str, end: str) -> str:
        at = text.index(start)
        return text[at:text.index(end, at) + len(end)]

    try:
        side = re.search(r"(?m)^    static let side: CGFloat = \d+$", src).group(0)
        inset = re.search(r"(?m)^    static let inset: CGFloat = \d+$", src).group(0)
        ring = re.search(r"(?m)^    static func frame\(round control: CGRect\) -> CGRect \{[^\n]*\}$", src).group(0)
        place = block(src, "enum WayOutPlace {", "\n}\n")
        bar = block(src, "enum WayOutInTheBar {", "\n}\n")
        bands = re.search(r"(?m)^    static let bandAcross: CGFloat = \d+\n    static let bandDown: CGFloat = "
                          r"GuestChromeOverlay\.side$", src).group(0)
        cut = bands + "\n" + "\n".join(_swift_member(src, start) for start in (
            "    static func controlBand(_ w: UIWindow) -> CGRect {",
            "    static func strip(_ w: UIWindow) -> CGRect {",
            "    static func wayOut(_ w: UIWindow) -> (close: CGRect, over: Bool)? {",
            "    static func picture(_ w: UIWindow) -> CGRect? {",
            "    private static func fitted(_ w: UIWindow, have: CGSize? = nil,",
            "    private static func stage(_ w: UIWindow) -> CGRect {",
            "    private static func stage(in room: CGRect, _ w: UIWindow) -> CGRect {",
            "    static func playfield(_ w: UIWindow) -> CGRect? {",
            "    private static func room(_ w: UIWindow) -> CGRect {",
            "    static func controlsOverlap(_ w: UIWindow) -> Bool {",
            "    private static func whole(_ r: CGRect) -> CGRect {",
            "    static func safeAreaSize() -> CGSize? {",
            "    private static func safeArea(_ w: UIWindow) -> CGRect? {"))
        launcher_bar = _swift_member(src, "    static func launcherBar() -> (bar: WayOutInTheBar.Bar, rect: CGRect)? {")
        under = _swift_member(src, "    static func navigationBarTop(in root: UIWindow) -> CGFloat? {")
        stack = _swift_member(src, "    private static func stackOnTheScreen(_ c: UIViewController?, in root: UIWindow) "
                                   "-> UINavigationController? {")
        reconsider_bar = _swift_member(src, "    func reconsiderTheBar(_ w: UIWindow) {")
        backdrop = block(src, "struct GuestBackdrop: View {", "\n}\n")
        bar_item = block(src, "struct WayOutBarItem: ViewModifier {", "\n}\n")
        titled = block(src, "struct LauncherTitle: ViewModifier {", "\n}\n")
        own = block(src, "struct LauncherBarItem<Content: View>: ToolbarContent {", "\n}\n")
        ground = block(src, "private struct WayOutBarGround: View {", "\n}\n")
        watch = _swift_member(src, "    private func watchTheBar() {")
    except (ValueError, AttributeError):
        check("what the driver cuts is where it looks for it", False, True)
        return

    prefix = _WAY_OUT_PLACE_DRIVER[:_WAY_OUT_PLACE_DRIVER.index("let w = GuestChromeWindow.shared.window!")]
    out = ROOT / "build/tmp/way_out_band_check"
    out.mkdir(parents=True, exist_ok=True)
    (out / "main.swift").write_text(
        prefix.replace("//@@SIDE@@", side).replace("//@@INSET@@", inset).replace("//@@RING@@", ring)
        .replace("//@@PLACE@@", place + "\n" + bar).replace("//@@CUT@@", cut) + _WAY_OUT_BAND_PLACES)
    try:
        built = subprocess.run(["xcrun", "--sdk", "macosx", "swiftc", "-module-cache-path",
                                str(ROOT / "build/swift-module-cache"), str(out / "main.swift"),
                                str(ROOT / "ios32/HostStatusBar.swift"), "-o", str(out / "check")],
                               capture_output=True, text=True, timeout=600)
        ran = (subprocess.run([str(out / "check")], capture_output=True, text=True, timeout=60)
               if built.returncode == 0 else None)
    except subprocess.TimeoutExpired:
        check("the decision's cut builds and runs", "timed out", "")
        ran = None
    else:
        check("the decision's cut builds and runs",
              (built.returncode, built.stderr.strip()[-1500:], ran.returncode if ran else None), (0, "", 0))
    if ran:
        lines = ran.stdout.splitlines()
        check("the open Duo upright, the navigation bar starting at 24 above the safe area's 82: the way out is an "
              "item of the navigation bar in the band 82 deep across the top, with a large title -- what is under "
              "the bar from 134.67 -- as with an inline one, the picture clear of it, and the dialogue window and "
              "the card given the scene below it", lines[:2], _WAY_OUT_BAND_TABLE[:2])
        check("...with an app told the safe area and a landscape app, and the bar a third of a point lower, still "
              "the band; a bar under the status bar, or hidden, has the way out drawn over the guest and the whole "
              "scene for the dialogue window and the card", lines[2:7], _WAY_OUT_BAND_TABLE[2:7])
        check("...turned and closed with a vertical bar, the column, which comes first; closed with the bar "
              "preferred and not put up, a phone upright with a large or an inline title and the bar a third of a "
              "point above its safe area, a phone turned and a tablet, the bar where the safe area starts: the way "
              "out drawn over the guest as before", lines[7:], _WAY_OUT_BAND_TABLE[7:])

    apps = view[view.index("    private var apps: some View {"):]
    apps = apps[:apps.index("\n    }\n")]
    check("the follower reads the window's top inset and where its navigation bar starts -- the bar of the stack "
          "on the screen, in the window -- after the switch and iOS 27.1, and nothing else of the bar: not its "
          "height, not the safe area under it, not its items",
          ("guard GuestChromeWindow.barWanted, #available(iOS 27.1, *), let root = launcherRoot() else { return nil }"
           in launcher_bar,
           "top: safe.top" in launcher_bar,
           "barTop: navigationBarTop(in: root))" in launcher_bar,
           "!stack.isNavigationBarHidden, !stack.navigationBar.isHidden, stack.navigationBar.window === root" in under,
           "        return bar.convert(CGPoint(x: bar.bounds.minX, y: bar.bounds.minY), to: root).y\n" in under,
           "tabs.selectedViewController" in stack,
           [w for w in ("safeAreaInsets", "topViewController", "height", "size", "frame", "items", "subviews",
                        "intrinsicContentSize") if w in _code_of(under + stack)],
           "guard Self.barWanted, #available(iOS 27.1, *)," in watch),
          (True, True, True, True, True, True, [], True))
    check("Edit and the ＋ are the launcher's own items, which the band does not offer, and both stacks' titles are "
          "empty for the band alone, never made another shape",
          (_in_order(apps, "                LauncherBarItem(controls: GuestChromeWindow.shared.controls, "
                           "placement: .navigationBarLeading) {\n", "                    EditButton()\n"),
           "                if editMode.isEditing {\n                    LauncherBarItem(controls: "
           "GuestChromeWindow.shared.controls, placement: .navigationBarTrailing) {" in apps,
           "ToolbarItem(" in apps,
           "        if controls.inTheBar != .band {\n            ToolbarItem(placement: placement, content: content)\n"
           in own,
           "        content.navigationTitle(controls.inTheBar == .band ? Text(verbatim: \"\") : Text(title))\n"
           in titled,
           ('            .launcherTitle("Apps")\n' in view, '            .launcherTitle("Settings")\n' in view,
            ".navigationTitle(" in view),
           [w for w in ("navigationBarTitleDisplayMode", ".principal", "toolbar(removing:")
            if w in view + _code_of(src)]),
          (True, True, False, True, True, (True, True, False), []))
    check("the black stops at the band's edge of the safe area, and the band is black under the bar",
          ("        case .band?: return [.bottom, .leading, .trailing]\n" in backdrop,
           "            case .band:\n                VStack(spacing: 0) {\n"
           "                    Color.black.frame(height: max(g.safeAreaInsets.top, 0))\n" in ground,
           "                if let bar = controls.inTheBar {\n                    WayOutBarGround(bar: bar)"
           ".allowsHitTesting(false)\n" in bar_item),
          (True, True, True))
    check("the log says the band, and the notes say it",
          ('"the way out is an item of the launcher\'s navigation bar, in its band across the top at "'
           in reconsider_bar,
           "the way out is an item of the launcher's navigation bar, in its band across the top at"
           in " ".join(read_source("docs/debugging.md").split()),
           "## The way out in the launcher's vertical bar or across the top\n" in read_source("docs/uikit.md"),
           "WayOutInTheBar.band" in read_source("docs/uikit.md")),
          (True, True, True, True))


_WAY_OUT_PLACE_LINE_DRIVER = r"""// Written by tests/checks/launcher.py,
// check_the_log_says_the_way_out_over_the_guest_is_not_drawn_in_a_bar: what
// the follower tells the log of the way out at a tick -- reconsiderTheBar,
// then placeTheControls and the reconsiderTheHostsScreens it asks, cut from
// ios32/GuestChrome.swift with WayOutInTheBar -- over stand-ins for the
// launcher's bar, the strip, the way out's place, the guest's picture and a
// screen of the host's over the way out, through the Duo's postures. NSLog is
// the driver's own: it keeps what it is told, and the driver prints what the
// placement and the host's screens' question said at each tick.
import Foundation
import CoreGraphics

enum Said {
    static var lines: [String] = []
}
func NSLog(_ format: String, _ args: CVarArg...) {
    Said.lines.append(String(format: format, arguments: args))
}

extension NSCoder {
    static func string(for r: CGRect) -> String { NSStringFromRect(r) }
}

final class UIWindowScene { var windowSize = CGSize(width: 669, height: 951) }
final class UIWindow {
    let windowScene: UIWindowScene? = UIWindowScene()
    var bounds: CGRect { .zero }
}
enum SystemInfoLayout { case line, stack }
enum SystemInfoText { static func fieldCount(gpuShown: Bool) -> Int { 4 } }
enum Ios32Runtime { static func gpuTimeIsMeasured() -> Bool { true } }
enum GuestChromeOverlay {
    static let inset: CGFloat = 12
    static func readout(_ layout: SystemInfoLayout, fields: Int) -> CGSize { CGSize(width: 218, height: 22) }
}

//@@BAR@@

/// A screen of the host's up in the dialogue window: the camera.
@objc(Ios32TestCamera) final class Camera: NSObject {}

/// What one tick is told: the bar the launcher's window has, where the way
/// out is placed and whether over the picture, the picture, and the screen
/// of the host's over the way out, if one is.
struct Posture {
    var name: String
    var bar: (bar: WayOutInTheBar.Bar, rect: CGRect)?
    var close: CGRect
    var over: Bool
    var picture: CGRect?
    var screen: NSObject? = nil
}

enum GuestTransition {
    static var now = Posture(name: "", bar: nil, close: .zero, over: false, picture: nil)
    static func launcherBar() -> (bar: WayOutInTheBar.Bar, rect: CGRect)? { now.bar }
    static func controlBand(_ w: UIWindow) -> CGRect { strip(w) }
    static func strip(_ w: UIWindow) -> CGRect { CGRect(x: 0, y: 82, width: 669, height: 44) }
    static func wayOut(_ w: UIWindow) -> (close: CGRect, over: Bool)? { (now.close, now.over) }
    static func picture(_ w: UIWindow) -> CGRect? { now.picture }
}

enum WayOutOverHostScreens {
    static func screen(under close: CGRect, in w: UIWindow) -> NSObject? { GuestTransition.now.screen }
}

final class GuestChromeWindow {
    static let shared = GuestChromeWindow()
    static let barWanted = true
    func keepOutOfTheBar(_ room: CGRect?, over: UIWindow) {}
}

/// What of GuestControls the cut reads and writes, and the cut itself.
final class GuestControls {
    var close: CGRect = .zero
    var readout: CGRect = .zero
    var readoutLayout: SystemInfoLayout = .line
    var overlapping = false
    var overThePicture = false
    var underTheControl: String?
    var inTheBar: WayOutInTheBar.Bar?
    var room: CGRect?
//@@SAID@@
//@@RECONSIDERBAR@@
//@@PLACE@@
//@@SCREENS@@
}

extension GuestControls {
    /// One tick of the follower as GuestControls.place asks: the bar first,
    /// then the controls, which ask of the host's screens last. What the
    /// placement and that question said, apart from the bar's line.
    func tick(_ w: UIWindow) -> [String] {
        reconsiderTheBar(w)
        let before = Said.lines.count
        placeTheControls(w)
        return Array(Said.lines[before...])
    }
}

let w = UIWindow()
let controls = GuestControls()
// The open Duo upright as the user's simulator had it (iOS 27.3, a scene of
// 669x951): the navigation bar's band 0,0 669x82, and the way out where the
// follower places it, beside the picture of a phone app told 320x568, as the
// Duo's log said it. Closed, the vertical bar's column at the trailing edge,
// and the way out over a phone app's picture (the placement's checks above).
let duo = CGRect(x: 99.288732394366207, y: 82, width: 470.42253521126759, height: 835)
let beside = CGRect(x: 617, y: 84, width: 40, height: 40)
let band: (bar: WayOutInTheBar.Bar, rect: CGRect) = (.band, CGRect(x: 0, y: 0, width: 669, height: 82))
let column: (bar: WayOutInTheBar.Bar, rect: CGRect) = (.column(.trailing),
                                                        CGRect(x: 372, y: 0, width: 94, height: 678))
let cover = CGRect(x: 0, y: 62, width: 466, height: 582)
let corner = CGRect(x: 414, y: 64, width: 40, height: 40)
// The camera up full screen in the dialogue window, over the way out.
let camera = Camera()
let steps: [Posture] = [
    Posture(name: "the open Duo upright, the band", bar: band, close: beside, over: false, picture: duo),
    Posture(name: "...the next tick, nothing changed", bar: band, close: beside, over: false, picture: duo),
    Posture(name: "closed, the column at the trailing edge", bar: column,
            close: CGRect(x: 320, y: 2, width: 40, height: 40), over: true,
            picture: CGRect(x: 5, y: 0, width: 363, height: 644)),
    Posture(name: "opened upright, the navigation bar hidden", bar: nil, close: beside, over: false, picture: duo),
    Posture(name: "...the band again, nothing else changed", bar: band, close: beside, over: false, picture: duo),
    Posture(name: "...the bar hidden again, nothing else changed", bar: nil, close: beside, over: false,
            picture: duo),
    Posture(name: "closed, the bar preferred and not put up, an app told the safe area", bar: nil, close: corner,
            over: true, picture: cover),
    Posture(name: "...the bar put up, nothing else changed", bar: column, close: corner, over: true, picture: cover),
    Posture(name: "...the next tick, nothing changed", bar: column, close: corner, over: true, picture: cover),
    Posture(name: "opened upright with no band, the camera up over the way out", bar: nil, close: beside,
            over: false, picture: duo, screen: camera),
    Posture(name: "...the band, the camera still up", bar: band, close: beside, over: false, picture: duo,
            screen: camera),
    Posture(name: "...the next tick, nothing changed", bar: band, close: beside, over: false, picture: duo,
            screen: camera),
    Posture(name: "...no band again, the camera still up", bar: nil, close: beside, over: false, picture: duo,
            screen: camera),
    Posture(name: "closed with no column, an app told the safe area, the camera still up", bar: nil,
            close: corner, over: true, picture: cover, screen: camera),
    Posture(name: "...the column put up, the camera still up", bar: column, close: corner, over: true,
            picture: cover, screen: camera),
    Posture(name: "...the camera taken down in the column", bar: column, close: corner, over: true,
            picture: cover),
    Posture(name: "...the column taken down, the camera down", bar: nil, close: corner, over: true,
            picture: cover),
]
for p in steps {
    GuestTransition.now = p
    print(([p.name] + controls.tick(w)).joined(separator: "\t"))
}
"""

_DUO_PICTURE = "{{99.288732394366207, 82}, {470.42253521126759, 835}}"
_CAMERA_OVER = ("ios32: Ios32TestCamera, a screen on the host's side, is over the way out: a tap there is the "
                "screen's, and the way out is held two seconds to ask")
_SCREENS_NOT_ASKED = ("ios32: the way out over the guest is not drawn while the way out is an item of the launcher's "
                      "bar, so whether a screen on the host's side is over it is not asked")

_WAY_OUT_PLACE_LINE_TABLE = [
    ["the open Duo upright, the band",
     "ios32: the way out over the guest is not drawn and cannot be pressed while the way out is an item of the "
     "launcher's navigation bar; drawn, it would be at {{617, 84}, {40, 40}}, beside the guest's picture "
     f"({_DUO_PICTURE})"],
    ["...the next tick, nothing changed"],
    ["closed, the column at the trailing edge",
     "ios32: the way out over the guest is not drawn and cannot be pressed while the way out is an item of the "
     "launcher's vertical bar; drawn, it would be at {{320, 2}, {40, 40}}, over the guest's picture "
     "({{5, 0}, {363, 644}})"],
    ["opened upright, the navigation bar hidden",
     f"ios32: the way out at {{{{617, 84}}, {{40, 40}}}} is beside the guest's picture ({_DUO_PICTURE}): a tap on "
     "it asks"],
    ["...the band again, nothing else changed",
     "ios32: the way out over the guest is not drawn and cannot be pressed while the way out is an item of the "
     "launcher's navigation bar; drawn, it would be at {{617, 84}, {40, 40}}, beside the guest's picture "
     f"({_DUO_PICTURE})"],
    ["...the bar hidden again, nothing else changed",
     f"ios32: the way out at {{{{617, 84}}, {{40, 40}}}} is beside the guest's picture ({_DUO_PICTURE}): a tap on "
     "it asks"],
    ["closed, the bar preferred and not put up, an app told the safe area",
     "ios32: the way out at {{414, 64}, {40, 40}} is over the guest's picture ({{0, 62}, {466, 582}}): a tap "
     "there is the guest's, and the way out is held two seconds to ask"],
    ["...the bar put up, nothing else changed",
     "ios32: the way out over the guest is not drawn and cannot be pressed while the way out is an item of the "
     "launcher's vertical bar; drawn, it would be at {{414, 64}, {40, 40}}, over the guest's picture "
     "({{0, 62}, {466, 582}})"],
    ["...the next tick, nothing changed"],
    ["opened upright with no band, the camera up over the way out",
     f"ios32: the way out at {{{{617, 84}}, {{40, 40}}}} is beside the guest's picture ({_DUO_PICTURE}): a tap on "
     "it asks",
     _CAMERA_OVER],
    ["...the band, the camera still up",
     "ios32: the way out over the guest is not drawn and cannot be pressed while the way out is an item of the "
     "launcher's navigation bar; drawn, it would be at {{617, 84}, {40, 40}}, beside the guest's picture "
     f"({_DUO_PICTURE})",
     _SCREENS_NOT_ASKED],
    ["...the next tick, nothing changed"],
    ["...no band again, the camera still up",
     f"ios32: the way out at {{{{617, 84}}, {{40, 40}}}} is beside the guest's picture ({_DUO_PICTURE}): a tap on "
     "it asks",
     _CAMERA_OVER],
    ["closed with no column, an app told the safe area, the camera still up",
     "ios32: the way out at {{414, 64}, {40, 40}} is over the guest's picture ({{0, 62}, {466, 582}}): a tap "
     "there is the guest's, and the way out is held two seconds to ask"],
    ["...the column put up, the camera still up",
     "ios32: the way out over the guest is not drawn and cannot be pressed while the way out is an item of the "
     "launcher's vertical bar; drawn, it would be at {{414, 64}, {40, 40}}, over the guest's picture "
     "({{0, 62}, {466, 582}})",
     _SCREENS_NOT_ASKED],
    ["...the camera taken down in the column"],
    ["...the column taken down, the camera down",
     "ios32: the way out at {{414, 64}, {40, 40}} is over the guest's picture ({{0, 62}, {466, 582}}): a tap "
     "there is the guest's, and the way out is held two seconds to ask"],
]


@tier("mac")
def check_the_log_says_the_way_out_over_the_guest_is_not_drawn_in_a_bar() -> None:
    """While the way out is an item of a bar of the launcher's, the log's line of its place says the one over the guest is not drawn, and never that a tap on it asks.

    The follower tells the log where the way out over the guest is and how it
    is pressed: beside the guest's picture, "a tap on it asks"; over it, "a
    tap there is the guest's, and the way out is held two seconds to ask".
    That line was said whenever the second answer changed, whatever the bar:
    on the iPhone Duo open and upright (iOS 27.3, a scene of 669x951) the log
    said the way out was an item of the launcher's navigation bar, in its band
    across the top, the one over the guest not drawn -- and on the next line,
    "the way out at {{617, 84}, {40, 40}} is beside the guest's picture (...):
    a tap on it asks", of a way out that was neither drawn nor claimed. And
    the line was said again only when the second answer changed, so the Duo
    opened, closed or turned, the way out going into a bar or out of one with
    the picture where it was, left the log with the last line.

    So while the way out is the bar's (GuestControls.inTheBar) the line says
    the way out over the guest is not drawn and cannot be pressed, and where it
    would be, beside or over the picture; drawn over the guest it says either
    of the two lines as before; and it is said again whenever it would read
    differently -- the bar's answer, the way out's form or place, the picture
    (placeTheControls).

    The line of a screen of the host's over the way out -- the camera, full
    screen in the dialogue window -- had the same fault. While the bar has
    the way out the question is not asked (reconsiderTheHostsScreens), so a
    camera over it as the bar took it was followed by "no screen on the host's
    side is over the way out any more: a tap on it asks again", or "... held
    to ask" over the picture, of the way out that is not drawn. Now that line
    is closed by one that says the way out over the guest is not drawn, so
    whether a screen is over it is not asked, and nothing more is said of
    screens while the bar has it; drawn over the guest again, a camera still
    over it is said to be over it again, as it was.

    The driver cuts reconsiderTheBar, placeTheControls,
    reconsiderTheHostsScreens and WayOutInTheBar from ios32/GuestChrome.swift
    and runs a tick of the follower -- the bar asked first, then the controls,
    which ask of the host's screens, as GuestControls.place asks them --
    through the open Duo upright with the band, the next tick, closed with the
    column, the navigation bar hidden, the band and the bar hidden again with
    nothing else changed, closed with no column and the column put up with
    nothing else changed, and the next tick; then with the camera up: opened
    upright with no band, the band, the next tick, no band again, closed with
    no column and the way out over the picture, the column put up, the camera
    taken down in the column, and the column taken down. On the Mac, printing
    what the placement and the host's screens' question said at each.
    """
    print("\nthe log says the way out over the guest is not drawn in a bar")
    src = read_source("ios32/GuestChrome.swift")

    def block(text: str, start: str, end: str) -> str:
        at = text.index(start)
        return text[at:text.index(end, at) + len(end)]

    try:
        bar = block(src, "enum WayOutInTheBar {", "\n}\n")
        said = "\n".join(re.search(rf"(?m)^    private var {name}: [^\n]*$", src).group(0)
                         for name in ("placeSaid", "barSaid"))
        reconsider_bar = _swift_member(src, "    func reconsiderTheBar(_ w: UIWindow) {")
        place_controls = "\n".join(_swift_member(src, start) for start in (
            "    private func placeTheReadout(_ w: UIWindow) {", "    private func placeTheControls(_ w: UIWindow) {"))
        screens = _swift_member(src, "    func reconsiderTheHostsScreens(_ w: UIWindow) {")
        place = _swift_member(src, "    private func place(_ w: UIWindow) {")
    except (ValueError, AttributeError):
        check("what the driver cuts is where it looks for it", False, True)
        return
    out = ROOT / "build/tmp/way_out_place_line_check"
    out.mkdir(parents=True, exist_ok=True)
    (out / "main.swift").write_text(
        _WAY_OUT_PLACE_LINE_DRIVER.replace("//@@BAR@@", bar).replace("//@@SAID@@", said)
        .replace("//@@RECONSIDERBAR@@", reconsider_bar).replace("//@@PLACE@@", place_controls)
        .replace("//@@SCREENS@@", screens))
    try:
        built = subprocess.run(["xcrun", "--sdk", "macosx", "swiftc", "-module-cache-path",
                                str(ROOT / "build/swift-module-cache"), str(out / "main.swift"),
                                "-o", str(out / "check")],
                               capture_output=True, text=True, timeout=600)
        ran = (subprocess.run([str(out / "check")], capture_output=True, text=True, timeout=60)
               if built.returncode == 0 else None)
    except subprocess.TimeoutExpired:
        check("the cut builds and runs", "timed out", "")
        return
    check("the cut builds and runs",
          (built.returncode, built.stderr.strip()[-1500:], ran.returncode if ran else None), (0, "", 0))
    if not ran:
        return
    rows = [line.split("\t") for line in ran.stdout.splitlines()]
    want = _WAY_OUT_PLACE_LINE_TABLE
    in_a_bar = [0, 2, 4, 7]
    check("in a bar of the launcher's -- the band on the open Duo upright, the column closed -- the line says the "
          "way out over the guest is not drawn and cannot be pressed, and where it would be, beside or over the "
          "picture", [rows[i] for i in in_a_bar if i < len(rows)], [want[i] for i in in_a_bar])
    check("...and never that a tap on it, or a hold of it, asks",
          [[("not drawn" in line, "cannot be pressed" in line, "asks" in line, "to ask" in line)
            for line in rows[i][1:]] for i in in_a_bar if i < len(rows)],
          [[(True, True, False, False)]] * len(in_a_bar))
    drawn = [3, 5, 6]
    check("drawn over the guest, the line is either of the two it was: beside the picture a tap asks, over it a "
          "tap is the guest's and a hold of two seconds asks",
          [rows[i] for i in drawn if i < len(rows)], [want[i] for i in drawn])
    taken = [10, 11, 14, 15]
    check("the camera over the way out as a bar takes it, beside the picture or over it: the camera's line is "
          "closed by one that says the way out over the guest is not drawn, so whether a screen is over it is not "
          "asked, and nothing more is said of screens while the bar has the way out, the camera taken down "
          "included", [rows[i] for i in taken if i < len(rows)], [want[i] for i in taken])
    check("...and nothing said while a bar has the way out tells how the way out over the guest is pressed",
          [line for i in in_a_bar + taken if i < len(rows) for line in rows[i][1:]
           if "asks" in line or "to ask" in line or "held" in line],
          [])
    back = [9, 12, 13, 16]
    check("drawn over the guest again with the camera still up, the camera is said to be over the way out again, "
          "with the line of the place as it was; with the camera gone, nothing of screens is said",
          [rows[i] for i in back if i < len(rows)], [want[i] for i in back])
    check("the line is said again when only whether the way out is the bar's changes -- into the band, out of "
          "it, into the column, with the camera up and not -- and nothing is said at a tick that changes nothing",
          ([len(r) - 1 for r in rows], [r[0] for r in rows]),
          ([len(r) - 1 for r in want], [r[0] for r in want]))
    check("the follower asks the bar before it places the controls at a tick, so the line follows the bar's "
          "answer, and the notes say the two lines",
          (_in_order(place, "        reconsiderTheBar(w)\n", "            placeTheControls(w)\n"),
           "is not drawn and cannot be pressed while the way out is an item of the launcher's"
           in " ".join(read_source("docs/uikit.md").split()),
           "so whether a screen on the host's side is over it is not asked"
           in " ".join(read_source("docs/uikit.md").split()),
           "so whether a screen on the host's side is over it is not asked"
           in " ".join(read_source("docs/debugging.md").split())),
          (True, True, True, True))


@tier("mac")
def check_the_audio_picker_puts_avaudioengine_first() -> None:
    """Settings' 'Audio implementation' reads AVAudioEngine, OpenAL, and OpenAL is still what a person who chose nothing gets.

    The order is the picker's, which is the order of AudioBackend's cases,
    and the default is the model's: SettingsModel.init reads a saved choice
    through saved() with OpenAL as its fallback, and "Reset to defaults" puts OpenAL
    back. The cases keep the numbers they were saved with while OpenAL came
    first, 0 and 1, so a phone that chose either still has it and nothing is
    migrated. The enum and saved() are compiled here as the app has them,
    with a stand-in for UserDefaults, and asked.
    """
    print("\nthe audio picker puts AVAudioEngine first")
    model = launcher_model()
    view = launcher_view()
    backend = model[model.index("enum AudioBackend: Int, CaseIterable, Identifiable {"):]
    backend = backend[:backend.index("\n}\n") + 3]
    saved = _swift_member(model, "    static func saved<T: RawRepresentable>")
    out = ROOT / "build/tmp/audio_backend_check"
    out.mkdir(parents=True, exist_ok=True)
    (out / "main.swift").write_text(
        "// Written by tests/checks/launcher.py: AudioBackend and saved() as ios32/SettingsModel.swift has them.\n"
        "final class UserDefaults {\n    static let launcher = UserDefaults()\n"
        "    var stored: [String: Any] = [:]\n"
        "    func object(forKey key: String) -> Any? { stored[key] }\n}\n\n"
        + backend + "\nenum Model {\n" + saved + "\n"
        + "    static func backend(_ value: Any?) -> AudioBackend {\n"
          "        UserDefaults.launcher.stored[\"setting.audioBackend\"] = value\n"
          "        return saved(\"setting.audioBackend\", or: .openAL)\n    }\n}\n\n"
          'print("picker", AudioBackend.allCases.map { $0.label }, AudioBackend.allCases.map { $0.rawValue })\n'
          'for (name, value) in [("nothing", nil), ("0", 0), ("1", 1), ("2", 2)] as [(String, Any?)] {\n'
          '    print("saved", name, Model.backend(value).label)\n}\n')
    r = subprocess.run(["xcrun", "--sdk", "macosx", "swiftc", "-module-cache-path",
                        str(ROOT / "build/swift-module-cache"), str(out / "main.swift"),
                        "-o", str(out / "audio_backend_check")], capture_output=True, text=True, timeout=300)
    ran = (subprocess.run([str(out / "audio_backend_check")], capture_output=True, text=True, timeout=60)
           if r.returncode == 0 else None)
    check("compiled as the app has them: AVAudioEngine then OpenAL, at the numbers they were saved with, and "
          "OpenAL for nothing saved, for 0 and for a number no case has; AVAudioEngine for 1",
          (r.returncode, r.stderr.strip()[:400], ran.stdout.splitlines() if ran else None),
          (0, "", ['picker ["AVAudioEngine", "OpenAL"] [1, 0]', "saved nothing OpenAL", "saved 0 OpenAL",
                   "saved 1 AVAudioEngine", "saved 2 OpenAL"]))
    reset = _swift_member(model, "    func resetSettings() {")
    default = _swift_member(model, "    var settingsAreDefault: Bool {")
    section = _swift_member(view, "    private var audioBackendSection: some View {")
    check("...the default is OpenAL where the model starts, where the reset puts it and where the button counts "
          "it; and the picker lists the cases in their order",
          ("        audioBackend = Self.saved(Self.audioBackendKey, or: .openAL)\n" in model,
           "        choose(audioBackend: .openAL)\n" in reset,
           "            && renderer == .metal && audioBackend == .openAL\n" in default,
           'private static let audioBackendKey = "setting.audioBackend"' in model,
           "                ForEach(AudioBackend.allCases, id: \\.self) { Text($0.label).tag($0) }\n" in section,
           ".pickerStyle(.segmented)" in section),
          (True, True, True, True, True, True))


_ENGINE_PICKER_DRIVER = r"""// Written by tests/checks/launcher.py,
// check_the_engine_picker_is_held_at_the_interpreter_while_the_jit_waits: the
// engine's picker as ios32/SettingsSections.swift has it, with Engine and the
// JIT's state as the app has them, drawn by Mac Catalyst's SwiftUI.
import UIKit
import SwiftUI

func say(_ line: String) { print(line); fflush(stdout) }

extension String { var localised: String { self } }

//@@STATE@@

//@@ENGINE@@

final class Model: ObservableObject {
    @Published var engine: Engine = .jit
    func choose(engine: Engine) { self.engine = engine }
}

struct Section: View {
    @ObservedObject var model: Model
    let row: JitState.Row
    var body: some View { VStack { enginePicker(row) }.frame(width: 300) }
//@@PICKER@@
}

func controls(_ v: UIView) -> [UISegmentedControl] {
    (v as? UISegmentedControl).map { [$0] } ?? v.subviews.flatMap(controls)
}

@main final class AppDelegate: UIResponder, UIApplicationDelegate {
    var window: UIWindow?
    var hosts: [(String, UIHostingController<Section>, Model)] = []
    func application(_ a: UIApplication,
                     didFinishLaunchingWithOptions o: [UIApplication.LaunchOptionsKey: Any]?) -> Bool {
        let w = UIWindow(frame: CGRect(x: 0, y: 0, width: 400, height: 600))
        let root = UIViewController()
        w.rootViewController = root
        w.makeKeyAndVisible()
        window = w
        let cases: [(String, JitState.Row, Engine)] = [
            ("ready, the JIT chosen", .picker, .jit), ("ready, the interpreter chosen", .picker, .interpreter),
            ("waiting, the JIT chosen", .waiting, .jit), ("waiting, the interpreter chosen", .waiting, .interpreter)]
        for (i, (name, row, engine)) in cases.enumerated() {
            let m = Model()
            m.engine = engine
            let h = UIHostingController(rootView: Section(model: m, row: row))
            root.addChild(h)
            h.view.frame = CGRect(x: 0, y: CGFloat(i) * 60, width: 400, height: 60)
            root.view.addSubview(h.view)
            h.didMove(toParent: root)
            hosts.append((name, h, m))
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { self.report() }
        return true
    }
    func report() {
        for (name, h, m) in hosts {
            h.view.layoutIfNeeded()
            guard let c = controls(h.view).first else { say("\(name) | no segmented control"); continue }
            let titles = (0..<c.numberOfSegments).map { c.titleForSegment(at: $0) ?? "?" }
            say("\(name) | \(titles) | selected \(c.selectedSegmentIndex) | enabled \(c.isEnabled) | model \(m.engine)")
        }
        // JIT chosen on the waiting picker anyway -- by its action, past the
        // greying -- changes nothing the model keeps.
        if let (_, h, m) = hosts.last, let c = controls(h.view).first {
            c.selectedSegmentIndex = 0
            c.sendActions(for: .valueChanged)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                say("waiting, JIT chosen anyway | model \(m.engine) | selected \(controls(h.view).first?.selectedSegmentIndex ?? -1)")
                exit(0)
            }
        } else {
            exit(0)
        }
    }
}
"""


# local: it reads what a Mac Catalyst app of its own shows and answers on this Mac; on a CI runner, a
# virtual Mac of macOS 27, it read otherwise or nothing.
@tier("local")
def check_the_engine_picker_is_held_at_the_interpreter_while_the_jit_waits() -> None:
    """While the JIT waits for a debugger, 'How apps run' shows JIT / Interpreter with Interpreter chosen and the control greyed.

    It showed a line, that the JIT was waiting for StikDebug, where the
    picker would be. The picker is there now in both states: where the JIT
    is ready it is the person's choice, written through choose(); where it
    waits it shows Interpreter, which is what every launch runs in until a
    debugger has attached (effectiveEngine), takes no choice and is greyed,
    and the choice the person made is kept for when it can be had.
    JitState.Row.choosable says which (tools/jit_row_check.swift prints it
    for every state: check_the_button_that_opens_the_debugger_is_the_jit_builds).

    The picker is cut from ios32/SettingsSections.swift, with Engine from the
    model and ios32/JitState.swift whole, and drawn by Mac Catalyst's SwiftUI
    in a window of its own, opened without being brought forward: the
    segmented control it is drawn as is read for its segments, the one
    chosen and whether it is enabled, for each row and each choice; and JIT
    is chosen on the waiting picker by its action, past the greying, to see
    that the model keeps what it had.
    """
    print("\nthe engine picker is held at the interpreter while the JIT waits")
    view = launcher_view()
    model = launcher_model()
    state = read_source("ios32/JitState.swift")
    try:
        picker = _swift_member(view, "    private func enginePicker(_ row: JitState.Row) -> some View {")
        engine = model[model.index("enum Engine: Int, CaseIterable, Identifiable {"):]
        engine = engine[:engine.index("\n}\n") + 3]
        engine = re.sub(r"    var runtimeValue: Ios32Engine \{.*?\n    \}\n", "", engine, flags=re.S)
        state = state[:state.index("#if IOS32_JIT")]
    except ValueError:
        check("the picker, the engine and the state are where the cut looks for them", False, True)
        return
    why, lines = _run_catalyst_driver("EnginePickerProbe", _ENGINE_PICKER_DRIVER.replace("//@@STATE@@", state)
                                      .replace("//@@ENGINE@@", engine).replace("//@@PICKER@@", picker))
    if why.startswith("there is no window server"):
        print(f"  \033[33mskip\033[0m {why}")
        return
    check("the probe builds and runs", why, "")
    if why:
        return
    text = "\n".join(lines)
    check("ready, the picker is the person's choice and can be changed; waiting, it shows Interpreter whatever was "
          "chosen, greyed, and JIT chosen on it anyway changes nothing the model keeps",
          text.splitlines(),
          ['ready, the JIT chosen | ["JIT", "Interpreter"] | selected 0 | enabled true | model jit',
           'ready, the interpreter chosen | ["JIT", "Interpreter"] | selected 1 | enabled true | model interpreter',
           'waiting, the JIT chosen | ["JIT", "Interpreter"] | selected 1 | enabled false | model jit',
           'waiting, the interpreter chosen | ["JIT", "Interpreter"] | selected 1 | enabled false | model interpreter',
           "waiting, JIT chosen anyway | model interpreter | selected 1"])
    check("...and the waiting line is gone from the launcher and from both catalogs",
          ["接続を待っています" in (ROOT / p).read_text() for p in ("ios32/JIT.xcstrings", "ios32/Localizable.xcstrings")],
          [False, False])


@tier("mac")
def check_the_gpu_line_is_not_there_under_opengl_es() -> None:
    """Under OpenGL ES the readout over a guest is FPS and CPU, with no GPU line, and is sized for the two.

    It said `GPU: --` for the whole of a session drawn by the framework's
    OpenGL ES, whose time on the GPU nothing an app may ask can say. The
    line is not there now: SystemInfoSample says whether there is one, the
    readout's tick says so from the same answer the GPU's number comes from
    (Ios32Runtime.gpuTimeIsMeasured: the guest is drawn through Metal), and
    the placement sizes the pill for the fields there are -- 144 by 22
    upright and 84 by 40 turned, against 218 by 22 and 84 by 56 -- from that
    same answer, which does not change in a session. Under Metal a GPU with
    no number yet is still `GPU: --`. The words are run by
    tools/system_info_check.swift (check_the_system_information_readout);
    Settings' footer says the GPU's is shown only under Metal.
    """
    print("\nthe GPU line is not there under OpenGL ES")
    sources = [ROOT / "tools/system_info_check.swift", ROOT / "ios32/SystemInfo.swift"]
    fresh = SYSTEM_INFO_CHECK.exists() and all(SYSTEM_INFO_CHECK.stat().st_mtime >= p.stat().st_mtime for p in sources)
    check("build/system_info_check is there and no older than what it is built from", fresh, True)
    if not fresh:
        return
    r = subprocess.run([str(SYSTEM_INFO_CHECK)], capture_output=True, text=True, timeout=120)
    got = {m[1].strip(): m[2] for m in re.finditer(r"(?m)^(.{32})(.*)$", r.stdout)}
    check("under OpenGL ES the readout is FPS and CPU, upright and turned, whatever number the sample carries; "
          "three fields under Metal and two under OpenGL ES; and under Metal a GPU with no number is `--`",
          [got.get(k) for k in ("OpenGL ES, line", "OpenGL ES, stack", "OpenGL ES, rows", "OpenGL ES, a number given",
                                "fields, Metal and OpenGL ES", "Metal, no number")],
          ['"FPS: 30 CPU: 95%"', '"FPS: 30\\nCPU: 95%"', '[["FPS: 30"], ["CPU: 95%"]]', '"FPS: 30 CPU: 95%"',
           "[3, 2]", '"FPS: 30 CPU: 95% GPU: --"'])
    info = read_source("ios32/SystemInfo.swift")
    chrome = read_source("ios32/GuestChrome.swift")
    tick = chrome[chrome.index("    private func tick() {"):]
    tick = tick[:tick.index("\n    }\n")]
    check("the sample says whether there is a line from the answer the number comes from, and the pill is sized "
          "for the fields from that same answer",
          ("        guard sample.gpuShown else { return [fps, cpu] }\n" in info,
           "    var gpuShown = true\n" in info,
           "        let measured = Ios32Runtime.gpuTimeIsMeasured()\n" in tick,
           "            gpuShown: measured)\n" in tick,
           "        let pill = GuestChromeOverlay.readout(nextLayout, fields: SystemInfoText.fieldCount(\n"
           "            gpuShown: Ios32Runtime.gpuTimeIsMeasured()))\n" in chrome,
           "        let widths = readoutFields.prefix(fields)\n" in chrome),
          (True, True, True, True, True, True))
    fields = [int(x) for x in re.search(r"static let readoutFields: \[CGFloat\] = \[(\d+), (\d+), (\d+)\]",
                                        chrome).groups()]
    pad = [float(x) for x in re.search(r"static let readoutPad = CGSize\(width: ([\d.]+), height: ([\d.]+)\)",
                                       chrome).groups()]
    gap = float(re.search(r"static let readoutGap: CGFloat = ([\d.]+)", chrome).group(1))
    row = float(re.search(r"static let readoutRow: CGFloat = ([\d.]+)", chrome).group(1))
    line = float(re.search(r"static let readoutLineHeight: CGFloat = ([\d.]+)", chrome).group(1))

    def size(n: int, across: bool) -> tuple:
        w = fields[:n]
        return ((2 * pad[0] + sum(w) + gap * (n - 1), line) if across
                else (2 * pad[0] + max(w), 2 * pad[1] + row * n))
    check("...144 by 22 upright and 84 by 40 turned without it, 218 by 22 and 84 by 56 with it",
          (size(2, True), size(2, False), size(3, True), size(3, False)),
          ((144.0, 22.0), (84.0, 40.0), (218.0, 22.0), (84.0, 56.0)))


_AUDIO_PICKER_DRIVER = r"""// Written by tests/checks/launcher.py,
// check_the_audio_picker_shows_openal_when_nothing_is_saved: "Audio implementation" as
// ios32/SettingsSections.swift draws it, over a model whose reading of the saved
// setting, choose() and reset are cut from ios32/SettingsModel.swift, drawn
// by Mac Catalyst's SwiftUI in a List as Settings is.
import UIKit
import SwiftUI

func say(_ line: String) { print(line); fflush(stdout) }

extension String { var localised: String { self } }

/// UserDefaults, as far as the model asks it.
final class UserDefaults {
    static let launcher = UserDefaults()
    var stored: [String: Any] = [:]
    func object(forKey key: String) -> Any? { stored[key] }
    func set(_ value: Any?, forKey key: String) { stored[key] = value }
}

/// The runtime's answer, as the model hands it over.
enum Ios32AudioBackend { case openAL, engine }

//@@ENUM@@

final class LauncherModel: ObservableObject {
    @Published var audioBackend: AudioBackend
    private static let audioBackendKey = "setting.audioBackend"
    init() {
//@@INIT@@
    }
//@@SAVED@@
//@@CHOOSE@@
    func reset() {
//@@RESET@@
    }
}

struct Settings: View {
    @ObservedObject var model: LauncherModel
    var body: some View { NavigationStack { List { audioBackendSection } } }
//@@SECTION@@
}

func controls(_ v: UIView) -> [UISegmentedControl] {
    (v as? UISegmentedControl).map { [$0] } ?? v.subviews.flatMap(controls)
}

@main final class AppDelegate: UIResponder, UIApplicationDelegate {
    var window: UIWindow?
    var shown: [(String, UIView, LauncherModel)] = []
    func application(_ a: UIApplication,
                     didFinishLaunchingWithOptions o: [UIApplication.LaunchOptionsKey: Any]?) -> Bool {
        let w = UIWindow(frame: CGRect(x: 0, y: 0, width: 500, height: 900))
        let root = UIViewController()
        w.rootViewController = root
        w.makeKeyAndVisible()
        window = w
        let cases: [(String, Any?, Bool)] = [("nothing saved", nil, false), ("0 saved", 0, false),
                                             ("1 saved", 1, false), ("1 saved, then reset", 1, true)]
        for (i, (name, value, reset)) in cases.enumerated() {
            UserDefaults.launcher.stored = value.map { ["setting.audioBackend": $0] } ?? [:]
            let m = LauncherModel()
            if reset { m.reset() }
            let h = UIHostingController(rootView: Settings(model: m))
            root.addChild(h)
            h.view.frame = CGRect(x: 0, y: CGFloat(i) * 200, width: 500, height: 200)
            root.view.addSubview(h.view)
            h.didMove(toParent: root)
            shown.append((name, h.view, m))
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
            for (name, v, m) in self.shown {
                v.layoutIfNeeded()
                guard let c = controls(v).first else { say("\(name) | no segmented control"); continue }
                let titles = (0..<c.numberOfSegments).map { c.titleForSegment(at: $0) ?? "?" }
                let chosen = c.selectedSegmentIndex >= 0 ? titles[c.selectedSegmentIndex] : "none"
                say("\(name) | \(titles) | shown \(chosen) | runs \(m.audioBackend.runtimeValue)")
            }
            exit(0)
        }
        return true
    }
}
"""


# local: it reads what a Mac Catalyst app of its own shows and answers on this Mac; on a CI runner, a
# virtual Mac of macOS 27, it read otherwise or nothing.
@tier("local")
def check_the_audio_picker_shows_openal_when_nothing_is_saved() -> None:
    """With nothing saved, "Audio implementation" shows OpenAL chosen, second of the two, and a launch runs OpenAL; after "Reset to defaults" too.

    The picker draws AVAudioEngine first and OpenAL second, the other way
    round from the numbers the cases are saved as (OpenAL 0, AVAudioEngine
    1), so a picker that took a number for a position would show the one not
    chosen. Its segments are identified by the case itself (ForEach's id is
    the case, as the tag is), and the model reads an absent key as OpenAL.

    The section is cut from ios32/SettingsSections.swift, and the enum, the
    reading of the saved setting, choose() and the reset's line from
    ios32/SettingsModel.swift, and drawn in a List by Mac Catalyst's SwiftUI
    over a stand-in for UserDefaults: with nothing saved, with 0, with 1, and
    with 1 and then the reset. The segmented control is read for which
    segment is shown chosen, and the model for what a launch hands the
    runtime.
    """
    print("\nthe audio picker shows OpenAL when nothing is saved")
    view = launcher_view()
    model = launcher_model()
    try:
        enum = model[model.index("enum AudioBackend: Int, CaseIterable, Identifiable {"):]
        enum = enum[:enum.index("\n}\n") + 3]
        runs = model[model.index("extension AudioBackend {"):]
        runs = runs[:runs.index("\n}\n") + 3]
        init = re.search(r"(?m)^        audioBackend = Self\.saved\(Self\.audioBackendKey, or: \.\w+\)$", model).group(0)
        reset = re.search(r"(?m)^        choose\(audioBackend: \.\w+\)$",
                          _swift_member(model, "    func resetSettings() {")).group(0)
        saved = _swift_member(model, "    static func saved<T: RawRepresentable>")
        choose = _swift_member(model, "    func choose(audioBackend: AudioBackend) {")
        section = _swift_member(view, "    private var audioBackendSection: some View {")
    except (ValueError, AttributeError):
        check("the section, the enum and the model's reading are where the cut looks for them", False, True)
        return
    source = (_AUDIO_PICKER_DRIVER.replace("//@@ENUM@@", enum + runs).replace("//@@INIT@@", init)
              .replace("//@@SAVED@@", saved).replace("//@@CHOOSE@@", choose).replace("//@@RESET@@", reset)
              .replace("//@@SECTION@@", section))
    why, lines = _run_catalyst_driver("AudioPickerProbe", source)
    if why.startswith("there is no window server"):
        print(f"  \033[33mskip\033[0m {why}")
        return
    check("the driver runs", why, "")
    if why:
        return
    check("OpenAL shown chosen and run with nothing saved, with 0 saved and after the reset; AVAudioEngine with 1; "
          "AVAudioEngine drawn first",
          lines,
          ['nothing saved | ["AVAudioEngine", "OpenAL"] | shown OpenAL | runs openAL',
           '0 saved | ["AVAudioEngine", "OpenAL"] | shown OpenAL | runs openAL',
           '1 saved | ["AVAudioEngine", "OpenAL"] | shown AVAudioEngine | runs engine',
           '1 saved, then reset | ["AVAudioEngine", "OpenAL"] | shown OpenAL | runs openAL'])
    check("...and its segments are the cases, by the case and not by the saved number",
          ("                ForEach(AudioBackend.allCases, id: \\.self) { Text($0.label).tag($0) }\n" in section,
           "    var id: Int { rawValue }\n" in enum), (True, True))


# The reasons an app may give for each kind of API whose use it must explain, as Apple's documentation
# lists them (NSPrivacyAccessedAPITypeReasons, read on 2026-12-22), less the two that only a third-party
# SDK's own manifest may give (0A2A.1 and C56D.1, for an SDK's wrapper around the API).
_REQUIRED_REASONS = {
    "NSPrivacyAccessedAPICategoryFileTimestamp": {"DDA9.1", "C617.1", "3B52.1"},
    "NSPrivacyAccessedAPICategorySystemBootTime": {"35F9.1", "8FFB.1", "3D61.1"},
    "NSPrivacyAccessedAPICategoryDiskSpace": {"85F4.1", "E174.1", "7D9E.1", "B728.1"},
    "NSPrivacyAccessedAPICategoryActiveKeyboards": {"3EC4.1", "54BD.1"},
    "NSPrivacyAccessedAPICategoryUserDefaults": {"CA92.1", "1C8F.1", "AC6B.1"},
}

# What in a binary is a use of each kind, from the APIs the same documentation lists for it
# (NSPrivacyAccessedAPIType): the C functions and Foundation's keys by the symbols the binary imports,
# and the methods by their selectors. getattrlist and its kin are of two kinds, as Apple lists them.
_REQUIRED_REASON_SYMBOLS = {
    "NSPrivacyAccessedAPICategoryFileTimestamp": {
        "_stat", "_fstat", "_fstatat", "_lstat", "_getattrlist", "_getattrlistbulk", "_fgetattrlist",
        "_getattrlistat", "_NSFileCreationDate", "_NSFileModificationDate", "_NSURLContentModificationDateKey",
        "_NSURLCreationDateKey"},
    "NSPrivacyAccessedAPICategorySystemBootTime": {"_mach_absolute_time"},
    "NSPrivacyAccessedAPICategoryDiskSpace": {
        "_statfs", "_statvfs", "_fstatfs", "_fstatvfs", "_getattrlist", "_fgetattrlist", "_getattrlistat",
        "_NSFileSystemFreeSize", "_NSFileSystemSize", "_NSURLVolumeAvailableCapacityKey",
        "_NSURLVolumeAvailableCapacityForImportantUsageKey",
        "_NSURLVolumeAvailableCapacityForOpportunisticUsageKey", "_NSURLVolumeTotalCapacityKey"},
    "NSPrivacyAccessedAPICategoryActiveKeyboards": set(),
    "NSPrivacyAccessedAPICategoryUserDefaults": {"_OBJC_CLASS_$_NSUserDefaults"},
}
_REQUIRED_REASON_SELECTORS = {
    "NSPrivacyAccessedAPICategoryFileTimestamp": {"fileModificationDate"},
    "NSPrivacyAccessedAPICategorySystemBootTime": {"systemUptime"},
    "NSPrivacyAccessedAPICategoryDiskSpace": set(),
    "NSPrivacyAccessedAPICategoryActiveKeyboards": {"activeInputModes"},
    "NSPrivacyAccessedAPICategoryUserDefaults": set(),
}


@tier("anywhere")
def check_the_privacy_manifest_gives_an_apps_reasons() -> None:
    """ios32/PrivacyInfo.xcprivacy tracks nobody, collects nothing, and names each kind of API once, with reasons an app may give for it.

    App Store Connect refuses a build that uses an API of one of these kinds
    (file timestamps, the time since boot, the room left on the disk, the
    active keyboards, the user defaults) unless the app's privacy manifest
    names the kind with a reason Apple lists for it. The launcher tracks
    nobody and collects nothing about the person: what a guest app sends is
    that app's, to its own servers. Its reasons are what it does: the
    timestamps of files in its container (C617.1), of a file the person
    opened in it (3B52.1) and of its own executable, shown as when it was
    built (DDA9.1); the time since boot, for the time between two of its own
    events (35F9.1); the room left, which a guest asks before it writes what
    it downloads (E174.1); and its own defaults (CA92.1). Which kinds the
    binary uses is the local check after this one.
    """
    print("\nthe privacy manifest gives an app's reasons")
    manifest = plistlib.load(open(ROOT / "ios32/PrivacyInfo.xcprivacy", "rb"))
    check("no tracking, no tracking domains, no data collected",
          (manifest.get("NSPrivacyTracking"), manifest.get("NSPrivacyTrackingDomains"),
           manifest.get("NSPrivacyCollectedDataTypes")), (False, [], []))
    kinds = manifest.get("NSPrivacyAccessedAPITypes", [])
    named = [k.get("NSPrivacyAccessedAPIType") for k in kinds]
    check("...each kind of API one of Apple's, and named once",
          ([n for n in named if n not in _REQUIRED_REASONS], len(named) == len(set(named))), ([], True))
    check("...each with a reason, and every reason one an app may give for that kind",
          [(k.get("NSPrivacyAccessedAPIType"), r) for k in kinds
           for r in (k.get("NSPrivacyAccessedAPITypeReasons") or [None])
           if r not in _REQUIRED_REASONS.get(k.get("NSPrivacyAccessedAPIType"), set())], [])


def _built_launchers(configuration: str = "*") -> list[Path]:
    """The launcher apps Xcode built under build/ -- build/xcode, or a DerivedData of their own there -- newest
    first; of one configuration and platform where `configuration` names its products directory
    ("Release-iphone*": Release, for the simulator or a device, and not Release-JIT)."""
    found = [p for p in (ROOT / "build").glob(f"*/Build/Products/{configuration}/ios32.app")
             if (p / "ios32").is_file()]
    return sorted(found, key=lambda p: (p / "ios32").stat().st_mtime, reverse=True)


# local: it reads the launcher Xcode built, which a CI runner does not build.
@tier("local")
def check_the_built_launcher_uses_the_kinds_its_privacy_manifest_names() -> None:
    """The newest launcher Xcode built uses an API of each kind its privacy manifest names and of no other, and carries the manifest as the tree has it.

    A kind the binary uses and the manifest does not name is a build App
    Store Connect refuses; a kind named and not used is a reason given for
    nothing. What the binary uses is what it imports -- the C functions,
    Foundation's keys, the NSUserDefaults class -- and the selectors among its
    strings, the bridge's tables of a guest's selectors included, since they
    are in the binary that is sent. A Debug build keeps its code in
    ios32.debug.dylib, which is read with the executable.
    """
    print("\nthe built launcher uses the kinds its privacy manifest names")
    apps = _built_launchers()
    if not apps:
        print("  \033[33mskip\033[0m no launcher built under build/ (build/xcode, or a DerivedData there)")
        return
    app = apps[0]
    imported: set[str] = set()
    words: set[str] = set()
    for binary in (app / "ios32", app / "ios32.debug.dylib"):
        if not binary.is_file():
            continue
        names = subprocess.run(["xcrun", "nm", "-u", "-j", str(binary)], capture_output=True, text=True,
                               check=True).stdout.split()
        imported |= {n.removesuffix("$INODE64") for n in names}
        words |= set(subprocess.run(["strings", "-a", str(binary)], capture_output=True, text=True,
                                    check=True).stdout.split("\n"))
    used = sorted(kind for kind in _REQUIRED_REASONS
                  if imported & _REQUIRED_REASON_SYMBOLS[kind] or words & _REQUIRED_REASON_SELECTORS[kind])
    manifest = plistlib.load(open(ROOT / "ios32/PrivacyInfo.xcprivacy", "rb"))
    named = sorted(k.get("NSPrivacyAccessedAPIType") for k in manifest.get("NSPrivacyAccessedAPITypes", []))
    check(f"{app.relative_to(ROOT)}: the kinds of API it uses are the kinds the manifest names", used, named)
    carried = app / "PrivacyInfo.xcprivacy"
    check("...and it carries the manifest, byte for byte the tree's",
          carried.is_file() and carried.read_bytes() == (ROOT / "ios32/PrivacyInfo.xcprivacy").read_bytes(), True)


# local: it reads the launcher Xcode built, which a CI runner does not build, and the simulator runtime's shared
# cache, which a runner has not installed.
@tier("local")
def check_the_launcher_names_of_apples_only_what_the_record_lists() -> None:
    """The newest launcher built in Release-JIT names, of Apple's names that the SDK does not declare, those tests/data/apple-nonpublic-names.txt lists and no others, each where the record says it is.

    Purple Emulator adds no use of an API Apple does not publish, and puts
    one it has in a public API's terms where a public API does the same
    (AGENTS.md). A name that comes fails this: a new use, to be looked at
    before it stays. A name that goes fails it too, until the record is
    written again (tools/nonpublic.py record), so that what was replaced is
    in the diff of the commit that replaced it. So does a name listed as
    noise that the launcher no longer has. Which names count, and what the
    count cannot see, is tools/nonpublic.py's to say; the build held is the
    published one, the .ipa's -- Release-JIT, with the JIT and without the
    crawler, as tools/make_ipa.sh builds it -- which the record was made
    from.
    """
    from tools import nonpublic
    print("\nthe launcher names of Apple's only what the record lists")
    apps = nonpublic.published_launchers()
    if not apps:
        print("  \033[33mskip\033[0m no launcher built in Release-JIT under build/ (tools/make_ipa.sh)")
        return
    app = apps[0]
    why = nonpublic.not_the_published(app)
    if why:
        print(f"  \033[33mskip\033[0m {app.relative_to(ROOT)} is not the published build: {why}")
        return
    said = nonpublic.survey(app)
    if isinstance(said, str):
        print(f"  \033[33mskip\033[0m {said}")
        return
    found, matched, public_from, apple_from = said
    recorded = nonpublic.read_record()
    made_with = f"The SDK: {public_from}. The runtime: {apple_from}."
    if f"# {made_with}" not in nonpublic.RECORD.read_text():
        print(f"  (the record was made with another SDK or runtime than this Mac's -- {made_with} -- which can "
              "move a name in or out of it with no change to the code)")
    check(f"{app.relative_to(ROOT)}: the names, and where each is, are the record's ({len(recorded)})",
          nonpublic.differences(found, recorded), [])
    check("...and every name the noise list has is one the launcher has",
          sorted(set(nonpublic.noise()) - matched), [])


@tier("anywhere")
def check_every_purpose_string_is_said_in_japanese() -> None:
    """Each purpose string the launcher carries is in ios32/InfoPlist.xcstrings in its English and in Japanese of its own.

    A device asks the person with the string of their language, and the
    launcher's other words are Japanese: a key Xcode only extracted keeps its
    English under ja, marked new, and a Japanese phone asks in English. So
    each NS...UsageDescription is written by hand, as the camera's is: en the
    build setting's or Info.plist's words, ja words of its own, both
    translated.
    """
    print("\nevery purpose string is said in Japanese")
    info = launcher_info()
    keys = sorted(k for k in info if k.endswith("UsageDescription"))
    strings = json.loads((ROOT / "ios32/InfoPlist.xcstrings").read_text())["strings"]

    def said(key: str, language: str) -> tuple:
        unit = strings.get(key, {}).get("localizations", {}).get(language, {}).get("stringUnit", {})
        return unit.get("state"), unit.get("value")

    check("the launcher carries purpose strings", len(keys) > 0, True)
    check("...each in English as it carries it and in Japanese of its own, both translated",
          [k for k in keys
           if not (said(k, "en") == ("translated", info[k]) and said(k, "ja")[0] == "translated"
                   and said(k, "ja")[1] and said(k, "ja")[1] != info[k])], [])
    # One sentence each, all of one form: who is asking and what for, and
    # nothing a person has to read past to get to the buttons.
    ja_form = re.compile(r"起動したアプリが、[^。]+しようとしています。")
    en_form = re.compile(r"An app you launched is trying to [^.]+\.")
    check("...each one sentence: 起動したアプリが、…しようとしています。 and An app you launched is trying to ….",
          [k for k in keys
           if not (ja_form.fullmatch(said(k, "ja")[1] or "") and en_form.fullmatch(said(k, "en")[1] or ""))], [])


# How PRIVACY.md names each permission the launcher may ask for, in its English and its Japanese.
_PERMISSIONS_IN_THE_POLICY = {
    "NSCameraUsageDescription": ("the camera", "カメラ"),
    "NSMicrophoneUsageDescription": ("the microphone", "マイク"),
    "NSLocationWhenInUseUsageDescription": ("your location while the app is in use", "使用中の位置情報"),
    "NSPhotoLibraryAddUsageDescription": ("adding pictures to your photo library", "写真ライブラリへの追加"),
    "NSBluetoothAlwaysUsageDescription": ("Bluetooth", "Bluetooth"),
    "NSLocalNetworkUsageDescription": ("the local network", "ローカルネットワーク"),
    "NSFaceIDUsageDescription": ("Face ID", "Face ID"),
}


@tier("anywhere")
def check_the_privacy_policy_is_opened_from_the_settings_and_names_what_is_asked_for() -> None:
    """PRIVACY.md, in English and Japanese, is opened from Settings at the repository's address, gives that repository's issues as the contact, and names every permission the launcher carries.

    App Review asks for a privacy policy that is reachable from inside the app
    and says what the app asks for. The policy is PRIVACY.md, and the address
    Settings opens is where GitHub shows it -- the address App Store Connect is
    given too. A permission the launcher comes to carry is one its policy has
    to name, in both its languages; one this check does not know fails until
    it is named here and there.
    """
    print("\nthe privacy policy is opened from the settings and names what is asked for")
    policy = read_source("PRIVACY.md")
    english, _, japanese = policy.partition("\n## 日本語\n")
    view = read_source("ios32/LauncherView.swift")
    found = re.search(r'static let privacyPolicyAddress = "([^"]+)"', view)
    address = found[1] if found else ""
    repository = address.removesuffix("/blob/main/PRIVACY.md")
    check("Settings opens PRIVACY.md where GitHub shows it, from a link named 'Privacy Policy'",
          (address.startswith("https://github.com/"), address.endswith("/blob/main/PRIVACY.md"),
           'Link("Privacy Policy", destination: address)' in view), (True, True, True))
    check("...a name that is in the catalog, in Japanese too",
          catalog_words().get("Privacy Policy"), "プライバシーポリシー")
    check("the policy is in both languages, and gives the repository's issues as the contact in each",
          (bool(japanese), f"{repository}/issues" in english, f"{repository}/issues" in japanese), (True, True, True))

    def permissions(text: str, heading: str) -> str:
        part = text[text.find(heading):]
        return " ".join(part[:part.find("\n### ", 1)].split())

    said_en = permissions(english, "### Permissions")
    said_ja = permissions(japanese, "### 権限")
    carried = sorted(k for k in launcher_info() if k.endswith("UsageDescription"))
    check("...and it names every permission the launcher carries, in both languages",
          [k for k in carried if k not in _PERMISSIONS_IN_THE_POLICY
           or _PERMISSIONS_IN_THE_POLICY[k][0] not in said_en or _PERMISSIONS_IN_THE_POLICY[k][1] not in said_ja], [])
    check("README.md says where the policy is", "[PRIVACY.md](PRIVACY.md)" in read_source("README.md"), True)


_CRAWLER_FILES = ("CrawlTouch.h", "CrawlTouch.m", "GuestCrawler.swift")


def _named_outside_the_crawler(text: str) -> list[str]:
    """The lines of a launcher source that name the crawler (GuestCrawler, Ios32CrawlTouch, CrawlTouch.h) other
    than in a comment or under `#if IOS32_CRAWLER`."""
    # Each open #if, as whether the lines under it are the crawler's: its own condition, the other side of
    # its negation, and neither for any other.
    out, levels = [], []
    for line in text.split("\n"):
        code = re.sub(r"//.*", "", line).strip()
        if re.match(r"#if\b", code):
            levels.append({"#if IOS32_CRAWLER": "crawler", "#if !IOS32_CRAWLER": "without"}.get(code, "other"))
        elif code.startswith("#else") and levels:
            levels[-1] = {"crawler": "without", "without": "crawler"}.get(levels[-1], "other")
        elif code.startswith("#endif") and levels:
            levels.pop()
        elif re.search(r"\b(GuestCrawler|Ios32CrawlTouch)\b|CrawlTouch\.h", code) and "crawler" not in levels:
            out.append(code)
    return out


@tier("anywhere")
def check_the_crawler_is_built_only_when_asked_for() -> None:
    """The crawler is in a build only with IOS32_CRAWLER=1, which no configuration sets; asked for a crawl, a build without it says so, and the crawl stops there.

    The crawler presses with UIKit's private setters (CrawlTouch.m), names
    App Review's static check finds in a binary, and it is a tool of the
    compatibility survey and not of the app a person runs. So every
    configuration sets IOS32_CRAWLER to 0 and leaves its three files out
    under it, as the JIT's number leaves JIT.xcstrings out; the Swift is
    handed the compilation condition, and every C and Objective-C file the
    macro, made of the same number; and no other file names the crawler but
    under `#if IOS32_CRAWLER`. `xcodebuild ... IOS32_CRAWLER=1` builds it in.
    A build without it logs one line when IOS32_CRAWL asks it for a walk,
    and tools/compat/crawl.py stops the survey at that line rather than wait
    out the boot timeout app after app.
    """
    print("\nthe crawler is built only when asked for")
    from tests.checks.jit import _project_settings
    project = (ROOT / "ios32.xcodeproj/project.pbxproj").read_text()
    settings = _project_settings(project)
    check("every configuration sets IOS32_CRAWLER to 0 and leaves the crawler's three files out under it, and the "
          "Swift's condition is made of the same number",
          {name: (block.get("IOS32_CRAWLER"), block.get("IOS32_CRAWLER_NOT_BUILT_0"),
                  "IOS32_CRAWLER_NOT_BUILT_1" in block, block.get("IOS32_CRAWLER_SWIFT_1"),
                  "IOS32_CRAWLER_SWIFT_0" in block,
                  "$(IOS32_CRAWLER_NOT_BUILT_$(IOS32_CRAWLER))" in block.get("EXCLUDED_SOURCE_FILE_NAMES", ""),
                  "$(IOS32_CRAWLER_SWIFT_$(IOS32_CRAWLER))" in block.get("SWIFT_ACTIVE_COMPILATION_CONDITIONS", ""))
           for (level, name), block in settings.items() if level == "project"},
          {name: ("0", '"' + " ".join(_CRAWLER_FILES) + '"', False, "IOS32_CRAWLER", False, True, True)
           for name in ("Debug", "Release", "Release-JIT")})
    check("...no target overrides it, and every C and Objective-C file is handed it as the macro",
          ([name for (level, name), block in settings.items() if level == "target" and "IOS32_CRAWLER" in block],
           project.count('\t\t\t\t\t"IOS32_CRAWLER=$(IOS32_CRAWLER)",\n'), project.count("GCC_PREPROCESSOR_DEFINITIONS")),
          ([], 3, 3))
    sources = sorted(p for p in (ROOT / "ios32").iterdir()
                     if p.suffix in (".swift", ".m", ".h") and p.name not in _CRAWLER_FILES)
    check("...and nothing outside its files names it but under #if IOS32_CRAWLER",
          {p.name: lines for p in sources if (lines := _named_outside_the_crawler(p.read_text()))}, {})
    model = read_source("ios32/LauncherModel.swift")
    crawl = read_source("tools/compat/crawl.py")
    said = re.search(r'NO_CRAWLER = "([^"]+)"', crawl)
    check("a build without it says so in the words tools/compat/crawl.py stops the survey at",
          (bool(said) and said[1] in model, "    #if !IOS32_CRAWLER\n" in model,
           'if NO_CRAWLER in said:\n                end = "no-crawler"' in crawl,
           'if end == "no-crawler":\n        raise SystemExit(' in crawl), (True, True, True, True))
    check("...and the survey's notes say how it is built in",
          "`IOS32_CRAWLER=1`" in read_source("docs/compat-survey.md"), True)
