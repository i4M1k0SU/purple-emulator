# Building Purple Emulator

## Requirements

- An Apple Silicon Mac (capstone and libffi are built for arm64 only) with Xcode 26;
  the project was created with 26.6. Xcode also provides `otool`, `lipo` and
  the `metal` compiler the tests use; the shader tests need its Metal Toolchain
  component (`xcodebuild -downloadComponent MetalToolchain`).
- Rust through rustup. `rust-toolchain.toml` names the release (the
  code needs 1.100 or later), rustfmt, clippy and rust-src (the standard library's source,
  which `tools/licenses.py` reads its dependencies from for the licence screen), and the three
  targets the builds use (`aarch64-apple-darwin` for the harness,
  `aarch64-apple-ios` and `aarch64-apple-ios-sim` for the launcher); rustup
  installs what is missing the first time a build runs cargo. The crates the core uses (miniz_oxide and
  crc32fast, and what they use) are not in the repository: cargo fetches them
  from crates.io at the versions and checksums `rust/Cargo.lock` pins, and
  every build is `--locked`.
- git, with the submodules checked out (below).
- Python 3 with the `capstone` module, 5.0.9 (`pip install capstone==5.0.9`)
  to match the C library built from `third_party/capstone`. The Makefile uses
  the first of `python3.14` and `python3` it finds that can import it.
  Every build of the launcher runs `tools/licenses.py`, which makes the licence
  screen's list and wants 3.11 or later, for `tomllib`; so do the tests.
- For the launcher: iOS 16.0 or later, iPhone or iPad. For a device, a
  development team to sign with.
- Apps to run, decrypted. None come with Purple Emulator.

The Rust side's checks also run on arm64 Linux, which is what CI runs them
on: `make rust-check-linux` wants rustup, a C toolchain, and a `python3` with
`pip install capstone==5.0.9`, whose package carries the `libcapstone.so`
the lowering's tests link there. The rest -- the tests built for Apple's
systems alone, and what only a Mac can say -- is `make rust-check-apple`.

## The submodules

capstone and libffi are git submodules under `third_party/`, at the commits of
the releases the code is written against (capstone 5.0.9, libffi 3.8.3), and
are built from their source by the Makefile -- for the Mac, the simulator and a
device alike, one release one way -- into `build/third_party/`. A clone needs
them checked out once, before anything is built:

```bash
git submodule update --init      # or clone with --recurse-submodules
```

## The launcher

`ios32.xcodeproj` is the only build of the launcher; the Makefile builds host
tools only. Open the project and run the `ios32` scheme on a simulator or a
device. From the command line, for a simulator whose UDID is `SIM`:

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
given.

Three script phases of the project need more than Xcode:

- the generated bridges are checked by `make build/generated_bridges.checked`,
  which needs the repository's Makefile and a `python3`;
- "Build capstone and libffi" builds the two for the SDK at hand
  (`make third-party-iphoneos` or `third-party-iphonesimulator`), which needs
  the submodules checked out;
- "Build the Rust core" runs `cargo`, which needs the Rust toolchain above.

Diagnostics are environment variables, set in the scheme or passed to
`xcrun simctl launch` with a `SIMCTL_CHILD_` prefix: see
[debugging.md](debugging.md).

### The launcher's words

The launcher is written in English and translated into Japanese. A word it shows
is an English literal in the code, which is also its key in
`ios32/Localizable.xcstrings`; the catalog holds the Japanese of it. A new one
takes the literal, looked up (`"...".localised` in Swift, `hostWords(@"...")` in
the bridge), and an entry with its Japanese; the suite fails for a word with no
entry, and for an entry nothing says. The words of a build with the JIT alone
are in `ios32/JIT.xcstrings`, those of the add-on's page in
`tweak/settings/Addon.xcstrings`, and what the system says for the launcher --
its name, the sentences of its permission prompts -- in
`ios32/InfoPlist.xcstrings`.

## The two builds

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
`-JIT`. On the command line `IOS32_JIT=1` added to a build of the scheme
`ios32` is the build with the JIT too.

**The App Store's** is an archive of the scheme `ios32` (Product > Archive,
or `xcodebuild -scheme ios32 archive`), signed and uploaded as any app is.
It is not submitted for now. App Review takes an app that uses Apple's
published APIs and no other, and the launcher still uses some that the
SDK does not declare, where nothing published does the same
([AGENTS.md](../AGENTS.md), "APIs Apple does not publish"); an app that runs
other apps' code is a question of its own besides. The scheme, its configuration
and the maintainer's permission for the App Store
([LICENSE-APPSTORE.md](../LICENSE-APPSTORE.md)) stay as they are.

**The .ipa** is one command:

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

The unsigned .ipa carries no entitlements, so the extended virtual addressing
entitlement is the signer's to grant. What whoever installs it needs for the JIT
is in [using.md](using.md), "How apps run: the JIT".

From Xcode the same build is the scheme `ios32 JIT`; its Run has "Debug
executable" off, and is to keep it off, because on iOS 26 and later Xcode's own
debugger is a debugger attached that cannot answer what the app asks of one.

The add-on for a jailbroken device is a third thing made from the same tree, by
`tools/make_addon.sh` ([addon.md](addon.md)).

## Releases

Continuous integration runs the same command
(`.github/workflows/release.yml`, on macOS): for a tag `v<version>`, which has
to be the version the project gives the app (`MARKETING_VERSION`), and
whenever somebody runs the workflow by hand (Actions > release > Run
workflow). Each run keeps the .ipa and its SHA-256 among the run's
artifacts, and beside them the add-on for a jailbroken device, a package for each
kind of jailbreak, which has the same version; a tag's also go into a draft release
of the tag, which the maintainer reads and publishes. To release a version: set `MARKETING_VERSION`
in the project, commit, and push the tag `v<version>` on that commit.
