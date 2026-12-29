# The macOS harness, the tests and every target

What has to be installed first is in [building.md](building.md), "Requirements".

```bash
make                     # the Rust core, then build/m32run, m32run-jit, glslc, pvrtc_check,
                         # the Metal checks, jit_state_check, gpu_time_check, system_info_check
                         # and compile_commands.json
make image               # the primary app (private/fixtures.toml) -> build/fixtures/primary.i32,
                         # checked against the Mach-O
make -j8 && python3.14 tests/run_tests.py
python3.14 tests/run_tests.py --only anywhere   # the checks that need no build and nothing of Apple's
python3.14 tests/run_tests.py --only mac        # the ones that need Xcode and `make`, and not apps/
python3.14 tests/run_tests.py --jobs 4          # any of these, four checks at a time
```

`build/m32run IMAGE` loads an image and reports on it; `--run` runs the guest's
`main` against the real Objective-C runtime, which on macOS ends where the app
first needs UIKit, and `--no-bridge` stops at the first `objc_msgSend`.

## The tests

The test suite holds the Python and Rust converters to byte-identical images and
every Rust part to its answers on record (`tests/frozen/`), runs the Rust core's
own checks (`make rust-check`), and checks the interpreter, the bridges and the
shader translator. Its local tier needs the app that plays the part `primary`
(below) under `apps/` and `make image` run once; other payloads under `apps/`
are used when present and skipped when not. Each check says which of three tiers
it needs -- anywhere (Python, capstone, git and the tree with its submodules),
mac (Xcode and what `make` builds) or local (the apps under `apps/` and what is
made of them) -- and `--only` runs the checks of the tiers it names, failing one
that reaches past its own; CI (`.github/workflows/tests.yml`) runs anywhere on
Linux and mac on macOS. See
[architecture.md](architecture.md#the-suite-and-where-it-runs), "The suite and
where it runs".

## Which app plays which part: the private overlay

Which app is which is not in the tree: `apps/` is a person's own, and nothing in
the code, the checks or the Makefile names an app. A check asks for an app by
the part it plays -- `primary`, the one the image, m32run by hand and most of
the local checks are of; `categories`, one with Objective-C categories of its
own; and so on (`python3 -m tools.fixtures parts`) -- and the private overlay's
`fixtures.toml` says which bundle under `apps/` plays it:

```toml
# private/fixtures.toml
[primary]
bundle = "Name.app"       # apps/Name.app
executable = "Name"       # apps/Name.app/Name
```

The overlay is `private/` at the top of the tree, or the directory
`IOS32_PRIVATE` names. A part it does not name, or no overlay at all, is a check
skipped, and `make image` without an app says how to name one. The overlay also
keeps what is made of a person's apps: the images' manifest
(`make image-manifest`) and the census's report (`make census`). And it says what the
corpus tools under `tools/compat` never open, in `compat.toml`: directories of
archives known to be bad, and titles by their key in a survey and their bundle
identifier (`tools/compat/denied.py`). With no overlay nothing is denied but
what a tool's `--denied-under DIR` names; an overlay that is there and cannot
say -- no `compat.toml`, or one without its `[denied]` table -- stops the tool
before it opens anything, so a list that failed to read never reads as an empty
one.

```toml
# private/compat.toml
[denied]
under = ["/path/to/invalid/"]
keys = ["a-key-in-the-survey"]
identifiers = ["com.example.title"]
```

## Every other target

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
build/metal_gl_check sync; build/metal_gl_check instancing; build/metal_gl_check matrices; build/metal_gl_check queries; build/metal_gl_check storage; build/metal_gl_check uniforms; build/metal_gl_check lights; build/metal_gl_check state; build/metal_gl_check quiet; build/metal_gl_check levels   # the Metal renderer on this Mac's GPU, called as a guest calls it
build/gpu_time_check; build/system_info_check         # the system information readout: the GPU's time added up, and its words
python3 tools/frozen.py hold       # every part held to its answers in tests/frozen/, and in the private overlay's frozen/ over staged apps
python3.14 tools/nonpublic.py check   # Apple's names the Release-JIT launcher (tools/make_ipa.sh's) carries that the SDK does not declare, held to tests/data/apple-nonpublic-names.txt; record writes it again
python3 tools/devprobe/build.py --sdk 9.0 3.1   # the measurement app, armv7, for a 32-bit device and Purple Emulator, as linked against each SDK
python3 tools/devprobe/build.py --traps         # ...and its build of traps, whose cases may end the process
python3 tools/devprobe/compare.py DEVICE EMULATOR   # where Purple Emulator's answers are not the device's
uiopen 'devprobe://?only=net.ifname'           # (on the device) the cases named so, alone, in a launch of their own
```

How a part's answers are recorded again, when a change means them to move, is
under "Frozen answers" in [architecture.md](architecture.md#the-rust-core). The
interpreter's are the one record that cannot be: they are what the C++
interpreter answered, and are held as they stand.

[finding-the-gaps.md](finding-the-gaps.md) explains the census tools, and
[compat-survey.md](compat-survey.md) the survey of a whole corpus.
