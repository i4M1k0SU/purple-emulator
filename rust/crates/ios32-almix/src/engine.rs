//! The render side: every voice, what it reads, where it is, and the one call that mixes them all into
//! a cycle's frames. Only the thread that holds the mixer's `busy` flag touches any of it -- the render
//! thread for a cycle, or the API thread for a pump while nothing renders (see lib.rs).
//!
//! A voice reads the queue and the sounds the API side lent it, through pointers: they are alive for as
//! long as it holds them because the API side frees them only once [`Engine::safe`] says the render side
//! is done with them, which is this module's to say truly.

#![expect(
    unsafe_code,
    reason = "a voice reads what the API side lent it, which stays alive until `Engine::safe` lets it go"
)]

use crate::kernel::{self, Gains, ONE};
use crate::ring::{Consumer, Producer};
use crate::shared::{Queue, QueuePtr};
use crate::sound::{Channels, Sound};
use crate::{Command, Event, EventKind, Mode, Params, Place, Published, Repeat, Start, VOICES, VoiceId};

use std::sync::atomic::{AtomicU32, Ordering};

/// The longest run a voice is resampled in, in output frames: what the scratch is sized for, and short
/// enough to stay in the first cache.
pub(crate) const CHUNK: usize = 256;
/// The largest step, frames of input an output frame: macOS's framework holds a source's rate to eight
/// times the mixer's over the buffer's, which is a step of eight, and iOS's to ten whatever the rates;
/// past this a sound would be read faster than any framework reads it.
pub(crate) const MAX_STEP: u64 = 32 * ONE;
/// The smallest: a hundredth of a frame is macOS's framework's floor.
pub(crate) const MIN_STEP: u64 = ONE / 1024;
/// How long a gain, a pan or a rate takes to reach a new value, and a resume or a start part way into
/// a sound to come in: 3 ms, so that nothing clicks or zippers.
pub(crate) const RAMP_SECONDS: f64 = 0.003;
/// How long a pause, a stop, a delete or a context's going out takes to fall silent: what macOS's
/// framework takes, measured through its output capturer -- a 1 kHz sine stopped, paused or deleted
/// falls from full to silence in a straight line over some 512 frames at 48 kHz, its mixer's period,
/// with no step larger than the sine's own -- so a sound cut off ends as it does there (src/tests.rs
/// holds the largest step a stop leaves to the sine's own).
pub(crate) const FADE_SECONDS: f64 = 512.0 / 48000.0;
const SCRATCH: usize = CHUNK * (MAX_STEP >> 32) as usize + 8;

#[derive(Clone, Copy, Debug, PartialEq)]
enum Fade {
    None,
    /// Falling silent for a pause, and then standing at `at`.
    Pause {
        at: Place,
    },
    /// Falling silent for a stop; the stop was this command, and what the voice reads is not to be freed
    /// until the fade is over.
    Stop {
        seq: u64,
    },
}

/// How time passes as commands are applied.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum Pace {
    /// A render's: a fade takes its frames.
    Rendering,
    /// A pump's: nothing renders, so a fade is over as it begins.
    Instant,
}

pub(crate) struct Voice {
    mode: Mode,
    play: u64,
    queue: Option<QueuePtr>,
    /// The entry being read, an index into the queue, and the place in it: frames in the high 32 bits.
    idx: usize,
    pos: u64,
    /// The frame before the entry's first, left and right: the cubic's first tap.
    hist: [f32; 2],
    repeat: Repeat,
    step: u64,
    step_to: u64,
    step_d: i64,
    step_left: u32,
    gain: [f32; 2],
    gain_to: [f32; 2],
    gain_d: [f32; 2],
    gain_left: u32,
    fade: Fade,
    /// To be faded in from silence at its next render: a resume, or a voice the engine stopped under.
    fade_in: bool,
    /// Rendered since its start -- not since its last seek or pause: what decides whether a stop or a
    /// pause can be immediate (nothing of it was ever heard) or must fall silent over the fade. Only a
    /// start clears it.
    heard: bool,
    /// In the engine's list of voices to render or publish.
    listed: bool,
    dirty: bool,
}

