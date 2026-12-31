# AGENTS.md

Guidance for coding agents (and people) working in this repository. Tools
that read `AGENTS.md` -- Claude Code among them -- load this file; keep it
the one place these rules are written.

## What this is

Purple Emulator runs 32-bit (armv7) iOS apps on a current iPhone or iPad, and
in the iOS Simulator. Its code name is ios32, which the directories, the Xcode
project, the build products and the identifiers keep. It is a launcher app: it
converts an old app's `.ipa` once into an image of its own format (`.i32`) and
from then on interprets the guest's code. What the guest calls is not
reimplemented: its Objective-C messages, C calls, OpenGL ES and audio go to
the real frameworks on the device, marshalled across the 32/64-bit boundary;
only APIs that were removed or now behave differently get shims of their own.

- `ios32/`, `ios32.xcodeproj` -- the SwiftUI launcher (Swift, Objective-C).
- `core/` -- the interpreter's C++ side, the image loader, guest memory, the
  bridges (`core/src/bridge/`, Objective-C++), GL on Metal, OpenAL on
  AVAudioEngine, the macOS harness `m32run` (`core/host/`).
- `rust/` -- the Rust core: a Cargo workspace, one crate a part under
  `crates/`, and `ios32-core`, the one static library the C++ side links.
- `tools/` -- the converter's reference implementation and the build and
  census tools (Python), the shader translator's driver, generators.
- `tests/` -- the suite (`run_tests.py`, `harness.py`, `checks/`), the Rust
  parts' answers on record (`frozen/`), and answers measured on devices
  (`data/`).
- `tweak/` -- the add-on for a jailbroken device. `tweak/standalone` makes the
  bundle of a 32-bit app that the system starts as that app, and that loads the
  host the package has (`docs/standalone.md`). Nothing is changed in the app, and
  nothing is put into it or into the container the system has it in.
- `docs/` -- the longer notes; `docs/README.md` is the index.

`docs/layout.md` has the full layout, `docs/building.md` the requirements and
`docs/harness.md` every build target.

## Build and test

```bash
git submodule update --init                   # capstone and libffi, built from source by make
make                                          # Rust core, build/m32run, m32run-jit, glslc, the check tools
make rust-check                               # rustfmt, clippy -D warnings and the crates' tests (on a Mac)
make rust-check-linux                         # the part of it arm64 Linux can run
python3.14 tests/run_tests.py --only anywhere # needs Python 3.14, pip's capstone 5.0.9, git, the tree
python3.14 tests/run_tests.py --only mac      # needs Xcode and what `make` built
python3.14 tests/run_tests.py                 # everything; the local tier needs apps under apps/
python3.14 tests/run_tests.py --jobs 4        # with any of these: four checks at a time, said in the same order
```

The launcher is built by Xcode only (`ios32.xcodeproj`, schemes `ios32` and
`ios32 JIT`); the Makefile builds host tools. The vendored libraries are
arm64 only, so use an Apple Silicon Mac and an arm64 simulator.

The suite says `all good` when nothing failed. Each check function carries
exactly one tier, `@tier("anywhere" | "mac" | "local")` (`tests/harness.py`):

- **anywhere** -- Python, capstone, git, the Rust toolchain and the tree.
  CI runs it on arm64 Linux.
- **mac** -- macOS, Xcode and what `make` builds. CI runs it on macOS.
- **local** -- what only a developer's Mac has: apps under `apps/` and the
  images made of them, and what that Mac itself is (its GPU, its processor's
  counters, what its macOS release answers). CI never runs it.

`--only` watches each check and fails one that reaches for something of a
later tier. The suite collects its checks itself: every function named
`check_...` in a module of `tests/checks/` carries a tier and takes no
arguments, the modules are listed once in `MODULES` in `tests/run_tests.py`,
and a module's checks run in the order it defines them. A check does not
call another check; shared steps are helper functions without the `check_`
prefix. A new check should be seen to fail before the change it guards.

## Rules

### The guest's view

- A guest sees what an iPhone of its own era would have shown it. Where
  today's iOS answers differently from the iOS the guest was built for, the
  bridge answers as the old one did, wherever the guest can observe the
  difference; where the answer depends on the guest's iOS version or link
  date, it follows that.
