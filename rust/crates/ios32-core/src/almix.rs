//! The C ABI of the OpenAL mixer (rust/crates/ios32-almix): `core/include/ios32/rust/almix.h`.
//!
//! Two handles, one a side: the API side's, which `core/src/al_engine.mm` uses under its lock, one thread
//! at a time; and the render side's, which its AVAudioSourceNode's render block uses on the output
//! unit's thread. Every function takes the handle of its side. A sound is made with no handle and given
//! back through the API side's, which frees it once the render side cannot reach it.

use ios32_almix::{
    Api, Channels, Entries, Event, EventKind, Mode, Place, Render, Repeat, SampleKind, Sound, Start, TapTaken, VoiceId,
    VoiceParams, VoiceState,
};
use std::ptr::NonNull;
use std::slice;

/// The API side, opaque to C.
#[repr(transparent)]
pub struct Ios32AlmixApi(Api);
/// The render side, opaque to C.
#[repr(transparent)]
pub struct Ios32AlmixRender(Render);
/// A buffer's sound, opaque to C: the same layout as the `Sound` it wraps, which the pointer casts below
/// rely on.
#[repr(transparent)]
pub struct Ios32AlmixSound(Sound);

/// What a voice is doing: `Ios32AlmixMode` in the header, number for number.
#[repr(u32)]
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Ios32AlmixMode {
    Idle = 0,
    Playing = 1,
    Paused = 2,
    Ended = 3,
}
const _: () = assert!(Ios32AlmixMode::Idle as u32 == 0);
const _: () = assert!(Ios32AlmixMode::Playing as u32 == 1);
const _: () = assert!(Ios32AlmixMode::Paused as u32 == 2);
const _: () = assert!(Ios32AlmixMode::Ended as u32 == 3);

impl From<Mode> for Ios32AlmixMode {
    fn from(m: Mode) -> Self {
        match m {
            Mode::Idle => Ios32AlmixMode::Idle,
            Mode::Playing => Ios32AlmixMode::Playing,
            Mode::Paused => Ios32AlmixMode::Paused,
            Mode::Ended => Ios32AlmixMode::Ended,
        }
    }
}

/// A voice as the render side last said.
#[repr(C)]
#[derive(Clone, Copy, Debug)]
pub struct Ios32AlmixVoice {
    pub play: u64,
    pub mode: Ios32AlmixMode,
    pub entry: u64,
    pub frame: u64,
}

/// An event the render side told: what happened to which voice, in which play of it.
#[repr(C)]
#[derive(Clone, Copy, Debug)]
pub struct Ios32AlmixEvent {
    pub voice: u32,
    pub kind: u32,
    pub play: u64,
    pub entry: u64,
}

/// The API side a handle names, or none for a null.
///
/// # Safety
///
/// `a` is null or a handle `ios32_almix_new` made that nothing has freed, and no other reference to its
/// API side lives while the one returned does: the header's contract, the API side used by one thread
/// at a time.
unsafe fn api<'a>(a: *mut Ios32AlmixApi) -> Option<&'a mut Api> {
    // SAFETY: by this function's contract.
    unsafe { a.as_mut() }.map(|a| &mut a.0)
}

/// The voice a C caller names, or none past the last: a voice that is none is sent nothing.
fn voice(v: u32) -> Option<VoiceId> {
    VoiceId::new(usize::try_from(v).ok()?)
}

/// The API side and the voice, if both are some.
///
/// # Safety
///
/// As [`api`]'s.
unsafe fn api_voice<'a>(a: *mut Ios32AlmixApi, v: u32) -> Option<(&'a mut Api, VoiceId)> {
    // SAFETY: by this function's contract.
    Some((unsafe { self::api(a) }?, voice(v)?))
}