impl Voice {
    fn new() -> Self {
        Voice {
            mode: Mode::Idle,
            play: 0,
            queue: None,
            idx: 0,
            pos: 0,
            hist: [0.0; 2],
            repeat: Repeat::Once,
            step: ONE,
            step_to: ONE,
            step_d: 0,
            step_left: 0,
            gain: [0.0; 2],
            gain_to: [0.0; 2],
            gain_d: [0.0; 2],
            gain_left: 0,
            fade: Fade::None,
            fade_in: false,
            heard: false,
            listed: false,
            dirty: false,
        }
    }

    fn queue(&self) -> Option<&Queue> {
        // SAFETY: a queue the voice holds was handed over with the command that gave it, and the API
        // side frees it only once `safe` says the render side is done with it: after the command that
        // replaced it, or the stop that let the voice go, has been applied and any fade it began is
        // over (see `Engine::safe`). So it is alive for as long as the voice holds it.
        self.queue.map(|q| unsafe { q.get() })
    }

    /// The voice stood at `at`.
    fn place(&mut self, at: Place) {
        let head = self.queue().map_or(0, |q| q.head);
        self.idx = usize::try_from(at.entry.saturating_sub(head)).unwrap_or(usize::MAX);
        self.pos = at.frame.min(u64::from(u32::MAX)) << 32;
        self.hist = match (at.frame.checked_sub(1), self.sound()) {
            (Some(before), Some(s)) => s.frame(usize::try_from(before).unwrap_or(usize::MAX)),
            _ => [0.0; 2],
        };
        self.dirty = true;
    }

    fn sound(&self) -> Option<&Sound> {
        let q = self.queue()?;
        let sound = q.entries.get(self.idx)?;
        // SAFETY: a sound a live queue names is alive and not written for as long as the queue is: the
        // API side frees one only once no queue it handed over can still be read, by the promise
        // `Api::start` and `Api::queue` were called with (see `Api::release_sound`).
        unsafe { sound.get() }
    }

    /// The entry after the current one: the next in the queue, or its first again if the voice loops.
    fn next_sound(&self) -> Option<&Sound> {
        let q = self.queue()?;
        let next = if self.idx + 1 < q.entries.len() {
            self.idx + 1
        } else if self.repeat == Repeat::Loop {
            0
        } else {
            return None;
        };
        let sound = q.entries.get(next)?;
        // SAFETY: as in `sound`.
        unsafe { sound.get() }
    }

    fn entry(&self) -> u64 {
        self.queue().map_or(0, |q| q.head) + self.idx as u64
    }
}

pub(crate) struct Engine {
    voices: Box<[Voice]>,
    /// The commands the API side sent, and the events this tells it.
    commands: Consumer<Command>,
    events: Producer<Event>,
    /// The voices to render or to publish this cycle, in no order.
    active: Vec<VoiceId>,
    scratch: Scratch,
    /// Commands applied, from the first.
    pub(crate) applied: u64,
    master: f32,
    master_to: f32,
    master_d: f32,
    master_left: u32,
    pub(crate) rendered: u64,
    ramp: u32,
    fade: u32,
    rate: f64,
    /// Whether anything was mixed in the last cycle: a master gain changed while nothing is heard is
    /// taken at once, so that a sound played just after it does not begin under the old one.
    heard_last: bool,
    /// The output rate changed since the last render: every voice's step goes to its new value at once,
    /// not over a ramp -- the same sound, at the same pitch, read at another rate.
    rate_moved: bool,
}

impl Engine {
    pub(crate) fn new(commands: Consumer<Command>, events: Producer<Event>) -> Self {
        Engine {
            voices: (0..VOICES).map(|_| Voice::new()).collect(),
            commands,
            events,
            active: Vec::with_capacity(VOICES),
            scratch: Scratch {
                in_l: vec![0.0; SCRATCH].into(),
                in_r: vec![0.0; SCRATCH].into(),
                out_l: vec![0.0; CHUNK].into(),
                out_r: vec![0.0; CHUNK].into(),
            },
            applied: 0,
            master: 1.0,
            master_to: 1.0,
            master_d: 0.0,
            master_left: 0,
            rendered: 0,
            ramp: 144,
            fade: 512,
            rate: 48000.0,
            heard_last: false,
            rate_moved: false,
        }
    }

