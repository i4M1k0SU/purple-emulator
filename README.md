# Purple Emulator

Purple Emulator runs 32-bit (armv7) iOS apps on a current iPhone or iPad, and
in the iOS Simulator. It is a launcher app: you give it an old app's `.ipa`, it
converts the app once, and from then on it starts the app like any other.

Its code name is ios32, which the repository's directories, the Xcode project
and its schemes, the build products and the identifiers keep; on the home
screen the app is called Purple Emu.

Today's devices cannot execute 32-bit ARM code, and a stock iPhone will not run
machine code an app generates for itself, so the guest's code is translated
ahead of time into an intermediate form and interpreted. What the guest calls
is not reimplemented: its Objective-C messages, C calls, OpenGL ES and audio go
to the real frameworks on the device, marshalled across the 32/64-bit
boundary. Only APIs that have been removed, or that now behave differently, get
shims of their own.

## How it works

**Conversion.** An added app is converted on the device into an `.i32` image.
The converter -- Rust (`rust/crates/ios32-macho`, `ios32-lower`,
`ios32-image`, driven by `ios32-core`'s build, one call a conversion:
`ios32_image_build`) -- reads the Mach-O, takes its 32-bit ARM slice,
separates code from data by recursive descent from `LC_FUNCTION_STARTS`, lowers
every instruction to a fixed-size IR record, and gives every import a trap
address that names it. Libraries the app carries beside its executable -- a
Swift runtime, an embedded framework -- are converted the same way.
The bundle is left as it was: `Documents/apps/X.app`'s image is
`Documents/images/X_app/guest.i32`, with `source.plist` recording the SHA-256
of the executable it was built from, and its libraries' images are kept once
in `Documents/images/lib` as `NAME-DIGEST.i32` and linked from
`images/X_app/Frameworks`; an entry no app links any more is removed. Mod
dylibs are converted into `images/mods/<id>`, and the libraries the launcher
ships into `images/system`. An image is kept compressed, at about a fifth of
its size, and expanded into a file of its own while the app runs. `images` is
excluded from backup. An image whose
format or lowering is older than the host's, or whose bundle has since been
replaced, is converted again.
`tools/m32/` is the Python original of the converter and still the reference;
the tests hold the two to byte-identical images.

