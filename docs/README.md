# Purple Emulator documentation

The [top-level README](../README.md) says what Purple Emulator is and how to
start with it. These are the longer notes behind it.

## Using and building it

- [using.md](using.md): adding, opening and stopping an app, where an app's
  files are, mods, and what Settings offer -- the JIT on a phone among it, and
  what it takes there.
- [building.md](building.md): the requirements, the submodules, the launcher
  from Xcode and the command line, signing, how a word of the launcher's is
  added, the two builds and the .ipa, and a release.
- [harness.md](harness.md): the macOS harness, the tests and their tiers, the
  private overlay that says which app plays which part, and every target and
  tool of the Makefile's.
- [layout.md](layout.md): what is where in the repository.
- [licences.md](licences.md): how the list of licences in Settings is made, and
  what to do when a dependency is added or updated.

## How it works

- [architecture.md](architecture.md): from an `.ipa` to a running app, and
  where a guest's screens go -- its own in its scaled window, the host's in
  the dialogue window at the host's size; the two
  converters; how code is found; guest memory, and why a pointer into it
  comes back to the guest as its distance from the window's base and not as
  its low half; the engines, and what an
  interpreter made for a call into the guest shares of the session's, and the
  sorts that call the guest's comparator, a sort's calls made as one; FPSCR's
  mode -- the guest's rounding, flush to zero and default NaN in the host's
  FPCR while it runs and the host's own wherever the host's code runs, every
  thread started as an iPhone starts one, NEON under ARMv7's standard value;
  the Rust core --
  which parts are Rust, where its checks run (arm64 Linux, and on a Mac what
  only a Mac can check), the stand-ins and the imports its loop answers without
  leaving it (and the imports whose one body is the bridge's, which the C++
  loop calls without a stop), the boundary, the one layout the interpreter's two
  sides are compiled against, the answers each part is held to in
  `tests/frozen/`, and the block JIT that runs under the interpreter's run:
  what holds it to the interpreter step for step, what is made of a fault
  inside a block, how the threads of a session share the one JIT, what a
  session's JIT counts of what ran in it and where, what a block takes of
  the scalar floating point and of the NEON a compiler writes for scalars,
  and the two oracles that hold it there, the float cache that has a record
  read what the record before it wrote from a host register and not the
  state, which has it too, what it takes of the rest of NEON
  by a census of an image's code and the oracle of those forms' edges the
  interpreter answered before they were host instructions there too, what it
  takes of the integer forms a
  managed runtime's code is made of -- a shift by a register, the bit fields,
  two words at once, a call under a condition, the long multiplies -- and the
  oracle of them, what is left of the integer forms by a census of an
  image's code -- the shifter's carry of a shift or a logical operation with
  the flags, a rotated operand of a sum, the table branches -- how a block counts itself and
  one that branches to its own start goes round inside, how blocks go to
  each other by links -- when one is made, why one word may be written
  while a thread is running it, and what undoes them -- and by a table of
  the arrivals the JIT has an answer for, which a block that leaves by a
  register asks in its own words -- who puts an answer there, and what a
  reader can see while it is put or taken away -- how the guest's registers
  and flags stay in the host's from block to block, each register in a host
  register of its own that the loop's entry loads and the way back stores,
  the cache in front of
  the blocks, a slot to a record on pages nobody writes until a record
  runs, what a session's JIT holds of the process's memory beside its code,
  by part, the
  three ways its code buffer is backed, the app's two builds -- the scheme
  `ios32` without the JIT and the scheme `ios32 JIT` with it, one number
  apart (`IOS32_JIT`), and `tools/make_ipa.sh` for the second -- and the one
  answer a process gives of its JIT -- how a
  device waits for a debugger and has its code buffer prepared through
  one; the macOS harness; the suite and where it runs -- each check's tier
  (anywhere, mac or local), which is also what runs it, the order of the
  modules, `run_tests.py --only`, the watch that fails a
  check reaching past its tier, and what CI runs on Linux and on macOS;
  Apple's names the launcher carries that the SDK does not declare -- how
  `tools/nonpublic.py` tells them from the SDK's headers, its Swift
  interfaces and the simulator runtime's shared cache, and the record of
  them the published build, the .ipa with the JIT, is held to; and
  what the app is made of that someone else wrote, whose licences Settings
  list as `tools/licenses.py` reads them from the parts at each build --
  capstone and libffi among it, git submodules at a release's commit
  that the Makefile builds for the Mac, the simulator and a device alike,
  libffi with the headers its configure would make kept in
  `third_party/libffi-config/`.