    /// The voice in the list to render or publish: a flag of its own says whether it is, so that a command
    /// costs the same however many voices there are.
    fn activate(&mut self, id: VoiceId) {
        let Some(voice) = self.voices.get_mut(id.index()) else { return };
        if !voice.listed && self.active.len() < VOICES {
            voice.listed = true;
            self.active.push(id);
        }
    }

    /// Every command waiting, applied in order, at `pace`.
    pub(crate) fn apply(&mut self, params: &[Params], pace: Pace) {
        while let Some(c) = self.commands.pop() {
            self.applied += 1;
            let seq = self.applied;
            self.apply_one(c, seq, params, pace);
        }
    }

    fn apply_one(&mut self, c: Command, seq: u64, params: &[Params], pace: Pace) {
        let rate = self.rate;
        let id = match c {
            Command::Start { voice, .. }
            | Command::Queue { voice, .. }
            | Command::Seek { voice, .. }
            | Command::Pause { voice, .. }
            | Command::Resume { voice }
            | Command::Repeat { voice, .. }
            | Command::Stop { voice } => voice,
        };
        let index = id.index();
        let Some(v) = self.voices.get_mut(index) else { return };
        let mut activate = false;
        match c {
            Command::Start { queue, start: Start { play, at, repeat }, .. } => {
                v.mode = Mode::Playing;
                v.play = play;
                v.queue = Some(queue);
                v.repeat = repeat;
                v.fade = Fade::None;
                v.fade_in = false;
                v.heard = false;
                v.place(at);
                let p = params.get(index).map(|p| p.read(rate)).unwrap_or_default();
                v.gain = [p.left, p.right];
                v.gain_to = v.gain;
                v.gain_left = 0;
                v.step = p.step;
                v.step_to = p.step;
                v.step_left = 0;
                // Started part way into a sound -- an offset set before the play, a context's return --
                // it comes in over a ramp rather than at full level mid-wave.
                if at.frame > 0 {
                    v.fade_in = true;
                }
                activate = true;
            }
            Command::Queue { queue, .. } => {
                let at = v.entry();
                v.queue = Some(queue);
                let head = v.queue().map_or(0, |q| q.head);
                v.idx = usize::try_from(at.saturating_sub(head)).unwrap_or(usize::MAX);
                // A voice that had played out when a buffer came for it plays that buffer from the
                // next cycle (the API had not yet seen it end).
                if v.mode == Mode::Ended && v.queue().is_some_and(|q| v.idx < q.entries.len()) {
                    v.mode = Mode::Playing;
                    v.pos &= ONE - 1;
                    activate = true;
                }
                v.dirty = true;
            }
            Command::Seek { at, .. } => {
                v.place(at);
                if v.mode == Mode::Ended {
                    v.mode = Mode::Playing;
                }
                activate = v.mode == Mode::Playing;
            }
            Command::Pause { at, .. } => {
                if pace == Pace::Instant || v.mode != Mode::Playing || !v.heard {
                    if v.mode != Mode::Idle {
                        v.mode = Mode::Paused;
                    }
                    v.place(at);
                    v.fade = Fade::None;
                    v.gain = [0.0; 2];
                    v.gain_left = 0;
                } else {
                    v.fade = Fade::Pause { at };
                    activate = true;
                }
                v.dirty = true;
            }
            Command::Resume { .. } => {
                if v.mode == Mode::Paused || (v.mode == Mode::Playing && matches!(v.fade, Fade::Pause { .. })) {
                    if v.mode == Mode::Paused {
                        v.gain = [0.0; 2];
                        v.gain_left = 0;
                        v.fade_in = true;
                    }
                    v.mode = Mode::Playing;
                    v.fade = Fade::None;
                    activate = true;
                    v.dirty = true;
                }
            }
            Command::Repeat { repeat, .. } => v.repeat = repeat,
            Command::Stop { .. } => {
                if pace == Pace::Instant
                    || v.mode != Mode::Playing
                    || !v.heard
                    || (v.gain == [0.0; 2] && v.gain_left == 0)
                {
                    v.mode = Mode::Idle;
                    v.queue = None;
                    v.fade = Fade::None;
                } else {
                    v.fade = Fade::Stop { seq };
                    activate = true;
                }
                v.dirty = true;
            }
        }
        let dirty = v.dirty;
        if activate || dirty {
            self.activate(id);
        }
    }

