//! The mixer the `AVAudioEngine` OpenAL renders through: every playing source a voice, read and mixed
//! into the output inside each render cycle, as Apple's OpenAL does it -- one mixer pulled by the output
//! unit (iOS's is a 32-bus spatial mixer feeding `RemoteIO`, measured in the simulator). This replaced one
//! `AVAudioPlayerNode` a source, which started 25 to 45 ms late where the framework starts in the next
//! render, cost a core's third in varispeeds, and dropped every schedule when the engine stopped.
//!
//! Host-independent: nothing here knows `AVAudioEngine`. `core/src/al_engine.mm` decides what each OpenAL
//! call answers and what each source should sound like, and hands this the result; its render block
//! calls [`Render::render`] for each cycle.
//!
//! # Threads, and what crosses between them
//!
//! Two sides. The API side ([`Api`]) is OpenAL's: one thread at a time, under `al_engine.mm`'s lock. The
//! render side ([`Render`]) is the output unit's real-time thread. The render side never allocates,
//! frees, locks, logs or waits; what it is told and what it tells cross as follows.
//!
//! - **Commands**, API to render, through a ring of fixed size: start a voice with a queue, give it a
//!   new queue, seek it, pause it, resume it, loop it or not, stop it. Applied at the start of the next
//!   render, in order: until then the voice says what it said, which is how the framework answers -- a
//!   seek is taken up at its mixer's next period, the old offset read until then.
//! - **Parameters**, API to render, one pair of atomic words a voice: the two sides' gains, the rate and
//!   the first buffer's rate. The latest wins; a render reads them at its start and ramps to them.
//! - **What a voice says**, render to API, under a sequence count a voice: its generation, its state
//!   (playing, paused, played out), the entry it is on and the frame in it -- the offsets and the
//!   processed count, exactly where the mixer is, moving once a cycle.
//! - **`safe`**: the highest command whose effects the render side is done with. A queue a command
//!   replaced, a voice a stop let go, a sound deleted: each is put by on the API side with the number of
//!   the last command sent, and freed there once `safe` reaches it -- after the render that applied that
//!   command has ended, and after any fade-out the command began is over. So nothing the render side
//!   may read is freed under it, and nothing is freed on it.
//! - **Events**, render to API, through a second ring: a buffer processed, a voice looped, a voice
//!   played out -- the hook for delivering source notifications (the engine's stage 5c). Nothing reads
//!   them yet; a full ring drops them.
//!
//! The render side's state is the render thread's while it renders. When nothing renders -- the engine
//! stopped by the system, or not yet started -- the API side applies the commands itself ([`Api::pump`]),
//! so a seek, a play or a stop made meanwhile is where the voice stands. Who holds that state is decided
//! by one flag, `busy`: a render takes it with one compare-and-swap and, finding it taken, renders
//! silence for that cycle; a pump takes it and spins while a render holds it. A pump happens only when
//! nothing is rendering, so neither waits in practice. A render says whether it mixed anything: false
//! only for a cycle that is all zeros, which a host may pass on as silence.
//!
//! # Voices
//!
//! A voice is its queue of buffers, the entry it is on, a place in that entry in fixed point (32 bits of
//! frame, 32 of fraction), a step of rate x the first buffer's rate / the output rate, and two gains. It
//! renders in runs that end at a buffer's end or a ramp's, each run resampled from a contiguous run of
//! input floats (the buffer's samples widened as they are read, the frame before and the two after
//! from its neighbours) by a four-point Catmull-Rom cubic -- with NEON four samples at a time -- or, at a
//! step of exactly one with no fraction, not resampled at all, and mixed into both sides under gains
//! that are constant or a straight line. A voice that is paused, played out or idle costs nothing.
//!
//! # Modules, and where `unsafe` is
//!
//! - `shared`: what both sides reach -- atomics, and the render side's state, a cell only the holder of
//!   `busy` touches -- and the owners of the queues and sounds the API side lends the render side.
//! - `ring`: the two rings, each made as one producer and one consumer that cannot be copied.
//! - `engine`: the render side's state and the one call that mixes a cycle.
//! - `kernel`: the loops a voice is rendered with, and the floating-point mode a render runs in.
//! - `sound`: a buffer's samples as the guest gave them.
//!
//! `unsafe` is in `shared` (the cell, and the pointers the render side reads by and their owners free
//! by), in `ring` (its slots, which one end writes and the other reads), in `engine` (a voice reading
//! what it was lent, which stays alive until `Engine::safe` lets it go), in `kernel` (NEON and the
//! floating-point control register), and in [`Api::start`], [`Api::queue`] and [`Api::release_sound`],
//! whose callers promise that the sounds they name outlive every render and pump that may read them, and
//! give each back as the box it was made in; and, among the tests, where they call those and where the
//! benchmark calls vDSP; and nowhere else.