/// The sounds a C array names, a null one as `None`.
///
/// # Safety
///
/// `e` is null or names `count` readable pointers, each null or a live sound, which stay so while the
/// slice returned lives: the header's contract.
unsafe fn entries<'a>(e: *const *const Ios32AlmixSound, count: usize) -> &'a [Option<NonNull<Sound>>] {
    if e.is_null() || count == 0 {
        return &[];
    }
    // SAFETY: by this function's contract `e` names `count` readable pointers, each null or a live sound;
    // `Ios32AlmixSound` is a newtype of `Sound`, so the pointers are the sounds' own, and
    // `Option<NonNull<Sound>>` has the layout of `*const Sound`, a null pointer being `None`.
    unsafe { slice::from_raw_parts(e.cast::<Option<NonNull<Sound>>>(), count) }
}

/// A new mixer, its two sides written to `api` and `render`. False, with nothing written, for a null.
///
/// # Safety
///
/// `api` and `render` are null or point to writable pointers.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ios32_almix_new(api: *mut *mut Ios32AlmixApi, render: *mut *mut Ios32AlmixRender) -> bool {
    if api.is_null() || render.is_null() {
        return false;
    }
    let (a, r) = ios32_almix::new();
    // SAFETY: both are writable by the contract above.
    unsafe {
        *api = Box::into_raw(Box::new(Ios32AlmixApi(a)));
        *render = Box::into_raw(Box::new(Ios32AlmixRender(r)));
    }
    true
}

/// A sound copied from `bytes` bytes at `data`: `sample_bytes` 1 (unsigned 8-bit), 2 (16-bit) or 4
/// (float), `channels` 1 or 2 interleaved, whole frames only. `heard` false makes one nothing of is
/// heard (passed over at once in a queue). Null for a size of sample that is none of those.
///
/// # Safety
///
/// `data` is null (with `bytes` 0) or names `bytes` readable bytes.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ios32_almix_sound_new(
    sample_bytes: u32,
    channels: u32,
    data: *const u8,
    bytes: usize,
    heard: bool,
) -> *mut Ios32AlmixSound {
    let kind = match sample_bytes {
        1 => SampleKind::U8,
        2 => SampleKind::I16,
        4 => SampleKind::F32,
        _ => return std::ptr::null_mut(),
    };
    let data = if data.is_null() || bytes == 0 {
        &[][..]
    } else {
        // SAFETY: readable for `bytes` by the contract above.
        unsafe { slice::from_raw_parts(data, bytes) }
    };
    let s = Sound::new(kind, Channels::from_count(channels as usize), data, heard);
    Box::into_raw(Box::new(s)).cast::<Ios32AlmixSound>()
}

/// A sound given back, freed once nothing the render side holds can reach it.
///
/// # Safety
///
/// `api` is null or a live API side; `sound` is null or one `ios32_almix_sound_new` made and nothing has
/// given back, which no queue the render side can read names -- every queue naming it replaced, or its
/// voice, one claimed, released -- and no queue made after this call names.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ios32_almix_sound_release(api: *mut Ios32AlmixApi, sound: *mut Ios32AlmixSound) {
    let Some(s) = NonNull::new(sound.cast::<Sound>()) else { return };
    // SAFETY: `api` is null or a live API side this thread alone uses, by this function's contract.
    match unsafe { self::api(api) } {
        // SAFETY: made by `Box::into_raw` of a `Box<Sound>` and given back once, by the contract above.
        Some(a) => unsafe { a.release_sound(s) },
        // SAFETY: as above. No mixer to wait for: nothing can be reading it.
        None => drop(unsafe { Box::from_raw(s.as_ptr()) }),
    }
}

/// How many whole frames a sound holds.
///
/// # Safety
///
/// `sound` is null or live.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ios32_almix_sound_frames(sound: *const Ios32AlmixSound) -> u64 {
    // SAFETY: null or live, by the contract above.
    unsafe { sound.as_ref() }.map_or(0, |s| s.0.frames() as u64)
}

/// A free voice, or -1.
///
/// # Safety
///
/// `api` is null or a live API side, used by this thread alone for the call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ios32_almix_claim(api: *mut Ios32AlmixApi) -> i32 {
    // SAFETY: `api` is null or a live API side this thread alone uses, by this function's contract.
    unsafe { self::api(api) }.and_then(|a| a.claim()).and_then(|v| i32::try_from(v.index()).ok()).unwrap_or(-1)
}

