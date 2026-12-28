# Audio

`core/src/bridge/audio_bridge.mm` answers AudioSession, AudioUnit, AudioFile,
AudioQueue and ExtAudioFile. The pre-iOS 7 AudioSession C API is reimplemented
on AVAudioSession; the rest are forwarded to the real frameworks, with the
structs that carry pointers rebuilt, because they have different layouts at 32
and 64 bits. `core/src/bridge/al_bridge.mm` answers OpenAL, on the system's
OpenAL by default or on AVAudioEngine (`core/src/al_engine.mm`); Settings
chooses. How much audio is queued ahead of the speaker is a setting too,
because it is the audible latency itself.

Most of what is below was found on guests that play their sound through
CRI's middleware.

## The render callback

The guest's render callback cannot run on CoreAudio's real-time thread: there is
one register file and one live guest context. So it is run early, from the frame
loop at the one point where nothing guest-side is on the stack, and what it
produces is queued; the real-time callback only copies bytes out.

*Where it is run has grown since: wherever the main context gives way -- the
end of an outermost call, the idle pump, a wait that sleeps or yields -- and,
with no guest mutex held, at the turn offer a long guest call makes. It is not
run before CoreAudio's first pull, because a device calls a render callback
only once the output is running. See `pumpRender` in
`core/include/ios32/audio_bridge.h` and `offerGuestTurn` in
`core/src/bridge/objc_bridge.mm`.*

*Every one of those places goes through `pumpAudioOnce`, which is the
re-entrancy guard below: one audio pump in the process at a time. A callback
run from the pump may lend the turn -- `AudioQueueStop`, `AudioQueueStart` and
`AudioQueueDispose` do -- and the turn comes back through the offer of whoever
took it; see [threads.md](threads.md).*

*What the callback is asked for is the format of the input it was set on. A
format the guest sets on that input is the one; where it sets none, the unit
is asked what the input has, when the channel is made and again at the first
pull, so that the list of buffers the guest fills is the list CoreAudio will
ask this side for -- on today's output unit Float32 with a buffer per channel,
which a guest that set nothing was once handed as a single interleaved buffer.
A guest's output unit is first given, on input 0, the rate the guest's
session runs at, which `'chsr'` says, the rest of the format as the unit came
with it; and an output unit of a guest built against an iPhone OS 2 SDK the
format that system's unit came with, 8.24 fixed point (flags 0xC2C), at that
rate, since guests of that SDK write it without setting it. See
`syncChannelFormat`, `giveUnitSessionRate` and `giveUnitEraFormat` in
`core/src/bridge/audio_bridge.mm`, and `IOS32_UNIT_FORMAT_SYNC`,
`IOS32_UNIT_SESSION_RATE` and `IOS32_ERA_AU_FORMAT` in
[debugging.md](debugging.md).*

Two things about that were not obvious. The callback is itself a guest call, so
it comes back through the same point with the nesting depth at zero again and
needs a re-entrancy guard. And it has to run *after* the enclosing callback's
return value has been read out of the interpreter -- running it before reuses the
nested state and overwrites the value the caller came for, which stopped every
menu button working the moment audio started.

## What an iPhone 5 on iOS 9 answers

`tools/devprobe` asked an iPhone 5 on iOS 9.0.2 what the session, the queue
formats, the file readers and OpenAL say (the lines `fw.audiohw.*`,
`fw.audiosession.*`, `fw.audiofiles.*` and `fw.openal.*`), and the bridge
answers as it does where the answer is the framework's and not the
hardware's:

- The session's C API says `'!ini'` to AudioSessionGetProperty,
  AudioSessionGetPropertySize and AudioSessionSetProperty until the session
  is made, writes nothing and changes nothing; a second
  AudioSessionInitialize is noErr. The session is made by
  AudioSessionInitialize, or by `+[AVAudioSession sharedInstance]` alone:
  with nothing done the three are `'!ini'`, and once the process has asked
  for the shared instance -- before any category or `-setActive:` -- they are
  noErr with a session's values (`fw.audiosession.implicit.froma` and
  `.fromb`, built against SDK 9.0 and 4.3 alike). So the guest's
  `+sharedInstance`, once it has answered with the session, makes it
  (`AudioBridge::sessionMade`, from `objc_bridge/msgsend_body_9.mm`): that
  send is the one door, since every other message to the session needs the
  instance it answers, and the bridge's own asks of the host's session are
  not the guest's. A guest of iOS 4 that began its session through
  AVAudioSession and then read it through the C API took the `'!ini'` for a
  failure and died. An identifier that is no property of the SDK's is
  `'pty?'` from the size and the get, again writing nothing;
  ServerDied, a property to listen for, is four bytes of zero and `'!siz'`. A
  route and its description are four bytes, a reference in the guest, and the
  description is a dictionary of `RouteDetailedDescription_Inputs` and
  `..._Outputs`. The category reads `'solo'` and the mode `'dflt'` by default;
  the preferred rate and I/O buffer read 0 until the guest prefers one, and
  then what it preferred, through the C API or AVAudioSession's
  `-setPreferredSampleRate:error:` (and iOS 3's
  `-setPreferredHardwareSampleRate:error:`) alike -- the host session's
  preferences are the launcher's and are not changed.
- The current rate -- `'chsr'`, `-sampleRate`, iOS 3's
  `-currentHardwareSampleRate` -- is the one the device's hardware runs at
  for the guest's session, not the host's (`fw.audiosession.rate.c` and
  `.objc`; `audioSessionActiveRate` and `audioSessionRateLetGo`). While the
  session is active it is the preferred rate as far as the hardware goes:
  down to 8000 in a category that records and to 22050 in one that only
  plays, so that 16000 and 8000 run at 22050 under MediaPlayback; 44100 with
  no preference; and a preference made while it is active is the rate at
  once. While it is not, the rate is the one the hardware was left at: 44100
  at the start and once a session that records is let go, and the rate it
  ran at once one that only plays is. RecordAudio is taken to be
  PlayAndRecord, and a preference above 44100 is run at as asked up to
  48000; neither was measured. The bridge's session is active from the
  AudioSessionSetActive or `-setActive:` (any of its three spellings) that
  answered noErr or YES. A speech recogniser that prefers 16000, makes its
  session active and checks the current rate was told the host's 48000 and
  would not start.

  The host's session runs at the rate the phone chose, and nothing of the
  guest's moves it: what the guest plays and records is at the rate it asks
  its queue or unit for, and the host's converts.
  - An AudioQueue, output or input: the guest's description goes to the
    host's queue as it is (after the packed rule), and the queue converts
    between it and the hardware's rate.
  - An output unit's input, fed by a render callback: the stream format goes
    to the unit as it was given, the pump asks the guest for frames at its
    rate, and the unit converts.
  - That callback is asked for as much at a time as the hardware of the
    guest's session takes: 1024 frames, or the power of two nearest to the
    I/O buffer the guest prefers ('iobd',
    `-setPreferredIOBufferDuration:error:`), from 32 to 4096 -- the rule an
    iPad on iOS 16 answered twenty-four preferences by, and an iPhone 5 on
    iOS 9 the same twenty-four alike
    (`tests/data/device_iobuffer_ipad_ios16.txt`; `audioIoFrames`). An input
    at another rate than the session's is asked for as much sound, not as
    many frames (`audioSliceOfIo`): 512 at 22050. `'chbd'` and
    `-IOBufferDuration` say the length of that buffer, not of the host's. The
    pump asked for 1024 whatever the guest preferred, and an engine that
    prefers 256 and makes its buffers that long answered every slice with an
    error. How much sound is kept ahead is the setting's, as before.
  - A converter unit's input may be fed packets: engines of iPhone OS 2 and 3
    play each effect through a converter whose input is IMA4 and whose
    callback fills packets. Today's converter takes linear PCM alone (-10868,
    in the simulator, on an iPad on iOS 16 and on an iPhone 5 on iOS 9), so it
    is given the samples'
    format, the guest reads back its own, and its callback is asked for as
    many packets as a slice holds, which are decoded on their way to the unit
    (`PacketDecoder`). A format whose packets differ in size has nowhere in a
    render callback to say so, and is refused as today's unit refuses it.
    What the system of the time told such a callback was not measured: the
    engine takes its frame count for packets and fills the buffer whole.
  - The hardware's side of an output unit -- bus 0's output, bus 1's input --
    is refused a format by today's unit, -10865, on an iPad on iOS 16 and an
    iPhone 5 on iOS 9 too. An
    app of iOS 4 sets one there on every unit it makes and throws at any
    status but noErr, so the systems it ran on took it. It is noErr to the
    guest, and the side keeps the format it has.
  - AVAudioPlayer and AVAudioRecorder are the host's, at the settings the
    guest gave them.
  - An output unit's own input bus, the microphone (element 1), is not
    bridged at all: `kAudioOutputUnitProperty_EnableIO` on it is accepted and
    left off, and the input callback is not given to CoreAudio, so nothing is
    recorded that way at any rate. The stream format the guest sets on its
    output scope does reach the unit, which would convert.
  - An output unit whose format the guest never sets is given the
    session's rate. On the device a RemoteIO unit as it is made says rate 0
    on every side of both buses -- Float32, a buffer per channel, two
    channels of 32 bits, the layout today's units come with -- while
    `'chsr'` says 44100, and it keeps a rate the guest sets, 0 among them
    (`fw.audiohw.RemoteIO.defaults`, `fw.audiofiles.format.*`;
    `tests/data/device_remoteio_iphone5_ios9.txt`). A unit with no rate can
    only take the guest's samples at the hardware's, the rate `'chsr'`
    says; today's comes with the host's own on its input, 48000 on a phone,
    and a guest that set no format and made its sound at `'chsr'` was played
    at that, off pitch. So input 0 of a guest's output unit that meets the
    hardware (any but the generic one) is given the session's rate, the
    rest as it came, and the host's unit converts: when the guest makes it,
    or, for a graph's output node, which the bridge does not see made, when
    a callback is set on that input; and again before the unit is
    initialised, at the rate the session has then -- a guest may make its
    unit and then its session active at a rate it prefers, and read that
    from `'chsr'` (`giveUnitSessionRate`, `AudioBridge::giveStartingFormat`
    and `followSessionRate`). The unit's global scope is answered with input
    0's format and its output scope, the hardware's side, at input 0's
    rate, so that every side says the rate `'chsr'` does. Where the device
    says 0 the bridge says the rate: a 0 would leave a guest that reads the
    format and makes its sound at its rate with none, and what a device's
    unit says once it is initialised is not on record. A format the guest
    sets on input 0, or a unit it connects to it, takes the rate away, as it
    takes the iPhone OS 2 format; a unit already initialised is not given
    the rate again when the session's moves (not measured).
    `IOS32_UNIT_SESSION_RATE=0` leaves the unit at its own rate.
  - Starting a queue or a unit makes a device's session active by itself;
    the bridge's session follows only the calls that say so.
- A queue of non-interleaved PCM is made with one channel's sample a frame,
  and PCM of no sample rate at 44100 Hz. The device refuses the packed
  description of the wrong frame size and the many-frame packet, as today's
  framework does; the bridge still puts both right, for the games whose only
  sound they are (see `normalisePackedPCM`).
- An ExtAudioFile's client format of packed PCM that gives no sample size
  is `'fmt?'` (asked of a file of PCM, by a program linked against SDK 3.1,
  6.1, 7.1, 8.4 and 9.0 alike), as today's framework answers it. A loader written after Apple's OpenAL sample sets
  16-bit PCM and copies the sample size from the file's own format, which
  for a file of AAC is 0; a guest whose every sound is AAC loaded none
  that way and was silent on both OpenAL backends. It reads what comes
  back as the frame it described, so the bridge sets the size that frame
  says -- 16 bits for four bytes a frame of stereo -- on a copy of the
  guest's description (see `givePackedPCMItsSampleSize`). What the system
  of 2010 answered is not on record.
- A queue that renders offline (`AudioQueueSetOfflineRenderFormat`,
  `AudioQueueOfflineRender`) gives its buffers back inside the render, on the
  thread that asked for it, whatever run loop the queue was made with, and
  never outside: not at the next turn of a loop, and not at the queue's stop
  or its disposal (`fw.audioqueue.offline.*`,
  `tests/data/device_audio_queue_offline_ios9.txt`; the iOS 16.4 simulator and
  macOS the same). So the guest's callback is called there and then
  (`giveBackInRender`). They were listed and given back before the next render,
  and those of the stream's last render by the pump, between frames: a game
  that closes its file once it has the stream's last samples died in its
  callback, which read from that file.
- The calls that make, free or listen to a queue or a buffer of one, and the
  offline render, are made outside the bridge's section (`offTheSection`), with
  no lock of the bridge's held. iOS 16's AudioToolbox has one lock for all of a
  process's queues and holds it through an offline queue's callback, which is
  the guest's and comes back into the section: a game that decodes its music on
  one thread and its sounds on another stopped for good, each thread with what
  the other waited for. `fw.audioqueue.offline.two-threads` is that game; iOS 27
  has no such lock.
- `CAShow` is given the object its word stands for -- a graph, a queue, a
  converter -- and a word that stands for none is not passed on: iOS 16's faults
  on null.
- A system sound the framework will not make is -1500, whatever it says of
  why, and an Ogg file -- by a path, by the guest's reader or through
  ExtAudioFile -- is `'typ?'`: iOS 9's AudioFile reads no Ogg, and today's
  knows the container and answers otherwise.
- OpenAL's device is "Default Audio Device", and there is no ALC extension
  list without a device.

What the rest of the hardware says -- one output channel, the latencies, a
slice of 1156 frames -- is the phone's own, and the bridge answers the
phone it runs on. `m32run --audiodevice` puts the rules in front of this
host's AudioToolbox, `m32run --audiosession` puts the steps of
`tools/devprobe/cases/fw_audiosession.m` to the bridge's session,
`m32run --unitformat` puts the session's rate to a Mac's output unit, and
`tests/checks/audio.py` holds them to the device's lines (the session's are
`tests/data/device_audiosession_iphone5_ios9.txt`, a RemoteIO unit's
`tests/data/device_remoteio_iphone5_ios9.txt`).

## Two things that made it silent

`vld1.32 {d20[], d21[]}, [r0]` loads *one* element and broadcasts it to every
lane of every listed register. Capstone prints the empty brackets in the text
and reports the operands exactly as it does for the plain `{d20, d21}` form, so
the lowering read it as an ordinary sixteen-byte load. CRI's ADX decoder reads
its scale factor with that instruction, so it was multiplying samples by
whatever happened to follow the factor in memory: a real waveform with
full-scale spikes torn through it, seventy per cent of the non-zero samples
clipping. With the broadcast restored the peak drops from 32768 to 13615 and
nothing clips.

Then it was still inaudible, because nothing had activated the audio session.
The old C AudioSession API let a game start playing without ever saying so and
AVAudioSession does not, so the render callback was pulled and thrown away.
Starting the output unit is an unambiguous statement of intent, so the session
is put in order there.

Neither could have been found by listening -- the counters look identical
whether the queue carries music, noise or silence. `IOS32_AUDIODUMP=1` writes
what the guest produced to a file, and the answer came out of the waveform.

## One queue is not enough

Then the music was audible but broken up, and the counters said the guest was
producing 300 KB/s where 44100 Hz stereo needs 172 -- CoreAudio was taking
audio away nearly twice as fast as it could exist. A guest can build *two*
audio units, one for its effects mixer and one for its streaming music, and
both render callbacks were pulling from one queue. Neither queue entry carries a
label, so each unit played whatever was at the head regardless of which stream
it belonged to: two units taking alternate fragments of one interleaved stream,
each hearing every other piece of the other's audio, and between them draining
it at twice real time.

So there is now one queue, one guest callback and one set of guest scratch
buffers per audio unit, keyed on the unit pointer and reached from the
real-time side through the callback's own refCon. Underruns over thirty seconds
of gameplay went from hundreds to none.

## The beeping was one ignored subscript

A guest's music carried harsh full-scale tones, and for two days every
theory about them was wrong in an instructive way. The bursts survived a 4x
increase in thread CPU supply, survived forcing the decoder to the
interpreter, survived forcing the mixer to the interpreter, survived real
per-mutex ownership, and survived pacing the render queue -- every
experiment that distinguished the two execution engines or the scheduler
changed nothing. The measurements that finally cornered it: the decoder's
input frames were byte-identical to the source USM in perfect order
(`IOS32_ADXPROBE`), its coefficients were exactly right, and yet the floats
arriving at the AudioUnit render callback measured plus or minus 1e38
(`IOS32_FPWATCH` traced the first out-of-range crossings).

The answer was beneath both engines. The shared instruction decoder ignored
the lane subscript on by-scalar NEON arithmetic -- `vmul.f32 q10, q0, d2[1]`
decoded as plain element-wise `vmul.f32 q10, q0, q1` -- so half the lanes
multiplied by whatever the neighbouring d register happened to hold. CRI's
float ADX decoder runs its vectorized ADPCM predictor on exactly that form;
with content-dependent neighbours the predictor diverged to infinity and the
render callback's clamp turned the wreckage into rails. Both engines consume
the same decode through the image, which is precisely why engine-vs-engine
experiments could never see it: differential testing has a blind spot the
size of everything the two implementations share.

The fix is a `NEON_BYLANE` flag in the decoder and a broadcast-lane read in
both engines (scalar read hoisted, because the source may alias the
destination). With it, a full song renders with zero squelched slices, zero
clipped samples, and a silent fraction of 0.4% -- and the "brickwalled
master" that an earlier pass had inferred from the waveform turned out to be
mostly this same corruption in its bounded form. The rail squelch remains in
the pump as armor, now triggered by run length rather than density, and now
never triggered at all.

## The vertical interrupt, made up to sixty

The repeat has an origin, and it is not the emulator being slow at arithmetic.
CRI's decode servers are woken by `_adxm_vsync_proc`, which `_ADXM_ExecVint`
calls, which a guest calls from its own per-frame update. **The rate at which
its music is decoded is the rate at which its frames come round.** On the
hardware it shipped on that was sixty a second; on this Mac it is 58.6, and on
a phone in Low Power Mode 42.5. Seventy per cent of real time is what the mixer
then has to fill, and it fills it by playing its last block again.

That is why the queue depth, the audio backend and the turn-offer interval all
failed to move it, and why Low Power Mode is the switch that turns it on and
off. It is also why holding the repeated slices back made it worse: waiting
does not advance a stream whose clock has not moved.

So the interrupt is made up to sixty. `_ADXM_ExecVint` is found once by name in
the image's exports -- it is CRI's name and nobody else's, and an app that does
not carry CRI does not have it -- and it is called when a sixtieth of a second
has passed since the last tick of any origin.