**Execution.** The guest gets a 4 GiB window of its own, so a guest address is
one add away from a host address. The IR is interpreted: every instruction a
guest runs is run by the Rust interpreter (`rust/crates/ios32-interpreter`), and
there is no other. The C++ that owns its state (`core/src/interpreter.cpp`)
answers what only the host can -- a system call, a call's arrival at an
import the bridge answers -- and, while a debug facility (a trace, a watch,
the profile) is armed, does the fetching itself and hands the Rust one
instruction at a time. An import whose answer is the guest's registers and
memory alone -- libm, OSAtomic, the C string functions, libgcc's helpers --
is answered by the Rust loop itself where the guest calls it
(`ios32-interpreter`'s `imports.rs`), and has no other body.
A few library functions that are slow only because they are interpreted --
stb_image's zlib decoder is the first -- are answered by host code instead,
matched by name at conversion. The static recompiler (`tools/m32/recompiler.py`,
guest code to C) is linked only into the macOS harness, where it is the
interpreter's second opinion.

**The bridge.** It is thunk-based (winevdm-shaped), not HLE (touchHLE-shaped).
Native objects reach the guest as handles in a reserved, unmapped range; a
message's arguments are converted according to the native method's type
encoding; and the guest's own classes become real Objective-C classes whose
methods are trampolines into guest code. C imports are answered by hand-written
bridges for libSystem, OpenGL ES, OpenAL, CoreAudio and CoreGraphics, and by
bridges generated from the SDK headers.

**Graphics and audio.** OpenGL ES is answered on Metal by default: shaders are
translated from GLSL ES to Metal Shading Language, and ES 1.1's fixed-function
pipeline is reimplemented as shaders. The system's OpenGL ES is the other
choice in Settings. An audio unit's render callback runs on the guest's side and
its output is queued for CoreAudio's real-time thread, a slice at a time, and a
slice is not asked for while a guest thread the last one woke is still running:
the pump waits for that thread, with the turn lent, for at most a slice's
length (`IOS32_RENDER_SETTLE`, `IOS32_RENDER_SETTLE_WAIT`,
`m32run --renderwakes`); OpenAL runs on the system's OpenAL or on AVAudioEngine,
the second held to the first's answers call by call (`m32run --aldiff`) and to
what it makes heard -- place, distance, cones, pitch, Doppler -- scene by scene
(`m32run --alsound`, the process made inaudible first).

**Threads.** Each guest thread runs its own interpreter on a host thread of its
own. One lock covers the bridge's shared state and is let go while guest code
runs and while a framework call is in progress; guest mutexes really exclude.
The cooperative scheduler that ran one guest context at a time, kept for years
as the other arm of a switch, is gone (see [threads.md](docs/threads.md)).

**The Rust core.** The parts that only compute -- reading an `.ipa`, decoding
PVRTC, translating GLSL, reading a Mach-O and the parts of an image that only
compute, the ledger of guest memory, the lowering with the code map, the
interpreter, and a block JIT that runs under the interpreter's own run, in the
harness and in the app where it is built with `IOS32_JIT=1` -- are a Cargo
workspace under `rust/`, linked into the launcher and the harness as one
static library. The C++ around it owns the guest's memory and threads and
makes every call into the system. The C++ those parts were moved from is
deleted: the tag `cxx-last` is the last commit that has it -- the C++
interpreter went a stage later, with the commit that deleted
`core/src/interp/execute.cpp` -- and what each part answered is on record in
`tests/frozen/`.

[docs/architecture.md](docs/architecture.md) goes further, and links to the
rest.

## Status

Purple Emulator is a work in progress. The launcher adds, converts and runs apps on the
simulator and on a device, and how far a given app gets ranges from not
starting to playing through. Rather than a compatibility list, the repository
keeps the means of measuring that:

- [docs/compat-survey.md](docs/compat-survey.md): every app of a corpus read
  without running it, then launched and walked by the launcher's own crawler,
  then ranked worst first.
- `make census`: what each app under `apps/` imports that nothing answers.
- `make simd-census`: the VFP/NEON forms the apps' code reaches that the
  lowering refuses. Its last run found none.

Known limits:

- The executable must be decrypted and carry a 32-bit ARM slice. An App Store
  binary that is still encrypted, or one that is 64-bit only, is refused at
  conversion with a reason.
- Everything runs interpreted in the app as the scheme `ios32` builds it,
  which is the App Store's build: it has no JIT, and no recompiled code is
  shipped. The build with the block JIT in it is the scheme `ios32 JIT`
  (below), published as an unsigned .ipa, whose Settings (設定) have a JIT /
  インタプリタ row, JIT by default, wherever the process can run generated
  code -- on a phone, once a debugger has attached to it. The JIT runs on a
  phone that way (iOS 27, through StikDebug); what a set of apps makes of
  it against the interpreter is the next thing to find out.
- Apps whose servers are gone mostly stop at their first dialogue.
- Most performance figures in these notes were measured on a Mac or in the
  simulator rather than on a phone.

## Building and running

capstone and libffi are git submodules under `third_party/`, at the commits of
the releases the code is written against (capstone 5.0.9, libffi 3.8.3), and
are built from their source by the Makefile -- for the Mac, the simulator and a
device alike, one release one way -- into `build/third_party/`. A clone needs
them checked out once, before anything is built:

```bash
git submodule update --init      # or clone with --recurse-submodules
```

### The launcher

`ios32.xcodeproj` is the only build of the launcher; the Makefile builds host
tools only. Open the project and run the `ios32` scheme on a simulator or a
device. On the home screen the app is called Purple Emu. From the command line,
for a simulator whose UDID is `SIM`:

```bash
xcodebuild -project ios32.xcodeproj -scheme ios32 -configuration Debug \
    -destination 'platform=iOS Simulator,id=SIM' -derivedDataPath build/xcode build
xcrun simctl install SIM build/xcode/Build/Products/Debug-iphonesimulator/ios32.app
```

capstone and libffi are built for arm64 only, so the simulator has to be an
arm64 one.

For a device, name your team in `ios32/Signing.local.xcconfig`
(`DEVELOPMENT_TEAM = ...`), which git ignores: the project names none, and
every configuration reads it through `ios32/Signing.xcconfig`. The target
asks for the extended virtual addressing entitlement
(`ios32/ios32.entitlements`): the guest's 4 GiB window, and what a run of
several apps leaves mapped, need more address space than an app is otherwise
given. The build runs `make build/generated_bridges.checked` from a script phase, so
it needs the repository's Makefile and a `python3`; builds capstone and libffi
for the SDK at hand from another (Build capstone and libffi, which is
`make third-party-iphoneos` or `third-party-iphonesimulator`), so it needs the
submodules checked out; and builds the Rust core with `cargo` from a third
(Build the Rust core), so it needs the Rust toolchain under Requirements.

### The two builds

The app is built two ways, and for now published one way: the .ipa.

| | scheme | configuration | what it is |
| --- | --- | --- | --- |
| the App Store's | `ios32` | Debug to run, Release to archive | no JIT, and nothing of one: everything is interpreted |
| the .ipa | `ios32 JIT` | Release-JIT | the block JIT, where a debugger has attached |

The difference is one build setting, `IOS32_JIT`: 0 in Debug and Release,
and 1 in Release-JIT, which is Release with that number and nothing else.
With it the build compiles the JIT's two C++ files and the interpreter's
branch to it, and links the Rust library made with the Cargo feature `jit`,
which is built apart in `build/rust-jit`. Without it the app has no symbol
of the JIT, never asks the system for memory to run code from, its
Settings have no row for an engine, and nothing in its bundle names
StikDebug or asks the system about it. Settings' Build row says which
commit a build came from, and a build with the JIT ends the hash with
`-JIT`.

*The App Store's* is an archive of the scheme `ios32` (Product > Archive,
or `xcodebuild -scheme ios32 archive`), signed and uploaded as any app is.
It is not submitted for now. App Review takes an app that uses Apple's
published APIs and no other, and the launcher still uses some that the
SDK does not declare, where nothing published does the same (AGENTS.md,
"APIs Apple does not publish"); an app that runs other apps' code is a
question of its own besides. The scheme, its configuration and the
maintainer's permission for the App Store (License, below) stay as they
are.

*The .ipa* is one command:

```bash
tools/make_ipa.sh
```