- [image-format.md](image-format.md): the `.i32` image, field by field, where
  images are kept on the device, and how the format is versioned.
- [migrations.md](migrations.md): what a host moves out of an earlier host's
  layout, where each of those is, and how to remove them.
- [bridge.md](bridge.md): the Objective-C boundary, how a pointer argument
  goes out and what comes back of it, what the bridge holds of
  a guest's object and for how long, why a weak table it keeps is read in a
  pool of its own, how a guest's heap block and `__block`
  variable are counted and given back at their last release, and who on this
  side holds one, the guest's widths of each framework
  method by the class that declares it -- read out of the headers as the
  guest and as this side, and held to them by a recording stand-in for every
  method of the table -- the width of a number, and of a value whose type
  another argument names, which the generator refuses to hand over as the
  guest's address -- the C bridges and the generated ones, the two families
  of them a guest imports by names no header has that the bridge answers
  itself (CommonCrypto's Diffie-Hellman, ICU's normalisation to NFC), libxml2
  -- the host's behind a copy of every tree in guest memory that is read back
  where the guest wrote it, the library itself for an app that asks for more --
  what a camera's
  frame answers its delegate and in which pixel format this side's camera
  makes it, the machine and
  the system a guest is told through sysctl, uname and the rest (an iPhone
  5's hardware, the names of the machine told, the kernel of the version
  told), the network interfaces it is told of (an iPhone 5's nine by name
  and number on every host, and which of them carries the host's
  addresses), the time zone a guest's own TZ names and the conversions made in it,
  the subtable a font's table of characters is given when it has none an app
  of the time can read,
  how a trap finds the arm that answers it in a chain of hundreds,
  what asking an object's class costs, and GameKit's GKSession -- the
  Bonjour type it makes of a session ID, a guest's empty one made the
  guest's bundle identifier, and why every type a guest may use is listed
  in the launcher's Info.plist, where the list is a census of the apps'
  code (`tools/gksession_census.py`) and a table of protocols' types, and
  no type that names an app; the system's prompts a guest's iOS never
  showed -- the local network's, Bluetooth's, paste's and Face ID's --
  whose resign the guest is not told, nor the active after it;
  LocalAuthentication, the host's Face ID or an iPhone 5's none
  (`IOS32_BIOMETRY=0`); and the stores the launcher carries
  no usage string for -- the photo library, the contacts, the calendars,
  speech, Siri, Apple Music, the homes -- answered as an iPhone 5 whose
  owner said no, and the motion coprocessor it did not have.
- [threads.md](threads.md): guest threads on host threads, the bridge lock and
  the turn, what a suspended dispatch queue holds back and its resume lets
  go, where a `dispatch_after`'s block runs, and the cooperative scheduler
  they replaced.
- [graphics.md](graphics.md): OpenGL ES on Metal, and GLSL ES to Metal Shading
  Language; what the backend answers where an iPhone 5 answered, and which of
  the device's extensions it names and why the others are left out.