Called from inside the guest's own run, at the point that already asks whether
to hand the turn over. A run-loop timer was the first home and is the wrong one:
under load the main thread is inside guest code and the run loop does not come
round, so the timer is starved exactly when the frame it stands in for is late.
On the phone in Low Power Mode that took the tick from 42.5 Hz to 48.3 and no
further. The same point also settles when it is safe: only with no guest mutex
held, because what this runs is CRI's own vsync procedure and it takes CRI's
lock. A tick from
the guest restarts that clock, so this can only ever fill gaps: the rule is "one
at least every sixtieth" rather than a deficit to be made up. A deficit was
tried first and reached 66 Hz, which is music playing eleven per cent fast -- a
smaller fault than the one being fixed, and still a fault. With the rule it sits
at 59.3.

None of this is extra work. It is the work the guest was written to do, arriving
at the rate it was written for; what the frame loop had been doing was less.

## The music was not missing, it was repeating

"The sound goes slightly slow and breaks up" is not a thing the audio counters
can see, and for a while it looked as though they contradicted the ear: after
the turn fix below, the phone's session had eight underruns in a minute and
seven dropped slices, and the ear still heard it.

`IOS32_AUDIODUMP` writes what the guest's mixer produced, and the answer is in
the file rather than in any counter. Sixty seconds from the phone, blocked into
tens of milliseconds: two silent runs, one of them the lead-in. Nothing is
missing. But **230 of the 5290 blocks of real audio are byte-for-byte identical
to the block before them, in 201 separate runs** -- about four stutters a
second, most of them a single block long. The same measurement on this Mac,
over twice as much audio: zero.

So the guest's mixer is re-playing its last block. A stream that does not
advance is what "slightly slow" is, and the seam at each repeat is what "breaks
up" is. It is CRI's decode not keeping up on the phone -- and it never happens
here, so it is a margin, not an algorithm.

The instrument is worth keeping, and it is now in the process rather than in a
script: each slice the guest hands back is walked in blocks of five
milliseconds -- shorter than the repeats being looked for -- and a block equal
to the one before it, silence excluded, is counted. The stats line says how many
and in how many runs, and the first block of each run is reported with what
every guest thread was doing at that instant, the same way a dropout is. Which
thread was late is the whole question and that is the only moment it can be
asked.

## A tick that arrived at 39 Hz

A guest that plays its music through CRI's middleware has five guest threads
decode and mix it, and a driver thread signals them sixty times a second. Each
of those ticks has to take the guest turn, and only one guest context runs at
a time.

On the phone the ticks arrive at **39 Hz** -- the driver's 16.7 ms period
stretched to 25.6 -- and on a Mac at 59.5. Audio produced at 65% of real time is
exactly what the person at the phone hears: slightly slow, and broken up in
proportion. The counter that says so is the one in the heartbeat: of the slices
the host asked the guest's mixer for, **1786 of 3581 came back empty** on the
phone against 13% of them here. Neither the queue depth (50, 100, 200 ms) nor
the audio backend moves it, which is what says the wait is for the turn rather
than for the speaker.

`offerGuestTurn` is what hands the turn over from inside a guest run, and it is
rate-limited to once every 4 ms so that it does not take the bridge only to be
told it is not time yet -- traffic that was measured to take a guest thread
beside a polling callback from about half its solo rate to under one per cent.
The limit is now 0.5 ms while a thread is actually blocked on the turn, which
`guest_turn_wanted_` answers for nothing. Shorter rather than absent: a waiter
that never goes away would otherwise turn the limit off for the rest of the run.

## A mixer woken twice mixes a ring nobody hears

A Unity guest's songs, under the interpreter on a phone at thirty frames a
second, ran ahead: the music played with its pitch right and its tempo fast,
and what the guest moves in time with the song ran ahead with it. Under the
JIT, at sixty, the same song was right. Measured in the two sessions' own logs
(same build, same song): from the song's start to the scene's unload took
103 s under the JIT and 75 s under the interpreter, and the audible part of
it -- the run of slices with samples in them -- 95 s against 68. The rate
CoreAudio took audio at was right in both, 176 KB a second.

The guest's own clock is not it. Unity reads `mach_absolute_time` against
`mach_timebase_info`, which are the host's ticks and the host's ratio under
both engines, and its TimeManager steps `Time.time` by the real time that
went by, clamped to `maximumDeltaTime` -- a frame rate half as high gives
deltas twice as long, not a clock twice as fast. Nothing reads the
CADisplayLink's timestamp, and its frame interval is the one the trampoline
set from the target frame rate (`60 / targetFrameRate`, in the trampoline's
`-prepareRunLoop` and again when `Application.targetFrameRate` is set).

The music goes through FMOD's CoreAudio output, and that is where the time is
lost. Its render callback copies the frames it is asked for out of a ring at
the read position, moves the read position on, and posts the semaphore of
its mixer thread. The mixer, each time it is woken, mixes from its write
position up to the read position: the room is `read - write` when read is
ahead and `read - write + size` otherwise -- so where the two meet, FMOD
takes the ring for empty and mixes the whole of it. On a device that is
right. CoreAudio asks once an I/O period and the mixer, woken, has caught up
long before the next ask; the positions meet only when the ring is full of
mixed audio nobody has heard yet, and nothing wakes the mixer then.

The pump asked differently. It asks for slices one after another until its
own ring is as deep as the setting -- two after a slow frame, up to
thirty-two when it is starving -- and it holds the bridge's section between
one callback and the next, while the mixer takes its post only inside the
section, so the mixer seldom runs in between. Asked twice, the mixer's first
pass catches up with both reads, its
second wake finds the positions met, and it mixes a whole ring over the
audio the first pass made: the song jumps ahead by a ring, a few times a
second. At sixty frames a second a pump seldom needs two slices; at thirty
most do. (The jump itself was read off FMOD's instructions and fits the
measured lengths; it was not traced on the phone. `IOS32_WATCH` over the
side of the refill where read is not ahead shows it: a pass whose
`sub r0, r0, r1` there leaves r0 nought is one that found the positions met
and mixes the ring, r2, whole.)

So the pump now writes down which guest threads a slice's callback woke
with a semaphore post -- the threads parked on that semaphore as the post is
made, Mach, POSIX and dispatch alike (`noteGuestWakes`) -- and asks for the
next slice once each has taken the post and stopped again, in a wait or on a
guest mutex (`guestWakesAnswered`), or once a slice's length has gone by since
the last ask, which is the soonest CoreAudio would have asked again. A
callback that wakes nobody is asked as it was. `IOS32_RENDER_SETTLE=0` is the
old asking and `IOS32_RENDERWATCH=1` the trace; see
[debugging.md](debugging.md). A condition variable a callback signals is not
watched: no guest has been seen to need it.

### Leaving the pump to wait was one slice a frame

As first written the pump did not wait for the answer: it left, and the next
pump looked again, on the reasoning that there are hundreds of pumps a second.
On the phone under the interpreter there was one. The same song with that
build: from the song's start to the scene's unload 126 s (103 s under the
JIT; 75.5 s under the interpreter before the settle), CoreAudio fed 125 KB a
second against the 176 KB a second real time is, and 1,627 underruns in the
song where there had been about 13. The music was right and slow. The pump's
count says why: 3,654 slices waited for the mixer and only 7 of them waited a
slice's length -- the mixer always answered in time -- but each waited a whole
frame. The main context held thirteen guest mutexes for the whole of the song
(the scan agrees: "counted 13 against a claimed 13"), so every offer it made
mid-frame was refused inside a mutex (806 of 806 in eight seconds), the pump
owed at the unlock never came, and the only pump left was the one at the end
of the outermost guest call: once a frame, at 27-30 frames a second. After one
slice the woken mixer cannot run inside the pump, so the pump left; 23 ms of
audio a 33 ms frame is 71 % of real time. The mixer had room -- 10-18 % of a
core -- it was simply never let run between two slices of one pump.

So the pump now waits for the answer itself, where it can and while its ring
still wants audio. `ObjCBridge::settleBeforeSlice` lends the turn and the
section (`awaitGuestWakes`, as the main context's sleep and its mutex wait
lend them) so the woken threads can take their post, mix and stop again,
sleeps on the event rtWait sleeps on -- a trap that leaves a thread in a wait,
a mutex wait, a thread's end -- with a look at least every millisecond, takes
the turn back and asks the next slice in the same pump. Two bounds, and the
nearer ends the wait: a slice's length from the last ask (past it the slice
is asked anyway, as before), and the pump's share, a slice's length in all by
default (`IOS32_RENDER_SETTLE_WAIT` in milliseconds; 0 is the pump that
leaves). A wait that had the whole share, or the whole slice, and saw no
answer holds waiting off for a quarter of a second, doubling to four seconds
while it keeps happening, so a thread that never answers costs one wait every
few seconds and not one a pump; and a later wait in a pump is not begun with
less of the share left than the answers have been taking. Not waited at all:
for a thread with no host thread of its own; and while a collector has asked the
main context to stop, which is left to reach its next trap.

Who pumps, and why the lend is the same lend the waits make: the end of a
thread's outermost guest call, the offer at depth zero (the main context
with no guest mutex held), the unlock that owed one, a main-context wait
(sleep, condition) and the idle pump. Each holds the section and usually the
turn; the lend gives back both and the regain takes both again, and the
interpreter the thread had is put back afterwards as `waitOutMainSleep` puts
it. The latch stays up while the turn is lent, so no second audio pump starts
anywhere, and a framework thread that takes the turn meanwhile runs its own
callback and at its end finds the latch and does not pump; an offer it makes
is not refused on this pump, which is this thread's (see
`ObjCBridge::asAudioPump`). A callback that comes in meanwhile adopts a guest
context of its own, so a mutex the pumping context holds is waited for, not
walked into -- the hazard the mid-call offer guards against -- unless every
slot is taken and it borrows the main context's, which is so for every wait
that lends. A woken thread that needs one of those
mutexes is blocked on it, which reads as having stopped: the wait ends there
and costs nothing, as the look before it did. The unit can be disposed of
while the section is lent, so the pump looks at the callback again before it
asks. A session that ends while the turn is lent ends the wait, and the pump
with it.

What it should cost, from the model in `tests/checks/audio.py` (the ring as
FMOD's instructions run it, one pump a frame at thirty frames a second, the
pump's ring at its default 100 ms): leaving the pump is 70 % of real time;
waiting is real time with every ring heard, for answers of up to 12 ms, at
what the answers take -- 2.8 ms a frame at a 5 ms answer, 3.5 at 6 -- and a
mixer that never answers costs a quarter of a millisecond a frame. At sixty
frames a second one slice a pump already keeps real time and the pump seldom
waits. On this Mac `m32run --renderwakes` measures the wait's own overhead --
lend, the waiter's take, its stop, the wake, the regain -- at a median of
5-50 us and a look once the threads have answered at 25-60 ns. How long
FMOD's mixer takes to answer on the phone was not measured: from its 10-18 %
of a core at about thirty wakes a second it is 3-6 ms (inferred), which the
default share covers twice over. The stats line says what it was: "N waits in
the pump for that thread, A ended by its answer, H ran out and held waiting
off; T ms in all, M ms a wait, worst W ms".

What leaving cost on the simulators was measured with 883ac478, against the
same build with `IOS32_RENDER_SETTLE=0`, two apps at once on two simulators.
Of the twenty-one apps that made sound in the last crawl, the three that use
FMOD are the only ones whose pump waited at all, and in two of them the ring
ran short more often with the wait: 150 underruns against 113, and 42 against
16. The trace says where. Without the wait, 25 and 9 slices of the two
thousand traced were asked before the mixer had answered, all of them in the
burst that refills the ring after the host stalled (a scene loading); with
it, that burst went a slice a pump, and the ring was short for those moments
instead. If FMOD keeps its ring in those apps as it does in the guest above
(their instructions were not read), each of those 25 and 9 was a ring of
music mixed over and skipped. Waiting in the pump gives the burst back
without the skip: a pump refills as many slices as its share has answers for.
That has not yet been measured on the simulators.

On the phone the song above, under the interpreter, is right with the
wait: 104.1 s from its start to its unload (103 under the JIT), CoreAudio fed
175 KB a second of 176, 78 underruns in the song against 1,340 when the pump
left, and nothing the player heard. 1,417 waits in the pump in the song, 3.3 ms
a wait -- the mixer's answer, measured at last -- and 4.7 % of the main
thread's time, which left the frames at 25.9 a second against 24.9 when the
pump left.

A render callback of CRI's middleware woke nobody: a song under the
interpreter with `IOS32_RENDERWATCH=1` traced no slice and counted no wait,
so a pump that asks it asks as it did.

## OpenAL on AVAudioEngine

`core/src/al_engine.mm` answers OpenAL when Settings chooses it
(Audio implementation, where AVAudioEngine is listed first;
`AlBridge::useEngineBackend`, set at launch in
`core/host/guest_runtime/runtime_launch.mm`); the framework stays the
default. Both are reached through the same wrappers in `al_bridge.mm`, so
what the bridge already corrects about the framework -- a listener gain of
zero handed over as 1e-7, gain bounds held to [0, 1], errors read on the way
in kept for the guest, an error raised with no context dropped as a context
becomes current -- applies to both. The reference the engine is held to is
the framework's answer *through the bridge*, measured, not the specification.

### The differential harness

`m32run IMAGE --classes 0 --aldiff [CYCLES]`
(`core/host/m32run/probe_aldiff.cpp`; IMAGE is any guest image -- the check
uses the suite's own, `IMAGE` in `tests/harness.py` -- and none of its code
runs) asks one script of OpenAL calls twice in one process, each time
through an `AlBridge` of its own, once on the framework and once on the
engine, torn down with `teardown()` and `alengine::Reset()` between. Every
step prints `label: fw=... | eng=...`, with `DIFF` where they differ, and
alGetError and alcGetError read after it.
Getters write into words holding a canary and `n=` says how many they wrote.
It covers the state table (play, pause, stop and rewind from each of the four
states, static and queued, with AL_BUFFERS_PROCESSED, AL_BUFFERS_QUEUED and
AL_SOURCE_TYPE after each), alSourceUnqueueBuffers on a static source in
each state and a sound object's teardown as one of the era does it,
streaming (drain, play again, queue while playing, unqueue processed and
unprocessed, AL_BUFFER 0 on a queue, mixed formats, a queue on a static
source, buffers never filled, buffers with nothing to play queued behind a
sound), deleting buffers and sources in use or not
there, alBufferData in every format the framework takes and some it does
not, every source, listener and global property set and read back with
out-of-range values and unknown enums, AL_LOOPING changed mid-play, when a
sound and a stream end (to within a few mixer periods), the offsets (every
state, every unit and form, sets in every state and out of range, looping,
queues, seeks into a stream with a buffer queued behind and the passed ones
taken back, buffers taken back while paused, while initial and just after a
seek, a long stream of two thousand buffers, how often a playing offset
moves, a thousand seeks and a seek every frame, and under a pitch and a
Doppler shift), the two error slots and a
call with no context, 256 sources made one at a time, alcGetIntegerv, the
extension and enum-value queries, the buffer getters by every form, a second
context (its sources, a buffer one of them holds, its listener, a source of
it standing still while another context is current or none is),
alcSuspendContext and alcProcessContext (a source playing across a suspend,
a seek and a change of looping made while suspended, a sound and a stream
played while suspended, a context suspended twice, one suspended while not
current, the era's interruption pattern with nothing interrupted), Apple's
ALC_EXT_ASA and AL_EXT_SOURCE_NOTIFICATIONS calls, every source property the
four source calls take, a device closed with everything still on it, the
calls iOS's framework was measured to end the process on, with the null
buffer (below, "The same script in the app"), and what an iPhone 5 was asked
that none of that asks (`iphone 5/`: below, "What an iPhone 5 answered"). Answers that depend on time are asked well clear of the edge, so the
comparison is exact: a playing source's offset is compared with a clock
started at its play or its seek, to within 60 ms (`clockOf` in the probe),
an offset's move over a time compared with that time to within two of the
periods it was seen to move by, and 4 ms (a reading is up to a period behind
the moment it is read), and the end of a sound is put in a bucket. It makes no sound: every buffer
is silence, which is what holds everywhere, and the listener's gain is zero
in the contexts that play but once -- a second context plays one buffer at
its default gain, and one made only to be destroyed is never given a gain.
Every buffer is read on its way to either backend (`Run::mustBeSilence`, in
`run()` only, since `--alsound` hands its `Run` sines on purpose): 128 in
each byte of an eight-bit format, 0 in each byte of any other, and a step
that would hand anything else ends the process with a line saying which,
before the backend has it. `IOS32_ALDIFF_LOUD=1` makes one byte of the first
buffer loud, with the process made inaudible first and read back, and the
run is to end there with exit status 3: the check falsifies the guard so.

Then where the engine places a source -- its equal-power pan's place, -1 to
1 -- which the framework has no question for, printed for the engine alone
(`pan/LABEL: eng=P`): sources to the side, ahead and behind of a listener at
the origin and at (1000, 0, 500), turned to face +x, and relative to it. What
the framework makes heard of a position, the engine's beside it, is
`--alsound`'s (below). And what a session begins with, the engine's alone
(`session/LABEL: eng=...`): a guest's first source's and buffer's names, and
the next guest's, and a device's attributes before any context.

After the steps it runs CYCLES (8 by default) screen-like cycles on each
backend -- open, 69 sources and 69 buffers, forty filled with a second of
sound and attached, four played and stopped, all taken back, deleted,
destroyed and closed -- and prints the process's footprint after each; and
six thousand seeks of one playing source, a looping sound and then a stream,
with the footprint after each thousand and, on the engine, what it holds for
its mixer's render side while the source plays and once it is gone
(`alengine::HandoverHeld`); and the most it held in the long stream
(`held/a long stream: eng=N`).

`tests/checks/audio.py`'s `check_the_engine_answers_as_openal_does` runs it
with six cycles and fails on any DIFF, on a pan that is not the left or right
of the source as the listener hears it, on an engine that keeps more than a
megabyte a screen beyond what the framework keeps, or more than a quarter of
one a thousand seeks of a looping sound or of a stream, or anything held for
the mixer once its source is gone, or more than 16 held in a stream of two
thousand buffers through a queue of 32. While the engine was on its way to
being the default, the differences left were a list in that file that could
only shrink; it was empty from its third stage -- the null buffer's getters
and an empty source's negative offset, each held for a day after a step
beside the bridge's iOS guards found it (below), were answered by the engine
as the framework answers them -- and was taken out with its limit.

On 2026-12-12, before that day's changes to the engine, 291 of the 417
steps the script then had differed and the engine grew by 18.6 MB a screen
against the framework's 0.3. After them two of 427 differed, both known --
the offsets, and sources that were the device's -- and the engine grew by
under 0.1 MB a screen. After the third stage the same day, none of 569
differs, ten runs in a row; the engine grows by under 0.1 MB a screen, and
over six thousand seeks keeps under a megabyte -- 0.4 to 0.8 MB, varying
from run to run -- over the first two thousand and nothing after, with no
cut left (the framework: nothing). The review that followed added 139
steps -- streams seeked, queued behind and drained, heads moved, contexts not
current, Apple's extensions, the source properties -- and found the engine
answering differently in each place it looked; after the fixes none of 708
differs, ten runs in a row, a long stream holds 32 spans for two thousand
buffers, and a stream's six thousand seeks keep nothing after the first two
thousand that the allocator does not keep in steps that stop. Stage 4 added
sixteen steps, alcSuspendContext and alcProcessContext: the engine paused
itself at a suspend and four of them differed; after the change none of 736
does. Stage 5a added eleven, the offsets under a pitch and a Doppler shift,
each read over its rate against the clock: with the pitch not applied they
differ, and with it none does; two pitched sources to each screen of the
memory cycles; NaN and infinity set to every float property of a source, the
listener's gain, the Doppler factor and velocity and the speed of sound,
where the engine refused a NaN Doppler factor, velocity and speed of sound
the framework takes and kept a NaN cone outer gain it drops; and the null
buffer by every getter and setter, before the process has made a buffer and
after, where the engine refused every question of it; the filled null buffer
queued; the buffer calls with no context current and with no device open,
which the engine refused; and -1 for an offset on a source holding no buffer,
which the engine took without a word. The guards for iOS's framework added
five more on 2026-12-13, the calls they answer asked on a Mac where nothing
guards them: two ask buffer 0, whose three getters answer what "buffer
data/the null buffer" put into it, 4410 bytes at 22050 Hz, and one asks a
negative offset of a source with nothing queued, which the framework refuses
with AL_INVALID_VALUE and the engine took without a word until its sign test
came before its look at the queue. Five more the same day ask alSourcefv for
a negative offset -- -1, -0.5, the least float and -infinity, in each unit --
of a source initial, playing, paused, stopped and holding no buffer, a step a
state: each of the sixty ended iOS's framework (below), and macOS's refuses
each with AL_INVALID_VALUE and leaves the source as it was, as the engine
does. None of 844 differs. Stage 5b, which made every source a voice of a
mixer of the engine's own (below, "How the engine makes it heard"), changed
none of the 844 answers, and added three steps: the limit on the voices a
context plays at once (`limit/`), 64 on macOS, where a play past it answers -1
and leaves the source initial, a paused source holds its voice and a stopped
one gives it back. None of 847 differs. On 2026-12-13 sixteen more asked what
the engine was to answer by iOS's rules and the script had left open
(`offsets kept/`, below, "What the engine answers on iOS"): six of them
differed on a Mac -- macOS's framework too reads a source stopped while
paused where it was paused and answers an offset set on it as a paused
source's, refuses an AL_SEC_OFFSET of one second or more on a stopped source
and takes a smaller one, and queues a buffer never filled behind a filled
one -- and after the engine learnt each (above, and in "What the framework
answers") none of 863 differs. A review the same day added eleven more, of
iOS's rules no step held and of the macOS answers just learnt -- a buffer
never filled attached, ahead of a sound in one call, and ahead of a sound
played (which has no rate of its own: the sound is heard and counted at its
own), the null buffer behind a sound, sample and byte offsets on a source
stopped and asked nothing since, a source stopped while paused given an
offset past the queue, alGetListeneri with no context, and -0 and 0 by
alSourcei for the maximum distance and the cone's outer gain -- and three of
them differed: macOS's framework makes a stopped source initial at 0 for a
byte offset, past the queue too, writes 0 and AL_INVALID_VALUE for
alGetListeneri with no context as with one, and keeps a gain, a maximum
distance or a cone outer gain equal to the one it has, so -0 and then 0 reads
-0. After the engine learnt those, none of 874 differs. The pitch-0 step's
line moved from 50 ms to 30 ms -- iOS's floor of 0.1 moves exactly 50 ms in
its half second and a render's quantum put it either side -- and the step on
how often an offset moves takes up to 50 ms, for a host whose mixer period is
longer than 25. On 2026-12-17 ten more, from that day's A/B crawl (below,
"What the A/B crawl found"): alBufferData in the formats guests' loaders were
seen to hand over when a sound would not load -- 0, 4, -1 and a value never
set -- and three of them for a buffer filled before, which both refuse with
the sound kept; a buffer a source holds handed format 0 or no bytes, which
macOS's framework refuses with AL_INVALID_VALUE, looking at the format and
the bytes before at whether a source holds the buffer, where the engine
answered AL_INVALID_OPERATION until it looked in that order too; and a second
alcOpenDevice while one is open, printed as whether there is a device. None
of the ten differs.

### The same script in the app

`m32run --aldiff` reads macOS's framework, and the engine is to answer on iOS
as iOS's does. Launched with `IOS32_ALDIFF=1`, the app runs the same script --
`core/host/guest_runtime/aldiff_in_app.mm` includes `probe_aldiff.cpp` and
calls the same `aldiff::run` -- in place of the launcher, which is never
made: no catalog is read, nothing in the container is moved, no guest can
start, and the screen says only where the answers go. Every line goes to
`Documents/aldiff.txt` in the app's data container, unbuffered, as m32run's
stdout is. `IOS32_ALDIFF_CYCLES=N` is m32run's CYCLES (8 when it is not
given; under 2 runs no memory cycles). Before the steps a line says where the
answers are from -- simulator or device, the model identifier, the system,
the build's commit stamp, the cycles -- and one the audio session: its
category, rate, IO buffer, the output's port type, whether another app's
audio plays; and the script's own line says, every time, whose rules the
engine answers by -- iOS's there, the platform's, unless IOS32_ALDIFF_LAW
chose (passed as SIMCTL_CHILD_IOS32_ALDIFF_LAW, or in devicectl's
environment). After them `== aldiff in the app: N steps, M DIFF, status S, in
the background K times, cut short: no` and `== aldiff done`, and the app ends
itself: a process that has gone can be waited for on a phone without reading
a file still being written. It ends with `_exit` once the file is synced, so
that no static destructor runs under an audio thread of either backend still
winding down. A run that never got to compare the steps says so on its last
line ("no steps compared", the reason above it), and so does one cut short:
the run holds a background task, and if the system takes the background time
back before the run is done, a line says so at once and the last line says
"cut short: yes" should the run ever finish. A crash during the run is
written at the end of the file -- the signal, the address, the frames of its
thread -- before the process goes as it would have. The app grows by about a
third of a megabyte for it, in every build.

The app's bundle carries no guest image (the one piece of guest code in it is
a library that has to be converted first), so the app makes one with no code
in it: a header, an empty string, and one read-only page, written to its
temporary directory, mapped and unlinked. The page is the script's: one step
hands a backend memory the guest may not write and looks below the script's
range for it, which a converted app's `__TEXT` gives m32run. Over such an
image the Mac answers line for line as over the suite's image (measured once,
with a harness built for it; the memory numbers aside); without the page that
one step says "no read-only page".