#![deny(unsafe_code)]
#![deny(clippy::wildcard_enum_match_arm)]
#![deny(clippy::allow_attributes, clippy::allow_attributes_without_reason, clippy::clone_on_ref_ptr)]
#![cfg_attr(
    not(test),
    deny(clippy::indexing_slicing, clippy::unwrap_used, clippy::expect_used, clippy::panic, clippy::unreachable)
)]

mod engine;
mod kernel;
mod ring;
mod shared;
mod sound;

#[cfg(test)]
mod bench;
#[cfg(test)]
mod tests;

pub use sound::{Channels, SampleKind, Sound};

use engine::{Engine, Pace, Target};
use kernel::{FlushToZero, ONE};
use ring::{Consumer, Producer};
use shared::{Queue, QueueBox, QueuePtr, Shared, SoundBox, SoundPtr};

use std::fmt;
use std::ptr::NonNull;
use std::sync::atomic::{AtomicBool, AtomicU32, AtomicU64, AtomicUsize, Ordering};
use std::sync::{Arc, OnceLock};
use std::time::{Duration, Instant};

/// How many voices there are: more than any framework plays at once (64 on macOS, 32 on iOS), so that
/// a voice falling silent after a stop and the one started in its place both have one.
pub const VOICES: usize = 256;
const COMMANDS: usize = 16384;
/// How long a full command ring waits with no render before the API side takes the commands itself: past
/// any device's IO period (4096 frames at 22.05 kHz is 186 ms), so that it happens only when nothing is
/// rendering at all.
const NOTHING_RENDERS: Duration = Duration::from_millis(250);
const EVENTS: usize = 4096;
const TAP_FRAMES: usize = 1 << 19;

/// A voice: one of [`VOICES`], as [`Api::claim`] hands them out.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub struct VoiceId(u16);

impl VoiceId {
    /// The voice numbered `index`, or none past the last.
    #[must_use]
    pub fn new(index: usize) -> Option<Self> {
        u16::try_from(index).ok().filter(|_| index < VOICES).map(Self)
    }

    /// Its number, below [`VOICES`].
    #[must_use]
    pub fn index(self) -> usize {
        usize::from(self.0)
    }
}

impl From<VoiceId> for u32 {
    fn from(v: VoiceId) -> u32 {
        u32::from(v.0)
    }
}

/// Where a voice stands: an entry of its queue, counted from the first buffer ever queued as the start
/// numbered them, and a frame in it.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct Place {
    pub entry: u64,
    pub frame: u64,
}

/// What a voice does at the end of its queue.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub enum Repeat {
    /// It ends there.
    #[default]
    Once,
    /// It goes round to the first entry again.
    Loop,
}

/// How a voice is started: which play of its source this is, where in its queue, and whether it loops.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct Start {
    pub play: u64,
    pub at: Place,
    pub repeat: Repeat,
}

/// A voice's queue as it is handed over: its sounds, the first numbered `head` (so that entry `head + i`
/// is `sounds[i]`); a sound that is none is an entry nothing of is heard.
#[derive(Clone, Copy, Debug)]
pub struct Entries<'a> {
    pub head: u64,
    pub sounds: &'a [Option<NonNull<Sound>>],
}

/// What a voice sounds like: its two sides' gains, its rate -- the pitch and the Doppler shift, as
/// heard -- and its first buffer's rate. Read at the next render's start and ramped to.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct VoiceParams {
    pub left: f32,
    pub right: f32,
    pub rate: f32,
    pub own_rate: f32,
}

/// What a voice is doing, as the render side last said.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
#[repr(u32)]
pub enum Mode {
    /// Never started, or let go.
    #[default]
    Idle = 0,
    /// Being rendered, falling silent for a pause or a stop included.
    Playing = 1,
    /// Standing where its pause said, silent.
    Paused = 2,
    /// It played its queue to the end and does not loop.
    Ended = 3,
}

