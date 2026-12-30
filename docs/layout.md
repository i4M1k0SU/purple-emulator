# The repository's layout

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
                     packages for each kind of jailbreak: where it hooks Apple's programs (Logos) and what it does there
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
                     ios32/LicenseTexts.swift (docs/licences.md)
LICENSE              the GNU GPL, version 3, which the code is under; LICENSE-APPSTORE.md the
                     maintainer's additional permission for the App Store, and TRADEMARKS.md the
                     names and the icon, which are not licensed (README.md, "License")
docs/                the longer notes; see docs/README.md
apps/                not in git: the app payloads the tests and image targets read
private/             not part of the code: the overlay a person keeps beside it (or where
                     IOS32_PRIVATE says) -- fixtures.toml, which app under apps/ plays which
                     part (tools/fixtures.py), compat.toml, what the corpus tools never open
                     (tools/compat/denied.py), and what is made of those apps
```