    /// The highest command whose effects the render side is done with: every command applied, less any
    /// stop still fading, whose voice still reads what the stop let go.
    pub(crate) fn safe(&self) -> u64 {
        let mut safe = self.applied;
        for &id in &self.active {
            if let Some(Voice { fade: Fade::Stop { seq }, .. }) = self.voices.get(id.index()) {
                safe = safe.min(seq.saturating_sub(1));
            }
        }
        safe
    }

    /// A pump's end: every fade over, as no render will make it, and a voice the engine stopped under
    /// faded in again when rendering comes back -- one sought while nothing rendered too, since a seek
    /// leaves `heard` as it was.
    pub(crate) fn settle_instantly(&mut self) {
        for &id in &self.active {
            let Some(v) = self.voices.get_mut(id.index()) else { continue };
            finish_fade(v, Pace::Instant);
            if v.mode == Mode::Playing && v.heard {
                v.fade_in = true;
            }
        }
    }

    /// One cycle: `left` and `right` written with every playing voice, after the master gain. True if
    /// anything was mixed into them -- a voice that played out in this cycle, or finished falling silent
    /// in it, included -- and false only if every sample is the zero the cycle began with.
    pub(crate) fn render(&mut self, left: &mut [f32], right: &mut [f32], params: &[Params], master: f32) -> bool {
        let n = left.len().min(right.len());
        let (left, right) = (left.get_mut(..n).unwrap_or_default(), right.get_mut(..n).unwrap_or_default());
        left.fill(0.0);
        right.fill(0.0);
        let rate = self.rate;
        let ramp = self.ramp;
        let step = if std::mem::take(&mut self.rate_moved) { StepChange::Snap } else { StepChange::Ramp };
        let cycle = Cycle { ramp, fade: self.fade, step };
        let mut mixed = false;
        let Engine { voices, active, scratch, events, .. } = self;
        for &voice in active.iter() {
            let Some(v) = voices.get_mut(voice.index()) else { continue };
            if v.mode != Mode::Playing {
                continue;
            }
            let p = params.get(voice.index()).map(|p| p.read(rate)).unwrap_or_default();
            mixed |= render_voice(v, &p, cycle, left, right, scratch, &mut Teller { voice, events });
            finish_fade(v, Pace::Rendering);
        }
        // The master gain: the listener's, ramped as a source's is -- or taken at once if nothing was
        // heard in the last cycle.
        if master != self.master_to {
            self.master_to = master;
            if self.heard_last {
                self.master_left = ramp;
                self.master_d = (master - self.master) / ramp as f32;
            } else {
                self.master = master;
                self.master_left = 0;
            }
        }
        let mut done = 0;
        while done < n {
            let k = if self.master_left > 0 { (self.master_left as usize).min(n - done) } else { n - done };
            let d = if self.master_left > 0 { self.master_d } else { 0.0 };
            kernel::scale(left.get_mut(done..done + k).unwrap_or_default(), self.master, d);
            kernel::scale(right.get_mut(done..done + k).unwrap_or_default(), self.master, d);
            if self.master_left > 0 {
                self.master_left -= k as u32;
                self.master += d * k as f32;
                if self.master_left == 0 {
                    self.master = self.master_to;
                }
            }
            done += k;
        }
        self.rendered += n as u64;
        self.heard_last = mixed;
        mixed
    }

    pub(crate) fn set_rate(&mut self, rate: f64) {
        if rate > 0.0 && rate.is_finite() && rate != self.rate {
            self.rate = rate;
            self.ramp = ((rate * RAMP_SECONDS) as u32).max(16);
            self.fade = ((rate * FADE_SECONDS) as u32).max(16);
            self.rate_moved = true;
        }
    }