- [audio.md](audio.md): render callbacks and audio units, the
  investigations into CRI's music, and why a callback is not asked again
  while the mixer thread it woke is still running (FMOD's ring), and the
  pump waits for that thread rather than leave it to the next frame; and
  OpenAL on AVAudioEngine -- every source a voice of one mixer of its own
  (`rust/crates/ios32-almix`) -- held to the framework's answers by
  `m32run --aldiff`, to what it makes heard by `m32run --alsound`, and to the
  frame, rendered offline, by `m32run --almix`; and what an iPhone 5 on iOS 9
  answers of the session -- made by `+[AVAudioSession sharedInstance]`, and
  the rate it runs at once one is preferred, which an output unit the guest
  sets no format on starts at too -- the queue formats, the file readers and
  an ExtAudioFile's client format, held there by `m32run --audiodevice`,
  `m32run --audiosession` and `m32run --unitformat`.
- [uikit.md](uikit.md): where today's UIKit and an app of 2010 disagree --
  views, touches, text, what a dialogue the app takes down tells its
  delegate, a dialogue's delegate, a screen of the host's -- the camera,
  the photo library, a preview -- that the app presents, put up at the
  host's size, the launcher's way out beside the app's picture or wholly
  over it, its ring inside the safe area, and over such a screen, held to
  press as over the app's picture, or, beside iOS 27.1's vertical bar or
  where the launcher's navigation bar is in the status bar's row, an item of
  the launcher's toolbar in the bar's column or the band across the top that
  nothing covers,
  windows the size of their scene, a
  library's window that stays upright on the landscape screen, a window the
  app turns itself and one smaller than the screen, which way a
  landscape picture -- a guest's window, its launch image -- is turned, the
  status bar, and a running app turned with the device -- which
  orientations it turns to, era by era, what it is told of a turn and in
  what order, and the turn at its launch to the way the device is held;
  and what today's UIKit does by default that iOS 9 did not -- a date
  picker's wheels, a table's estimates, a text view's font, bars and the
  fixed coordinate space measured on the told screen, a guest's bars kept
  out of iOS 27.1's vertical bar; whether a page begins behind a bar, and the
  colour an old app gave the bar; and a tab bar item's picture, which the
  era gave 35 points above its title and today's bar 28, laid out again with
  its title right under it where UIKit cannot fit it; and what a guest sets
  on the appearance proxies, applied in its own windows and never in the
  launcher's, whose tab bars are put back as they were and sized afresh by
  their tab bar controller.
- [recompiler.md](recompiler.md): static recompilation, what it is for now, and
  what compiled code could and could not do.
- [standalone.md](standalone.md): a 32-bit app as an app of its own on a
  jailbroken device -- the bundle that carries it whole, whose container is
  whose, and its preferences, which the system keeps there and two sides
  write.
- [addon.md](addon.md): the add-on that makes one as an app is installed --
  what stops a 32-bit app in installd, appstored and the App Store app, and
  what each of its parts does about it.
- [debugging.md](debugging.md): the environment variables that find things,
  and the system information readout (FPS, CPU, GPU) Settings can put over a
  running app.

## Records

- [findings-tweaks.md](findings-tweaks.md): MobileSubstrate tweaks under Purple
  Emulator.
- [cgfloat-under-another-name.md](cgfloat-under-another-name.md): a CGFloat
  hidden behind a typedef, and the whole SDK once typedefs are followed.

## What is missing, and how it is found

- [finding-the-gaps.md](finding-the-gaps.md): finding what is unimplemented
  without running anything.
- `make census` (`tools/census.py`), `make simd-census` and `make gl-census`:
  what the apps under `apps/` import that nothing answers, the VFP/NEON forms
  their code reaches that the lowering refuses, and the GL they use. What
  `make census` writes names the apps it was run over, and is kept in the
  private overlay (`private/`, see [harness.md](harness.md)) rather than here.
- [generated_bridges_refused.txt](generated_bridges_refused.txt): what the bridge generator
  would not take, with the reason for each.
- [../tools/devprobe/README.md](../tools/devprobe/README.md): one measurement
  app, the same armv7 binary, run on a 32-bit iPhone of the era and under
  Purple Emulator, so that what the device answers -- a value written through a
  pointer, a register returned, when an object is freed -- is what the
  bridge is held to; how it is built with today's Xcode, as if linked
  against each SDK of the era, run on each, and compared, the four kinds of
  case (the ABI's, a system's behaviour, the A6's own choices and the
  model's facts), the build of traps whose cases may end the process and the
  run that goes on after a death, a launch that asks for some cases alone
  (`devprobe://?only=NAME`) and the cases that run only so, one to a launch,
  because what they ask is the state a process starts in, the tables the instruction sweeps are
  generated from, how a case is added, and one device's answers kept in
  `tools/devprobe/results/`.
- [compat-survey.md](compat-survey.md): the survey of a whole corpus -- read,
  crawled, and ranked -- the stages and defects an app is judged by, and how one
  whose server is gone is told from one the emulator stopped; what the walk does
  with a screen that changes by itself while its picture is taken, and with a
  page still sliding in; the crawl's exit status, and crawling on another host's
  x86Sim (`simbox:NAME`).

The test suite reads `generated_bridges_refused.txt`, so it stays where it is.

Notes about particular apps, the census's report over a person's apps and the
record of the work are not here: they name apps, and are kept with the private
overlay.