/// A voice's two gains, its rate (pitch and Doppler shift as heard) and its first buffer's rate.
///
/// # Safety
///
/// As `ios32_almix_claim`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ios32_almix_params(
    api: *mut Ios32AlmixApi,
    voice: u32,
    left: f32,
    right: f32,
    rate: f32,
    own_rate: f32,
) {
    // SAFETY: `api` is null or a live API side this thread alone uses, by this function's contract.
    if let Some((a, v)) = unsafe { api_voice(api, voice) } {
        a.set_params(v, VoiceParams { left, right, rate, own_rate });
    }
}

/// The voice started: `count` entries, the first numbered `head`, from entry `entry` and its frame
/// `frame`, as play `play` of its source.
///
/// # Safety
///
/// As `ios32_almix_claim`; `entries` names `count` pointers, each null or a live sound that stays live
/// until given back, and is given back only once no queue the render side can read names it -- every
/// queue naming it replaced, or its voice, one claimed, released -- as OpenAL deletes no buffer a source
/// holds, and al_engine.mm starts only voices it claimed and gives back a buffer's sound only once no
/// source holds it.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ios32_almix_start(
    api: *mut Ios32AlmixApi,
    voice: u32,
    play: u64,
    entries: *const *const Ios32AlmixSound,
    count: usize,
    head: u64,
    entry: u64,
    frame: u64,
    looping: bool,
) {
    // SAFETY: `api` is null or a live API side this thread alone uses, by this function's contract.
    if let Some((a, v)) = unsafe { api_voice(api, voice) } {
        // SAFETY: `entries` names `count` pointers, each null or a live sound, by this function's contract.
        let sounds = Entries { head, sounds: unsafe { self::entries(entries, count) } };
        let repeat = if looping { Repeat::Loop } else { Repeat::Once };
        // SAFETY: each entry is null or a sound that stays alive and unwritten until it is given back,
        // which happens only once no queue the render side can read names it, by the contract above.
        unsafe { a.start(v, sounds, Start { play, at: Place { entry, frame }, repeat }) };
    }
}

/// The voice's queue as it now stands.
///
/// # Safety
///
/// As `ios32_almix_start`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ios32_almix_queue(
    api: *mut Ios32AlmixApi,
    voice: u32,
    entries: *const *const Ios32AlmixSound,
    count: usize,
    head: u64,
) {
    // SAFETY: `api` is null or a live API side this thread alone uses, by this function's contract.
    if let Some((a, v)) = unsafe { api_voice(api, voice) } {
        // SAFETY: as in `ios32_almix_start`.
        unsafe { a.queue(v, Entries { head, sounds: self::entries(entries, count) }) };
    }
}

/// # Safety
///
/// As `ios32_almix_claim`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ios32_almix_seek(api: *mut Ios32AlmixApi, voice: u32, entry: u64, frame: u64) {
    // SAFETY: `api` is null or a live API side this thread alone uses, by this function's contract.
    if let Some((a, v)) = unsafe { api_voice(api, voice) } {
        a.seek(v, Place { entry, frame });
    }
}

/// # Safety
///
/// As `ios32_almix_claim`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ios32_almix_pause(api: *mut Ios32AlmixApi, voice: u32, entry: u64, frame: u64) {
    // SAFETY: `api` is null or a live API side this thread alone uses, by this function's contract.
    if let Some((a, v)) = unsafe { api_voice(api, voice) } {
        a.pause(v, Place { entry, frame });
    }
}

/// # Safety
///
/// As `ios32_almix_claim`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ios32_almix_resume(api: *mut Ios32AlmixApi, voice: u32) {
    // SAFETY: `api` is null or a live API side this thread alone uses, by this function's contract.
    if let Some((a, v)) = unsafe { api_voice(api, voice) } {
        a.resume(v);
    }
}

