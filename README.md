# Purple Emulator

Purple Emulator runs 32-bit (armv7) iOS apps on a current iPhone or iPad, and
in the iOS Simulator. It is a launcher app: you give it an old app's `.ipa`, it
converts the app once, and from then on it starts the app like any other.

Its code name is ios32, which the directories, the Xcode project, the build
products and the identifiers keep; on the home screen the app is called Purple
Emu.

## Status

A work in progress. How far a given app gets ranges from not starting to playing
through. Rather than a compatibility list, the repository keeps
[the means of measuring that](docs/compat-survey.md).

- An app's executable must be decrypted and carry a 32-bit ARM slice. No app
  comes with Purple Emulator.
- Apps whose servers are gone mostly stop at their first dialogue.

## Getting it

It needs iOS 16.0 or later, and there are three ways to have it:

- **From source**, with Xcode: see [Building](#building).
- **As an unsigned .ipa** for a sideloader such as AltStore or SideStore, made by
  `tools/make_ipa.sh`. This one has a JIT, which runs once StikDebug has attached
  to the app ([docs/using.md](docs/using.md), "How apps run: the JIT").
- **As a package for a jailbroken device**, made by `tools/make_addon.sh` for a
  rootless, a rootful or a roothide jailbreak. It has the device install and start
  32-bit apps as apps of their own ([docs/addon.md](docs/addon.md)).

## Using it

1. Press **Edit** and then **＋**, and pick an `.ipa`; or open one from the Files
   app or a share sheet.
2. Press the app's icon. The first time, it is converted before it starts.
3. The **✕** over a running app stops or restarts it. A long press on an icon has
   the rest: converting again, a folder for mods, deleting.

[docs/using.md](docs/using.md) has the details: where an app's files are, mods and
tweaks, and what Settings offer. The interface is in English and Japanese.

## Building

An Apple Silicon Mac with Xcode 26, Rust through rustup, and Python 3 with
`capstone` 5.0.9. Then:

```bash
git submodule update --init
xcodebuild -project ios32.xcodeproj -scheme ios32 -configuration Debug \
    -destination 'platform=iOS Simulator,id=SIM' -derivedDataPath build/xcode build
```

or run the scheme `ios32` in Xcode. For a device, name your team in
`ios32/Signing.local.xcconfig`. The macOS harness and the tests are the
Makefile's:

```bash
make -j8 && python3.14 tests/run_tests.py
```

[docs/building.md](docs/building.md) has the requirements in full, signing, the two
builds (with the JIT and without) and releases;
[docs/harness.md](docs/harness.md) the tests' tiers and every other target.

## How it works

Today's devices cannot execute 32-bit ARM code, and a stock iPhone will not run
machine code an app generates for itself. So:

- **Conversion.** The app's code is translated ahead of time, on the device, into
  an intermediate form, kept as an image beside the untouched bundle.
- **Execution.** An interpreter written in Rust runs that form in a 4 GiB window
  of memory of the guest's own; a block JIT does where the process may run code
  it generated.
- **The bridge.** What the guest calls is not reimplemented. Its Objective-C
  messages, C calls and audio go to the real frameworks on the device, marshalled
  across the 32/64-bit boundary, and its classes become real Objective-C classes.
  Only APIs that have been removed, or that now behave differently, get shims of
  their own.
- **Graphics.** OpenGL ES is answered on Metal, or by the system's OpenGL ES.
- **Threads.** Each guest thread is a host thread with an interpreter of its own.

[docs/architecture.md](docs/architecture.md) goes further, and links to the rest.

## Documentation

[docs/README.md](docs/README.md) is the index. [docs/layout.md](docs/layout.md) says
what is where in the repository, and [AGENTS.md](AGENTS.md) the rules a change
follows.

## Privacy

Purple Emulator collects no personal data and connects to no server of its own:
[PRIVACY.md](PRIVACY.md), in English and Japanese, is its privacy policy.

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
  licence. The app lists each under Settings > Licenses, with this licence
  first: a list the build makes, from `licenses/licenses.toml` and the parts
  themselves ([docs/licences.md](docs/licences.md)).