It builds the scheme `ios32 JIT` for a device with nothing signing it
(`-destination 'generic/platform=iOS' CODE_SIGNING_ALLOWED=NO`), puts
`ios32.app` in a `Payload` directory and zips it, named after the version
and the build number the bundle carries and the commit:
`build/ipa/PurpleEmulator-<version>-build<number>-jit-<commit>.ipa`, or
`...-<commit>-dirty.ipa` from a tree with edits in it, with its SHA-256
beside it in the same name and `.sha256`. Everything it makes is under
`build/`.

Continuous integration runs the same command
(`.github/workflows/release.yml`, on macOS): for a tag `v<version>`, which has
to be the version the project gives the app (`MARKETING_VERSION`), and
whenever somebody runs the workflow by hand (Actions > release > Run
workflow). Each run keeps the .ipa and its SHA-256 among the run's
artifacts, and beside them the add-on for a jailbroken device
([docs/addon.md](docs/addon.md)), which has the same version; a tag's also go
into a draft release of the tag, which the maintainer reads and publishes. To release a version: set
`MARKETING_VERSION` in the project, commit, and push the tag
`v<version>` on that commit. From Xcode the
same build is the scheme `ios32 JIT`; its Run has "Debug executable" off,
and is to keep it off, because on iOS 26 and later Xcode's own debugger is
a debugger attached that cannot answer what the app asks of one (below).
On the command line `IOS32_JIT=1` added to a build of the scheme `ios32`
is the build with the JIT too.

Whoever installs the .ipa needs two things:

- A sideloader that signs it for development -- with a development
  certificate and profile of their own Apple ID, as AltStore and SideStore
  do. That signature gives the copy
  `get-task-allow`, without which no debugger can attach to it and its JIT
  never runs: Settings then show no 実行方式 section at all and everything is
  interpreted, as in the App Store's build. The app also asks for the
  extended virtual addressing entitlement (`ios32/ios32.entitlements`); the
  unsigned .ipa carries no entitlements, so it is the signer's to grant.
- StikDebug, on the phone, with its `universal.js` script on iOS 26 and
  later.

A build with the JIT has a row under 実行方式 in Settings (設定), JIT /
インタプリタ, with JIT chosen, which can be changed where the process's JIT
is ready; an app
launched from then on runs in what the row says, and the launch says which
engine ran, and why, on the line `ios32: engine: ...`; where a session that
ran in the JIT ends, the line `ios32: <bundle id>'s JIT is gone with its
image: ...` says what share of the guest's instructions ran in compiled
blocks, how long the blocks were, how many of them were entered from
another block by a link or from its way out by a register, how often the
cache in front of the blocks missed, and what the interpreter ran for it
and why ([docs/debugging.md](docs/debugging.md) says how to read both). `IOS32_ENGINE=jit|interpreter` in
the environment beats the row, and `IOS32_JIT_LINKS=0` has the JIT link no
block to another and keep no table of arrivals, for comparing.

On a phone, a process runs code it generated only after a debugger has
attached to it. So a build with the JIT for a device, signed for
development (which is what gives it `get-task-allow`), is used like this:

1. Install it and open it. Under 実行方式, Settings show JIT / インタプリタ
   with インタプリタ chosen and greyed, and apps run interpreted meanwhile;
   the line under it says StikDebug 経由でこのアプリを起動すると「JIT」を選択
   できます (Start this app through StikDebug and “JIT” can be chosen).
2. Press the button under the picker, StikDebug を起動する (Open
   StikDebug). It opens StikDebug with a request to attach to this
   very process (`stikdebug://enable-jit?bundle-id=...&pid=...`, and on iOS
   26 and later `&script-name=universal.js`: the script that answers an
   app's request to have its JIT memory prepared, which the app makes as soon
   as it sees the debugger; StikDebug is then sent away by the app itself).
   The button is there only while JIT is waiting and only where StikDebug
   is installed; without it, attach StikDebug to Purple Emu from StikDebug's
   own list, which comes to the same.
3. Back in the app the button has gone and the picker can be changed, with
   JIT chosen unless インタプリタ was, and nothing relaunched. Apps launched
   from then on run in the JIT. The same happens whatever enabled JIT: the
   row follows what the process can do, not what was pressed.

`Documents/ios32.log` says each step as it is taken
(`ios32: JIT on this device: ...`, `ios32: JIT: ...`), so a log that stops
short says where. Do not run such a build under Xcode's own debugger on
iOS 26 and later: it is a debugger attached, it is asked, and it stops
there and answers nothing -- which is why the scheme `ios32 JIT` runs with
none. In a copy that is not signed for development the row is absent and
everything is interpreted, as in a build without the JIT.

