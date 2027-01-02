# devprobe: the device's answers, and Purple Emulator's

One measurement app, the same armv7 binary, run on a 32-bit iPhone of the
era and under Purple Emulator. Each case asks a framework, libc or the
processor one question -- a value written through a pointer, a register
returned, when an object is freed, what an instruction computes or which
signal it raises -- and the app writes each answer as a line of JSON. What
the device says is what Purple Emulator is to say; `compare.py` prints
where it does not.

```
tools/devprobe/
  build.py     the private armv7 sysroot, the app and its variants, and the
               shape they are held to
  asmgen.py    the assembly made of the tables in cases/tables/
  compare.py   two runs, the device's and Purple Emulator's, and where they differ
  cpu_replay.py  the CPU cases written again and run by m32run --guest-frames,
               each line held to the device's (see "The CPU cases, replayed")
  src/         main.m (the app), runner.m (the cases, the lines, the files),
               devprobe.h (what a case is written with), runner_core.c (the
               run order, the cases a launch asks for, the progress file
               and where a run goes on) and
               trap.c (a body run with its signals caught), both plain C
  cases/       the cases, a file to a subject
  cases/tables/  the tables the generated assembly is made of, a file each
  results/     runs kept as references (see "Results")
```

## Building

```bash
python3 tools/devprobe/build.py                     # build/devprobe/Devprobe.app
python3 tools/devprobe/build.py --show              # and file(1), otool -l, otool -L and its shape
python3 tools/devprobe/build.py --out DIR           # DIR/Devprobe.app
python3 tools/devprobe/build.py --sdk 9.0 3.1 4.3   # Devprobe.app, Devprobe-sdk31.app, Devprobe-sdk43.app
python3 tools/devprobe/build.py --traps             # Devprobe.app and Devprobe-traps.app
python3 tools/devprobe/build.py --generate DIR      # the tables' assembly and headers, to read; no build
```

Today's Xcode compiles armv7 but cannot link it against the SDK, whose
`.tbd` stubs name arm64 targets alone. `build.py` copies the stubs the app
links (libSystem, libobjc, Foundation, CoreFoundation, UIKit, CoreGraphics,
QuartzCore, CoreText, CFNetwork, AudioToolbox, OpenAL, OpenGLES,
LocalAuthentication, SpriteKit, and what they re-export) into
`build/devprobe/sysroot/<SDK version>/`, with every target list made
`armv7-ios`, adds the names armv7 code imports that an
arm64 stub does not list (SjLj unwinding, the divide and 64-bit conversion
helpers, the softfp `...vfp` helpers, `objc_msgSend_stret` and its kin), and
links against that. It is made once an SDK; the SDK is only read. The
sources are compiled against the SDK's own headers.

What the compiler makes is ARM code (`-marm`: today's linker writes an armv7
entry point without the Thumb bit, and a Thumb `main` dies of SIGILL on the
device); the Thumb functions are those made from the tables, named
`_dpgen_...`. The same linker writes LC_FUNCTION_STARTS without their Thumb
bits, and a pointer to one in data without it, so `build.py` sets the bits
in LC_FUNCTION_STARTS from the symbol table (Purple Emulator lowers each function in
the state that table gives it), and a case calls a table's function through
`DPGenFunction`, which sets the bit from the table's flags. The binary has
LC_VERSION_MIN_IPHONEOS 9.0 with an SDK of 9.0, classic dyld information and
no chained fixups, loads only libraries iOS 9.0 has (SpriteKit weakly), and
is not signed. `Default-568h@2x.png` in the bundle
gives it the 4-inch screen on the device and under Purple Emulator; the Info.plist
names no storyboard. The nibs and the storyboard of `nibs/` are compiled into the
bundle by the ibtool of
the Xcode in use, for iOS 9.0; each says it is drawn at a size of its own
(`freeformSimulatedSizeMetrics`), without which that ibtool makes its view the
size of a phone of today. The libraries of `libraries/`, which a case opens with
`dlopen`, are in the bundle's `Own`. The Info.plist says what built it, as Xcode's own
builds do:
`DTXcode` and `DTXcodeBuild` of the Xcode in use and `DTCompiler`
`com.apple.compilers.llvm.clang.1_0`. Purple Emulator reads `DTXcode` to know that the
compiler wrote the ivar offsets of a class directly below NSObject into the
code as constants (`guestIvarsAtFixedOffsets`); without it the first run died
in `objc_retain` four cases in, an ivar of the probe's having been written
over the host's isa. `DTSDKName` is the SDK the build says it was linked
against, which is how Purple Emulator reads that (`linkedSdkNamed`).
`check_the_device_probe_builds_and_has_the_shape_both_load` in
`tests/checks/tooling.py` builds it and holds it to all of that; it runs
nothing on a device. Beside it, `check_the_device_probe_makes_assembly_from_tables`
holds the generator, `check_the_device_probe_compare_fails_on_abi_alone_and_reads_a_resumed_run`
compare.py, and `check_the_device_probe_runner_goes_on_where_it_died` builds
`runner_core.c` and `trap.c` for the host and runs them: the run order, the
progress file, where a launch goes on, and the handler catching the host's
own signals.

### Variants by link SDK

UIKit keeps older behaviour for an app linked against an older SDK -- it asks
the SDK version in the main binary's LC_VERSION_MIN_IPHONEOS -- and the
guests run under Purple Emulator were linked against everything from iPhone
OS 3 to iOS 10, while the device at hand runs iOS 9.0.2. `--sdk X.Y` builds a
variant that says it was linked against X.Y: the same link, with
LC_VERSION_MIN_IPHONEOS's version and SDK patched to X.Y (the driver of today
will not link ARC code for an older system), `DTSDKName` iphoneosX.Y and
`DTPlatformVersion` X.Y, and names of its own so that several are installed
side by side:

| `--sdk` | bundle | bundle identifier | URL |
|---|---|---|---|
| 9.0 (default) | `Devprobe.app` | `jp.i4m1k0su.devprobe` | `devprobe://` |
| 3.1 | `Devprobe-sdk31.app` | `jp.i4m1k0su.devprobe.sdk31` | `devprobe-sdk31://` |
| 6.1 | `Devprobe-sdk61.app` | `jp.i4m1k0su.devprobe.sdk61` | `devprobe-sdk61://` |
| 9.0, `--traps` | `Devprobe-traps.app` | `jp.i4m1k0su.devprobe.traps` | `devprobe-traps://` |
| 3.1, `--traps` | `Devprobe-sdk31-traps.app` | `jp.i4m1k0su.devprobe.sdk31.traps` | `devprobe-sdk31-traps://` |