/// A voice as the render side last said: what its owner reads offsets, processed counts and the end
/// from.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct VoiceState {
    /// The play of its source the voice was last started as.
    pub play: u64,
    /// What it is doing.
    pub mode: Mode,
    /// Where the mixer is in its queue, moving once a cycle.
    pub at: Place,
}

/// What the render side tells of a voice as it happens, for delivering source notifications later.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Event {
    /// The voice it happened to.
    pub voice: VoiceId,
    /// The play of its source the voice was started as.
    pub play: u64,
    /// What happened.
    pub kind: EventKind,
    /// The entry the voice is on once it has happened.
    pub entry: u64,
}

/// What happened to a voice.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum EventKind {
    /// It passed the end of an entry: a buffer processed.
    Processed,
    /// It went round its queue to the first entry.
    Looped,
    /// It played its queue to the end.
    Ended,
}

/// What [`Api::tap_take`] took.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct TapTaken {
    /// How many frames were written.
    pub frames: usize,
    /// The mixer's frame count at the first of them.
    pub first: u64,
    /// How many frames a full tap lost since the last take.
    pub lost: usize,
}

#[derive(Clone, Copy)]
pub(crate) enum Command {
    Start { voice: VoiceId, queue: QueuePtr, start: Start },
    Queue { voice: VoiceId, queue: QueuePtr },
    Seek { voice: VoiceId, at: Place },
    Pause { voice: VoiceId, at: Place },
    Resume { voice: VoiceId },
    Repeat { voice: VoiceId, repeat: Repeat },
    Stop { voice: VoiceId },
}

/// A voice's parameters: two words, each written whole, the latest of each read at a render's start.
pub(crate) struct Params {
    gains: AtomicU64,
    rates: AtomicU64,
}

fn pair(a: f32, b: f32) -> u64 {
    u64::from(a.to_bits()) | (u64::from(b.to_bits()) << 32)
}

fn unpair(w: u64) -> (f32, f32) {
    (f32::from_bits(w as u32), f32::from_bits((w >> 32) as u32))
}

impl Params {
    fn new() -> Self {
        Params { gains: AtomicU64::new(pair(0.0, 0.0)), rates: AtomicU64::new(pair(1.0, 0.0)) }
    }

    /// The targets at an output rate: the gains held to what is a number, and the step.
    pub(crate) fn read(&self, out_rate: f64) -> Target {
        let (l, r) = unpair(self.gains.load(Ordering::Relaxed));
        let (rate, own) = unpair(self.rates.load(Ordering::Relaxed));
        let own = if own > 0.0 && own.is_finite() { f64::from(own) } else { out_rate };
        let rate = if rate > 0.0 && rate.is_finite() { f64::from(rate) } else { 1.0 };
        let step = (rate * own / out_rate * ONE as f64).clamp(engine::MIN_STEP as f64, engine::MAX_STEP as f64);
        let finite = |g: f32| if g.is_finite() { g.max(0.0) } else { 0.0 };
        Target { left: finite(l), right: finite(r), step: step as u64 }
    }
}

pub(crate) struct Published {
    seq: AtomicU32,
    play: AtomicU64,
    mode: AtomicU32,
    entry: AtomicU64,
    frame: AtomicU64,
}

impl Published {
    fn new() -> Self {
        Published {
            seq: AtomicU32::new(0),
            play: AtomicU64::new(0),
            mode: AtomicU32::new(0),
            entry: AtomicU64::new(0),
            frame: AtomicU64::new(0),
        }
    }

    fn read(&self) -> VoiceState {
        loop {
            let s = self.seq.load(Ordering::Acquire);
            if s & 1 == 1 {
                std::hint::spin_loop();
                continue;
            }
            let play = self.play.load(Ordering::Relaxed);
            let mode = self.mode.load(Ordering::Relaxed);
            let entry = self.entry.load(Ordering::Relaxed);
            let frame = self.frame.load(Ordering::Relaxed);
            std::sync::atomic::fence(Ordering::Acquire);
            if self.seq.load(Ordering::Relaxed) == s {
                let mode = match mode {
                    1 => Mode::Playing,
                    2 => Mode::Paused,
                    3 => Mode::Ended,
                    _ => Mode::Idle,
                };
                return VoiceState { play, mode, at: Place { entry, frame } };
            }
        }
    }
}