    /// What each active voice says, published; a voice that no longer renders leaves the list.
    pub(crate) fn publish(&mut self, published: &[Published], rendering: &AtomicU32) {
        let mut playing = 0;
        let Engine { voices, active, .. } = self;
        active.retain(|&id| {
            let Some(v) = voices.get_mut(id.index()) else { return false };
            if let Some(p) = published.get(id.index()) {
                p.write(v.play, v.mode, v.entry(), v.pos >> 32);
            }
            v.dirty = false;
            let keep = v.mode == Mode::Playing;
            playing += u32::from(keep);
            v.listed = keep;
            keep
        });
        rendering.store(playing, Ordering::Relaxed);
    }

    /// Every voice idle and holding nothing: the mixer's owner is letting go of everything it handed over.
    pub(crate) fn forget(&mut self) {
        self.voices.fill_with(Voice::new);
        self.active.clear();
    }
}

/// A fade that has reached silence, done: a pause stands at its place, a stop lets the voice go.
fn finish_fade(v: &mut Voice, pace: Pace) {
    if v.fade == Fade::None {
        return;
    }
    if pace == Pace::Rendering && (v.gain_left > 0 || v.gain != [0.0; 2]) && v.mode == Mode::Playing {
        return;
    }
    match v.fade {
        Fade::Pause { at } => {
            v.mode = Mode::Paused;
            v.place(at);
            v.gain = [0.0; 2];
            v.gain_left = 0;
        }
        Fade::Stop { .. } => {
            v.mode = Mode::Idle;
            v.queue = None;
        }
        Fade::None => {}
    }
    v.fade = Fade::None;
    v.dirty = true;
}

/// What a cycle renders every voice with: how long a ramp and a fade take, and how a step goes to a new
/// value.
#[derive(Clone, Copy, Debug)]
struct Cycle {
    ramp: u32,
    fade: u32,
    step: StepChange,
}

/// How a voice's step goes to a new value in this cycle.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum StepChange {
    /// Over a ramp, as a change of pitch is heard.
    Ramp,
    /// At once: the output rate changed, and the same sound is read at the same pitch at the new rate.
    Snap,
}

/// What a voice's runs are read and resampled through, sized once, when the engine is made: a run's
/// input, widened to floats, and what the resampler makes of it, a side each.
struct Scratch {
    in_l: Box<[f32]>,
    in_r: Box<[f32]>,
    out_l: Box<[f32]>,
    out_r: Box<[f32]>,
}

/// Where what happens to one voice is told.
struct Teller<'a> {
    voice: VoiceId,
    events: &'a mut Producer<Event>,
}

impl Teller<'_> {
    fn tell(&mut self, play: u64, kind: EventKind, entry: u64) {
        // A full ring drops the event; nothing reads them yet (the hook for stage 5c).
        let _ = self.events.push(Event { voice: self.voice, play, kind, entry });
    }
}

/// What the voice's targets are this cycle, read from its parameters: its gains (silence while it fades
/// out) and its step.
#[derive(Clone, Copy, Debug, Default)]
pub(crate) struct Target {
    pub(crate) left: f32,
    pub(crate) right: f32,
    pub(crate) step: u64,
}

impl Voice {
    /// The gains on their way to the parameters' -- or to silence while the voice falls silent, over the
    /// fade -- from this cycle on: at once if they are there, over a ramp otherwise; from silence if the
    /// voice is to fade in.
    fn aim_gain(&mut self, p: &Target, cycle: Cycle) {
        let fading_out = matches!(self.fade, Fade::Pause { .. } | Fade::Stop { .. });
        let target = if fading_out { [0.0; 2] } else { [p.left, p.right] };
        if self.fade_in {
            self.fade_in = false;
            self.gain = [0.0; 2];
            self.gain_to = [0.0; 2];
            self.gain_left = 0;
        }
        if target != self.gain_to || (self.gain_left == 0 && self.gain != target) {
            self.gain_to = target;
            if self.gain == target {
                self.gain_left = 0;
            } else {
                let span = if fading_out { cycle.fade } else { cycle.ramp };
                self.gain_left = span;
                self.gain_d = [(target[0] - self.gain[0]) / span as f32, (target[1] - self.gain[1]) / span as f32];
            }
        }
    }