The apps are a grid of icons. To add one, press 編集 (Edit) and then ＋
(追加, Add) and pick an `.ipa` or a `.app`, or open an `.ipa` from the Files
app or a share sheet. An app arrives without an image, and is converted the
first time it is opened. A long press on an icon (a firm press on a phone
with 3D Touch) opens its menu, and a finger kept on the icon a second after
the menu has come up -- a second and a half from the touch -- closes the
menu and puts the grid in edit mode, as the home screen does; there, each
icon has a badge that deletes it, asking whether the app's settings and other
data go with it (アプリ本体のみ削除 or すべて削除). A tap anywhere off the
icons, or going to Settings (設定), ends edit mode, as 完了 (Done) does. Over
a running app, the ✕ asks whether to stop it (終了) or restart it (再起動);
where it lies over the app's picture, or over a screen of the system's that
the app opened and that reaches its corner, such as the camera, it is
pressed by a hold of two seconds, so a tap there is still the app's or the
screen's. On the iPhone Duo closed, and open and turned, the ✕ is in the
system's vertical bar beside the app, where the ＋ is while editing; open and
upright, it is at the right end of the launcher's bar in the status bar's
row above the app, with nothing else of the launcher's there; and a tap
there asks, a notice the app has up included. A restart goes straight to the launch screen and its progress
bar, without the list. A running app turns with the device where it said it
would on a device of its own day -- between the two landscapes for any
landscape app, upside down only on an iPad -- and one that starts upright
and names a landscape is turned to the way the device is held as soon as it
has launched
([docs/uikit.md](docs/uikit.md), "A device turned after the launch"). Files that stand in for an app's own go in
`Documents/mods/<bundle id>/` — `app` for the bundle,
`Documents` and `Library` for the guest's own directories, `dylib` for a
MobileSubstrate tweak ([docs/findings-tweaks.md](docs/findings-tweaks.md)). The
directory is made from the app's long-press menu (Create mod folder /
modディレクトリを作成); a launch never makes it. A guest's own files are in
`Documents/data/<bundle id>/Documents` and `.../Library`, and its keychain in
`.../Keychain`; ones written by an older host under `documents`, `library` and
`Library/Keychain` are moved on the app's next launch.
The launcher's interface is in Japanese and English.

Settings (設定) can put three numbers over a running app (システム情報を表示):
`FPS: 60`, the pictures the app finished in a second; `CPU: 50%`, the
processor time the app used, with one core as 100% (time, so the same work reads
higher on the efficiency cores or at a low clock); and `GPU: 50%`, the share of
the time the GPU spent on what the Metal renderer handed it, from Metal's own
times -- no GPU line at all under OpenGL ES, where nothing an app may ask says
what it spent. One
line at the top left of an upright screen, three at the bottom right of a
turned one, sampled twice a second and not at all while the switch is off. The
log says which host thread spent that processor time, every ten seconds of a
running app (`ios32: cpu: 58.2% of a core over the last 10.0 s ...; by thread:
main 21.4, guest thread 2 (0x...) 14.0, ...`), and what the process did
in them, since a share of the processor is time and not work: instructions
retired and cycles a second, the clock it ran at, the share of its time on
the performance cores and the processor's power (`...; the process: 1512.4 M
instructions and 688.9 M cycles a second, 2.20 instructions a cycle, 1.21 GHz
over its CPU time, ...`). See [docs/debugging.md](docs/debugging.md).

Diagnostics are environment variables, set in the scheme or passed to
`xcrun simctl launch` with a `SIMCTL_CHILD_` prefix: see
[docs/debugging.md](docs/debugging.md).

Settings end with ライセンス (Licenses): the app's own licence first (see
"License" at the end), then what the app is made of that someone else wrote,
each with its version and the licence it is used under, and its text a tap
away (below, "The licences"). A text is shown by its paragraphs, not by the
lines it was published in, and can be selected and copied as shown.

### The licences

What the licence screen lists is generated. `licenses/licenses.toml` has an
entry for the app's own licence, first -- `LICENSE-APPSTORE.md`,
`TRADEMARKS.md` and `LICENSE`, shown in that order -- and one for every part
of the app someone else wrote -- capstone and libffi, the submodules under
`third_party/`, the libxml2 the bundle ships as guest code, each crate of
`rust/Cargo.lock` that is not the workspace's, and the Rust standard library,
which `libios32_core.a` carries -- with its version, the licence it is used
under (for one offered under a choice, the one that asks least of an app that
ships it compiled, and why), what the app does with it and where its text is
read from. `tools/licenses.py` copies each text into `licenses/<id>.txt` and
writes them all into `ios32/LicenseTexts.swift`, which the app compiles as it
is: the project's `ios32` folder is synchronised with the file system, so
nothing in the project names the file. The standard library's notices are the
toolchain's, kept as text in `licenses/sources/rust-std/` -- 1.4 MB, 141
crates, most of it the same licences again -- and the tool narrows and
condenses them. Of the crates, it keeps those the app carries: the ones std
depends on in the library's own `Cargo.lock` that the toolchain's standard
library for `aarch64-apple-ios` and `-sim` has, at the versions that lock
pins (ten, in 1.100.1, where the notices also list the tools that make the
library's source, clap and regex, and other targets' crates, SGX's, UEFI's,
wasm's). The few the notices leave out -- addr2line, object, miniz_oxide and
what they use, the crates std's backtraces are read with -- are given from
the toolchain's own copy of their source, and every crate of that standard
library that std does not depend on is named in the manifest with why the
app does not carry it, so that one a new toolchain brings stops the tool.
Then each notice keeps its own lines, and a licence's standard text is
printed once: some 36 KB. The library's own terms and its in-tree files' are
kept whole, with the texts of the licences those files are under. libxml2's
`Copyright` file covers every file but those with a notice of their own; the
head comments of the ones the guest library is built from (dict.c, hash.c and
list.c) are copied from the release into `licenses/sources/libxml2/` and shown
after it. The libraries
and frameworks the project links from the SDK are iOS's own and need no
notice; the manifest lists them too, so that a new one is looked at.

When a dependency is added or updated -- a crate, a folder under
`third_party/`, a library in `ios32/GuestLibraries/`, a library or framework
in the project's link flags:

```bash
python3.14 tools/licenses.py           # what has no entry or is stale; exit 1 if anything is
$EDITOR licenses/licenses.toml         # an entry for anything new: the file's head says what one has
python3.14 tools/licenses.py --write   # copy the texts again and write ios32/LicenseTexts.swift
```

A crate's text is read from cargo's own copy of it (`~/.cargo/registry/src`),
which a build of the Rust core fetches, so run `make` (or build the app)
after changing `Cargo.lock` and before the tool; it fetches nothing itself.
It needs Python 3.11 or later, for `tomllib`. The suite fails while anything
is stale (`check_the_licenses_cover_what_the_app_is_made_of`), and while
`LICENSE` is not the GPL's text as the FSF publishes it, which is never
edited (the tool holds it to its MD5).

The standard library's notices are a release's. `rust-toolchain.toml` names
that release, not a channel that moves by itself, and the tool
asks `rustc --version` -- without letting rustup install anything -- and says
when `licenses/sources/rust-std/rustc-version.txt` is another release's;
where there is no rustc to ask, that one question is skipped. To move to
another, name it there and copy the
notices again from the toolchain, `$(rustc --print sysroot)/share/doc/rust/`,
and set the entry's `version`: `COPYRIGHT-library.html` as plain text into
`COPYRIGHT-library.txt`, `licenses/MIT.txt`, `Unicode-3.0.txt`,
`LLVM-exception.txt` and `BSD-2-Clause.txt` beside it, and
`rustc --version` into `rustc-version.txt`, then `--write`. The narrowing
reads the toolchain itself, as `rustc --print sysroot` names it: the standard
library under `lib/rustlib/<target>/lib/` for each target the entry's
`std_for` names, and the library's `Cargo.lock` and vendored crates under
`lib/rustlib/src/rust/library/`, which the `rust-src` component
`rust-toolchain.toml` names puts there. Without them, or with a crate there
that std does not depend on and the entry's `std_unlinked` does not name, the
tool says what is missing and makes nothing. The text has to
keep the layout the copy in the tree has -- the HTML's text, each notice's
file name a line of its own indented sixteen spaces, as a converter such as
`textutil -convert txt` gives it (the copy in the tree was converted outside
the repository, by a tool it does not record) -- and the tool says so when
it finds no crate or no notice in it.

### The macOS harness and the tests

```bash
make                     # the Rust core, then build/m32run, m32run-jit, glslc, pvrtc_check,
                         # the Metal checks, jit_state_check, gpu_time_check, system_info_check
                         # and compile_commands.json