/// # Safety
///
/// As `ios32_almix_claim`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ios32_almix_looping(api: *mut Ios32AlmixApi, voice: u32, on: bool) {
    // SAFETY: `api` is null or a live API side this thread alone uses, by this function's contract.
    if let Some((a, v)) = unsafe { api_voice(api, voice) } {
        a.set_repeat(v, if on { Repeat::Loop } else { Repeat::Once });
    }
}

/// # Safety
///
/// As `ios32_almix_claim`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ios32_almix_release(api: *mut Ios32AlmixApi, voice: u32) {
    // SAFETY: `api` is null or a live API side this thread alone uses, by this function's contract.
    if let Some((a, v)) = unsafe { api_voice(api, voice) } {
        a.release(v);
    }
}

/// What the voice last said, into `out`. False, with nothing written, for a voice that is none.
///
/// # Safety
///
/// As `ios32_almix_claim`; `out` is null or writable.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ios32_almix_read(api: *mut Ios32AlmixApi, voice: u32, out: *mut Ios32AlmixVoice) -> bool {
    // SAFETY: `api` is null or a live API side this thread alone uses, by this function's contract.
    let Some(VoiceState { play, mode, at: Place { entry, frame } }) =
        unsafe { api_voice(api, voice) }.map(|(a, v)| a.read(v))
    else {
        return false;
    };
    // SAFETY: null or writable, by the contract above.
    match unsafe { out.as_mut() } {
        Some(o) => {
            *o = Ios32AlmixVoice { play, mode: mode.into(), entry, frame };
            true
        }
        None => false,
    }
}

/// # Safety
///
/// As `ios32_almix_claim`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ios32_almix_master(api: *mut Ios32AlmixApi, gain: f32) {
    // SAFETY: `api` is null or a live API side this thread alone uses, by this function's contract.
    if let Some(a) = unsafe { self::api(api) } {
        a.set_master(gain);
    }
}

/// # Safety
///
/// As `ios32_almix_claim`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ios32_almix_output_rate(api: *mut Ios32AlmixApi, rate: f64) {
    // SAFETY: `api` is null or a live API side this thread alone uses, by this function's contract.
    if let Some(a) = unsafe { self::api(api) } {
        a.set_output_rate(rate);
    }
}

/// Every command sent applied now, for when nothing renders.
///
/// # Safety
///
/// As `ios32_almix_claim`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ios32_almix_pump(api: *mut Ios32AlmixApi) {
    // SAFETY: `api` is null or a live API side this thread alone uses, by this function's contract.
    if let Some(a) = unsafe { self::api(api) } {
        a.pump();
    }
}

/// What the render side is done with, freed.
///
/// # Safety
///
/// As `ios32_almix_claim`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ios32_almix_collect(api: *mut Ios32AlmixApi) {
    // SAFETY: `api` is null or a live API side this thread alone uses, by this function's contract.
    if let Some(a) = unsafe { self::api(api) } {
        a.collect();
    }
}

/// How many queues and things waiting to be freed the API side holds for the render side.
///
/// # Safety
///
/// As `ios32_almix_claim`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ios32_almix_held(api: *mut Ios32AlmixApi) -> usize {
    // SAFETY: `api` is null or a live API side this thread alone uses, by this function's contract.
    unsafe { self::api(api) }.map_or(0, |a| a.held())
}

/// How many voices the last render rendered.
///
/// # Safety
///
/// As `ios32_almix_claim`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ios32_almix_rendering(api: *mut Ios32AlmixApi) -> u32 {
    // SAFETY: `api` is null or a live API side this thread alone uses, by this function's contract.
    unsafe { self::api(api) }.map_or(0, |a| a.rendering())
}

/// Frames rendered, from the first.
///
/// # Safety
///
/// As `ios32_almix_claim`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ios32_almix_frames(api: *mut Ios32AlmixApi) -> u64 {
    // SAFETY: `api` is null or a live API side this thread alone uses, by this function's contract.
    unsafe { self::api(api) }.map_or(0, |a| a.frames())
}