    /// The step on its way to the parameters', as the cycle says.
    fn aim_step(&mut self, p: &Target, cycle: Cycle) {
        let step_t = p.step.clamp(MIN_STEP, MAX_STEP);
        match cycle.step {
            StepChange::Snap => {
                self.step = step_t;
                self.step_to = step_t;
                self.step_left = 0;
            }
            StepChange::Ramp if step_t != self.step_to => {
                self.step_to = step_t;
                if self.step == step_t {
                    self.step_left = 0;
                } else {
                    self.step_left = cycle.ramp;
                    self.step_d = (step_t.cast_signed() - self.step.cast_signed()) / i64::from(cycle.ramp);
                }
            }
            StepChange::Ramp => {}
        }
    }
}

/// One voice's share of a cycle, added into `left` and `right`. True if any of it was mixed: a voice that
/// plays out or falls silent in this cycle has its last frames in it.
fn render_voice(
    v: &mut Voice,
    p: &Target,
    cycle: Cycle,
    left: &mut [f32],
    right: &mut [f32],
    s: &mut Scratch,
    teller: &mut Teller<'_>,
) -> bool {
    let n = left.len();
    v.aim_gain(p, cycle);
    v.aim_step(p, cycle);
    let mut done = 0usize;
    let mut mixed = false;
    while done < n && to_audible(v, teller) {
        let Some(snd) = v.sound() else { break };
        let len = (snd.frames as u64) << 32;
        let mut k = (n - done).min(CHUNK);
        if v.gain_left > 0 {
            k = k.min(v.gain_left as usize);
        }
        let dstep = if v.step_left > 0 {
            k = k.min(v.step_left as usize);
            v.step_d
        } else {
            0
        };
        let widest =
            if dstep > 0 { v.step.saturating_add(dstep.unsigned_abs().saturating_mul(k as u64 - 1)) } else { v.step };
        let until = (len - v.pos).div_ceil(widest.max(1));
        k = k.min(usize::try_from(until).unwrap_or(usize::MAX).max(1));
        let first = (v.pos >> 32) as i64 - 1;
        let last_pos = kernel::advance(v.pos, v.step, dstep, k)
            .wrapping_sub(v.step.wrapping_add_signed(dstep.wrapping_mul(k as i64 - 1)));
        let span = ((last_pos >> 32) as i64 + 2 - first + 1) as usize;
        let stereo = snd.channels == Channels::Stereo;
        let (Some(in_l), Some(in_r), Some(out_l), Some(out_r)) =
            (s.in_l.get_mut(..span), s.in_r.get_mut(..span), s.out_l.get_mut(..k), s.out_r.get_mut(..k))
        else {
            // Past what the scratch holds, which the step's ceiling rules out: silence, and on.
            v.mode = Mode::Ended;
            break;
        };
        gather(v, snd, first, in_l, in_r);
        let rel = v.pos & (ONE - 1);
        let ok = kernel::resample(in_l, rel, v.step, dstep, out_l)
            && (!stereo || kernel::resample(in_r, rel, v.step, dstep, out_r));
        let (gl, gr) = (v.gain[0], v.gain[1]);
        let (dl, dr) = if v.gain_left > 0 { (v.gain_d[0], v.gain_d[1]) } else { (0.0, 0.0) };
        let gains = Gains { l: gl, r: gr, dl, dr };
        let (Some(l), Some(r)) = (left.get_mut(done..done + k), right.get_mut(done..done + k)) else { break };
        if ok {
            if stereo {
                kernel::mix_stereo(out_l, out_r, l, r, gains);
            } else {
                kernel::mix_mono(out_l, l, r, gains);
            }
            mixed = true;
        }
        v.heard = true;
        v.pos = kernel::advance(v.pos, v.step, dstep, k);
        if v.step_left > 0 {
            v.step = v.step.wrapping_add_signed(dstep.wrapping_mul(k as i64));
            v.step_left -= k as u32;
            if v.step_left == 0 {
                v.step = v.step_to;
            }
        }
        if v.gain_left > 0 {
            v.gain = [gl + dl * k as f32, gr + dr * k as f32];
            v.gain_left -= k as u32;
            if v.gain_left == 0 {
                v.gain = v.gain_to;
            }
        }
        done += k;
    }
    // A buffer whose end the mixer has reached is processed now, not at the next render.
    if v.mode == Mode::Playing {
        to_audible(v, teller);
    }
    v.dirty = true;
    mixed
}