/// The output as rendered, for a probe to hear: interleaved left and right after the master gain.
pub(crate) struct Tap {
    on: AtomicBool,
    /// A frame a slot, left and right, each a float's bits: made at the first `Api::tap_on` and kept.
    /// Written only by the render side, in the frames past `read` and before the ring is full, and read
    /// only by the API side, in the frames past `read` and before `written`, which the render side
    /// releases after it writes them.
    buf: OnceLock<Box<[[AtomicU32; 2]]>>,
    written: AtomicUsize,
    read: AtomicUsize,
    /// The mixer's frame count at the first frame written since the tap was turned on.
    first: AtomicU64,
    lost: AtomicUsize,
}

/// What the API side keeps of a voice.
struct Slot {
    claim: Claim,
    /// The queue the voice was last handed, which this side made and frees.
    queue: Option<QueueBox>,
}

enum Claim {
    /// Free to claim once `safe` reaches `since`, the count of commands sent when it was let go: once it
    /// has fallen silent.
    Free {
        since: u64,
    },
    Claimed,
}

/// The API side: OpenAL's thread, one at a time.
pub struct Api {
    sh: Arc<Shared>,
    commands: Producer<Command>,
    events: Consumer<Event>,
    /// Commands sent, from the first.
    pushed: u64,
    /// How long a full command ring waits with no render before it is pumped here: `NOTHING_RENDERS`,
    /// which a test sets to what its host's timer slack cannot reach.
    nothing_renders: Duration,
    slots: Box<[Slot]>,
    /// Queues the voices no longer hold and sounds given back, each with the count of commands sent when
    /// it was let go: freed once `safe` reaches that count.
    buried: Vec<(u64, QueueBox)>,
    given_back: Vec<(u64, SoundBox)>,
}

/// The render side: the output unit's thread.
pub struct Render {
    sh: Arc<Shared>,
}

// The API side moves to whichever thread holds al_engine.mm's lock; the render side is made on that
// thread and called on the output unit's, by two threads at once while a source node is made again;
// and a sound is made on the one and read on the other.
const _: () = {
    const fn send<T: Send>() {}
    const fn send_and_sync<T: Send + Sync>() {}
    send::<Api>();
    send_and_sync::<Render>();
    send_and_sync::<Sound>();
};

/// A new mixer: its API side and its render side.
#[must_use]
pub fn new() -> (Api, Render) {
    let (commands, to_apply) = ring::ring(COMMANDS);
    let (told, events) = ring::ring(EVENTS);
    let sh = Arc::new(Shared::new(Engine::new(to_apply, told)));
    let api = Api {
        sh: Arc::clone(&sh),
        commands,
        events,
        pushed: 0,
        nothing_renders: NOTHING_RENDERS,
        slots: (0..VOICES).map(|_| Slot { claim: Claim::Free { since: 0 }, queue: None }).collect(),
        buried: Vec::new(),
        given_back: Vec::new(),
    };
    (api, Render { sh })
}

impl Render {
    /// One cycle into `left` and `right`, the commands sent since the last applied first. False only if
    /// nothing was mixed into it, so that every sample is zero -- a voice that played out or finished
    /// falling silent in this cycle has its last frames in it, and is mixed -- which the host may say.
    /// Never blocks: if a pump holds the mixer, the cycle is zeros and false. `&self`: one render at a
    /// time is the `busy` flag's to keep, so two hosts asking at once (a source node made again while
    /// the old one has a render in flight) get a cycle each, one of them silence.
    pub fn render(&self, left: &mut [f32], right: &mut [f32]) -> bool {
        let sh = &*self.sh;
        let Some(mut hold) = sh.try_hold() else {
            left.fill(0.0);
            right.fill(0.0);
            return false;
        };
        if sh.dead.load(Ordering::Relaxed) {
            left.fill(0.0);
            right.fill(0.0);
            return false;
        }
        let _flushed = FlushToZero::new();
        let master = f32::from_bits(sh.master.load(Ordering::Relaxed));
        let master = if master.is_finite() { master.max(0.0) } else { 0.0 };
        let e = hold.engine();
        e.set_rate(f64::from_bits(sh.rate.load(Ordering::Relaxed)));
        e.apply(&sh.params, Pace::Rendering);
        let heard = e.render(left, right, &sh.params, master);
        e.publish(&sh.published, &sh.rendering);
        if sh.tap.on.load(Ordering::Acquire) {
            sh.tap.write(left, right, e.rendered - left.len().min(right.len()) as u64);
        }
        sh.frames.store(e.rendered, Ordering::Relaxed);
        sh.applied.store(e.applied, Ordering::Release);
        sh.safe.store(e.safe(), Ordering::Release);
        heard
    }
}

