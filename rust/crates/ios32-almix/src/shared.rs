//! What the two sides share, and what the API side lends the render side.
//!
//! [`Shared`] is the state both sides reach through one `Arc`: atomics, and one cell that is not -- the
//! render side's state, the [`Engine`], which only the holder of `busy` touches, through a [`Hold`].
//!
//! The queues and the sounds a render reads are the API side's. It makes each queue and owns it as a
//! [`QueueBox`], owns each sound given back as a [`SoundBox`], and drops either only once the render
//! side says it is done with it (`safe`); the render side reads them through a [`QueuePtr`] and the
//! [`SoundPtr`]s in it, which own nothing.

#![expect(
    unsafe_code,
    reason = "the render side's state is a cell the holder of `busy` alone touches, and what is lent to it \
              crosses as pointers its owner frees"
)]

use crate::engine::Engine;
use crate::sound::Sound;
use crate::{Params, Published, Tap, VOICES};

use std::cell::UnsafeCell;
use std::ptr::NonNull;
use std::sync::atomic::{AtomicBool, AtomicU32, AtomicU64, Ordering};

pub(crate) struct Shared {
    /// Whether someone holds `engine`: a render, or a pump.
    busy: AtomicBool,
    engine: UnsafeCell<Engine>,
    /// The API side is gone: nothing renders again.
    pub(crate) dead: AtomicBool,
    pub(crate) params: Box<[Params]>,
    pub(crate) published: Box<[Published]>,
    pub(crate) master: AtomicU32,
    pub(crate) rate: AtomicU64,
    pub(crate) applied: AtomicU64,
    pub(crate) safe: AtomicU64,
    pub(crate) frames: AtomicU64,
    pub(crate) rendering: AtomicU32,
    pub(crate) tap: Tap,
}

// SAFETY: everything in `Shared` is an atomic or made of them but `engine`, which is touched only by the
// holder of `busy` (see `Hold`), one thread at a time.
unsafe impl Sync for Shared {}

/// The `busy` flag held: the render side's state is the holder's until it is dropped.
pub(crate) struct Hold<'a>(&'a Shared);

impl Shared {
    pub(crate) fn new(engine: Engine) -> Self {
        Shared {
            busy: AtomicBool::new(false),
            engine: UnsafeCell::new(engine),
            dead: AtomicBool::new(false),
            params: (0..VOICES).map(|_| Params::new()).collect(),
            published: (0..VOICES).map(|_| Published::new()).collect(),
            master: AtomicU32::new(1.0f32.to_bits()),
            rate: AtomicU64::new(48000.0f64.to_bits()),
            applied: AtomicU64::new(0),
            safe: AtomicU64::new(0),
            frames: AtomicU64::new(0),
            rendering: AtomicU32::new(0),
            tap: Tap::new(),
        }
    }

    pub(crate) fn try_hold(&self) -> Option<Hold<'_>> {
        self.busy.compare_exchange(false, true, Ordering::Acquire, Ordering::Relaxed).ok().map(|_| Hold(self))
    }

    /// Waits for a render to end: one render, at most, and a pump is made only when none is expected.
    pub(crate) fn hold(&self) -> Hold<'_> {
        loop {
            if let Some(h) = self.try_hold() {
                return h;
            }
            std::thread::yield_now();
        }
    }
}

impl Hold<'_> {
    pub(crate) fn engine(&mut self) -> &mut Engine {
        // SAFETY: `busy` is held, and only its holder touches `engine`; the `&mut self` makes this the
        // only reference for as long as it lives.
        unsafe { &mut *self.0.engine.get() }
    }
}

impl Drop for Hold<'_> {
    fn drop(&mut self) {
        self.0.busy.store(false, Ordering::Release);
    }
}

/// A queue of entries, the first numbered `head`: made by the API side and never written again.
pub(crate) struct Queue {
    pub(crate) head: u64,
    pub(crate) entries: Box<[SoundPtr]>,
}

/// A queue as the render side reads it: lent by the `QueueBox` that owns it, with a command.
#[derive(Clone, Copy)]
pub(crate) struct QueuePtr(NonNull<Queue>);

// SAFETY: a queue is never written once made; the pointer crosses to the render side with a command and
// its lifetime is the API side's to keep (see `safe` in lib.rs).
unsafe impl Send for QueuePtr {}

impl QueuePtr {
    /// The queue.
    ///
    /// # Safety
    ///
    /// The `QueueBox` this was lent by is alive, and stays so for as long as the reference is held.
    pub(crate) unsafe fn get<'a>(self) -> &'a Queue {
        // SAFETY: alive, by the caller's promise, and never written once made.
        unsafe { self.0.as_ref() }
    }
}

/// A queue the API side made and lends the render side: freed when this is dropped, which the API side
/// does only once `safe` says no render can read it any more. Never copied: this is the queue's owner.
pub(crate) struct QueueBox(NonNull<Queue>);

impl QueueBox {
    pub(crate) fn new(q: Queue) -> Self {
        QueueBox(NonNull::from(Box::leak(Box::new(q))))
    }

    /// The pointer the render side reads it by, for as long as this lives.
    pub(crate) fn lend(&self) -> QueuePtr {
        QueuePtr(self.0)
    }
}

impl Drop for QueueBox {
    fn drop(&mut self) {
        // SAFETY: made by `new` from a Box, owned by this alone (it is not `Clone`), and dropped once.
        drop(unsafe { Box::from_raw(self.0.as_ptr()) });
    }
}

// SAFETY: it owns its queue as a `Box` would, and a `Queue` is `Send`.
unsafe impl Send for QueueBox {}

/// A queue entry: a sound, or none for one nothing of is heard.
#[derive(Clone, Copy)]
pub(crate) struct SoundPtr(pub(crate) Option<NonNull<Sound>>);

// SAFETY: a sound is never written once made, and stays alive for as long as a render may read it by
// the promise `Api::start` and `Api::queue` are called with; see `QueuePtr`.
unsafe impl Send for SoundPtr {}

impl SoundPtr {
    /// The sound, or none.
    ///
    /// # Safety
    ///
    /// The sound is alive, by the promise `Api::start` and `Api::queue` were called with, for as long as
    /// the reference is held.
    pub(crate) unsafe fn get<'a>(self) -> Option<&'a Sound> {
        // SAFETY: alive, by the caller's promise, and never written once made.
        self.0.map(|s| unsafe { s.as_ref() })
    }
}

/// A sound given back, owned until it is freed: it arrives as the pointer the render side reads it by
/// and is kept so, made a `Box` again only to be freed, so that nothing claims it as this side's alone
/// while a render may still read it.
pub(crate) struct SoundBox(NonNull<Sound>);

impl SoundBox {
    /// # Safety
    ///
    /// `s` was made from a `Box<Sound>`, and nothing else frees it.
    pub(crate) unsafe fn from_raw(s: NonNull<Sound>) -> Self {
        SoundBox(s)
    }
}

impl Drop for SoundBox {
    fn drop(&mut self) {
        // SAFETY: made from a Box (see `from_raw`), owned by this alone (it is not `Clone`), and dropped
        // once.
        drop(unsafe { Box::from_raw(self.0.as_ptr()) });
    }
}

// SAFETY: it owns its sound as a `Box` would, and a `Sound` is `Send`.
unsafe impl Send for SoundBox {}
