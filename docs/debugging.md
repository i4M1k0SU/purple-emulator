# Finding things

Most of these are read by the launcher's session -- `core/host/guest_runtime.mm`
and the bridges -- so they are set in the Xcode scheme's environment, or passed
to `xcrun simctl launch` with a `SIMCTL_CHILD_` prefix, which is how
`tools/compat/crawl.py` passes its own (to a simbox phone, as x86sim's
`launch --env K=V`; see docs/compat-survey.md).

The facilities below exist because the bug in question could not be found any
other way, and all of them are environment variables, so they cost nothing
when unused:

- `IOS32_WATCH=lo:hi:budget` logs every instruction executed in a guest address
  range together with the registers it changed. `MOV R0, R4, LSL#9` with `R4=2`
  producing `R0=0x428c09a0` is not something reading the source finds.
- `IOS32_MWATCH=lo:hi:budget` names whoever writes to a range of guest memory.
  Written to answer "who put a zero in that stack slot", which it did in one run.
  A line a store: the address, the value at its width, the pc of the
  instruction that made it, the thread, and lr and the return addresses up
  the r7 chain of the interpreter that was running, if one was. The budget is
  how many lines, and the watch disarms itself when it is spent.
  m32run reads it too, once it has loaded an image, so
  `IOS32_MWATCH=34000000:34100000:200 build/m32run IMAGE --no-bridge` is the
  stack's first two hundred stores. Six such watches over the staged image
  are held to what the C++ interpreter printed of them before it went.
  With `IOS32_MWATCH_REGS=1` a line ends in r0 to r12 as they stood at the
  store, which is where a count that goes down was read from.
  With `IOS32_MWATCH_UNDER=lo:hi` only the stores made by code in that range,
  or by what it called, are said, and only they spend the budget: a wide range
  of memory and one function's addresses answer "where does this put what it
  was given", which is how a touch is followed into a game.
- `IOS32_REGPROBE=addr[,addr...]` says the registers on each arrival at an
  address -- a function's entry, or where a call comes back -- the return
  addresses up the r7 chain and the strings the registers point at, four
  hundred times each. `IOS32_REGPROBE_IF=rN=value` keeps the arrivals where a
  register holds that value, and `IOS32_REGPROBE_WORDS=n` adds the first n words
  each register points at and those behind the first of them. It is the
  interpreter's: the JIT stands aside while it is on.