impl Tap {
    fn new() -> Self {
        Tap {
            on: AtomicBool::new(false),
            buf: OnceLock::new(),
            written: AtomicUsize::new(0),
            read: AtomicUsize::new(0),
            first: AtomicU64::new(0),
            lost: AtomicUsize::new(0),
        }
    }

    /// A render's output kept, if there is room for it, its first frame the mixer's `at`.
    fn write(&self, left: &[f32], right: &[f32], at: u64) {
        let n = left.len().min(right.len());
        let w = self.written.load(Ordering::Relaxed);
        let r = self.read.load(Ordering::Acquire);
        let buf: &[[AtomicU32; 2]] = self.buf.get().map_or(&[], |b| b);
        let cap = buf.len();
        if cap == 0 || w - r + n > cap {
            self.lost.fetch_add(n, Ordering::Relaxed);
            return;
        }
        if w == r {
            self.first.store(at, Ordering::Relaxed);
        }
        for (i, (&l, &rr)) in left.iter().zip(right).enumerate() {
            if let Some([a, b]) = buf.get((w + i) % cap) {
                a.store(l.to_bits(), Ordering::Relaxed);
                b.store(rr.to_bits(), Ordering::Relaxed);
            }
        }
        self.written.store(w + n, Ordering::Release);
    }
}

impl Api {
    fn push(&mut self, c: Command) {
        // A full ring is thousands of commands within one cycle. The render side takes them all at its
        // next render, so they are waited for for as long as renders come. Only once none has come for
        // `nothing_renders` -- nothing is rendering -- are they applied here, as a pump applies them, with
        // every fade over at once: never while a render may follow at its period, where that would cut
        // the sound mid-wave.
        let mut since = Instant::now();
        let mut frames = self.frames();
        while self.commands.push(c).is_err() {
            let now = self.frames();
            if now != frames {
                frames = now;
                since = Instant::now();
            }
            if since.elapsed() > self.nothing_renders {
                self.pump();
            } else {
                std::thread::sleep(Duration::from_micros(200));
            }
        }
        self.pushed += 1;
    }

    /// A free voice, or none: never one still falling silent from its last stop.
    #[must_use = "a voice claimed is not free again until it is released"]
    pub fn claim(&mut self) -> Option<VoiceId> {
        self.collect();
        let safe = self.sh.safe.load(Ordering::Acquire);
        let (free, slot) = self
            .slots
            .iter_mut()
            .enumerate()
            .find(|(_, s)| matches!(s.claim, Claim::Free { since } if safe >= since))?;
        slot.claim = Claim::Claimed;
        VoiceId::new(free)
    }

    /// What a voice sounds like from the next render's start, ramped to.
    pub fn set_params(&mut self, voice: VoiceId, p: VoiceParams) {
        if let Some(words) = self.sh.params.get(voice.index()) {
            words.gains.store(pair(p.left, p.right), Ordering::Relaxed);
            words.rates.store(pair(p.rate, p.own_rate), Ordering::Relaxed);
        }
    }

    /// The voice handed a new queue made of `entries` with the command `command` makes of it, and the
    /// queue it held put by until no render can read it.
    fn hand_over(&mut self, voice: VoiceId, entries: Entries<'_>, command: impl FnOnce(QueuePtr) -> Command) {
        let Some(slot) = self.slots.get_mut(voice.index()) else { return };
        let q =
            QueueBox::new(Queue { head: entries.head, entries: entries.sounds.iter().map(|&s| SoundPtr(s)).collect() });
        let lent = q.lend();
        let old = slot.queue.replace(q);
        self.push(command(lent));
        self.bury(old);
    }

    fn bury(&mut self, q: Option<QueueBox>) {
        if let Some(q) = q {
            self.buried.push((self.pushed, q));
        }
    }