Silence: every buffer is read on its way to either backend, as above
(`IOS32_ALDIFF_LOUD` is refused in the app, which cannot make itself
inaudible); the listener's gain is as on the Mac; the session's category is
set to Ambient, which the ring/silent switch mutes and which mixes with
another app's audio rather than stopping it. The phone is kept from locking
for the run (`idleTimerDisabled`): in the background the engine stops by
design and the framework's output with it, and every timed answer after that
would be wrong.

In the simulator (`SIM` is its UDID, the app built for it as
[building.md](building.md) says):

```
xcrun simctl install SIM build/xcode/Build/Products/Debug-iphonesimulator/ios32.app
SIMCTL_CHILD_IOS32_ALDIFF=1 xcrun simctl launch --terminate-running-process SIM jp.i4m1k0su.ios32
# about 90 s later the app has gone and the file ends with "== aldiff done"
D=$(xcrun simctl get_app_container SIM jp.i4m1k0su.ios32 data)
cp "$D/Documents/aldiff.txt" aldiff-sim.txt
```

On a phone (`DEV` is its identifier or name, the app installed and the phone
unlocked; the run takes a few minutes and keeps the screen on):

```
xcrun devicectl device process launch --device "$DEV" --terminate-existing \
    --environment-variables '{"IOS32_ALDIFF": "1", "IOS32_ALDIFF_CYCLES": "8"}' \
    jp.i4m1k0su.ios32
# The app ends itself when the file is done: wait until it has gone. A
# devicectl that fails (a locked phone, a dropped connection) says nothing
# about the app, so it is asked again rather than read as "gone". Not tried
# on a device: that `device info processes --search` names the app by its
# path is read from devicectl's help. So the app counts as gone only once it
# has been seen in the list and then is not; a list that never names it
# leaves the loop to run out, and nothing is copied.
seen=0 gone=0
for i in $(seq 1 60); do
  if list=$(xcrun devicectl device info processes --device "$DEV" \
              --search ios32.app/ios32 2>/dev/null); then
    if printf '%s\n' "$list" | grep -q ios32.app/ios32; then seen=1
    elif [ "$seen" = 1 ]; then gone=1; break; fi
  fi
  sleep 15
done
if [ "$gone" = 1 ]; then
  rm -f aldiff-device.txt
  xcrun devicectl device copy from --device "$DEV" --domain-type appDataContainer \
      --domain-identifier jp.i4m1k0su.ios32 --source Documents/aldiff.txt \
      --destination aldiff-device.txt &&
    { [ "$(tail -n 1 aldiff-device.txt)" = "== aldiff done" ] || echo "the run did not finish"; }
else
  echo "not seen to end: terminate it, then copy"
fi
```

The app must have ended -- or be terminated, `xcrun devicectl device process
terminate --device "$DEV" --pid PID` with the pid the launch printed -- before
the file is copied: it is some 120 KB, written until the last line, and a
large file is not to be copied out of a running app's container. A file whose
last line is not `== aldiff done` is from a run that did not finish: its end
says why (a crash, a refusal, the background time taken back).

What the iOS 27.2 simulator answered on 2026-12-12, three runs: 747 steps,
163 DIFF, the same 163 each time; and on 2026-12-13, with the guards below as
they are and the five steps they added: 752 steps, 165 DIFF, the 163 and two
the engine of that tree had on a Mac too -- buffer 0, which iOS's framework
answers as macOS's does with what "buffer data/the null buffer" put into it
and that engine refused (a later engine answers it as the frameworks do),
and an empty source's negative offset, which the bridge answers for iOS's
framework as macOS's does (a known difference until the engine tested the sign first). In every step the
engine answered exactly as it does on a Mac, so every other DIFF is iOS's
framework answering otherwise than macOS's, where the engine then copied
macOS's (it answers by iOS's rules now: below, "What the engine answers on
iOS"); the engine's own lines show iOS's law at work, a pan reaching a side at 45
degrees and a rate's floor of 0.1. Later on 2026-12-13 a run of a later tree
ended in iOS's framework at "offsets/-1 on a source holding no buffer", on
alSourcefv (below); with the guard for it and its five steps the script ran
to the end: 844 steps, 170 DIFF. They are the 163 less five the engine now
answers as iOS's framework does -- alIsBuffer of a name that is none raising
nothing, iOS's law since the buffers became the process's -- and twelve of
the steps added since: nine of buffers asked with no device open and of a
buffer a closed device held, where iOS's framework leaves no ALC error for
the null device (macOS's is ALC_INVALID_DEVICE; in two of them the engine's
alIsBuffer already follows iOS, and only the ALC error differs), and three
of a cone outer gain set to NaN and to either infinity, read back as the 0.5
iOS's framework kept when it refused 0 before them. No step the guards answer
differs. The counts below are the 752-step run's.

A phone's table was taken on 2026-12-13 (an iPhone on iOS 27.0.1, the build of
41ebc9b, the per-node engine): 844 steps, 186 DIFF. iOS's framework there
answered as the 27.2 simulator's in 839 of the 840 steps the two runs share --
the one, "streaming/short then long: after", kept two buffers queued and
processed, STREAMING, where the simulator read none -- so the simulator stands
for the device's framework. The session ran at an IO buffer of 21.3 ms (48 kHz,
Ambient, the speaker), against the simulator's 10, and the per-node engine read
the offsets behind the clock in 15 steps where the simulator's run read them
with it: offsets playing, paused, resumed, looping, under a pitch and a Doppler
shift, and across a suspend -- its nodes' late start growing with the IO
period. The mixer of stage 5b starts a source in the render after its play
whatever the period, and `m32run --almix` holds that, and the offsets, to the
frame at 512, 1024 and 2048 frames a render.

What iOS's framework does differently -- each now the engine's answer on iOS
but where "What the engine answers on iOS" (below) says otherwise:

- an error for a name that is no source is AL_INVALID_VALUE, not
  AL_INVALID_NAME (22 steps); alIsSource and alIsBuffer of a name that is
  none raise nothing (11); with no context, alGenSources raises
  AL_INVALID_OPERATION and alSourcePlay and alGetSourcei AL_INVALID_VALUE,
  not AL_INVALID_ENUM (3); alcGetIntegerv(ALC_CAPTURE_SAMPLES) of no device
  leaves 0xA004 for alGetError, not 0xA001 (1);
- an offset set while initial is read back as 0 and taken at the next play,
  which then starts from it; one set while paused leaves the source paused
  and is taken at the resume, and one set while stopped leaves it stopped;
  one past the end is not refused; a set into a later buffer of a playing
  queue is refused (33 steps,
  one of them a bucket: a pitch of 0 moves 50 ms in half a second at iOS's
  floor of 0.1, the line the step drew, and the two land either side of it;
  the line is 30 ms now, between macOS's 11 and iOS's 50).
  Asked one question a launch since (below), most of that was misread: a set
  while paused is taken at no resume, and the queue's refusal is macOS's own
  rule met by a play that started from the offset set before it;
- AL_EXT_float32, ALC_EXT_ASA_DISTORTION and ALC_EXT_ASA_ROGER_BEEP are not
  there and ALC_EXT_OUTPUT_CAPTURER is; the float formats are refused; the
  enum values of what is not there are -1, and
  ALC_IPHONE_SPATIAL_RENDERING_QUALITY_HEADPHONES has one (13);
- of ASA, the roger beep, the distortion and ALC_ASA_REVERB_QUALITY are not
  there (every get and set AL_INVALID_NAME), the room type reads -1 before it
  is set, and ALC_ASA_REVERB_EQ_FREQ ends at 10000 (55); a notification for a
  name that is no source, with no context or on a deleted source is refused
  with AL_INVALID_VALUE (4);
- AL_MAX_DISTANCE and AL_CONE_OUTER_GAIN refuse 0 (5, with the sweep of
  every source property), the listener's AL_GAIN takes -1, AL_BUFFER set to
  a name that is none and AL_SPEED_OF_SOUND 0 raise AL_INVALID_OPERATION (3);
- a buffer never filled and the null buffer are queued where macOS refuses
  them, and the play raises -1 (3);
- a second context on the device is not made current -- alcMakeContextCurrent
  answers ALC_FALSE and alcGetError -10861, kAUGraphErr_InvalidConnection --
  and a playing source falls behind its clock while another context is
  destroyed (8);
- a device closed twice answers ALC_FALSE and ALC_INVALID_ENUM the second
  time, and closing one with things still on it leaves no ALC error (2).

And calls end the process inside iOS's framework where macOS's answers. The
run found four, and a later run a fifth, alSourcefv; each was then asked of
iOS's framework alone, one call to a launch, with the guards below turned off
(`IOS32_AL_IOS_GUARDS=0`), and what ended the process was:

- alGetBufferf of a name that is no buffer (a fault at 0x130). The null
  buffer, which alIsBuffer says is a buffer, it answers; so it does
  alGetBufferi, alGetBufferiv, alGetBufferfv, alGetBuffer3f, alGetBuffer3i,
  alBufferi and alBufferf of a name that is none and of 0;
- alSourcei of AL_SEC_OFFSET, AL_SAMPLE_OFFSET and AL_BYTE_OFFSET at -1 and
  of AL_SEC_OFFSET at the least int, a source initial; of AL_SAMPLE_OFFSET -1
  on a source playing, paused, stopped and holding no buffer; and alSourceiv
  of AL_SAMPLE_OFFSET -1, initial and holding no buffer (an exception out of
  `OALSource::SetQueueOffset` each time). With no context, and for a name
  that is no source, it answers alSourcei and alSourceiv of -1 with
  AL_INVALID_VALUE, its number for both. alSourceiv of the other two offsets,
  and negative values other than -1 and the least int, are by analogy, not
  measured;
- alSourcefv of AL_SEC_OFFSET, AL_SAMPLE_OFFSET and AL_BYTE_OFFSET at -1,
  -0.5, the least float and -infinity, on a source initial, playing, paused,
  stopped and holding no buffer: all sixty ended it, the same exception out of
  `OALSource::SetQueueOffset`. NaN and -0 it takes there without an error.
  alSourcef it answers as macOS's does: those sixty refused with
  AL_INVALID_VALUE, the source left as it was, and NaN and -0 taken. With no
  context, and of a name that is no source, alSourcefv of -1 in each unit and
  of -infinity as AL_SEC_OFFSET did not end it, the name that is no source
  answered AL_INVALID_VALUE;
- alcASAGetSource and alcASASetSource of a name that is no source (faults at
  0x1b0 and 0x50), and with no context current alcASAGetListener,
  alcASASetListener (0x1f4 both), alcASAGetSource and alcASASetSource.

The bridge answers those itself, and the cases listed as by analogy with
them, before the framework is asked, as macOS's framework answers them --
AL_INVALID_VALUE for the buffer and for a negative offset of a source, an
empty queue or not (the source left as it was), AL_INVALID_NAME for an ASA
call of a name that is no source, AL_INVALID_ENUM for one with no context --
on iOS unless `IOS32_AL_IOS_GUARDS=0`, and on a Mac only with
`IOS32_AL_IOS_GUARDS=1`. A negative offset with no context or of a name that
is no source goes to the framework, decided in the engine's order: no
context, no source, then the sign -- less than zero, so NaN and -0 go to the
framework too. The check runs `--aldiff` that way once
and holds the framework's column to be the same in every step as without
it, and each kind of guard to have answered, from the branch that decided,
as many times as the script asks it; the steps "ios guards/..." ask the
measured calls the rest of the script did not. So on iOS those steps'
framework column is the bridge's answer, not the framework's.

### What the engine answers on iOS

On iOS the engine answers as iOS's framework does, and on a Mac as macOS's:
the user's decision of 2026-12-13, since guests run on iOS and the app's
other backend there is iOS's own OpenAL. Every answer that differs is a rule
of its own in `al_engine.mm` (`struct Rules`, one constant for each
framework), consulted by the answering layer as `law()` and chosen by
`iosLaw()` -- the platform's, unless m32run chose with
`alengine::SetIOSLawForTesting`, which `m32run --aldiff` does on every engine
run when `IOS32_ALDIFF_LAW=ios` (or `=macos`) is set, and which
`alengine::Reset()` undoes. What is heard is the same switch's (above, "What
iOS's framework makes heard"); the extension lists and the enum table are its
too, outside the AVFAudio half, so the libc bridge's `alGetString` and
`alcGetString` answer iOS's lists on iOS on either backend. The few answers
the engine had for iOS before, decided where it was built -- the null buffer
before a buffer is made, alIsBuffer of a name that is none -- are the same
switch's now, so a Mac asks them too.

The table of the app's run in the iOS 27.2 simulator (847 steps, 170 DIFF)
was sorted step by step:

- 161 are iOS's rules, which the engine copies: ASA (55), the offsets (32),
  the error for a name that is no source (22: AL_INVALID_VALUE in the 12 "no
  such source" steps, the deletes, the errors read after, and those the
  second context's steps leave), the ranges (11: AL_MAX_DISTANCE and
  AL_CONE_OUTER_GAIN refusing 0 with what that leaves after them, the sweep
  of every source property, the listener's gain of -1, AL_BUFFER of a name
  that is none and AL_SPEED_OF_SOUND 0 AL_INVALID_OPERATION), the extension
  lists and enum table (11), a closed device's ALC errors (11: closed again
  ALC_FALSE and ALC_INVALID_ENUM, and alcGetError of a device that is not
  open answering the ALC error there is, as of no device, rather than
  ALC_INVALID_DEVICE), alIsSource that raises nothing (6), the notifications
  (4), buffers never filled and the null buffer queued (3), the errors with
  no context (3), the float formats (2) and alcGetIntegerv's
  ALC_CAPTURE_SAMPLES of no device (1);
- 9 are not copied, each for a reason the recording writes down: a second
  context iOS's framework will not make current (4), the -10861 its refusal
  leaves for a later alcGetError, an AUGraph error of the framework's own and
  not an ALC error a guest is to be told (3), a source falling behind its
  clock while another context is destroyed, a stall of iOS's mixer and a
  defect (1), and one step the simulator answers otherwise than the phone,
  whose answer is macOS's (1: an unqueue of a paused stream with nothing
  processed);
- the phone's table differed from the simulator's in two more steps,
  "offsets/stopped" and "offsets/rewound", a stop taken up one of its IO
  periods late: the simulator's answers, macOS's, stay the engine's. A third
  of its six, "offsets/paused, set 1.0", paused 21 ms later and is compared
  to within the script's 60 ms clock, as it is in the simulator's.

Where the table was ambiguous iOS's framework was asked in the simulator by a
program of its own (`iosrules`, built for the simulator, `xcrun simctl spawn`
one question a launch, every buffer silence; 2026-12-13), and what it
answered is the engine's:

- An offset set while a source is initial is taken without a word -- past the
  end too -- and read back as 0; the next play starts from it, and the play
  after that from the start. One past the queue's end is not where the play
  starts (it starts from the start); one at the very end is no play: -1, the
  source initial and reading the end, the offset gone. A rewind or a stop
  forgets it; AL_BUFFER, the same buffer again or 0 and then a buffer, keeps
  it, and so does a queue; buffers taken back make it read as the whole
  queue left and leave it kept, in frames from the new head (two of 0.5 s,
  0.1 set, the first taken back: 0.5 read, the play starts 0.1 into the
  second). A play from an offset reads it at once, the buffers before it
  processed. Looping, it goes round from there.
- An offset set while a source is paused is taken without a word -- any
  value, 100 s included -- and kept nowhere: the source stays paused where
  it was, reads that, and resumes from there (a static sound and a stream,
  looping or not, set once or twice, in seconds or samples, read at once or
  300 ms later). The table's "paused, set 1.0: played again", ahead of the
  clock, is that resume from 0.1 s read against a clock started at it.
- A source stopped while paused reads where it was paused, its buffers
  processed, and takes any offset without a word and keeps it nowhere; the
  next play starts from the start. (macOS's reads the same; there an offset
  within the whole queue, seconds too, makes the source initial and is read
  back, and one past the queue is refused and leaves it initial at 0.)