/// Commands sent and not yet applied.
///
/// # Safety
///
/// As `ios32_almix_claim`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ios32_almix_pending(api: *mut Ios32AlmixApi) -> u64 {
    // SAFETY: `api` is null or a live API side this thread alone uses, by this function's contract.
    unsafe { self::api(api) }.map_or(0, |a| a.pending())
}

/// The tap on the output on or off.
///
/// # Safety
///
/// As `ios32_almix_claim`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ios32_almix_tap(api: *mut Ios32AlmixApi, on: bool) {
    // SAFETY: `api` is null or a live API side this thread alone uses, by this function's contract.
    match unsafe { self::api(api) } {
        Some(a) if on => a.tap_on(),
        Some(a) => a.tap_off(),
        None => {}
    }
}

/// What the tap kept since the last take: up to `max_frames` interleaved frames into `lr`, the mixer's
/// frame count at the first into `first` and the frames lost to a full tap into `lost`; how many frames.
///
/// # Safety
///
/// As `ios32_almix_claim`; `lr` names `2 * max_frames` writable floats, and `first` and `lost` are
/// writable.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ios32_almix_tap_take(
    api: *mut Ios32AlmixApi,
    lr: *mut f32,
    max_frames: usize,
    first: *mut u64,
    lost: *mut usize,
) -> usize {
    // SAFETY: `api` is null or a live API side this thread alone uses, by this function's contract.
    let Some(a) = (unsafe { self::api(api) }) else { return 0 };
    if lr.is_null() || first.is_null() || lost.is_null() {
        return 0;
    }
    // SAFETY: writable for `2 * max_frames` floats by the contract above.
    let out = unsafe { slice::from_raw_parts_mut(lr, max_frames.saturating_mul(2)) };
    let taken: TapTaken = a.tap_take(out);
    // SAFETY: writable by the contract above.
    unsafe {
        *first = taken.first;
        *lost = taken.lost;
    }
    taken.frames
}

/// Up to `max` events the render side told since the last take, into `out`; how many.
///
/// # Safety
///
/// As `ios32_almix_claim`; `out` names `max` writable events.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ios32_almix_events_take(
    api: *mut Ios32AlmixApi,
    out: *mut Ios32AlmixEvent,
    max: usize,
) -> usize {
    // SAFETY: `api` is null or a live API side this thread alone uses, by this function's contract.
    let Some(a) = (unsafe { self::api(api) }) else { return 0 };
    if out.is_null() {
        return 0;
    }
    // SAFETY: writable for `max` events by the contract above.
    let out = unsafe { slice::from_raw_parts_mut(out, max) };
    let mut n = 0;
    for slot in out.iter_mut() {
        let Some(Event { voice, play, kind, entry }) = a.event() else { break };
        let kind = match kind {
            EventKind::Processed => 1,
            EventKind::Looped => 2,
            EventKind::Ended => 3,
        };
        *slot = Ios32AlmixEvent { voice: voice.into(), kind, play, entry };
        n += 1;
    }
    n
}