make image               # the primary app (private/fixtures.toml) -> build/fixtures/primary.i32,
                         # checked against the Mach-O
make -j8 && python3.14 tests/run_tests.py
python3.14 tests/run_tests.py --only anywhere   # the checks that need no build and nothing of Apple's
python3.14 tests/run_tests.py --only mac        # the ones that need Xcode and `make`, and not apps/
```

`build/m32run IMAGE` loads an image and reports on it; `--run` runs the guest's
`main` against the real Objective-C runtime, which on macOS ends where the app
first needs UIKit, and `--no-bridge` stops at the first `objc_msgSend`. The test
suite holds the Python and Rust converters to byte-identical images and every
Rust part to its answers on record (`tests/frozen/`), runs the Rust core's own
checks (`make rust-check`), and checks the interpreter, the bridges and the
shader translator. Its local tier needs the app that plays the part `primary`
(below) under `apps/` and `make image` run once; other payloads under `apps/` are
used when present and skipped when not. Each check says which of three tiers it
needs -- anywhere (Python, capstone, git and the tree with its submodules), mac (Xcode and what
`make` builds) or local (the apps under `apps/` and what is made of them) --
and `--only` runs the checks of the tiers it names, failing one that reaches
past its own; CI (`.github/workflows/tests.yml`) runs anywhere on Linux and mac
on macOS. See docs/architecture.md, "The suite and where it runs".

Which app is which is not in the tree: apps/ is a person's own, and nothing
in the code, the checks or the Makefile names an app. A check asks for an app
by the part it plays -- `primary`, the one the image, m32run by hand and most
of the local checks are of; `categories`, one with Objective-C categories of
its own; and so on (`python3 -m tools.fixtures parts`) -- and the private
overlay's `fixtures.toml` says which bundle under `apps/` plays it:

```toml
# private/fixtures.toml
[primary]
bundle = "Name.app"       # apps/Name.app
executable = "Name"       # apps/Name.app/Name
```

The overlay is `private/` at the top of the tree, or the directory
`IOS32_PRIVATE` names. A part it does not name, or no overlay at all, is a
check skipped, and `make image` without an app says how to name one. The
overlay also keeps what is made of a person's apps: the images' manifest
(`make image-manifest`) and the census's report (`make census`). And it says
what the corpus tools under `tools/compat` never open, in `compat.toml`:
directories of archives known to be bad, and titles by their key in a survey
and their bundle identifier (`tools/compat/denied.py`). With no overlay
nothing is denied but what a tool's `--denied-under DIR` names; an overlay
that is there and cannot say -- no `compat.toml`, or one without its
`[denied]` table -- stops the tool before it opens anything, so a list that
failed to read never reads as an empty one.

```toml
# private/compat.toml
[denied]
under = ["/path/to/invalid/"]
keys = ["a-key-in-the-survey"]
identifiers = ["com.example.title"]
```

Other targets:

```bash
make image APP=apps/X.app/X IMAGE=build/X.i32  # another app's image
make analyze | isa | closure       # feasibility, instruction forms, reachable imports of APP
make apps                          # an image for every bundle under apps/, in build/apps/
make recorded-image                # the image the frozen records name: the staged app as their commit lowered it (make apps makes it too)
make census | simd-census | gl-census   # what the apps ask for that nothing answers
make recompiler-mac && make RECOMPILER=1   # translate the guest to C and link it into m32run
make generate-bridges              # regenerate core/src/bridge/generated_bridges.mm (slow)
python3 tools/gl_entries.py --write   # the GL bridge's cases and entry table, after an arm is added or moved
build/m32run IMAGE --classes 0 --bench-callback FN[:N]    # what one call into the guest costs, and its Interpreter
build/m32run IMAGE --classes 0 --bench-sorts VIA:CMP    # qsort and heapsort with a guest comparator: ns a sort and a comparison
make rust-check                    # the Rust core: rustfmt, clippy -D warnings, the crates' tests
make rust-check-linux              # the half of it arm64 Linux runs (CI); make rust-check-apple, the rest, on a Mac
make jit-check                     # of the harness, the JIT is in build/m32run-jit and not in m32run
build/m32run-jit IMAGE --classes 0 --jit-slices 7 1   # the JIT held to the interpreter, a slice at a time
build/m32run-jit IMAGE --classes 0 --jit-threads 4 7 1   # one JIT, a session's, run by four threads at once
build/m32run-jit IMAGE --classes 0 --jit-faults       # every guest access the JIT makes, faulting
build/m32run-jit IMAGE --classes 0 --jit-fences       # a guest's barriers as blocks make them: the words, and two threads that need them
build/m32run-jit IMAGE --classes 0 --bench-jit FN:N:A0,A1   # a function by the interpreter and the JIT: time, words, the differential
build/m32run-jit --jit-diff words IMAGE PC            # the words of the one block made at PC, to read with a disassembler
build/m32run-jit --interpreter-diff --blocks vfp tests/vfp_oracle.txt   # the scalar float oracle, each record as a block of the JIT's
build/m32run-jit --interpreter-diff --blocks neon tests/neon_oracle.txt # NEON's oracle likewise, lane by lane
build/m32run-jit IMAGE --classes 0 --fpcr-boundary   # FPSCR's mode in the host's FPCR, asked on both sides of each place control crosses
build/m32run IMAGE --classes 0 --device-helpers   # the compiler's helpers as a guest calls them, under the FPSCR it sets
build/m32run IMAGE --classes 0 --device-dirs      # a directory listed every way a guest lists one, as the device's volume listed it
build/m32run IMAGE --classes 0 --device-time      # localtime, strftime, strptime and mktime in the zone the guest's own TZ names
build/m32run IMAGE --classes 0 --netnames         # the network interfaces by name and number, as tools/devprobe's net.ifname lines, and a socket bound by their numbers
build/m32run --audiosession                       # the guest's audio session through the steps of tools/devprobe's fw.audiosession lines
build/m32run IMAGE --classes 0 --gksession       # GKSession's Bonjour type, a guest's empty session ID, and whether the launcher lists a type
python3 tools/gksession_type.py --plist SESSIONID   # the Bonjour type a GKSession's session ID is, to list under NSBonjourServices
python3 tools/gksession_census.py -j 4 --plist CORPUS   # the GKSession types the apps use, read from their code, to list under NSBonjourServices
build/m32run-jit --interpreter-diff --blocks integer tests/integer_oracle.txt # the integer forms a block makes by hand
build/m32run-jit --interpreter-diff --blocks neon-edges tests/neon_edges_oracle.txt # the NEON forms unit 7j took, at their edges
build/jit_state_check txm-prepared                    # the app's answer of its JIT, with a phone played for it
build/gpu_time_check; build/system_info_check         # the system information readout: the GPU's time added up, and its words
python3 tools/frozen.py hold       # every part held to its answers in tests/frozen/, and in the private overlay's frozen/ over staged apps
python3.14 tools/nonpublic.py check   # Apple's names the Release-JIT launcher (tools/make_ipa.sh's) carries that the SDK does not declare, held to tests/data/apple-nonpublic-names.txt; record writes it again
python3 tools/devprobe/build.py --sdk 9.0 3.1   # the measurement app, armv7, for a 32-bit device and Purple Emulator, as linked against each SDK
python3 tools/devprobe/build.py --traps         # ...and its build of traps, whose cases may end the process
python3 tools/devprobe/compare.py DEVICE EMULATOR   # where Purple Emulator's answers are not the device's
uiopen 'devprobe://?only=net.ifname'           # (on the device) the cases named so, alone, in a launch of their own
```

How a part's answers are recorded again, when a change means them to move, is
under "Frozen answers" in [docs/architecture.md](docs/architecture.md#the-rust-core).
The interpreter's are the one record that cannot be: they are what the C++
interpreter answered, and are held as they stand.

[docs/finding-the-gaps.md](docs/finding-the-gaps.md) explains the census tools.

### The compatibility survey

```bash
python3 -m tools.compat.static_survey CORPUS... --out OUT
python3 -m tools.compat.crawl --corpus OUT/static/corpus.json --udid SIM --out OUT
python3 -m tools.compat.report --out OUT
```

The first reads every app in the corpus (`.app` bundles, `.ipa` files, or
directories of them) without running it. The second needs the launcher
installed on the simulator `SIM` (a UDID, or `booted`, or `simbox:NAME` for a
phone of x86Sim's on another host, set up by `IOS32_SIMBOX_*`); it stages apps a batch
at a time and lets the launcher's crawler (`ios32/GuestCrawler.swift`) walk
each one. The crawler is built only when asked for, because it presses with
UIKit's private setters: build the launcher for the survey with
`IOS32_CRAWLER=1` on the xcodebuild line. A launcher built without it says so
when asked for a crawl, and the crawl stops there. The third puts every app in a category, worst first.
[docs/compat-survey.md](docs/compat-survey.md) has the options and what comes
out, and what the walk does when a screen changes by itself while its
picture is being taken: what it picked is looked at again before it is
pressed, and a screen that did not last is pressed without waiting for a
picture the next time.

## Repository layout

A source file that grew too long to work in keeps its name and its place in the
build, and its text is in parts in the directory of the same name beside it:
`core/src/bridge/objc_bridge.mm` includes the files of
`core/src/bridge/objc_bridge/`. A part is not compiled by itself -- it can begin
halfway down a function -- and `tools/source_unit.py` reads a file with its parts
put back, which is how the tests and the census tools read the sources.

```
core/include/ios32/  headers: guest memory, image format, IR (ir_opcodes.def), CPU, one per bridge;
                     rust/ declares the Rust core's C ABI, a header a part, and the layout
                     both sides of the interpreter are compiled against (interpreter_layout.def)