- A source stopped otherwise -- by alSourceStop, or played out -- reads the
  whole queue, and takes an offset without a word and keeps it nowhere, the
  next play starting from the start, but for an AL_SEC_OFFSET of one second
  or more, which is AL_INVALID_VALUE whatever the length of the queue or its
  rate: 0.9999 taken and 1.0 refused, of 0.5, 1.5, 2 and 3 s sounds at
  11025, 22050 and 44100 Hz, stopped at 0.1 to 2.5 s or played out; any
  number of samples or bytes taken. macOS's refuses the same seconds -- the
  table's "stopped, set 1.0" had read as "anything but zero" -- and makes
  the source initial at any other offset (above, "What the framework
  answers").
- With no context current, every source call leaves AL_INVALID_VALUE --
  play, stop, pause, rewind and their vector forms, the eight setters and
  getters, the queue and the unqueue -- alGenSources, alDeleteSources, the
  listener's calls and the global state's AL_INVALID_OPERATION, alIsSource
  nothing, alListeneri AL_INVALID_ENUM and alGetListeneri a zero and
  AL_INVALID_VALUE as with a context (and as macOS's, it turned out). A name
  that is no source is AL_INVALID_VALUE in every source call, the vector
  forms included. Not copied: alGetInteger and alGetBoolean with no context
  leave nothing on iOS where alGetFloat and the vector forms leave
  AL_INVALID_OPERATION, and the bridge asks the engine one question for all
  of them; and alEnable(0x200, AL_SOURCE_DISTANCE_MODEL) leaves
  AL_INVALID_VALUE with or without a context, where the engine has no
  alEnable (the bridge hands it to the framework alone, and on the engine it
  does nothing).
- A buffer never filled queues behind a filled one, before one, and while
  the source plays, and is passed over at once, counted processed: a queue
  of nothing but such buffers and the null buffer is not played (-1, the
  source initial); AL_BUFFER of one is taken, and its play -1. The null
  buffer before the process has made a buffer is AL_INVALID_OPERATION and
  queues nothing. A buffer never filled has no rate of its own: one ahead of
  0.5 s at 22050 Hz plays out in 0.51 s, the sound at its own rate, and 0.1 s
  in reads 0.0961 s, 2119 samples and 4238 bytes, the sound's units, the
  never-filled one processed -- so what a source is heard at, and counted in
  while it plays or is paused, is its first filled buffer's
  (`firstFilledOf`). Not copied: initial or stopped, such a queue reads its
  offsets in the never-filled buffer's units, AL_SEC_OFFSET NaN or infinity
  and AL_BYTE_OFFSET 0 (the engine answers 0).
- AL_MAX_DISTANCE and AL_CONE_OUTER_GAIN refuse -0 too, and by alSourcei;
  1e-30 is taken. AL_SPEED_OF_SOUND -1 is AL_INVALID_OPERATION as 0 is;
  AL_DOPPLER_VELOCITY 0 and -1 and AL_DOPPLER_FACTOR -1 AL_INVALID_VALUE, as
  on macOS. A listener gain of -0.5 is taken and read back; what it makes
  heard was not measured, and the engine takes it to leave the gain before
  it heard -- an inference: the mixer is handed the gain in decibels, and
  refuses what is no number. AL_BUFFER of a name that is none is
  AL_INVALID_OPERATION playing and on a stream too.
- alGetString(AL_EXTENSIONS) is "AL_EXT_OFFSET AL_EXT_LINEAR_DISTANCE
  AL_EXT_EXPONENT_DISTANCE AL_EXT_STATIC_BUFFER AL_EXT_SOURCE_NOTIFICATIONS
  AL_EXT_SOURCE_SPATIALIZATION" and alcGetString(ALC_EXTENSIONS) of a device
  "ALC_EXT_CAPTURE ALC_ENUMERATION_EXT ALC_EXT_MAC_OSX ALC_EXT_ASA
  ALC_EXT_OUTPUT_CAPTURER" (of no device iOS's answers NULL, and so does an
  iPhone 5 on iOS 9, and so does the libc bridge: it answered the list, as
  it does on a Mac, until the device's answer was measured).
- ALC_ASA_REVERB_EQ_FREQ is taken from 10 to 20000 and read back as no more
  than 10000 (10001, 12000, 15000, 19999 and 20000 all 10000); the room type
  reads -1 before it is set, in every context.
- A device closed twice answers ALC_FALSE, and ALC_INVALID_ENUM for the next
  alcGetError of it or of no device; closed a third time the same. Of a
  closed device alcGetError answers 0, not ALC_INVALID_DEVICE.
  alcGetIntegerv of no device leaves ALC_INVALID_VALUE for ALC_CAPTURE_SAMPLES
  and as macOS's for the rest.

The `offsets kept/` steps (twenty) ask the offsets' part of that in the
script itself, after the offsets: past the end, the very end, forgotten by a
rewind and a stop and kept through AL_BUFFER, a paused source stopped and
given an offset past the queue, the seconds a stopped source refuses, sample
and byte offsets on a stopped source, a source played out, a queue taken
back from with an offset waiting, and a buffer never filled behind a sound.
Five `streaming/` steps ask the rest of a buffer never filled -- attached,
ahead of a sound in one call and ahead of a sound played, and the null buffer
behind a sound, before this script has filled it -- and two `rules kept/`
alGetListeneri with no context and the maximum distance and cone outer gain
of -0 and of 0 by alSourcei.

Not copied, as the stage-5b paragraph above says: iOS's framework never
turns a bus that took a stereo source back to mono, so once 32 stereo
sources have played no mono one plays again -- a defect.

#### What an iPhone 5 answered

On 2026-12-19 an iPhone 5 on iOS 9.0.2 was asked what the rules above had
been taken from the simulator for -- tools/devprobe's `fw.openal.*` lines,
the cases `fw_openal_names`, `fw_openal_no_source`, `fw_openal_listener_nan`,
`fw_openal_empty_fill`, `fw_openal_unqueue_past_queue`,
`fw_openal_source_ranges`, `fw_openal_no_context` and
`fw_openal_no_context_closed` (`cases/fw_openal_rules.m`, a unit of their
own) beside `fw_openal_answers` -- and the same devprobe was run under Purple
Emulator on both backends. Where the phone answers, its answer is the
engine's: the user's decision of that day is that the iPhone 5 is right. The
engine answered most of it as the phone did already (below); these it did
not, and now does:

- **Names.** Sources and buffers are named from one count, one after the
  other, from 2400 -- the first name of the cases' was 0xa7a, 2400 and the
  282 the cases before them made -- never giving a name again, and going on
  across a new context and a device opened again: a buffer's name is never a
  source's, and `alIsSource` of one answers 0, `alSourceStop` and
  `alDeleteSources` of one AL_INVALID_VALUE. macOS 26.7's framework (a
  program of its own) and the iOS 27.2 simulator's name them the same. The
  engine named each kind from 1, so a source and a buffer had the same names,
  and a guest that stopped or deleted a source by a name a buffer had been
  given was told nothing was wrong (in two keys of the A/B crawl's ALERR+,
  the guest went another way through its clean-up on the engine, and
  stopped a source it had deleted). Now one count, `kFirstName`, for
  either law, started again by `alengine::Reset()` at each
  session: a device runs each app in a process of its own, and a session is
  a launch here. The framework backend's count is the launcher's process's
  and goes on from one session to the next -- a guest's first source there
  is 2400 only in the first session -- which is the framework's and is not
  changed. macOS's framework also takes a name from the count when a buffer
  is attached to a source by AL_BUFFER (a queue takes none; measured with a
  program of its own): not copied, and the phone was not asked.
- **The listener's NaN.** By `alListener3f`, a NaN in the position raises
  nothing and is not taken; one in the velocity raises nothing and is taken.
  By `alListenerfv`, one in the position or in the orientation's at or up is
  AL_INVALID_VALUE and not taken, and one in the velocity is taken. An
  infinity is taken everywhere. macOS's framework answers the same but for
  `alListener3f`'s position, AL_INVALID_VALUE (`Rules::listener_position_nan`).
  The engine refused every one of them with AL_INVALID_VALUE, on both laws.
  A velocity of NaN is heard as no Doppler shift, so the mixer is told
  numbers alone -- an inference, as for a NaN Doppler factor
  (`speed/a listener's velocity of NaN ...` in m32run --aldiff holds it). A
  source's NaN position, velocity or direction is AL_INVALID_VALUE by
  `alSource3f` and `alSourcefv` on the phone, and not taken, as the engine
  answered; macOS's refuses the position alone and takes the velocity and
  the direction without a word (found by the steps below), which the engine
  refused on a Mac too and now takes there
  (`Rules::source_direction_nan_refused`), heard as no Doppler shift and no
  cone.
- **A buffer a source holds, filled again.** In format 0 it is
  AL_INVALID_OPERATION on the phone -- that the buffer is held is looked at
  before the format -- where macOS's is AL_INVALID_VALUE
  (`Rules::held_before_format`). With no bytes, from data or from none, or
  from no data with 100 bytes, it is AL_INVALID_VALUE before anything else,
  on both, whatever the buffer's state: made, filled, taken off a source,
  filled by alBufferDataStatic and taken off, held.
- **ALC.** `alcCreateContext` of no device is no context and
  ALC_INVALID_VALUE for `alcGetError(NULL)`: the bridge answers it so on
  either backend, the framework not asked (macOS's raises nothing; the
  bridge raised nothing). `alcGetIntegerv` of `ALC_ATTRIBUTES_SIZE` on a
  device before any context writes nothing and leaves ALC_INVALID_VALUE
  (macOS's, nothing; `Rules::attributes_without_context`); with a context
  made with `{ALC_FREQUENCY, 22050}` current it is 3, and
  `ALC_ALL_ATTRIBUTES` `4103 22050 0`, as on macOS. The engine answered 0 and
  nothing for every context.
- **alGetString.** `AL_VENDOR` is "Apple Inc." (the libc bridge said "Apple
  Computer Inc.", macOS's), and an enum there is no string for, 0x1234, is a
  null and AL_INVALID_ENUM, as on macOS: the AL bridge raises it on either
  backend (it raised nothing).
- **The current context destroyed** stays, current: `currentAfter` was "the
  destroyed one" on the phone, in the simulator, and on macOS (which raises
  nothing, measured; the context goes once none is current). The engine made
  none current and dropped it, sources and all, and the bridge deleted its
  sources and forgot it on either backend; now neither does, and the guest
  goes on in it. The same line's `current` 0 and ALC error -10865 (an
  AudioUnit error) are those of the second context the case made current
  first, which iOS's framework answers ALC_FALSE and an AUGraph error and
  makes current all the same; the engine makes it current and answers
  ALC_TRUE, as a guest that makes one means it to be (the recording's
  `x:second-context`), and so still differs there.

What the phone answers as the engine already did: every source call of a
name that is no source -- deleted, 0, a buffer's, 0xFEEDFAC --
AL_INVALID_VALUE, alIsSource of it 0 and nothing raised; with no context
current -- none made current, the context suspended too, the context
destroyed and its device closed -- the source calls AL_INVALID_VALUE,
alGenSources, alDeleteSources, the listener's and the global state's
AL_INVALID_OPERATION, alIsSource 0 and nothing raised, alBufferData nothing
raised, and once a context is current again nothing left and every source as
it was; AL_GAIN -0.01, AL_PITCH -1, AL_ROLLOFF_FACTOR -1 and
AL_REFERENCE_DISTANCE -1 AL_INVALID_VALUE, AL_PITCH 0 and
AL_REFERENCE_DISTANCE 0 taken, AL_MAX_DISTANCE 0 and AL_CONE_OUTER_GAIN 0
AL_INVALID_VALUE and AL_CONE_OUTER_GAIN 1.5 nothing raised and not taken; an
unqueue past what a stopped queue processed AL_INVALID_VALUE and past what a
playing one processed AL_INVALID_OPERATION; the float formats and formats 0,
0x1234 and -1 AL_INVALID_VALUE, rates 0, 1, -1 and 384000 taken; a second
alcOpenDevice no device and no ALC error.

Where the simulator's table and the phone differ, among the steps both were
asked: `buffer data/a buffer attached, filled in format 0`, which the table
wrote as macOS's AL_INVALID_VALUE without asking (class `a`) -- the phone's
is AL_INVALID_OPERATION, and the table has it now (class `d`), with "...filled
with no bytes", which the phone answered as written. Every other step of the
table the phone was asked agrees with it: the ranges, the no-source and
no-context errors, the float formats, the second device, the extension
lists. Not asked of the phone, and the simulator's still: the offsets, ALC_EXT_ASA,
the notifications, buffers never filled, a closed device's errors, what is
heard.

`m32run --aldiff` asks what the phone was asked that the script did not ask
before, as the cases asked it (`iphone 5/`, twenty-three steps: the names in turn,
in runs and four at a time, a buffer's name to the source calls, deleted names
made again and the first names in a context made after one was destroyed,
the NaN and infinity of each of eleven lines, a held buffer filled with
nothing, a context of no device, alGetString of 0x1234, the current context
destroyed and a context's attributes); macOS's framework answers them as the
engine does by macOS's rules, and the table holds the engine by iOS's to the
phone's answers. And the engine alone, which a session begins with
(`session/`): the first source and buffer of a guest and of the next, 0x960
and 0x961 each, and a device's attributes before any context by each law.
`check_the_engine_answers_as_an_iphone_5_did` holds those, and that
macOS's column of the `iphone 5/` steps is what macOS's framework was measured
to answer, so that the two cannot agree on nothing.

`tests/checks/audio.py`'s `check_the_engine_answers_as_ios_openal_does` runs
`m32run --aldiff` with `IOS32_ALDIFF_LAW=ios` and holds the engine's column,
step by step, to `tests/data/aldiff-ios-27.2.txt`: the framework's column of
the simulator's table, each step marked `=` (iOS's framework answers as the
engine did by macOS's rules), `ios` (iOS's answers otherwise, and the engine
copies it), `~60` (the same, a paused offset printed as it is and compared to
within the script's 60 ms clock, each unit and its integer), `m` (the
twenty-seven steps added since, each answered as `iosrules` measured it, for
the app's next run to confirm), `c` (the eight added on 2026-12-17, each
answered as iOS's framework answered the same call in that day's A/B crawl
-- below, "What the A/B crawl found" -- for the app's next run to confirm),
`d` (answered as an iPhone 5 on iOS 9.0.2 answered the same calls: the
twenty-two `iphone 5/` steps of the twenty-three, and the two of 2026-12-17
that had been written as macOS's answer -- a buffer a source holds handed
format 0 or no bytes -- the first of which the phone answers otherwise;
above, "What an iPhone 5 answered"), `a` (a step iOS's framework has not
been asked, written as macOS's answer for the reason the file gives: the
current context destroyed, which the phone was asked of a second context
alone; no more than `_ALDIFF_IOS_ASSUMED_MOST` of them) or
`x:KEY` (not copied, for the reason the file writes as KEY). The labels must
be the script's, in order, so a step added to the script fails the check
until iOS's framework has been asked it; there may be no more than nine
steps left uncopied; and every `ios` step must be one the engine answers
otherwise by macOS's rules -- 161 of them, the script's normal run on a Mac,
which stays at none of 874 differing. With the rules taken out -- law()
answering macOS's whatever the platform -- the check fails in 179 steps (191
with the engine under `IOS32_ALDIFF_LAW=macos`, the extension lists and the
enum table macOS's too); with the offsets' rule alone taken out, in 43 (the
32 offsets of the app's table and 11 of `offsets kept/`); with the no-source
error's alone, in 22; with buffers never filled queued no more, in 7; with
the first filled buffer's rate and units taken out, in the 2 steps of one
ahead of a sound; with a source stopped while paused read as any stopped
one, in 3, and the Mac's run differs in the same 3; and the Mac's run alone
differs in 1 with a byte offset on a stopped source kept, and in 1 with an
equal gain or distance stored again.

On iOS the app's run of the script now shows the engine against iOS's
framework, and is to differ in the nine steps left uncopied alone (the
phone's in its timing steps too).

### What the A/B crawl found

On 2026-12-16 and 17 some 2,900 apps were crawled on iOS 27.2 simulators
twice, once on each backend, and each app's two runs compared
(`build/compat/alab-1213`, not in the repository). The comparison flags what
the engine's run did that the framework's did not: ENGFAIL, a line in the
engine's run of the kind the engine prints when it fails -- an engine that
would not start, stop or render, a source node that would not connect or be
let go, and a sound "in format X ... not one OpenAL reads", whatever the
framework's run logged; NOPLAY, an engine that played nothing (its report at
the session's end says 0 played, or there is no report) where both runs
called alSourcePlay; CRASH+, a crash or death in the engine's run and not in
the framework's. Read call by call -- the bridge logs a session's first 400
AL calls and which call raised each AL error -- they came to three things.

- Every ENGFAIL was that format line, and in every case the framework's run
  refused the very same call with the same AL_INVALID_VALUE and said
  nothing. The formats were the guests' loaders': 0, 4, -1, or a value
  never set, handed over where AudioFile would not open a file (`'wht?'`),
  ExtAudioFile refused a client format (`'fmt?'`; one of no sample size,
  which the bridge now sets at its frame's, above), or a decoder of the
  guest's own named none -- the sound silent on both backends alike. So the
  engine refuses them as before, the script holds it to the framework for
  those formats and for a filled buffer refilled in one (the sound kept),
  and the line is the bridge's, for both backends.
- A second alcOpenDevice while one is open is no device on iOS. Guests that
  open their device again on a later screen go on with the one they have
  on the framework; the engine handed its one device out again, the guest
  made a second context on it current, and every source it had was then no
  source (AL_INVALID_VALUE on each source call, a run of ALERR+ in the
  comparison) and nothing it played was heard (NOPLAY). The engine answers
  no device by iOS's rules (`Rules::one_device`).
- The rest was the crawl's own: the two runs walking to different screens,
  a crash both backends have in another pair of runs, a process that died
  before the engine's report, plays refused alike by both.

### What the framework answers, and so the engine

Measured with the harness on macOS 26.7. Where a step was also measured on
the iOS 27.2 simulator (a standalone program, before the harness) the two
agreed, except as noted.

- A static buffer is a queue of one: AL_BUFFERS_QUEUED is 1, and
  alSourceUnqueueBuffers takes it back. Initial or stopped: up to the whole
  queue, processed or not, and more is AL_INVALID_VALUE. Playing or paused:
  only the processed ones, more is AL_INVALID_OPERATION. The names asked
  for are zeroed first, even for a source that is not one. A source with
  nothing left is AL_UNDETERMINED and its buffer may be deleted.
- A stopped source counts every buffer processed, a buffer queued after the
  stop included; an initial one none; a playing static one none until it
  stops. Play from initial or stopped starts the queue from the beginning
  with none processed; from paused it resumes. Pause acts only on a playing
  source; stop on an initial source leaves it initial; rewind makes it
  initial with none processed. Play with nothing queued changes nothing.
- AL_BUFFER is refused while the source plays or is paused, and a static
  buffer on a source with a queue, both AL_INVALID_OPERATION; AL_BUFFER 0
  on a stopped queue empties it. A buffer a source holds, attached or
  queued, whatever its state, can be neither deleted nor filled again
  (AL_INVALID_OPERATION, and a delete of several deletes none). A queue on a
  static source is AL_INVALID_OPERATION. Buffers of different formats queue
  together without an error. Queueing a buffer that was never filled, or the
  null name, on a source that has never had a filled buffer queued, queues
  nothing, makes the source AL_STREAMING all the same, and leaves -50
  (CoreAudio's kAudio_ParamError) for alGetError; behind a filled one -- in
  the same call, later, or after it was taken back -- it is queued and never
  heard, passed over at once and counted processed (measured on 2026-12-13
  with a program of its own: a sound and one never filled play out on time,
  two processed). AL_BUFFER of a buffer never filled is -50 too, and nothing
  attached.
- alBufferData takes the four core formats and the two float32 ones, and a
  rate of zero or less, and a size that ends inside a frame -- all read back
  as given by alGetBufferi; AL_FORMAT_IMA4, an unknown format and zero bytes
  are AL_INVALID_VALUE, as is a name that is no buffer. So are format 0, 4,
  -1 and a value never set -- what guests' loaders hand over when a sound
  would not load, and iOS's framework answered the same calls so in the A/B
  crawl -- and a fill refused for its format leaves the buffer as it was, a
  sound filled before kept (`buffer data/format ...`, `buffer data/filled,
  then refused in format ...`). The format is looked at before the bytes,
  and both before whether a source holds the buffer: a buffer attached and
  handed format 0 or no bytes is AL_INVALID_VALUE, not AL_INVALID_OPERATION
  (`buffer data/a buffer attached, filled ...`; a program of its own asked
  the framework the same, and the null buffer before the process has made a
  buffer, AL_INVALID_OPERATION in any format, before all of them). Neither
  framework says anything of such a format; the bridge says it once a format
  a process for each backend (`noteFormat` in `al_bridge.mm`). The null buffer,
  name 0, is the framework's buffer like any other once the process has made
  a buffer: alBufferData fills it, with the same rules, and alGetBufferi,
  alGetBufferiv and alGetBufferf answer what it was last filled with (0 for
  each before it is), with no error; before the process has made a buffer,
  alBufferData on it and its integer getters are AL_INVALID_OPERATION, the
  integer getters writing 0 and alGetBufferf nothing. Nothing else measured
  changes it -- not a device closed and opened, not a buffer filled,
  attached or deleted -- so it is the process's (`--aldiff`'s `null buffer/`
  steps; the stage's `m16_null.txt`). On a device every app is a process of
  its own, so the engine keeps it a guest's: the next guest finds it as a new
  launch does (`--aldiff`'s `null/` lines). Filled, it queues as a buffer
  does -- counted, read back as AL_BUFFER 0, taken back as 0, in use while
  queued (filled again then, AL_INVALID_OPERATION) -- but its sound is never
  heard: played from a queue it is gone at once and counted processed, its
  length in the offsets (0.5 s of it ahead of 0.1 s of another: the other
  alone heard, the source stopped 0.25 s in, the offset 0.6 s; `m18_null2.txt`);
  a queue of it alone is not played: -1, and the source as it was
  (`m17_noctx.txt`). AL_BUFFER 0 is still no buffer.
  Its setters, like every buffer's, are AL_INVALID_ENUM. iOS's framework,
  asked the same in the simulator (`m13/out_nullios2.txt`), answers the
  same but for AL_INVALID_VALUE where macOS's is AL_INVALID_OPERATION before
  the process has made a buffer -- its getters and alBufferData on it alike
  (`m13/out_null0.txt`) -- and alIsBuffer of a name that is none with no
  error; it crashes on alGetBufferf of a name that is none, as was known
  (the bridge's guard); nothing else of these crashed it.
- Buffers are the process's on the framework: made, filled, asked about and
  deleted with no context current and with no device open at all, and still
  there once the device is closed (`m17_noctx.txt`; `--aldiff`'s `with no
  context current` and `with no device open` steps). The engine answers them
  so, and keeps a guest's buffers past its device's close, letting them go
  with the guest.
- Errors the specification does not give: alSourcef of a property it does
  not set is AL_INVALID_OPERATION (alSourcei's is AL_INVALID_ENUM);
  alIsBuffer of a name that is none raises AL_INVALID_VALUE and alIsSource
  AL_INVALID_NAME (the bridge's own questions are asked `quietly`);
  alDeleteSources of more names than there are sources is AL_INVALID_VALUE;
  alGetListeneri writes 0 and raises AL_INVALID_VALUE; any AL call with no
  context current does nothing and leaves 0xA002.
- The integer getters of a position, a velocity, a direction or the
  orientation answer the floats' bits, not their values.
- alGetError is one slot for the process, not one per context: an error
  raised in one context is the next alGetError's in another. alcGetError is
  the device's own and never AL's.
- Pitch zero is taken and negative is AL_INVALID_VALUE; a cone outer gain
  above one is dropped without an error; the cone's angles are taken as
  they come; AL_LOOPING keeps the integer it was set to; MAX_DISTANCE is 1000
  by default. A gain, a maximum distance or a cone outer gain set equal to
  the one there is left as it is, so a zero keeps its sign (-0 and then 0
  reads -0), and a pitch is taken as given (measured on 2026-12-13 with a
  program of its own). alGetListeneri writes 0 and leaves AL_INVALID_VALUE
  with no context current as with one.
- The offsets (AL_SEC_OFFSET, AL_SAMPLE_OFFSET, AL_BYTE_OFFSET) count from
  the head of the queue as it stands, processed buffers included until they
  are taken back, in the first buffer's frames, seconds or bytes. Initial: 0,
  or an offset set since, read back. Playing: where the mixer has got to,
  moving once a period -- 235 frames at 22050 Hz every 10.7 ms here, the
  mixer's 512 at 48 kHz -- a period ahead of a clock started at the play.
  Paused: where it was. Stopped, a sound played out included: the whole
  queue -- but a source stopped while paused reads where it was paused.
  Rewound: 0. Looping, the offset goes round with the sound, and a
  looping queue goes round the queue. The integer forms are the float cut;
  alGetSource3f of one is AL_INVALID_ENUM.
- An offset set is cut to a whole frame (AL_BYTE_OFFSET 3 of mono 16-bit is
  frame 1, AL_SEC_OFFSET 0.7 at 22050 Hz frame 15434, a NaN frame 0), and
  is AL_INVALID_VALUE if negative or past what is left unprocessed, in whole
  frames: the whole sound is allowed, a frame more is not; a queue playing
  its second buffer refuses more than that buffer, and yet a target in its
  first is taken and makes the first unprocessed again. Set while playing, it
  seeks at the mixer's next period (the old offset is read until then) and
  the sound ends as much sooner. Set while initial or paused, it makes the
  source initial and is read back -- and the next play starts from the
  beginning all the same: an offset set before a play is not where the play
  starts, on this framework, measured by when the sound ends. On a stopped
  source (measured on 2026-12-13 with a program of its own, the process
  inaudible): an AL_SEC_OFFSET of one second or more is AL_INVALID_VALUE and
  the source stays stopped, whatever the length of its queue -- 1.0 and 1.4
  of a 1.5 s sound stopped at 0.75 s, 1.1 of one stopped at 1.2 s, 5 of a
  0.5 s one played out -- and a smaller one makes it initial and is not kept
  (it reads 0), past the end or not, and so does any byte offset, 2,000,000
  of a 66,150-byte sound included; a sample offset makes it initial, read
  back within the queue -- the whole of it included -- and AL_INVALID_VALUE
  a sample past it, which leaves it initial at 0. A source stopped while
  paused takes any offset
  within the whole queue -- seconds too, 1.4 s included -- and is made
  initial with it read back; past the queue it is refused and leaves the
  source initial at 0 (where a paused source refused stays paused).
  With nothing queued, a set is taken without a word and nothing kept.
- A source is a name in the context that made it and no other: asked about,
  played, set or deleted with another context current it is
  AL_INVALID_NAME. Sources and buffers are named from one count, one after
  the other, from 2400 for the process's first, and no name is given again:
  a source's name is never a buffer's, in any context (measured with a
  program of its own; an iPhone 5 the same, above). A buffer is the
  device's: one a source of another context holds is in use, and free once
  that context is destroyed. The current context is not destroyed:
  alcDestroyContext of it raises nothing and leaves it current, its sources
  with it, and once no context is current it goes without a word. The listener and the distance model, Doppler
  factor and speed of sound are each context's: set in one, the other reads
  its defaults.
- alGetBufferf answers AL_FREQUENCY alone and the other three
  AL_INVALID_ENUM; alGetBufferfv answers AL_INVALID_ENUM for every property,
  and for a name that is none, writing nothing; alGetBufferiv is
  alGetBufferi.
- alcGetIntegerv: ALC_MAJOR_VERSION and ALC_MINOR_VERSION are 1, with a
  device or without; ALC_ATTRIBUTES_SIZE and ALC_ALL_ATTRIBUTES on a device
  are the current context's attribute list -- 0 and nothing for a context
  made with none, and for one made with a list the pairs as given, an enum
  OpenAL does not know of too, with ALC_FREQUENCY and the mixer's rate added
  if they have none, then a zero (`{ALC_FREQUENCY, 22050}` is 3 and
  `4103 22050 0`, `{}` 3 and `4103 48000 0`, `{ALC_REFRESH, 30}` 5 and
  `4104 30 4103 48000 0`), all of it or nothing if fewer words are offered,
  and nothing written and nothing raised with no context current (an iPhone 5
  leaves ALC_INVALID_VALUE there, above); anything else on a device --
  ALC_FREQUENCY, ALC_REFRESH, ALC_SYNC, ALC_MONO_SOURCES, ALC_STEREO_SOURCES,
  an unknown enum -- writes nothing and raises nothing. One word at most for
  the rest, whatever the size; none for a size of zero or no array. With no device a size of zero is ALC_INVALID_VALUE, a
  question about a device (the attributes, ALC_CAPTURE_SAMPLES)
  ALC_INVALID_DEVICE and anything else ALC_INVALID_ENUM -- left for
  alGetError, not alcGetError: an ALC error with no device to keep it in is
  AL's slot's.
- AL_VENDOR is "Apple Computer Inc." -- the libc bridge answers an iPhone
  5's, "Apple Inc.", on either backend -- AL_RENDERER "Software", AL_VERSION
  "1.1", and an enum there is no string for a null and AL_INVALID_ENUM, with
  a context or none; AL_EXTENSIONS is "AL_EXT_OFFSET AL_EXT_LINEAR_DISTANCE
  AL_EXT_EXPONENT_DISTANCE AL_EXT_float32 AL_EXT_STATIC_BUFFER
  AL_EXT_SOURCE_NOTIFICATIONS AL_EXT_SOURCE_SPATIALIZATION", and ALC_EXTENSIONS
  of a device "ALC_EXT_CAPTURE ALC_ENUMERATION_EXT ALC_EXT_MAC_OSX ALC_EXT_ASA
  ALC_EXT_ASA_DISTORTION ALC_EXT_ASA_ROGER_BEEP" (of no device, nothing).
  alIsExtensionPresent and alcIsExtensionPresent answer whether the name is
  anywhere in the list, in any case: "al_ext_offset", "AL_EXT_OFFSET " and
  the empty name are present, AL_EXT_MCFORMATS, AL_EXT_IMA4 and
  ALC_EXT_OUTPUT_CAPTURER are not. alGetEnumValue and alcGetEnumValue share
  one table, exact to the case, with a device or without, with a context
  current or none, and answer -1 for a name not in it; it has 165 of the 286
  names asked, Apple's own and the ASA ones among them, and not AL_BITS,
  AL_CHANNELS, AL_STATIC, AL_STREAMING, AL_UNDETERMINED, the IMA4 and
  multichannel formats or AL_QUEUE_HAS_LOOPED. None of these needs a context.
- A second alcOpenDevice is another device -- on macOS. iOS's framework
  answers no device while one is open, and leaves no error, AL or ALC (the
  A/B crawl, below); the engine answers so by iOS's rules
  (`Rules::one_device`, `alc/a second device while one is open`) and, on a
  Mac, hands the one device it has out again. alcCloseDevice closes a device
  that still holds buffers and contexts, current or not, and answers
  ALC_TRUE -- and ALC_TRUE again for one it has closed; alcGetError of a
  closed device is ALC_INVALID_DEVICE. Closed with its context current and a
  source playing, no context is current afterwards and an AL call is
  0xA002, as with none; under libgmalloc twenty rounds survive, on the
  framework as on the engine (`m32run --alclose`,
  `check_a_device_closed_with_its_context_current_is_given_back`), so the
  bridge does nothing more there.
- Only the current context is rendered: a source played in one context
  stands still, its offset with it, while another context is current or none
  is, and goes on when its own is current again.
- alcSuspendContext and alcProcessContext change nothing that is heard or
  read. The specification has a suspended context's updates held back and
  applied at once by process; the framework renders a suspended context as
  any other: a source suspended in its context plays on with the clock, a
  sound played while suspended ends on time, a stream drains, a seek and a
  change of looping made while suspended take effect at once, a context
  suspended while it is not current plays once it is made current, one
  suspended twice and processed once plays, and no context current with the
  context suspended for 0.3 s and then current and processed is the same as
  no context current for 0.3 s. Neither raises an error, for a context
  current or not; NULL and a word that is no context the bridge answers
  itself, with nothing.
- An offset counts from the head as it is now: a source paused in its second
  buffer reads its place in that buffer once the first is taken back, and an
  initial source with an offset set reads the whole queue left after any
  unqueue at all. Just after a seek, before the mixer has taken it up, the
  buffers it passed are not processed yet and cannot be taken back
  (AL_INVALID_OPERATION); the engine answers the same until its mixer's next
  render, but two calls in a row fall either side of a period by chance on
  both, and the harness takes the buffer back once the seek has been taken
  up.
- ALC_EXT_ASA (alcASASetListener, alcASAGetListener, alcASASetSource,
  alcASAGetSource) answers an AL error code as each call's result and never
  raises one for alGetError. Of the listener: ALC_ASA_REVERB_ON,
  _GLOBAL_LEVEL, _ROOM_TYPE and _QUALITY are taken as they come (the room
  type and the quality are integers, the level a float; the quality reads
  0x20 at first) -- and ALC_ASA_REVERB_ON reads the room type, set or not;
  _EQ_GAIN is held to [-18, 18], _EQ_BANDWITH to [0.5, 4] (3 at first) and
  _EQ_FREQ to [10, 20000] (800 at first), each measured at those edges and
  not searched further. Of a source: _REVERB_SEND_LEVEL in [0, 1],
  _OCCLUSION and _OBSTRUCTION in [-100, 0]; the roger beep and the
  distortion each have a switch (_ENABLE, off at first) and an _ON (on at
  first), both a single byte read and set, and the beep's _GAIN [-100, 20],
  _SENSITIVITY [0, 2] and _TYPE [0, 3], and the distortion's _MIX [0, 100]
  and _TYPE (taken as it comes), can be set only with the switch on --
  AL_INVALID_OPERATION otherwise, after the range is checked. Turning the
  beep on sets its gain to -23.23 dB. A value out of range is
  AL_INVALID_VALUE, a size short of the property AL_INVALID_OPERATION (and a
  read of a byte writes one byte and says so in the size), a property the
  object does not have, or a name that is no source, AL_INVALID_NAME, and no
  context 0xA002. Each context has its own. A preset is read as no property
  (AL_INVALID_NAME) and set as no data is (AL_INVALID_VALUE). The framework
  faults on a read with no data or no size, and on a source's set with no
  data; a listener's set with no data is AL_INVALID_VALUE. The room type,
  the distortion type and the reverb level it takes as they come, and it
  does not survive a negative room type: measured, each value in a process
  of its own, -1 leaves its IO thread spinning in the reverb's rendering and
  the next alcMakeContextCurrent waiting for it for ever, and -2 kills the
  process (SIGTRAP); 13, 14, 100 and 2147483647 are survived, as are a level
  of any finite value tried (to 1e30 either way) and a distortion type of any
  value tried (2147483647, its negative, 1000, -1, 22). A level that is not a
  finite number is answered -66743, its unit's refusal, and kept and read
  back all the same. **A deliberate departure:** the bridge refuses a room
  type outside the named ones (0 to 12) with AL_INVALID_VALUE, on both
  backends and before either is asked (`asaValueHangs` in `al_bridge.mm`),
  because the framework would hang -- and teardown makes the call that waits
  for ever, so one guest's set would stop the host. It also refuses, before
  either backend is asked, data or a size word with under a word of its
  region left, or in memory the guest may not write: the framework writes a
  word whatever room it is told of.
- AL_EXT_SOURCE_NOTIFICATIONS (alSourceAddNotification,
  alSourceRemoveNotification) takes any event number, needs no context and
  raises nothing for alGetError; a registration is answered 0, the same
  source, event, procedure and data again -50 (kAudio_ParamError), no
  procedure AL_INVALID_VALUE, and a name that is no source 0 with nothing
  kept. A source's registrations go when it is deleted.
- AL_EXT_SOURCE_SPATIALIZATION is named and no source property was found
  for it: alSourcei, alSourcef, alGetSourcei and alGetSourcef take the
  specification's properties and nothing else, searched over every number
  below 0x40000 and every 4-character code of lowercase letters.

Two answers are left unmatched, each a guest's mistake rather than its
way: an offset set to exactly the end of a playing source, which on the
framework is taken and sometimes leaves the source stopped before the mixer
has got there and sometimes playing again from the start; and a second set
on an initial queue after one to its very end, which the framework takes and
does not read back. And one is not measured: the offset of a queue of
buffers of different rates or formats, which the engine counts in the first
buffer's units.

Where macOS and the simulator differed it was a stop, pause or rewind made
within a few milliseconds of a play, before the framework's mixer thread had
taken the play up: there the simulator's unqueue handed the buffer back and
left it attached, and its rewind counted it unprocessed where macOS counted
it processed. Asked that soon, an unqueue from a paused source answered
nothing and no error on both, where once the pause has been taken up it is
AL_INVALID_OPERATION like a playing one. The harness waits a few mixer
periods after a play or a pause before it asks such a thing, and the engine
answers the settled case.

### A context destroyed after another was current

Apple's OpenAL puts a context's render notification on its device when the
context is made current, and takes it off only when that context is
followed by no context -- not when another context is made current in its
place. A context destroyed with its notification still there is freed under
it, and the device's IO thread writes into it at its next render
(`OALContext::ContextNotificationProc`, from the graph's render callback).
Measured with a standalone program on the framework under libgmalloc,
twenty rounds a case, a device with its first context current and a second
made:

| before the second is destroyed | |
|---|---|
| never made current | survives |
| no context current (with or without a pause), then the first again | survives |
| made current, then the first made current again ("visited") | faults |
| visited, then no context current for 30 ms, destroyed, the first again | faults |
| visited, then the first current for 300 ms | faults |
| visited, made current again, then no context, destroyed, the first again | survives |
| visited, then no context, the first and the second destroyed, the device closed | survives |

Without libgmalloc the write lands in whatever was given the freed memory
next, and the process dies a while later somewhere else: `m32run --aldiff`
did, about one run in fifty, once in the runtime's weak table, because its
script makes a second context current and destroys it. Any guest that does
the same -- a context made to try a device, a context per scene -- did it
on the framework backend too. The bridge itself made the sequence, even for
a context the guest never made current: it deletes a context's sources with
that context current before destroying it, and then went back to the one
that was current.

So `_alcDestroyContext` on the framework, when the context to destroy is
not the current one, makes it current only if it has sources to delete or
has been current before (`AlBridge::visited_contexts_`), and then makes no
context current, destroys it, and makes the context that was current
current again. What the guest reads afterwards is unchanged: the current
context, and the AL and ALC errors it had pending, which are read out first
and kept for it. The moment with no context current may cut what the
current context is playing for that long; a destroy is rare and a write
into freed memory on a real-time thread is not acceptable. The engine
backend (which has no such notification) and a switch the framework refuses
go the old way, and `IOS32_AL_DESTROY_DETACH=0` goes the old way always. A
context that is current when it is destroyed is not destroyed by either
framework, nor by the engine: it stays current (above, "What an iPhone 5
answered"), and the bridge hands the backend the destroy and, while the
context is still current after it, lets go of nothing -- it used to delete
the context's sources in it first and forget its token, and a guest that
went on in it had no sources, and could not make it current again. `m32run --alvisit`
runs the visited sequence through the bridge, and
`check_a_context_made_current_once_is_taken_off_its_device_before_it_goes`
runs it under libgmalloc both ways: twenty rounds survive, and the old way
dies by the signal -- measured: ten runs of one round and ten of three, all
dead by SIGSEGV, so three rounds are its margin.

### What the framework makes heard, and so the engine

`m32run IMAGE --classes 0 --alsound` (`core/host/m32run/probe_alsound.cpp`)
plays sound, which `--aldiff` does not: one script of scenes run on each
backend through an `AlBridge` of its own, a sine of known frequency in each,
heard on the framework through its output capturer (ALC_EXT_OUTPUT_CAPTURER)
and on the engine through a tap on its mixer's output (`alengine::TapStart`)
-- both after the listener's gain, both rendering in real time as they do for
a guest, neither in a manual rendering mode. Each scene prints the left and right
RMS in dBFS over the middle of what is heard, the dominant frequency, the onset
after the play, the length heard and the longest silence inside it,
`fw=... | eng=...`, and `DIFF` beyond a level of 0.6 dB (a side under -60
dBFS is silence on both), a frequency of 1%, a silence of 5 ms, a length of 25
ms or 3%, or an onset of 25 ms -- both start a source in the first render
after its play, so each is a fraction of a period after it as the play falls,
and the two differ by up to a period either way, and a render late or the
probe's thread kept between reading the mixer's time and the play adds whole
periods: two and a margin (when the engine's player nodes started 25 to 45 ms
after their play this was 60) -- and after the
scenes the median of the onsets over every scene heard on both, which the
check holds to within 3 ms of the framework's. A change made while
a scene plays is made once, by a latch. A scene that differs is heard again on
both backends once the script is through, and the second hearing is printed;
a scene in which the capturer was found full is heard again at once. The
buffers are mono and stereo, 8-bit, 16-bit and float, at 11025, 22050, 32000
and 44100 Hz, each a sine at half of full scale (-9.03 dBFS RMS; a stereo
one's right side at 0.7 of that, so that the dominant frequency is the left
side's). 62 scenes on each backend, 0.2 s each but where a pitch or a change
needs more: the check took 171 s with 103 scenes of 0.4 to 1.5 s, and takes
about 59 now. A source played beside a scene's, to show that one source does
not silence another, is a sine at another frequency: two of one frequency on
two nodes sum by their phase, which differs from start to start. A scene the
capturer is found full in a second time is named, and the check fails.

The machine makes no sound. Before anything is played the probe sets
`kAudioHardwarePropertyProcessIsAudible` to 0 on the system object -- the
process's own setting -- and reads it back, and plays nothing unless it reads
0; it reads it again before each scene and ends there if it does not read 0;
it touches no output device, no volume and no other process. The capturer and
the tap hear the mix all the same: the first scene says so, and so did a
standalone program before the probe existed (a centred 440 Hz sine at -9.03
dBFS captured at -12.06 a side by the capturer and at -9.03 by the tap, the
process inaudible). The capturer hands back frames at its mixer's rate whatever
rate it is prepared at -- 47.9 thousand a second prepared at 22050, 44100 or
48000: the mixer runs at the device's 48 kHz -- and keeps 4096 frames, 85 ms
(it reads 4096 from 100 ms on, however long it is left), so it is drained as a
scene goes.

Measured on macOS 26.7 at the framework's default rendering quality, through
the probe and through standalone programs (each distance case in a process of
its own; the programs and what they printed are kept with the stage's notes):

- **The rendering quality** is ALC_MAC_OSX_SPATIAL_RENDERING_QUALITY_LOW
  (`'rdlo'`), equal-power panning, by default (`alcMacOSXGetRenderingQuality`,
  asked of the framework itself; the bridge answers the guest's
  `_alcMacOSX*` calls on its own and never passes them on, so the framework
  stays at its default whatever a guest asks). iOS's is the same, measured in
  the simulator (below).
- **Which mixer.** The framework renders each source through a bus of a 3D
  mixer. On macOS it is the old 3D mixer (kAudioUnitSubType_3DMixer, `'3dmx'`,
  which the SDK marks unavailable on iOS): rendered offline -- no device -- its
  equal-power panning and its own distance curve are what the framework is
  heard to do, and `--alsound` holds the two together (`mixer/` lines). iOS's
  framework renders through the spatial mixer (kAudioUnitSubType_SpatialMixer,
  `'3dem'`, the iPhone's 3D mixer embedded renamed), and is not heard alike:
  see the next section.
- **A mono source** is panned by equal power from its azimuth in the
  listener's frame and nothing else: right is the listener's at x up, behind is
  folded to the front, and elevation is not heard (60 degrees up at the right
  is hard right; straight above is the middle). Each side ahead is at -3.01 dB.
  The azimuth reaches a side at 90 degrees: 15 is -4.32/-2.02 dB, 30
  -6.03/-1.26, 45 -8.36/-0.70, 60 -11.75/-0.31, 90 hard right, 135 as 45. A
  source relative to the listener is at the same offset from it in the world's
  axes, and its direction is in the world's axes too: turning the listener does
  not take it along -- relative (1, 0, 0) is hard right of a listener facing
  -z and ahead of one facing +x, and a relative source's cone pointed at a
  listener facing +x along the world's x is heard whole, along its own z at the
  outer gain.
- **A stereo source** is not placed at all: no pan, no distance, no cone, no
  Doppler shift. Its gain applies, held to one, and its pitch.
- **Gains.** A source's gain is held to one (2 and 4 are heard as 1, at a
  distance too: a gain of 4 at an inverse distance gain of 0.5 is 0.5);
  AL_MIN_GAIN and AL_MAX_GAIN change nothing (a gain of 0.1 with a minimum of
  0.5 is 0.1; a maximum of 0.25 holds nothing down). The listener's gain is not
  held: 2 is heard 6.02 dB louder, 0.5 6.02 dB quieter. A listener's gain of 0
  is refused by the mixer and the one before it stays, on macOS and on iOS
  alike; the bridge hands the framework 1e-7 for a guest's 0, which is
  silence, so through the bridge a guest's 0 is silent on the framework -- and
  on the engine, whose mixer takes a 0.
- **Distance**, with distance properties of the source's own, by model, d the
  distance and ref, max and rolloff the source's (measured with ref 2, rolloff
  0.5, max 10 and with ref 1, rolloff 2, max 20, at 0.25 to 2000):

  | model | heard | the OpenAL 1.1 formula |
  |---|---|---|
  | AL_NONE | 1 | 1 |
  | AL_INVERSE_DISTANCE, _CLAMPED | ref / (ref + rolloff (d' - ref)), d' = d held to [ref, max] | the same, d' = d unclamped (2/(2 + 0.5 x 13) = 0.235 at 15; heard 0.333) |
  | AL_LINEAR_DISTANCE, _CLAMPED | 1 - (d' - ref) / (max - ref) | 1 - rolloff (d' - ref) / (max - ref) (0.875 at 4 for rolloff 0.5; heard 0.75) |
  | AL_EXPONENT_DISTANCE, _CLAMPED | (d' / ref)^-rolloff | the same, d' unclamped |

  So every model holds the distance to [reference, maximum], clamped or not,
  and the linear ones take no rolloff. Measured: inverse ref 2 rolloff 0.5 at 4
  0.667, at 8 0.400, at 15 and 30 0.333; ref 1 rolloff 2 at 2 0.333, at 4
  0.143, at 30 0.0256 (held at 20); linear ref 2 max 10 at 4 0.75, at 8 0.25,
  at 15 silent; exponent ref 2 rolloff 0.5 at 4 0.707, at 15 0.447 (held at
  10); none 1 at every distance. The degenerate ones: a reference distance of
  0 is nothing quieter for the inverse and exponent models (the formula would
  be silence) while the linear ones go on from 0 (ref 0 max 10: 0.9 at 1, 0.6
  at 4); a maximum at or under the reference is nothing quieter for every
  model; a rolloff of 0 is nothing quieter for every model, the linear ones
  too.
- **Distance with the default properties** -- reference 1, rolloff 1, maximum
  1000, none set to anything else -- is not the formula on macOS. The framework
  leaves its mixer's own curve in place, and what that is depends on what the
  mixer's pooled buses were last told. In a new process whose context never
  changed its model: the old mixer's power law, 0.406 at 2, 0.165 at 4, 0.050
  at 10 and 0.0025 at 100 (d^-1.3); with the model set to AL_INVERSE_DISTANCE,
  or to it and back: nothing quieter at any distance; AL_EXPONENT_DISTANCE: a
  gain rising with distance, x2 at 2 and +11.5 dB from 10 on; after sources
  that had properties of their own, the formula. A property set to its default
  value changes nothing; any other value gives the formula at once. This is the
  common case -- a game that never sets them -- and the engine does not copy
  it: iOS's framework tells its mixer the formula's curve (below), and the
  engine applies the formula on both platforms. A known difference
  (`--alsound`'s `distance/the default properties, at 4`).
- **Cones** are the specification's, in gain: whole inside half the inner
  angle, the outer gain outside half the outer, a straight line between --
  inner 60, outer 120 and outer gain 0.25: 1 at 30 degrees, 0.625 at 45, 0.25
  from 60 on; an outer gain of 0 is silence; no direction, or 360 and 360, is
  no cone.
- **Pitch** is applied, as one rate with the Doppler shift, held to 0.01 to 8
  times the mixer's rate over the buffer's: a 44.1 kHz sound into the 48 kHz
  mixer from 0.0109 to 8.71 -- a pitch of 0 plays at 0.0109, 0.05 at 0.05, 10
  at 8.71; a 22050 Hz sound up to 17.4 (20 plays at 17.41). Nothing is refused
  above 1 or below; a negative pitch is AL_INVALID_VALUE, as `--aldiff` has it.
  The offsets move at the rate: 0.192 s 0.1 s into a pitch of 2, 0.048 s 0.1 s
  into 0.5, a 2 s sound at 4 stopped at 0.5 s, and 0.3 s at 1 then 0.3 s at 2
  read 0.917 s; a pitch changed while the source plays is heard and counted
  from then on.
- **The Doppler shift** is the specification's: with SS the speed of sound,
  DF the factor and vls and vss the listener's and the source's velocities
  along the line from the source to the listener, each held to SS/DF, the rate
  is (SS - DF vls) / (SS - DF vss). Measured at ten ahead: the source closing at
  a tenth of SS 1.111, going away 0.909; the listener closing 1.1, going away
  0.9; a factor of 2 or a speed of sound halved 1.25; a factor of 0 1; closing
  at 200 2.396; faster than sound held to the top of the range (8.71); going
  away faster than sound 0.462; across the line or both moving alike 1; with a
  pitch of 1.5, 1.667. The shift is held to 16: a pitch of 0.1 closing at 0.99
  of SS is heard at 1.6, not 10 -- as iOS's framework was logged to hold it
  (below). The listener's velocity counts for a source relative to
  it too (still and relative, ten ahead: 1.1 with the listener closing at a
  tenth, 0.9 going away, 1 moving across). AL_DOPPLER_VELOCITY changes
  nothing.
- **NaN and infinity.** The framework takes NaN for every float property of a
  source, the listener's gain, the Doppler factor and velocity and the speed of
  sound, without a word, and reads it back (`--aldiff`); and a source's
  velocity and direction, and the listener's velocity, by `alSource3f`,
  `alSourcefv`, `alListener3f` and `alListenerfv` (a NaN in a source's or
  the listener's position, or in the listener's orientation, is not taken:
  above); a cone outer gain of
  NaN is dropped, as one past one is. Heard: a NaN gain is silence, and the
  source beside it is heard; a NaN reference or maximum distance is silence
  and a NaN rolloff nothing quieter, the linear model's too, which otherwise
  takes no rolloff; a NaN cone outer angle is whole inside
  half the inner angle and silence outside it, a NaN inner one the outer gain
  outside half the outer and silence inside it -- the specification's
  comparisons made with NaN; a NaN pitch, an infinite one -- whatever the
  Doppler shift, the engine has it -- a NaN Doppler
  factor or speed of sound are heard at the source's own rate (and so,
  inferred and not heard, is a NaN velocity, the listener's or a source's,
  and a NaN direction is no cone); a NaN or
  infinite listener's gain leaves the one before it; AL_MIN_GAIN and
  AL_MAX_GAIN NaN change nothing, as they change nothing anyway. The engine
  hands its mixer no NaN: what is heard is always a number.

The engine is held to all of it. Of 62 scenes, one differs, written down with
its reason in `tests/checks/audio.py`: the default distance properties above.
Until stage 5b three did: a pitch under 1/32, which the varispeed went no
slower than, where macOS's framework's resampler goes to 0.0109, so a pitch of
0 was heard three times too high on a Mac; and a source's first rate other than
one while it played, a silence of 25 to 45 ms on the engine; and the scene at
1/32 was let off its onset, 50 to 75 ms late through its varispeed. The
mixer reads a buffer at any step a law allows and starts every source in the
next render: the onsets' medians over the 57 scenes heard on both were 0.3 ms
on the framework and 0.0 on the engine, each scene within a period of the
other's (they were 1.1 and 33).

### What iOS's framework makes heard

Measured in the iOS 27.2 simulator without a sound: every buffer handed to
OpenAL all zero bytes; every AudioUnit, AUGraph and AudioComponent call the
framework made logged by an interposer (a `__DATA,__interpose` dylib, each
call's return address in OpenAL.framework); and the spatial mixer then
configured as logged and rendered offline, and an AVAudioEngine in its offline
manual rendering mode -- 968 scenes. The framework builds an AUGraph of
RemoteIO and the spatial mixer, 32 input buses: bus 0 stereo with stereo
pass-through, buses 1 to 31 mono with equal-power panning, each 16-bit at the
buffer's own rate, the output 44.1 kHz (alcMacOSXGetMixerOutputRate answers
44100; RemoteIO's hardware side was 48 kHz there). The rendering quality is
`'rdlo'` by default and sets equal-power panning (`'rqhi'` HRTF, `'hdph'`
spherical head). Per source it tells the mixer the true azimuth and elevation
in the listener's frame in degrees (behind not folded; the elevation from its
sine, the height over the length, in floats, so exactly 90 wherever the length
rounds to the height and straight down -89.9999847, never -90), the distance
(the reference distance under AL_NONE),
the gain in dB -- the source's held to one, times the cone -- AL_MIN_GAIN,
AL_MAX_GAIN held to one, the pitch times the specification's Doppler shift as
the rate (the shift held to 16, as on macOS: logged, 0.9 of SS is 10 times
the pitch, 0.9375 to 1.01 of it 16 times, a factor of 5.1 as 1, and with
the listener closing too -- 0.9 and 0.9 of SS, or 0.5 and 0.95, 16 times,
where the source's speed held short of SS would be 19 and 24 -- so it is the
shift that is held, not a velocity; 1 for stereo), DistanceParams
{ref, max, A} with A the inverse formula's attenuation at the maximum, 20
log10((ref + rolloff (max - ref)) / ref), for every model, and the model's
curve; and the listener's gain as the output's gain in dB. What the mixer
makes of that, against macOS:

| | macOS (old 3D mixer) | iOS (spatial mixer) |
|---|---|---|
| a mono source reaches a side at | 90 degrees of azimuth | 45 (15 is -6.02/-1.25, 30 -11.74/-0.30) |
| straight up / down | the middle | up: hard left, wherever the length rounds to the height (a horizontal part up to some 3.5e-4 of it; the mixer does it at exactly 90 only), for a pitched, rolled or turned listener too (below); down: by the azimuth, as anywhere (the middle exactly below) |
| closer than the reference distance | fully panned | drawn to the middle: sides (1 - w) panned + w x 0.7071, w = 1 - d/ref (ref 1, azimuth 90: at 0.5 -9.03/-1.38, at 0.1 -3.93/-2.66) |
| inverse model | the formula, held to [ref, max] | the same while A <= 120 dB; FLT_MAX as the maximum is nothing quieter |
| linear model | 1 - (d'-ref)/(max-ref), to silence | 1 - (1 - gmax)(d'-ref)/(max-ref), ending at gmax = 10^(-A/20) |
| exponent model | (d'/ref)^-rolloff | (d'/ref)^-k, k = A / (20 log10(max/ref)) |
| default distance properties | the mixer's leftovers (above) | the formula |
| AL_MIN_GAIN, AL_MAX_GAIN | not applied | applied to the gain times the distance and the cone, the maximum last, stereo too |
| the rate | 0.01 to 8 x mixer rate / buffer rate | 0.1 to 10, whatever the rates |

with d' the distance held to [ref, min(max, 10000)] and A held to 120 dB. The
same elsewhere: the gain held to one, the cone, the Doppler shift, relative
sources, stereo pass-through, the listener's gain.

The engine hears a source by iOS's law on iOS and by macOS's on a Mac
(`iosLaw()` in `al_engine.mm`); the probe can choose iOS's on a Mac
(`alengine::SetIOSLawForTesting`, which nothing else calls). `--alsound` holds
the iOS law there two ways: through the engine's tap at three azimuths against
the spatial mixer rendered offline (`ios law/` lines), and as arithmetic
(`alengine::HeardForTesting`, each side's gain and the rate) in 83 scenes --
the pan, inside the reference distance, straight up and down and just off
them, tilted listeners, every model, the gain bounds, the cone, the rate's
ends, the shift held to 16, the speed of sound in floats, stereo, the
listener's gain, NaN and infinity -- against the same unit on the Mac
configured as the simulator's log says iOS's OpenAL configures it and
rendered offline (`ios/` lines; for the tilted listeners, with the azimuth and
elevation the log has). They agree in all 83, and the Mac's spatial mixer
gives the simulator's numbers (the check writes five of them down).

A source exactly along a tilted listener's up vector, logged in the
simulator (`m13_edges.txt`, `m13_tilt2.txt`, `m13_tilt3.txt`): the framework
hands the mixer 90 for a listener pitched up 30, down 20 or 50, up 60 or 89,
rolled 20, and pitched 30 and turned 40, wherever the length rounds to the
height -- what the engine works out too. Not matched, and not understood:
the same listener rolled 20 with the source at three times its up is handed
89.98 (its own rounding; the engine puts it hard left), and a listener pitched
and turned more than 90 degrees -- pitched 30 or down 50 and turned -110 or
150 -- is handed an elevation of 0 for a source along its up, as is one turned
-110 for a source at (-0, 1, 0), where (0, 2, 0) is 90; listeners facing the
back half, unpitched, have their sources at the right, ahead and above where
they should be.

NaN on iOS, logged in the simulator (`m13_nan.txt` with the stage's
programs): the mixer refuses a NaN or infinite rate, AL_MIN_GAIN, AL_MAX_GAIN
or listener's gain (-66743), what it had before staying -- a NaN or infinite
pitch is heard at the rate the bus had, one for a new one, and the engine
hears it at one; a NaN cone outer gain is dropped; a NaN reference, rolloff or
maximum distance is handed on with an attenuation of 0, and an infinite
maximum with an infinite one, and the mixer makes nothing quieter of either
(rendered offline) -- where macOS's framework makes silence of a NaN
reference or maximum. The engine follows each platform's.

Measured on iOS and not copied: a gain of 0, a NaN gain, or a cone's gain
outside it of 0 or NaN (a NaN cone angle), makes the framework set no gain at
all, and the bus keeps the gain it was last told -- heard, in the offline
render of the logged settings, at that gain. The framework's own render
callback is still pulled, and whether it hands the mixer silence there cannot
be told with all-zero buffers: a device, playing a sound at a gain of 0,
settles it. The engine is silent there -- or, by iOS's law, at AL_MIN_GAIN if
that is above 0, as it holds any other gain.

Not measured: a device -- its mixer's output type (the simulator's is
external speakers; equal-power panning measured the same for the three types)
and its mixer's rate (it may follow the hardware), and that its AudioToolbox
draws the near field, puts straight up hard left and holds A at 120 dB as the
simulator's does; 8-bit buffers on iOS (all-zero unsigned bytes are a click,
so none was handed over; the framework sets the bus to the buffer's format,
and the parameters should not depend on it); HRTF quality offline (the
simulator's mixer cannot open its HRTF files); a reference distance of 0 and
AL_MIN_GAIN above 1 on iOS.

### How the engine makes it heard

Every playing source is a voice of one mixer of the engine's own
(`rust/crates/ios32-almix`, called through `core/include/ios32/rust/almix.h`),
and every voice is read and mixed into the output inside each render cycle by
one AVAudioSourceNode connected straight to the engine's output node, in the
hardware's format -- its rate, two channels, float, a buffer a channel -- so
that nothing stands between the mixer and the output: no main mixer (it is
never touched, so never made) and no converter. That is how Apple's OpenAL is
built: one mixer pulled by the output unit, each source an input of it (iOS's
is a 32-bus spatial mixer feeding RemoteIO, measured in the simulator). It
replaced one AVAudioPlayerNode a source, through an AVAudioUnitVarispeed of its
own for a rate other than one, which could not meet what the engine is for: a
node started 25 to 45 ms after its play, where the framework starts in the
next render; 64 running varispeeds cost a third of a core; every alBufferData
was an AVAudioConverter, 22 to 80 microseconds against the framework's 0.1 to
3; a source's first rate other than one cost a gap of 25 to 45 ms; and an
engine the system stopped flushed every schedule (stage 5b of making the
engine the default).

`al_engine.mm` decides what every call answers -- states, errors, offsets,
queues, contexts, Apple's extensions, the system's events -- and what each
source should sound like (`heardOf`, by macOS's law or iOS's); the mixer does
the rest. Its design, in `rust/crates/ios32-almix/src/lib.rs` at length:

- **Two sides.** The API side is OpenAL's, one thread at a time under this
  file's lock. The render side is the output unit's real-time thread, and
  never allocates, frees, locks a lock another thread can hold, sends a
  message, logs or waits.
- **Commands**, API to render, through a ring of fixed size (16384): start a
  voice with a queue, give it its queue as it now stands, seek it, pause it
  (falling silent, then standing where the API side said it stood), resume it,
  loop it or not, let it go. Applied at the start of the next render, in
  order: until then a voice says what it said, which is how the framework
  answers -- a seek is taken up at its mixer's next period, the old offset read
  until then, and a buffer the seek passed is not processed until then.
- **Parameters**, API to render, two atomic words a voice -- its two gains,
  its rate and its first buffer's rate -- the latest read at a render's start.
  A position, gain or pitch set every frame for every source is arithmetic and
  two stores.
- **What a voice says**, render to API, under a sequence count a voice: which
  play of its source it is, playing, paused or played out, the entry of its
  queue it is on and the frame in it -- written at the end of each render.
  A source's offsets and processed count are worked out from that and its
  queue; until a voice says its source's latest play, the play has not been
  taken up and the source stands at its start.
- **Lifetimes.** A queue a command replaced, a voice let go, a buffer's sound
  given back: each is put by on the API side with the number of the last
  command sent, and freed there once the render side says it is done with
  everything up to that number -- after the render that applied the command
  has ended, and after any fade the command began is over. Nothing the render
  side may read is freed under it, and nothing is freed on it.
- **When nothing renders** -- the engine stopped by the system, or not yet
  started -- the API side applies the commands itself (`handed()` in
  `al_engine.mm`, the mixer's pump), with no time passing: a source played,
  seeked, paused or stopped meanwhile stands where that put it. Who holds the
  render side's state is one flag: a render takes it with one compare-and-swap
  and, finding it taken, renders silence for that cycle; a pump takes it and
  waits while a render holds it -- and a pump is made only when nothing is
  rendering, so neither waits in practice. A full ring -- 16384 commands
  within one render -- is waited out for as long as renders come; only once
  none has come for a quarter second, past any device's period, does the API
  side take the commands itself as a pump would, every fade over at once.
- **The hook for notifications**: the render side also tells, through a
  second ring, each buffer processed, each lap of a looping queue and each
  voice played out -- what delivering AL_EXT_SOURCE_NOTIFICATIONS (stage 5c)
  will read. Nothing reads it yet.

A voice is its queue of buffers, the entry it is on, a place in it in fixed
point -- 32 bits of frame and 32 of fraction, so that a loop wraps on its
sample and an offset is the frame the mixer is on however long a sound plays
-- a step of the rate times the first buffer's rate over the output's, and
two gains. It renders in runs that end at a buffer's end or a ramp's end, with
nothing decided a sample: each run's input -- the buffer's samples, widened
from eight or sixteen bits as they are read, the frame before it from the
buffer before and the two after it from the next (or the loop's head) -- is
read into a contiguous run of floats and resampled by a four-point
Catmull-Rom cubic, four samples at a time with NEON (each sample's four taps
are four floats in a row, loaded as one vector and turned so that each tap is a
vector of the four samples'; NEON has no gather), or, at a step of exactly one
with no fraction, not resampled at all; and added into both sides under gains
that are constant or a straight line, a mono buffer into both with two gains,
a stereo one each side into its own -- loops the compiler vectorises (read in the
linked library with objdump: NEON's `fmul.4s` and `fadd.4s`, sixteen-bit samples
widened four at a time). A paused, played-out or idle voice costs
nothing. The render sets the floating-point control register's flush to zero
for itself and puts it back.

- **Buffers** are the guest's samples as they came, eight-bit, sixteen-bit or
  float, at their own rate, copied once: alBufferData is that copy. Measured
  (`ios32-almix`'s `bench_buffer_data`): a sixteen-bit store copied takes 0.2
  to 0.5 microseconds for a small buffer and 2.7 for a second of stereo, a
  float one made with vDSP_vflt16 and vDSP_vsmul 1.0 to 1.6, and 14; and
  mixing from the sixteen-bit store costs no more than from a float one (469
  against 481 ns a voice a render of 512 frames, 64 voices). So sixteen bits,
  and no Accelerate in the library. vDSP_vsma for a constant gain was slower
  than the loop the compiler vectorised (47 to 77 ns for 512 frames into both
  sides against 56 to 61; a ramped gain is four lanes of multiply-adds, 137 to
  148 ns for a stereo run against vDSP_vrampmul2's 100 to 136 with its sums
  after it, and clearing is 18 ns either way).
- **Looping.** A looping source goes round at the end of its queue: a static
  source's one buffer on its sample, a stream's whole queue, processed buffers
  included -- AL_BUFFERS_PROCESSED back to 0 at each lap's head, the offsets
  within the lap; a buffer queued while it loops joins the lap in progress;
  looping turned off finishes the lap and stops; and while it loops nothing
  can be taken back from a playing or paused queue (AL_INVALID_OPERATION):
  all measured on macOS 26.7 and in the iOS simulator, alike.
- **Processed** buffers are counted the render the mixer passes their end in,
  and an entry nothing of is heard -- the null buffer, a buffer of a rate of
  zero or less, under a frame -- is passed over at once, counted processed,
  its length in the offsets.
- **Mixed formats.** Every buffer of a queue is read at the first buffer's
  rate, as both frameworks play it (measured: a 44.1 kHz buffer behind a
  22050 Hz one is heard at half its frequency and twice its length, on macOS
  and in the iOS simulator). A buffer of another channel count is heard in its
  own channels; macOS's framework reads its bytes in the first buffer's layout
  and iOS's counts it in its own frames, and the engine copies neither (a known
  difference, which no guest is known to depend on).
- **Ramps.** A gain, a pan or a rate changed goes there in a straight line
  over 3 ms; a pause, a stop, a rewind, a delete, a context going out and a
  restart's old sound fall silent in a straight line over 10.7 ms, 512 frames
  at 48 kHz, as macOS's framework does (below) -- immediate only for a voice
  nothing of was ever rendered since its start, so that a seek told with a
  stop before one render still falls; and a resume, a context coming back, a
  start part way into a sound and a voice the engine was stopped under, or
  sought while nothing rendered, come in over 3 ms. A start from a sound's
  beginning is not ramped: the framework plays a sound's first sample as it
  is, and the onset is its own. A new output rate is not ramped either: every
  voice's step goes to the new rate's at once, the pitch kept.
  What the framework does at a stop, measured through its output capturer
  (`m40_bench.txt` with the stage's notes): a 1 kHz sine stopped, paused or
  deleted falls from full to silence in a straight line over some 512 frames
  at 48 kHz, its mixer's period, with no step larger than the sine's own (0.98
  to 1.00 times it, fifteen plays). A master gain (the listener's) changed
  while nothing is heard is taken at once, so that a sound played just after
  it does not begin under the old one.
- **The rate's range** is each law's, and nothing else's: the mixer reads a
  buffer at any step from a thousandth of a frame to 32 frames a frame, so
  macOS's 0.01 to 8 times its mixer's rate over the buffer's and iOS's 0.1 to
  10 are heard whole (the varispeed went no slower than 1/32).
- **Voices.** 256 of them: a voice falling silent after a stop and the one
  started in its place each have one. The limit on what a context plays at
  once is the framework's, kept in one place (`mayPlay`): on macOS 64, mono and
  stereo alike; on iOS 31 mono and 32 in all, its mixer's buses (measured in the
  27.2 simulator). A play past it answers -1 and leaves the source as it was,
  never started later, taking no other's voice -- and so does a play with
  none of the 256 free (plays again within one render, each leaving its last
  voice falling silent), a playing source playing on; a paused source holds its
  voice, and a stop, a rewind, a delete or its end gives it back (`--aldiff`'s
  `limit/` steps, the same on both). iOS's framework never turns a bus that took
  a stereo source back to mono, so that once 32 stereo sources have played no
  mono one plays again; the engine does not copy that. And macOS's framework
  gives a stopped source's voice back as its mixer takes the stop up, so a play
  past the limit made in the same moment as a stop is refused there; the engine
  gives it back at once.

What it costs, measured on this Mac (an M-series MacBook, macOS 26.7, the
output 48 kHz and 512 frames a render), the process inaudible:

| | the per-node engine (41ebc9b) | the mixer | the framework |
|---|---|---|---|
| 64 sources: mixed rates (11025 to 48000 Hz), pitches 0.5 to 2, places, a quarter stereo -- the process, a core | 29.4 to 30.4% | 2.4% | 5.8 to 6.2% |
| ...32 of them | 19.7 to 20.4% | 1.3 to 1.5% | 3.1 to 3.3% |
| ...8 of them | 4.9 to 5.2% | 0.6 to 0.7% | 1.2% |
| ...none, the engine started | 0.3 to 0.4% | 0.2% | 0.4 to 0.5% |
| 64 sources of one rate, placed: 22050, 44100, 48000 Hz | 33.7 to 34.4% each | 1.9%, 2.0%, 0.8 to 0.9% | 5.2 to 5.4%, 5.5 to 5.8%, 2.7% |
| the IO thread a source a render of 512 frames, among 64 / 32 / 8 / 1 | 51 / 68 / 70 / 52 µs | 4.0 / 4.5 / 9.5 / 35 µs | 10.4 / 10.8 / 15.8 / 61 µs |
| alBufferData: 0.1 s mono 16-bit 22050 Hz; 4096 frames mono; 1 s stereo 44.1 kHz | 32.8; 22.1; 79.8 µs | 0.14; 0.49; 14.7 µs | 0.09; 0.35; 13.8 µs |
| the onset after a play: the median (mean, most) of thirty | 32 ms (the stage's `m22_start`; `--alsound`'s mean, 33) | 0.0 ms (1.4, 10.7) | 0.4 ms (0.7, 11.0) |
| ...after a resume | 25 to 45 ms, the node's start | 0.0 ms (0.0, 0.1) | 0.4 ms (0.4, 0.5) |

(`m40_bench` and `m40_bench_before` with the stage's notes: the engine called
directly, without the bridge; the per-node engine is the same program built
with `41ebc9b`'s `al_engine.mm`. A source a render is the IO thread's CPU over
the sources, so the thread's own cost, which does not grow with them, is in
it: the less the sources, the more it weighs.)

A render of 512 frames (its data hot, `ios32-almix`'s
`bench_render_by_voices`, called on the test's own thread): 741 ns for one
voice, and a voice 469 ns among 8, 460 among 32 and 469 among 64 -- 0.28% of a
core. No cliff at any place, rate or pitch: 64 voices at 48 kHz and one, which
is no resampling, 145 ns a voice; at a pitch of 0.01, 361; at a step of 8, 581
-- where the per-node engine cost 34% of a core for 64 sources at 44.1 kHz
placed at 45 degrees and 2% elsewhere, never explained.

The host, measured against a raw AudioUnit and against AVAudioEngine's own
mixer (`m41_hosts`, for measurement only; the stage's notes):

| | A: AVAudioEngine, one source node to the output (shipped) | B: a raw AUHAL output unit | C: AVAudioEngine's mixer, a source node a source |
|---|---|---|---|
| 32 sources, the IO thread | 1.4% | 1.2 to 1.3% | 2.2% |
| 64 sources | 2.3 to 2.4% | 2.2 to 2.3% | 4.5 to 4.9% |
| frames rendered between a play and its sound, thirty plays | 0 | 0 | 0 |
| a play to when its sound is due at the output: min / median / max | 12.2 / 19.0 / 22.3 ms | 12.2 / 16.0 / 22.6 ms | 12.2 / 17.4 / 22.5 ms |
| a node attached and connected while it runs | | | 2.4 to 3.8 ms a call; no render late (the longest gap between two renders 10.8 ms, as with none) |

So the single source node ships. The raw unit costs the same, within a tenth of
a percent of a core, and starts a sound in the same render -- when the sound is
due at the output moves by where the play falls in the period, 12 to 22 ms on
each, and the medians of thirty plays with it -- and would have to do again what
AVAudioEngine does for the session, the route and the media services reset.
AVAudioEngine's own mixer costs twice the CPU for the same sources, and a node
made, attached and connected for each. In the iOS 27.2 simulator, every sound
all zero bytes so that only silence reaches an output (`m43_sim_hosts`), the
same: AVAudioEngine's source node against a raw RemoteIO unit, 1.3 to 1.4%
against 1.3% of a core for 32 voices and 2.3% each for 64, a sound in the
render after its start on both, and due at the output 12.2 to 22.7 ms after
it.

### What the engine does and does not do

It plays static and queued buffers: a queue in order, each buffer counted
processed as the mixer passes its end, and a stream that has played its last
buffer AL_STOPPED, as its voice says when the source is next asked about. A
looping source goes round as the framework's does, a queue whole (above).
AL_LOOPING changed while a source plays takes effect without a break: on, it
goes round at the end of what it is in; off, it finishes the lap and stops.
The listener's gain is the mixer's master gain, applied once. Positions,
velocities, directions, the orientation, the distance model, the Doppler
factor and velocity and the speed of sound are kept and read back, and what
the framework makes of them is heard -- the place, the distance, the cone, the
pitch and the Doppler shift; see the three sections before this one, and for
iOS "What iOS's framework makes heard". (What was heard of a position before
stage 5a was a pan alone, the sine of the source's direction across the
listener's right, nothing quieter for being far, the pitch kept and not
applied, a centred mono source 3 dB louder than the framework's and a source's
gain held to AL_MIN_GAIN and AL_MAX_GAIN, which the framework does not apply.)
A buffer with nothing to play (no rate, under a frame) is an entry the mixer
passes over at once, so a stream behind it keeps its order. A source that
cannot be heard -- the engine will not start, for no reason the system gave --
is stopped at once with every buffer processed, from a pause as from anywhere
else; nothing is raised into the guest. Everything made with alloc is released
-- the build is without ARC -- and every entry point holds an autorelease pool.

The offsets are where the mixer is: the entry its voice is on and the frame in
it, as of its last render, in the queue's frames from its head, brought to the
unit asked for in the first buffer's. They move once a render, a render's
frames each time, as the framework's move once a period of its mixer; a paused
source stands at the place answered when it was paused; a seek is the voice
told to go there from the next render, and keeps nothing: six thousand seeks
of a playing source keep nothing (the per-node engine cut a buffer for each
and kept 0.4 to 0.8 MB over the first two thousand), and a seek every frame
for a second keeps the offset with the clock. `m32run --almix` (below) holds
them to the frame at 512, 1024 and 2048 frames a render: a phone's IO period is
1024 frames at 48 kHz (21.3 ms, measured on one), where the per-node engine's
nodes started so late that its offsets read behind the clock in 15 steps of the
in-app `--aldiff` (see "The same script in the app").

Sources belong to their context, a context destroyed takes its own and no
other's, and the listener, distance model, Doppler and speed of sound are
each context's; the mixer's master gain is the current context's listener
gain. The sources of a context that stops being current are held -- their
voices falling silent and standing where they are, AL_PLAYING all the same --
and come back in from there when it is current again, so that, as on the
framework, only the current context is heard; with none current none is, and
the gain is left as it was. A context that is not current is destroyed
without being made current first (the bridge did, to delete its sources in
it, and every playing source of the current context was held and played again
around it: a gap of some 25 ms); the current one is not destroyed at all, and
stays current with its sources, as on the framework. Sources and buffers are
named from one count from 2400, started again for each session (above,
"What an iPhone 5 answered"), and a context keeps the attribute list it was
made with for alcGetIntegerv.
ALC_EXT_ASA's properties are kept for each context's listener and each
source and read back, as the framework answers them; none of it is heard.
A notification's registration is kept and answered for and never
delivered: the guest's procedure is not called, on either backend -- on the
framework the registration is the framework's own, with a procedure of the
bridge's that does nothing in place of the guest's. A guest that waits on a
notification for a source to stop waits for ever; one that also polls
AL_SOURCE_STATE does not.
alcGetIntegerv, the extension and enum-value queries and the buffer getters
answer as the framework does, the tables taken from it and kept in
`al_engine.mm` -- the libc bridge's alGetString and alcGetString answer
their lists from the same tables on either backend, so a guest reads the
extensions it is told are there. A device closes with everything on it, and
closes again.

alcSuspendContext and alcProcessContext leave what is heard as it is, as
on the framework; suspend used to pause the whole engine, so a guest that
suspends around each frame's updates, as the specification suggests, heard
nothing, and process started nothing again. What the system does to audio
the engine survives: see the next section.

`m32run IMAGE --classes 0 --almix` (`core/host/m32run/probe_almix.cpp`) renders
the engine offline: made in AVAudioEngine's manual rendering mode
(`alengine::SetManualRenderingForTesting`), nothing reaches a device, and every
frame is rendered when the probe asks, through the engine's own graph -- the
source node, the output node -- so what the guest's calls make of it, through
the bridge, is read sample for sample, at 512, 1024 and 2048 frames a render: a
source starts in the first frame of the render after its play; a stereo
sound at the output's rate and a gain of one is its own samples, exactly;
AL_SAMPLE_OFFSET is a render's frames on each render, at the output's rate and
at half of it; a looping sound wraps on its sample and its offset goes round
with it; a stream counts each buffer processed in the render its end is passed
in, and stops after the last; a looping queue goes round whole, processed and
offset within the lap; a queue of mono 16-bit at 48 kHz, stereo 16-bit at 24
kHz and mono 8-bit at 12 kHz plays all three at the first's rate, each in its
own channels; a play is not ramped in (a cosine's first frame is its peak); a
stop, a pause, a resume -- on from where it paused -- and a delete in the
middle of a sine, a seek told with a stop or a pause before one render, and
the engine stopped and started again by a change of configuration or of
format, leave no step larger than the sine's own (a restart, two sines
falling and rising, no step larger than twice that); a play again with no
voice free answers -1 and the source plays on, and stops when it ends; and a
seek is read as the old offset until the next render and lands on its frame.
`check_the_engine_renders_offline_sample_for_sample` holds every answer.

Not yet, each a later unit of the work: delivering source notifications (the
mixer's events are the hook); more than one device (a second alcOpenDevice is
the same device here, on a Mac); and iOS's sizing its buses by
ALC_MONO_SOURCES and ALC_STEREO_SOURCES, which a context's attribute list
names -- the list itself is kept and read back, as the framework reads it
(above, "What the framework answers": `{ALC_MONO_SOURCES 4,
ALC_STEREO_SOURCES 2}` is `4112 4 4113 2 4103 48000 0`).

### What the system does to audio

An interruption -- a call, Siri, an alarm, another app taking the session
-- stops the engine's I/O, and a change of route or format -- headphones,
Bluetooth, an AirPlay rate -- stops the engine and posts
AVAudioEngineConfigurationChangeNotification; Apple's header says the engine
stops itself then, its nodes left attached and connected, and that an
output-only chain need not be connected again for a new rate, the output
node converting. The media services reset leaves every object of the
engine's dead. And the background is where the system stops an app's audio
anyway: the launcher declares no UIBackgroundModes (neither ios32/Info.plist
nor an INFOPLIST_KEY_ in the project; it was decided against background
audio), so it is suspended there a few seconds after it leaves. (A
standalone app has the modes its own `Info.plist` declares, and one that
declares `audio` goes on under the playback categories, as it did on a device:
`heardInTheBackground`.)
None of it was handled: the engine never started again, so a Bluetooth
connect silenced a guest for good.

What a stop does to a player node's schedule, measured on macOS 26.7 with a
standalone program (four half-second buffers scheduled with each kind of
completion handler, the stop 0.7 s in):

| | the handlers | the node | after `start` |
|---|---|---|---|
| `-[AVAudioEngine stop]` | every one called, every type: played-back at once, the legacy one within 300 ms | says it plays; render time nil | plays on its clock, from the stop, with nothing to play |
| `-[AVAudioEngine pause]` | none | says it plays; render time nil | goes on from where it was, its buffers with it |
| `stop` with the node paused before | every one called | render time nil | nothing to play |
| `-[AVAudioPlayerNode stop]` | every one called | player time nil | its clock from zero |

So, while every source was a player node of its own, a stop read as every
queued buffer processed, a stream AL_STOPPED and a guest's refill loop ended,
and the engine took every source off its node where it stood and handed it
back from there once it ran again (stage 4's `unschedule` and `revive`, its
place carried on by the host's clock while the node's render time was nil).
Since stage 5b nothing is scheduled on a node: every source is a voice of the
engine's own mixer, read inside each render, and an engine stopped -- however
it is stopped -- simply stops calling the render, so every voice stands where
the mixer last had it, exactly. Its state is the guest's: AL_PLAYING stays
AL_PLAYING, its offset where it stood and its AL_BUFFERS_PROCESSED as they
were -- what the framework's sources answer while the system has stopped its
graph, reasoned from how it works rather than measured on iOS: a source moves,
and is found played out, only as the mixer renders it. When the engine runs
again the voices go on from there, coming in over 3 ms: every path that stops
the engine has the mixer take up what it was told once nothing renders, which
marks each voice that was being heard to come in from silence (`--almix`'s
"after a change of configuration" and "of format"). Meanwhile a play, a
pause, a stop, a rewind, a seek, a queue or an unqueue are told to the mixer
and taken up at once, nothing rendering, so a source played meanwhile is
AL_PLAYING at its beginning and heard from there, and a seek made just before
the background stands at its target.

The engine is found stopped in two ways, whichever comes first: a
notification, and any question about a source, which finds the engine not
running though this file started it. What starts the
engine again:

| event | delivered on | the engine |
|---|---|---|
| an interruption begins | AVAudioSession's thread | engine paused, every source standing where it was; held until it ends. One told before the guest took its session back and answered after it is over, and not answered |
| an interruption ends, saying to resume | the same | started, the sources heard on, whatever the guest did; a refused start leaves the session awaited and is retried by the engine |
| an interruption ends, not saying to resume | the same | the session awaits the guest: its taking of the session, the app's next return, or a DidBecomeActive with no other audio starts it -- the session the beginning was answered in, with an engine to stop, and no other: an end told after that guest has gone is not the next one's to await; a new session forgets it |
| the guest takes its session back | the guest's | started at once -- AudioSessionSetActive(true), AudioSessionSetActiveWithFlags (hand-written now; it was a generated pass-through), and -[AVAudioSession setActive:YES error:] and -setActive:withOptions:error:, seen after the ordinary send -- the guest's categories and overrides calling super included -- has answered YES |
| alcMakeContextCurrent, alcProcessContext, a play | the guest's | started if nothing holds it (below) |
| a change of configuration | an internal queue of AVFAudio's | started again, the source node made again at the hardware's rate first if that moved; until a start is taken, a refused one is tried once more with the source node made again, now or after an interruption |
| the media services reset | the session's | a new engine and source node, started; the mixer's voices go on from where they stood; nothing asked of the old engine but to stop |
| the background | the main thread | engine paused, every source standing where the mixer had it |
| WillEnterForeground | the main thread | started; any interruption over |
| DidBecomeActive, no other app's audio to stop | the main thread | the same |
| DidBecomeActive over another app's audio | the main thread | nothing started, by it, by a guest's question, or by the engine's own retry of an earlier end, which is dropped: the user may have started their music from Control Center, which interrupted the guest, and a start would stop it -- "over" meaning some is playing that wants others silenced (secondaryAudioShouldBeSilencedHint) and the guest's session would not mix with it, read on the engine's queue |
| a stop nothing announces | (found by a question) | started at a question once half a second has passed for a notice |
| a forced start refused | (the engine's queue) | tried again by the engine itself, 0.5, 1, 2 and 4 s later and every 4 s after, as the end it retries (forced) or as anything else (the session's say kept); stale at an interruption's beginning, the background or the device's close |

Who may start it: nothing while an interruption lasts, in the background, or
while the session awaits the guest. Otherwise the system's answers and the
guest's taking of its session start it whenever they can, and anything else
-- a play, alcMakeContextCurrent, alcProcessContext, a question that finds
the engine stopped -- not within half a second (`start_hold`) of a refused
start or of a stop found before the system's notice of it was answered: a
guest's poll would otherwise start the engine over Siri or a call in the
moment before the interruption's beginning is answered, or before a change of
configuration is, and a guest calling alcProcessContext every frame would ask
the audio server sixty times a second for what it had just refused. A forced
start that is refused the engine tries again by itself, so a guest whose
looping music is never asked about is not silent until its next sound effect.
The session awaited is the guest's, and a new session starts without it; an
interruption the system has not ended, and the background, are the process's
and stay. A source made to wait -- by a stall, or by a play while the session
is held, with nothing else stalled (a device closed in the guest's own
listener and opened again in its end, before the engine's answer to it) --
always marks the engine stalled, so the next answer starts it: such a play was
once left AL_PLAYING at offset 0 for good. If the engine stops again just after
it is started -- a second change of configuration, as a Bluetooth connect
often brings -- the sources wait, AL_PLAYING, for the next answer. A change of
configuration is told by the number of the engine it came for. On the media
services reset the old engine is asked only to stop, inside a catch, and the
new one and its source node are made; the mixer is not the engine's, and its
voices go on from where they stood.

Each observer only queues its answer on the engine's own serial queue
(`systemQueue`), where it is answered under the lock any OpenAL call takes:
never on the thread that delivered it. AVFAudio's header warns that tearing
the engine down from its notification can deadlock, and the guest's thread
may hold the lock for as long as a call takes. Whether an end says to resume
the observer reads from the notice; whether another app's audio would be
stopped -- calls to the audio server -- is read on the engine's queue before
the lock is taken, not on the main thread that told of the app's activity. An engine first made
with the app in the background is told so once the main thread can read
UIKit's state. The interruption reason that said an app had been suspended
is gone since iOS 16, the SDK says, so it is not read.

`m32run IMAGE --classes 0 --alinterrupt [ROUNDS]`
(`core/host/m32run/probe_alinterrupt.cpp`) does to the engine what the
system does -- `-stop` or `-pause`, the change of configuration posted for
real through NSNotificationCenter, each other notification queued as its
observer queues it, from a thread of its own -- with a looping sound, a
stream in its second buffer, a paused source and a played-out one, through
nineteen scenarios: an interruption with the engine stopped and with it
paused, with the era's ways of answering it (nothing at all; no context
current, then AudioSessionSetActive(true) and the context current, here
before the end is said; that with alcSuspendContext and alcProcessContext,
after the end; process alone); an interruption another thread finds stopped
first, one whose end does not say to resume, one where the app is made
active over other audio, one whose resumption is refused; a change of
configuration, one another thread finds first, one with the source node
connected again, one whose starts are refused, a second one just after the
first's start (the scenario's name says "while the sources are handed back",
which they were until stage 5b); the media services reset; the background with
and without the guest making no context current; and a stop nothing
announces. A test switch refuses starts as the system does during a call,
another stops the engine just after revive() starts it (it stopped it as the
first source was handed back), another makes the hold long where a check
must not race it, and the starts are counted, those on the guests' threads
apart. Another thread asks the engine every source's state, processed count
and offset (two hundred thousand calls a run), held across the stop and the
notice where the notice's own path is the question. In every scenario the loop and the stream are with the clock
0.2 s after they are heard again, counted from where they stand as they are
heard (within 30 ms; the clock's margin is 60), the stream's processed count
goes on one at a time from where it was and it drains as much later as it
had left, the paused source stays where it was and plays on from there to
its end, and the engine runs; while an interruption or the background
lasts, with a context current, every source stands where it was and a
source played meanwhile is AL_PLAYING at its beginning. Nothing starts the
engine before a notice it waits for is answered, after an end that does not
say to resume (an alcProcessContext included), over other audio, or in the
guest's half second of alcProcessContext after an end's start was refused;
a second of alcProcessContext every 10 ms while starts are refused tries at
most one in half a second on the guests' threads, and let through with
nobody asking anything, the engine starts by itself; a second change of
configuration mid-way leaves the sources waiting, AL_PLAYING. A seek made
just before the background stands at its target; an interruption whose
answer waits 0.3 s on the queue stands no further on than the time between a
reading before the stop and the notice; a beginning told before the guest
took its session back and answered after it is over; the app made active over
other audio after a stop nothing announced starts nothing, not even at a
question past the hold, until it is made active with none. A guest's stream
after a session whose interruption ended without resuming is heard at once,
and one played in a guest's end before the engine's answer is heard once
that comes. Every answer ran on the engine's queue. The probe check held
three runs in a row under a `make -B -j8` and two under eight busy loops on
the eight cores (load 15 to 22). The third review's additions -- an end's
retry dropped when the app is made active over other audio, and an end told
in the next session not awaited there -- each have a step of their own. Ten interruptions and ten new engines with a loop and a stream kept
fed keep nothing (0.003 MB a new engine), stop neither, and leave no cut
buffer. `check_the_engine_survives_what_the_system_does_to_audio` holds all
of it, and `check_the_engine_answers_the_system_on_a_queue_of_its_own`,
narrowly, the iOS side m32run cannot run: that each observer is there and
only queues, the bridge's AudioSessionSetActive, and the launcher keeping no
background audio. Before the change, the probe read the stream AL_STOPPED
with all four processed during the interruption and the loop and stream
nowhere near the clock afterwards, and ten interruptions stopped the stream
ten times. Before the review's fixes, a question started the engine before
the notice was answered, an end that did not say to resume and becoming
active over other audio started it, the guest's half second of
alcProcessContext after a refusal tried some five thousand starts, the second
change of configuration stopped the stream with every buffer processed, the
late answer carried the source 0.3 s on, and the seek before the background
was lost. Before the second review's: a stream played while the session was
held with nothing stalled, and another guest's after a session whose end did
not resume, stood at 0 for good; a refused start was never retried with
nobody asking; a late beginning undid the guest's taking of its session; and
being made active over other audio after a stop started the engine.

Not measured, because only a device has them: what Apple's OpenAL on iOS
answers during an interruption (reasoned above); whether the system's stop
is a stop or a pause (both are survived); what a real change of route does
to the engine beyond stopping it, and whether a restart alone always
survives it; the media services reset on objects that are really dead (the
old engine is asked only to stop, inside a catch); what
secondaryAudioShouldBeSilencedHint answers as Control Center closes over
music started there; the bridge's
answers to AudioSessionSetActiveWithFlags and to AVAudioSession's setActive:
forms, which only the iOS build reaches.