/// One cycle of `frames` frames into `left` and `right`. False only if nothing was mixed into them, so
/// that every sample is zero (a null `render` writes zeros and is false). Never blocks, allocates, frees
/// or locks.
///
/// # Safety
///
/// `render` is null or a live render side (two threads may call this at once: one of them gets a cycle
/// of silence); `left` and `right` are null or each name `frames` writable floats, not overlapping.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ios32_almix_render(
    render: *const Ios32AlmixRender,
    left: *mut f32,
    right: *mut f32,
    frames: u32,
) -> bool {
    if left.is_null() || right.is_null() {
        return false;
    }
    // SAFETY: each writable for `frames` floats, and the two do not overlap, by the contract above.
    let (l, rr) = unsafe {
        (slice::from_raw_parts_mut(left, frames as usize), slice::from_raw_parts_mut(right, frames as usize))
    };
    // SAFETY: null or live, by the contract above; the render side is used through `&self`.
    match unsafe { render.as_ref() } {
        Some(r) => r.0.render(l, rr),
        None => {
            l.fill(0.0);
            rr.fill(0.0);
            false
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::ptr;

    #[test]
    fn a_sound_is_played_and_heard_through_the_abi() {
        let (mut a, mut r) = (ptr::null_mut(), ptr::null_mut());
        // SAFETY: every pointer is a live local or one these calls made; one thread does both sides.
        unsafe {
            assert!(ios32_almix_new(&mut a, &mut r));
            ios32_almix_output_rate(a, 48000.0);
            let bytes: Vec<u8> = [16384i16; 100].iter().flat_map(|s| s.to_ne_bytes()).collect();
            let s = ios32_almix_sound_new(2, 1, bytes.as_ptr(), bytes.len(), true);
            assert_eq!(ios32_almix_sound_frames(s), 100);
            let v = ios32_almix_claim(a);
            assert!(v >= 0);
            ios32_almix_params(a, v as u32, 1.0, 0.5, 1.0, 48000.0);
            let e = [s.cast_const()];
            ios32_almix_start(a, v as u32, 7, e.as_ptr(), 1, 0, 0, 0, false);
            let (mut l, mut rr) = ([0.0f32; 64], [0.0f32; 64]);
            assert!(ios32_almix_render(r, l.as_mut_ptr(), rr.as_mut_ptr(), 64));
            assert_eq!((l[0], rr[0]), (0.5, 0.25));
            let mut out = Ios32AlmixVoice { play: 0, mode: Ios32AlmixMode::Idle, entry: 0, frame: 0 };
            assert!(ios32_almix_read(a, v as u32, &mut out));
            assert_eq!((out.play, out.mode, out.frame), (7, Ios32AlmixMode::Playing, 64));
            ios32_almix_render(r, l.as_mut_ptr(), rr.as_mut_ptr(), 64);
            let mut ev = [Ios32AlmixEvent { voice: 0, kind: 0, play: 0, entry: 0 }; 4];
            assert_eq!(ios32_almix_events_take(a, ev.as_mut_ptr(), 4), 2);
            assert_eq!((ev[0].kind, ev[1].kind), (1, 3));
            ios32_almix_release(a, v as u32);
            ios32_almix_sound_release(a, s);
            ios32_almix_render(r, l.as_mut_ptr(), rr.as_mut_ptr(), 64);
            ios32_almix_collect(a);
            assert_eq!(ios32_almix_held(a), 0);
        }
    }

    #[test]
    fn a_voice_that_is_none_is_sent_nothing_and_holds_nothing() {
        let (mut a, mut r) = (ptr::null_mut(), ptr::null_mut());
        // SAFETY: as above.
        unsafe {
            assert!(ios32_almix_new(&mut a, &mut r));
            let bytes = [0u8; 64];
            let s = ios32_almix_sound_new(2, 1, bytes.as_ptr(), bytes.len(), true);
            let e = [s.cast_const()];
            let mut out = Ios32AlmixVoice { play: 9, mode: Ios32AlmixMode::Paused, entry: 9, frame: 9 };
            for v in [256u32, 300, 65535, 65536, u32::MAX] {
                ios32_almix_params(a, v, 1.0, 1.0, 1.0, 48000.0);
                ios32_almix_start(a, v, 1, e.as_ptr(), 1, 0, 0, 0, false);
                ios32_almix_queue(a, v, e.as_ptr(), 1, 0);
                ios32_almix_seek(a, v, 0, 10);
                ios32_almix_pause(a, v, 0, 10);
                ios32_almix_resume(a, v);
                ios32_almix_looping(a, v, true);
                ios32_almix_release(a, v);
                assert!(!ios32_almix_read(a, v, &mut out), "{v}");
                assert_eq!((ios32_almix_pending(a), ios32_almix_held(a)), (0, 0), "{v}");
            }
            assert_eq!((out.play, out.mode, out.entry, out.frame), (9, Ios32AlmixMode::Paused, 9, 9));
            // The last voice is one: what is sent to it is counted.
            ios32_almix_seek(a, 255, 0, 10);
            assert_eq!(ios32_almix_pending(a), 1);
            ios32_almix_sound_release(a, s);
        }
    }
}