/// The voice moved on to a frame it can be heard from: past the end of what it has played (into the
/// next entry, or round to the first if it loops), past entries nothing of is heard (gone at once,
/// counted processed). False, the voice played out, if there is none.
fn to_audible(v: &mut Voice, teller: &mut Teller<'_>) -> bool {
    // A queue of nothing but entries with nothing heard in them is passed over without a frame; a
    // looping one would go round for ever, so one lap of them ends it.
    let mut passed = 0usize;
    loop {
        let count = v.queue().map_or(0, |q| q.entries.len());
        if v.idx >= count {
            if v.repeat == Repeat::Loop && count > 0 && passed < count {
                v.idx = 0;
                teller.tell(v.play, EventKind::Looped, v.entry());
                continue;
            }
            v.mode = Mode::Ended;
            teller.tell(v.play, EventKind::Ended, v.entry());
            return false;
        }
        let Some(snd) = v.sound().filter(|s| s.heard) else {
            v.idx += 1;
            v.pos &= ONE - 1;
            v.hist = [0.0; 2];
            passed += 1;
            teller.tell(v.play, EventKind::Processed, v.entry());
            continue;
        };
        let (frames, last) = (snd.frames as u64, snd.frame(snd.frames - 1));
        if v.pos < frames << 32 {
            return true;
        }
        v.hist = last;
        v.pos -= frames << 32;
        v.idx += 1;
        passed = 0;
        teller.tell(v.play, EventKind::Processed, v.entry());
    }
}

/// The input a run reads, as floats from `first` (which may be -1, the frame before the entry's first)
/// for `in_l.len()` frames: the frame before from the voice's history, the entry's own frames, and past
/// its end the next entry's first two (or silence). Each in the entry's own channels: a neighbour of
/// the other count is made the same, a stereo one's two sides averaged for a mono entry.
fn gather(v: &Voice, snd: &Sound, first: i64, in_l: &mut [f32], in_r: &mut [f32]) {
    let n = in_l.len();
    let stereo = snd.channels == Channels::Stereo;
    let frames = snd.frames as i64;
    let mut at = 0usize;
    let mut i = first;
    let put = |l: &mut [f32], r: &mut [f32], k: usize, [a, b]: [f32; 2]| {
        if let (Some(x), Some(y)) = (l.get_mut(k), r.get_mut(k)) {
            if stereo {
                *x = a;
                *y = b;
            } else {
                *x = 0.5 * (a + b);
            }
        }
    };
    while i < 0 && at < n {
        put(in_l, in_r, at, v.hist);
        at += 1;
        i += 1;
    }
    if at < n && i < frames {
        let k = ((frames - i) as usize).min(n - at);
        let (Some(l), Some(r)) = (in_l.get_mut(at..at + k), in_r.get_mut(at..at + k)) else { return };
        snd.read(i as usize, l, r);
        at += k;
        i += k as i64;
    }
    let next = v.next_sound().filter(|s| s.heard);
    while at < n {
        let f = next.map_or([0.0; 2], |s| s.frame((i - frames) as usize));
        put(in_l, in_r, at, f);
        at += 1;
        i += 1;
    }
}

/// The published state of a voice, written by the render side under a sequence count that is odd while
/// it writes, and read on the API side until two reads of the count agree.
impl Published {
    pub(crate) fn write(&self, play: u64, mode: Mode, entry: u64, frame: u64) {
        let s = self.seq.load(Ordering::Relaxed);
        self.seq.store(s.wrapping_add(1), Ordering::Relaxed);
        std::sync::atomic::fence(Ordering::Release);
        self.play.store(play, Ordering::Relaxed);
        self.mode.store(mode as u32, Ordering::Relaxed);
        self.entry.store(entry, Ordering::Relaxed);
        self.frame.store(frame, Ordering::Relaxed);
        self.seq.store(s.wrapping_add(2), Ordering::Release);
    }
}