    /// The voice started with `entries`, as `start` says.
    ///
    /// # Safety
    ///
    /// The render side reads every sound named here, on its own thread, until it is done with the queue,
    /// and a pump reads them on this one. So each sound that is some is not written, and stays alive
    /// until it is given back with [`Api::release_sound`] -- which frees it once no render can reach it
    /// -- or, one never given back, until the `Api` is dropped; and it is given back only once every
    /// queue naming it has been replaced by a start or a queue of its voice, or the voice, claimed,
    /// released: `release` lets go of a voice that was claimed and of no other.
    #[expect(
        unsafe_code,
        reason = "the render side reads the sounds on its own thread, for as long as the caller says"
    )]
    pub unsafe fn start(&mut self, voice: VoiceId, entries: Entries<'_>, start: Start) {
        self.hand_over(voice, entries, |queue| Command::Start { voice, queue, start });
    }

    /// The voice's queue as it now stands: buffers queued or taken back.
    ///
    /// # Safety
    ///
    /// As [`Api::start`]'s, for each sound that is some.
    #[expect(unsafe_code, reason = "as `start`'s")]
    pub unsafe fn queue(&mut self, voice: VoiceId, entries: Entries<'_>) {
        self.hand_over(voice, entries, |queue| Command::Queue { voice, queue });
    }

    /// The voice moved to `at`, from the next render on: until then it says where it was.
    pub fn seek(&mut self, voice: VoiceId, at: Place) {
        self.push(Command::Seek { voice, at });
    }

    /// Fallen silent, then standing at `at` -- where its owner said it stopped.
    pub fn pause(&mut self, voice: VoiceId, at: Place) {
        self.push(Command::Pause { voice, at });
    }

    /// A paused voice, or one falling silent for a pause, playing again from where it stands, coming in
    /// over a ramp.
    pub fn resume(&mut self, voice: VoiceId) {
        self.push(Command::Resume { voice });
    }

    /// Whether the voice goes round its queue at its end, from the next render on.
    pub fn set_repeat(&mut self, voice: VoiceId, repeat: Repeat) {
        self.push(Command::Repeat { voice, repeat });
    }

    /// The voice let go: it falls silent and is free once it has.
    pub fn release(&mut self, voice: VoiceId) {
        let Some(slot) = self.slots.get_mut(voice.index()).filter(|s| matches!(s.claim, Claim::Claimed)) else {
            return;
        };
        let old = slot.queue.take();
        // Free once `safe` reaches the stop, the next command sent.
        slot.claim = Claim::Free { since: self.pushed + 1 };
        self.push(Command::Stop { voice });
        self.bury(old);
    }

    /// What the voice last said.
    #[must_use]
    pub fn read(&self, voice: VoiceId) -> VoiceState {
        // Every voice has its published state; the default, a voice never started, is for none.
        self.sh.published.get(voice.index()).map_or_else(VoiceState::default, Published::read)
    }

    /// A sound given back: freed once nothing the render side holds can reach it.
    ///
    /// # Safety
    ///
    /// `sound` was made from a `Box<Sound>` (by `Box::into_raw` or `Box::leak`) and is given back once;
    /// nothing else frees it; and, if a queue named it, it is given back as [`Api::start`]'s contract
    /// says.
    #[expect(unsafe_code, reason = "the sound is freed as a `Box`, which the caller says it was made as")]
    pub unsafe fn release_sound(&mut self, sound: NonNull<Sound>) {
        // SAFETY: made from a `Box` and given back once, by this function's contract.
        let owned = unsafe { SoundBox::from_raw(sound) };
        self.given_back.push((self.pushed, owned));
        self.collect();
    }

    /// The gain everything is heard at: the listener's.
    pub fn set_master(&mut self, gain: f32) {
        self.sh.master.store(gain.to_bits(), Ordering::Relaxed);
    }

    /// The rate the host renders at.
    pub fn set_output_rate(&mut self, rate: f64) {
        if rate > 0.0 && rate.is_finite() {
            self.sh.rate.store(rate.to_bits(), Ordering::Relaxed);
        }
    }

    /// Every command sent, applied now, with no time passing: for when nothing renders. A fade is over
    /// as it begins, and a voice that was being heard comes back in over a ramp when rendering does.
    pub fn pump(&mut self) {
        let sh = &*self.sh;
        let mut hold = sh.hold();
        let e = hold.engine();
        e.set_rate(f64::from_bits(sh.rate.load(Ordering::Relaxed)));
        e.apply(&sh.params, Pace::Instant);
        e.settle_instantly();
        e.publish(&sh.published, &sh.rendering);
        sh.applied.store(e.applied, Ordering::Release);
        sh.safe.store(e.safe(), Ordering::Release);
        drop(hold);
        self.collect();
    }

    /// What the render side is done with, freed.
    pub fn collect(&mut self) {
        let safe = self.sh.safe.load(Ordering::Acquire);
        self.buried.retain(|&(since, _)| since > safe);
        self.given_back.retain(|&(since, _)| since > safe);
    }

    /// How many things this side holds for the render side: queues the voices hold, and what waits to
    /// be freed. For a probe that holds a long stream to keeping a handful.
    #[must_use]
    pub fn held(&self) -> usize {
        self.buried.len() + self.given_back.len() + self.slots.iter().filter(|s| s.queue.is_some()).count()
    }

    /// How many voices the last render rendered.
    #[must_use]
    pub fn rendering(&self) -> u32 {
        self.sh.rendering.load(Ordering::Relaxed)
    }

    /// Frames rendered, from the first.
    #[must_use]
    pub fn frames(&self) -> u64 {
        self.sh.frames.load(Ordering::Relaxed)
    }

    /// Commands sent and not yet applied.
    #[must_use]
    pub fn pending(&self) -> u64 {
        self.pushed.saturating_sub(self.sh.applied.load(Ordering::Acquire))
    }

    /// The tap on: it keeps what is rendered from the next cycle on, some ten seconds of it, until it is
    /// taken. On already, it goes on as it was.
    pub fn tap_on(&mut self) {
        let t = &self.sh.tap;
        if t.on.load(Ordering::Relaxed) {
            return;
        }
        // The buffer is made, if it is the first time, before the mixer is held, so that no render is made
        // silence for as long as that takes: a render looks at it only while the tap is on.
        t.buf.get_or_init(|| (0..TAP_FRAMES).map(|_| [AtomicU32::new(0), AtomicU32::new(0)]).collect());
        // The render side does not touch the counts while the tap is off; to be sure no render is
        // between its look at `on` and its last store, they are set holding the mixer.
        let _hold = self.sh.hold();
        t.written.store(0, Ordering::Relaxed);
        t.read.store(0, Ordering::Relaxed);
        t.lost.store(0, Ordering::Relaxed);
        t.on.store(true, Ordering::Release);
    }

    /// The tap off: nothing more is kept, and what was is still there to take.
    pub fn tap_off(&mut self) {
        self.sh.tap.on.store(false, Ordering::Release);
    }

    /// What the tap has kept since the last take, into `lr` (interleaved, as many frames as fit).
    pub fn tap_take(&mut self, lr: &mut [f32]) -> TapTaken {
        let t = &self.sh.tap;
        let w = t.written.load(Ordering::Acquire);
        let r = t.read.load(Ordering::Relaxed);
        let first = t.first.load(Ordering::Relaxed);
        let buf: &[[AtomicU32; 2]] = t.buf.get().map_or(&[], |b| b);
        let n = (w - r).min(lr.len() / 2);
        if !buf.is_empty() {
            for (i, out) in lr.as_chunks_mut::<2>().0.iter_mut().take(n).enumerate() {
                if let Some([a, b]) = buf.get((r + i) % buf.len()) {
                    *out = [f32::from_bits(a.load(Ordering::Relaxed)), f32::from_bits(b.load(Ordering::Relaxed))];
                }
            }
        }
        t.first.store(first + n as u64, Ordering::Relaxed);
        t.read.store(r + n, Ordering::Release);
        TapTaken { frames: n, first, lost: t.lost.swap(0, Ordering::Relaxed) }
    }

    /// The next event the render side told, if any (none are read yet; see the top).
    pub fn event(&mut self) -> Option<Event> {
        self.events.pop()
    }

    /// Every event the render side has told since the last take, taken as they are iterated.
    pub fn events(&mut self) -> impl Iterator<Item = Event> {
        std::iter::from_fn(|| self.event())
    }
}

impl fmt::Debug for Api {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("Api")
            .field("pushed", &self.pushed)
            .field("pending", &self.pending())
            .field("held", &self.held())
            .field("claimed", &self.slots.iter().filter(|s| matches!(s.claim, Claim::Claimed)).count())
            .field("frames", &self.frames())
            .finish_non_exhaustive()
    }
}

impl fmt::Debug for Render {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("Render").field("frames", &self.sh.frames.load(Ordering::Relaxed)).finish_non_exhaustive()
    }
}

impl Drop for Api {
    /// The render side told to hold nothing and render no more; the queues and the sounds are freed as
    /// the fields are dropped.
    fn drop(&mut self) {
        let sh = &*self.sh;
        let mut hold = sh.hold();
        sh.dead.store(true, Ordering::Relaxed);
        hold.engine().forget();
    }
}