- What the old iOS answered is measured, not guessed: `tools/devprobe` runs
  the same probe on a 32-bit device and under Purple Emulator, and the
  device's answers in `tests/data/` are what the bridge is held to. If no
  measurement exists, say so in the change rather than inventing one.
- Call the real framework wherever it still does the job; write a stand-in
  only for an API that was removed or whose behaviour changed, and keep it as
  small as the difference.
- Fix the emulator, not one guest: no workaround keyed on an app's identity,
  its bundle, its class names or its code bytes.

### Nothing about particular apps

- Code, comments, commit messages, test names and docs say nothing about a
  particular app: no app names, bundle identifiers, developers' names, or
  descriptions of what one app does. Describe the behaviour in general terms
  ("a guest that releases its delegate before the alert closes"), and write
  the fix for every guest that does the same.
- Do not commit data generated from a particular app: extracted shaders,
  strings, symbol lists, images, recorded outputs of its code, hashes or
  identifiers taken from it. Data that cannot be traced to one app is fine --
  for example answers of iOS itself recorded on your own device to learn how
  the system behaves (`tests/data/`).
- Fixtures the tests use are synthetic, made by the test or the tree's own
  tools. A check that needs a real app's payload is of the local tier, finds
  it by configuration, and skips when it is not there.

### Nothing personal

- No user names, home-directory paths, machine or device names, device
  identifiers (UDIDs, serial numbers), IP addresses, email addresses, signing
  team identifiers or provisioning details in code, comments, commit messages,
  docs or committed logs. Write paths relative to the repository.
- Do not commit credentials, tokens or keys of any kind.

### The names

- **Purple Emulator** is the name. Use it wherever a person reads about the
  program: docs, comments, commit messages, pull requests, and what the app
  says.
- **Purple Emu** is only the name under the app's icon on the home screen,
  where a longer name would be cut short.
- **ios32** is the code name the work began under. It stays in the
  identifiers that already carry it: the directories, the Xcode project, its
  targets and schemes, the crates, the C++ namespace, the log prefix
  `ios32:`, the bundle identifiers, the environment variables (`IOS32_*`) and
  the names the guest is told. Do not use it in prose: once Apple ships an
  iOS 32 it would read as that.

### Which language a part is written in

- **Rust** (`rust/crates/`) is the core that computes from bytes and asks no
  Apple framework: reading and unpacking an app (zip, Mach-O), lowering its
  code to the IR and building the image, the interpreter's instructions and
  loop, guest memory, the JIT's blocks, texture decoding, the shader
  translator, the audio mixer. New code of that kind is Rust, in the crate of
  its part.
- **Objective-C++ and C++** (`core/`) are what calls Apple's frameworks or
  the Objective-C runtime, and what the process owns: the bridges (messages,
  C calls, GL on Metal, OpenAL and audio units, CoreGraphics), stand-in
  classes, the session and its threads, signal handling, executable memory
  for the JIT (map, write protection, cache flushes), the macOS harness. Keep
  that side thin: what can be decided from data is decided in Rust, and the
  Objective-C++ asks the framework and hands back.
- **Swift** (`ios32/`) is the launcher's interface. In `tweak/` it is what the
  add-on works out and does. A Logos file there is where Apple's programs are
  hooked, and C is what Swift cannot call; keep both thin.
- The two meet at one C ABI: `ios32-core` is the only static library, its
  functions are declared in `core/include/ios32/rust/`, and a layout both
  sides read (`interpreter_layout.def` and the like) is written once and held
  to by checks. Nothing but plain data crosses: no Rust type, no C++ object,
  no panic, no exception; failure is a status or an enum.
- Do not move a part from one side to the other as a side effect of another
  change; a move is a change of its own, with a check that the two answer
  alike.

### Rust

- Use the language as `rust/Cargo.toml` declares it (`edition = "2024"`,
  `rust-version`): prefer what that release has to older forms and to
  crates that stood in for it -- let chains and `let ... else`,
  `#[expect(lint, reason = "...")]` over `#[allow]`, `std::sync::LazyLock`
  and `OnceLock`, `c"..."` literals and `core::ffi` types, `&raw const` and
  `&raw mut` over `addr_of!`, inline `const { }` blocks, `Option::is_some_and`
  and `is_none_or`, the integers' `div_ceil`, `is_multiple_of`, `abs_diff`
  and `checked_*`, `unsafe extern` blocks and `#[unsafe(no_mangle)]`. When
  `rust-version` moves, newer forms become the rule; do not use what is
  newer than it.