- `IOS32_GUEST_MEMORY_TRACE=<file>` writes every change made to the guest's window --
  the 4 GiB the guest's addresses are offsets into -- and a sample of what the
  window answered: one line for each reserve, mapRange, commit, openUnlisted,
  closePages, openPages, sharePages, freshPages, reset with the range it
  kept, and release, with its arguments and whether it succeeded, and one for
  an isMapped, isWritable, regionEnd or readable with the address and the
  answer. Every question in the first 256 after a change is written and one in
  1024 after that; `IOS32_GUEST_MEMORY_TRACE_SAMPLE=N` makes that one in N, `1` every
  question and `0` none. The file is what was done to the window in the order
  it was done, which is what doing it again needs; an answer says how many
  changes the window had been through when it was given, since the questions
  are asked from any thread and a line can reach the file late. The lines are
  set out above `openGuestMemoryTrace` in `core/src/guest_memory.cpp`. Off, it is one
  load on a branch in each question. `m32run --guest-memory-bench [RUNS [ROUNDS]]`
  times the four questions on a window laid out as a session's is, with no
  page closed and with three closed in the mmap arena, and what mapping a
  session's regions and committing them costs: the best and the median of
  RUNS runs, nanoseconds a question, and the sum of what was answered, which
  is the same number every run.
  `m32run --guest-memory-diff TRACE...` does what a trace says was done to a window
  and says in a line a file whether the window made and refused the changes
  the file says were made and refused, and answers what the file says was
  answered: the first thing to do with a trace of a session in which the
  window is suspected. `--tamper answer` changes a recorded answer to show it
  would be seen. `m32run --guest-memory-fuzz N SEED record | FILE | list NAME` makes N
  sequences of changes of its own to one window and holds everything it
  answers, and the kernel's account of its pages, to a record
  (`tests/frozen/guest_memory.txt` is `--guest-memory-fuzz 400 0x6D656D2D66757A7A`); a line that
  is not the record's names the sequence's seed, and `list` with that name
  prints its changes. See [The Rust core](architecture.md#the-rust-core).
- `IOS32_HEAPWATCH=lo:hi` names every block the guest heap hands out, takes
  back or resizes that touches the range, with the guest return address that
  asked for it. A memory watch says what was written; this says who owned it.
- `IOS32_QUARANTINE=N` bytes of freed memory held back from reuse (48 MB by
  default, 0 to disable). With it on, a block freed is the next one of its
  size, as it was on the device, only for a guest that asks for it before it
  has made a call that could have taken it (`IOS32_FREED_AGAIN`). Settings offers
  48 and 128 MB, and the variable wins.
- `IOS32_FREED_AGAIN=0` holds back every block freed, those too: a guest that
  frees a block and asks for its size at once is given another. For telling
  whether two uses of one block are what a run dies of.
- `IOS32_LARGE_FREED_ZERO=0` leaves a freed large block's bytes as the guest
  left them, for whatever is next cut from the hole. By default a block of
  16 KB or more is zeroed as it leaves the hold-back above and reaches the
  free list, because on a device such a block was the VM system's and
  nothing small was ever made from its bytes; small blocks keep what the
  last small block left, as there. The arm `m32run --heapleftovers` has to
  see hand a small block a large one's bytes.
- `IOS32_MALLOC_LEFT=1` fills a tiny block nobody has had yet with what a freed one
  held on the device, where it reads as zeros by default. For telling whether a run
  goes wrong by a member the guest never set ([bridge.md](bridge.md), "The guest's
  heap").
- `IOS32_DISCARD_EXT=0` leaves GL_EXT_discard_framebuffer out of
  GL_EXTENSIONS, as the list was before it was named. The call is answered
  either way (a hint: the attachments are kept, the arguments checked). What
  changes is the guest: an engine that finds the name takes its tiler's path
  and discards depth and the multisampled colour at the end of each frame, and
  PowerVR's SDK asserts on the name. This is the switch for whether a picture
  that changed changed because the guest took that path.
- `IOS32_MULTISAMPLE_EXT=0` leaves GL_APPLE_framebuffer_multisample out of
  GL_EXTENSIONS, as the list was before it was named. Both of its calls are
  answered either way (storage of one sample in the drawable's format, and a
  resolve that copies: a blit into the drawable's framebuffer, a draw that
  converts the format and turns the rows over into a texture of the guest's).
  What changes is the guest: an engine that reads the name makes a
  multisampled framebuffer, draws into it and resolves it each frame -- into
  the drawable's, or into a texture of its own that it then draws onto the
  screen -- and one that made the framebuffer anyway resolves it only with the
  name there. This is the switch for whether a picture that changed changed
  because the guest took that path.
- `IOS32_ACTIVE_ATTRIBS=0` answers `glGetAttribLocation` with a location for
  every attribute a linked program's vertex shader declares, and counts them
  all in `GL_ACTIVE_ATTRIBUTES`, `glGetActiveAttrib` and
  `GL_ACTIVE_ATTRIBUTE_MAX_LENGTH`, as before. By default (Metal back end) an
  attribute the vertex stage never reads answers -1 and is not listed, as a
  device's driver answered and as uniforms already are here; the vertex input
  and the indices are the same either way, and one left without a location to
  make room for the others (docs/graphics.md) answers -1 with the switch too.
  `build/glslc` says ", not read" after such an attribute.
- `IOS32_GLSL_CORPUS=<dir>` keeps every shader pair a program is linked from
  (Metal back end), written just before the translator is given it: the vertex
  source, the fragment source and the attribute locations bound with
  `glBindAttribLocation`, whether or not the pair then translates. One file a
  pair, named by the hash of its bytes and made with `O_EXCL`, so a pair
  linked again -- by the same session or by another app with the same engine
  -- is one file; `<dir>/index.tsv` has a line for each pair a process keeps,
  the file's name and the guest's bundle identifier. A pair over 1 MiB is left
  out and a process stops after 16384. `build/glslc` keeps its pair the same
  way (as `glslc`), `m32run --ffshaders <dir>` writes the pair of each of the
  4096 fixed-function variant words in the same form (as `ff:<word>`, with
  the locations the bridge binds), and `m32run --glkshaders <dir> <word>...`
  writes GLKit's as `<word>_vs.glsl` and `_fs.glsl`. Nothing reads the
  directory back at run time: it is what the translator is checked against.
  The layout of a file is in `core/include/ios32/glsl_corpus.h`.
  `m32run --glsl-say <dir>...` puts every pair of such a directory through
  the translator and says how many translate; `--kinds` lists the refusals
  met by their words and `--lines` prints a line a pair with all that was
  answered for it -- whether it translated, the refusal's words, the MSL's
  hash, each field of the reflection. `ff` and `glk` in place of a directory
  are the fixed-function variants and GLKit's programs, made on the spot.
  `--fuzz N` adds N mutants of each pair, the same ones every run.
  `m32run --glsl-frozen` holds the translator to its record of those; see
  [The Rust core](architecture.md#the-rust-core).
  `tools/compat/glsl_corpus_scan.py` fills such a directory from the shader
  files archives ship, without running anything.
- `IOS32_NO_DEFAULT_FB=0` makes framebuffer 0 the drawable for every context
  on the Metal back end, as before. By default zero is a drawable only in a
  context whose GLKView bound its drawable (`-bindDrawable` of the stand-in);
  in any other, a draw or a clear with zero bound does nothing and raises no
  error ("a draw with framebuffer 0 bound, which is no drawable in an EAGL
  context" in the log, once) and `glCheckFramebufferStatus` answers
  `GL_FRAMEBUFFER_UNDEFINED` (0x8219), as an EAGL context, which has no
  default framebuffer, did. That is what the system's OpenGL ES answered on a
  simulator in the gl_diff case `framebuffer-zero-is-nothing`, which logs both
  arms: status 0x8219, `glClear` raised 0, `glDrawArrays` raised 0.
- `IOS32_DRAWABLE_STORAGE=0` lets `glRenderbufferStorage` with a colour
  format replace the storage of a renderbuffer that
  `-renderbufferStorage:fromDrawable:` filled, which then stands for a texture
  of its own and no longer for the screen, as before. By default (Metal back
  end) the call is refused with `GL_INVALID_OPERATION` and the drawable kept
  ("colour storage asked of the renderbuffer that holds a drawable's is
  refused" in the log, once), as a depth format always was. What a device's
  driver answered is inferred from a shipped app, not measured; the gl_diff
  case `drawable-storage-asked-again` logs what the system's OpenGL ES says.
- `IOS32_LOW_MALLOC=0` leaves out the low part of the malloc arena, so every
  block comes from 0x50000000 up, as every block did. By default blocks are
  cut from the 212 MB at 0x20000000 first and from 0x50000000 once that is
  used up (each less the 256 KB of zeros in front of its first block), because a device's heap was all below 0x40000000 and a guest can
  depend on it -- by clearing bit 30 of every pointer it frees, say. Every
  address malloc hands out moves with it, so this is the switch for whether a
  fault is about where a block is; with it, the report of a fault at an
  unmapped address adds "with bit 30 set it is in a live block ..." when that
  is so.
  The arm `m32run --heapbits` has to see fault at the pointer with bit 30
  cleared.
- `IOS32_GUEST_MEMORY_SKEW=N` starts the guest's window N bytes into its
  mapping -- a count in decimal, or in hexadecimal after 0x, rounded up to
  whole host pages and below 4 GiB -- so that its base is not on the 4 GiB
  boundary a Mac's `mmap` puts it on. A pointer into the window that comes
  back to the guest cut to its low 32 bits, rather than as its distance from
  the base, is right on a Mac by that chance alone and wrong on a host whose
  base lies elsewhere (a simulator on another kernel put it at 0x346928000);
  with the skew it is wrong here too. Read once, by the first window
  reserved; a value of 4 GiB or more is said on stderr and nothing is moved.
  `m32run IMAGE --pointervalue` says where the base is and sends the roads a
  pointer comes back by; see "A window's base is not on a boundary" in
  [architecture.md](architecture.md#guest-memory).
- A load from the null page faults where it is, as on a device, for every
  guest and from the start, whatever the host's page: the interpreter asks
  before every load -- of one register or two, LDM, the exclusives, VLDR,
  VLDM, NEON's, TBB and TBH -- of the lowest address it reads, and a
  compiled block has a guard of two words in front of each. The fault goes
  to the guest's own SIGSEGV handler where it has one (si_addr the address,
  the pc the load's), as any fault does. The host's page may still map the
  null page (an image whose first segment starts at 0x1000 on a 16 KB host
  page), and what the host maps of it holds the poison word 0xdead0000:
  that is what the bridge's own reads find there, and an address
  "touching 0xdead00xx" -- a word the bridge read there, followed -- is
  named "the null page's poison word + 0x..: a field of a null object,
  followed". `IOS32_NULL_PAGE_FAULTS` is gone: no environment and no
  handler decides it. `m32run IMAGE --nullfield` runs every form of load
  from the null page, with nobody to answer and with a SIGSEGV handler of
  the guest's own (under `IOS32_ENGINE=jit` in build/m32run-jit, by the
  JIT's blocks).
- An instruction the processor refuses is the signal an iPhone 5 raises,
  handed to the guest's handler for it where it installed one: SIGILL
  (si_code 2, si_addr the instruction) at UDF, at CP15, at VMRS or VMSR of a
  register but FPSCR, at what ARMv8 added (AESE, SHA1H, VMULL.P64, VRINT,
  CRC32, ...) and at an encoding no decoder names; SIGTRAP (si_code 0) at
  BKPT and at the UDF of `__builtin_trap` (0xe7ffdefe, Thumb 0xdefe). The
  context has the pc on the instruction and the CPSR's T bit, and a handler
  that moves the pc and returns is resumed from its context; one that
  leaves by siglongjmp comes back where it sigsetjmp()ed. With no handler,
  and at an instruction the A6 runs and the interpreter does not (an
  "unsupported IR op"), the session stops as it did. The stop names the
  instruction: "unsupported IR op at 0x... (BKPT)" is the guest's own
  breakpoint, a check of its that failed, and nothing the interpreter
  lacks. The line about a thread that ended says the same, and "touching
  0x..." only of a fault. `IOS32_SIGWATCH=1`
  says each delivery; "already in one" there is a signal inside a handler
  on that thread, which goes to nobody. `m32run IMAGE --sigill` runs each
  behind sigsetjmp with a handler that siglongjmp()s and with one that
  steps over it; `--sigill unhandled` and `--sigill unsupported` are the
  two stops.
- `ios32: the guest's handler for the signal at 0x... was left by neither
  sigreturn nor longjmp; it ends with the call it ran in` (the first eight)
  is a handler that raised its signal again, raised an exception nothing in
  the guest caught, or faulted itself: the call into the guest it was
  entered in ended there, and the next fault on the thread goes to the
  handler again, in this session and the next. `m32run IMAGE --sigleave`
  runs each of the three twice on one thread and then a second session on
  the same thread.
- `IOS32_IMAGE_SLACK=0` maps nothing above the main image, as before. By
  default the loader maps a megabyte of zeroed, writable memory from the
  first host page boundary at or above the image's last segment, where a
  device had dyld's data and its first malloc regions: a guest that reads a
  little past its own image -- a table indexed before the index is checked
  -- reads a zero and goes on, as it read somebody's byte there, where here
  the load was a fault "touching" an address just above `__LINKEDIT`. The
  switch is for telling whether a guest's behaviour comes from such a read:
  with it a stray load or store past the image faults at the instruction
  that made it. The arm `m32run --imageslack` has to see no span and a
  fault.
- `IOS32_ERA_MACHINE=0` tells every phone app its machine is "iPhone6,1",
  as it was. By default a phone app built against an SDK before 7.0 -- a
  bundle that names none is older than the keys that do -- is
  told a phone of its own time through `uname`, `sysctlbyname("hw.machine")`
  and `sysctl`: "iPhone5,1" if it declares the 568-point screen and
  "iPhone3,1" if not, so that the machine and the screen name one device.
  An app looks the answer up in a table it shipped with, and an engine of
  2011 takes a machine its table does not hold for no phone at all. A guest
  that runs as an iPad -- an iPad-only app, or a universal one on an iPad --
  is told an iPad's machine by its SDK either way. The switch is for telling whether
  a guest's behaviour -- a quality tier, a layout -- comes from the machine
  it was told. The launch log says which: "the guest is told its machine
  is". The machine's board (`hw.model`, `hw.targettype`) follows it; the
  hardware beside it -- two cores, an iPhone 5's gigabyte, the A6's
  processor numbers -- is the iPhone 5's whichever machine is named (see
  docs/bridge.md, "The machine and the system a guest is told"). The arm
  `m32run --identity` has to see iPhone6,1 for every phone line.
- `IOS32_DRAWRECT_SCALE=0` draws every GL view whose scale the guest never
  chose at 1, as it was. By default one kind of them is drawn at the scale
  the guest's screen is told (2 for a phone app, the `@` of `IOS32_SCREEN`
  where one is given; never this display's): a view whose class has a
  `-drawRect:` of its own, its base class's included, in an app built against
  SDK 4.0 or later. UIKit gave such a view the screen's
  scale whatever its layer, and a game may multiply its viewport by
  `-[UIScreen scale]` without ever setting the view's. `-contentScaleFactor`
  answers the same number. The switch is for telling whether a picture that
  is the wrong size -- a quarter of the screen, or one corner of it filling
  the whole -- comes from this. The log says which a view got: "never chose
  a scale; drawn at". The arm `m32run --eagl-scale` has to see 1 for a view
  without a `-drawRect:`, for an SDK before 4.0 and for a screen told 1.
- `IOS32_GUEST_BACKTRACE=0` makes the guest's `backtrace()` answer no frames,
  as it did. By default it answers the guest's own call chain the way
  Darwin's armv7 backtrace did -- the address it returns to, then the return
  address of each frame record from r7 outward while the records stay on the
  caller's stack and climb -- because a caller is not always a crash
  reporter: an IL2CPP runtime finds the executing assembly from it, and with
  no frames answers its core library. The switch is for telling whether a
  guest's behaviour comes from what it read in its own stack trace. The arm
  `m32run --backtrace` has to see answer 0 for every chain.
- `IOS32_BARWATCH=1` says what a guest's tab bars are given: each bar the
  launcher's sweep makes opaque and each item's pictures, their sizes and
  rendering modes (`GuestChrome.keepItsOwnIcon`), and every bar whose items
  the bridge lays out again (`fitGuestTabPictures`). Without it the first
  eight of those a session are logged anyway, as `ios32: a guest's tab bar
  320x54 (laid out again): capsule 21.0,0.0 278.0x33.0 given the bar's foot,
  21.0,0.0 278.0x54.0 (21.0 taller); 'title' button x,y wxh, picture x,y wxh,
  title <class> x,y wxh (13.0 tall unsqueezed), offset 0.0 -> step 1: picture
  31.0 tall, 0.0 off its canvas's middle, title by 0.0; ...`, and once a size
  of bar with each item `-> as it stays`; and each session's end says what
  had become of the launcher's tab bars and what was put back, `ios32: the
  launcher's tab bars after the session: 1 noted: frame laid out again at
  x,y wxh -> sized again by its tab bar controller, which hid it and showed
  it again (left shown, as it was): x,y wxh (its window is another size);
  titles before -> after: 'title' 10.0pt x,y wxh -> 10.0pt x,y wxh, ...`,
  always, without the switch. The frame is said only where a layout left
  the bar as it was not: first as the layout left it, then as its
  controller sized it (`left hidden` where SwiftUI had it hidden), and
  `-> given the frame it had, its window the size it was: x,y wxh` where it
  still was not and its window is the size it was (a bar with no tab bar
  controller says `(no tab bar controller to size it again)` before that).
  `titles as before the session:` where every title is as it was.
- `IOS32_SCROLLWATCH=1` follows a drag from one end to the other: every touch
  the guest's windows are sent with its phase, position and the view under it;
  every gesture recogniser that begins, ends or fails on a scroll view, with
  that view's content size, bounds, offset and insets; and every move of a
  scroll view whose delegate is the guest's. "It does not scroll" has four
  answers that look identical from outside -- the touch never arrived, it
  arrived somewhere else, the pan never began, or it began and the view did not
  move -- and this separates them. It also says the two shapes a touch is
  converted between and whether either is turned, which is what separates a tap
  that lands where the app drew from one that does not: a pause button in the
  corner of a 480x320 world read {20.5, 14.2} on a simulator and {382.7,
  273.4} on a phone. Only a tap near a corner shows it -- the middle converts
  to the middle whatever the transform is. Written for a page that would not
  scroll, where the answer turned out to be the fourth.
- `IOS32_HOLDERS=<part of a class's name>` says, every fifteen seconds, how
  many instances of the guest's classes of that name are alive, and what holds
  up to three of them that were alive at the two looks before as well: each
  block of the heap that has the instance's address, the object and the ivar
  where it is one, and what holds that in turn, a collection with its word, its
  retain count and how many it has. A growing number is a leak or a list the
  app keeps, and the holders say which. Reads every malloc zone while it is
  locked, some seconds for a large app.
- `IOS32_RRTRACE=<part of a class's name>` says every `-retain` and `-release`
  of the instances of such classes of the guest's, with the count after it and
  ten host frames, 20,000 lines at most, and looks for the holders as
  `IOS32_HOLDERS` does three seconds after the guest's own release of one that
  lives on. Each class so watched counts by the slow path: a game's screens
  come several times more slowly.
- `IOS32_SELWATCH=name[,name...]` says every one of the guest's own methods
  whose selector is listed, as it is entered, with the class it was found on
  and the first three argument registers as both words and floats. The trace of
  native -> guest calls says nothing about a send the guest makes to itself,
  and a guest's own state machine is made of those. Written for a guest that
  records a touch through methods of its own for a press, a move and a
  release, turns the record into edges once a frame -- pressed = ~was & is --
  and reads the edge once a frame. An edge lasts one frame, so there are
  several ways to lose one, and which one a run lost can only be read off the
  order the calls came in. The answer there was the move's method arriving
  with no frame between it and the press's, from a -touchesMoved: for a touch
  that had not moved: see [A move that moved
  nothing](uikit.md#a-move-that-moved-nothing). As the classes are registered it
  also says which of them have a method of each name, or that none has.
- `IOS32_SELECTIONWATCH=1` names every text helper that registers with the
  notification centre, and what for. UIKit gives a text object several private
  helpers and they do not follow the same names -- the edit menu assistant
  takes the scroll pair, the selection display interaction takes eleven
  including the application lifecycle -- and which one is holding a view that
  has gone is not a thing a crash report says.
- `IOS32_ERRNOWATCH=1` says every libc answer that carries an errno: the call,
  the number, and the string the call was last handed (a path, usually). A
  refusal is not a gap, so nothing else logs one, and the guest carries it up
  as "a generic error" or a loading screen that never ends. Twice per distinct
  refusal, with a ceiling over the run.
- `IOS32_WEBWATCH=n` says what a web view is given and asks: each page, address
  and script with its first n characters, and each question put to the app's
  delegate with its answer. An SDK whose pages talk to it through addresses of
  its own is read in the order the two sides saw.
- `IOS32_NETWATCH=1` says who the guest talks to at the socket level: each
  `getaddrinfo` (node and service) and `gethostbyname` with the addresses or
  the resolver's error it answered, and each `connect` with its peer --
  `203.0.113.7:443` -- and what came of it ("connected", "in progress" for a
  non-blocking socket, or the errno), all as `ios32: net: ...` with the
  seconds the call took. Once per distinct question and answer, so a guest
  that retries a dead host every second says so once. It is for a guest that
  waits minutes without logging anything: a name that resolves and a connect
  that times out or succeeds are not refusals IOS32_ERRNOWATCH would pick
  out, and neither says the host. Connections a framework makes for the
  guest (NSURLConnection, CFStream) do not come through here; their failures
  are the `ios32: net: failed --` lines. A `CFSocketCreate` with no callbacks
  says the descriptor it was given, and its `CFSocketInvalidate` whether that
  descriptor had a peer by then -- `CFSocketConnectToAddress` between them is
  the framework's connect and says nothing, so a guest that makes one after
  another, each closed with no peer, is one whose connects fail.
- `IOS32_NETBODY=n` writes the first n bytes of each piece of an answer a URL
  connection or a session's task hands the guest's delegate, as `ios32: net:
  body (n of N) ...`, a byte that is no printable ASCII one as `\xNN`. For an
  app that takes what a server says now worse than what it said then.
- The `ios32: net:` lines of a URL connection's callbacks are written without
  any switch, sixty at most: `net: N bytes to the guest` for each
  `connection:didReceiveData:` (the data is the callback's second argument),
  `net: finished`, and `net: failed -- <domain> <code>: <description>
  (<failing URL>)` for `connection:didFailWithError:` and, since 2026-12-13,
  for `URLSession:task:didCompleteWithError:` with an error. A session task
  that succeeds writes nothing and spends none of the sixty. The description
  is the error's own `NSLocalizedDescriptionKey`, where CFNetwork puts the
  sentence a person would have seen (`no description` where there is none),
  and not `-localizedDescription`, which for an error without the key asks the
  domain's user-info provider. A data object or an error of the guest's own
  class that answers the question itself is named and not asked: `net: a
  <class> to the guest, not asked its length`, `net: failed -- with a <class>,
  not asked what it says`. The sending side has forty of its own, outside the
  trace budget too: `net: GET <url> as <agent>` for a request handed to
  NSURLConnection, `net: <status> <url>` when the guest reads a response's
  status, `net: <domain> <code>: <description>` when it reads an error's
  description or code. None of these lines sends the guest's objects a message
  the guest did not; see the last paragraph of "The Objective-C boundary" in
  [bridge.md](bridge.md).
- Every GKSession a guest makes says the Bonjour type it advertises or
  browses for, without any switch: `ios32: GKSession "<session ID>", mode
  server|client|peer, advertises|browses for|advertises and browses for
  Bonjour type _x._udp.: NSBonjourServices lists _x._udp`, or `...:
  NSBonjourServices does not list _x._udp, and the system refuses it on a
  device: add _x._udp to NSBonjourServices`. A guest that passed no session
  ID has its bundle identifier there, and the line says so: `(the guest's
  bundle identifier, for the nil session ID it passed)`. A device lets the
  launcher use only the types its Info.plist lists, and tells the guest
  nothing when it refuses one -- nobody is found, and nobody finds it -- so a
  game whose local play finds nobody on a phone and works in the simulator
  is first looked for here. `NSNetService`'s publishing init,
  `NSNetServiceBrowser`'s search, `DNSServiceRegister`, `DNSServiceBrowse`,
  `CFNetServiceRegisterWithOptions` and `CFNetServiceBrowserSearchForServices`
  say the same of a type that is not listed, once a type: `ios32:
  DNSServiceBrowse browses for Bonjour type _x._tcp: NSBonjourServices does
  not list _x._tcp, ...`. `tools/gksession_type.py --plist SESSIONID` is the
  type to add, where the list may have it -- a hashed GKSession type or a
  protocol's, never one that names an app; see "GameKit's GKSession and the
  local network" in [bridge.md](bridge.md).
- A resign the guest was not told says so, without any switch: `ios32: the
  guest is not told applicationWillResignActive:: the launcher resigned active
  2.3 s after DNSServiceBrowse, which is taken for the system's local network
  prompt, a prompt the guest's iOS never showed`, after `... may put up the
  system's local network prompt ...` where the window opened, and then either
  `the guest is not told applicationDidBecomeActive: either: ... answered after
  N s, and is remembered` or `the launcher went to the background N s into the
  system's local network prompt` and `telling the guest
  applicationWillResignActive: (held N s for ...)`. A game that does not pause
  behind Control Center once, the first time it plays over the local network,
  is this; a game that closes its room on the prompt and has none of these
  lines made its call somewhere no window opens. What is remembered is the
  launcher's defaults key `ios32.systemPromptsAnswered` (`defaults` on a Mac,
  the app's container on a device); delete it to have the prompt's resign held
  again. Bluetooth's, paste's and Face ID's say the same with their names:
  `-[CBCentralManager initWithDelegate:queue:] may put up the system's
  Bluetooth prompt`, `-[UIPasteboard string] may put up the system's paste
  prompt`, `-[LAContext evaluatePolicy:localizedReason:reply:] may put up the
  system's Face ID prompt`; Face ID's is remembered under the same key
  (`faceID`), and Bluetooth's and paste's are kept nowhere. See "System
  prompts the guest's iOS never showed" in [bridge.md](bridge.md).
- `IOS32_BIOMETRY=0` answers LocalAuthentication's biometric policy as an
  iPhone 5 did, which had no Touch ID: `-canEvaluatePolicy:error:` NO with
  `LAErrorTouchIDNotAvailable` (-6), and an evaluation's reply the same, from
  a queue that is not the main one, with nothing put up; the first of each
  says `answered as an iPhone 5, which had no Touch ID`, and the launch says
  which it is (`ios32: LocalAuthentication: ...`). Unset, a guest uses the
  host's Face ID or Touch ID; the default is `kGuestBiometryByDefault` in
  `core/include/ios32/system_prompt_hold.h`. See "LocalAuthentication and
  Face ID" in [bridge.md](bridge.md).
- A guest that reaches a store the launcher carries no usage string for says
  so, once a question, without any switch: `ios32: the guest asked for the
  contacts (-[CNContactStore requestAccessForEntityType:completionHandler:]);
  Purple Emulator does not open it, and answers as a phone whose owner has
  said no`, with the class the guest named -- the photo library, the contacts,
  the calendars and reminders, speech recognition, Siri, Apple Music, the
  homes, the music library -- and for the motion coprocessor and the barometer
  an iPhone 5 did not have, `... an iPhone 5 has none, and ios32 answers as
  one`. A guest that says it was refused, or that shows an empty photo picker
  of its own, list or calendar, is first looked for here; a `fatal signal 6`
  in `__abort_with_payload` with a privacy framework below it and none of
  these lines is a store not yet on the list. What EventKit and the Contacts
  screens ask of the stand-in store is said too, the first few: `ios32: the
  framework asked the stand-in EKEventStore for -_registerObject:, which it
  answers as nothing`. See "Stores the launcher carries no usage string for"
  in [bridge.md](bridge.md).
- `IOS32_FFIWATCH=text` names every send that reaches a framework whose class or
  selector contains `text` -- receiver and its address, the encoding, the
  arguments, the guest address that sent it and the guest call chain above
  that, and then, on a second line, the word it answered. A string has its first
  80 characters beside it, as receiver, argument or answer, and a selector its
  name: two hashes that would not agree were made of the same word, one with `0:`
  before it and one with `1:`. A struct is its fields, `{0, 0, 320, 480}` for a
  frame. `IOS32_FFIWATCH=1`
  shows everything, which is ten thousand lines a screen and slow enough to
  reorder what the app does, so a filter is the usual form. The two halves
  answer different questions: the line before the call names the send that
  supplied an argument a framework then died on, and the line after it is what
  a poll in a loop is made of. A guest that waits on `-[AVAudioPlayer
  isPlaying]` every frame is the second shape, and with five players of that
  class alive the whole question was which one, which only the address says.
- `IOS32_CALLWATCH=lo:hi` names every call of an import that returns into that
  range of guest addresses, from any thread: the name, the first four argument
  registers, and for a message the receiver's class and the selector. It is
  for a function of the guest's that two threads are suspected of being in at
  once -- the thread is at the head of each line -- and costs one compare a
  call when it is off.
- `IOS32_VIEWDUMP=1` adds, to every touch IOS32_SCROLLWATCH reports, the whole
  view tree of every window -- class, frame, hidden, deaf, turned, alpha, and
  for a view that is not level its transform, `turn [a,b,c,d]`, where
  [0,1,-1,0] is a quarter clockwise and [0,-1,1,0] anticlockwise (the same
  dump comes once from `IOS32_VIEWDUMP=<seconds>`, that long into the run). The
  hit test's answer names one view; when that view is not the one the app draws
  with, the question becomes where the app's view went, and "it is behind
  something", "it is deaf", "it is zero-sized" and "it is in no window at all"
  are four different answers that a screenshot cannot tell apart. Written for
  a guest whose GL view runs at sixty frames a second, draws its background
  at 0,0 and is in none of the four windows.
  The walk names every view, layer and recogniser by its class without asking
  it, and says what only some views have -- an image, a text and its colour, a
  scroll view's content and delegate, a recogniser's switch -- only where the
  framework's own method answers: a view of the guest's with its own reads
  `image (its own -image, not asked)`, `text (its own -text, not asked)`,
  `scroll (its own, not asked)` (a scroll view that answers any of its
  enabled switch, content size, offset or inset itself), `delegate (its own
  -delegate, not asked)`, `text (its own, not asked)` after a text view's
  scroll (its editable and selectable switches) or `<class>(its own
  -isEnabled, not asked)`, and a colour of the guest's class `a <class>`. See the last paragraph of
  "The Objective-C boundary" in [bridge.md](bridge.md).
- `IOS32_NIBWATCH=1` says which of a guest's classes take this side's
  `-loadView` and which keep their own, and what nib name each one then asked
  for. Written for a guest whose five tabs all came up as empty views
  because their nibs were being looked for in the launcher's bundle.
- `IOS32_TITLEWATCH=1` prints every title a guest sets, with the string, and
  what the receiver's tab bar item said beforehand. A navigation bar title and
  a tab bar title are one property in UIKit and two things on the screen, and
  the message trace cannot tell them apart -- both spellings are `-setTitle:`.
- `IOS32_RT_HANDOFF=0` stops every context waiting for a guest thread at a
  real-time priority, which a guest linked before iPhone OS 4.3 otherwise
  gets; this is the arm `m32run --rtsched` has to see lose a signal.
  `IOS32_RT_HANDOFF=1` gives it to every guest, whenever it was linked. See
  [threads.md](threads.md).
- `IOS32_AL_NO_CONTEXT_ERROR=0` carries an OpenAL error raised while no
  context was current into the context made current after it, as before and
  as today's library does: the guest's first `alGetError` there answers it.
  By default such an error is dropped as a context becomes current ("was
  raised with no context current; dropped" in the log), and that first
  `alGetError` answers `AL_NO_ERROR`. The row "alGetError in a first context"
  of `m32run --survey` has to see 40964 with it.
- `IOS32_AL_DESTROY_DETACH=0` destroys an OpenAL context on the framework
  the way it was done before: straight away, even when it has been current
  and another context has been made current since. By default such a
  context is made current, then no context, destroyed, and the context that
  was current made current again, which takes the render notification
  Apple's OpenAL left for it off the device; without that the device's IO
  thread writes into the freed context. `m32run --alvisit` under libgmalloc
  has to see the process die with it. See [audio.md](audio.md).
- `IOS32_ALC_BAD_CONTEXT=0` forwards an `alcMakeContextCurrent` whose word is
  no context of OpenAL's as before: a word that was never a token (a guest
  that hands over its EAGLContext) goes to the library as NULL, which makes
  no context current and is answered `ALC_TRUE`, and the token of a
  destroyed context or of a device goes as the pointer it once named. By
  default such a call is refused here -- `ALC_FALSE`, `ALC_INVALID_CONTEXT`
  for the next `alcGetError`, the current context and the AL error left as
  they were -- and the log says "alcMakeContextCurrent(...) refused" the
  first four times and then as the count doubles, with the total at the
  session's end. The rows "alcMakeContextCurrent(a stranger)" and after of
  `m32run --survey` have to see 1 and a context no longer current with it.
- `IOS32_ERA_AU_FORMAT=0` leaves the output unit of a guest built against an
  iPhone OS 2 SDK with the stream format today's unit comes with, Float32,
  and not the one that system's came with: 32-bit 8.24 fixed point, a buffer
  per channel, flags 0xC2C. By default such a guest's output unit is given
  the old format on input 0 when it is made ("output unit ... of an iPhone OS
  2 guest is given that system's stream format at ..."), at the rate its
  session runs at (`IOS32_UNIT_SESSION_RATE` below), its global scope
  answers with it, and a format the guest sets itself replaces it; a guest
  that writes 8.24 into a unit it set nothing on is noise without it. A
  bundle that names no SDK counts as one of that era, as it does for every
  other question of the kind. `IOS32_ERA_AU_FORMAT=1` gives the format to
  every guest, whenever it was linked. Either way a render callback on an
  input the guest set no format on is asked in whatever format the unit says
  that input has ("input ... of unit ... has the unit's own format, the guest
  having set none: ..."). `m32run --unitformat` asks a Mac's output unit both
  questions, and with the switch has to see the unit keep Float32. See
  [audio.md](audio.md).
- `IOS32_UNIT_FORMAT_SYNC=0` asks no audio unit what format an input has. By
  default a render callback on an input the guest set no stream format on is
  asked in the format the unit says that input has, taken when the channel is
  made and once more at the first pull. With the switch the channel is what
  it was before any unit was asked: the last format the guest set on
  anything, 16-bit interleaved stereo where it set none, in one buffer --
  which a guest that reads "a buffer per channel" off the unit writes past.
  The switch does not stop an iPhone OS 2 guest's output unit being given
  8.24, or any guest's its session's rate; `IOS32_ERA_AU_FORMAT=0` and
  `IOS32_UNIT_SESSION_RATE=0` do, and the three together are the behaviour
  before any of them. `m32run --unitformat` says whether a channel asks.
- `IOS32_UNIT_SESSION_RATE=0` leaves input 0 of a guest's output unit at the
  rate the host's unit comes with -- 48000 on today's phones, a Mac's own --
  while `'chsr'` and `-[AVAudioSession sampleRate]` say the guest's session's,
  44100 until the guest makes it active at another. By default the unit is
  given the session's rate when it is made, or when a callback is set on
  input 0 of a graph's output node ("output unit ... starts at the guest
  session's rate at ...: ... Hz"), and the rate the session has then before
  it is initialised ("output unit ... follows the guest session's rate at its
  initialising: ..."); its global scope answers with input 0's format, its
  output scope at input 0's rate, and a format the guest sets on input 0, or
  a unit connected to it, replaces it. Without it a guest that sets no format
  and makes its sound at `'chsr'` is played at the host's rate, off pitch.
  `m32run --unitformat` has to see the unit keep its own rate with the
  switch while the session's moves to 22050. See [audio.md](audio.md).
- `IOS32_KNOWN_LOCALES=0` counts an owner in whatever a libstdc++ locale word
  names, as long as it is writable. By default the count is kept only in a
  `locale::_Impl` the bridge knows -- the classic one, and each one built
  through `_Impl`'s constructor and not yet destroyed -- and any other word
  is copied and destroyed as a word: a locale read out of a stream nothing
  constructed is a word of the stack, and one more owner of what that names
  is an increment of a saved register. The first such word of a session is
  logged ("a locale word names ..., which is no locale::_Impl made here"),
  with whether it is on a guest stack and the caller's lr. `m32run
  --iostreams` copies a locale whose word names a stack word; with the switch
  that word comes back one larger, which is the arm it has to see.
- `IOS32_IOS_LOCALE=0` leaves a libstdc++ stream's locale word, and a file
  stream's cached `ctype<char>`, as its constructor here left them before:
  unwritten, so whatever the guest's stack or heap held. By default every
  complete constructor of a stream on this side, and `basic_ios::init`, seats
  the classic locale at basic_ios + 108, and the ctype at + 124 where that is
  inside the smallest stream of the kind (an ifstream of 660 bytes, an
  ofstream of 656, an fstream of 664) from where the session's layout puts
  basic_ios. With this and `IOS32_KNOWN_LOCALES=0` together `m32run
  --iostreams` shows the canary a stale locale word names counted one up for
  each archive-style use of the stream.
- `IOS32_FILEBUF_IMBUE=0` gives the buffer's half of `basic_ios::imbue` on a
  file stream to the stream's own address again -- the locale in the word 28
  bytes into the stream, which is its filebuf's put pointer -- instead of to
  the filebuf basic_ios names.
- `IOS32_STARTS_BEHIND_MAIN=0` starts the body of a thread the main thread makes, an
  NSThread's or one of `pthread_create`, at once beside a main thread at work, also for a
  guest linked before iPhone OS 4.3, whose devices had one core; `=1` holds it until the
  main thread stops for something whatever the guest's link date. See `docs/threads.md`.
- `IOS32_OWN_THREAD_MAIN=0` stops the `-main` of a guest's own NSThread or
  NSOperation subclass being a thread's body, and the state a queue reads of
  such an operation waiting for the guest: each then waits a callback's two
  seconds and is declined, which is the arm `m32run --ownmain` has to see.
- `IOS32_ONCE_PERFORM_WAITS=0` stops the selectors a guest names in
  `performSelector:withObject:afterDelay:` and `performSelectorOnMainThread:`
  waiting for the guest as a delivery made once: on the main thread each then
  waits a callback's two seconds and is declined, and is refused at once
  behind another the same holder refused, which is the arm
  `m32run --onceperform` has to see.
- `IOS32_LEVEL_CLOCK=0` stamps the stand-in accelerometer readings a host
  without an accelerometer sends with the host's uptime, as a device stamps
  real ones, and not with the seconds since the session's readings started:
  a guest that starts its last reading's time at zero then takes its first
  interval to be however long the host has been up, which is the arm
  `m32run --levelclock` has to see. `IOS32_LEVELACCEL=0` sends no readings
  at all, `=1` sends them on a host that has an accelerometer too, and
  `=x,y,z` (in units of gravity) sends that reading instead of a phone lying
  level: a guest that turns its pictures by the accelerometer is seen held on
  its side with `1,0,0` or `-1,0,0`, and upright with `0,-1,0`.
- `IOS32_MUTEX_WAIT_HOPS=0` and `IOS32_MAIN_SLEEP_HOPS=0` stop the main
  context running workers' UI sends from its wait for a guest mutex a thread
  of the guest's holds, and from `+[NSThread sleepForTimeInterval:]` and
  `+sleepUntilDate:`; the arms of `m32run --mainhops` in which a send waits
  its ten seconds. See [threads.md](threads.md).
- `IOS32_PIPE_READS_LENT=0` makes a read of a pipe, a socket or a character
  device inside the bridge, as every stdio call and `read` used to be made.
  By default `fgets`, `fgetc`, `fread`, `getline`, `fgetln` and `read` on
  such a descriptor wait for their writer with the guest's turn lent, because
  the writer of a guest's own pipe is another thread of the guest's and has
  to get into the bridge to write. The switch is the arm of
  `m32run --piperead` in which the writer is kept out.
- `IOS32_DRAW_SENDS_IN_PLACE=0` carries a UIKit send to the main thread even
  from inside a draw callback the sending thread is running itself. By
  default, while a thread that is not the main one is inside the guest's
  `-drawLayer:inContext:`, `-drawRect:`, `-displayLayer:` or
  `-drawInContext:` -- called back by its own `-[CALayer display]` -- its
  sends to views, view controllers and constraints are made in place, as
  they were on the device: the main thread may be waiting for what Core
  Animation holds while that thread draws, and a send carried to it then
  waits the ten seconds of "did not take a UI send".
- `IOS32_LIBXML2=host` or `=shipped` says which libxml2 answers an app that
  links it, whatever the setting is: the host's through the bridge, or the
  launcher's own copy as guest code. `host` is still given only to an app
  whose every libxml2 name the bridge answers. When an app's XML goes wrong,
  running it both ways says on which side to look. See
  [bridge.md](bridge.md#libxml2).
- `IOS32_XMLCHECK=1` compares, after every libxml2 call, the host's tree with
  the copy of it the guest reads, and says the first field that differs and
  the call it was found after ("ios32: after _xmlAddChild, ..."), twenty times
  at most. It looks at every struct after every call, so a large document
  is slow under it.
- `IOS32_COND_OWED=0` stops the bridge counting the signals sent to a
  condition the guest is waiting on. The guest's `-[NSCondition wait]` is
  waited in passes, and a signal sent while the signaller holds the
  condition's lock across the end of a pass finds nobody in the queue; by
  default it is owed to the waiter, which takes it when it has the lock back.
  With the switch off that signal is lost and the wait goes on, which is the
  arm `m32run --condsignal` has to see.
- `IOS32_THREAD_SHELL=0` gives a thread object the guest did not make -- the
  main thread's NSThread, a framework thread's -- the handle it used to have,
  for a guest with a thread class of its own. A word that class's ivar puts
  there is then written over the handle table and read back as whatever the
  table holds: the arm `m32run --threadshell` has to see lose it. See
  [threads.md](threads.md).
- `IOS32_PUMP_HERE=0` makes a turn offer refuse while a pump -- `pumpThreads`
  or the audio pump -- is running on any thread, as it used to, and not only
  on the thread that offers. A turn lent from inside a pump to a thread that
  gives it back only by offering then never comes back: the arm
  `m32run --pumplend` has to see. In a log it is "a turn lent from inside a
  pump has not come back in N s", with the refused offers counted, and a
  "mid-pump" count in the turn statistics that grows by a hundred a second.
  See [threads.md](threads.md).
- `IOS32_RENDER_SETTLE=0` has the audio pump ask a render callback for its
  slices one after another as the ring wants them, as it used to, and not
  wait between two for the guest threads the first one's semaphore posts
  woke to take the post and stop again. FMOD's mixer, asked twice before it
  has run, mixes a whole ring over audio nobody has heard, and the song
  jumps ahead: the arm `m32run --renderwakes` has to see the pump not wait.
  By default a slice waits at most a slice's length -- the soonest
  CoreAudio would have asked again -- and the stats line says how many
  waited ("N slices waited for a thread the slice before woke, M of them
  asked a slice's length on without it"). `IOS32_RENDERWATCH=1` says, for
  the first two thousand slices asked of a callback whose slice before woke
  somebody, how long after that one it was asked, how many threads it had
  woken, whether they had answered, and how long the pump waited for them
  ("render watch: unit U slice N asked T ms after the one before, which woke
  K thread(s): answered, after W ms waiting in the pump"); with
  `IOS32_RENDER_SETTLE=0` a "not answered" there is a slice the mixer will
  skip a ring for. See [audio.md](audio.md#a-mixer-woken-twice-mixes-a-ring-nobody-hears).
- `IOS32_RENDER_SETTLE_WAIT=ms` is how long one audio pump may wait in all,
  with the turn and the section lent, for the threads a render callback woke
  to answer before it asks the next slice: a slice's length (23.2 ms at
  1,024 frames and 44.1 kHz) by default, 1000 at most. `0` is the settle as
  it was first written, which left the pump instead and let the next one
  look: one slice a frame where the main context pumps once a frame, the
  music at 71 % of its speed on the phone. A wait that runs out unanswered
  with the whole share holds waiting off for a quarter of a second and
  more. The stats line under the one above says what the waits cost the
  pumping thread ("N waits in the pump for that thread, A ended by its
  answer, H ran out and held waiting off; T ms in all, M ms a wait, worst W
  ms"). `m32run --renderwakes` drives a waiter that answers and one that
  never does through the pump's own step, and says what the wait costs on
  this machine. See [audio.md](audio.md#leaving-the-pump-to-wait-was-one-slice-a-frame).
- `IOS32_GEN_SECTION=1` makes the SDK call of a stream's, a socket's, a
  host's or a net service's function -- `OUTSIDE` and `WAITS` in
  `tools/generate_bridges.py`, and the hand-written ones in `cg_bridge/network.mm`
  -- inside the bridge's section, with whatever turn its thread has, as every
  other generated call is made, and not outside it with the turn lent. A
  stream write that waits for its reader, or a close that waits for a lock,
  then shuts a framework thread out of the bridge until the call is over: the
  arm `m32run --streamwait` and `m32run --streamfamily` have to see.
  In a log it is "waiting N s to enter the bridge", with the last import trap
  named. See [threads.md](threads.md).
- `IOS32_ALIAS_BLOCKS=0` classifies a send made under the alias of a
  displaced framework method by the alias's own name, and not as the selector
  it stands for. A guest's call-through to a replaced
  `-performSelector:onThread:withObject:waitUntilDone:modes:` then keeps the
  turn while it waits for the main thread: the arm `m32run --aliasblocks` has
  to see. See [threads.md](threads.md).
- `IOS32_CONTEXT_LOCK=0` keeps the turn across `-lock` sent to anything but
  the listed lock classes (`NSLock`, `NSRecursiveLock`, `NSConditionLock`,
  `NSCondition`, `NSOperation`, `NSOperationQueue`): a managed object
  context's or a persistent store coordinator's `-lock` then waits with the
  turn held, as it used to, and a holder of that lock that is queued on the turn never gets
  it. The arm `m32run --lockblocks` has to see. See [threads.md](threads.md).
- `IOS32_KEPT_VIEW_CONTEXT=0` gives no view a store of its own: a context a
  guest kept from a view's `-drawRect:` and draws into afterwards is then the
  dead one UIKit made for that one display, and nothing drawn into it is
  shown. The arm `m32run --viewstore` has to see stay empty.
- `IOS32_TURNED_BOUNDS=0` leaves a view the guest turned a quarter itself the
  size the guest framed it, where the launcher otherwise gives the first such
  view in a window that window's size transposed, as a window of iPhone OS 3
  did for the controller it rotated. `m32run --turned-bounds` says which
  views that is.
- `IOS32_TURN_TOO_MANY=0` leaves the quarter turn a guest put on its window's
  content view where the window has since been laid the long side across and
  the view has the window's bounds: the launcher's settle and the bridge's
  turn of a controller otherwise take it off, as UIKit's own turn set the
  transform outright, and the view is left on its side with a corner of it
  in the window. `m32run --turn-too-many` says which views that is, and the
  switch is the arm of it that keeps them all. The bridge's turn of a
  controller also takes the turn off a view that has the window's bounds
  transposed (`m32run --root-turn`), and the switch keeps those too.
- `IOS32_TURN_TAKES_BACK_SHAPE=0` leaves a view the launcher gave its upright
  window's shape in that shape when the guest then turns it a quarter by
  itself, as before: a 1024x768 view made 768x1024 for its window and turned
  lies 1024x768 across the window, off its middle, with a strip of the
  window bare. By default the bridge sees the guest's `-setTransform:` before
  it arrives and gives the view the shape it had back, centred at the middle
  of the window less the transform's translation ("a guest turns its ... a
  quarter by itself in its upright window; the view has the ... it had
  before it was given the window's ..."), so the turned view covers the
  window as it did on a device. Only a view straight in an upright window,
  still in the window's shape, and a quarter turn with no scale;
  `m32run --turn-takes-back-shape` says which.
- `IOS32_UPRIGHT_WINDOWS=0` lays every window of a guest handed the
  landscape screen as before: unturned, and made the landscape screen's
  shape by the follower once the guest has framed it as the upright one. By
  default a window of a guest linked before iOS 8 that has no root
  controller and no controller's view in it, whose bounds are the upright
  screen the guest is told, and that holds a view straight in it turned a
  quarter for the orientation the guest is told -- [0,1,-1,0] for
  LandscapeRight, [0,-1,1,0] for LandscapeLeft -- which is neither the
  window's size nor its transpose, is kept upright: it keeps its bounds and
  is given the launcher's quarter turn, as every window of a guest that
  turns itself is, so a library's panel the library turned in the upright
  window of its day is upright on the picture where the library put it,
  and a press lands on it. The log says "a guest window of 320x480 with no
  controller in it holds a ... turned a quarter for orientation 3, ...; the
  window is kept upright and turned as a whole", and "is no longer one kept
  upright" when the guest changes it so that it is not. `m32run
  --upright-window` says which windows. See docs/uikit.md.
- `IOS32_ROOT_HANDED_TURNED=0` leaves a view the guest turned by hand as it
  is when the guest gives its controller to a window with
  `-setRootViewController:`, as before: UIKit fits the view's frame to the
  window through that turn, and in a window laid the long side across a
  view that had the window's bounds comes out with them transposed -- an
  upright drawable, for a GL view. Otherwise, for a guest whose screen
  follows its orientation, the view is asked what one added with
  `-addSubview:` is asked, before the send is forwarded, and a quarter turn
  on a view the window's size (or its transpose, if it is not a GL view)
  comes off, as a device's UIKit set a root view's turn outright. The log
  says "was turned by hand before the controller was given to a window".
  `m32run --overlay-turn` says which views that is.
- `IOS32_FIRST_VIEW_OUTRIGHT=0` leaves the first controller's view of an app of
  before iOS 6 the size and the turn the app gave it as it goes into a window of
  the landscape screen, where UIKit's own turn wrote over both. The log says
  "... was 960x640, turned by the app, as it went into its window" where it was
  applied. It also leaves a level view of the landscape's own size level in an
  upright window that the launcher turns as a whole; turned, the log says "turned
  ...'s view, {1024, 768} already". `m32run --first-view` says which views. See [A plain controller
  turned nothing](uikit.md#a-plain-controller-turned-nothing).
- `IOS32_ARCHIVED_FRAME=0` leaves a controller's view out of its own nib the
  size and shape the nib gave it. Otherwise it is set, as it is loaded, to the
  application frame of the screen the guest is told, whatever its size and
  its autoresizing mask, as UIKit up to iOS 9 set it: upright for a guest
  built before iOS 8, also where it runs the long side across, and less
  twenty points of status bar where a guest built before iOS 7 shows one now
  -- its last `-setStatusBarHidden:`, or its Info.plist's
  `UIStatusBarHidden` -- and the controller does not answer yes to
  `wantsFullScreenLayout`. A controller whose
  `autoresizesArchivedViewToFullSize` is off (IB's "Resize View From NIB",
  which a nib archives only when it is off, read from the controller's
  archive as it is decoded; a controller made in code has it off), one with
  a parent, and a popover's content are left alone, and so is a part of a
  page: a view smaller than the screen both ways whose mask lets neither side
  follow. The origin stays at the corner. A game that measures `[self view]`
  in `-awakeFromNib`, to make its framebuffer and choose its layout from it,
  sees what it saw on a device.
  The log says ".nib's view is ...; set to ..." where it was applied, four
  times at most, and `m32run --archived-view` answers for any size.
- `IOS32_LOADVIEW_FRAME=0` leaves the view UIKit's own `-loadView` made for
  a guest controller that no nib gave a view as UIKit made it, as before --
  a controller of a guest class, one whose own `-loadView` calls
  `[super loadView]` included, and a UITableViewController of the
  framework's own class that the guest made (docs/uikit.md).
  Otherwise such a view that came out with no width or no height -- a table
  view controller's table, which today's UIKit makes 0x0 for its container
  to size -- is given the size UIKit of iOS 3 to 9 made it, the application
  frame's: the screen the guest draws into (the surface, not the upright
  rectangle `-applicationFrame` answers a guest built before iOS 8), less
  twenty points off its height where the guest shows a status bar now and
  the controller does not answer yes to `wantsFullScreenLayout`. It is put
  at the corner, 0,0, not at the era's 0,20 below a bar, and its
  autoresizing mask is its own. A view UIKit sized, a nib's view, and the
  view of a controller with a parent or of a popover's content are left
  alone, and asked nothing of the guest's. With `IOS32_SCREEN=off` there is
  no screen the guest is told and nothing is done: the table stays 0x0. A
  table added to a view of the guest's that never sizes it is otherwise 0x0
  for good, and asks for no cell: the list is empty. The log says, on by
  default and four times a session, "X's view came out of UIKit's -loadView
  at 0,0 0x0; given WxH, the size UIKit of the day made it (the application
  frame's: the screen less the status bar, or the whole screen), at the
  corner, 0,0" with the controller's class and both sizes, where it was
  applied. `m32run --made-view` with `/bar` or `/nobar` after the screen
  says which sizes change; `/full` and `/child` after that ask for the
  controller that wants full-screen layout and the one a container sizes.
- `IOS32_TOLD_SIZE=0` leaves the size a controller's
  `-willRotateToInterfaceOrientation:duration:` wrote into its view, and the
  place it moved the view to, where the
  view -- level, and its window's content -- is otherwise put back to the
  bounds and centre it had as the callback is left, as UIKit's turn of the day
  set both after it. A game template that writes the screen's size
  times the scale factor there is then 960x640 in a 480x320 window again, and
  800x800 on the way; on a screen of scale one, where the size it writes is
  the view's own, its view is wherever the origin it never set puts it, which
  can be out of the window. `m32run --told-size` says which sizes are put
  back, and which centres where each size is followed by `@x,y`, and
  the switch is the arm of it where all of them stand.
- `IOS32_TURNED_FROM=0` hands `-didRotateFromInterfaceOrientation:` the
  orientation a controller has just been turned to, and
  `-application:didChangeStatusBarOrientation:` the status bar's new one, as
  before. Otherwise each is handed the one before the turn, which is portrait
  for a controller the bridge has not turned before and for the bar at
  launch: an engine whose controller makes its GL surface again when a turn
  goes from upright to landscape then makes it the long side across.
  `m32run --turned-from` says which orientation that is.
- `IOS32_TAKEN_DOWN_AT_ONCE=0` leaves a view the guest takes out of its
  superview to the pool, as iOS 9 does, in a guest built before iOS 5 as well.
  Otherwise such a guest's last `-release` deallocates it there and then. See
  docs/uikit.md, "A view taken out of its superview", and
  `m32run --takendown`.
- `IOS32_PLAIN_VIEW_UPRIGHT=0` gives the view UIKit makes for a plain
  `UIViewController` -- the framework's class itself, no subclass of the
  guest's -- the size of the surface the guest draws into, as every
  controller's is given. Otherwise, in a guest built before iOS 6 that is
  handed the landscape screen and whose `-[UIScreen bounds]` still answers
  upright, that view is made the upright screen, 320x480, as `-loadView` of
  the day made it at the application frame and UIKit never turned it: a GL
  view the guest makes from its bounds is then made upright once, where it
  was made 480x320 and made again when the app turned out to turn its own
  world. The log says "UIViewController's view is made" where it was
  applied, and `m32run --plain-view` says which views those are.
- `IOS32_ROOT_HOLDS_VIEWS=0` leaves the views an app scaled or turned in its
  window to their autoresizing masks while the window is given a root
  controller, inside which UIKit turns the window, and while UIKit turns it
  with the host. See [A window that is given a
  root later](uikit.md#a-window-that-is-given-a-root-later).
- `IOS32_LAID_ACROSS_AGAIN=0` leaves a landscape app's window that UIKit has
  given its scene's upright shape for a moment to the launcher's next look at
  the windows. Otherwise it is laid across before a controller in it is told of
  the landscape ([A window that is given a root
  later](uikit.md#a-window-that-is-given-a-root-later)). The log says "was
  upright in passing".
- `IOS32_LAUNCH_ORIENTATION=LandscapeRight` starts the app in that orientation
  (`Portrait`, `PortraitUpsideDown`, `LandscapeLeft`, `LandscapeRight`) in place
  of the one its Info.plist names. An app whose plist names both landscapes and
  whose picture is upside down is asked with it which of the two it draws for.
- `IOS32_TRANSITIONS_AT_ONCE=0` leaves a presentation or a dismissal to the end
  of the turn, as today's UIKit makes it, for an app linked before iOS 8 too.
  Otherwise the log's first lines "the dismissal of X is made before the call
  returns" say how long it took, or that it could not be. See "A screen
  presented or dismissed at once" in [uikit.md](uikit.md).
- `IOS32_TURN_TOLD_TWICE=1` lets UIKit tell a controller once more of the turn
  it was told of as its view went into its window, when the host's window
  follows, and of every turn of a running guest beside the launcher. Otherwise
  the log's first four of the first kind say "X is not told a second time that
  it is turned to 4". See "A guess is turned as its view goes into its window"
  and "A device turned after the launch" in [uikit.md](uikit.md). Its new size and traits
  of the window on the host's screen come through as well.
- `IOS32_THREAD_AGAIN=0` lets Foundation raise for a second `-start` of a
  running NSThread in an app linked before iOS 4 too. See "A thread started
  again" in [threads.md](threads.md).
- `IOS32_POPOVER_FIT=0` leaves an iPad app's popover at the size it asked for,
  which UIKit cuts to a phone's screen. Otherwise the log says "the popover of X,
  540x420, is drawn at 0.64 of that" for the first four. See "An iPad app's
  popover on a phone" in [uikit.md](uikit.md).
- `IOS32_ERA_SPLIT_VIEW=0` gives an iPad app linked before iOS 8 today's split
  view too, whose first page lies over its second. See "An old iPad app's split
  view" in [uikit.md](uikit.md).
- `IOS32_NESTED_UNTOLD=0` passes on what today's UIKit says of a view that
  appears and disappears to a controller whose view is inside another's, in an
  app linked before iOS 5 too. See "A controller inside another's view" in
  [uikit.md](uikit.md).
- `IOS32_SAID_PARENTS=0` tells UIKit the parent an app says of a controller
  itself, whose view it puts somewhere else. Otherwise the log says "X says its
  parent is Y, which UIKit has not made it a child of; UIKit is not told" for
  the first four. See "A parent the app says" in [uikit.md](uikit.md).
- `IOS32_PRESENTED_IN=0` answers an app's `-superview` with the views UIKit of
  today puts around a window's root and a presented page. See "What a presented
  page is in" in [uikit.md](uikit.md).
- `IOS32_KEYBOARD_NOTES=0` leaves an app's observers of the keyboard with UIKit's own
  posts: as many as UIKit makes, with the frames on the display. Otherwise the log says
  of the first 64 whether the guest was told. See "What an app hears of the keyboard" in
  [uikit.md](uikit.md).
- `IOS32_LATER_CONTROLLER_UPRIGHT=0` gives the view of a controller that
  accepts no landscape the landscape window's shape, as before. Otherwise, in
  a guest built before iOS 6 whose interface another controller has turned,
  such a view stays upright, made and shown (docs/uikit.md, "A later
  controller's view is left upright"). The log says "its view stays upright",
  and `m32run --left-upright` says which views those are.
- `IOS32_TURN_FOR_A_LATER_ONE=0` leaves an app linked before iOS 6 the way it is
  shown when a controller that refuses it is the one left in its window, as before.
  Otherwise the app is turned to what that controller accepts ([An app turned for a
  later controller](uikit.md#an-app-turned-for-a-later-controller)). The log says "is
  the one left in the window", and `m32run --later-turn` answers the rule.
- `IOS32_TURN_FOR_A_PAGE=0` leaves an app linked before iOS 6 the way it is shown as
  a page goes up in it or has gone. Otherwise the page, or the controller that is
  left, is asked which way up it is shown, and the app is turned there ([A page
  decides which way up](uikit.md#a-page-decides-which-way-up)). The log says "the app
  is turned there, as its UIKit turned it".
- `IOS32_TURNED_FOR_UPRIGHT=0` leaves a view an app linked before iOS 8 put
  straight in its landscape window, and turned a quarter itself, on its side
  there. Otherwise it is placed as it was in the upright window of its day
  ([A view the app turned for its upright
  window](uikit.md#a-view-the-app-turned-for-its-upright-window)). The log says
  "is turned a quarter for orientation", and `m32run --turned-for-upright` says
  which views. The same switch has a controller's view that fills its landscape
  window turned on its side when the app turns it there by hand, which is otherwise
  left level ("it stays level").
- `IOS32_CONTROLLER_KEEPS_ITS_TURN=0` answers a controller's
  `-interfaceOrientation` in an app linked before iOS 6 by the status bar, as
  before. Otherwise it is the orientation its window turned it to or its view
  went in under, and never one it refuses ([A controller's own
  orientation](uikit.md#a-controllers-own-orientation)). The log says "which is
  its own and not the bar's", and `m32run --controller-told` says which.
- `IOS32_ROTATE_AFTER_LAUNCH=0` turns no running app with the device, as
  before: the host is held to the orientation the app started in (its plist's,
  or what it says with `-setStatusBarOrientation:`), no app is turned at its
  launch however the device is held, the accelerometer is handed over as it
  is, and `-[UIDevice orientation]` answers the orientation the app is shown
  in. Otherwise, from
  the launch's last settle, the host allows its scene what the app's rule
  allows -- its plist and its controllers, asked as its SDK's UIKit asked
  them; between the two landscapes for any landscape app; never upside down
  on a phone -- and each turn of the scene is told to the app as its UIKit
  told it, where the rule allows it; an app that turns its own world is told
  none, and is handed the accelerometer half round while the device is held
  in the other landscape. An app whose plist starts it upright and names a
  landscape too is turned to the way the device is held at once after its
  launch, and a landscape app whose plist names both landscapes, started
  with the device upright, starts in the one its plist starts it in, where
  the system chose LandscapeRight. The log says "is turned with the device
  among 0x..: <why>" when the rule's answer changes, "the host follows the
  device among ..." when what the host allows changes, "turned X from 3 to 4
  with the device (2 controller(s) told): <why>" for a turn told, "the device
  turned to 4; X is left told 3 ...: <why>" for one that is not, "starts
  upright and names orientation 3, which the device is held in" and
  "launched upright with the device held in 3 ...; it is turned now" for the
  turn at a launch, "the accelerometer the guest is handed is turned half
  round" and "... is as the device reads it" as that starts and stops, and,
  after a half turn of the scene, "a guest window (...) turned with its
  scene" or "is half a turn behind", and, where UIKit moved a guest window
  as it finished a turn, "a guest window {568, 320} (root ...) is centred at
  ... and drawn at ... where it would be put at ..., <when>; placing it
  again" before the placement's "fitted a guest window into ..."; "... was
  drawn at ... on its scene; moved by ... so that it is drawn where it was
  put" where UIKit draws a placed window elsewhere than its centre; "<UIKit's
  view> in a guest window ... given its holder's bounds"; and, four times a
  turn, "<when>: a guest window ...: centre ..., frame ..., drawn at ...,
  layer at ...; would be put at ...; inside it ..." for each window, which is
  what to send when a picture is somewhere no line says. `m32run --turn-rule`, `--turn-steps`,
  `--launch-turn`, `--accel-half-turn`, `--told-after-turns` and
  `--turn-screen` answer the core's halves. See docs/uikit.md ("A device
  turned after the launch").
- `IOS32_VIEW_IN_BEFORE=0` treats a controller whose view lay in its window before it
  was that controller's as any other: it is asked about the orientation and turned. See
  "A controller whose view was in the window first" in [uikit.md](uikit.md). The log
  names the first three of them, "the ... that is now a ...'s view was in its window before".
- `IOS32_PLAIN_CONTROLLER_UPRIGHT=0` counts a plain `UIViewController` --
  the framework's class itself, no subclass of the guest's -- as a
  controller UIKit may have turned, as before. Otherwise, in a guest built
  before iOS 6, it is no controller to the two questions that decide whether
  a landscape app handed the landscape screen turns its own world: its own
  `-shouldAutorotateToInterfaceOrientation:` accepted portrait alone, so
  UIKit never turned what it held. A main nib that is a window, a GL view
  and plain controllers is then read as one with no controller -- the app
  gets the upright screen before its window is shown, and the launcher turns
  the window ("the main nib is a window and a GL view with no view
  controller UIKit turned") -- and at a settle a plain root with GL drawn in
  the window is too ("has a view controller of UIViewController's own class,
  which UIKit before iOS 6 never turned"), as is one of the guest's own class
  that answers no to both landscapes ("has a view controller that refuses both
  landscapes"). `m32run --never-turned` says which controllers of which SDK
  those are. See docs/uikit.md.
- `IOS32_LABEL_SETS=0` has a label of the guest's own class sent what today's
  UIKit sends it from inside its setters: `-setNeedsLayout`, which the era's
  label was not sent, and no `-setNeedsDisplay`. See docs/uikit.md, "A label's
  setter redraws it and lays nothing out".
- `IOS32_LAID_BY_HAND=0` turns the view of a controller that accepts the
  app's landscape though the guest has laid every subview of it a quarter turn
  on its side by hand, as iOS 9 does. Otherwise such an app, of before iOS 8,
  is one that draws its landscape in the upright view: it keeps the upright
  screen and the launcher turns its window. The turn has to be the one that
  landscape asks for, not the one back from it. `m32run --laid-on-their-side
  [<orientation>:]...` says which transforms are that.
- `IOS32_OTHER_LANDSCAPE=0` takes an app whose root controller refuses the
  one landscape its plist names for one that turns its own world, as before:
  it keeps the upright screen and the launcher turns its window. Otherwise a
  controller of a binary from before iOS 6 is then asked the other landscape
  and both portraits, and where it accepts the other landscape and no
  portrait the app is given the landscape screen, told that orientation and
  the host is turned to it, as a device turned it when it was held that way.
  `m32run --other-landscape` says which answers that is. An app whose plist
  names both landscapes is asked the same as its first controller's view goes
  into the window, and with the switch keeps the landscape its plist names
  first.
- `IOS32_KEEP_PRESENTER_TURN=0` leaves the view a guest's screen was presented
  over as UIKit's dismissal returns it, as before: level, at the upright
  shape of what holds it. Otherwise the view's transform, bounds and centre
  are kept as the presentation is recorded and through each shape the guest
  itself gives the view while the screen is up, and a quarter turn that came
  back level with its bounds transposed is put back as the screen goes:
  an engine that turns its own GL view under its opening film keeps the
  turn. `m32run --presenter-turn` says which views that is, and the log
  says "put the guest's quarter turn back on".
- `IOS32_OWN_TURN=0` takes a root controller's yes to the landscape its
  guest is in for a view UIKit turned, as before, whatever else is so.
  Otherwise an app linked before iOS 6 whose plist lists Portrait and names
  no landscape to launch in, which set the bar to that landscape itself and
  whose controller accepts Portrait and not the other landscape, is left one
  that turns its own picture: the upright screen, its window turned by the
  launcher, and the controller's view neither turned nor told of a turn by
  the bridge. `m32run --own-picture` says which answers that is.
- `IOS32_HEAR_LANDSCAPE_LEFT=0` leaves a guest's
  `-setStatusBarOrientation:` of LandscapeLeft (4) unheard by the host, as
  before: the guest is told 4 and the host stays where the plist, or an
  earlier statement, put it. Otherwise all four orientations are heard, so a
  guest that says 4 has the host turned to LandscapeLeft and is an app that
  turns its own world as one that says 3 is. `m32run --host-hears` says which
  numbers are heard.
- `IOS32_BAR_REFUSED_BY_ROOT=0` has the host turned by every status bar
  orientation a guest sets, as before. Otherwise a guest linked from iOS 6
  whose window has a root controller the guest set, with a
  `-supportedInterfaceOrientations` of the guest's own that names
  orientations and not the one asked for, does not turn the host by it: for
  such a guest that call did nothing on a device. Nor does one started in a
  landscape that sets the bar upright, whatever its root answers; `m32run
  --host-hears 1/3/8.3` says so of a guest started in 3. The root is asked from
  the main queue with the guest turn held, and the log says "does not allow"
  once for each orientation refused. A guest linked before iOS 6 is heard as
  before whatever its root answers. `m32run --host-hears 1@0x18` says which
  orientations a mask refuses.
- `IOS32_FILM_FULLSCREEN=0` leaves a film in the view the guest put it in
  whatever the guest asks with `-[MPMoviePlayerController setFullscreen:]`
  or `-setFullscreen:animated:`, and answers `-isFullscreen` with no, as
  before. Otherwise a film whose guest, built for iPhone OS 3.2 or later,
  asks for fullscreen while the film's view is in a window is put up in a
  window of its own over the guest's, upright on the display, and is put back
  where the guest had it when the guest asks for no fullscreen, stops the
  film, or the film finishes; the four fullscreen notifications are posted.
  Not a film in a film controller's holder, which is upright already. The
  log says "the guest asked for its film fullscreen" and "the film leaves
  fullscreen". `m32run --film-fullscreen` says which films.
- `IOS32_FILM_LANDSCAPE_RIGHT=0` lays every film out upright on the display,
  as before. Otherwise a film in a film's own window, of a guest linked
  before iPhone OS 3.0, on a host in a landscape, is laid out upright to
  LandscapeRight -- the one way up that player drew, so a half turn from
  upright on a host in LandscapeLeft -- and then turned as the guest turned
  that window: a game that ships its intro turned a half turn for its
  LandscapeLeft has it the right way up, and one that half-turns the film's
  window has what it had. On an upright host it is LandscapeRight too, a
  quarter turn, for every guest linked before 3.2 (docs/uikit.md, "An app's
  film"). The log's "a film laid out" line says when. `m32run
  --film-landscape` says the turn.
- `IOS32_WINDOW_TURN=0` keeps no turn a guest gives one of its windows, as
  before: `-transform` of a window answers the launcher's fit of it, the
  guest's `-setTransform:` replaces that fit until the next settle and is gone
  from then on, and a window smaller than the screen stays where the guest's
  numbers put it on the display, unscaled. Otherwise the guest's turn is kept
  under the fit and is what it reads, as on a device (docs/uikit.md, "A window
  the app turns"). The log says "the guest turned its window".
- `IOS32_FILM_WINDOW_TURN=0` sets on the window a film of iPhone OS 3.1 or
  earlier plays in whatever transform the guest sends it, as before: the
  launcher's fit of that window is replaced until the next settle, which
  writes the fit back and drops the guest's turn. Otherwise the guest's
  `-setTransform:` on that window is kept as its turn of an upright window,
  as MediaPlayer's own film window was on a device, and the window is given
  that turn and then the fit, at the send and at every later placement: a
  game that sends the film's window a half turn and lays a button over the
  film has the button where it was. The film is upright on the display
  either way. The log says "the guest turned the film's window".
- `IOS32_TURN_AS_SHOWN=0` leaves an app held sideways to the settle after its
  launch, as before: one with no orientation in its plist, linked before iOS
  6, whose root controller refuses portrait and accepts a landscape. Otherwise
  such an app whose controller's own view draws with GL is asked as it shows
  its window, inside `-makeKeyAndVisible`, given the landscape screen there
  and its window laid out before the send returns, as UIKit of the day turned
  it -- an engine that reads its size once later in the same launch callback
  reads the turned one. A landscape guess is asked there either way.
  The switch also leaves the controller of a window the launcher turns to the
  queue, as before. For an app whose plist says landscape, linked before iOS
  6, that has the upright screen, the bridge's turn of that controller's view
  -- the rotation callbacks, the bounds the long side across and a quarter
  rotation -- is otherwise made as that controller's view goes into the
  window, once `-[UIWindow addSubview:]` or `-setRootViewController:` has
  been forwarded and before the guest goes on, where the view is level and
  upright: an engine that makes its surface from the view on the next lines
  makes it from the turned one. Nothing is told as the
  window is shown. With the switch the turn is made on the next turn of the
  main queue, which is after the launch callback. The log says "was turned
  as its view went into its window". The same goes, the other way round, for a
  landscape that is a guess because only the older `UIInterfaceOrientation`
  names it: its controller is asked and turned there, and the settle then
  gives the app the landscape screen. And for an app with no orientation in its
  plist, or all four, whose controller refuses portrait as its view goes in.
- `IOS32_SIDEWAYS_ANSWERED_EARLY=0` leaves what an app held sideways is told
  about its orientation to the scene, as before: upright until the host's
  turn, which is queued when the launcher decides and runs after the launch
  callback, has landed. Otherwise the landscape decided (3 or 4, the one the
  host is being turned to) is the answer from the decision until the scene is
  seen in it: to a controller's `-interfaceOrientation` where UIKit would
  answer, and to `-statusBarOrientation` and `-[UIDevice orientation]` below
  the guest's own word and its plist. It is not the guest's statement; a
  guest that sets the bar to another orientation meanwhile is heard as it
  always was, and its word is the answer from there. The log says "the guest
  asks which way up it is while the host's turn to orientation 3 is on its
  way" once, and "has landed" when the scene is there. `m32run
  --sideways-early` makes the calls.
- `IOS32_CONTROLLER_TOLD=0` leaves a guest's `-interfaceOrientation` to a
  controller to UIKit, as before, but for a turn of the host on its way.
  Otherwise a guest whose window the launcher turns -- one not handed the
  landscape screen -- is answered, for a controller whose class has no such
  method of its own, the orientation it is told everywhere else
  (`hostInterfaceOrientation`, what `-statusBarOrientation` answers), where
  UIKit answers from a window and a scene the guest never sees. The log says
  "X, asked its -interfaceOrientation from 0x..., is answered N, the
  orientation the guest is told (UIKit would have said M)" up to six times a
  session, and "-[UIApplication statusBarOrientation] asked from 0x... is
  answered N" up to six. `m32run --controller-told` says which answer is
  given.
- `IOS32_OWN_ROOT_TURN=0` turns the window of a guest that turns its own
  world back for the orientation the guest is told, as before. Otherwise it
  is turned back for the landscape of the guest's own quarter turn of the
  view that fills it, where the guest turned one -- [0,1,-1,0] is
  LandscapeRight's turn, [0,-1,1,0] LandscapeLeft's -- so that the two come
  out level, as a phone held the way the view was turned showed it; with no
  such view, for the orientation told. A window the launcher turns is placed
  again when the guest gives a view in it a quarter turn, and the log says
  "the guest turns its X a quarter clockwise ([0,1,-1,0], UIKit's turn for
  orientation 3) from 0x... called from ..., in a window the launcher turns
  clockwise" up to eight times a session, with the frames the call came
  from; the placement's "fitted a guest window into ... (turn a b c d" says
  the turn it gave. See docs/uikit.md, "A landscape picture is turned for the
  landscape it was drawn for".
- `IOS32_UPRIGHT_ROOT_FRAME=0` leaves `-frame` of a root view to UIKit, as
  before: {0, 0, 480, 320} for a view that lies level in a landscape window.
  Otherwise, for an app from before iOS 8 on the landscape screen, a
  controller's own view that is the content of its window -- level, with its
  holder's bounds and middle -- answers the upright box, {0, 0, 320, 480}, as
  the view UIKit had turned in an upright window did; `-bounds` and `-center`
  are UIKit's either way. An app that makes a landscape bitmap from that frame
  with the sides swapped makes an upright one with the switch.
  `m32run --content-frame` says which shapes are answered, and the switch is
  the arm of it where none is; `m32run --content-holder` says which holders
  count as their window's size, which is either way up, for a thread that asks
  while the host's turn is on its way.
  `m32run --shown-turns` says which apps are asked as the window is shown.
- `IOS32_CALLBACK_BUDGET=<steps>` is the number of guest steps one native to
  guest callback may run with no trap served before it is cut as stuck
  ("step limit" in its FAILED line), in place of 4000000000. A trap the
  interpreter answers inside its loop -- memcpy, the string, divide and float
  helpers, the SjLj pair -- restarts the budget as one that goes through
  dispatch does. The body of a thread the guest started -- NSThread's, an
  operation's, `performSelectorInBackground:`'s -- is not cut, as a thread
  made with `pthread_create` is not: it says once that it passed the budget
  ("a body, kept running") and ends with the session. It is there for the
  test: `m32run --turnwatch` under it runs three callbacks that say which of
  them the budget cuts, then the same spin as a thread's body and as a
  callback on a lent thread, and nothing else.
- `IOS32_STATUS_BAR_FRAME=0` leaves `-[UIApplication statusBarFrame]` to
  UIKit, which answers CGRectNull -- an origin at infinity -- in a scene-based
  app. A guest is otherwise answered as its era was: {0, 0, width, 20} of the
  screen it is told, CGRectZero when its Info.plist or its last
  `-setStatusBarHidden:` hides the bar, and before iOS 8 the strip down the
  side of the upright screen under a landscape interface. An app that sets a
  view's y from the frame puts it at infinity with the switch.
  `m32run --statusbar` is the table.
- `IOS32_FIRST_UNIFORM_OF_MANY=0` sets nothing where a `glUniform` call brings
  several elements to a uniform that is no array, as iOS 9 does. Otherwise the
  first is set; the call raises `GL_INVALID_OPERATION` either way.
- `IOS32_GUEST_BOOL=0` has a trampoline hand a guest method's BOOL to its
  caller on this side as the guest's word, where it is otherwise made 0 or 1
  when the method's registered return is `B` (a class above the guest's or a
  protocol declares it, or the guest wrote a C99 bool). A guest's BOOL is a
  byte that is YES when it is not zero, and a method that answers
  `orientation & supported` answers 2, which a caller here reads as NO in
  `if (!accepts)`. A return registered `c` is the byte it is either way, and
  the questions this side puts to a guest by hand read a byte either way.
  `m32run --boolreturn` is the table, and the switch the arm of it in which
  the 2 comes back.
- `IOS32_GUEST_RECOGNIZERS=0` answers a guest's -gestureRecognizers to a
  control with UIKit's whole list, its own recognizers among them, as before.
  Otherwise a control -- less the text field -- answers only the recognizers
  the guest added to it with -addGestureRecognizer:, and nil when it added
  none, which is what a new UIButton answered on iOS 3.2 to 6; a guest that
  reuses the single-tap recognizer a view already has was adding its target
  to UIKit's. `m32run --guest-recognizers` says which classes that is.
- `IOS32_PORTRAIT_MODAL=0` leaves the view of a controller the guest
  presents as UIKit laid it out, the long side across with a landscape
  window, as before. Otherwise a presented controller that supports no
  landscape -- in a guest linked before iOS 6 one whose own
  `-shouldAutorotateToInterfaceOrientation:` refuses both, from iOS 6 one
  shown as things are whose `-supportedInterfaceOrientations` has neither --
  has its view given the upright screen's size and a quarter turn in the
  middle of the window once its transition is over, where the view is level:
  a nib of 320x480 is then all on the screen, on its side, with the buttons
  along its bottom edge in reach. `m32run --portrait-modal` says which views
  that is and what they are given.
- `IOS32_TURN_OWNER=0` takes every controller that owns a GL view for one
  UIKit turned, as before: the view is laid to its landscape window's shape
  with nothing noted, and the renderer cannot give it the portrait shape
  back. Otherwise a controller that is not its window's root, in a guest
  linked before iOS 6, is asked `-shouldAutorotateToInterfaceOrientation:`
  for the landscape the interface is in, and one that has no such method or
  refuses is a controller whose view UIKit left upright. With
  `IOS32_TURNWATCH` set the launcher logs both judgements, "owned" and "by a
  controller UIKit turned".
- `IOS32_TURN_ADOPTED=0` takes a window's root for a controller UIKit
  turned whoever made it the root, and every controller of a guest linked
  from iOS 6 with it, as before. Otherwise the root the launcher gave a
  window the guest gave none is no such root: on iOS 6 and 7 UIKit turned the
  root the guest set and what that presented, and no other controller, and
  before iOS 6 the adopted root is asked
  `-shouldAutorotateToInterfaceOrientation:` like any controller that is not
  the root. A GL view such a controller owns is then noted with its portrait
  shape as it is laid to its landscape window, and the renderer gives it
  back to a guest that goes on drawing portrait into it. `m32run
  --uikit-turned` says whose turn a controller's view is.
- `IOS32_TURN_REFUSED_ROOT=0` takes the root a guest linked against iOS 6 or
  7 set on its window for a controller UIKit turned whatever it answers, as
  before. Otherwise such a root with a `-shouldAutorotate` of the guest's own is
  asked it, and one that answers no is a root UIKit left upright: a GL view
  it owns that already has the landscape window's shape is noted with the
  portrait one, and given it back if the guest goes on drawing portrait
  into its surface. A view is given its shape back after thirty presents
  drawn that way, or, where the shape noted times the layer's scale is the
  surface itself -- given once and never made again -- half a second after
  the first, whether or not the guest presents again; `m32run --given-back`
  says which. The log says "draws portrait into the surface turned to its
  window".
- `IOS32_RELEASED_WINDOW=0` leaves a window on the screen when the guest
  gives back its last reference to it, as every window was left before.
  Otherwise a window the guest made and released goes there, as on a device,
  or, where something else still holds it, is hidden and the controllers in it
  told they disappeared (docs/uikit.md, "A window the app lets go of").
- `IOS32_ADOPTED_ROOT_GOES=0` keeps a controller the launcher made a window's
  root for as long as the window, as before. Otherwise it goes at the end of the
  turn in which the guest lets go of it ("the guest has let go of a ... the
  launcher had made a window's root"; docs/uikit.md, "A window the launcher gave
  a root"). `IOS32_RRTRACE` gives the class it traces a `-retain` of its own, and
  a controller of such a class is never judged: the two cannot be used together.
- `IOS32_ROOT_UNDER_GUEST=0` leaves the launcher's own window at
  `UIWindowLevelNormal` while a guest runs, as it was: the black it paints
  behind the guest then covers every window the guest put below that level.
  By default it is moved to `Ios32LauncherRootWindowLevel()` for the length
  of a session, and below a guest window that names a level lower still. A
  guest window shown at or under the root is logged either way ("is shown at
  or under the launcher's root"), which with the default no crawl should
  ever say.
- `IOS32_SCENE_SIZED_WINDOWS=1` leaves a placed guest window counted by
  UIKit as the scene's size where it entered the scene at that size, as it
  was: an iPad app told 768x1024 on a 768x1024 iPad is then put back to the
  scene's rectangle, under its fit, by the next turn or return from the
  background. By default every placement ends by writing the window's bounds
  back, which has UIKit measure it where it now is (docs/uikit.md, "A window
  the size of its scene"); "a placed guest window the scene's size (...) is
  kept out of UIKit's resize to its scene" says it once for each window it
  took off that size. The follower places the guest's windows again, past
  the launch, when "the scene turned to orientation N under a running app"
  and when "a guest window was resized to WxH (frame ...) under a running
  app; placing it again" -- a window a placement gave the guest's screen and
  something else gave another screen's size, four times a session at most
  for one window. Those two are the write-back's guard, and with the switch
  the follower places nothing again on a turn or for a resized window
  either, so the switch is the whole of the old way of the window. It also
  places them again when "the safe area became t/l/b/r under a running app".
  The safe-area watch is the status bar's -- the room of a guest that shows
  its bar under a host bar taller than its own moves when the bar comes or
  goes -- so it stays under this switch and goes under
  `IOS32_HOST_STATUS_BAR=shown`; with both, the follower is what it was.
  The search for the launcher's window the safe area is read from passes
  over the guest's windows whichever way the switch is.
- `IOS32_HOST_STATUS_BAR=shown` keeps the host's status bar over every guest
  and places every guest below it, as it was, and with it the follower does
  not watch the safe area. By default a guest whose screen is the display's
  shape (to within a hundredth, fitted to the display rather than to 3:2) is
  placed as on its device, into the safe area with the bar's band given
  back, and the host's bar is hidden while the guest hides its own and laid
  over the guest's own band while it shows it, looking as the guest's own
  did (docs/uikit.md, "The status bar over a guest the display's shape";
  `ios32/HostStatusBar.swift`). The guest's word is its last
  -setStatusBarHidden: for an app built before iOS 7 or one whose plist
  sets UIViewControllerBasedStatusBarAppearance to NO, and its controllers'
  -prefersStatusBarHidden for any other, its plist's UIStatusBarHidden until
  either says. The controllers are asked only where the bar follows the
  guest at all (the shape, the fit, and not this switch): under the switch,
  and for any guest of another shape, nothing of the guest's is asked and
  no line about its bar is written. The lines: "the host's status bar is hidden for a guest the
  display's shape (guest WxH, display WxH)", "the host's status bar is shown
  again (why)", "a second after the host's status bar was to be hidden" (or
  shown) "the scene's status bar is hidden/shown (frame ...), and the
  overlay's controller was asked N time(s) whether to hide it" -- what UIKit
  did, which on a device says whether the overlay's controller is the one it
  asks --, "a guest the display's shape is placed as on its device, over the
  status bar's band, in {{x, y}, {w, h}}; the host's bar is hidden" or "is
  laid over the guest's own", "the host's status bar over the guest's own is
  drawn as the era's: a black band / a translucent black band / a grey band
  / no band, light/dark text", "a guest the display's shape that shows its bar is placed below the
  host's, which is taller than the guest's own at the picture's scale",
  "the guest's controllers hide its status bar now: a <class> answers ..."
  (or show) each time the controllers' answer changes, and from the runtime
  "the guest hides its status bar now" or "shows" each time the word the
  host's bar follows changes.
- `IOS32_DIALOGUE_KEEPS_DELEGATE=1` has the stand-ins for UIAlertView,
  UIActionSheet, Game Center's two screens and the media picker retain their
  delegate from the moment it is given until it is replaced or the stand-in
  goes, as they did before they named it weakly. By default a stand-in names
  its delegate by a weak reference, as UIKit, GameKit and MediaPlayer did,
  which reads nil once the delegate has gone, and retains it only around
  each callback (docs/uikit.md, "A dialogue's delegate"): a delegate its
  owner let go of while the dialogue is up is freed then and told nothing
  more, as on a device. Under the switch a delegate lives as long as its
  dialogue: an object that raised an alert, released it and was then released
  itself is freed a turn after the dialogue goes, and whatever its `-dealloc`
  stops -- a music queue, a timer -- goes on until then; and a delegate let go
  of while its dialogue is up hears every callback. The switch is for telling whether
  something a guest does wrong after a dialogue comes from its delegate now
  being freed where it was kept. The popover's stand-in, which never kept
  its delegate for life, is not under it.
- `IOS32_HOST_SCREENS=0` puts a screen of the host's that the guest
  presents -- UIImagePickerController (the camera and the photo library),
  UIVideoEditorController, a QLPreviewController, SKStoreProductViewController,
  SFSafariViewController, the Game Center, contacts, calendar and Wallet
  screens without a stand-in, the Files picker, and UIKit's own navigation
  controller around one of them -- into the guest's window, as before: laid
  out in the guest's points, magnified with its picture and cut at its
  edges, made full screen, and given what every presentation of the guest's
  own is given. Only the composers, the share sheet and the alert controller
  then go up on the host's side, from the arm in msgSend alone, the
  composers keeping the guest's controller and nothing else. By default
  each of those screens is put up from the dialogue window, at the host's
  size, in the style it brings and the orientation the scene is in, with
  its popover pointed across, and the guest's dismissals of the controller
  it was presented on reach it (docs/uikit.md, "A screen of the host's the
  guest presents"). A camera whose controls or overlay are the guest's stays
  in the guest's window either way -- the overlay as the guest set it, not as
  `-cameraOverlayView` answers, which today's UIKit answers with an empty view
  of its own for every camera. The log says "<class>, presented by the guest
  on <class>, is put up on the host's side at the host's size, in the style
  it brings (n), by <who>" for the first eight, "a dismissal asked of <class>
  goes to the screen it presented on the host's side" for the first eight
  UIKit sends there, and why one is kept in the guest's window: "<class>, a
  camera, is kept in the guest's window: the guest gave it an overlay of its
  own (-setCameraOverlayView:)" or "...: the guest turned its controls off
  (-setShowsCameraControls:NO)", and "<class> is kept in the guest's window:
  nothing on screen can present it on the host's side". A camera already up
  on the host's side that the guest then gives an overlay, or turns the
  controls of off, stays there and says so ("the guest gave an overlay to a
  camera already up on the host's side; it stays there").
- `IOS32_WAY_OUT_OVER_HOST_SCREENS=0` judges the launcher's way out by the
  guest's picture alone, as before: a screen of the host's in the dialogue
  window that reaches the way out's place -- the camera above, full screen --
  leaves it lit, claimed by the window over the guest and pressed by a tap,
  so a tap meant for the camera's switch asks whether to quit, and no hold is
  watched on the dialogue window. By default such a screen is something the
  way out is over, as the picture is: half lit, a tap at it the screen's, and
  a hold of two seconds asking (docs/uikit.md, "The way out over a screen of
  the host's"). The log says "<class>, a screen on the host's side, is over
  the way out: a tap there is the screen's, and the way out is held two
  seconds to ask" when one comes over it, and "no screen on the host's side
  is over the way out any more: ..." when it goes, with how the way out is
  pressed then. Where the way out becomes an item of a bar of the
  launcher's while one is over it (`IOS32_WAY_OUT_IN_THE_BAR`, below), the
  line is "the way out over the guest is not drawn while the way out is an
  item of the launcher's bar, so whether a screen on the host's side is over
  it is not asked", and nothing is said of how it is pressed; drawn over the
  guest again, a screen still over it is said to be over it again.
- `IOS32_WAY_OUT_IN_THE_BAR=0` never makes the launcher's way out an item of
  a bar of the launcher's -- iOS 27.1's vertical bar, or its navigation bar
  beside the status bar: it is drawn over the guest wherever it is, and the
  bridge's dialogue window and the launch card keep the whole scene. By
  default, where the launcher's window has a vertical bar's edge
  (`UITraitCollection.verticalBarEdge`) and a column in its safe area on that
  side -- the iPhone Duo closed, or open and turned -- the way out is a button
  of the launcher's toolbar in the bar's column, and the dialogue window and
  the card are the rest of the scene; and where there is no column and the
  launcher's navigation bar starts above the window's safe area -- the iPhone
  Duo open and upright, where the bar is in the status bar's row (from 24,
  against a safe area from 82; its large title is below the row, 82 to
  134.67) -- the way out is that
  button at the trailing end of the navigation bar, the bar's title is empty
  and Edit and the ＋ are left out, and the dialogue window and the card are
  the scene below the band (docs/uikit.md, "The way out in the launcher's
  vertical bar or across the top"). The log says "the way out is an item of the
  launcher's vertical bar, in its column at {{x, y}, {w, h}}: a tap on it
  asks, and the way out over the guest is not drawn", "the way out is an
  item of the launcher's navigation bar, in its band across the top at
  {{x, y}, {w, h}}, beside the status bar: a tap on it asks, and the way out
  over the guest is not drawn", or "the way out is drawn over the guest:
  there is no vertical bar's column beside the launcher, and its navigation
  bar is not in a band beside the status bar" (or "...:
  IOS32_WAY_OUT_IN_THE_BAR=0"), once a session and each time it changes.
  While the way out is the bar's, the line of the way out's place says "the
  way out over the guest is not drawn and cannot be pressed while the way
  out is an item of the launcher's navigation bar (or vertical bar); drawn,
  it would be at ..., beside (or over) the guest's picture (...)", in place
  of "the way out at ... is beside the guest's picture (...): a tap on it
  asks" or "... is over the guest's picture (...): ...", which it says while
  the way out is drawn over the guest, as it is under the switch.
- `IOS32_SKIP_PAD_OPAQUE=0` hands the host the guest's pixels as they are
  where an image is made from a format with a skipped byte (eight bits a
  component, thirty-two a pixel, `kCGImageAlphaNoneSkipFirst` or
  `NoneSkipLast`). By default the image is made from a copy in which that
  byte is 0xFF, because the simulator's CoreGraphics composites a zero there
  as an alpha of zero over premultiplied colour: each draw is then added onto
  what the destination held. The arm `m32run --skippad` has to see read back
  the guest's zeroes.
- `IOS32_HANDLES_HELD=session` has the handle table hold every object the
  guest was handed until the session ends, as it did, but for an animation. By
  default its two references are given back at the end of the main run loop
  turn, or of the turn the guest lets go of its own last in, and it takes none
  off the main thread (docs/bridge.md, "What is held of a guest's object").
  Under the switch nothing of the guest's that an array, a notification or a
  view holds is ever deallocated; it is for telling whether something that
  goes wrong comes of an object having gone. `IOS32_HANDLES_HELD=never` holds
  nothing on the main thread either: what this side makes, hands to the guest
  and releases is then gone before the guest has it, on any thread, every time,
  where by default it goes only off the main one. A class, and an object of
  CoreFoundation's own class, are held for the session under all three.
- `IOS32_TURNWATCH=<part of a class's name>` says of the objects of such
  classes which the end of a turn gives back that nobody else had, and where
  each that is first handed over off the main thread came from, with its
  retain count and the host's frames.
- `IOS32_CG_GIVE_BACK=0` keeps for the session every CoreGraphics object the
  guest was handed. By default an image, data
  provider, colour, colour space, path, gradient or font the guest made with
  a Create or a Copy gives the table's two references back at the end of the
  turn in which the guest released its last counted reference. With the
  switch a game that makes an image a frame grows by
  the frame again, which is the arm `m32run --cgrelease` has to see.
- `IOS32_HELD_TO_LAST=0` gives back both of the handle table's references to
  a data provider or a colour space at the end of the turn in which the guest
  let go of it, as before. These two types keep their own count and are freed
  without taking their associations off, so nothing empties their entries
  when they go; by default the table gives back one reference and keeps the
  other until the count says it is the last, then empties the entry itself
  and lets go ("the handle table let go of the last reference to", once). A
  provider that outlives the turn it was released in is therefore freed, and
  its release callback run, at the end of the turn in which its image goes
  rather than inside the image's release. With the switch every provider a
  guest makes and releases leaves an entry naming its address for the
  session, which is the arm `m32run --lastheld` has to see.
- `IOS32_POOL_RELEASE=0` disposes of every `NSAutoreleasePool` the guest
  sends `-release` without popping it, as before. By default a pool released on
  the thread it was made on, in the same call into the guest, is popped by that
  release ("a pool the guest made is popped by its -release"); without it what a
  thread of the guest's own autoreleases is kept until the thread ends, and what
  a game that turns the run loop itself autoreleases until the game does.
- `IOS32_GIVE_BACK_LATER=0` ends a stop's give-back of the handle table as it
  used to end: when its two seconds run out, what it has not reached is let
  go of unreturned, and the count of what holds what is on that clock. By
  default the count is off the clock and what is left is given back on
  later turns of the main thread, eight milliseconds at a time ("left for
  later turns" at the stop, then "of the N handles a stop left for later
  turns" with the host heap when the last is done); a launch that begins
  first finishes it before it makes anything, within ten seconds. The arm
  `m32run --handlesleft` has to see leave its objects behind.
- `IOS32_LITERAL_RECORDS=0` makes each of the guest's constant strings with
  `-initWithBytes:length:encoding:` again, which for seven ASCII characters
  or fewer is a tagged pointer: a value every string with that text shares,
  so that a string the frameworks build later reaches the guest as the
  constant's own address, and the strings are given back when the session
  ends. By default a constant is the record a compiler lays out for one
  (the isa a compiled literal carries, which `__CFConstantStringClassReference`
  names and the bridge reads out of a CFSTR of its own, then the flags, the
  characters, the length), made once for the process and kept: an object of
  its own, as a device's is. The arm `m32run --literals` has to see a substring be the
  constant again.
- `IOS32_STRING_BYTES_PAST_END=0` sends a host string's
  `-getBytes:maxLength:usedLength:encoding:options:range:remainingRange:` on
  as it came when the range runs past the string's end, to raise
  `NSRangeException` as today's strings do. By default a range that starts
  inside the string, or at its end, is answered as CF of the guest's day
  answered it: the characters the string has, then a NUL for each character
  past the end while the buffer allows, and YES ("answered as CF did" in the
  log, four times at most). The arm `m32run --stringbytes` has to see raise
  again.
- `IOS32_DATA_BYTES_PAST_END=0` sends a host data's `-getBytes:range:` on as
  it came when the range runs past the data's end, to raise
  `NSRangeException` as today's Foundation does. By default a range that
  starts inside the data, or at its end, is answered as the Foundation of
  the guest's day answered it, without a raise: the bytes the data has from
  there on, then a zero for each byte past the end, up to the length asked
  ("answered as the era did" in the log, four times at most). The arm
  `m32run --databytes` has to see raise again.
- `IOS32_UNISSUED_STREAM_EOF=0` answers stdio on a stream this side never
  issued -- the null a failed `fopen` answered, or a stream already closed
  -- as it used to: 0 from `getc`, `fgetc`, `feof`, `ferror`, `fseek`,
  `fclose` and the like, -1 only from the calls that tell a position or
  scan. By default such a stream is one at its end with an error on it: -1
  for a character, a count or a status, NULL from `fgets`, 1 from `feof`
  and `ferror`, and `EBADF` in errno ("on a stream this side never issued",
  eight times at most); `fflush(NULL)` is every stream and still 0. The arm
  `m32run --survey` has to see hand out NULs for characters.
- `IOS32_HOME_GUARD=0` lets a guest move, rename and remove the directories
  its home is made of -- the home, its Documents, Library and tmp, and its
  bundle -- as it could: each is a link this side made, and the real file
  manager and `rename`, `unlink`, `rmdir`, `remove` and `removefile` take a
  link as they take anything. By default the call is refused as a device's
  sandbox refused it, `NO` with `NSFileWriteNoPermissionError` over `EPERM`
  from the file manager and -1 with `EPERM` from the C calls ("which is one
  of the directories its home is made of" in the log, once for each guest),
  and the link is left. What is inside those directories is never refused.
  The arm `m32run --homelinks` has to see lose its links.
- `IOS32_PREFS_MUTABLE=0` answers a guest the dictionaries and arrays of its
  own preferences file as it used to: read with their containers immutable,
  so that a guest writing into what `-[NSUserDefaults objectForKey:]`
  answered raises (`-[__NSDictionaryI setObject:forKey:]: unrecognized
  selector`, or the same from `-setValue:forKey:` or an array's
  `-addObject:`), in every session after the one that first wrote the key.
  By default a container read from `Library/Preferences/<id>.plist` is the
  defaults' own mutable object, nested ones included and the same one each
  time it is asked for, as on a device of these apps' years, and
  `-setObject:forKey:` of that same object keeps it and writes the file. A
  value set during the session is an immutable copy either way. The arm
  `m32run --kvstore` has to see decline its writes.
- `IOS32_ERA_DATA_TEXT=0` leaves `-[NSData description]` and the bytes form
  of an NSValue's as today's Foundation writes them,
  `{length = 5, bytes = 0x01080f161d}`. By default they are iOS 9's,
  `<01080f16 1d>`, for the whole process (docs/bridge.md, "Foundation's
  text, as iOS 9 wrote it").
- `IOS32_ERA_JSON_REALS=0` leaves the reals of what
  `+[NSJSONSerialization dataWithJSONObject:options:error:]` answers a guest
  at today's seventeen digits, `0.10000000000000001`. By default each is the
  number's description, as iOS 9 wrote it. With it at 0 the arm hands back
  the host's text before it walks anything, so a build of the 18th to the
  20th of December 2026 that dies with `the selector was length` and `in a
  send of dataWithJSONObject:options:error:` (eraJSONData on the host's
  stack: it read a description the pool of
  `-enumerateKeysAndObjectsUsingBlock:` had freed, docs/bridge.md) lives
  with it set.
- `NSZombieEnabled=YES` is Foundation's, and works on m32run as on any
  process: an object freed and messaged after is named every time,
  `*** -[CFString length]: message sent to deallocated instance 0x...`, and
  the process stops there, where without it the host dies only when the
  freed memory has been handed on, and somewhere else. A crash in
  objc_msgSend inside one of the bridge's own arms, the receiver's isa
  nought or a wild address, is the first thing to put to it.
  `check_a_json_real_in_a_dictionary_outlives_its_enumeration` runs
  `m32run --eratext` so.
- `IOS32_ERA_CLASS_NAMES=0` tells a guest today's name for a class iOS 9 did
  not have -- `NSTaggedPointerString`, `__NSSingleObjectArrayI`,
  `Ios32UserDefaults` -- where by default it is told the one iOS 9 gave the
  object (`__NSCFString`, `__NSArrayI`, `NSUserDefaults`).
- `IOS32_NAMES_IN_TEXT=0` leaves the names this side registers a guest's
  classes under, and its stand-ins' own, in the descriptions, joined lists and
  exceptions' reasons a guest is answered.
- `IOS32_ERA_UIKIT=0` puts none of the hooks on that give a guest's UIKit
  objects iOS 9's defaults and the told screen's sizes -- a date picker's
  wheels, the white an old app's wheels turn on, the light grey of its
  placeholders, the cells of a table read again, a table's estimated heights
  of nought, a text view's Helvetica 12,
  a search bar's and tab bar's width, the proximity sensor's setting, the
  fixed coordinate space told in the guest's screen, a guest's controllers
  kept out of the vertical bar (docs/uikit.md, "What today's UIKit does by default that iOS
  9 did not"), a guest's tab bar pictures drawn down to the room today's bar
  gives them (docs/uikit.md, "A tab bar item's picture, in the room today's
  bar gives it"). Read once a process, when the first session binds its
  classes.
- `IOS32_BUNDLE_NAME=0` gives every guest's bundle a one-character link
  again, `h/d.app`, as all of them had. By default the link is the bundle's
  own name, `h/Name.app`, where the directory it is made in is no longer
  than a device's `/var/mobile/Applications/<UUID>/` was (62 bytes; the
  simulator's `/var/tmp/i32-xxxx/h/` is 20, a device's container today is
  not) and no other bundle was handed that path in this process ("named
  another app's bundle earlier in this process" in the log when one was).
  The line "guest resources are ..." says which a guest got.
- `IOS32_ROOTLESS_SAFE_AREA=0` leaves a guest window that has no root view
  controller the safe area UIKit works out for it, which changes when the
  window or the scene moves and lays the window's views out again. By
  default such a window answers a safe area of zero from before it is first
  placed. "a guest window with no root answers no safe area, and its ... has
  one ... all the same" in the log, once, is a view that was given one
  anyway.
- `IOS32_HOME_RELINK=0` gives up on a home in which something that is not a
  link stands where one belongs ("is not a link; the guest writes where the
  host does"), which hands that guest and every guest after it on the same
  simulator the launcher's long paths until `/tmp` is emptied. By default
  what is there is moved away and the link made again ("was a directory and
  not a link: N item(s) moved into ..."): into the Documents, Library or tmp
  of the guest the home was last made for, read from the note beside the
  home (`h.id`), with any name that guest already has put aside under
  `Documents/data/<id>/Left in home`; all of it is put aside there, under
  the guest now starting, when there is no note. A standalone app has no note:
  its home is never another guest's. The arm
  `m32run --homelinks` has to see give up.
- `IOS32_DEVICE_MEDIA=0` leaves a path under `/var/mobile/Media` (or
  `/private/var/mobile/Media`) as the guest wrote it, which on every host is
  a directory that is not there. By default the guest has a media directory
  of its own, `Documents/data/<id>/Media`, made with its `DCIM` the first
  time the guest names it ("the guest names ...; the device's media directory
  is its own ..."), and such a path is read as the same path under it: in the
  C calls that name a file and in the guest's constant strings, so the string
  an app reads back from `@"/var/mobile/Media/DCIM/"` is the moved one. An app
  that compares that string with something, or shows it, is the reason to
  turn this off. `/var/mobile/Library` is never moved. The arm
  `m32run --homelinks` has to see fail at every step.
- `IOS32_RETIRED_FONT_FILES=0` leaves a font file of the iPhone OS 2 and 3
  system's missing when a guest opens it by its path -- one of the file
  names in `kRetiredFontFiles`, under `/System/Library/Fonts`, that today's
  system does not have. By default the path is answered with a file that has
  the same face first ("font file ... is no longer on the system; ... answers
  for it, in ...", once for each file): the system's own file where the face
  is first or alone in it, and otherwise the one face written out of its
  collection into `Library/Caches/ios32-fonts` (the temporary directory under
  `m32run`). `fopen`, `stat`, the existence tests and
  `CGDataProviderCreateWithURL` are all answered the same file, so a guest
  that reads the character map with its own FreeType and draws with a CGFont
  gets one face in both. With the switch the file does not open and the font
  is NULL, which is the arm `m32run --retiredfont` has to see.
- `IOS32_CHARACTER_TABLE=0` hands a guest a font's 'cmap' as the font has it.
  By default one without a format 4 subtable is given one made out of its
  format 12 one ([bridge.md](bridge.md#a-fonts-table-of-characters)).
- `IOS32_TZ_HOST=0` leaves `/usr/share/zoneinfo` to the simulator's iOS root
  where that root has a `/usr/share` and no zoneinfo in it: the directory is
  then missing to `opendir`, `stat`, `access` and the file manager, while a
  file in it still opens from the host, which is how it was. By default the
  whole tree is the host's wherever the root has no such directory ("the
  simulator's iOS root has no /usr/share/zoneinfo; the time zone database is
  the host's", once), so a runtime that lists the zones finds the directory
  it reads `+VERSION` from. A root that has a zoneinfo of its own answers for
  all of it either way, and nothing beside the database is moved. Nothing of
  this runs on a device. `m32run --tzdatabase` asks under whatever
  `IPHONE_SIMULATOR_ROOT` it is run with.
- `IOS32_OLD_GLYPHS=ours` draws `CGContextShowGlyphsAtPoint`,
  `CGContextShowGlyphsAtPositions` and `CGContextShowGlyphsWithAdvances` here
  with `CTFontDrawGlyphs`, as they were drawn while the OS was taken to draw
  nothing for them. By default the three go to the OS's own functions of
  those names with the guest's arguments (positions and advances at this
  side's widths), as `CGContextShowGlyphs`, `CGContextShowText` and
  `CGContextShowTextAtPoint` always did: the same screens shot both ways on a
  simulator were the same pictures, and `m32run --oldglyphs` makes a guest's
  calls of all three both ways and says how much each drew and where. With
  the switch the font and the size are recorded as `CGContextSetFont` and
  `CGContextSetFontSize` set them, and the drawing is what it was, with its
  three differences: `AtPoint` adds no `CGContextSetCharacterSpacing`, a font
  does not come back with `CGContextRestoreGState`, and a font chosen only by
  `CGContextSelectFont` draws nothing. Without it nothing is recorded: the
  context has what the guest set, and the text position is its own. The log
  says once that the switch is on. A system that has not all three of the
  functions draws them the same way and says so. Any other value -- `os`,
  which used to ask for the forwarding, among them -- and unset is the OS.
  Not measured on a phone: a label missing there and present with the switch
  is what would say a phone's OS draws nothing after all.
- `IOS32_GUEST_BYTES_SEND=0` refuses a send to bytes in guest memory whose
  first word is one of the guest's own classes, as "guest bytes rather than
  an object". By default, where that class has no ivars -- or the word is a
  cell the guest copied such a class's record into -- the guest's own method
  for the selector is run with the bytes as self, as the device's
  `objc_msgSend` runs it ("is the guest's own bytes with its class ... first"
  in the log, once for each class); `-self`, `-class`, `-superclass`,
  `-hash`, `-isEqual:`, `-isProxy`, `-isKindOfClass:`, `-isMemberOfClass:`
  and `-respondsToSelector:` are answered from the isa where the guest has
  no method for them, `-autorelease` is the bytes themselves with nothing
  put in a pool, and anything else is refused with the class named. The
  same switch stops `objc_setProperty` sending such a value the guest's
  `-copyWithZone:` or `-retain` and what the slot held `-release`, and
  `_Block_copy` moving a literal of such a class out of its frame. A blocks
  runtime an app links into itself makes its literals this way. The arm
  `m32run --guestbytes` has to see refused.
- `IOS32_STRING_NPOS=0` leaves `basic_string`'s `npos` unbound where a guest
  imports it -- libstdc++'s and libc++'s, narrow and wide -- so the slot keeps
  its import trap and the guest reads 0 through it, as before. By default
  each is a word holding 0xFFFFFFFF, as armv7's libraries defined it. Either
  way the bind ends by naming every C++ variable it left reading as 0 ("the
  guest imports the variable ..., which this side does not provide"), which
  with the switch is where `npos` shows up. The arm `m32run --dataconst` has
  to see answer none of the four.
- `IOS32_ALLOCATOR_CONSTANTS=0` binds `kCFAllocatorNull` and
  `kCFAllocatorSystemDefault` to a zeroed word each, as `kCFAllocatorDefault`
  is, and leaves `kCFAllocatorMalloc`, `kCFAllocatorMallocZone` and
  `kCFAllocatorUseContext` to the general rules, as before: a guest that
  names the null allocator has then named the default one. By default each
  of the four that is an object is a handle for the host's own and
  `kCFAllocatorUseContext` is the device's 0x3ab, so a bridge is handed the
  allocator the guest meant. As a deallocator `kCFAllocatorNull` leaves the
  guest's bytes where they lie (`CMBlockBufferCreateWithMemoryBlock` copies
  them for any other); as the allocator of a creation it makes nothing, as
  on a device -- NULL, null out-parameters, or CoreMedia's and CoreVideo's
  own allocation status ("was asked to make its answer with
  kCFAllocatorNull" in the log, once for each function). The arm
  `m32run --allocators` has to see read all three as null and copy the
  block.
- `IOS32_VIEW_BYTES_OPAQUE=0` draws the bytes a guest wrote into an opaque
  view's context (`CGBitmapContextGetData` of a `-drawRect:` context) as
  premultiplied pixels, as a view that is not opaque has them. By default an
  opaque view's are drawn as pixels without alpha, from a copy in which the
  fourth byte is 0xFF, as iPhone OS skipped that byte of an opaque view's
  backing store: a guest that leaves zero there after a blend otherwise has
  those pixels added onto what the view held. The arm `m32run --viewbytes`
  has to see find alpha in the image again.
- `IOS32_RUNLOOP_PASSES=1` cuts every run loop turn a guest thread takes into
  timed passes of a second again, the untimed ones too: `CFRunLoopRun`,
  `-[NSRunLoop run]`, a date in the distant future. By default those are one
  call CoreFoundation does not time, as on the device, because a loop that has
  been through a timed run can be deallocated after its thread has ended, by a
  queue of the system's, under whoever joined the thread and went on to
  invalidate a timer that was on it. `m32run --runloops` counts the loops that
  went with their threads; with the switch it asks the one thing only passes
  have, a stop that lands between two of them. The passes also hid a guest
  source that only its own `CFRunLoopWakeUp` wakes, while the bridge gave its
  schedule callback no loop to wake: it was performed at the next pass. That
  is fixed where it was wrong; see `IOS32_SOURCE_LOOP`.
- `IOS32_SOURCE_LOOP=0` gives the schedule and cancel callbacks of a guest's
  `CFRunLoopSource` zero for the loop and the mode again. By default they are
  given the guest's words for both, as the device gives them the loop and the
  mode: the handle `CFRunLoopGetCurrent` answers on the loop's thread and the
  one in the cell of the mode constant the guest imported. A guest that wakes
  the loop its schedule callback was given, after it signals the source, wakes
  nothing when it was given none, and a thread inside `CFRunLoopRun` then never
  performs the source. `m32run --sourceloop` asks both ways; with the switch
  the source is not performed, which is the arm it has to see.
- `IOS32_CF_CONTEXT_HOLD=0` gives CoreFoundation none of the guest's retain
  and release for the context of a timer, an observer, a file descriptor or a
  run loop source, or of a stream's, a host's or a net service's client, and
  keeps a run loop source the guest made for the session, as before. By
  default CoreFoundation calls the guest's own functions on the info when it
  does on a device -- at the making or the setting, around a callout of a
  timer, a descriptor or a stream, and at the invalidation, the deallocation
  or the replacement -- and a source the guest has let go of is given back by
  the handle table at the end of the turn (docs/bridge.md, "A context's retain
  and release are the guest's"). With the switch a guest that let go of its
  own reference to the info has its callbacks with one that is gone, which is
  the arm `m32run --cfcontext` has to see.
- `IOS32_FIXED_LAYOUT_COUNTED=0` makes the stand-in of an instance laid out
  the guest's way -- one of a class whose chain up to NSObject is the guest's
  own, in an app built by Xcode 11 or later -- as a Swift object's is, as
  before: on the host's heap, held by the map for the session, kept when its
  count reaches zero, and passed over by the guest's `objc_retain`,
  `objc_release` and `objc_autorelease`, so that no such instance an ARC
  guest lets go of is freed or told, and an MRC guest's last `-release` ends
  in NSObject's `-dealloc` freeing the stand-in the map still names. By default the map's reference is the
  guest's `+alloc`, the stand-in is made in the guest window, every retain
  and release reaches its count, and its last release runs the guest's
  `-dealloc` and gives back both blocks (docs/bridge.md, "What is held of a
  guest's object"). `m32run --fixedlayout` runs both ways; with the switch
  every instance is still alive after its last release, which is the arm it
  has to see.
- `IOS32_BLOCKS_COUNTED=0` marks every heap copy this side makes of a guest's
  block literal global, as before: `_Block_copy` hands it back, and
  `_Block_release`, `_Block_object_dispose`, `objc_release` and `-release`
  of it do nothing, so nothing a copy captured -- an object, a `__block`
  variable, another block -- is ever let go of, and the copy is never given
  back. By default a copy is counted as libclosure counts its own, in its
  flags with `BLOCK_NEEDS_FREE`, and so is a `__block` variable moved to the
  heap; the last release runs the copy's dispose helper, or the variable's
  `byref_destroy`, and gives it back, at once where the guest may be entered
  and at the pump's next safe point otherwise; and `dispatch_async`,
  `dispatch_after` and a group's blocks are held until they have run
  (docs/bridge.md, "A block is counted as the runtime counts it").
  `m32run --blockcounts` runs both ways; with the switch no captured object
  is freed by any release, which is the arm it has to see.
- `IOS32_BLOCK_WRAPPERS_COUNTED=0` keeps the rest of the count and hands a
  framework method that takes a block (`@?`) the wrapper it had before: a
  global block that keeps the guest's heap copy for the session, so a
  completion handler, an operation's block, a notification observer's or an
  animation's keeps what it captured for good. By default the wrapper is a
  stack block, which a framework that keeps it copies; the copy holds the
  guest's copy until the framework lets go of it, and the send's own
  reference goes as the send ends (docs/bridge.md). A wrapper a framework
  kept without copying it, called or copied once its send is over, holds
  nothing of the guest's any more: the call is declined and the copy takes
  nothing, each said the first twenty times. An A/B of a crawl that
  changes with `IOS32_BLOCKS_COUNTED` is cut in two by this one.
- `IOS32_BLOCKDEBUG=1` says each heap copy of a guest block made, retained,
  released and given back, each `__block` variable moved and given back, each
  last release that waited for the pump, and the counts after each -- copies
  made, given back and alive, variables the same, dispose helpers run and put
  off, releases refused -- and the counts once more at the session's end. A
  release of a word that is not a live copy of ours, or of one already at
  nought, is said without it, the first twenty times.
- `IOS32_CONTAINER_KIND=0` hands the frameworks whatever a guest's override of
  `-navigationController`, `-tabBarController`, `-splitViewController` or
  `-parentViewController` answers. By default an answer that is not nil and
  not of the class the getter is declared to return (`UINavigationController`,
  `UITabBarController`, `UISplitViewController`, `UIViewController`) is kept
  from them, and they are answered by the getter of the first class under the
  guest's -- nil for a controller no real container holds -- because today's
  UIKit sends the answer private messages of that class and an object that
  only imitates the container does not recognize them. The guest's own sends
  and its `-valueForKey:` are answered its object either way. Each class and
  getter is logged once ("answered a ..., which is no ..."). `m32run
  --containerkind` asks as the guest, as a framework and by key-value coding;
  with the switch the framework is handed the imitation, which is the arm it
  has to see.
- `IOS32_CLASS_INITIALISES=0` sends a guest's `+initialize` only to the class
  that has the method, and lets another thread's message to the class through
  while it runs. By default a class with none of its own is sent its
  superclass's, as itself, and the message waits, as the runtime has it (see
  [bridge.md](bridge.md#a-class-is-initialised-before-its-first-message)).
  `m32run --initialises` shows both.
- `IOS32_BLOCK_SCOPE=0` takes a reference to every host block that is passed
  to a method of the guest's as it arrives -- a copy of one in its caller's
  frame, a retain of one on the heap -- and keeps it for good. By default
  none is taken: the block is the caller's unless the guest keeps it
  (`_Block_copy`, `objc_retainBlock`, a retain or a `-copy`, a property or a
  strong store, a capture by a block that is itself copied; logged, "the
  guest keeps a block its caller passed"), and it is copied or retained
  there. A block in its caller's frame is called where it is, and its literal
  stands for nothing once the call returns; one on the heap is reached
  through a weak reference, for as long as somebody keeps it. A caller that
  checks that its block is gone when the call returns -- Swift does, for a
  closure passed as non-escaping, which it hands over as a heap block, and
  ends the process with "closure argument passed as @noescape to Objective-C
  has escaped" -- is then told the truth. A guest that calls a literal whose
  block has gone, without having kept it, is logged ("after the block had
  gone, without having kept it") and the call is not made. Global blocks are
  kept either way. `m32run --blockscope` passes blocks whose copy and dispose
  helpers count through guest methods that call them and that keep them;
  with the switch a block is still there after its caller has let go of it,
  whatever the guest did, which is the arm it has to see.
- `IOS32_BLOCK_POLYFILL=0` hands the frameworks a guest category's own
  version of a framework class method that takes a block. By default a
  framework that sends such a method -- `+[UIView animateWithDuration:animations:]`
  written over `+beginAnimations:context:` for an OS that had no block
  animations -- is answered by the framework's, as it is for a category on
  one of Foundation's value classes ("the guest's category ... is its own;
  the frameworks are answered by theirs"); the guest's own sends reach the
  guest's either way. `m32run --blockscope` sends one as a framework both
  ways.
- `IOS32_ARRIVAL_WHOLE=0` refuses the first instruction of a run of code
  lowered as the guest arrives, where it is four bytes long and the offline
  walk has a record starting at its second halfword -- as every later
  instruction of such a run is refused. By default that first instruction is
  taken whole when the arrival named its instruction set (the encoding of the
  instruction before it, or bit 0 of the address branched through): the guest
  is at that address, so the walk's record in the middle of it is a
  misreading, of the kind the walk makes when it reads the strings behind a
  literal pool as code. With the switch a guest that falls through or returns
  to such an instruction stops with "no IR at pc" there, which is the arm
  `tests/checks/interpreter.py` has to see.
- `IOS32_GUEST_MUTEX=0` makes guest mutexes no-ops again. They really exclude
  by default, owned by guest context; the no-op is kept as the arm a contention
  test has to see lose (`m32run --gmutex`). It replaces `IOS32_COOP_MUTEX`,
  which named a scheme that no longer describes it. Everything answered as a
  guest mutex goes with it: libc++'s mutexes, a stream held with `flockfile`
  and the stdio calls that wait for it, shared_ptr's atomic functions' mutex,
  `@synchronized` and an atomic C++ property's copy -- the arm
  `m32run --oneatatime` has to see let a second thread in.
- `IOS32_PARK_WAKE=0` wakes every parked guest thread at each guest mutex
  release, whatever it is parked on, and leaves a thread parked on a
  semaphore to find a post at the end of its 2 ms slice, as both were. By
  default a release wakes only the parks it can end, and a semaphore post
  wakes a thread parked on a semaphore at once: the arm `m32run --hthreads`
  has to see lose. See [threads.md](threads.md).
- `IOS32_MAIN_SLEEPS=0` answers a libc sleep on the main context at once,
  with one turn of the pump, as every such sleep was answered. By default,
  a `usleep`, `nanosleep`, `sleep`, `mach_wait_until` or
  `this_thread::sleep_for` of a millisecond or more is waited out: a
  millisecond at a time with the turn and the bridge lent and the pump turned
  between passes, and over as soon as a worker posts the main thread a UI
  send, which is made. A guest that paces its frame
  with a sleep on the main thread now loses the time a device lost to it, so
  this is the switch for a frame rate that moved. Shorter sleeps and a sleep
  made from inside the pump are answered at once either way. The progress report says how many were waited out and how
  many ended early. `m32run --mainsleep` drives both. See
  [threads.md](threads.md).
- `IOS32_LAUNCH_NOTIFICATION=0` leaves
  `UIApplicationDidFinishLaunchingNotification` unposted, as it was. By
  default it is posted once for each guest launch, through the default
  centre: after the delegate's `-application:didFinishLaunchingWithOptions:`
  or `-applicationDidFinishLaunching:` has returned (or at once, for a
  delegate with neither) and before `-applicationDidBecomeActive:`, with the
  application the delegate was handed as its object and no userInfo. UIKit
  posted its own for the launcher before any guest was loaded, so a guest
  that starts part of itself from an observer of it -- a category's `+load`
  that subscribes, the way a game engine's plugins do -- never started that
  part. Whatever in the process observes the name hears it again at each
  guest launch, which is what this switch is for if something of the host's
  turns out to mind. The plain `m32run --run` says how often it heard it
  ("launch notification posted 1 time(s), with 0 guest call(s) under way").
- `IOS32_PROXY_ANSWER=0` answers null to `CFNetworkCopySystemProxySettings`
  and `CFNetworkCopyProxiesForURL`, as both were answered. By default the
  first is a dictionary saying the HTTP, HTTPS and automatic proxies are off
  and the second a list of one entry of type `kCFProxyTypeNone`, which is
  what a device with no proxy configured answers; neither is asked of the
  host, whose settings are no guest's to read. A null list is not "no proxy"
  to its caller but a failed question, and an HTTP library that asks before
  each request then fails every one ("Unable to obtain information on proxy
  servers needed for request"). `CFNetworkCopyProxiesForAutoConfigurationScript`
  is null either way. `m32run --cfnet` prints all three.
- `IOS32_CFSOCKET_PLAIN=0` answers NULL to every `CFSocketCreate`, as all
  were answered. By default one that asks for no callbacks
  (`kCFSocketNoCallBack`) is made: its descriptor is opened by the libc
  bridge's `socket()`, so `send`, `recv`, `setsockopt`, `select` and `close`
  know it as they know one the guest opened, and `CFSocketInvalidate` closes
  it through the libc bridge's `close()`. A guest that connects such a socket
  with `CFSocketConnectToAddress` and then talks through
  `CFSocketGetNative`'s descriptor took the NULL for a server it could not
  reach. One that asks to be called back is NULL either way, and so are
  `CFSocketCreateWithNative` and the two that take a signature.
  `m32run --cfsocket` makes one and talks to a listener on 127.0.0.1.
- `IOS32_THREAD_STATE_UNIFIED=0` answers `thread_get_state` with the
  seventeen words of the registers from the front of the buffer and a count
  of seventeen whatever the caller had room for, as every question was
  answered, and reads `thread_set_state` the same way. By default a question
  with flavour 1 and a count of seventy (`ARM_UNIFIED_THREAD_STATE_COUNT`) is
  answered in the unified form, as the kernels of iOS 8 and later answer it:
  a header of `ARM_THREAD_STATE32` (9) and 17, the registers eight bytes in,
  the rest zero and a count of seventy; any other count, and flavour 9, are
  answered as before. A collector built against that form asks with seventy
  wherever CoreFoundation says iOS 8 or later -- which the host's always
  does -- and aborts on a header that is not 9 ("unified_state flavor should
  be ARM_THREAD_STATE32"). `m32run --threadstate` asks about a parked thread
  each way.
- `IOS32_STOP_WHILE_ASKED=0` times a `thread_suspend` from the stop, as it
  was timed: a context that has been stopped for five seconds lets itself
  go, whoever asked and whatever they are doing. By default the five
  seconds run only while the context that asked is not there to lift the
  stop -- it has ended, it has left the call it asked in, or it is itself
  waiting for a lock, a condition or a semaphore -- so a collector that is
  still marking keeps its threads stopped, and a stop whose asker aborted is
  let go as before. The main context's park gives up after a minute either
  way, since the launcher is behind it. The log line says which it was
  ("...let itself go; N stop(s) were still outstanding, and the context that
  asked was not there to lift them"). `IOS32_LONGEST_STOP=<seconds>` is the
  five seconds, for `m32run --stopbound`, which has one thread stop another
  and run on for three bounds and one stop another and end.
- `IOS32_CLASS_ISA_DIRECT=0` reads the first word of a class through the
  kernel (`vm_read_overwrite`), as every receiver outside the guest's window
  was read. By default a receiver that is in the set of classes the runtime
  has registered (`isRegisteredClass`'s) is read with a plain load: a class
  there is the runtime's own record, and the guest's
  `objc_disposeClassPair` keeps it. That is the receiver of every class
  method and every `+alloc`; an instance on the host's heap is read through
  the kernel either way. `m32run --sendwalks` counts the reads for a
  thousand sends to a guest's class and to a framework's.
- `IOS32_TYPED_FLOAT_SENDS=0` sends every message with a float, a double or
  a struct in its signature through NSInvocation, as all of them were sent.
  By default a send whose arguments and return are all objects, classes,
  selectors, integers, floats, doubles, structs of CGFloats (a point, a
  size, a rectangle, edge insets, an affine transform, a `CATransform3D`) or
  an `NSRange` goes down the libffi path a send without a float takes, which
  widens and narrows the same things and costs about half a microsecond
  less; the answer is kept for each Method. A pointer, a C string, a block,
  a union, an array, a long double, a struct of anything else, an `init...`,
  a perform, `+[NSThread sleepForTimeInterval:]`, a method the guest wrote
  and a selector a later arm of the send tests for stay NSInvocation's. The
  values are the same both ways but for three the libffi path always gave a
  send without a float: a negative `char` or `short` argument arrives
  extended to the register, a `char` comes back sign-extended, and an
  `NSUInteger` answer of `NSNotFound` comes back as the guest's own
  `NSNotFound` (0x7fffffff) and not as -1. An object argument is treated as
  that path treats one: a word that cannot be an object is handed over as
  nil to a receiver that is not a collection. Such a send is named by
  `IOS32_FFIWATCH` and no longer by `IOS32_INVWATCH`, and setting
  `IOS32_INVWATCH` or `IOS32_NOPLAINSTRUCT` turns this off as the switch
  does. `m32run --typedfloat` prints the bits each shape delivers and
  returns, the same text both ways, and counts the NSInvocations.
- `IOS32_WIDTHS_BY_SELECTOR=1` reads every `d`, `q`, `^d` and struct of a
  send by the five lists of selectors in `core/include/ios32/double_selectors.h`
  alone, as before the table by class: a selector on a list has every `d`
  (or every `q`) of every class's method read as the eight-byte one. A guest
  method's trampoline is read as before too: by the lists and, where the guest
  spelled the method, by one answer of its own encoding for all its `d`s and
  one for all its `q`s. By default a framework method is read by
  `core/include/ios32/guest_widths.h`, the guest's own encoding of it by the
  class that declares it, position by position, and a guest method's
  trampoline by the guest's own encoding of it, position by position; the
  lists answer only a selector the table does not have (docs/bridge.md, "The
  guest's widths").
  For one release, to tell whether something a guest does differently comes
  from the table. `m32run --guestwidths FILE` sends each method a file of the
  table's rows names to a recording stand-in and says, for each, whether
  what arrived, what was written back and what came back are the guest's
  widths (tests/checks/guest_widths.py writes the file).
- `IOS32_HOST_TYPES=1` tells a guest that asks for a method's types this
  side's (`v24@0:8d16`), and leaves an exchanged method under the types it was
  declared with, as before. By default it is told the guest's (`v12@0:4f8`), and
  each body of an exchange is called by the types it was written for
  (docs/bridge.md, "The types a guest asks for"). For one release, to tell
  whether something an app that swizzles does differently comes from there.
- `IOS32_SCREEN=320x480` shows the guest the screen geometry it was written
  for, and scales its view up to fill the display. An app that predates every
  screen larger than 320x480 points hit-tests in view points, so on a modern
  device its buttons are otherwise hundreds of points from where it thinks.
  Without it the launcher decides from the bundle: 320x480, or 320x568 for an
  app that ships a -568h launch image, or 768x1024 for a guest that runs as an
  iPad (an iPad-only app anywhere, or on an iPad a universal one, whose
  UIDeviceFamily names both, as iOS ran it; a phone app on an iPad stays a
  phone app, and the launch log says which: "the guest is told it is on") --
  upright, because that is what `[[UIScreen mainScreen] bounds]` answered
  before iOS 8, except for an app whose Info.plist names only landscape
  orientations and that does not turn its own view, which is told the
  landscape rectangle UIKit's rotation once gave it. `IOS32_TURN=1/0` forces
  the quarter turn that puts a landscape guest's picture the right way up,
  which is the other half of the same question. See `guestScreen` in
  `core/host/guest_runtime.mm`.
- Which way a landscape picture is turned has no switch, and two lines say
  it. The launch image behind the launch card is turned for the landscape
  the app's Info.plist starts it in: "launch image Default-568h@2x.png
  {320, 568}, turned clockwise as drawn for orientation 4, drawn into ..."
  -- 4, LandscapeLeft, is turned clockwise and 3, LandscapeRight,
  anticlockwise; no "turned" is a landscape-shaped file or a portrait app.
  A guest's window that is turned goes the way of the landscape the guest is
  told, or of the one the host is turned for where it is told a portrait,
  and each placement says the transform it gave: "fitted a guest window into
  ... (turn a b c d, ...)", where b positive is a quarter clockwise (+π/2).
  A guest that sets the bar says so on "the guest says it is drawing for
  orientation N", or "does not allow" or "never turns to" where the host
  is not turned by it. `m32run --orientation-number NAME...` says which
  UIInterfaceOrientation number the core reads a plist's orientation name
  as. See docs/uikit.md, "A landscape picture is turned for the landscape it
  was drawn for".
- `IOS32_NO_RECOMPILER=lo:hi` forces a range back onto the interpreter even though
  translated code exists for it. The interpreter is the reference, so the
  smallest range that makes a difference disappear contains the bug — fourteen
  runs to go from the whole image to one function. The launcher links no
  translations and interprets everything, so this matters only to a host built
  with them again; see [recompiler.md](recompiler.md).
- Metal is the default renderer, and Settings has the system's OpenGL ES as
  the other choice. `IOS32_METAL_TRACE=n` dumps the first `n` draws down to
  the transformed position of the first vertex, and
  `IOS32_METAL_OFF=cull,depth,wind` drops one piece of pipeline state at a
  time. A black frame has several independent causes that look identical from
  outside, and turning them off one at a time is what tells them apart — it
  took one run to establish that everything a guest drew was being culled.

## The system information readout

Settings have a switch under Display, Show system information, that needs no
cable and no environment: it puts three numbers over a running app, on one
line at the top left of an upright screen (`FPS: 60 CPU: 50% GPU: 50%`) and
on three lines at the bottom right of a turned one -- two, with no GPU line,
where the app is drawn by the system's OpenGL ES. Each field of the line has
a width of its own, wide enough for `FPS: 120`, `CPU: 600%` and `GPU: 100%`,
with the name at its leading end and the number at its trailing one, so no
digit moves anything and the line ends where its pill does (`GPU: 3%` written
from the leading edge left a blank that read as a space at the end); the three
turned lines are written from the leading edge. They are sampled twice a
second, each over the same window, by `SystemInfoReadout` in
`ios32/GuestChrome.swift`; the words and the arithmetic are
`ios32/SystemInfo.swift`.

- **FPS** is the pictures the guest finished in a second: the runtime's count
  of `-presentRenderbuffer:`, which both renderers answer. `FPS: --` for a
  guest that has presented none at all, one whose drawing is all UIKit.
- **CPU** is the processor time the Purple Emulator process used over the
  time that went by, with one core as 100%, as Xcode's gauge has it: several
  busy threads pass 100 (`CPU: 180%`). It is `getrusage(RUSAGE_SELF)`, user
  and system, which counts the threads that have ended with the ones that are
  alive; `task_info`'s basic answer is the ended ones alone. It is the whole
  process -- the interpreter or the JIT, the bridge, the renderer's encoding,
  the launcher's own overlay -- and not the guest alone.
  It is time and not work: light work that the system runs on the efficiency
  cores or at a low clock reads higher for the same work. Two engines are
  compared by the log's census line and not by this number
  ([Time is not work](#time-is-not-work)).
- **GPU** is the share of the time that went by in which the GPU was
  executing a command buffer Purple Emulator committed. Metal says of each
  completed buffer when the GPU began it and when it finished
  (`GPUStartTime`, `GPUEndTime`); the Metal renderer hands every buffer's
  interval to `ios32/gpu_time.h`, which counts two buffers in flight at once
  once. It is the guest's drawing and nothing else: what the system's
  compositor spends putting the frame on the glass is another process's, and
  the counters that would say it are IOKit's, which an app does not ask.
  Under the system's OpenGL ES (the How apps draw setting) the drawing is not in
  command buffers of ours, and the readout has no GPU line: `FPS: 60 CPU:
  50%`, a pill two fields long upright and two lines turned
  (`SystemInfoSample.gpuShown`, from `Ios32Runtime.gpuTimeIsMeasured`, which
  the placement sizes the pill by as well). Under Metal a GPU with no number
  yet is `GPU: --`.

Nothing is measured while the switch is off or no app is running: the timer
is not running, and a commit of a command buffer pays one relaxed load to
find that nobody is asking and makes no completion handler. On, a committed
buffer costs one block and, when it has completed, two reads of its
properties and an uncontended lock; `build/gpu_time_check cost` says what the
adding costs on this machine. `build/gpu_time_check` and
`build/system_info_check` are the two halves run without a phone; the suite
holds both.

A frame rate alone does not say why it is what it is. Read with the other
two: a processor near a whole number of hundreds with the GPU low is the
guest's own code -- one thread of it, or two -- and a GPU near 100 is the
drawing. Neither high and the rate still low is a guest that is waiting, for
a lock, a timer or a server, and no rate of anything says which.

### Which host thread spent it

The readout's CPU is one number for the process. Which thread spent it is in
the log, every ten seconds of a session, beside the progress line:

    ios32: cpu: 58.2% of a core over the last 10.0 s (user 51.0, system 7.2); by thread: main 21.4, guest thread 2 (0x...) 14.0, com.apple.audio.IOThread.client 9.8, guest thread 5 (0x...) 6.1, ... (the 8 busiest of 41 threads; the rest 2.3)

It is the same arithmetic as the readout's -- processor time over the time
that went by, one core as 100 -- asked of each thread: `task_threads` for
the threads there are, `thread_info` for what each has spent
(`THREAD_BASIC_INFO`) and for the number that is the thread's for the life of
the system (`THREAD_IDENTIFIER_INFO`), by which one census is taken from the
next. The eight busiest are named, down to a twentieth of a per cent, and the
rest are one number.

- `main` is the main thread: the main context's guest code, the bridge under
  it, UIKit, and a guest thread the pump runs in bites, which has no host
  thread of its own.
- `guest thread N (0xSTART)` is a guest thread on a host thread of its own:
  the slot the log's `ios32: guest thread N: start 0xSTART ...` gave it and
  its start routine, an address of the guest's to look up in its binary. Its
  time is the interpreter's or the JIT's for that thread and the bridge calls
  it makes.
- `a callback's context N (NAME)` and `a thread body's context N (NAME)` are
  a framework's thread running the guest in a context lent to it, with the
  host's name for that thread.
- Anything else is the host's: the name its pthread was given
  (`com.apple.audio.IOThread.client`, `ios32.stall`, which is the thread
  that takes the census) or the label of the dispatch queue it is draining
  (`com.apple.root.default-qos`, `ios32.capture`), and `thread N`, the
  system's number for it, where it has neither.

Read beside the readout, the total is the same quantity and reads **under the
readout's** by what the threads that ended inside the ten seconds had spent:
a thread new since the last census counts from nothing and one that has gone
is not owed, while `getrusage` counts the ended with the living. A guest that
makes a thread for every block of a queue can leave a visible gap; the guest
thread lines the log has for them say so. The split is what the line is for.
A game whose JIT runs nine tenths of its instructions inside blocks and still
reads sixty per cent of a core is spending it somewhere this line names: on
`main` (the bridge and UIKit, since the guest's instructions got cheaper), on
the audio thread, or on a queue of the renderer's -- and each of those wants
different work.

A census is a few hundred system calls -- two a thread and one for the list,
and two for the process, below -- taken on the stall watch's thread, with no
lock of the bridge's. `m32run --cpucensus <addr>` takes it by hand over
threads whose spending is known (`<addr>` is run as a guest thread's start
routine with an argument of nought, and is to go round for as long as the
probe lasts), and first over the process asleep, and says what one costs: 18
microseconds for the probe's four threads on the Mac it was written on.

### Time is not work

**CPU % is time, not work.** A thread's share is the time it was on a core,
whichever core and at whatever clock. The system puts a light thread on the
efficiency cores and lowers the clock of a cluster that is not pressed, and
the same instructions then take more time: a process can read 58% of a core
where it read 44% and have done no more, or have done less. So two runs are
not compared by the share, and the line ends with what the process did over
the same window:

    ios32: cpu: 57.0% of a core over the last 10.0 s (user 50.1, system 6.9); by thread: ... (the 8 busiest of 41 threads; the rest 2.3); the process: 1512.4 M instructions and 688.9 M cycles a second, 2.20 instructions a cycle, 1.21 GHz over its CPU time, 31.5% of that time on the performance cores, 402.7 mW

(The numbers of that line are made up to show its shape. No phone's line has
been read yet.)

- `M instructions ... a second`: host instructions retired, in millions, user
  and kernel. This is the work. The guest's own count is on the progress
  line; this one is what the host ran to do it -- the interpreter or the
  JIT's blocks, the bridge, the frameworks under it.
- `M cycles a second`: processor cycles spent, on whichever cores. Cycles
  are what time is made of before the clock is chosen: a cycle on an
  efficiency core and one on a performance core count the same here and do
  different amounts.
- `instructions a cycle`: the first over the second. It falls when the code
  misses its caches or its branches, and it is lower on an efficiency core
  for the same code (on the Mac this was written on, one loop read 3.6 on a
  performance core and 1.0 on an efficiency core).
- `GHz over its CPU time`: cycles over the seconds the process was on a core
  -- the clock it ran at, averaged over that time. A lower clock is the
  whole of why the same cycles read as a larger share: at 1.2 GHz a piece of
  work is three times the per cent it is at 3.6.
- `% of that time on the performance cores`: the part of its CPU time that
  was on a performance core; the rest was on efficiency cores.
- `mW`: the energy the system billed the process for the processor over the
  window, as power. It is the processor's alone: the GPU, the screen and the
  radios are not in it.

What to compare between a session with the JIT and one interpreted, for the
same scene with the guest doing the same work (the progress line's guest
instructions, messages and GL calls a second): **the instructions retired,
cycles and energy for the same scene**. If the JIT's process retires fewer
instructions and spends fewer cycles and still reads a larger share, the
share is the clock and the cores -- read `GHz` and the performance share,
which will be lower -- and the JIT did make the work smaller. If it retires
more or spends more cycles, the work is larger, and the threads named before
say where. Energy is the last word on what it costs the phone, and is the
one to trust when cycles moved between the two kinds of core.

Where they come from, both asked of the process itself and both in the
public headers:

- `task_inspect(mach_task_self(), TASK_INSPECT_BASIC_COUNTS, ...)`
  (`mach/task.h`, `mach/task_inspect.h`): `instructions` and `cycles`.
- `task_info(mach_task_self(), TASK_POWER_INFO_V2, ...)`
  (`mach/task_info.h`): `cpu_energy.total_user` and `total_system`, the
  process's CPU time in `mach_absolute_time`'s units; `task_ptime`, the part
  of it on the performance cores, in the same units; `task_energy`, which the
  structure has for arm alone, in nanojoules.

The header does not say the units. They were read off a Mac (an M3) against
`proc_pid_rusage`'s `RUSAGE_INFO_V6`, whose fields are named for theirs and
which macOS has and iOS's SDK does not: over the same second `task_energy`
was `ri_energy_nj` to the digit, `task_ptime` was `ri_user_ptime` and
`ri_system_ptime` together, the two counts were `ri_instructions` and
`ri_cycles`; and one thread going round for a second read 24,000,000 of
`total_user`, the second in units of 125/3 ns, with `task_ptime` 98% of that
at the highest quality of service and nought at the lowest. Its energy read
2.4 to 3.7 W on a performance core and 64 mW on an efficiency core. The
same structure's `gpu_energy.task_gpu_utilisation` stayed nought through a
second of Metal work and is not said; `task_pset_switches` counts a thread
moving between the two kinds of core and is not said either.

They are the process's and not a thread's because no public call gives a
thread's: `thread_info` has no flavour with instructions or cycles in it
(`mach/thread_info.h`: times, and nothing else that counts), and
`thread_selfcounts`, which a thread could only ask of itself, is a system
call's number in the SDK with no declaration. So the split by thread is of
time and the totals are of work, and a thread is judged by both: a thread
whose share rose while the process's cycles did not was moved or slowed, not
loaded.

Each part is said only if its call answered. A call that is refused is said
once (`ios32: cpu: task_inspect(TASK_INSPECT_BASIC_COUNTS) answered N (...)`)
and not made again, and the line goes on without its parts; `mW` is left out
where the system counts no energy. The clock needs both calls. The two calls
cost under a microsecond together (0.4 and 0.5 on the Mac above).

## Others named in these notes

- `IOS32_AUDIODUMP=1` writes what the guest's audio produced to files in the
  launcher's Documents directory. See [audio.md](audio.md).
- `IOS32_FPWATCH=1` names the pc of the first float that leaves any sane
  audio range (a session set to the JIT runs interpreted while it is set,
  and says so when it ends: the report is made where the interpreter makes
  a single), and `IOS32_ADXPROBE=1` dumps the frames CRI's ADX decoder is
  handed, at its entry. Both are in
  [The beeping was one ignored subscript](audio.md#the-beeping-was-one-ignored-subscript).
  The lines are `ios32: fpwatch birth N at PC op=N a=A b=B acc=ACC -> R` for
  a scalar instruction on singles and `ios32: fpwatch neon-birth N at PC op=N
  lane=0 x=X y=Y -> R` for a NEON one, the first forty of each: a result past
  1e9 in size from two operands that were not, with the opcode's number as
  `ir_opcodes.def` counts it and `acc` nought for a form that does not
  accumulate. The interpreter's loop makes the report itself and runs every
  instruction as it does without the variable; `m32run --fpwatch-births` is
  the arm the suite reads.
- `IOS32_FP_MODE=0` is the floating point as it was before 2026-12-16:
  FPSCR's rounding mode, flush to zero and default NaN are no part of the
  host's FPCR while the guest runs, every thread starts at FPSCR 0 and not
  at the 0x03000000 an iPhone starts one with, NEON's float arithmetic runs
  under the host's FPCR whatever FPSCR says, VMRS reads no cumulative flag
  and VMSR writes none, and a block of the JIT's asks nothing of the mode.
  Read once a process. Without it, the guest's mode is the host's FPCR's
  from a run's first instruction that answers under it to the run's end --
  a run that is integers alone writes FPCR at neither end -- and the host's
  own wherever the
  host's code runs (docs/architecture.md, "FPSCR's mode"); a difference that
  goes away with the variable set is one of denormals flushed, the default
  NaN or a rounding mode. `m32run IMAGE --fpcr-boundary` asks FPCR on both
  sides of each place control crosses, and `--fp-mutate exit|pad|bracket|
  question|start|svc|vmsr|inherit|live|enter` has the mode make one mistake
  there for a check to see. A guest float answered under the host's FPCR in
  the middle of a run -- a denormal kept, a NaN's payload -- is something
  that answers under FPCR and does not put the pending mode in first
  (`fp_mode::live`): `IOS32_ENGINE=interpreter` says whether it is a block's
  question or a record's.
- `IOS32_CFWATCH=1` logs every `CFRelease` the guest's ledger did not count:
  `ios32: cfwatch CFRelease of <object> (<class>, count N) the ledger did not
  count, from <guest caller>: let through`, or `declined` where the object is
  of a kind the ledger is whole for, or `a literal's, kept`. A release that is
  let through takes a reference from whoever else holds the object, and what
  that costs shows only at the session's end. The line is written in the
  bridge's own `_CFRelease` arm
  (`core/src/bridge/objc_bridge/dispatch_cf_sockets_log.mm`), which is where
  every `CFRelease` is answered; `CFRetain` is answered in CoreGraphics'
  bridge and is not watched. `m32run --protos` under the switch is the arm
  the suite reads.
- `IOS32_NEON_GENERIC` and `IOS32_VFP_SLOW` are not read any more. They chose
  the slower of two routes through the C++ interpreter's floating point, for
  `m32run --neon-diff` and `--vfp-diff` to hold the two to each other, and
  went with those modes; `tests/neon_oracle.txt` and `tests/vfp_oracle.txt`
  are what each route answered. See [Floating point in the
  interpreter](architecture.md#floating-point-in-the-interpreter).
- The compute-only parts of the core are Rust, and nothing chooses another
  implementation of one at run time: `IOS32_RUST_CORE`, which did while each
  part's C++ stood beside it, went with the C++, and a process ignores it. A
  fault suspected of being the Rust's is put to the C++ at the tag
  `cxx-last`, built in a worktree of its own (see [The Rust
  core](architecture.md#the-rust-core), "One side"). The interpreter has one
  implementation a guest runs: every instruction is the Rust's, in its own
  loop or, under a debug facility (a watch, a trace, a profile), a step at a
  time from the C++ loop the facilities have, and the host answers three
  records, the stops (SVC, BKPT, UDF). No variable hands it anything else,
  and there is no C++ interpreter: `execute()` is deleted. What it answered
  is on record, and `python3 tools/frozen.py hold interpreter` holds the Rust to
  it (`tests/frozen/interpreter.txt`); `m32run --interpreter-diff` is the mode -- `gen N
  SEED RECORD`, `corpus IMAGE RECORD`, `lockstep IMAGE RECORD` hold a run,
  `list NAME` after the same arguments prints a line's runs, and `record HEX
  PC` runs one record and says what it left (add `--instrumented` for the
  facilities' loop, `--watched` for what a memory watch is told and
  `--null-page` for the null page's switch on, as every process has it; the
  records were made with it off, and the mode runs so unless asked). A fault
  suspected of being the Rust interpreter's and of an input no record has is
  put to `execute()` in the last tree that has it: the parent of the commit
  that deleted `core/src/interp/execute.cpp` (`git log --diff-filter=D -1 --
  core/src/interp/execute.cpp`), where `--interpreter-diff` compares the two
  after every instruction.
  `m32run --rust` prints
  the version of the library's ABI beside its headers'.
  `m32run --glsl-say --lines DIR` says in a line a pair what the GLSL
  translator makes of the pairs a session kept. `m32run --macho-frozen
  FILE tests/frozen/macho.txt` says in a line what the Mach-O reader makes of
  a binary, and `m32run --image-open IMAGE...` what opening an image says: the
  first thing to run on a file that is suspected of being misread. See [The
  Rust core](architecture.md#the-rust-core).
- `IOS32_IDLE_PUMP=0` leaves out the idle pump, the run loop observer that runs
  the guest's queued work and the audio queues' finished buffers whenever the
  main run loop is about to sleep. Any other value leaves it in; the number
  was once the size of a bite of the cooperative scheduler. See [Compiled
  threads](recompiler.md#compiled-threads-fuel-unwinding-and-the-idle-pump).
- `IOS32_PC_PROFILE=path` writes execution counts per IR record, which
  `tools/pc_profile.py` turns back into guest addresses.
- A guest call that runs two hundred million instructions without returning
  arms a profile of itself and says where they go, in the log, every four
  hundred million after that: `ios32: hot: ... the busiest records are ...`.
  `IOS32_HOTARM=<instructions>` lowers the trigger. The count is taken in
  the loop the debug facilities have, which costs from half again to twice
  what the plain loop does an instruction (1.6 to 2.2 times its host
  instructions, by `--bench-mix` and by a function of scalar doubles) and
  about thirteen times what the JIT's blocks do, so only a window of each
  period is counted, the first two hundred and fifty-sixth, and the thread
  runs the plain loop or the JIT for the rest; each report says so (`counted over the first N of its last M instructions`), and
  its shares are shares of that window. `IOS32_HOTWINDOW=<n>` makes the window
  one n-th of the period, and `=1` counts the whole of it, as it was before
  the window: the call is then that much slower for as long as it lasts. Only
  the thread that armed the count reports it. `m32run --hotwindow <addr>`
  drives it.
- A frame that takes a quarter of a second or more is profiled the same way,
  no more often than every ten seconds (`IOS32_FRAMEPROF_MS=<ms>` lowers the
  quarter of a second, to see an ordinary frame; `IOS32_HOTTOP=<n>` lists the
  n busiest functions instead of eight, at most 64): armed at one present and reported at
  the next (`ios32: hot: the frame below is the one on sp ...`, then the
  busiest functions and records). Its first million instructions are all
  counted, and after them four thousand in every million, each count of which
  stands for 256; the report says so where a frame was that long (`counted by
  one in 256 after its first 1048576 instructions`), and its numbers are of
  the whole frame. Every instruction of it was counted once: a game that
  unpacks its pictures between two presents ran a frame of 920 million
  instructions in 0.8 seconds and the next, which was profiled, in 11.
  `IOS32_HOTWINDOW=1` counts all of it, as it does of a long call.
  The next present ends it whether that frame was slow or fast: it was ended
  only past the return that skips a fast frame's line, so it stayed armed
  until the next slow frame or the three hundredth -- up to ten seconds --
  and under the JIT what is counted is interpreted, not run in blocks.
  A frame's profile and a call's own are each the thread's that armed it, and
  count into an array each: the frame's counts every call on the main thread
  between the two presents and no other thread, a call's own counts its
  windows on its thread across a frame's with its window where it was, and
  after a frame's report no thread counts for it -- every slice is the plain
  loop's or the JIT's again. Only `IOS32_PC_PROFILE` counts every thread. A
  line that says otherwise is the JIT's at the end of a session: `N slices
  were interpreted because a debug facility was armed` should be a frame's
  worth every ten seconds of slow frames and a small part of a long call, not
  a number that climbs with the session. `m32run --hotthreads <addr>` drives
  the two across two host threads, armed and reported in each order, and
  says what each thread counted at each step (`<addr>` is a function of two
  arguments, a scratch address and a count of turns).
- `IOS32_STRICTCODE=1` stops at a record only the linear sweep vouched for
  (`unverified code`), where a run otherwise verifies it on its way past and
  names it once (`ios32: unverified code run at PC (OP, lr LR)`): for a guest
  that has gone quietly wrong, it turns every hole in the walk back into a
  stop with an address on it. Every way a record is run asks: an arrival,
  the loop falling into one, the JIT's loop, which hands such a record to
  the interpreter and compiles nothing from it, and
  `Interpreter::stepOne`, which compiled C falls back on (`m32run IMAGE
  --step-unverified` steps the first such record of an image and says what
  became of it).
- `m32run IMAGE --mix FILE` hands m32run the image's own functions that the
  arms of the mix run: `--bench-mix`, `--slices`, `--parallel`, `--bridge`,
  `--gen`, and m32run-jit's `--jit-diff`, `--jit-slices`, `--jit-threads`,
  `--jit-sessions` and `--jit-standins`. They are an app's, read off its
  profile (`IOS32_PC_PROFILE`, `--pc-profile`), so m32run writes none down,
  and an arm asked without what it runs says so and answers 2: `m32run:
  --bench-mix needs the functions of a mix, or one ADDR[:CALLS] after it:
  --mix FILE ...`. A line of the file is `ADDRESS CALLS [PART...] [-- WHY]`,
  `#` to the end of a line a comment: the address with the Thumb bit, how
  many calls give the function its share of the run, and what part it plays
  where a probe runs one -- `trap-dense` (calls into the bridge every few
  dozen instructions: `--parallel`'s trap-dense load, `--bridge`'s polling
  callback), `compute-only` (runs long, calls nothing and compiles whole:
  `--parallel`'s compute-only load, `--bridge`'s computing callback, the
  function `--jit-sessions` and `--jit-standins` hold their JITs to) or
  `paeth` (PNG's Paeth predictor, `--gen`'s guest callee). `-- WHY` says the
  function is one two runs of one engine differ on with its imports served,
  and why: `--jit-slices` does not run it that way and `--bench-jit` says so
  beside its differential. `--bench-mix ADDR[:CALLS]` runs one function and
  needs no file. The checks hand over the private overlay's
  (`tests/harness.py`, `mix_args`).
- `m32run-jit IMAGE [--lib IMAGE] --classes 0 --mix FILE --jit-slices N SEED
  [mix|all|ADDR]` runs each function of the profile (the mix), of the image's
  table and of every library's by the interpreter and by the JIT in slices of
  1 to N instructions, and compares what every slice left: the first thing to
  run after a change to the emitter, the JIT's loop or the interpreter's.
  `mix` is the mix's functions alone and takes a second; a line `0xADDR JIT
  differs in slice K, M instructions in` is followed by what the two left
  there. `--mutate KIND` in front has the JIT commit one mistake
  (`m32run-jit --jit-diff mutations`), to see that the comparison notices.
  Under each count of functions is what the JITs of those that agree did
  with blocks that go round inside themselves: `of the E blocks the JIT
  entered in those, T were a turn taken inside one of the R it made that
  branch to their own start; C times such a block left with less of the
  slice left than a turn`. `C` is the slices that ended inside a loop of
  one block, which is where a turn that asked the wrong thing of what is
  left of a slice would show; with N of 7 it is half a million over the
  staged image, and with N of 1 no turn is taken at all. And under that,
  what they did with links: `and K were entered from another block by one
  of the L links it made, U of which it undid`. With N of 7 a slice ends
  inside a chain of linked blocks all the time, which is where a block's
  way in by a link asking the wrong thing of what is left would show
  (`--mutate link-left`); with N of 1 no link is made, a slice being over
  before the loop comes from a block's way out to the next block.
  A function that ends in a fault is compared there as anywhere, with the
  address of the fault. It is `build/m32run-jit`'s, which is the binary that
  has a JIT; [architecture.md](architecture.md), "The JIT under the
  interpreter's run".
- `m32run-jit IMAGE [--lib IMAGE] --classes 0 --mix FILE --jit-threads THREADS N SEED
  [mix|all|COUNT]` runs one JIT, a session's, from THREADS host threads: each
  takes every function (the profile's and COUNT of the image's table; with
  `all` the whole table and every library's) by the interpreter and by the
  JIT in slices of 1 to N instructions, in 64 KB of its own, with everything
  else the guest could write made read-only -- first a thread's worth after
  another, then all at once. The thing to run after a change to what threads
  share of the JIT: the table (`blocks.rs`, `shelf.rs`), the lock, the code
  buffer, the fault's landing. It answers 1 where a slice differs, or where
  the JIT the threads shared at once did not compile and run to the count
  what the one they took in turn did (`what the JIT compiled and ran at once
  is NOT what it did in turn`: a block made twice, an entry lost, a link
  made or not made). One difference is the clock's and is said, not held
  against it: `...exactly what it did in turn, but for N block(s) a thread
  did not enter where another thread's record had taken its slot of the
  cache in front of the blocks`. The loop looks a record up in that cache,
  on a miss has the block made or found under the JIT's lock, and reads the
  slot again; with two records of one slot asked for by two threads at once
  the slot is the other's by then, now and then, and the loop walks one
  instruction as at a record nobody had verified (`...U of the instructions
  interpreted were at a record nobody had verified`: none in turn, where
  every record the work reaches is verified first). Every slice agrees; it
  showed with eight threads and slices of one instruction, one run in
  three, while the cache had 16,384 slots, and since it has a slot to a
  record it needs two records of two images that share one. Under each
  JIT is `...the cache in front of the blocks missed M times in S slots, R
  of them where something had been made of the record before`, the
  clock's like the rest of that line: what the session's line says (above).
  Under each JIT's blocks is `...and L links between
  them, U undone; K of the entries were from another block by a link`: `L`
  and `U` are the work's and are compared -- a way out is linked the first
  time the loop goes from it to a block, whichever thread that is -- and
  `K` is the clock's, a thread that came to a way out a moment before
  another linked it having gone through the loop, and is only said.
- `m32run-jit IMAGE --classes 0 --mix FILE --jit-sessions` makes and destroys JITs as
  sessions that end and begin in one process do, and says of each step
  whether it is as it should be: where a second JIT's blocks go while the
  first lives, that nothing is written over while any JIT holds the code
  buffer, that the buffer is begun again when none does, that the process
  keeps sixteen JITs and refuses a seventeenth, and which interpreters take
  a session's JIT, each held to what the mix's compute-only function left.
  The thing to run after a change to `JitCode`, to
  `addJit` or to what `ios32::Jit`'s constructors and destructor do.
- `m32run-jit IMAGE --classes 0 --mix FILE --jit-standins` runs interpreters with one,
  two and three stand-ins -- the staged image's own, one put at another
  function of the image, one at a function written above the image -- by
  the interpreter and by a JIT, and says of each whether it is as it should
  be: every call of a stand-in's function and a branch to one that is no
  call answered by the stand-in, a function between two stand-ins run as
  with one, a function fallen into run by its own body, and blocks compiled
  and run. The thing to run after a change to what the Rust loop is told of
  the stand-ins (`Interpreter::settleStandins`, `at_standin`) or to which
  slices `Interpreter::runRust` hands the JIT. A line that says `in 0 blocks
  of 0 records` is a slice the JIT was not handed. The last of each is a
  function called five times from a loop: with no stand-in at it the two
  ways out that call it are linked to its block (`which made 4 links
  there`), and with one they never are (`2`, the loop's own): a link goes
  round an arrival, and an arrival at a stand-in is the host's. `--mutate
  link-standin` in front has the JIT link it all the same, and the calls
  after the first two are then not answered. Last, two interpreters of one
  JIT whose tables differ (`two interpreters of one JIT, the second with a
  stand-in at a block that goes round: ...`): a function that is a loop of
  one block, fallen into, takes four turns inside its block for the
  interpreter with no stand-in there; the second, which has one, is
  answered by it at the second turn (`the second then took 0`), and the
  first takes none inside after that. `--mutate turn-standin` has the
  second go round past its stand-in (`took 4, 1 calls answered by its
  stand-in by the interpreter and 0 by the JIT`). The same two then call a
  function five times through a register (`...with a stand-in at a
  function called 5 times through a register: ...`): the JIT's table of
  arrivals answers six of the first one's ten calls and returns, each to
  the block that left, and none of the second's, whose five calls are
  answered by its stand-in. `--mutate probe-standin` leaves the table's
  answers where they were, and the stand-in answers none of the five.
- `m32run-jit IMAGE --classes 0 --standin-loop [N]`
  (`core/host/m32run/probe_standinloop.cpp`) calls the cascade N times and
  the row resample N/10 times (200,000 by default) from a routine of the
  guest's, by the interpreter and by a JIT, and says for each how long it
  took, how many calls the stand-in answered and how many arrivals were
  asked of the C++ (`Ios32Tally::host_arrivals`). The loop answers both
  stand-ins itself, so the arrivals are one each, the routine's own first;
  a number near N says the loop stopped at the stand-in and the C++ ran it.
  The image has to carry both. `--haar-diff` and
  `--resample-diff` (m32run) hold the same stand-ins to the guest's own
  machine code, asking them through `ios32_standin_run`.
- `m32run-jit IMAGE --classes 0 --import-loop [N]`
  (`core/host/m32run/probe_importloop.cpp`) calls each of a list of imports
  N times (200,000 by default) from a routine of the guest's, through a
  register with its arguments loaded afresh each call, by the interpreter and
  by a JIT, and says for each how many calls stopped at the import, how many
  arrivals were asked of the C++ (`Ios32Tally::host_arrivals`) and how long a
  call took. The imports are asked of the loader by name
  (`Loader::trapForSymbol`), so the image need import none of them, and the
  first call of each stops, to be classified as dlsym's answer is. An import
  the loop answers itself (`ios32-interpreter`'s `imports.rs`) stops once in
  `kFastTrapRun` calls -- the bridge's turn, for its pump -- and asks the C++
  nothing else; one whose one body is the bridge's (`pthread_self`, the
  pthread key calls, `___error`; `ObjCBridge::answerInLoop`) stops as often
  and is an arrival asked of the C++ each call; and a number of stops near N
  is an import the bridge answers by the stop. `IOS32_ARITH_FAST=0` empties
  the loop's tables, the library's imports and the bridge's own bodies with
  the rest, so every call stops and the bridge answers it -- through the same
  Rust body, for one of the library's.
- `m32run IMAGE --classes 0 --import-cases FILE`
  (`core/host/m32run/probe_importcases.cpp`) runs every line of FILE --
  `rust/crates/ios32-interpreter/src/import_cases.txt`, what `LibcBridge::call`
  answered for the imports the loop now answers itself, before its arms were
  deleted, and the library's own answers for the twelve libm names that came
  from the generated bridges and for the device's edges of libm
  (`imports/libm.rs`) -- through the bridge's door, `LibcBridge::call` by name, which is
  `ios32_import_answer` into the same Rust, and says every line that answers
  otherwise: the registers out, whether it answered, and the FNV-1a of the
  scratch it ran over. `--import-cases write FILE` makes such a file from the
  cases the probe lists, as the record was made. The scratch is at
  0xb3000000 and must be mapped alone, which the probe checks.
- `m32run IMAGE --classes 0 --import-fault`
  (`core/host/m32run/probe_importfault.cpp`) calls each import of the
  library's that writes -- the strings, the patterns, `modf`, `div`,
  `gettimeofday`, the OSAtomics -- with its pointer into a page mapped read
  only (0xb3040000; its scratch is 0xb3020000): by the bridge's door, and from
  a routine of the guest's on the interpreter and, in m32run-jit, on a JIT,
  after a call into a page that takes the write, which the loop answers with
  no stop. Each line says what came of it; every one should be `a guest
  access faulted`, the loop's after one stop, and the last line says whether
  all were. A host that dies here is a body that wrote through the host's
  address and not a listed access.
- `m32run-jit IMAGE --classes 0 --jit-links` is the rest of what blocks that
  go to each other have to hold: a routine of blocks linked each way a
  branch can go, and one of a block that goes round inside itself, each to
  its end by the interpreter and by a JIT (`...the JIT leaves what the
  interpreter left`, and what it linked); then each of them on a thread of
  its own, in a slice with no end, while this thread arms a memory watch
  over the word the routine counts in -- the other thread is to come back
  to the loop, and the line `ios32: mw ... <- COUNT` on the standard error
  is the interpreter telling the watch of the next store, with a count
  past the one the probe says it read before it armed the watch; and the
  linked blocks once more, loading from the null page, while this thread
  throws the null page's switch -- the other thread is to come back and
  take the fault a device takes. A thread that `did NOT come back` stayed
  among its blocks: the links were not undone, or the turn was not
  (`--mutate link-kept` shows the first). A third routine is two blocks
  that go to each other by `bx`, with no link between them: what takes a
  thread from one to the other is what its way out finds in the JIT's
  table of arrivals (`1995 from another block's way out by a register,
  where 4 more found no block`), and it is run through the same -- the
  watch from another thread, and the null page's switch -- since whoever
  throws a switch has that table answer nothing (`--mutate probe-kept`
  leaves it, and the thread does not come back for either). The thing to
  run after a change
  to `Jit::link`, to what undoes links (`Jit::switched`, `watched`,
  `regard_null_page`), to `JitCode::patch` or to who calls
  `tellJitsOfSwitches`, to `Emitter::probe`, to `Jit::tabled` or `arrived`
  or to `arrivals.rs`; with `IOS32_JIT_CODE_MEMORY=two-views` it is the
  write through the second view that is tried, with `IOS32_JIT_LINKS=0`
  nothing is linked and everything else is as said, and with
  `IOS32_JIT_CODE_MEMORY_BYTES` one block short of what the first routine
  takes the way out to the block that did not fit stays a way out.
- `m32run-jit IMAGE --classes 0 [--mutate barrier-dropped] --jit-fences
  [TURNS [ROUNDS]]` is what a block makes of a guest's barriers. First the
  words: DMB, DSB and ISB in ARM and in Thumb, the three barriers ARMv6
  wrote to CP15, and CLREX, each lowered from its bytes between `ldr r0,
  [r1]` and `str r0, [r2]`, and the block the emitter makes of the four,
  printed as `--jit-diff words IMAGE PC` prints one -- a `dmb ish`
  (`d5033bbf`) between the load's word and the store's, and for CLREX a
  `strb wzr, [x0, #404]`, the reservation's byte of the state. Then the
  order: a writer (the count to the data, a barrier, the count to the flag)
  and a reader (the flag, a barrier, the data, a stale read counted where
  the data is less than the flag) on two host threads at once, in one JIT
  the two interpreters share, ROUNDS rounds of TURNS turns (1,000,000 and
  20 unless said), and by the interpreter a quarter as many rounds, each a
  tenth as long; and the reader alone, for what a turn costs. It answers 1 where a read was stale.
  With `--mutate barrier-dropped` the block makes no word of a barrier, as
  it did until 2026-12-13, and the host reorders what the guest ordered.
  The thing to run after a change to what a block makes of an instruction
  that orders memory, or to how a session's threads share its JIT.
- `m32run-jit --interpreter-diff --blocks vfp tests/vfp_oracle.txt` runs
  the scalar floating point's oracle with each case's record as a block the
  JIT's emitter makes of it alone, and holds what the blocks left to the
  record's digests -- to what the interpreter answers, NaN for NaN: the
  thing to run after a change to a float form of the emitter or to
  `a64.rs`'s float encodings. Its last line says how many cases ran as a
  compiled block, how many were walked because the block was not entered
  (FPSCR's length or stride), and how many were the interpreter's because
  the emitter takes no form of the record, by opcode: a form that has
  stopped being compiled shows there and nowhere else, since a case stepped
  answers the record too. `list 'GROUP'` after `vfp` prints a group's cases
  as the plain mode does, and `--jit-mutate KIND` has the emitter commit one
  of `--jit-diff mutations`.
- `m32run-jit --interpreter-diff --blocks neon tests/neon_oracle.txt` is the
  same of NEON's oracle, lane by lane: the thing to run after a change to a
  NEON form of the emitter (`vector_arith` and the functions after it in
  `emit.rs`) or to `a64.rs`'s vector encodings. A record of an opcode the
  emitter takes that it refuses for its lanes -- a minimum of integer lanes
  -- is among the interpreter's in the last line, under its opcode, with the
  opcodes the emitter takes no form of at all; the 484 groups are the
  record's, whose 485th line is not made through blocks.
- `m32run --interpreter-diff integer tests/integer_oracle.txt` holds the
  interpreter to what it answered for the integer forms a block JIT makes by
  hand -- a shift by a register, the bit fields, LDRD and STRD, a call under a
  condition, the long multiplies, the shifter's carry of a shift or a logical
  operation with the flags, a sum of a rotated register, the table branches --
  over operands chosen for their edges; and
  `m32run-jit --interpreter-diff --blocks integer tests/integer_oracle.txt`
  holds the emitter's blocks to it, the thing to run after a change to one
  of those forms of the emitter. Unlike the vfp and neon records this one is
  the Rust interpreter's own answers, and `m32run --interpreter-diff integer
  record` prints it again: where a case is added, or where the interpreter
  itself is changed on purpose and its answer for these forms with it --
  never to make a failing `--blocks` pass.
- `m32run --interpreter-diff neon-edges tests/neon_edges_oracle.txt` holds
  the interpreter to what it answered, before unit 7j made them host
  instructions, at the edges of the permutes, the rounding halving add, the
  widening and narrowing forms, the rounding and saturating shifts, the
  widening multiplies and the structures of two: a rounding's half for each
  amount, a saturation's ends, the top lane, a transfer across a page. `m32run-jit
  --interpreter-diff --blocks neon-edges tests/neon_edges_oracle.txt` holds the
  emitter's blocks of those forms to it; `record` prints it again, as the
  integer one's does, only where its cases change.
- The oracles above run each record as a block of its own, so they say
  nothing of the float cache (unit 7m), which is what a record leaves for
  the next in a host register. What holds it is a run of several float
  records by the JIT beside the interpreter, d0-d31 compared
  (`cargo test -p ios32-jit what_the_float_cache_keeps`, which also shows its
  two mistakes, `float-behind` and `float-skipped`, giving other answers),
  `--jit-slices` and `--bench-jit` over an image's float code, and
  `m32run-jit --jit-diff words IMAGE PC`, the words of the block made at PC:
  a record that reads a float another record of the block wrote has no
  `ldr` of the state for it. Two signs of the cache in those words: `zip1
  vN.2s` where a double is put together of a single the block wrote and the
  other half from the state, and `mov vN.s[k], vM.s[0]` where a single is
  written into a double the block has in a register.
- `IOS32_SECTIONS=0` enters every import at the top of its bridge's chain --
  libSystem's, dispatch's own and OpenGL ES's -- as before there were entry
  tables: the arm to price them by, or to rule them out of a call answered
  wrongly. `m32run --gl-entries NAME...` says where each GL name enters
  `GlesBridge::call`: an arm's case, `prelude`, or 0 for the whole chain. See
  [bridge.md](bridge.md#finding-an-imports-arm).
- A guest's Mach thread calls answer with ports of their own only when its
  image carries a collector that stops threads by port (`stopsThreadsByPort`,
  read at the launch); every other guest is answered with one constant port.
  `IOS32_MACHTHREADS=0` or `1` says which for every guest, to compare a run
  with itself. `m32run --mach-ports ID...` says what the launch decides for
  each bundle identifier, with an image that carries no such collector and
  with one that does: the identifier decides nothing.
- `IOS32_GUESTPROTOCOLS=0` copies no guest's protocol lists onto its classes,
  so -conformsToProtocol: answers no for a protocol only the guest declares,
  as it did before the lists were copied; every guest is told them otherwise
  (`ObjCBridge::guestProtocolsWanted`).
- `m32run IMAGE --classes 0 --bench-callback FN[:N[:STANDIN]]` prices a
  call into the guest the way a framework makes one
  (`ObjCBridge::callGuest`): N calls of FN, the least of five rounds, beside
  what making and dropping the call's `Interpreter` costs, and what each
  call answered. With STANDIN, a function that begins by pushing, it says
  whether interpreters made over the session point at its images and
  stand-ins (`Interpreter::SessionCode`) and that one given a stand-in of its
  own takes a copy. See [architecture.md](architecture.md).
- `m32run IMAGE --classes 0 --sorts VIA:CMP2:CMP3:NEST:PLAIN` sorts arrays
  through every sort the bridge answers (qsort, qsort_r, qsort_b, heapsort,
  mergesort and their block forms, and bsearch), from guest code and with
  guest comparators that count their calls and write their arguments down,
  and says of each whether it left the array in order and a permutation,
  whether every argument was an element where it lies, how many comparisons
  1000 elements took by input, and what a comparator that stops part way
  does to the sort; `--bench-sorts VIA:CMP2` prices qsort and heapsort in ns
  a sort and a comparison. The functions are assembled by
  `check_the_sorts_compare_little_and_where_the_elements_lie`, and
  `core/host/m32run/probe_sorts.cpp` says what each one is.
- `m32run IMAGE --classes 0 --bench FN:N:A0,A1,...` calls a function with
  those arguments in r0 on (the scratch block's address in r0 where none are
  given), and so does `--bench-jit`: the functions a phone's game spends its
  NEON in take pointers to their buffers and a stride, and nought for each is a
  fault.
- `m32run-jit IMAGE --classes 0 --jit-faults` runs every form of guest
  access the JIT's emitter makes, a routine each, with its address unmapped,
  with the fault answered by a handler, and with nothing faulting, by the
  interpreter and by the JIT, and compares what the two left: the thing to
  run after a change to what the emitter does around a load or a store, to
  the fault handler or to `ios32_jit_recover`. A line a form says where the
  fault was taken (`in a block`, or `the interpreter's record` for a form
  the emitter declines), and a form that differs is printed with what
  differed. After the forms come the faults that are not of a form: the
  null page's switch thrown under one JIT, a block that answers it was not
  entered, and `a fault in a later turn of a block that goes round` -- two
  routines whose last instruction branches to their first, each with its
  third turn's load over the edge, by which time the turns before have
  written registers that are in their homes and nowhere else (a line each,
  `round ...`, says how many turns were taken inside before the fault) --
  and a third of two blocks that go to each other, whose fault is in a
  block that was entered by a link (`2 block(s) entered by a link before
  it`).
  `--mutate KIND` in front has every JIT of the run commit one mistake;
  `turn-fault` and `turn-left` are the two this part shows, and
  `entry-flags` and `leave-order` -- the loop's entry with the host's flags
  as the loop left them, the registers stored after the way back pops --
  show in nearly every form.
  A fault in compiled code whose pc the JIT has no line for is
  said at run time, once a fault: `ios32: a fault in compiled code at PC is
  no guest access the JIT knows: the guest's registers are the host's`. The
  line of `a block not entered` is of no fault: a block of
  floating-point arithmetic run with FPSCR's length and stride nought, set
  and nought again, and how many instructions were walked for it each time.
- `ios32: JIT: not built: this build has no JIT in it (IOS32_JIT is 0), and
  asked the system nothing about one` is all a build without the JIT says
  of it, once a launch: such a build reads no flag and maps nothing to say
  so. `ios32: JIT on this device: ...` (or `simulator`, `macOS`) is a build
  with the JIT's, the state of
  the process's JIT, once a launch and again when it changes:
  `never: <why>`, `waiting for a debugger: <what for>`, `ready: <how the
  code buffer is backed>` or `failed: <the step>`; then `test block answered
  42` or `not run`; then every signal it was read from -- `built`, the
  `csflags` with `debugged`, `kill`, `task-allow` and `traced-now` (-1 where
  the kernel will not say), the `system`'s version, `26 or later`, the
  `monitor` (`security.codesigning.monitor`, or `not said` with the error),
  `IOS32_JIT_TXM`, and what was made of those, `prepared through the
  debugger 0|1`; and the older questions of anonymous memory and `MAP_JIT`.
  A build with the JIT says each step of making the state on a line of its
  own before it takes it (`ios32: JIT: waiting: ...`, `... the wait is
  over: ...`, `... making the code buffer: ...`, `... asking the debugger to
  prepare N bytes at ADDR (brk #0xf00d, x16 = 1)`, `... the debugger
  answered x0 = ... in S s; the process is charged N bytes more than
  before`, `... sending the debugger away (brk #0xf00d, x16 = 0)`, `...
  running the test block from it`), and its log is a file from before
  main, written to whatever debugger is attached (below): a log that ends
  on one of those lines says which step killed the process. `IOS32_JIT_TXM=1` (or `0`) says whether the code
  buffer is prepared through the debugger, over the test the process makes
  itself (a device on 26 or later); `IOS32_JIT_PREPARE_VIEWS=first` makes
  the buffer's second view before the debugger is asked and not after;
  `IOS32_JIT_CODE_MEMORY_BYTES` asks for a smaller buffer to be prepared. On
  a device these go in the environment of the scheme `ios32 JIT`, whose Run
  has "Debug executable" off and is to keep it off: Xcode's own debugger
  attached is a debugger attached, and it stops at the breakpoint and
  answers nothing. `build/jit_state_check SCENARIO`
  plays a phone for the same code on the Mac (`gate` lists what follows
  from each set of signals, and with no argument it lists its scenarios).
- `ios32: JIT: opening stikdebug://enable-jit?bundle-id=...&pid=...` (with
  `&script-name=universal.js` where the buffer is prepared through the
  debugger) is the button under the waiting line being pressed, in a build
  with the JIT, and `ios32: JIT: the system opened it` (or `did not open
  it`) is all the system says of the request: what StikDebug made of it is
  the lines of the wait that follow, or their absence. No button where one
  is expected is one of two answers, and the state's line says which: the
  state is not `waiting for a debugger` (or it is, and its words are that
  the buffer is being made), or StikDebug is not installed.
- A log written while a debugger is attached. `NSLog` writes to stderr,
  which is how `Documents/ios32.log` is the log, only while no debugger is
  attached; with one attached the line goes to the system's log alone,
  unless the environment has that log copied to stderr
  (`OS_ACTIVITY_DT_MODE`, which Xcode sets for what it launches, or
  `CFLOG_FORCE_STDERR`). A build with the JIT is attached to by a debugger
  that sets neither, so it has an `NSLog` of its own
  (`core/host/log_under_debugger.h`) that writes such a line
  to the file itself, and its log is the file from before main: a run
  launched under StikDebug has `ios32: log at ...`, `ios32: linked ...` and
  every line of the buffer's preparation in it. Lines the runtime writes
  with `fprintf(stderr, ...)` were never affected. In a build without the
  JIT, run under a debugger that is not Xcode's, a line said by `NSLog` is
  in `log stream` or Console and not in the file.
  `build/log_under_debugger_check FILE` (and `-foundation`, without the
  app's `NSLog`) says three lines into FILE, the last two as a traced
  process.
- `IOS32_JIT_CODE_MEMORY=two-views` (or `toggle`, or `prepared`) chooses how
  the JIT's code buffer is backed, over what the host would take: two views
  of the same pages, one to write through and one to run through, which is
  what the simulator has and a device once a debugger has attached; the
  Mac's `MAP_JIT` region under the thread's write toggle, which is what
  `m32run-jit` takes with nothing asked; or the two views with a debugger
  asked to prepare the region in between, which only the app has a debugger
  for. One asked for and not granted is no JIT, and so is any other value;
  the harness says which it got (`jit code buffer: ...`). `IOS32_JIT_CODE_MEMORY_BYTES=<n>` gives the buffer room
  for that many bytes of blocks in place of 128 MB: full, it says so once
  (`ios32: the JIT's code buffer is full at N of M bytes: what has no block
  yet is interpreted`) and the rest is interpreted. The buffer is the
  process's one: every JIT of the process fills it, and it is empty again
  when the last of them is gone.
- `IOS32_JIT_LINKS=0` has no JIT of the process link a block to another:
  every block's way out goes back to the loop, as it is made to, and no word
  of the code buffer is written after it is installed. It turns the table
  of arrivals off with the links: no arrival is answered from one, and no
  block is made with the words that ask one at a way out by a register, so
  every block is come to by the loop, as before there were links. It is read once, and
  it is for comparing -- the same scene with links and without, by the
  `CPU:` of the readout and the two `gone with its image` lines -- and for
  a device whose code buffer will not take a word written after it was
  prepared: a link is the one thing that writes there after a block is
  made ([architecture.md](architecture.md), "Blocks that go to each
  other"). `m32run-jit IMAGE --classes 0 --jit-links` says `links: made`
  or `links: refused (IOS32_JIT_LINKS=0)`.
- `IOS32_ENGINE=jit` (or `interpreter`) chooses the engine of a session, in
  a build that has the block JIT: the app as the scheme `ios32 JIT` builds
  it (or with `IOS32_JIT=1`), and `build/m32run-jit`. It is read where the session is made, and the launch
  says what came of it on the line after `ios32: launching ...`, whose own
  first word in the brackets is the engine that runs: `ios32: engine: the
  JIT (IOS32_ENGINE=jit; code buffer: two views of the same pages, r-x to
  run and rw- to write)`, or `ios32: engine: the interpreter (...)` with the
  reason -- the variable says `interpreter`, it says something that is
  neither, the process is given no memory to run code from (with the state
  its JIT is in, or in the harness the step that refused), or `this build
  has no JIT, and IOS32_ENGINE=jit is ignored`. With the variable not set
  the harness runs the interpreter, and the app what the launcher asks:
  `the JIT (the setting says the JIT; code buffer: ...)`, `the interpreter
  (the setting says the interpreter)`, or `the interpreter (the JIT is not
  ready to run: its state is "waiting for a debugger": ...)`. The variable
  beats the launcher, and neither has a session in the JIT where the
  state is not `ready`.
  A session that ran in the JIT says what its JIT made where its image is
  given back (`ios32: <bundle id>'s JIT is gone with its image: it compiled
  N blocks of ...`), what it held of the process's memory, and then what it
  ran, in one line of five parts. Every share in it is of the guest
  instructions the JIT's slices ran.
  - `; beside its code it held T, the allocator counting A of what it asked
    for as in use: the cache in front of the blocks X of pages written of
    the 64.0 MB its slots span, the table of arrivals Y of pages written of
    the Z asked of the allocator, what was made of N records ... (B bytes
    each), the ways out and counts of M blocks ... (C bytes each), the map
    behind the cache ..., the blocks by where their words are ..., the lines
    of their guest accesses ..., the links ... and its other lists ...`
    (megabytes with one decimal, kilobytes under one). Read it against the
    two footprint lines around it (`ios32: footprint F MB, host heap H MB
    with the guest still up`, and the same line of a launch interpreted):
    `T` is what the footprint is charged for the JIT besides its code (on a
    phone the code's region was prepared, and charged, before the launch),
    and `A` what the host heap counts of it -- the table of arrivals whole,
    which the allocator counts as in use however little of it was written,
    and not the cache, whose pages are the system's. The cache and the table
    are pages written of what they span: a session that spreads over much of
    its image writes many of them, one that lives in a few functions few. `N`
    is a record the loop came to -- a block, or a record the emitter
    declined -- and `M` the blocks; `B` and `C` are what the allocator gave
    one of each. The rest are by capacity, which a vector doubles. On this
    host an image's every function in one JIT was 980 bytes a block: the
    cache's pages a quarter, the table's a fifth, each record's box, tail,
    place, lines and key about half (docs/architecture.md, "What a JIT
    holds"); what the footprint grows by beyond `T` and the code is the
    allocator's own, some 8%. `--bench-jit` says it of the JIT of its timed
    calls, and `--jit-threads` of the JIT of its round in turn, with what
    the process grew by while it was made and ran.
  - `of the N guest instructions its S slices ran, A ran inside blocks (p%)
    and B were interpreted (q%)`. The two are all of them -- an import's
    stub, an import answered in the loop and a stand-in run no guest
    instruction. This is the share to read first and the one that says
    least: a session can run 94% of its instructions in blocks and be twice
    as fast as interpreted and no more, because what a block costs is the
    way to it.
  - `E blocks were entered, F of them fallen into from the instruction
    before, G arrived at, T a turn taken inside a block that branched to
    its own start, K entered from another block by a link and P from
    another block's way out by a register, L instructions a block`. `F`
    and `G` are the blocks the loop came to: a
    block arrived at costs the loop about 120 host instructions around its
    own words and one fallen into about 72, however long it is, and the
    interpreter runs an instruction in about 74. So `L` and the share of
    `E` that is `F + G` are the numbers that say what the JIT is worth
    where everything is compiled: with every block come to by the loop, an
    `L` of 3 or 4 is about twice the interpreter, and a kernel that is all
    one loop is 20 and more, and ten times.
    `K` is the blocks the loop did not come to: a block's way out to an
    address is linked to the block there the first time the loop goes from
    the one to the other, and from then on a thread goes straight across,
    for eight host instructions where the loop's were 120 (and for what a
    block does at its two ends whoever comes next, its registers and flags
    written to the state and read back: some thirty together).
    `P` is the blocks a return, or a call through a pointer, came to with
    no loop between: a block that leaves by what a register holds asks the
    JIT's table of arrivals for the block at that address, in its own
    words, and goes on into it -- some twenty-four host instructions on the
    way out and the link's five on the way in, where the loop's were 120.
    What is left to `G` is what neither can stand for: an import, a
    stand-in, a branch or a return into another image or to the other
    instruction set where the arrival has something to settle, the return
    that ends a call the host made, and the first arrivals at a block,
    before the table has it. What is left to `F` is a block fallen into
    from a walk.
    A turn is the other way a block is come to without the loop: a block
    whose last instruction branches to its first goes round inside itself,
    and each turn after the first costs four host instructions beside the
    block's own where it cost an arrival. Both are counted as a block
    entered -- each was one, an arrival, until blocks went round and went
    to each other -- so `E` and `L` read as they did in an older log. `; N
    times such a block left with less of the slice left than a turn`
    follows where a slice ended inside a loop of one block.
  - `; N links were made between blocks`, and ` and M of them undone` where
    any were. A link is undone when a memory watch is armed, when the
    null page's switch is thrown (a harness that holds the engines to what
    they read there turns it off and on: the blocks are made again then,
    and linked again), and
    when an interpreter runs in the session whose arrivals the host answers
    somewhere the interpreters before it did not -- one made after a
    library was loaded, which has that library's stubs and stand-ins. `M`
    in the tens of thousands with `N` not much more is a session where one
    of those keeps happening. With `IOS32_JIT_LINKS=0` the line says `; no
    link was made between blocks, no arrival answered from a table and no
    table asked at a way out by a register, IOS32_JIT_LINKS being 0` here.
  - `; A of the arrivals were answered by the table of arrivals, in which
    an answer was put D times, in S slots, and M ways out by a register
    found no block in it to enter`. `A` is those of `G` that cost the loop
    no arrival: it asks the table by the address and the instruction set
    before it makes one, and is sixteen host instructions the cheaper for
    an answer. `S` is the table's size, a slot to four bytes of the largest
    image a block was made of; `D` is how often an answer was put there,
    which is once a block that is ever arrived at, again after anything
    that empties the table (the null page's switch, an interpreter of
    another kind), and again wherever two blocks that are both arrived at
    share a slot: `D` many times the blocks compiled is that. `M` is the
    returns and calls through a pointer that came back to the loop: each
    block's first two, a return to the host's own caller, a call of an
    import through a pointer, and every one into another image. `P` small
    beside `M` in a game is the thing to look at: a session that lives in
    calls between images, or whose blocks keep being put out of the table.
    The clause is not there where no answer was ever put.
  - `; the cache in front of the blocks missed M times in S slots, R of
    them where something had been made of the record before`. The loop
    finds what was made of a record in a cache of `S` slots, a slot to a
    record of an image of up to eight million (8388608; the 16384 it had
    before, which the line did not say, were shared out by a session of
    seventeen thousand blocks). `M` is how often what it looked for was not
    there and it asked behind the cache, under the JIT's lock, for some 350
    host instructions: the first time a record is asked about is one, so
    `M` is about the blocks compiled and the instructions the emitter
    declined. `R` is those of `M` where something had been made of the
    record before -- its slot had been given to another record since, of
    another image, or another thread had just made it -- which is what the
    cache's size is for: `R` near nought is the cache doing its work, and
    `R` in the thousands is records of two images that share slots, a
    thing to say. The clause is there where the cache missed at all.
  - `the interpreter walked W times, V of them from where the pc arrived,
    and of the instructions it ran X were for <a cause> (x%), ...`. Each
    walk costs about 85 host instructions beside its instructions, which
    cost what they cost the interpreter, and it cuts the block before it
    short: `q%` high with `L` under 3 is a guest that is walked between
    blocks of a record or two, and is no faster than interpreted. The causes
    say what would have to be built, and the numbers in them are the JIT's
    units of work:
    `the pc where no form takes it` (r15 written
    by something that is no move, sum or load, or read by a multiply: what
    7b left, and nothing a compiler writes); `another form of an opcode the emitter takes` (a
    computed pc under a condition, an operand rotated through the carry, a narrow load of the pc, a
    block move of nothing or written back into its own list. A call under a condition was here until
    7g, and a shift with the flags, a logical operation or a test whose carry is the shifter's and a
    rotated operand of a sum until 7k); `a VFP load, store or move` and
    `VFP arithmetic, a compare or a conversion` (the scalar floating point,
    which the emitter takes since 7c: nothing is walked under the first any
    more, every load, store and move being a block's, and the second is what
    7c left -- a conversion to or from fixed point, the one that rounds by
    FPSCR's mode, and FPSCR read into a core register or written from one);
    `NEON arithmetic on whole registers, a load, a store or a duplicate`
    (the NEON a compiler writes for scalars, which the emitter takes since
    7d: what is walked under it is what 7d left -- a minimum or a maximum of
    integer lanes and the other records the host has no one instruction for,
    and one element loaded to a lane or stored from one); `other NEON` (the
    rest of NEON: VEXT, the compares, the shifts but the rounding one, the
    saturating arithmetic, the estimates -- and of what unit 7j took by a
    census of an image's NEON, the permutes, the rounding halving add,
    the widening and narrowing forms, the rounding shift and structures of two,
    only a record refused for its registers or lanes: a transpose of registers
    that overlap, structures of three and four, a D register's one lane of
    sixty-four bits); `a bit
    field, a doubleword transfer or a long multiply` (all four are a block's
    since 7g: what is left is a transfer of two registers that are no pair and
    a long multiply into one register, which the architecture leaves
    undefined);
    `another opcode the emitter leaves`. And six that are of the walk and not of what was
    walked: `the end of a slice inside a block` (a slice shorter than the
    block it ended in: many of these is a guest run in very short slices);
    `a record nobody had verified` (code first come to, once each); `a
    memory watch armed` (IOS32_MWATCH); `a fault inside a block, run
    again`; `a block the code buffer had no room for` (the buffer is full:
    everything compiled after that is interpreted); `a block not entered,
    with FPSCR's length or stride set or its mode not iOS's default` (a
    block that holds floating-point arithmetic asks FPSCR before its first
    word, and with a length or a stride set, under which one such
    instruction is several, it is not entered and the interpreter walks its
    records: a guest with these is hand-written VFP of the short-vector era,
    and its float code is no faster than interpreted while it runs so; a
    block that holds NEON's float arithmetic is not entered either while
    FPSCR's mode is not 0x03000000, flush to zero and the default NaN to
    nearest, which that arithmetic runs under whatever FPSCR says: a guest
    that clears FZ or DN or rounds another way has its NEON interpreted
    meanwhile, each such instruction between two writes of FPCR). Each is said only where it
    is not nought.
  - `the loop asked the host about H arrivals, I imports were answered
    without leaving the loop and J arrivals were the stop at an import`. An
    arrival the loop cannot take by itself -- an import's stub, a trap, a
    stand-in, code lowered where the guest arrived -- costs hundreds of host
    instructions by either engine, and a stop at an import ends the slice:
    `N / S` is how long a slice is. A guest with one of these every fifty
    instructions is bounded by them however good its blocks are.
  - and the slices that were never the JIT's, below.

  The same line, without what was compiled, is printed beside the profile's
  roll-up where a session has a JIT (`ios32: hot: the session's JIT so far:
  of the N guest instructions ...`), so a log of a session that is never
  given back has it too; the roll-up's own counts are of slices the
  interpreter ran for the profile, which are none of the JIT's. The counts
  are kept by each interpreter of the session in its own state and handed
  to the JIT when the interpreter ends, or every 65,536 instructions of one
  that goes on: what a thread still held when the line was written is not
  in it, which is nothing beside what it ran. `m32run-jit IMAGE --classes 0
  --bench-jit FN:N` says the same counts of the calls it timed, a call (and
  holds the JIT to the interpreter in what the calls left: `differential:
  interpreter == JIT`, or a red `!=` with what differs -- or first, where
  two runs of the interpreter differ, `differential: not reproducible: two
  runs of the interpreter differ, in r1 0x15 then 0x2a; it leaves something
  in the guest's own data`, a function that counts its calls in a global
  nothing puts back between the engines, and then `on the rest, ...` of
  what the two runs agree on); and
  `cargo test --release -p ios32-jit what_the_loop_costs -- --nocapture`
  says what a block, a walk, a turn inside a block and a block entered by a
  link cost, which is where the numbers above are from.
  `no slice was run in it` is a JIT that was handed
  nothing, and the line goes on to say why wherever a slice of the session
  was the interpreter's and not the JIT's: `N slices were interpreted
  because a debug facility was armed (a trace, a count of opcodes, a watch
  or the self-armed profile)`, `... because a probe was set`, `... because
  the compiled-entry gate was open`, `... because a check hung on the
  interpreter`, `... because a compare and its branch were not to be run as
  one (IOS32_NOFUSE)`, `... because the floats made were watched
  (IOS32_FPWATCH)`. The self-armed profile is the one a long guest call
  arms by itself, so a session with a stall in it has some of the first. A
  session with several stand-ins is no reason: it compiled 0 blocks until
  the loop was told of more than one (`--jit-standins` above).
  In `m32run-jit` the variable gives the run one JIT,
  the session's, which every interpreter made over the loader from then on
  runs in -- a probe's own, each callback's, each guest thread's: it is how
  a probe of `m32run`'s is run through the JIT (`IOS32_ENGINE=jit
  build/m32run-jit IMAGE --classes 0 --hthreads`), and at the end it says
  what the JIT compiled. The JIT's own differentials (`--jit-slices`,
  `--bench-jit` and the rest) run both engines whatever it says. `m32run`
  says the variable is ignored. A slice with a debug facility armed
  (`IOS32_MWATCH`, `IOS32_WATCH`, a trace, the profile) is the interpreter's
  in any session.
- `IOS32_GLDIFF=1` runs the two GL backends against each other; see
  [graphics.md](graphics.md).
- `IOS32_AUTOLAUNCH=<bundle id>[:metal|:gles][,...]` starts those apps in turn
  as soon as the launcher's list is up, each for `IOS32_AUTOLAUNCH_DWELL`
  seconds (30 by default).
- `IOS32_CRAWL` turns the autolaunch into a walk of the app, in a launcher
  built with `IOS32_CRAWLER=1`; see [compat-survey.md](compat-survey.md).

There are about 130 in all; `git grep 'getenv("IOS32_'` lists them where
they are read.