core/src/            the interpreter's C++ side (interpreter.cpp, interpreter/: the state, the
                     loop the debug facilities have, the host's three records), image loader,
                     guest memory, the inflating stand-in (standins.cpp; the others are the Rust
                     loop's, ios32-interpreter's standin.rs), recompiler runtime, GL on Metal
                     (metal_gl.mm), OpenAL on AVAudioEngine (al_engine.mm), GL backend
                     comparison (gl_diff.mm), and the doors of Rust parts: GLSL ES -> MSL
                     (glsl_msl.cpp), the block JIT's host (jit.cpp: a
                     JIT is a session's, run by every interpreter of it; and jit_host.cpp, the
                     process's code buffer: a MAP_JIT region, two views of the same pages, or
                     those prepared through a debugger, and the one word of a block written
                     after it is made, a link to the next block; the
                     JIT itself runs under Interpreter::run, from interpreter/run.cpp, and a
                     fault inside a block is landed in interpreter.cpp; all of it only in a
                     build with IOS32_JIT, which is m32run-jit's and the app's with IOS32_JIT=1)
core/src/lower/      m32run's C++ view of the Rust Mach-O reader and lowering (macho.cpp), which
                     its differentials digest; the converter itself is Rust (ios32-core's build.rs)
core/src/bridge/     objc_bridge.mm (Objective-C, and dispatch for every trap); libc, GLES,
                     OpenAL, CoreAudio and CoreGraphics bridges; generated_bridges.mm (generated)
core/host/           guest_runtime.mm (the launcher's session), m32run.cpp (harness) and its
                     modes and probes (m32run/), frozen.h (the records' format)
rust/                the Rust core: a Cargo workspace, a crate a part under crates/ (ios32-unzip,
                     -pvrtc, -glsl, -macho, -image, -guest-memory, -interpreter, -ir, -lower, -jit,
                     -almix, -dh) and ios32-core, the one static library; Cargo.lock pins every dependency
rust-toolchain.toml  the Rust toolchain and its targets; rustfmt.toml and .cargo/ beside it
ios32/               the SwiftUI launcher: app list, Settings, guest controls, crawler
ios32.xcodeproj      the launcher's project; scheme ios32
tools/m32/           Python reference tooling: Mach-O and ObjC readers, code map,
                     IR lowering, image builder, recompiler, analysis
tools/compat/        the compatibility survey: static survey, crawl, report
tools/devprobe/      one armv7 app run on a 32-bit device and under Purple Emulator: the device's answers
                     are what the bridge is held to (tools/devprobe/README.md)
tools/               census tools, bridge generator, glslc (shader translator), pvrtc_check,
                     gl_entries.py (where a GL name enters its bridge's chain),
                     gksession_type.py (the Bonjour type a GKSession advertises, for NSBonjourServices),
                     gksession_census.py (the GKSession types a corpus of apps uses, read from their code),
                     licenses.py (the licence screen's data, and whether it is stale),
                     nonpublic.py (Apple's names the launcher carries that the SDK does not declare,
                     and the record of them),
                     frozen.py (the records), profiling and verification helpers, tweak
                     (inject/) and guestlibs/ builds
tweak/               the add-on for a jailbroken device (docs/addon.md), which tools/make_addon.sh
                     packages: where it hooks Apple's programs (Logos) and what it does there
                     (Swift; store/ for the App Store), and its page in the Settings app
                     (settings/); standalone/ makes the bundle of a 32-bit app that the system
                     starts as that app, and that loads the host the package has (docs/standalone.md)
tests/               run_tests.py (the order the modules of checks/ run in, every check @tier
                     marks in each; a check_ without the mark is a failure), harness.py,
                     checks/ (the checks, a module to a subject), frozen/
                     (each Rust part's answers on record, and the archives and binaries two of
                     them are of), vfp_oracle.txt and
                     neon_oracle.txt (and the two as they were before FPSCR's mode,
                     *_mode_off.txt), neon_edges_oracle.txt and integer_oracle.txt,
                     shaders/, data/ (answers measured elsewhere -- a device's, a
                     framework's -- that checks are held to)
third_party/         capstone 5.0.9 and libffi 3.8.3, git submodules the Makefile builds into
                     build/third_party/<macos|iphoneos|iphonesimulator>/ (make third-party);
                     libffi-config/, the three headers libffi's configure would make, filled in
                     for arm64 Apple systems
licenses/            the licences the app's Settings list: licenses.toml (the app's own entry, and
                     one for every part someone else wrote), a copy of each text, and sources/,
                     the texts nothing else in the tree has (the Rust standard library's notices,
                     from the toolchain); tools/licenses.py makes them into
                     ios32/LicenseTexts.swift (see "The licences")
LICENSE              the GNU GPL, version 3, which the code is under; LICENSE-APPSTORE.md the
                     maintainer's additional permission for the App Store, and TRADEMARKS.md the
                     names and the icon, which are not licensed (see "License")
docs/                the longer notes; see docs/README.md
apps/                not in git: the app payloads the tests and image targets read
private/             not part of the code: the overlay a person keeps beside it (or where
                     IOS32_PRIVATE says) -- fixtures.toml, which app under apps/ plays which
                     part (tools/fixtures.py), compat.toml, what the corpus tools never open
                     (tools/compat/denied.py), and what is made of those apps
```

## Requirements

- An Apple Silicon Mac (capstone and libffi are built for arm64 only) with Xcode 26;
  the project was created with 26.6. Xcode also provides `otool`, `lipo` and
  the `metal` compiler the tests use; the shader tests need its Metal Toolchain
  component (`xcodebuild -downloadComponent MetalToolchain`).
- Rust through rustup. `rust-toolchain.toml` names the release (1.100.1; the
  code needs 1.100 or later), rustfmt, clippy and rust-src (the standard library's source,
  which `tools/licenses.py` reads its dependencies from), and the three
  targets the builds use (`aarch64-apple-darwin` for the harness,
  `aarch64-apple-ios` and `aarch64-apple-ios-sim` for the launcher); rustup
  installs what is missing the first time a build runs cargo. The crates the core uses (miniz_oxide and
  crc32fast, and what they use) are not in the repository: cargo fetches them
  from crates.io at the versions and checksums `rust/Cargo.lock` pins, and
  every build is `--locked`.
- git, with the submodules checked out (`git submodule update --init`):
  capstone and libffi are built from them.
- Python 3 with the `capstone` module, 5.0.9 (`pip install capstone==5.0.9`)
  to match the C library built from `third_party/capstone`. The Makefile uses
  the first of `python3.14` and `python3` it finds that can import it. `tools/licenses.py`, and
  the tests that run it, want 3.11
  or later, for `tomllib`.
- The Rust side's checks also run on arm64 Linux, which is what CI runs them
  on: `make rust-check-linux` wants rustup, a C toolchain, and a `python3` with
  `pip install capstone==5.0.9`, whose package carries the `libcapstone.so`
  the lowering's tests link there. The rest -- the tests built for Apple's
  systems alone, and what only a Mac can say -- is `make rust-check-apple`.
- For the launcher: iOS 16.0 or later, iPhone or iPad. For a device, a
  development team to sign with.
- Apps to run, decrypted. None come with Purple Emulator.

## Documentation

[docs/README.md](docs/README.md) is the index. The main notes:

- [architecture.md](docs/architecture.md): from an `.ipa` to a running app;
  how code is found; guest memory; the engines; the Rust core and its
  records; the macOS harness.
- [bridge.md](docs/bridge.md), [threads.md](docs/threads.md),
  [graphics.md](docs/graphics.md), [audio.md](docs/audio.md),
  [uikit.md](docs/uikit.md): the subsystems, with the investigations that
  shaped them.
- [recompiler.md](docs/recompiler.md): static recompilation and its record.
- [standalone.md](docs/standalone.md): a 32-bit app as an app of its own,
  with an icon on the home screen, on a jailbroken device.
- [addon.md](docs/addon.md): the package that has a jailbroken device install
  one, from the App Store or anywhere else, and its page in Settings.
- [debugging.md](docs/debugging.md): the environment variables that find
  things.

## Privacy

Purple Emulator collects no personal data and connects to no server of its own:
[PRIVACY.md](PRIVACY.md), in English and Japanese, is its privacy policy, and Settings
opens it (プライバシーポリシー).

## License

The code of Purple Emulator -- code name ios32, Purple Emu on the home
screen -- is free software,
under the GNU General Public License, version 3 only (GPL-3.0-only):
[LICENSE](LICENSE) is its text.

- The maintainer, i4M1k0SU, alone holds an additional permission under
  section 7 of the GPL: to distribute the app through Apple's App Store (and
  Apple's other services for apps, such as TestFlight) under the terms Apple
  applies there, the parts others contributed included. Anyone else who
  distributes it, changed or not, does so under the GPL without that
  permission. [LICENSE-APPSTORE.md](LICENSE-APPSTORE.md) has its wording.
- A contribution, such as a pull request, is licensed under the same terms --
  GPL-3.0-only with that permission -- and needs no separate agreement.
- The names "Purple Emulator" and "Purple Emu", the code name "ios32" and
  the app's icon are not licensed by any of this: see [TRADEMARKS.md](TRADEMARKS.md).
- What the app is made of that someone else wrote comes under its own
  licence. The app lists each under Settings (設定 > ライセンス), with this
  licence first, and `licenses/` has their texts (above, "The licences").