- Do not add `.clone()` only to get past a borrow-checker or ownership error.
  Restructure instead: borrow for the time it is needed, split the borrow,
  move the value, return what was computed, or change who owns it. A clone is
  right when a second owner of the data is what the code means.
- Write idiomatic Rust. If your environment offers Rust guidance or review
  skills (for example Beautiful Rust's `rust-best-practices` and
  `rust-review`), use them for what you write and review.
- The workspace denies `unsafe_op_in_unsafe_fn` and
  `clippy::undocumented_unsafe_blocks`: every `unsafe` block has a
  `// SAFETY:` comment saying why it is sound.
- Library code does not panic on what a guest, an image or a file can make
  it see: every crate denies `clippy::unwrap_used`, `expect_used`, `panic`
  and `indexing_slicing` (several also `arithmetic_side_effects` and
  `unsafe_code`). Return an error or a defined answer instead, and keep a
  crate's own `#![deny(...)]` list as it is. A lint that has to be silenced
  is silenced as narrowly as it can be, with `#[expect(..., reason = "...")]`.
  Tests may unwrap.
- `make rust-check` (or `make rust-check-linux` on Linux) must pass: rustfmt,
  clippy with `-D warnings` with the feature `jit` and without, and the tests.
  Cargo runs `--locked`; dependencies are pinned in `rust/Cargo.lock`.

### Checks

- A regression check exercises behaviour, in the language of the code it
  holds: a Rust part's in its crate (`cargo test`), the bridges' and the
  runtime's by running what is built (`m32run` and its probes) and comparing
  what it answers. Do not read Rust sources from Python to test Rust.
- A check that reads source text is for what behaviour cannot show: a
  forbidden API, an inventory kept in step with another, a layout two
  languages share, the licences, docs that point at code. It is not the
  default way to guard a fix; if a fix can only be held by its text, say why
  in the check.
- Python (`tests/`, `tools/`) is the orchestration: running the built tools
  and comparing their output, the checks that cross languages, the
  generators and survey tools. A driver program a check builds (C,
  Objective-C, Swift, GLSL, assembly) is a source file of its own, not text
  inside a Python string.
- Do not weaken a check to make it pass. Change what a check holds only when
  the behaviour it holds is meant to change, and say why in the commit
  message.
- A check that fails now and then has a cause; find it. Do not retry it,
  lengthen its timeout or mark it ignored until it stops showing. A
  tolerance is allowed where the system itself varies, with the reason
  written beside it.
- Checks reach no network. The only fetches are the toolchains' own: cargo
  (`--locked`), rustup and pip.
- Checks write only under a temporary directory or `build/`: never to the
  home folder, user defaults, a simulator or system settings. Give each run
  of the suite a `TMPDIR` of its own; two runs that share one collide.

### Dependencies and licences

- Every dependency is pinned (`rust/Cargo.lock`, a release for anything
  else) and its licence must allow the app's: GPL-3.0-only with the
  additional permission in `LICENSE-APPSTORE.md`.
- The licence screen's list is made by the build, of what it is made of
  (`tools/licenses.py`): an update, or a new crate, needs nothing written. A
  dependency of another kind (a folder under `third_party/`, a guest library,
  a linked library) gets its entry in `licenses/licenses.toml`; the suite
  fails while it has none.
- Add a dependency only when the tree cannot reasonably do without it, and
  say why in the commit message.

### Git

- Never commit `build/`, `apps/`, app payloads (`.ipa`, `.app`), images made
  of them, or logs of running them.
- Do not force-push, rewrite published history, or skip hooks or commit
  signing.
- One subject to a commit. Run the checks of the tiers you can before
  committing, and say in the message which you ran and which you could not.

### APIs Apple does not publish

- Add no use of an API Apple does not publish: no method, function, class,
  key-value coding key or instance variable of Apple's that the iOS SDK does
  not declare, used by its name -- sent, called, looked up, read or set.
  Where the code already uses one and a public API does the same, use the
  public API instead; where none does, keep it and say so, rather than drop
  what it does.