The executable is `Devprobe` in each, and `MinimumOSVersion` stays 9.0, the
system the code needs (clang of today calls `objc_alloc`, iOS 8's). Run on
the device, a variant answers what iOS 9 does for an app of that SDK, which
is how close to that era's own system this device comes; it is not that
system's answer.

### The build of traps

A case that may end the process -- an undefined instruction, a breakpoint,
an access the kernel refuses -- is a `DP_TRAP_CASE`, and only a build of
traps runs it: `--traps` makes, beside each bundle, the same bytes with the
names above and `DevprobeRuns` "traps" in its Info.plist. Its run is the
trap cases and nothing else, into `devprobe-traps.jsonl`, so a run of cases
is still one launch and compares with the runs in `results/`.

### Going on after a death

The runner writes what it has got to -- the case, and the step of it, by its
position in the run -- to `Documents/devprobe-progress`
(`devprobe-traps-progress` for a build of traps) before each case and each
step and when a case is over, and removes it at the end. A launch that finds
it, of the same bundle and the same executable with the output still there,
appends to the output instead of starting it again: a line for what died,
`{"case": <the step's name, or the case's>, "kind": ..., "died": true}`, a
line `{"resume": <position>, "entry": <case>, "step": <first step run>}`,
and then the rest of the run, without a second meta line. A death in a step
loses that step; the case runs again, passing over the steps before it and
everything it said before them. A death outside any step loses the rest of
its case. So a run that dies is launched again until its `{"done": N}`; a
run is begun afresh by removing the progress file (or the output). On the
device a handler catches the six signals of a step (`DPTrapCall`); under
Purple Emulator a fault reaches it as SIGSEGV, and an instruction the
processor refuses as the SIGILL or SIGTRAP the device raises (UDF, BKPT,
CP15, VMRS of a register but FPSCR, what ARMv8 added), so those steps answer
there too; an instruction the A6 runs and the interpreter does not still
ends the session, and a load into its own base and an unaligned access are
answered as the user chose, so the run of traps there is still a run of a
few relaunches.

## On the device

A jailbroken iPhone reached by ssh as root, with `ldid`, `uicache` and
`uiopen` (iOS 9.0.2 was the one this was written for). The app goes in
`/Applications`, where it runs unsandboxed. The device's OpenSSH is old:
today's `scp` needs `-O`, the legacy protocol, as its SFTP mode fails there
with "path canonicalization failed". `uiopen` takes a URL, which is what the
app's `CFBundleURLTypes` is for.

```bash
scp -O -r build/devprobe/Devprobe.app root@DEVICE:/Applications/
ssh root@DEVICE 'chmod 755 /Applications/Devprobe.app/Devprobe &&
                 ldid -S /Applications/Devprobe.app/Devprobe &&
                 for f in /Applications/Devprobe.app/Own/*.dylib; do ldid -S $f; done &&
                 uicache && uiopen devprobe://'
# about thirty seconds; the screen says "devprobe: done N" when it is over
scp -O root@DEVICE:/var/mobile/Documents/devprobe.jsonl device.jsonl
```

A build of traps is installed the same way and opened with `uiopen
devprobe-traps://`; while `/var/mobile/Documents/devprobe-traps.jsonl` has
no `{"done": ...}` line and the app is no longer running (a death puts the
device back on the home screen), open it again: it goes on after what died.
`rm /var/mobile/Documents/devprobe-traps-progress` before a launch begins
the run afresh. A run of cases that dies goes on the same way, from
`devprobe-progress`.

A variant is the same with its own bundle and URL (`Devprobe-sdk31.app`,
`uiopen devprobe-sdk31://`); its files have the same names, so fetch each
run's before starting the next. The app writes `devprobe.jsonl` in its
Documents directory and in `NSTemporaryDirectory()`, which for an app in
`/Applications` on iOS 9.0.2 were `/var/mobile/Documents/devprobe.jsonl` and
`/var/tmp/devprobe.jsonl`; the first line of the file and of the log,
`{"meta": "devprobe", ..., "files": [...]}`, names both. The lines also go
to the system log with the prefix `devprobe: `. The app stays open when it
is done: close it from the app switcher, or `killall Devprobe`, before
running it again. `rm -rf /Applications/Devprobe.app && uicache` removes it.

### Some cases alone, in a launch of their own

A launch asks for some cases alone with `only=NAME` in the URL that opens
it: its run is the cases whose functions' names begin with NAME, a `.` read
as `_`, so that the name of a line asks for its case (`net.ifname` is
`net_ifname_index` and `net_ifname_lists`). Its files are
`devprobe-only-NAME.jsonl` and `devprobe-only-NAME-progress` (anything but
letters, digits, `.`, `-` and `_` in NAME made `_`), so a run of every case
is not written over, and its meta line says `"only"`, the cases it runs
(`"entries"`) and how many others it named that it did not run
(`"passedOver"`). The URL is read when the app is launched: one that comes
while it runs changes nothing (the screen and the log say so), so close the
app first. A run that died goes on when it is opened with the same URL
again.

```bash
ssh root@DEVICE 'killall Devprobe; uiopen "devprobe://?only=net.ifname"'
# a few seconds; "devprobe: done N" on the screen
scp -O root@DEVICE:/var/mobile/Documents/devprobe-only-net.ifname.jsonl device-net.jsonl
```

A case of a launch of its own (`DP_ALONE_CASE`) is one whose question is
the state a process starts in and that it changes for good -- the audio
session before anything has touched it. No run of every case runs it; it
runs only when asked for, and as the one case of its launch: where a name
asks for several, the first runs and the others are passed over. So each is
a launch, the app closed before the next:

```bash
for c in fw.audiosession.implicit.froma fw.audiosession.implicit.fromb \
         fw.audiosession.rate.c fw.audiosession.rate.objc; do
  ssh root@DEVICE "killall Devprobe; sleep 1; uiopen 'devprobe://?only=$c'"
  sleep 40   # the rate cases take about 30 seconds
  scp -O "root@DEVICE:/var/mobile/Documents/devprobe-only-$c.jsonl" "device-$c.jsonl"
done
```

A variant asks the same way through its own scheme
(`devprobe-sdk43://?only=...`). Where nothing opens a URL, the first line of
`Documents/devprobe-only` asks instead (`echo net.ifname >
/var/mobile/Documents/devprobe-only`); the run removes the file when it
reaches its end, so the launch after it runs every case again.

## Under Purple Emulator

The launcher (`jp.i4m1k0su.ios32`) on a simulator, as `tools/compat/crawl.py`
stages an app: the bundle in the launcher's `Documents/apps`, and the
launcher started with `IOS32_AUTOLAUNCH` naming it. The launcher converts it
the first time.

```bash
DATA=$(xcrun simctl get_app_container SIM jp.i4m1k0su.ios32 data)
ditto build/devprobe/Devprobe.app "$DATA/Documents/apps/Devprobe.app"
xcrun simctl terminate SIM jp.i4m1k0su.ios32
SIMCTL_CHILD_IOS32_AUTOLAUNCH=jp.i4m1k0su.devprobe SIMCTL_CHILD_IOS32_AUTOLAUNCH_DWELL=600 \
    xcrun simctl launch SIM jp.i4m1k0su.ios32
# when "devprobe: done N" is in $DATA/Documents/ios32.log
python3 tools/devprobe/compare.py device.jsonl "$DATA/Documents/ios32.log"
```

The guest's own copy is `$DATA/Documents/data/jp.i4m1k0su.devprobe/Documents/devprobe.jsonl`
(a variant's under its own identifier). The dwell keeps the launcher on the
app (30 seconds by default, see docs/debugging.md). A build of traps is
staged the same way and autolaunched as `jp.i4m1k0su.devprobe.traps`; when
its session stops (an undefined instruction ends it) before
`$DATA/Documents/data/jp.i4m1k0su.devprobe.traps/Documents/devprobe-traps.jsonl`
has its `{"done": ...}`, terminate the launcher and launch it again, and the
run goes on after what stopped it. Compare the two `.jsonl` files of a run
that went on rather than the logs, which need not keep the first launch's
lines. On a phone of x86Sim's
the same steps go through its CLI and the mount, as the crawl's `Simbox`
does (docs/compat-survey.md). The meta line asks
`dyld_get_program_sdk_version` through dlsym; Purple Emulator answers it, and its
three kin, from the executable's LC_VERSION_MIN_IPHONEOS (docs/bridge.md),
where it once had no bridge for them and `dyldSdk` was null.

Purple Emulator's autolaunch opens no URL, so a launch there asks for some
cases alone by the file: the name in the guest's own Documents before the
launch.

```bash
echo fw.audiosession.implicit.froma > "$DATA/Documents/data/jp.i4m1k0su.devprobe/Documents/devprobe-only"
# then terminate and launch the launcher as above; the run's file is
# $DATA/Documents/data/jp.i4m1k0su.devprobe/Documents/devprobe-only-fw.audiosession.implicit.froma.jsonl
```

The net.ifname cases ask nothing but libc, and m32run asks the same of the
bridge without the app or a simulator: `m32run IMAGE --classes 0
--netnames` (core/host/m32run/probe_netnames.cpp) makes their calls in
the same order and prints each line the case would, after `NETNAME `,
between a meta line asking for `net.ifname` alone and its `{"done": N}`:

```bash
build/m32run IMAGE --classes 0 --netnames | sed -n 's/^NETNAME //p' > emu-net.jsonl
python3 tools/devprobe/compare.py device-net.jsonl emu-net.jsonl --all
```

The audio session's calls are in the half of the bridge built for the phone
(m32run's half answers none of them), so the fw.audiosession cases are run
under Purple Emulator only through the launcher. What those calls decide is
in the half built for both, and `m32run --audiosession` puts the cases'
steps to it, a line for each of the case's; `tests/checks/audio.py` holds
them to the device's (`tests/data/device_audiosession_iphone5_ios9.txt`).

## Comparing

```bash
python3 tools/devprobe/compare.py DEVICE EMULATOR [--only PREFIX] [--same] [--all]
```

Each argument is a `devprobe.jsonl` or a log with the lines in it; of a log
holding several runs the last is read. Every case named on either side is
compared by everything its line says -- value, bytes, ok, a skip, lateness,
a death -- as JSON, and each that differs is printed with its kind; the
cases compared and differing are counted by kind. A run that went on after
a death is one run: its `{"resume": ...}` lines are no cases, and the
summary says how often it went on. A large line's summary in a log is
compared with the other side's summary, or with FNV-1a of its whole line.
The exit status is 1 when an abi case differs (any case, with `--all`: a
behaviour, core or device case alone does not fail a run), when a run did
not reach its `{"done": N}`, or when the two runs are of builds that say
they were linked against different SDKs (the meta lines' `sdk`), of a run
of cases and a run of traps (`runs`), or of launches that asked for
different cases alone (`only`, absent in a run of every case); 2 when a
file holds no run; and 0 otherwise.

## A line

```json
{"case":"NSScanner.scanDouble:150.5","kind":"abi","value":{"returned":true,"double":150.5,"scanLocation":5},
 "bytes":"a5a5a5a5 0000000000d06240 a5a5a5a5","ok":true}
```

`case` is the question, named `Class.selector:argument.what` or after the
function. `kind` is one of four:

- `abi`: what the processor and the calling convention decide, which is the
  same on every iOS a guest ran on, so one device's answer is every device's.
- `behaviour`: what a framework, libc or the kernel chose to do, which
  changed from version to version and by link SDK, so one device's answer is
  one system's.
- `core`: what the A6 of the iPhone 5 does where the architecture leaves it
  UNPREDICTABLE or IMPLEMENTATION DEFINED; no version changes it, and the
  Cortex-A8 and A9 of the other phones of the era may answer otherwise.
- `device`: a fact of the model (its memory, its audio hardware, its GPU's
  limits), which Purple Emulator answers as the model it says it is; the
  device's is measured for its shape and for whether the answers agree with
  each other, not to be copied.

`value` is the answer as JSON; `bytes`, where there
are any, are raw memory in memory order -- for an out parameter, the word
before it, the value and the word after, all of it 0xA5 before the call, so a
write too wide or too narrow is in them; for a return, the registers as a
call typed to return them raw got them (r0, or r0 and r1). `ok` is whether
the call did what it was asked (returned YES, found the number), not whether
it agrees with anything; where the device's answer is a refusal -- a
formatter asked for kCFNumberNSIntegerType, a PDF real asked as an
integer, a paragraph style asked with too small a size or no specifier, a
file stream's format list -- `ok` is whether the refusal came.
`{"case": ..., "kind": ..., "skip": "why"}` is a case that cannot be asked
on this system; `"late": true` a line said after
its case had timed out (120 seconds after it last went on). A case that
raised says `{"exception": name, "reason": ...}`, and one the process died
in `{"case": ..., "kind": ..., "died": true}` (see "Going on after a
death"). A large line (`DPReportLarge`) is whole in the file and in the log
`{"case": ..., "kind": ..., "large": {"length": bytes, "fnv1a64": "0x..."}}`.

The first line says what ran: `{"meta": "devprobe", "format": 3, "bundle",
"runs", "sdk", "minOS", "dyldSdk", "system", "machine", "model", "uuid",
"files"}`, `runs` being `cases` or `traps`, `sdk` and `minOS` read at run
time from the executable's own LC_VERSION_MIN_IPHONEOS, `dyldSdk` asked of
dyld and `uuid` the executable's LC_UUID; a launch that asked for some
cases alone adds `"only"`, `"entries"` and `"passedOver"` (see "Some cases
alone, in a launch of their own"). The file ends with `{"done": N}`,
N being the lines of cases (a death's among them), and the log with
`devprobe: done N`.

## Results

`results/iphone5-ios9.0.2-sdk<X>.jsonl` is what an iPhone 5 on iOS 9.0.2
answered the build that says it was linked against X, for nine of them:
2.2.1, 3.1, 4.3, 5.1, 6.1, 7.1, 8.4, 9.0 and 10.3 (the last asking for 9.0,
the device's, as an app of iOS 10's SDK could). They are one system's
answer: the abi cases' are every iOS's, and the behaviour cases' are iOS
9's for an app of that SDK -- its UIKit choosing old behaviour by the main
binary's link SDK -- not necessarily those of the system a guest of 2010
ran on. Across the nine, two things change with the SDK. A plain
UIViewController's view is made at the application frame for 2.2.1 to 6.1
and at the whole screen from 7.1. And for 2.2.1 alone, iOS 9 tells a
dialogue's delegate neither that it was presented nor that it was dismissed
by the app, and the dialogue still reads as visible afterwards; both are
iPhone OS 2.0 API that the system of the day did send, so Purple Emulator keeps
sending them and does not follow iOS 9 there. A run of another device goes
beside these under the same pattern of name,
`<device>-ios<system>-sdk<link SDK>.jsonl`. These nine are of format 2
(no `runs`, which compare.py reads as a run of cases, and no `uuid`), and
were made before `cases/floating_point.m` and the example cases, and before
the line bounds options were read as the integer they are: their `CTParagraphStyleGetValueForSpecifier.LineBoundsOptions:4`
says `value` 0 of the bytes `10000000`, read as a single, where a build of
now says 16.

Answers the suite holds Purple Emulator to are copied out of later runs,
most into `tests/data/` beside the check that reads them: libc's time
conversions (`libc.locale.strftime`, `strptime`, `tzname`, `localtime`,
`mktime`, `gmtime`, `timegm`, the run of 2026-12-20 for the last five) are
`device_time_iphone5_ios9.txt`, which
`check_the_time_conversions_answer_as_the_device_did` holds `m32run
--device-time` to; the network interfaces (`net.ifname.*`, a launch of
`only=net.ifname` on 2026-12-20, the same in the builds linked against SDK
9.0 and 4.3) are `device_net_iphone5_ios9.txt`, which
`check_the_network_interfaces_answer_as_the_device_did` holds `m32run
--netnames` to, but for how many addresses each interface has, which are
the host's. The iPhone 5's clock can fall 1024 weeks behind -- iOS 9.0.2
has no fix for the GPS week rollover, and that run's said 2007-05-06 -- so
a line that reads the date (`os.sysctl.kern.boottime`,
`os.clock.agreement`) is only as good as the clock was, which `date` on the
device says before a run; a case under fixed conditions reads none of it.

## The cases

- `cases/widths_foundation.m` (abi): `-[NSScanner scanDouble:]` of "150.5"
  and `scanLongLong:` of "4294967297" and "-2" into eight bytes,
  `scanInteger:` and `scanFloat:` into four; `-[NSTextCheckingResult
  resultType]` and `-[NSDataDetector checkingTypes]`, a uint64_t returned in
  r0 and r1 (and passed in r2 and r3 to `+dataDetectorWithTypes:error:`);
  NSNumber's constructors of every scalar and the boxed NSInteger, long and
  CGFloat, each by -objCType, CFNumberGetType, CFNumberGetByteSize and what
  -getValue: writes into a fence; an NSValue of a long and of an unsigned
  long. And (behaviour) what a number the system made says it is: a property
  list's and JSON's integer and real, a number formatter's, and key-value
  coding's of an array's count, a string's length and a view's `tag` and
  `alpha`.
- `cases/widths_corefoundation.m` (abi): `CFNumberGetValue` of a CGFloat
  1.5, a long 7 and an NSInteger -7, each into its guest width with a guard,
  and the number's type and byte size; every CFNumberType made from a value
  in a fence (-7, or 1.5 for a real; and an SInt64 of 5000000000 and a double
  of 0.1), what it says it is (type, byte size, -objCType) and every type
  read from it into a fence, with whether the read was exact;
  `CFNumberFormatterCreateStringWithValue` of a value read by its type;
  `CGPDFObjectGetValue` of each kind of object in a PDF made in memory, and of
  an integer asked as a real and a real as an integer; and
  `CTParagraphStyleGetValueForSpecifier` of a CGFloat, a byte, the line
  bounds options (an integer, read as one) and the tab stops, each with the
  caller's size, a size too small and a specifier there is none of; and a
  style made of every specifier, each asked back.
- `cases/widths_audiotoolbox.m` (abi): a file stream's and a file's
  properties of a WAV made in memory -- a frame's packet and a packet's frame
  (twenty bytes to the caller), a byte's packet (twenty-four), the format
  list (forty-four an item) and the data format -- each the size its info
  says and what it writes into a fence of the caller's size.
- `cases/widths_uikit.m` (abi): `-[NSLayoutConstraint constant]` of a
  constraint made with 20 (r0 as a float's bits), and `-[SKAction duration]`
  of `moveByX:10 y:20 duration:0.5` (r0 and r1), skipped where SpriteKit is
  not.
- `cases/dialogues.m` (behaviour): what a dialogue the app takes down
  itself with `-dismissWithClickedButtonIndex:animated:` tells its delegate
  -- a UIAlertView animated, a UIActionSheet shown in the window and taken
  down without and with an animation -- and which of it comes before the
  call returns ("returned" in the events). `alert_then_sheet`,
  `alert_then_sheet_plain` and `alert_then_sheet_in_a_turn`: an alert taken
  down from its own `-didPresentAlertView:` with a sheet shown on the line
  after, or a moment later: the sheet's delegate hears that it is up once the
  alert's has heard that it went.
- `cases/dispatch.m` (behaviour): what `dispatch_suspend` holds back and
  what `dispatch_resume` lets go, as a list of events with the resume among
  them -- a serial queue's async and barrier blocks, a queue suspended twice,
  a `dispatch_after` whose time passes while it is held, a queue aimed at a
  suspended one, a group's block and the notify behind it, a
  `dispatch_sync` from the main thread that a pthread's resume lets go, a
  timer source armed before its first resume, a data source cancelled
  before it, and the main queue and a global queue, each resumed from
  somewhere that does not need it. And where a `dispatch_after`'s block
  runs, said by the block itself: on which thread for a serial queue and
  for a global queue, and in what order beside a serial queue's async
  blocks, one given right after it and one given once its time has passed,
  the queue kept busy past that time; and a `dispatch_sync` from the main
  thread that a pthread resumes six seconds later.
- `cases/ownership.m` (behaviour): when an object is freed and what it was
  told, as a list of events -- a UIAlertView's delegate let go of after a
  dismissal by `-dismissWithClickedButtonIndex:animated:` and while the alert
  is up; an object observing itself by KVO; an NSURLConnection's delegate let
  go of right after `-start` on a file: URL; an object captured by a block
  given to `dispatch_async` on the main queue and on a suspended serial
  queue; a UIActionSheet's delegate let go of while the sheet is up, and
  what `-delegate` reads then and after a dismissal; and a
  UIPopoverController's delegate let go of, the popover never shown, which
  a phone may refuse to make at all (a skip). Each of these is asked of
  two classes with the same methods and ivars
  (`cases/ownership_classes.h`): one below NSObject, whose ivars today's
  clang reads at constant offsets and Purple Emulator lays out the guest's
  way behind a stand-in, and one below UIResponder, whose ivars are read
  through their offset globals as the era's compilers read every class's and
  which Purple Emulator makes in place; the second's names end in `.classic`.
- `cases/dyld.m` (behaviour): `dyld_get_program_sdk_version`,
  `dyld_get_program_min_os_version`, and `dyld_get_sdk_version` and
  `dyld_get_min_os_version` of the executable's own header and of image 0,
  called as imports -- the meta line's dlsym is the other way in.
- `cases/floating_point.m` (abi): FPSCR field by field as the process has
  it -- read by an initialiser of the executable before main, in
  `-application:didFinishLaunchingWithOptions:`, on the main thread later,
  on a pthread of the app's own made as the main thread is and made while
  it had FZ and DN clear and the mode toward zero, and on a global queue's
  thread. What scalar VFP, single and double, and NEON make of denormals --
  a sum, a product, products that underflow exactly and rounded, a
  compare, both conversions between the precisions, NEON's VADD, VMUL and
  VRECPE -- and of NaNs -- two quiet ones with their own payloads, a
  signalling one, a quiet single widened -- under FPSCR as the process has
  it, with FZ and DN clear and with both set, which the case writes with
  `vmsr` and puts back; VCVTR, VCVT and VADD, scalar and NEON, under each of
  the four rounding modes; and `CGAffineTransformScale` by a denormal under
  the three, a framework's arithmetic under its caller's FPSCR. (The iPhone
  5's flags there are not the call's alone: under 0x03000000 the first call,
  `.launch`, raised IDC, and the third, `.FZ1DN1`, the same call under the
  same FPSCR, IXC and IDC -- in each of five runs, linked against five SDKs;
  between the two VMRS there is the call through its stub and nothing else.
  Purple Emulator answers IDC, NEON's flush of the input, under all three.)
  Each operation is a naked ARM function that reads its operands from
  memory, and each line has the result's raw bits, FPSCR as it ran and the
  cumulative flags it raised; no float goes through printf.
- `cases/geometry.m` (behaviour), before any window: `[UIScreen
  mainScreen]`'s bounds, scale and application frame, and the view of a
  `UITableViewController` made with `-initWithStyle:` and of a plain
  `UIViewController`, each frame returned through `objc_msgSend_stret` into a
  fence; the table of a grouped one asked through `-tableView`, and the view
  of a subclass of the app's own with no `-loadView` and of one whose
  `-loadView` calls super.
- `cases/fw_openal.m` and `cases/fw_openal_rules.m` (behaviour), sharing
  `cases/fw_openal.h`: what iOS's own OpenAL answers to opening and closing
  a device, to contexts, to its strings and extensions, to how many sources
  there may be and to a buffer filled in each form (`fw_openal_answers`);
  and, a case to each, where it draws the lines Purple Emulator's engine
  draws in its `Rules` (core/src/al_engine.mm): how sources and buffers are
  named -- one at a time in turn, in runs, four at a time, a deleted name
  made again, the first names in a new context and on a device opened again
  (`fw_openal_names`); every source call of a name that is no source -- a
  deleted source's, 0, a buffer's and 0xFEEDFAC (`fw_openal_no_source`); a
  NaN and an infinity given to the listener's position, velocity and
  orientation and to a source's position, velocity and direction, each read
  back by its bits (`fw_openal_listener_nan`); a buffer filled from no data
  or with no bytes, as it was made, filled, taken off a source, filled by
  `alBufferDataStatic` and taken off, and held by a source
  (`fw_openal_empty_fill`); an unqueue of one buffer three times after a
  queue has played out and while it plays with one processed, with how long
  the case waited on a line of its own (`fw_openal_unqueue_past_queue`); a
  source's properties out of their range (`fw_openal_source_ranges`); and
  every kind of call with no context current -- NULL made current, the
  context suspended too, and the context destroyed and its device closed --
  and what is left once the context is current again (`fw_openal_no_context`,
  `fw_openal_no_context_closed`). A device of a name there is none of is
  asked last, in a case of its own (`fw_openal_no_such_device`), its close
  and the open after it steps of their own: on iOS 9.0.2 it opened, and the
  process ended before the next line of `fw_openal_answers`, which asked it
  then, in every run. Nothing is heard: the listener's gain and every
  source's are 0 and every buffer is silence. The cases more likely to end
  the process come later, and a line that leaves nothing the next needs is a
  step of its own.
- `cases/net_ifreq.m` (device), `net.ifreq.*`: what `ioctl` tells a socket of
  one interface, asked by its name -- its address, far end, broadcast address,
  mask, flags, metric, MTU and wire -- for six interfaces, a name that is none
  and the empty one; and of what sockets it may be asked. An address is said by
  what it is the same as in `getifaddrs`'s list, never by itself.
- `cases/net_ifname.m` (device): the network interfaces by name and by
  number -- `if_nametoindex` of lo0, en0 to en2, pdp_ip0 to pdp_ip4, ap1,
  awdl0, utun0, gif0, stf0, ipsec0, bridge0, a name that is no
  interface's and the empty string, each with errno; `if_indextoname` of 0
  to 20 into a fence; `if_nameindex`'s list; `getifaddrs`'s interfaces in
  the order they come, and of each how many entries of each family, its
  flags and its link entry (the sockaddr_dl's index, type, lengths and
  name, and its if_data's type and MTU); the route table's interface list
  (CTL_NET, AF_ROUTE, 0, AF_LINK, NET_RT_IFLIST) of en0's number and of 0,
  its size, its messages and each RTM_IFINFO's sockaddr_dl, as the
  advertising and analytics components of the era walked it for the Wi-Fi
  hardware address; and SIOCGIFCONF's entries, by name, family and length,
  into room for many and for one. A hardware address is said by its length
  and as `02:00:00:00:00:00`, `zero` or `other`, never by its bytes, and
  the addresses of the other families by their family and number alone.
  `m32run --netnames` asks the same through Purple Emulator's bridge (see
  "Under Purple Emulator"). Ask for them alone with `only=net.ifname`.
- `cases/fw_audiosession.m` (behaviour), four cases of a launch of their
  own (`DP_ALONE_CASE`). `fw.audiosession.implicit.froma`: in a process that
  never called AudioSessionInitialize, AVFoundation loaded, each of the
  audio session's properties -- 'othr', 'chsr', 'hwsr', 'acat', 'choc',
  'chic', 'aiav', 'rout' (by its type alone), 'colt', 'iobd' -- by
  `AudioSessionGetPropertySize` and `AudioSessionGetProperty`, and the
  category written through `AudioSessionSetProperty` (the one the stage
  has), at (a) nothing done, (b) `+[AVAudioSession sharedInstance]`, (c)
  `-setCategory:AVAudioSessionCategoryPlayback error:`, (d) `-setActive:YES
  error:` and (d) a second later; then AVAudioSession's own answers,
  `AudioSessionInitialize`, every property again and the session let go
  of: whether AVAudioSession makes the C API's session as
  AudioSessionInitialize does, which Purple Emulator answered '!ini' to
  until the device said it does (docs/audio.md).
  `fw.audiosession.implicit.fromb` is the same from (b), in case asking at
  (a) was what changed (b). `fw.audiosession.rate.c`: after
  AudioSessionInitialize, under PlayAndRecord and then MediaPlayback, 'hwsr'
  written 16000, 8000 and 22050, the session made active and let go of after
  each, and then, active, 16000 and 44100; 'chsr' and 'hwsr' (and
  AVAudioSession's `sampleRate` and `preferredSampleRate`) after each step
  and a second after each that makes it active or prefers a rate while it
  is. `fw.audiosession.rate.objc`: the same through
  `-setPreferredSampleRate:error:`, under PlayAndRecord and Playback, with
  the C API's answers beside. PlayAndRecord may make iOS ask for the
  microphone; `recordPermission` in the lines says what it was.
- `cases/fw_audio_queue_offline.m` (behaviour), `fw.audioqueue.offline.*`:
  when a queue that renders offline (AudioQueueSetOfflineRenderFormat,
  AudioQueueOfflineRender) gives its buffers back and on which thread --
  inside the render, at a turn of the run loop, at its stop or its disposal --
  for a queue made for a thread of its own and one made for the caller's run
  loop, three buffers of 256 frames refilled from the callback and 400 frames
  asked for at a time. The device's lines are
  `tests/data/device_audio_queue_offline_ios9.txt`.
  `fw.audioqueue.offline.two-threads`: two threads that each decode forty
  sounds so, one after another and each on a queue of its own, and how many
  either has done in ten seconds.
- `cases/fw_containers.m` (behaviour), `fw.containers.*`: which of a program's
  own callbacks each call on a CFDictionary, a CFSet, a CFBag and a CFArray
  runs, in order and with what, and what the call answers; and the same for the
  sends Foundation's classes answer for such a container (`.sends`). The
  device's lines are `tests/data/device_containers_iphone5_ios9.txt`.
- `cases/fw_audio_hardware.m` (device), `fw.audiohw.*`: the audio session by
  its C API and by AVAudioSession, inactive and active, and a RemoteIO unit as
  it is made. `fw_audio_io_durations`: the frames the hardware runs at for
  twenty-four preferred I/O buffer durations. `fw_remote_io_set_format`: a
  format given to each side of a RemoteIO unit, the hardware's own among
  them, with its input enabled and not. `fw_converter_unit_packets`: a
  converter unit whose input is IMA4.
- `cases/fw_gles_uniforms.m` (behaviour), `fw.gles.uniform.<program>` and
  `fw.gles.uniform.set.<type>`: the name, size, type and location of every
  active uniform of 43 programs -- vectors, matrices, arrays, samplers, structs
  alone, in arrays and in one another, read in part, whole and in a loop -- and
  which `glUniform` calls set a uniform of each type, with the error of each
  that does not; `many-for-one`, what a uniform holds after several elements for
  it alone. What it runs is `cases/fw_gles_uniforms.h`, which
  `build/metal_gl_check uniforms` runs on a Mac's GPU (docs/graphics.md,
  "Uniforms").
- `cases/fw_gles_state.m` (behaviour), OpenGL ES's own state on both APIs.
  `fw.gles.enum.<ES1|ES2>.<call>`: the values each call that sets it takes, and
  the error of each it refuses. `fw.gles.kept.<ES1|ES2>.<what>`: what
  `glGetFloatv`, `glGetIntegerv` and `glGetBooleanv` say of what was set.
  `fw.gles.names.<ES1|ES2>.<glGet>`: every name of the 65,536 each answers, how
  many values it writes, and what they are in a new context.
  `fw.gles.environment.<mode>.<format>`: the pixel each of ES 1.1's texture
  environments makes of a texture of each format.
  `fw.gles.flat.<colours|lit>.<primitive>.<flat|flat.elements|smooth>`: which
  vertex's colour each primitive of a draw has, or the colour between several;
  `fw.gles.flat.covers.<primitive>`: whether `GL_FLAT` draws the pixels
  `GL_SMOOTH` does, with the back faces culled and with the front ones.
  `fw.gles.buffers.<ES1|ES2>.<kind>`: what mapping, filling and unmapping a
  buffer says where none is bound, where it was given no data yet or none of it,
  and of one of sixteen bytes. What they run is `cases/fw_gles_state.h`, which `build/metal_gl_check state` runs on a Mac's
  GPU (docs/graphics.md, "The state").
- `cases/fw_gles_ground.m` (behaviour), `fw.gles.ground.<format>.<opaque>`: the
  colour seen where a `CAEAGLLayer`'s or a `GLKView`'s picture has an alpha of
  nought over a white window, for each colour format and for a view told that it
  is opaque, that it is not, and told nothing; and what OpenGL says of the alpha.
- `cases/fw_calls_back.m` (device), `fw.callsback.<class>.<setter>`: which of a
  subclass's overrides UIKit's own setters call back into, for a view, a label,
  a button, an image view, a text field, a text view and a scroll view.
- `cases/fw_bundle_urls.m` (behaviour), `fw.bundle-url.<call>`: the string and
  the base of each URL CFBundle and NSBundle answer of the app's own bundle,
  and the path written of it with the base left out. What is listed, and the
  directories beside the resources, are a name and a base on an iPhone 5; a
  single resource is a whole path. The same lists of a bundle with a
  directory and a localisation in it, made in the temporary directory
  (docs/bridge.md, "A path into the bundle").
- `cases/fw_launch_order.m` (device), `fw.launch.order`: what reaches an app
  after its launch callback and in what order -- the launch notifications, the
  first layout and drawing, timers due and not, a display link, performs, a
  run-loop block and a block of the main queue -- each with the milliseconds
  since the launch case began. The bridge serves the main queue by it
  (docs/threads.md, "The main queue is served at the main thread's run loop").
- `cases/fw_out_slots.m` (behaviour), `fw.out.<call>.<ok|fails>`: what 97 calls
  that take an `NSError **` or another slot for an answer do with it when they
  succeed and when they fail -- leave it as it was, write nil or write an
  object. The slot holds a word that names nothing before each (docs/bridge.md,
  "A slot the callee may answer through").
- `cases/fw_view_ends.m` (behaviour), `fw.ends.*`: when a view taken out of
  its superview and released is deallocated -- at that release, as the pool is
  drained or a turn of the run loop later -- for ten kinds of view and the
  states one can be in, a layer and a view controller (docs/uikit.md, "A view
  taken out of its superview"). The iPhone 5 answers alike whatever SDK the
  probe is built against, but for the controller.
- `cases/fw_flip_bars.m` (device), `fw.flip.bars` and `fw.flip.launched`: where
  the bar and the page of a navigation controller stand each time an app that
  flips between two of them puts its view back into the window, both made after
  the launch and both made in it. Read through the bar's superview: asking the
  controller for its -view would itself have the emulator measure its insets again.
- `cases/fw_inset_after_turn.m` (device), `fw.inset.*`: where the pages of a navigation
  controller are whose view the app put into another controller's by hand, in an upright
  window it draws a landscape world in: the first page, one pushed once a host that
  follows the status bar has turned, and the first again. On an iPhone 5 all three fill
  the view and none is scrolled. For a launch of its own.
- `cases/fw_image_named_2x.m` (device), `fw.image.named.2x`: the size and scale of a
  picture asked for by a name that ends in "@2x", by name, by path and as data.
- `cases/fw_picture_files.m` (device), `fw.picture.files.named` and `.file`: which of
  the files of one picture -- the scales' and the devices', each of a width of its own
  (`PICTURES` in build.py, and a catalog) -- an app is given for its plain name.
  `fw.picture.one.*` asks the same with -[UIScreen scale] answering 1, in a launch of
  its own; +imageNamed: does not go by it.
- `cases/fw_holders_end.m` (behaviour), `fw.holders.*`: when an object of the
  probe's own is deallocated that an array, a dictionary, a set, a
  notification, an invocation, a timer, a view or a navigation controller held
  and nothing else did, once the holder is let go of: before that, at its
  release, as the pool is drained, later, or not within two seconds
  (docs/bridge.md, "What is held of a guest's object").
- `cases/fw_subclass_ends.m` (behaviour), `fw.subclass.*`: whether what a web
  view and a search display controller made for themselves goes with them, for
  the class itself and for a subclass of the probe's.
- `cases/fw_kept.m` (behaviour), `fw.kept.*`: whether what a framework answers
  -- a bundle's paths and URL, a device's name, the languages, a named picture,
  a colour, a font -- is still there once the pool is drained and a second
  later, and whether the next ask is answered with the same object
  (docs/bridge.md, "What is held of a guest's object").
- `cases/fw_cell_background.m` (behaviour), `fw.cellback.<table>.*`: what is
  seen behind the cells of a plain and a grouped table -- left alone, coloured,
  given nil or a view, before and as they are shown -- as the table is
  recoloured and its rows asked for again (docs/uikit.md, "What is behind a
  table's cell"). To be asked of a build for each SDK.
- `cases/fw_cell_reuse.m` (device), `fw.cellreuse.*`: which of the cells it has
  made `-dequeueReusableCellWithIdentifier:` gives each row, as a table is read
  again with as many rows, fewer and more, with two kinds of cell, scrolled, and
  has rows read again, taken out and put in; and the same of a registered class
  (docs/uikit.md, "What today's UIKit does by default that iOS 9 did not"). To
  be asked of a build for each SDK.
- `cases/fw_placeholder.m` (device), `fw.placeholder.*`: the colour a text
  field's placeholder is drawn in and says it has, by the field's ground, border
  and colours, and one the app gave a colour; and the field of a search bar
  (docs/uikit.md, as above). To be asked of a build for each SDK.
- `cases/fw_layer_bytes.m` (behaviour), `fw.layerbytes.*`: which of the bytes
  a program goes on writing the screen shows of an image over them, by a
  layer's contents, a copy, a part and an image view, and which a drawing
  does (docs/bridge.md, "An image over the guest's own buffer").
- `cases/fw_bonjour_search.m` (behaviour), `fw.bonjour.*`: what a program is
  told of a Bonjour search for a type nobody offers, by NSNetServiceBrowser,
  CFNetServiceBrowser and DNSServiceBrowse: as it is asked for, asked for
  again, and stopped (docs/bridge.md, "GameKit's GKSession and the local
  network"). It offers nothing on the network.
- `cases/fw_root_later.m` (device), `fw.root.*`: what becomes of a window and of
  the views an app put straight into it, scaled, turned and level, when the
  window is given its root controller after the launch: a second later, and as
  the app has become active. To be asked for by name, in a bundle linked before
  iOS 6 (docs/uikit.md, "A window that is given a root later").
- `cases/fw_swizzled_widths.m` (device), `fw.widths.*`: a framework method the
  app has put a function of its own in place of, by each way the runtime has:
  what the function is told and what the caller is answered, for a CGFloat, an
  NSUInteger, a double, a long long and a struct; and how the runtime spells
  each method's types (docs/bridge.md, "The types a guest asks for").
- `cases/fw_invocation_widths.m` (device), `fw.inv.*`: the same values through an
  invocation the app makes of a signature it asked for, made or spelled, and
  through one it is handed to forward.
- `cases/fw_application.m` (device), cases of a launch of their own, asked for by
  `Documents/devprobe-only` alone, `fw.application.*`: what UIKit says to an application of
  the app's own class where the delegate has no method for it, and (`.order`) which hears
  first, the delegate or an observer from before the launch. For the last the app is to be
  opened again from outside once it has left. `src/main.m` picks the class of the
  application and of the delegate by the case's name.
- `cases/fw_turn_order.m` (device), of a launch of its own as well, `fw.turn.order.*`: the
  order in which the delegate, observers of the notifications and a controller are told that
  the device was turned. The app's Info.plist must name both landscapes, and set
  `UIViewControllerBasedStatusBarAppearance` to false for a bar an app linked against 7.0
  sets itself; of a build for each SDK. It turns the phone itself; in a simulator it waits
  up to fifteen seconds for each turn to be made by hand.
- `cases/fw_turn_sizes.m` (device), four launches of their own (`fw_turn_sizes`,
  `fw_turn_sizes_presented`, `fw_turn_sizes_first` and `fw_turn_sizes_back`), with the same
  Info.plist and builds, `fw.turn.sizes.*`: what the controllers of a window are told of a
  turn since iOS 8, by its size or by the three older messages, as children, as pages of
  UIKit's containers, under a presented one and once they are back.
- `cases/fw_device_told.m` (device), of a launch of its own, with the same Info.plist and
  builds, `fw.device.told.*`: what an app hears as it sets its device's orientation, by the
  key and by the private method, sent, performed and invoked, to one it turns to and to one
  it does not, and as it asks to be turned to where the device is.
- `cases/fw_added_to_shown.m` (device), `fw.added.*`: every appearance message
  of a controller whose view goes straight into a window that is shown and has no
  root: a plain one's, a navigation and a tab bar controller's, one made the root
  on the next line, one with another window or the status bar's orientation said
  after it. To be asked for by name, of a build for each SDK, one linked before
  iOS 5 among them (docs/uikit.md, "A window the launcher gave a root").
- `cases/fw_lent_released.m` (device), `fw.lent.*`: the reference count of a few
  objects as a framework hands them over, and what a `CFRelease` comes to of a
  file's URL the program was only lent, made as it is launched. Asked for by name
  (`fw_lent_released`): an iPhone 5 of iOS 9 ends it there, with
  `fw.lent.released.lived` unsaid, and Purple Emulator declines the release (see
  [bridge.md](../../docs/bridge.md#what-is-held-of-a-guests-object)).
- `cases/fw_let_go_shown.m` (device), `fw.letgo.*`: when such a controller is
  deallocated once the app has let go of it, and what becomes of its view: by a
  plain release, at the end of a fade, with a list that has it too, after
  another's view. The cases `fw_let_go_shown`, `fw_let_go_fade`, `fw_let_go_out`,
  `fw_let_go_held` and `fw_let_go_next`, each to be asked for alone; built against
  7.0, `fw_let_go_out` ends the process on iOS 9.
- `cases/fw_bar_item_views.m` (device), `fw.itemview.*`: the size and the place of
  a view an app gives a bar as an item's or as the title, by what it is, framed
  before the bar is shown and after, and fitted. The cases `fw_itemview_nav_one`,
  `fw_itemview_nav_two`, `fw_itemview_title`, `fw_itemview_tool_one` and
  `fw_itemview_tool_two` (docs/uikit.md, "A view given to a bar").
- `cases/fw_property_list.m` (device), `fw.proplist.*`: the properties some of the
  system's classes list, which of NSObject's key-value coding refuses, and a class of the
  app's that declares two again. The cases `fw_proplist_nsobject`, `fw_proplist_again` and
  `fw_proplist_others` (docs/bridge.md, "The properties a class is asked for").
- `cases/fw_nav_bar_row.m` (device), `fw.navrow.*`: where a navigation bar puts the
  items at its ends and its title, by what they are and what spaces are among them,
  one of less than nothing too. The cases `fw_navrow_views` and `fw_navrow_systems`
  (docs/uikit.md, "A view given to a bar").
- `cases/fw_crowded_toolbar.m` (device), `fw.crowd.*`: where the items of a toolbar
  lie, and whether any is put away, by how wide and how high they are and what
  spaces are between them, and after others are set. The cases
  `fw_crowded_toolbar_row`, `fw_crowded_toolbar_kinds` and `fw_crowded_toolbar_later`
  (docs/uikit.md, "A full toolbar").
- `cases/fw_mask_subview.m`, `fw.mask.*`: a view that is another's mask and is
  made its subview, or another's, in either order and by three sends: what is the
  mask and what the subview afterwards (docs/bridge.md, "A name the framework took
  since"). UIKit raises for it since iOS 26.
- `cases/fw_taken_and_put_back.m` (device), `fw.putback.*`: what a navigation
  controller, its page and its delegate hear as the app takes its view out of the
  window and puts it back, and of a page pushed and popped after that. The cases
  `fw_putback_plain`, `fw_putback_once`, `fw_putback_flip`, `fw_putback_root` and
  `fw_putback_page`, each to be asked for alone (docs/uikit.md, "A window the
  launcher gave a root").
- `cases/fw_window_end.m` (device), `fw.window.end.*`: what goes, and when, with
  a window the app made, showed and lets go of, by what is in it and who else
  holds that (docs/uikit.md, "A window the app lets go of").
- `cases/fw_window_turn.m` (device), `fw.windowturn.*`: the transform, the
  frame, the bounds and the middle of a window as it is made, shown, turned a
  quarter, given bounds the long side across, scaled, moved and framed, at
  once and a moment later, with and without a landscape status bar and a root
  controller; and the same of a small window, with where it is in the first
  one (docs/uikit.md, "A window the app turns").
- `cases/fw_window_frame.m` (device), `fw.windowframe.*`: where a window lies
  that is made, or framed later, larger than the screen, below the status bar or
  beside the screen, and where a view at its corner is seen; and the same under
  a landscape without a status bar, `fw_window_frame_sideways`, to be asked for
  alone (docs/uikit.md, "A window the app turns").
- `cases/fw_window_stack.m` (device), `fw.stack.*`: the order of a window's
  views as an app moves them, its controller's view added by hand or the
  window's root, plain or of the app's own class (docs/uikit.md, "What a
  presented page is in").
- `cases/fw_second_controller.m` (device), `fw.second.*`: what becomes of a
  controller's view that goes into the window of an app already in landscape,
  beside the first controller's view and once that is gone, by what its
  controller accepts. To be asked for by name, in a bundle linked before iOS 6
  whose Info.plist starts it in landscape (docs/uikit.md, "A later controller's
  view is left upright").
- `cases/fw_second_in_front.m` (device), `fw.second.front.*`: which of two
  controllers' views put into the window at the launch UIKit turns, by which
  lies in front, which was put in once more and what the second accepts. Each is
  a launch of its own, asked for by name, in a bundle linked before iOS 6 whose
  Info.plist names no orientation (docs/uikit.md, the same section).
- `cases/fw_next_controller.m` (device), `fw.next.*`: a controller's view that
  takes the place of another's in the window after the launch, the first of a
  controller that is upright alone and the next of one that takes the landscapes
  alone, or every orientation: whether UIKit turns it as it goes in, with the
  device held on its side before or turned after, with the status bar set by the
  app, and with the first controller let go. Each case is a launch of its own,
  asked for by name, in a bundle linked before iOS 6 (docs/uikit.md, "An app
  turned for a later controller").
- `cases/fw_character_table.m` (behaviour), `cmap.*`: the directory of a
  font's table of characters, for Hiragino, STHeiti, Helvetica and Arial, and
  what an app gets for four characters that reads the first subtable as a
  format 4 one; and whether CoreText hands out the same table (docs/bridge.md,
  "A font's table of characters").
- `cases/fw_same_string.m` (device): whether what is made out of a string, an array,
  a dictionary, a set or a data is the object itself with a reference more
  (`fw.same.*`), for strings of fifty origins; and of which kind, to be written to or
  not, what each initialiser with a list or a format makes, asked of a class and of
  its mutable twin (`fw.kind.*`; docs/bridge.md, "The kind an initialiser makes").
- `cases/fw_string_before.m` (device), `fw.before.*`: what a string answers for the
  character at -1, by how it was made, and for a range that begins there, by each send
  that takes one and by CoreFoundation's own two functions; and what a deletion, an
  insertion, a list and a data do with such a place. The one that ends the phone's
  process is a case of its own (docs/bridge.md, "A place before a string's first
  character").
- `cases/fw_asked_last.m` (device), `fw.asked.*`: what a controller that takes the
  landscapes alone is asked and told about the orientation, in order, and how its view,
  the view beside it and the window lie, once the launch is over and after each turn of
  the device: with its view put into the window in the ordinary way, in the window before it
  was the controller's (by its own `-loadView`, by `-setView:`, out of a nib), as another
  controller's before, and beside a GL view that fills the window; and with a controller that
  takes LandscapeLeft alone, where the app sets the status bar to portrait before the view
  goes in (`.said`), once the window is shown (`.late`) or never (`.silent`). Each is a launch
  of its own, asked for by name, in a bundle linked before iOS 6 (docs/uikit.md, "A controller whose
  view was in the window first").
- `cases/fw_shared_view.m` (device), `fw.shared.view.*`: one view given to two
  controllers: which of them UIKit asks about the orientation and tells of the
  turn at the launch, by what each accepts, by whether the view was in the window
  before, and when the first is given it again. To be asked as the one above
  (docs/uikit.md, "One view given to two controllers").
- `cases/fw_turned_dialogue.m` (device), `fw.dialogue.*`: where a view lies in
  the landscape picture, and where it says it is, that an app put into its
  window beside the controller's view and turned itself: turned there, moved
  afterwards, turned before it went in, and not turned; and one of the whole
  screen's size, turned there and before. To be asked as the one
  above (docs/uikit.md, "A view the app turned for its upright window").
- `cases/fw_bar_asked.m` (device), `fw.barasked.*`: what
  `-[UIViewController interfaceOrientation]` answers once the app has set the
  status bar by itself: for a controller whose view went into the window as the
  app launched, by what it accepts and how it was put in; for others beside it,
  inside it, in a second window, nowhere and taken out again; for a navigation
  controller and its page; and for one made for the question that refuses the
  bar's orientation. Each launch makes one window, so each is asked for alone
  (`only=fw_barasked_others`); the SDK the bundle is linked with and the
  orientations its Info.plist names decide the rest (docs/uikit.md, "A
  controller's own orientation").
- `cases/fw_present_at_once.m` (device), `fw.atonce.*`: what a presentation and
  a dismissal have done when the call returns and what is left for later: what
  the controllers were told and whose views are in a window, one screen, one
  after another, two over each other, from a `-viewDidAppear:`, with an animation
  and from a completion. To be asked of a build for an SDK before iOS 8 and of
  one for a later (docs/uikit.md, "A screen presented or dismissed at once").
- `cases/fw_removed_presenter.m` (device), `fw.remover.*`: what a window holds
  after a dismissal whose presenter's view the app takes out on the next line,
  with an animation and without, and the other way round; and where the dismissal
  is asked for as an alert's delegate hears that the alert went
  (`fw_removed_presenter_told`, `fw.remover.told.*`).
- `cases/fw_popover_fit.m` (device), `fw.popover.*`: how much of a page an app
  puts into a popover can be seen -- too wide, too tall, small, a table, under a
  bar, one that names its size itself early and late, and one pushed. An iPhone
  raises for the class, so it is for an app that is told it is on an iPad: a
  build whose Info.plist has `UIDeviceFamily` 2 alone (docs/uikit.md, "An iPad
  app's popover on a phone").
- `cases/fw_split_view.m` (device), `fw.split.*`: where an iPad's split view has its
  two pages, and what they and its delegate hear, as it is made, shown, asked for
  its first page and given another second one; one told to keep the first in, one
  with no delegate, one that is a tab's, one that places its pages itself, and one
  on its side. On an iPhone it has UIDevice say it is an iPad, for itself alone. To
  be asked of a build for an SDK before iOS 5.1, one for a later and one for iOS 7
  (docs/uikit.md, "An old iPad app's split view"). It takes 17 seconds.
- `cases/fw_glk_snapshot.m` (device), `fw.glk.*`: what a `GLKView`'s `-snapshot` is, for a
  view its delegate draws and for one that draws itself, opaque and not: its size, its
  scale, its kind of alpha and the colour of each quarter; which context is current after
  it; and what `-deleteDrawable` leaves.
- `cases/fw_search_bar_parts.m` (device), `fw.searchbar.*`: the views a `UISearchBar` says
  it has, plain, with its Cancel button and with scope buttons; where a view of the app's
  goes that is put in by index, below or above the field, on top or at the back; and what
  becomes of the background hidden, made clear, taken out and put back (docs/uikit.md, "The
  parts of a search bar").
- `cases/fw_control_parts.m` (device), `fw.parts.*`: the views UIKit's controls say they
  have, two deep, whose subview each says it is, and where a view of the app's goes that is
  put in by index or sent to the back (docs/uikit.md, "The parts of a control").
- `cases/fw_bar_ground.m` (device), `fw.ground.*`: a view put into a navigation bar, a
  toolbar and a tab bar at each place: where the bar says it is, whether it is seen between
  the buttons, whether they are touched through it, and the same after the bar's next items.
  `fw_bar_ground` has the navigation bars and `fw_bar_ground_low` the others, of 13 seconds
  each.
- `cases/fw_parts_changed.m` (device), `fw.changed.*`: what becomes of a page control's dots,
  the segments of a segmented control, a picker's parts, a progress view's pictures and the
  ground of a navigation controller's two bars as an app changes them.
- `cases/fw_segment_colour.m` (device), `fw.segcolour.*`: what the tint an app gives a segmented
  control colours, read out of a picture of it: the ground and the word of the chosen segment and
  of another, by the style, in bars of several colours, in a tinted view, for light colours and
  with words' colours and a picture given too; and what it answers for its style.
- `cases/fw_segment_words.m` (behaviour), `fw.segwords.*`: where the word or the picture of
  each segment lies before a segmented control is laid out, as its own `-layoutSubviews`
  returns in a subclass's, and after the next layout (docs/uikit.md, "The parts of a control").
- `cases/fw_search_display.m` (device), `fw.search.*`: what a `UISearchDisplayController`
  does as a search begins, as something is typed and taken out again, as the Search key,
  Cancel and the dark page are pressed, and as an app begins and ends one itself; with
  the search bar in the table's header, above the table, in the navigation bar, and in a
  page that is its table. Each step says where everything is and what the delegates heard
  (docs/uikit.md, "The era's search screen"). `fw_search_header` and its seven sisters take
  13 seconds each and are asked for by name.
- `cases/fw_web_agent.m` (device), `fw.web.agent.*`: what a page is told of the browser
  and the device it is in, by `navigator`, `screen`, its style sheets and `matchMedia`;
  which names of the era's WebKit it finds; what it hears of a change to its document;
  the user agent its delegate and a server on the device itself are given
  (docs/uikit.md, "What a page is told of its device"). A build for an SDK before iOS 9
  asks the server: a later one is not let load from it. `fw_web_agent_registered`,
  `fw_web_agent_set` and `fw_web_agent_first`, each asked for by name, give an app's
  pages an agent of its own by its defaults.
- `cases/fw_web_goes.m` (device), `fw.web.goes.*`: which of the addresses a page goes to
  its delegate is asked about, from one piece of script, from timers, from frames and as
  the page loads.
- `cases/fw_web_sql.m` (device), `fw.web.sql.*`: what a page hears of its Web SQL
  databases -- what an error callback's answer does to the transaction, the order the
  callbacks come in, how values are bound, and what each mistake throws or says.
  `fw_web_sql_more` is the second half, for a run of its own.
- `cases/fw_web_timers.m` (device), `fw.web.timers.*`: the order a page's timers go off in,
  those of no time at all among them.
- `cases/fw_web_values.m` (device), `fw.web.values.*` and `fw.web.pages.*`: what each of
  `UIWebView`'s properties is until it is set, and is once it has been (`fw_web_values`);
  and how a page of six boxes is laid out in pages (`fw_web_pages`), with each mode, length,
  gap and breaking mode, and with `scalesPageToFit`: how many pages, how large what scrolls
  is, and where each box went.
- `cases/fw_web_width.m` (device), `fw.web.width.*`: how wide `UIWebView` lays a
  page out and how large it draws it, with `scalesPageToFit` off and on, for six
  viewport tags, two widths of the view and a page with a table wider than it
  (docs/uikit.md, "How wide a web page is laid out"). It takes 50 seconds; a page
  that had not been loaded says it was drawn 0 across, and is to be asked again.
- `cases/fw_web_heights.m` (device), `fw.web.heights.*`: the size of its window a page
  is told as it is read, as it is ready, as it is loaded and after, for three viewport
  tags, with `scalesPageToFit` off (`fw_web_heights`) and on (`fw_web_heights_fit`), and
  how a page that zooms itself to that size comes out.
- `cases/fw_keyboard_told.m` (device), `fw.keyboard.*`: which of UIKit's
  notifications about the keyboard an app hears as it goes from one text field to the
  next (`fw_keyboard_fields`), from one field of a page to the next
  (`fw_keyboard_page`), and between a field in the key window and one in a window that
  was only shown (`fw_keyboard_window`). See docs/uikit.md, "What an app hears of the
  keyboard".
- `cases/fw_keyboard_says.m` (device), `fw.keyboardsays.*`: every key such a
  notification carries, and the frame as the page has it by `-convertRect:fromView:`,
  upright (`fw_keyboard_says`) and in a page that takes both landscapes
  (`fw_keyboard_on_its_side`), for a bundle whose plist names one. To be asked of a build
  for an SDK before iOS 8 and of one for a later.
- `cases/fw_content_size.m` (device), `fw.contentsize.*`: a plain, a navigation, a
  tab bar and a table controller's `contentSizeForViewInPopover` and
  `preferredContentSize` as they are made and as each is set. To be asked of a
  build for an SDK before iOS 7 and of one for a later.
- `cases/fw_table_ground.m` (device), `fw.tableground.*`: the colour and the
  pixels of a plain and a grouped table where it has no rows, with a background
  view of the app's, with none and with a colour, and the ground of the view each
  of UIKit's controllers makes. To be asked of a build for each SDK
  (docs/uikit.md, "What is behind a table, and behind a tab bar controller's
  page").
- `cases/fw_nib_colour.m` (device), `fw.nib.colour.*`: what `UIColor` reads of an
  archive that names a colour by the method that makes it, as nibs of the first
  SDKs did (docs/uikit.md, "What is behind a table, and behind a tab bar
  controller's page").
- `cases/fw_when_loaded.m` (device), `fw.whenloaded.*`: when a tab bar controller
  and a navigation controller load their pages' views: as they are given them, as
  a tab is chosen, as their own view goes into a window, or as that is laid out;
  and which tab is chosen meanwhile. To be asked of a build for an SDK before iOS
  5 and of one for a later (docs/uikit.md, "When a tab bar controller loads its
  first page"). It takes 30 seconds.
- `cases/fw_nested_appearance.m` (device), `fw.nested.*`: which controllers
  UIKit tells that their view appears and disappears where one's view is inside
  another's, put there by `-addSubview:` alone, straight in the window, in a
  plain view and as a child, with the outer one and the inner one presenting; and
  the same of a class with a method for the second half of each pair alone
  (`fw_nested_late`, asked for alone). To be asked of a build for an SDK before
  iOS 5 and of one for a later (docs/uikit.md, "A controller inside another's
  view").
- `cases/fw_nested_shows.m` (device), `fw.nested.shows.*`: what a navigation
  controller tells its delegate of its pages, and what it and they hear of
  appearing, while its view is in another controller's: there before the
  window, put in later, sent the pair by hand, with a page pushed after, and
  taken out and put in again. To be asked of a build for an SDK before iOS 5 and
  of one for a later (docs/uikit.md, "A controller inside another's view").
- `cases/fw_parent_key.m` (device), `fw.parentkey.*`: a controller whose parent
  the app says itself, by the key `parentViewController` or in a method of its
  own, and whose view goes into the parent's view, another controller's or the
  window: whether UIKit raises, what the page is told, which navigation
  controller it has and who presents for it; and a child made with
  `-addChildViewController:`. To be asked of a build for an SDK before iOS 5, of
  one for 5.0 and of one for a later (docs/uikit.md, "A parent the app says").
- `cases/fw_presented_in.m` (device), `fw.presentedin.*`: which views are above a
  presented controller's and above the presenter's, while the one is up and a
  second after it was dismissed, with an animation and without: for a presenter
  whose view is in a view of the app's, in the window itself, and the root's. To be
  asked of a build for an SDK before iOS 8 and of one for a later (docs/uikit.md,
  "What a presented page is in").
- `cases/fw_page_within.m` (device), `fw.pagewithin.*`: which views UIKit turns
  where a presented page holds another controller's view, refuses the landscape
  that one accepts, is a navigation or a tab bar controller, comes a second time or
  says nothing of the orientation; in an app whose first controller takes the landscape and in one that draws its
  own (`drawn`). To be asked for by name, `fw_page_within` in a bundle linked before
  iOS 6 whose Info.plist starts it in landscape and `fw_page_over_drawing` in one
  that names no orientation (docs/uikit.md, "A controller inside another's view").
- `cases/fw_shown_layout.m` (device), `fw.shown.layout.*`: when the turned view of an
  app's first controller is laid out, among the callbacks of its turn and the lines of
  the launch: put in with `-addSubview:` before the window is shown (`added`) and after
  (`nothing`), and as the window's root before (`root`) and after (`shown`). One to a
  launch, asked for by name, in a bundle linked before iOS 6 that names a landscape or
  no orientation (docs/uikit.md, "A guess is turned as its view goes into its window").
- `cases/fw_back_to_a_turned.m` (device), `fw.back.nav`, `.nav.still` and `.plain`: how the
  view a page went over stands, in an app that sets the bar itself: before, with the page up,
  on the line after its dismissal and a second later, for a navigation controller and for a
  page by itself. One name a launch, of a build as the next one's (docs/uikit.md, "What a
  presented page is in").
- `cases/fw_mind_changed.m` (device), `fw.mind.upright`, `.all`, `.pushed`, `.back`, `.page`,
  `.page.same`, `.down`, `.held`, `.held.back`, `.plain`, `.turned` and `.turned.no`: what is
  asked of a controller that has come to take other orientations than at the launch, and which
  way up it and the bar are, as a page goes up over it and is taken away, or the device is
  turned. One name a launch, of a build for an SDK before iOS 6 in a bundle that names a
  landscape alone (docs/uikit.md, "A page decides which way up").
- `cases/fw_page_beside_the_game.m` (device), `fw.beside.in`, `.after`, `.plain`, `.straight`
  and `.again`: what a library's controller is asked and told whose view lies over a landscape
  game's in a view the library turned itself, and how both stand, as the view goes in, a second
  later and as it is taken out. One name a launch, of a build as the next one's (docs/uikit.md,
  "A view the app turned for its upright window").
- `cases/fw_holder_goes_in.m` (device), `fw.holder.in.nav`, `.tabs`, `.navboth`, `.navlater`
  and `.plainlater`: how a navigation or a tab bar controller of UIKit's and its page stand,
  which way up the bar and both controllers say they are, and what the page has heard, as the
  holder's view goes into the window, as that is shown and two seconds later. One name a
  launch, of a build for an SDK before iOS 6 in a bundle that names no orientation
  (docs/uikit.md, "A guess is turned as its view goes into its window").
- `cases/fw_bar_other_way.m` (device), `fw.bar.otherway.right`, `.left` and `.shown`: how a
  landscape game's window, its controller's view and its picture stand as the game sets the
  status bar to one of the landscapes itself while it launches, whichever its controller was
  turned for; `shown` in a window that was shown first. One name a launch, of a build for an
  SDK before iOS 6 in a bundle that names no orientation (docs/uikit.md, "A window that is
  given a root later").
- `cases/fw_bar_over_a_page.m` (device), `fw.bar.page`: what a landscape game's window,
  its controller, its view and the status bar are as it puts an upright page into the
  window and sets the bar upright, and after it has taken the page out. To be asked for by
  name, `fw_bar_over_a_page`, of a build for an SDK before iOS 6, in a bundle that names a
  landscape or no orientation (docs/uikit.md, "An upright page over a landscape game").
- `cases/fw_window_points.m` (device), `fw.window.points`: the bounds of an app's first
  window that starts in landscape, and a point and a rectangle of its page taken to the
  window and to nil and back. To be asked for by name, of a build for an SDK before iOS 6,
  of 7 and of 8.0, in a bundle that names a landscape (docs/uikit.md, "An app that draws
  upright into its turned view").
- `cases/fw_gl_scale.m` (device), `fw.gl.scale.*`: the scale of an OpenGL ES view that
  nobody chose and of one the app chose before it was in a window, and the width of its
  storage, for a plain view, one with a `-drawRect:` of its own and a GLKView; and a scale
  chosen between two storages (docs/graphics.md, "The scale a view is drawn at").
- `cases/fw_presenter_put_back.m` (device), `fw.putback.*`: which views are above a
  presented page as the call returns and a second later, and the order of the
  window's children where the app put the presenter's view back into the window and
  then brought `[page.view superview]` to the front. To be asked of a build for an
  SDK before iOS 8 and of one for a later (docs/uikit.md, "What a presented page is
  in").
- `cases/fw_presenter_within.m` (device), `fw.within.*`: what the view of a presenting
  controller is in, where it lay in another controller's, while the page is up, on the
  line after it is dismissed, with an animation and without, and a moment later; and
  what the window is left with where the app takes that view out. To be asked of a
  build for an SDK before iOS 8 and of one for a later (docs/uikit.md, "What a
  presented page is in").
- `cases/fw_see_through_bar.m` (device), `fw.seethrough.*`: where a navigation
  controller lays its page, a plain view and a table, under a bar given each style
  and told to be translucent or not, in both orders, with background pictures with
  and without clear pixels, with a toolbar of either kind, and with the word given
  once it is shown. About a minute long, and it lays the window out before each
  answer: a phone whose screen has gone dark does not. To be asked of a build for
  an SDK before iOS 7 and of one for a later (docs/uikit.md, "A bar the app asked to
  be seen through").
- `cases/fw_bar_page.m` (device), `fw.bar.page.*`: where a navigation bar stands and where
  the page under it begins, with the status bar shown and hidden, for a page and a table,
  in tabs and presented, under a bar of each look and with none; of a build for each SDK
  (docs/uikit.md, "The page under a navigation bar").
- `cases/fw_nav_toolbar.m` (device), `fw.foot.*`: where a navigation controller's toolbar
  stands, whose view it is in, where the page above it ends and where its items lie, with
  and without spaces between them, over a page, a table and in tabs; `fw_nav_toolbar_then`
  is what becomes of it as it is shown, hidden and given other items, and as a page that
  hides it comes and goes. `fw_nav_toolbar_sizes` is what the system's bars say they fit, and
  `fw_nav_toolbar_across` the same page on a phone on its side, for a bundle whose plist names
  the landscapes alone. Of a build for each SDK (docs/uikit.md, "The toolbar at the foot of a
  page").
- `cases/fw_own_methods.m` (device), `fw.own.*`: which of the methods apps replace each
  class of UIKit has of its own, and does not take from a class above (docs/bridge.md, "The
  class a method is changed on").
- `cases/fw_bar_colours.m` (device), `fw.barcolours.*`: the colour of a navigation
  controller's bar, a navigation bar, a toolbar and a search bar at the top, in the
  middle and at the foot, and the brightest and darkest of their title and button,
  for each style, a tint, a tint of less than its full strength, a background colour
  and a picture. Of the same two builds (docs/uikit.md, "The colour of an old bar").
- `cases/fw_movie.m` (behaviour), `fw.movie.*`: what a film's player says of itself
  as it is made, and which notifications it posts, in what order and in what state:
  prepared, played to its end, played again, paused, looped, given another film,
  stopped at once, as it ends and once it is over, shown over the screen, and given
  a file that is not there. Two cases, `fw_movie` and `fw_movie_more`, for one run
  of all is long. Its films are in `cases/fw_film.h` (docs/uikit.md, "An app's
  film").
- `cases/fw_movie_era.m` (behaviour), `fw.era_movie.*`: where a film goes that is
  only told to `-play`, as all were before iPhone OS 3.2: its window and what is in
  it, and the app's own window, bar and key window meanwhile and afterwards. To be
  asked of a build for an SDK before 3.2 and of one for a later. `fw_movie_era_thread`
  has a thread of the app's own start, stop and let go of it (docs/uikit.md, "An app's
  film").
- `cases/fw_movie_controller.m` (behaviour), `fw.movie_controller.*`: what the view of an
  `MPMoviePlayerViewController` is beside its player's, for an app that puts the one into
  its window and takes the other out, and what of the app's window is seen then: one view
  on an iPhone 5, for builds of SDK 4.3 and 6.1 alike (docs/uikit.md, "An app's film").
- `cases/fw_film_windows.m` (behaviour), `fw.film_windows.*`: which window is the app's
  key one as a film goes fullscreen and comes back, and what is seen once the app shows
  the one it had noted again. `fw_film_asked_early` asks before the film's view is in a
  window, and `fw_film_out_of_its_controller` has a film controller's view turned and the
  player's put into the window (docs/uikit.md, "An app's film").
- `cases/fw_fonts.m` (behaviour), `fw.fonts.*`: the parts of the fonts, and the
  size a text is said to have by every form of `-sizeWithFont:`, by the
  drawings and by a label: at each size of a font's, within a height
  (`fw_string_heights`), of nothing, with a line's end last and of so many
  lines (`fw_string_ends`). Linked against 4.3 and 6.1 the device answers whole
  points and lines as high as the ascender and the descender rounded up;
  against 7.0 a string in fractions and a label in whole points; against 8.0 a
  label in halves of a point.
- `cases/fw_view_given.m` (behaviour), `fw.view_given.launch`: what else in a
  window is laid out as a landscape controller's view goes into it and is turned:
  a view beside it, one laid out before, one put in after, one of another window;
  with the window shown or not, and with the controller as its root. UIKit turns
  once in a launch, so a launch has one of the seven ways and the next run the
  next: run it seven times.
- `cases/fw_own_name.m` (behaviour), `class.*`, `instance.*`, `array.*` and the rest:
  the name a class of the app's own has in what a framework writes, asked of the class,
  of an instance, observed or not, of a view and a controller, of collections of both and
  of the reasons of three exceptions; and the name of a class of Foundation's or UIKit's
  asked in the same way. An address that is the object's `%p` is said as `0xOWN`
  (docs/bridge.md, "A class's name in a framework's text").
- `cases/fw_button_look.m` (device), `fw.button.*`: what a button of UIKit's
  own look (type 1) draws for an app of each SDK: its ground, its title's
  colours, the picture it is given, held down and not enabled, and the size it
  fits. Made in code, archived and read back, and as a class of the app's own,
  with a custom button beside them. An app linked before 7.0 has the white
  rounded button and its picture in its own colours, one linked later a title
  and a stencil in the tint's.
- `cases/fw_picker_ground.m` (device), `fw.picker.*`: what a picker and a date
  picker are drawn on, by the pixels of a corner and of the edges: a picker
  as it is made, one with a clear background colour, one that shows its
  selection, and a date picker. To be asked of a build for each SDK
  (docs/uikit.md, "An old app's wheels are on white").
- `cases/fw_nib_view.m` (device), `fw.nib.*`: the size of a controller's view
  out of its own nib as `-awakeFromNib` finds it, as the launch callback does
  and as the root of a window, for four sizes and masks, and of the view of a
  controller made in code, which has the nib's; and the same of a controller
  whose own `-loadView` calls super (`.super`, `.own`), and of one whose archive
  names no nib and whose class answers `-nibName` (`.names`). To be asked from
  the main nib, as a game asks it, the bundle's Info.plist is given `FWNibMain`
  as its `NSMainNibFile` and an orientation to start in (docs/uikit.md, "A view
  out of a nib, brought to the screen").
- `cases/fw_nib_inline.m` (device), `fw.nib.inline.*`: the same of a view
  archived with its controller in one nib, read with
  `-loadNibNamed:owner:options:`: from `-initWithCoder:` to a turn of the run
  loop after it was put into another view, for three sizes and masks and for a
  controller with "Resize View From NIB" off (the same section).
- `cases/fw_main_storyboard.m` (device), `fw.board.*`: which window the first scene
  of the storyboard an Info.plist names is put in, who is asked for one and told, and
  which window is shown after the launch, for twelve delegates: with and without a
  `window`, and with one of the app's own put in its place, beside it or there from the
  start. Each is asked for by name in a launch of its own through the file
  `Documents/devprobe-only`, of a bundle whose Info.plist is given `FWMain` as its
  `UIMainStoryboardFile` (docs/uikit.md, "The storyboard an app names").
- `cases/fw_nib_named.m` (device), `fw.nibnamed.*`: whether a controller made
  without a nib's name finds the one of its class's name, or of that name
  without "Controller", and what its `-nibName` answers before its view is read
  and after (docs/uikit.md, "A controller's nib is in the guest's bundle").
- `cases/fw_turned_window.m` (device), `fw.turned.*`: when UIKit turns the
  view of a controller an app of before iOS 6 puts into its window, whether a
  GL view inside it or a window shown first makes a difference, what the
  controller is asked, and what becomes of one that refuses every orientation.
  UIKit turns an app's first window alone, so each case is asked for by name in
  a launch of its own, of a bundle linked before iOS 6 (`--sdk 4.3`) whose
  Info.plist is given the two landscapes, or one by the older
  UIInterfaceOrientation. On an iPhone 5 the view is turned
  inside `-addSubview:`, and only as the window is shown where the controller
  is its root; refused, it stays upright. `only3`, `only4`, `with1` and `every`
  are controllers that accept LandscapeRight alone, LandscapeLeft alone,
  portrait and LandscapeRight, and everything: the first two are turned to the
  one they accept whatever the plist's order, and one that accepts portrait
  goes in upright and is asked for the plist's first landscape after the
  launch -- under the older key it is turned to the landscape as it goes in,
  like every one that accepts it, and to portrait after the launch. With a plist
  that names all four, or no orientation, `gl`, `only3` and `only4` are asked for
  portrait first and turned inside `-addSubview:` to the landscape they accept,
  `gl`, which accepts both, to LandscapeLeft.
  See docs/uikit.md, "A plain controller turned nothing".
  `own.*` are controllers whose views the app gave a size and a turn of its own,
  which UIKit writes over; one of the landscape's own size, level (`across`,
  `beside`), is given the turn alone. `late`, `after` and `upafter` put such a
  view, or an upright one, into the window half a second after the launch, when
  iOS 9 asks its controller and turns nothing.
  `number` and `number.no`, for a bundle linked with 6.0 or later, are roots
  that answer iOS 6's question with the landscape's number, 3, which as a mask
  is portrait: their view stays upright.
- `cases/fw_bar_set.m` (device), `fw.barset.*`: what
  `-setStatusBarOrientation:` does by what the root controller supports. On an
  iPhone 5 it sets the bar for a bundle linked before iOS 6, and does nothing
  for a later one, whatever the root answers. A launch of its own for each, as
  above.
- `cases/libc_own_library.m` (behaviour), `own.*`: the libraries an app ships
  and opens itself with `dlopen`. They are made of `libraries/` into the bundle's
  `Own` directory: `one` and `two`, which define the same names, `linked`, which
  links `one`, and `classes`, which has a class in it. Each tells the app when it
  begins and ends. Asked are the names each handle finds and the ones
  `RTLD_DEFAULT` does, how often a library must be let go of and what it begins
  with the next time, which paths name one, and the words of `dlerror`. And in
  `own_flat`, `own.flat.*`: `flat1` to `flat3`, made of one source with
  `-flat_namespace`, which define the same variable, a function the app has too,
  and one that only the first has. Asked is whose each finds, with all three open
  to all, with the first let go of, and with the first two open to none.
- `cases/libc_ready.m` (behaviour), `libc.ready.*`: whether select and poll call a
  device, a directory, a file or a pipe ready to be read or written. To select a
  device is always ready; poll has POLLNVAL for it. `tests/data/device_libc_ready_iphone5_ios9.txt`
  is what the iPhone 5 said.
- `cases/libc_malloc.m` (behaviour), `libc.malloc.*`: how malloc rounds, aligns
  and reads back, and in `libc_malloc_again`, `libc.malloc.again:<n>`, how often
  of 32 the next block asked for of a size is the one just freed: by calloc, with
  another block asked for or let go in between, of two let go the first or the
  last, past an Objective-C object made and let go, and when another thread let
  it go. On an iPhone 5 it is that block nearly always.
- `cases/libc_malloc_sends.m` (behaviour), `libc.malloc.sends:<n>`: in how many rounds of 32 a
  request of n bytes is given the block just freed when a call stands between the two -- a method of
  the app's own, one of a framework that answers a number or nothing, a retain, a call of OpenGL's.
- `cases/libc_malloc_left.m` (behaviour), `libc.malloc.left.*`: what a block that malloc hands
  out holds before anybody writes there, for 32 blocks of each of twelve sizes, before
  main, as the launch ends and later.
- `cases/fw_thread_start.m` (device), `fw.thread.start.*`: the policy and the priority of
  the main thread and of new ones, and how long the main thread was at work before a
  thread it had just started ran, on every core and on one -- threads of a high fixed
  priority keep the others busy (docs/threads.md). It takes a minute.
- `cases/fw_thread_pair.m` (device), `fw.thread.pair.*`: when the second of two threads
  started one after the other begins and ends beside the first, which works for 1, 5 or
  40 ms or sleeps in between -- on every core (`fw_thread_pair_free`) and on one, as
  NSThread makes them (`fw_thread_pair_detached`) and `pthread_create`
  (`fw_thread_pair_plain`) -- and when one that a thread starts begins beside its maker,
  on one core (`fw_thread_pair_made`; docs/threads.md).
- `cases/fw_dispatch_source.m` (behaviour), `fw.source.*` and `fw.signal.*`: which
  handles and masks `dispatch_source_create` takes for each type, and what a source
  is told of each thing done to a file and to a directory, of a process, of signals
  and of memory. `fw_signal_raised`: what `raise` and `kill` of the app's own answer,
  and when its handler has run. `tests/data/device_dispatch_sources_iphone5_ios9.txt`
  is what the iPhone 5 said.
- `cases/fw_thread_again.m` (behaviour), `fw.thread.again.*`: an NSThread started
  a second time while it runs, cancelled or ended. On an iPhone 5 it raises each
  time, whatever the SDK the bundle was linked against.
- `cases/os_notify.m` (behaviour), `os.notify.*`: what an app hears of the
  notifications of notify(3) it posts itself, by a token it checks, a block, a
  descriptor, a signal and a Mach port, and beside CoreFoundation's Darwin centre.
  `tests/data/device_notify_iphone5_ios9.txt` is what the iPhone 5 said.
- `cases/os_threads.m` (behaviour), `os.thread.*`: what the pthread calls that
  name a thread answer. `os_threads_named`: `pthread_kill` with 0, with a bad
  number and with SIGUSR1, `pthread_join` and `pthread_detach`, of a thread that
  runs, that has ended, that was joined and that was detached, of the caller and
  of NULL. `os_threads_cancelled`: `pthread_cancel` of a thread that waits on a
  condition, sleeps, reads a pipe, asks `pthread_testcancel`, has cancelling
  turned off, or only spins -- whether it stopped, whether its cleanup handler
  ran, what its joiner was given and whether it came away with the mutex. On an
  iPhone 5 a thread stops at a cancellation point and nowhere else, even one that
  asked to be cancelled at any moment.
- `cases/fw_localauth.m` (behaviour): LocalAuthentication's LAContext,
  linked (build.py) so that Purple Emulator brings the framework in for its
  class. `fw_localauth_canevaluate`, in every run and putting nothing up:
  whether the class is there and which of the era's and later selectors it
  answers, `-canEvaluatePolicy:error:` of the biometric and the owner policy
  with the error's domain, code, description and userInfo keys, a context's
  `touchIDAuthenticationAllowableReuseDuration` and fallback title, and the
  biometric policy of a context already invalidated. Two cases of a launch
  of their own: `fw.localauth.evaluate` asks the same, raises an evaluation
  with an empty reason, evaluates the biometric policy -- whether it
  succeeded, its error, whether the reply came on the main thread and before
  the call returned -- and then on an invalidated context;
  `fw.localauth.owner` evaluates the owner policy (iOS 9). On a phone with
  biometry or a passcode a person answers them. An iPhone 5 has no Touch ID,
  so its answers are what Purple Emulator gives under `IOS32_BIOMETRY=0`
  (docs/bridge.md, "LocalAuthentication and Face ID"). A build that says an
  SDK before iOS 8's (`--sdk 4.3`) says each case has none to call.
- `cases/example_generated.m` (abi), the example of a case run on a table
  (`cases/tables/example.py`): ADDS as ARM and as Thumb, each by mnemonic
  and by encoding, on three pairs -- the four are to answer alike -- and the
  Thumb one called by name; and VFPv4's VFMA as ARM and as Thumb, whose
  single rounding tells it from a multiply and an add.
- `cases/example_traps.m` (behaviour, a build of traps alone), the example
  of a trap case: a body that returns, UDF of each state, and a read of the
  null page, each a step, with the signal and where it came from.

## Adding a case

A case is a function in a file under `cases/`; a new file is picked up by
the next build, linked in the order of the files' names, and a file's cases
run in the order they are written.

```objc
#import "devprobe.h"

DP_CASE(scanner_double, abi) {
    DPFence f;
    double *d = DPFenceArm(&f);                 // 0xA5 all round, the slot 16-aligned
    BOOL ok = [[NSScanner scannerWithString:@"150.5"] scanDouble:d];
    DPReport(c, "NSScanner.scanDouble:150.5", ok, DPFenceHex(&f, 8),
             DPJObject(@"returned", DPJBool(ok), @"double", DPJDouble(*d), nil));
}
```

`DP_CASE(name, kind)` registers the function by putting `{name, function,
phase, kind}` in the section `__DATA,__devprobe`, which the runner reads from
end to end; the kind is the word `abi`, `behaviour`, `core` or `device`
(see "A line"), and any other is a compile error. `DP_LAUNCH_CASE(name,
kind)` is the same for a case run in `-application:didFinishLaunchingWithOptions:`
before there is a window, which must not wait, `DP_TRAP_CASE(name,
kind)` for a case that may end the process, which a build of traps alone
runs, and `DP_ALONE_CASE(name, kind)` for a case that runs only in a launch
that asks for it by name, as that launch's one case (see "Some cases alone,
in a launch of their own"); its lines are named after its function, with
dots, so that the name of a line asks for it. A case may report any number
of lines, each with the
case's kind. To wait -- for a dismissal, a callback, a turn of the run loop
-- it calls `DPAfter(c, seconds, ^{ ... })`, or `DPHold(c)` and later
`DPLetGo(c)`; it is over when its function has returned and every hold has
been given back. A sweep of thousands is cut into turns of the main queue
with `DPChunks(c, count, perTurn, ^(NSUInteger i) { ... })`, each turn
counting as the case going on (the timeout is 120 seconds without going on),
and a line of kilobytes said with `DPReportLarge`, whose log line is its
length and FNV-1a alone. `DPNote` keeps a list of events from any thread and
`DPJEvents` gives it as JSON. The JSON helpers (`DPJInt`, `DPJDouble`,
`DPJStr`, `DPJObject`, `DPJArray`, `DPJRect`, `DPJHex32`, `DPJHex64`) and
`DPHex` build the value and the bytes, and `DPFencePointerHex` the bytes of a
slot a pointer is written into, the pointer masked (it is an address of the
system's, another on every run); the JSON is put together by hand so
that the report goes through as little of the bridge as it can.

What a case calls has to be on iOS 9.0: the build turns a call to anything
newer into an error (`-Werror=unguarded-availability`). A case that needs
something optional asks `NSClassFromString` or `-respondsToSelector:`, as an
app of the era did, and says `DPSkip` when it is not there; `@available`
would link compiler-rt's own version check into the app, which is not what
is being measured. The files are Objective-C with ARC; there is no libc++ in
the sysroot. A raw register is read by casting `objc_msgSend` to a function
that returns `uint32_t` (r0) or `uint64_t` (r0 and r1); a struct returned in
memory by `objc_msgSend_stret` into a fence. A function iOS 9 does not have
(`clock_gettime`), or one of a library the sysroot's names may not match,
is looked up with `DPSym("name")`, NULL where there is none: an import the
device's dyld cannot bind ends the launch before the first case. A
framework the app does not link is loaded with `DPLoad(path)` (AVFoundation's
stub of today re-exports AVFAudio, which iOS 9 has not, so it is not
linked).

A value of the owner's -- UIDevice's name, identifierForVendor, the host
name, a MAC, the user's locale or time zone -- is said with `DPJMasked`
(its length and the classes of character in it) or `DPJShape` (its form,
each character's value taken out), never as it is. A case that formats or
reads dates, times or numbers fixes what it depends on: `DPLocalePOSIX()`,
`DPTimeZoneGMT()`, `DPFixedDate()` (2010-06-07 12:34:56 UTC), and
`DPWithFixedConditions(^{ ... })` for libc's locale and TZ.

### A step, and a trap

`DPStep(c, "name")` begins a step of a case: what a run that dies goes on
after, said under that name. It returns NO, and the case does nothing of
the step, where an earlier launch has been through it; so a case begins its
steps in the same order on every run. A trap case runs each risky thing as
a step with `DPTrapCall(c, "name", &r, body, arg)` -- body(arg) with SIGILL,
SIGBUS, SIGSEGV, SIGTRAP, SIGFPE and SIGSYS caught in the process, FPSCR,
the handlers and the alternate stack put back afterwards -- and says the
result with `DPJTrap(&r, code, data)`: `{"returned": true}`, or the signal,
`si_code`, where the pc was by its distance from `code` (`"+0x14"`), the
state, `si_addr` and the fault address by their distance from `data` (or as
they are below 64 KB, or `"pc"`), and the exception state's exception and
fault status. `DPTrap(c, "name", body, arg)` is both, measured from body and
arg. One instruction that may kill the process is one step, so a death
costs one answer. A body is plain C or a generated function and holds no
Objective-C object: the handler leaves it by siglongjmp, and a frame armv7's
SjLj exceptions registered (@try, @synchronized, an object ARC releases)
would stay on their list after it.

### A table of functions

An instruction is measured by a function of its own, and a sweep of them is
written as data: a file in `cases/tables/`, which says `FUNCTIONS`, a list
of `arm(name, *lines, frame=...)` and `thumb(...)` (`asmgen.py`). A line is
an instruction as today's assembler reads it, or a word by its encoding --
`inst(0xe7f000f0)` for ARM, `inst_n(0xde00)` and `inst_w(0xfbb1f0f2)` for
Thumb -- for one the assembler refuses or rewrites; VFPv4, NEON and the
divide are there by mnemonic. The frame is "regs" (r0-r12 and APSR from a
`DPGenFrame` and back to it), "vfp" (those, and FPSCR -- cleared and set as
the frame says -- and d0-d15) or "raw" (the body is the whole function).
`build.py` makes `generated_<stem>.S` and `generated_<stem>.h` of each table
in the build's directory; a case `#import "generated_<stem>.h"` and runs
`dpgen_<stem>_table[i]` with `DPGenCall(entry, &frame)` (or a function by
its name, `dpgen_<stem>_<name>(&frame)`), as `cases/example_generated.m`
does. A file in `cases/tables/` whose name begins with `_` is a helper the
tables import, not a table.

### Groups of cases, each of its own files

A group of cases -- the processor's, the OS's and libc's, the frameworks' --
is its own files, so that groups are written side by side and none edits
another's: the cases in `cases/<group>_<subject>.m`, the tables in
`cases/tables/<group>_<subject>.py` (and helpers in
`cases/tables/_<group>_*.py`), and the lines named `<group>.<subject>....`.
The one shared file a group may need to touch is `build.py`, for a
framework to link (`FRAMEWORKS`, `WEAK_FRAMEWORKS`, one to a line) or a
name the sysroot is to add (`ARMV7_ONLY`, by library); a name added there
is one the iOS 9 library had, or the launch ends at dyld.

## The CPU cases, replayed

The CPU cases -- `cases/cpu_integer.m`, `cpu_vfp.m`, `cpu_memory.m` and
`example_generated.m` -- ask the processor, and the processor is Purple
Emulator's own code: what they answer can be asked without the app, the
simulator or a device. `cpu_replay.py` writes them again a function for a
function -- the same tables' functions, assembled as `build.py` assembles
them, the same inputs and frames, each line made as the case makes it -- and
`m32run --guest-frames` (core/host/m32run/probe_guestframes.cpp) runs every
function by the interpreter and, in build/m32run-jit, by the JIT, three ways:
lowered where the engine arrives in it; from the image `m32run --build-image`
makes of a binary that holds the functions as the app's executable does
(`image_binary`: __text, a local symbol each, LC_FUNCTION_STARTS with the
Thumb bits `build.py` sets), walked from its function starts as the launcher
converts the app; and from that image in slices of one step, the host raising
every cumulative flag in FPSR between two, as the bridge's own code may at the
end of each slice of a callback (131,072 steps, which a case's sweep reaches
and one call never does). The app's run under Purple Emulator is the second
and the third. Run the first way alone, the replay had every line the device's
while the app differed in seventeen: ARM's `mov pc, r12` and `add pc, r12, #1`
into Thumb and Thumb's `ldr pc, [sp], #4` into ARM ran the walk's reading of
the other set's code (`cpu.special.to_thumb_mov_pc`, `to_thumb_add_pc`,
`to_arm_ldr_pc`), and the IXC a slice's end raised was read in the flags of
fourteen sweeps of VMLA.F64, VNMLA.F64, VFMA.F64 and VFNMA.F64 at their 916th
call (see docs/architecture.md, "How code is found" and "FPSCR's mode"). The
calls cpu_memory.m makes into getpid and strlen between an LDREX and its STREX
are made into two routines of the guest's own. Thumb's write-backs, the build
of traps' (`cases/cpu_traps.m`), run beside ARM's, and so do that build's CP15
reads and writes, its VMRS of the registers user code may not read, and
TPIDRURW read, written and read back -- a signal the device raised is a death,
and the engines' stop is one; the write and the read "across a yield" are
called one after the other in one call, with no sleep or yield between, as one
thread of the app's would run them under Purple Emulator.

```bash
python3 tools/devprobe/cpu_replay.py DEVICE.jsonl          # each line that differs, and the inputs whose answers do
python3 tools/devprobe/cpu_replay.py DEVICE.jsonl --only cpu.vfp.t32
```

`check_the_processor_answers_as_the_iphone_did` (tests/checks/interpreter.py)
holds both engines to `tests/data/devprobe_cpu_iphone5.jsonl`, the iPhone 5's
lines (iOS 9.0.2), each long line's text left as its FNV, and lists the lines
left otherwise on purpose with why.