- Reaching the same unpublished thing without its name is not using a
  public API instead. Comparing an object's class with the class of an
  object the SDK makes is a public question, and may stand in for a class
  asked for by name; but changing what is found that way -- a method of a
  class read off an object, an entry found by its value rather than its key
  -- keeps the use, so it keeps the name, and the record shows it.
- A table that answers a guest by a name -- a C function the guest imports,
  a selector it sends -- with a stand-in of our own is not such a use: it
  compares the guest's name and never reaches Apple's code. The stand-ins
  for what Apple does not publish stay as they are, but none is added: a
  guest that asks for such an API by a name no table has yet is not given
  a new answer to it. One name was added since, by the maintainer's word:
  `-[UIDevice setOrientation:]`, by which an app of the era turned itself
  (`docs/uikit.md`).
- A facility for development that uses such an API, such as the crawler, is
  built only when asked for (`IOS32_CRAWLER=1`): the default build, the one
  that ships, has none of it, and nothing outside its files names it but
  under its condition.
- The add-on for a jailbroken device is not the launcher. What is in `tweak/`
  runs inside Apple's own programs and cannot do without what Apple does not
  publish, so these rules are not asked of it. What the host has only for it is
  under a condition of its own, `IOS32_ADDON`, which is 0 in every
  configuration of the project and is set on the xcodebuild line: the build
  that ships has none of that either. Its Swift files are in the project, whose
  `IOS32_ADDON_NOT_BUILT_0` leaves them out where that is 0.
- Apple's names that the published build -- the .ipa, with the JIT --
  carries and the SDK does not declare -- those its tables compare a
  guest's with among them -- are recorded, a name a line, in
  `tests/data/apple-nonpublic-names.txt`, and
  `check_the_launcher_names_of_apples_only_what_the_record_lists` holds the
  newest Release-JIT build (`tools/make_ipa.sh`'s) to the record
  (`tools/nonpublic.py`; see "Apple's names the launcher carries" in
  `docs/architecture.md`). The record is kept for what Apple does not
  publish being Apple's to change or take away with no notice -- a selector
  the bridge sent was in neither iOS 16.4 nor iOS 27.3 -- so that a new iOS
  is tried against every use it lists; and App Review takes an app that
  uses published APIs alone, so the App Store's build (the scheme `ios32`,
  without the JIT) is not submitted while the launcher uses any. A change that adds
  or removes one writes the record again (`python3.14 tools/nonpublic.py
  record`), and its commit message says why the name came or went. A name
  that is only spelt as one of Apple's -- a key of a property list, a piece
  of a longer name, a font -- goes in
  `tests/data/apple-nonpublic-noise.txt`, with the reason.
- The record sees names, not uses, and not every name: one that is public
  on some class and not on the class it is sent to (a private getter spelt
  as a public selector), one the SDK declares only as unavailable on iOS,
  one put together at run time, one in a Swift string literal short enough
  to be kept in the code rather than among the C strings (15 bytes or
  fewer), a C function looked up with `dlsym` by a name of one word, and
  one the current iOS no longer has do not show in it. The rule holds
  where the record cannot see.

### Changes

- A fix is general and comes with a check that fails without it.
- Docs follow the code in the same change: README.md, the index in
  `docs/README.md`, and the note that covers the subject.
- A change to what the app keeps, asks for or sends changes PRIVACY.md (in
  both its languages) and `ios32/PrivacyInfo.xcprivacy` with it.
- Generated files are regenerated, never edited by hand:
  `core/src/bridge/generated_bridges.mm` (`make generate-bridges`), the GL
  bridge's entry table (`tools/gl_entries.py --write`).
- A source file that grew too long keeps its name and its place in the build,
  with its text in parts in the directory of the same name beside it
  (`core/src/bridge/objc_bridge.mm` includes `core/src/bridge/objc_bridge/`).
  Tools read such a file with its parts put back (`tools/source_unit.py`).
- Third-party code is not edited in place.
- Repository text is English, but for PRIVACY.md, which is English and
  Japanese.

### Commit messages

The first line is one plain sentence that says what the program now does
(not "fix X" or a type prefix). The body says why, what was wrong before,
and what was run to show it works -- the checks, with their counts -- and
what was not run. No app names and nothing personal, as above.
