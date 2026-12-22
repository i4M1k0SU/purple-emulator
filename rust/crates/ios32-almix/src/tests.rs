//! The mixer driven as its owner drives it, with no audio device: renders of known frames, and what
//! the voices say after each. Deterministic -- every render is called here, one after another.

#![expect(unsafe_code, reason = "voices started with sounds kept for as long as the test binary runs")]

use crate::engine::{FADE_SECONDS, RAMP_SECONDS};
use crate::*;

use std::sync::atomic::AtomicBool;
use std::time::{Duration, Instant};

const RATE: f64 = 48000.0;
const RAMP: usize = (RATE * RAMP_SECONDS) as usize;
const FADE: usize = (RATE * FADE_SECONDS) as usize;

fn mixer() -> (Api, Render) {
    let (mut api, render) = crate::new();
    api.set_output_rate(RATE);
    (api, render)
}

/// A sound kept for as long as the test binary runs: what a voice is started with here, so that no
/// render can outlive it and none can be given back while a queue names it.
fn kept(s: Sound) -> &'static Sound {
    Box::leak(Box::new(s))
}

fn i16s(channels: usize, samples: &[i16]) -> &'static Sound {
    let bytes: Vec<u8> = samples.iter().flat_map(|s| s.to_ne_bytes()).collect();
    kept(Sound::new(SampleKind::I16, Channels::from_count(channels), &bytes, true))
}

fn f32s(channels: usize, samples: &[f32]) -> &'static Sound {
    let bytes: Vec<u8> = samples.iter().flat_map(|s| s.to_ne_bytes()).collect();
    kept(Sound::new(SampleKind::F32, Channels::from_count(channels), &bytes, true))
}

fn pointers(sounds: &[Option<&'static Sound>]) -> Vec<Option<NonNull<Sound>>> {
    sounds.iter().map(|s| s.map(NonNull::from)).collect()
}

/// [`Api::start`] with kept sounds, the first numbered `head`.
fn start(api: &mut Api, voice: VoiceId, head: u64, sounds: &[Option<&'static Sound>], start: Start) {
    let sounds = pointers(sounds);
    // SAFETY: a kept sound is never written or freed, and cannot be given back: `release_sound` takes a
    // `Box`, which no `&'static` becomes.
    unsafe { api.start(voice, Entries { head, sounds: &sounds }, start) }
}

/// [`Api::queue`] with kept sounds, the first numbered `head`.
fn queue(api: &mut Api, voice: VoiceId, head: u64, sounds: &[Option<&'static Sound>]) {
    let sounds = pointers(sounds);
    // SAFETY: as in `start`.
    unsafe { api.queue(voice, Entries { head, sounds: &sounds }) }
}

/// Play `play` of a source, from its first frame, once.
fn play(play: u64) -> Start {
    Start { play, ..Start::default() }
}

/// Gains of one, a rate of one and a first buffer at the output rate: a sound heard as it is.
const AS_IT_IS: VoiceParams = VoiceParams { left: 1.0, right: 1.0, rate: 1.0, own_rate: 48000.0 };

/// `frames` rendered in calls of `block`.
fn render(r: &Render, frames: usize, block: usize) -> (Vec<f32>, Vec<f32>) {
    let (mut l, mut rr) = (vec![0.0; frames], vec![0.0; frames]);
    for (a, b) in l.chunks_mut(block).zip(rr.chunks_mut(block)) {
        r.render(a, b);
    }
    (l, rr)
}

/// A ramp of distinct values, so that a frame says which it is.
fn ramp_values(n: usize) -> Vec<i16> {
    (0..n).map(|i| (i as i16).wrapping_mul(7).wrapping_sub(3000)).collect()
}

/// The largest difference between one sample and the next.
fn largest_step(x: impl IntoIterator<Item = f32>) -> f32 {
    let mut x = x.into_iter();
    let Some(mut last) = x.next() else { return 0.0 };
    x.fold(0.0, |widest, now| {
        let step = (now - last).abs();
        last = now;
        f32::max(widest, step)
    })
}

#[test]
fn a_sound_at_the_output_rate_and_a_rate_of_one_is_its_samples_exactly() {
    let (mut api, r) = mixer();
    let samples: Vec<i16> = ramp_values(2000).iter().flat_map(|&s| [s, s.wrapping_neg()]).collect();
    let snd = i16s(2, &samples);
    let v = api.claim().unwrap();
    api.set_params(v, VoiceParams { left: 1.0, right: 0.5, rate: 1.0, own_rate: 48000.0 });
    start(&mut api, v, 0, &[Some(snd)], play(1));
    let (l, rr) = render(&r, 1024, 512);
    for j in 0..1024 {
        assert_eq!(l[j], f32::from(samples[2 * j]) / 32768.0, "left {j}");
        assert_eq!(rr[j], 0.5 * f32::from(samples[2 * j + 1]) / 32768.0, "right {j}");
    }
    assert_eq!(api.read(v), VoiceState { play: 1, mode: Mode::Playing, at: Place { entry: 0, frame: 1024 } });
    render(&r, 1024, 512);
    let s = api.read(v);
    assert_eq!((s.mode, s.at.entry), (Mode::Ended, 1));
}

#[test]
fn a_sound_starts_in_the_first_frame_of_the_next_render_whatever_its_size() {
    for block in [512usize, 1024, 2048] {
        let (mut api, r) = mixer();
        let snd = i16s(1, &[16384; 4096]);
        render(&r, block * 2, block);
        let v = api.claim().unwrap();
        api.set_params(v, AS_IT_IS);
        start(&mut api, v, 0, &[Some(snd)], play(1));
        assert_eq!(api.read(v).mode, Mode::Idle, "nothing is taken up before the render");
        let (l, _) = render(&r, block, block);
        assert_eq!((l[0], l[block - 1]), (0.5, 0.5), "block {block}");
        assert_eq!(api.read(v).at.frame, block as u64);
    }
}

#[test]
fn a_looping_sound_wraps_on_its_sample_and_its_offset_goes_round_with_it() {
    for block in [512usize, 1024, 2048, 333] {
        let (mut api, r) = mixer();
        let x = ramp_values(1000);
        let snd = i16s(1, &x);
        let v = api.claim().unwrap();
        api.set_params(v, AS_IT_IS);
        start(&mut api, v, 0, &[Some(snd)], Start { repeat: Repeat::Loop, ..play(1) });
        let total = 9 * block;
        let (l, rr) = render(&r, total, block);
        for j in 0..total {
            assert_eq!(l[j], f32::from(x[j % 1000]) / 32768.0, "block {block} frame {j}");
            assert_eq!(rr[j], l[j]);
        }
        let s = api.read(v);
        assert_eq!((s.mode, s.at.entry, s.at.frame), (Mode::Playing, 0, (total % 1000) as u64), "block {block}");
    }
}

#[test]
fn an_offset_moves_by_the_step_exactly() {
    // 24 kHz into 48: half a frame a frame, exactly.
    let (mut api, r) = mixer();
    let snd = i16s(1, &[1000; 100_000]);
    let v = api.claim().unwrap();
    api.set_params(v, VoiceParams { left: 1.0, right: 1.0, rate: 1.0, own_rate: 24000.0 });
    start(&mut api, v, 0, &[Some(snd)], play(1));
    for k in 1..=40u64 {
        render(&r, 512, 512);
        assert_eq!(api.read(v).at.frame, k * 256);
    }
    // 22050 into 48000, and a pitch of 1.5 on top: within the fixed point's truncation of the step.
    let w = api.claim().unwrap();
    api.set_params(w, VoiceParams { left: 1.0, right: 1.0, rate: 1.5, own_rate: 22050.0 });
    start(&mut api, w, 0, &[Some(snd)], play(2));
    let mut n = 0u64;
    for _ in 0..50 {
        render(&r, 1024, 1024);
        n += 1024;
        let want = (n as f64 * 1.5 * 22050.0 / 48000.0).floor() as i64;
        let got = api.read(w).at.frame as i64;
        assert!((want - got).abs() <= 1, "{n}: {got} for {want}");
    }
}

#[test]
fn a_stream_counts_each_buffer_processed_as_the_mixer_passes_its_end() {
    let (mut api, r) = mixer();
    let a = i16s(1, &[100; 300]);
    let b = i16s(1, &[200; 300]);
    let c = i16s(1, &[300; 300]);
    let v = api.claim().unwrap();
    api.set_params(v, AS_IT_IS);
    start(&mut api, v, 10, &[Some(a), Some(b), Some(c)], Start { at: Place { entry: 10, frame: 0 }, ..play(1) });
    let mut rendered = 0u64;
    for _ in 0..9 {
        let (l, _) = render(&r, 100, 100);
        // Each frame is its own buffer's.
        for (j, &x) in l.iter().enumerate() {
            let at = rendered + j as u64;
            assert_eq!(x, f32::from(100 * (at / 300 + 1) as i16) / 32768.0, "frame {at}");
        }
        rendered += 100;
        let s = api.read(v);
        if rendered < 900 {
            assert_eq!(
                (s.mode, s.at.entry - 10, s.at.frame),
                (Mode::Playing, rendered / 300, rendered % 300),
                "{rendered}"
            );
        } else {
            assert_eq!((s.mode, s.at.entry - 10), (Mode::Ended, 3));
        }
    }
}

#[test]
fn a_looping_stream_goes_round_the_whole_queue_and_a_buffer_queued_joins_the_lap() {
    let (mut api, r) = mixer();
    let bufs: Vec<&'static Sound> = (1..=4).map(|k| i16s(1, &vec![k * 100; 200])).collect();
    let three: Vec<Option<&'static Sound>> = bufs.iter().take(3).copied().map(Some).collect();
    let v = api.claim().unwrap();
    api.set_params(v, AS_IT_IS);
    start(&mut api, v, 0, &three, Start { repeat: Repeat::Loop, ..play(1) });
    render(&r, 500, 100);
    let s = api.read(v);
    assert_eq!((s.at.entry, s.at.frame), (2, 100));
    render(&r, 200, 100);
    // Round again: the first, processed nothing.
    let s = api.read(v);
    assert_eq!((s.mode, s.at.entry, s.at.frame), (Mode::Playing, 0, 100));
    // A fourth joins the lap in progress.
    let four: Vec<Option<&'static Sound>> = bufs.iter().copied().map(Some).collect();
    queue(&mut api, v, 0, &four);
    let (l, _) = render(&r, 700, 100);
    assert_eq!(l[699], 400.0 / 32768.0, "the fourth is heard in its turn");
    let s = api.read(v);
    assert_eq!((s.at.entry, s.at.frame), (0, 0), "its end reached, round to the first");
    render(&r, 100, 100);
    // Looping let go: the lap finishes, and the voice ends with it.
    api.set_repeat(v, Repeat::Once);
    render(&r, 600, 100);
    let s = api.read(v);
    assert_eq!((s.mode, s.at.entry, s.at.frame), (Mode::Playing, 3, 100));
    render(&r, 100, 100);
    assert_eq!(api.read(v).mode, Mode::Ended);
}

#[test]
fn a_change_of_gain_is_a_ramp_and_a_stop_falls_silent_without_a_click() {
    let (mut api, r) = mixer();
    let snd = f32s(1, &vec![1.0; 48000]);
    let v = api.claim().unwrap();
    api.set_params(v, AS_IT_IS);
    start(&mut api, v, 0, &[Some(snd)], play(1));
    render(&r, 512, 512);
    api.set_params(v, VoiceParams { left: 0.0, right: 1.0, rate: 1.0, own_rate: 48000.0 });
    let (l, rr) = render(&r, 512, 512);
    assert!((l[0] - 1.0).abs() < 1e-6 && l[RAMP] == 0.0 && l[511] == 0.0, "{} {} {}", l[0], l[RAMP], l[511]);
    assert!(largest_step(l.iter().copied()) <= 1.0 / RAMP as f32 + 1e-6);
    assert_eq!(rr, vec![1.0; 512]);
    // A stop: the right side falls to silence over the fade, from the level it had at the end of the
    // render before, and the voice is free once it has.
    api.release(v);
    let (_, after) = render(&r, 512, 512);
    let step = largest_step(std::iter::once(1.0).chain(after.iter().copied()));
    assert!(after[FADE..].iter().all(|&x| x == 0.0) && step <= 1.0 / FADE as f32 + 1e-6);
    assert_eq!(api.read(v).mode, Mode::Idle);
}

#[test]
fn a_stop_of_a_sine_leaves_no_step_larger_than_the_sine_s_own() {
    for at in [0usize, 7, 100, 333] {
        let (mut api, r) = mixer();
        let sine: Vec<f32> =
            (0..48000).map(|i| 0.5 * (2.0 * std::f32::consts::PI * 1000.0 * i as f32 / 48000.0).sin()).collect();
        let own = largest_step(sine[..1000].iter().copied());
        let snd = f32s(1, &sine);
        let v = api.claim().unwrap();
        api.set_params(v, AS_IT_IS);
        start(&mut api, v, 0, &[Some(snd)], play(1));
        let (before, _) = render(&r, 512 + at, 512);
        api.release(v);
        let (after, _) = render(&r, 2048, 512);
        // Across the render the stop was taken up in, from the last sample before it.
        let step = largest_step(before.iter().chain(&after).copied());
        assert!(step <= own * 1.01, "{at}: {step} against {own}");
        assert!(after[FADE..].iter().all(|&x| x == 0.0));
    }
}

#[test]
fn a_pause_stands_where_it_was_said_and_a_resume_comes_in_from_there() {
    let (mut api, r) = mixer();
    let x = ramp_values(20000);
    let snd = i16s(1, &x);
    let v = api.claim().unwrap();
    api.set_params(v, AS_IT_IS);
    start(&mut api, v, 0, &[Some(snd)], play(1));
    render(&r, 1000, 500);
    let at = api.read(v).at;
    api.pause(v, at);
    let (l, _) = render(&r, 1000, 500);
    assert!(l[FADE..].iter().all(|&s| s == 0.0));
    assert_eq!(api.read(v), VoiceState { play: 1, mode: Mode::Paused, at: Place { entry: 0, frame: 1000 } });
    render(&r, 1000, 500);
    assert_eq!(api.read(v).at.frame, 1000);
    api.resume(v);
    let (l, _) = render(&r, 500, 500);
    // In over a ramp, from where it stood.
    assert_eq!(l[0], 0.0);
    assert_eq!(l[RAMP + 5], f32::from(x[1000 + RAMP + 5]) / 32768.0);
    assert_eq!(api.read(v).at.frame, 1500);
}

#[test]
fn a_seek_is_taken_up_at_the_next_render_and_until_then_the_old_place_is_said() {
    let (mut api, r) = mixer();
    let a = i16s(1, &[1; 1000]);
    let b = i16s(1, &[2; 1000]);
    let v = api.claim().unwrap();
    api.set_params(v, AS_IT_IS);
    start(&mut api, v, 0, &[Some(a), Some(b)], play(1));
    render(&r, 100, 100);
    api.seek(v, Place { entry: 1, frame: 500 });
    assert_eq!((api.read(v).at.entry, api.read(v).at.frame), (0, 100));
    let (l, _) = render(&r, 100, 100);
    assert_eq!(l[0], 2.0 / 32768.0);
    assert_eq!((api.read(v).at.entry, api.read(v).at.frame), (1, 600));
}

#[test]
fn with_nothing_rendering_a_pump_applies_what_was_sent() {
    let (mut api, r) = mixer();
    let snd = i16s(1, &[5; 10000]);
    let v = api.claim().unwrap();
    api.set_params(v, AS_IT_IS);
    start(&mut api, v, 0, &[Some(snd)], play(3));
    api.pump();
    assert_eq!(api.read(v), VoiceState { play: 3, mode: Mode::Playing, at: Place { entry: 0, frame: 0 } });
    render(&r, 512, 512);
    // The engine stops; a seek and a pause meanwhile stand where they were made.
    api.seek(v, Place { entry: 0, frame: 4000 });
    api.pump();
    assert_eq!(api.read(v).at.frame, 4000);
    api.pause(v, Place { entry: 0, frame: 4000 });
    api.pump();
    assert_eq!(api.read(v).mode, Mode::Paused);
    api.resume(v);
    api.pump();
    // Rendering again, the voice comes back in over a ramp.
    let (l, _) = render(&r, 512, 512);
    assert_eq!(l[0], 0.0);
    assert_eq!(l[RAMP + 1], 5.0 / 32768.0);
    api.release(v);
    api.pump();
    assert_eq!(api.read(v).mode, Mode::Idle);
    assert_eq!(api.held(), 0, "the stop's queue is freed at once: nothing renders");
}

#[test]
fn nothing_is_freed_while_the_render_side_may_still_read_it() {
    let (mut api, r) = mixer();
    let snd = f32s(1, &vec![0.25; 48000]);
    let v = api.claim().unwrap();
    api.set_params(v, AS_IT_IS);
    start(&mut api, v, 0, &[Some(snd)], play(1));
    render(&r, 512, 512);
    api.release(v);
    // The voice reads the sound until its fade is over, which a render of 32 frames does not finish.
    let held = NonNull::from(Box::leak(Box::new(Sound::new(SampleKind::I16, Channels::Mono, &[0, 0], true))));
    // SAFETY: leaked from its box just above, and given back once.
    unsafe { api.release_sound(held) };
    assert_eq!(api.held(), 2);
    render(&r, 32, 32);
    api.collect();
    assert_eq!(api.held(), 2, "the queue and the sound wait for the fade");
    assert_eq!(api.claim().map(|w| w == v), Some(false), "and so does the voice");
    render(&r, 512, 512);
    api.collect();
    assert_eq!(api.held(), 0);
}

#[test]
fn every_voice_can_be_claimed_once_and_a_released_one_again_once_it_is_silent() {
    let (mut api, r) = mixer();
    let got: Vec<VoiceId> = std::iter::from_fn(|| api.claim()).collect();
    assert_eq!(got.len(), VOICES);
    api.release(got[5]);
    render(&r, 64, 64);
    assert_eq!(api.claim(), Some(got[5]));
    assert_eq!(api.claim(), None);
}

#[test]
fn a_queue_of_mixed_formats_plays_at_its_first_buffer_s_rate_each_buffer_in_its_own_channels() {
    let (mut api, r) = mixer();
    let mono = i16s(1, &[8192; 100]);
    let stereo = f32s(2, &[0.5, -0.5].repeat(100));
    let eight = kept(Sound::new(SampleKind::U8, Channels::Mono, &[192; 100], true));
    let v = api.claim().unwrap();
    // The first buffer is mono at the output rate: one frame a frame for all three, and the gains a
    // mono source's, the stereo one's sides each at its own.
    api.set_params(v, VoiceParams { left: 1.0, right: 0.5, rate: 1.0, own_rate: 48000.0 });
    start(&mut api, v, 0, &[Some(mono), Some(stereo), Some(eight)], play(1));
    let (l, rr) = render(&r, 400, 400);
    assert_eq!((l[50], rr[50]), (0.25, 0.125));
    assert_eq!((l[150], rr[150]), (0.5, -0.25));
    assert_eq!((l[250], rr[250]), (0.5, 0.25));
    assert_eq!((l[350], rr[350]), (0.0, 0.0));
    assert_eq!(api.read(v).mode, Mode::Ended);
}

#[test]
fn an_entry_nothing_of_is_heard_is_passed_at_once() {
    let (mut api, r) = mixer();
    let unheard = kept(Sound::new(SampleKind::I16, Channels::Mono, &[1; 2000], false));
    let snd = i16s(1, &[3000; 500]);
    let v = api.claim().unwrap();
    api.set_params(v, AS_IT_IS);
    start(&mut api, v, 0, &[None, Some(unheard), Some(snd)], play(1));
    let (l, _) = render(&r, 100, 100);
    assert_eq!(l[0], 3000.0 / 32768.0);
    assert_eq!((api.read(v).at.entry, api.read(v).at.frame), (2, 100));
    assert_eq!(
        api.events().map(|e| (e.kind, e.entry)).collect::<Vec<_>>(),
        [(EventKind::Processed, 1), (EventKind::Processed, 2)]
    );
}

#[test]
fn a_change_of_rate_ramps_and_the_place_moves_on_without_a_jump() {
    let (mut api, r) = mixer();
    let snd = f32s(1, &(0..200_000).map(|i| i as f32 / 200_000.0).collect::<Vec<_>>());
    let v = api.claim().unwrap();
    api.set_params(v, AS_IT_IS);
    start(&mut api, v, 0, &[Some(snd)], play(1));
    render(&r, 1000, 500);
    api.set_params(v, VoiceParams { left: 1.0, right: 1.0, rate: 2.0, own_rate: 48000.0 });
    let (l, _) = render(&r, 1000, 500);
    // A line resampled stays a line: its slope goes from one frame a frame to two, smoothly.
    let d: Vec<f32> = l.windows(2).map(|w| (w[1] - w[0]) * 200_000.0).collect();
    assert!((d[0] - 1.0).abs() < 0.01 && (d[RAMP + 10] - 2.0).abs() < 0.01, "{} {}", d[0], d[RAMP + 10]);
    assert!(d.windows(2).all(|w| (w[1] - w[0]).abs() < 0.05));
    let at = api.read(v).at.frame;
    assert!((at as i64 - (1000 + 2000 - RAMP as i64 / 2)).abs() < 3, "{at}");
}

#[test]
fn the_tap_hears_the_output_with_the_mixer_s_frame_count() {
    let (mut api, r) = mixer();
    render(&r, 1000, 500);
    api.tap_on();
    let snd = i16s(1, &[16384; 300]);
    let v = api.claim().unwrap();
    api.set_params(v, AS_IT_IS);
    start(&mut api, v, 0, &[Some(snd)], play(1));
    render(&r, 1000, 500);
    let mut lr = vec![0.0f32; 4000];
    assert_eq!(api.tap_take(&mut lr), TapTaken { frames: 1000, first: 1000, lost: 0 });
    assert_eq!((lr[0], lr[599], lr[600]), (0.5, 0.5, 0.0));
    assert_eq!(api.frames(), 2000);
}

#[test]
fn a_master_gain_changed_while_nothing_is_heard_is_taken_at_once() {
    let (mut api, r) = mixer();
    render(&r, 512, 512);
    api.set_master(0.0);
    let snd = f32s(1, &vec![0.5; 4800]);
    let v = api.claim().unwrap();
    api.set_params(v, AS_IT_IS);
    start(&mut api, v, 0, &[Some(snd)], play(1));
    let (l, _) = render(&r, 512, 512);
    assert!(l.iter().all(|&x| x == 0.0));
}

#[test]
fn a_master_gain_is_heard_after_everything_and_ramped() {
    let (mut api, r) = mixer();
    let snd = f32s(1, &vec![0.5; 4800]);
    let v = api.claim().unwrap();
    api.set_params(v, AS_IT_IS);
    start(&mut api, v, 0, &[Some(snd)], play(1));
    render(&r, 512, 512);
    api.set_master(2.0);
    let (l, _) = render(&r, 1024, 512);
    assert!((l[0] - 0.5).abs() < 0.01 && (l[RAMP + 1] - 1.0).abs() < 1e-6);
}

#[test]
fn a_render_while_a_pump_holds_the_mixer_is_silence_and_moves_nothing() {
    let (mut api, r) = mixer();
    let snd = f32s(1, &vec![0.5; 4800]);
    let v = api.claim().unwrap();
    api.set_params(v, AS_IT_IS);
    start(&mut api, v, 0, &[Some(snd)], play(1));
    render(&r, 256, 256);
    let hold = api.sh.hold();
    let (l, _) = render(&r, 256, 256);
    drop(hold);
    assert!(l.iter().all(|&x| x == 0.0));
    assert_eq!(api.read(v).at.frame, 256);
}

#[test]
fn a_render_a_voice_ends_or_finishes_falling_silent_in_is_not_silence() {
    let (mut api, r) = mixer();
    // Played out part way into a render: that render holds its last frames.
    let short = f32s(1, &[0.5; 100]);
    let v = api.claim().unwrap();
    api.set_params(v, AS_IT_IS);
    start(&mut api, v, 0, &[Some(short)], play(1));
    let (mut l, mut rr) = (vec![0.0f32; 512], vec![0.0f32; 512]);
    assert!(r.render(&mut l, &mut rr), "the render the sound ends in");
    assert_eq!((l[99], l[100]), (0.5, 0.0));
    assert!(!r.render(&mut l, &mut rr) && l.iter().all(|&x| x == 0.0), "and the next is silence");
    // A stop's fade, finished in one render: that render holds the fade.
    let long = f32s(1, &vec![0.5; 48000]);
    let w = api.claim().unwrap();
    api.set_params(w, AS_IT_IS);
    start(&mut api, w, 0, &[Some(long)], play(2));
    r.render(&mut l, &mut rr);
    api.release(w);
    let (mut l2, mut r2) = (vec![0.0f32; 1024], vec![0.0f32; 1024]);
    assert!(r.render(&mut l2, &mut r2), "the render the fade ends in");
    assert!(l2[0] > 0.4 && l2[FADE..].iter().all(|&x| x == 0.0));
    assert!(!r.render(&mut l2, &mut r2));
}

#[test]
fn a_seek_and_a_stop_taken_up_in_one_render_fall_silent_over_the_fade() {
    let (mut api, r) = mixer();
    let sine: Vec<f32> =
        (0..96000).map(|i| 0.5 * (2.0 * std::f32::consts::PI * 1000.0 * i as f32 / 48000.0).sin()).collect();
    let own = largest_step(sine[..1000].iter().copied());
    let snd = f32s(1, &sine);
    let v = api.claim().unwrap();
    api.set_params(v, AS_IT_IS);
    start(&mut api, v, 0, &[Some(snd)], play(1));
    render(&r, 1024, 512);
    // A seek to a place mid-wave, then a stop, before the next render.
    api.seek(v, Place { entry: 0, frame: 30012 });
    api.release(v);
    let (after, _) = render(&r, 1024, 512);
    assert!(after[0] != 0.0, "the seek's place is heard, falling");
    let step = largest_step(after.iter().copied());
    assert!(step <= own * 1.01 + 0.5 / FADE as f32, "{step}");
    assert!(after[FADE..].iter().all(|&x| x == 0.0));
    // A pause the same way.
    let w = api.claim().unwrap();
    api.set_params(w, AS_IT_IS);
    start(&mut api, w, 0, &[Some(snd)], play(2));
    render(&r, 1024, 512);
    api.seek(w, Place { entry: 0, frame: 40012 });
    api.pause(w, Place { entry: 0, frame: 40012 });
    let (after, _) = render(&r, 1024, 512);
    assert!(after[0] != 0.0 && after[FADE..].iter().all(|&x| x == 0.0));
}

#[test]
fn a_seek_while_nothing_renders_comes_back_in_over_a_ramp() {
    let (mut api, r) = mixer();
    let snd = f32s(1, &vec![0.5; 48000]);
    let v = api.claim().unwrap();
    api.set_params(v, AS_IT_IS);
    start(&mut api, v, 0, &[Some(snd)], play(1));
    render(&r, 512, 512);
    api.seek(v, Place { entry: 0, frame: 9000 });
    api.pump();
    let (l, _) = render(&r, 512, 512);
    assert_eq!(l[0], 0.0);
    assert_eq!(l[RAMP + 1], 0.5);
    assert_eq!(api.read(v).at.frame, 9512);
}

#[test]
fn a_new_output_rate_moves_every_step_at_once() {
    let (mut api, r) = mixer();
    let snd = f32s(1, &vec![0.25; 200_000]);
    let v = api.claim().unwrap();
    api.set_params(v, VoiceParams { left: 1.0, right: 1.0, rate: 1.0, own_rate: 24000.0 });
    start(&mut api, v, 0, &[Some(snd)], play(1));
    render(&r, 512, 512);
    assert_eq!(api.read(v).at.frame, 256);
    // The hardware goes to 24 kHz: the same sound read a frame a frame, from the first sample on.
    api.set_output_rate(24000.0);
    render(&r, 512, 512);
    assert_eq!(api.read(v).at.frame, 256 + 512);
}

#[test]
fn a_voice_is_one_below_voices_and_none_past_it() {
    assert_eq!(VoiceId::new(VOICES - 1).map(VoiceId::index), Some(VOICES - 1));
    for none in [VOICES, 300, 65535, 65536, usize::MAX] {
        assert_eq!(VoiceId::new(none), None, "{none}");
    }
    let (mut api, _r) = mixer();
    assert!(std::iter::from_fn(|| api.claim()).all(|v| v.index() < VOICES));
}

#[test]
fn a_full_ring_is_waited_out_while_renders_come_and_taken_here_once_none_do() {
    let (mut api, r) = mixer();
    let snd = f32s(1, &vec![0.5; 4_800_000]);
    let v = api.claim().unwrap();
    api.set_params(v, AS_IT_IS);
    start(&mut api, v, 0, &[Some(snd)], play(1));
    let (mut l, mut rr) = (vec![0.0f32; 512], vec![0.0f32; 512]);
    r.render(&mut l, &mut rr);
    r.render(&mut l, &mut rr);
    // A render every fiftieth of the wait, slower than any device's but rendering: the ring filled past
    // its end is waited out, and the voice, sought again and again to where it is, plays on at full
    // level -- a pump would have faded it in again from silence. The wait is far past what a loaded
    // host stretches a sleep of a tenth of a second to (a third of a second has been measured under
    // `taskpolicy -b`), so that a pump here would be the mixer's doing and not the host's.
    api.nothing_renders = Duration::from_secs(5);
    let every = api.nothing_renders / 50;
    let done = AtomicBool::new(false);
    let (quietest, widest) = std::thread::scope(|scope| {
        let renders = scope.spawn(|| {
            let (mut quietest, mut widest) = (f32::MAX, Duration::ZERO);
            let (mut l, mut rr) = (vec![0.0f32; 512], vec![0.0f32; 512]);
            let mut last = Instant::now();
            while !done.load(Ordering::Relaxed) {
                std::thread::sleep(every);
                r.render(&mut l, &mut rr);
                widest = widest.max(last.elapsed());
                last = Instant::now();
                quietest = l.iter().fold(quietest, |m, &x| m.min(x));
            }
            (quietest, widest)
        });
        for i in 0..20_000u64 {
            api.seek(v, Place { entry: 0, frame: 1024 + 48 * (i % 100) });
        }
        std::thread::sleep(Duration::from_millis(250));
        done.store(true, Ordering::Relaxed);
        renders.join().unwrap()
    });
    assert!(widest < api.nothing_renders, "the renders did not come: {widest:?} between two");
    assert_eq!(quietest, 0.5);
    // Nothing rendering: the ring is emptied here once it fills, and what comes after waits for a pump.
    api.nothing_renders = Duration::from_millis(20);
    for i in 0..20_000u64 {
        api.seek(v, Place { entry: 0, frame: i % 1000 });
    }
    assert!(api.pending() < 16384);
    api.pump();
    assert_eq!(api.read(v).at.frame, 19_999 % 1000);
}

/// FNV-1a of 64 bits: a hash every bit of which is fixed here, so that a value written below means
/// the same on every toolchain.
struct Fnv(u64);

impl Fnv {
    fn new() -> Self {
        Fnv(0xcbf2_9ce4_8422_2325)
    }

    fn bytes(&mut self, bytes: &[u8]) {
        for &b in bytes {
            self.0 = (self.0 ^ u64::from(b)).wrapping_mul(0x0000_0100_0000_01b3);
        }
    }

    fn u64(&mut self, v: u64) {
        self.bytes(&v.to_le_bytes());
    }

    fn f32s(&mut self, x: &[f32]) {
        for v in x {
            self.bytes(&v.to_bits().to_le_bytes());
        }
    }
}

/// A sound of `frames` frames for the golden scenario: a sawtooth of its own period with a little of
/// a second one on it, every sample an integer, so that the same bytes are made on every host.
fn golden_sound(i: usize, kind: SampleKind, channels: usize, frames: usize) -> &'static Sound {
    let value = |k: usize, c: usize| -> i32 {
        let saw = ((k * (13 + i) + c * 500) % 2048) as i32 - 1024;
        let wobble = ((k * k * 7 + i) % 61) as i32 - 30;
        saw + wobble
    };
    let mut bytes = Vec::new();
    for k in 0..frames {
        for c in 0..channels {
            let v = value(k, c);
            match kind {
                SampleKind::I16 => bytes.extend_from_slice(&((v * 24) as i16).to_ne_bytes()),
                SampleKind::F32 => bytes.extend_from_slice(&((v * 24) as f32 / 32768.0).to_ne_bytes()),
                SampleKind::U8 => bytes.push((v / 9 + 128) as u8),
            }
        }
    }
    kept(Sound::new(kind, Channels::from_count(channels), &bytes, true))
}

/// What a voice says, as a number the hash takes: the header's.
fn mode_number(m: Mode) -> u64 {
    match m {
        Mode::Idle => 0,
        Mode::Playing => 1,
        Mode::Paused => 2,
        Mode::Ended => 3,
    }
}

fn kind_number(k: EventKind) -> u64 {
    match k {
        EventKind::Processed => 1,
        EventKind::Looped => 2,
        EventKind::Ended => 3,
    }
}

/// The mixer's output, every sample's bits, over a fixed scenario of everything it does, held to the
/// hash it had when the crate was refactored (dcc69f5e): 64 voices at mixed rates and pitches, a
/// quarter stereo, the three kinds of sample, streams with entries nothing of is heard, loops, starts
/// part way in, a gain and a rate changed, seeks, pauses, resumes, stops, a queue grown, looping
/// turned off and on, a looping queue of nothing heard, the master gain, the output rate, a pump while
/// nothing renders, the tap on for part of it, and a render of an odd length now and then. A second hash holds what the voices said
/// after each render, the events and what the tap kept. A change that moves either is a change of
/// what the mixer does.
#[test]
fn the_golden_scenario_renders_bit_for_bit_as_it_did() {
    const RATES: [f32; 5] = [22050.0, 44100.0, 11025.0, 32000.0, 48000.0];
    const PITCHES: [f32; 6] = [1.0, 0.7, 1.3, 2.0, 0.5, 1.05];
    const KINDS: [SampleKind; 3] = [SampleKind::I16, SampleKind::F32, SampleKind::U8];
    let (mut api, r) = mixer();
    let sounds: Vec<&'static Sound> = (0..72)
        .map(|i| golden_sound(i, KINDS[i % 3], if i % 4 == 0 { 2 } else { 1 }, 2000 + (i * 1777) % 30000))
        .collect();
    let unheard = kept(Sound::new(SampleKind::I16, Channels::Mono, &[1; 2000], false));
    // A voice's queue: for every eighth from the fifth a stream of mono and stereo sounds side by side,
    // with a null entry and one nothing of is heard between them; one sound otherwise.
    let queue_of = |j: usize, grown: bool| -> (Vec<Option<&'static Sound>>, u64) {
        if j % 8 == 5 {
            let mut q = vec![Some(sounds[j]), Some(sounds[68]), None, Some(unheard), Some(sounds[69])];
            if grown {
                q.push(Some(sounds[64]));
            }
            (q, 3 * j as u64)
        } else {
            (vec![Some(sounds[j])], 0)
        }
    };
    let gains = |j: usize| (((j % 7) + 1) as f32 / 8.0, ((j * 3 % 5) + 1) as f32 / 6.0);
    let mut voices: Vec<VoiceId> = Vec::new();
    for j in 0..64 {
        let v = api.claim().unwrap();
        let (l, rr) = gains(j);
        api.set_params(v, VoiceParams { left: l, right: rr, rate: PITCHES[j % 6], own_rate: RATES[j % 5] });
        let (q, head) = queue_of(j, false);
        let frame = if j % 8 == 6 { 700 + 3 * j as u64 } else { 0 };
        let repeat = if j % 3 == 0 { Repeat::Loop } else { Repeat::Once };
        start(&mut api, v, head, &q, Start { play: 1, at: Place { entry: head, frame }, repeat });
        voices.push(v);
    }
    // And a looping queue of nothing heard, which goes round once and ends.
    let nothing = api.claim().unwrap();
    api.set_params(nothing, AS_IT_IS);
    start(&mut api, nothing, 0, &[None, Some(unheard)], Start { repeat: Repeat::Loop, ..play(1) });
    let (mut out, mut said) = (Fnv::new(), Fnv::new());
    let (mut kinds, mut modes, mut nonzero) = ([0usize; 3], [false; 4], 0usize);
    let mut tapped = 0usize;
    let mut late: Vec<VoiceId> = Vec::new();
    for c in 0..200usize {
        match c {
            10 => {
                for &v in &voices[0..8] {
                    api.set_params(v, VoiceParams { left: 0.25, right: 0.75, rate: 1.0, own_rate: 22050.0 });
                }
            }
            20 => {
                for (j, &v) in voices.iter().enumerate().take(16).skip(8) {
                    let (l, rr) = gains(j);
                    api.set_params(
                        v,
                        VoiceParams { left: l, right: rr, rate: PITCHES[j % 6] * 1.5, own_rate: RATES[j % 5] },
                    );
                }
            }
            30 => {
                for &v in &voices[16..20] {
                    let s = api.read(v);
                    api.seek(v, Place { entry: s.at.entry, frame: s.at.frame / 2 + 100 });
                }
            }
            40 => {
                api.tap_on();
                for &v in &voices[20..24] {
                    api.pause(v, api.read(v).at);
                }
            }
            50 => {
                for (j, &v) in voices.iter().enumerate() {
                    if j % 8 == 5 {
                        let (q, head) = queue_of(j, true);
                        queue(&mut api, v, head, &q);
                    }
                }
            }
            60 => {
                for &v in &voices[20..24] {
                    api.resume(v);
                }
            }
            70 => {
                for &v in &voices[24..28] {
                    api.release(v);
                }
            }
            72 => {
                for k in 0..4 {
                    let v = api.claim().unwrap();
                    api.set_params(v, VoiceParams { left: 0.5, right: 0.5, rate: PITCHES[k], own_rate: RATES[k] });
                    let repeat = if k % 2 == 0 { Repeat::Loop } else { Repeat::Once };
                    start(&mut api, v, 0, &[Some(sounds[64 + k])], Start { repeat, ..play(2) });
                    late.push(v);
                }
            }
            80 => {
                for &v in &[voices[0], voices[3], voices[6], voices[9]] {
                    api.set_repeat(v, Repeat::Once);
                }
                for &v in &[voices[1], voices[2]] {
                    api.set_repeat(v, Repeat::Loop);
                }
            }
            90 => api.set_master(0.75),
            100 => api.set_output_rate(44100.0),
            115 => api.set_output_rate(48000.0),
            120 => {
                let mut lr = vec![0.0f32; 2 * 80 * 512];
                let TapTaken { frames, first, lost } = api.tap_take(&mut lr);
                said.u64(frames as u64);
                said.u64(first);
                said.u64(lost as u64);
                said.f32s(&lr[..2 * frames]);
                tapped = frames;
                api.tap_off();
            }
            130 => api.set_master(1.0),
            140 => {
                // Nothing renders between these and the pump that applies them.
                api.seek(voices[30], Place { entry: 0, frame: 50 });
                api.pause(voices[31], api.read(voices[31]).at);
                api.release(voices[32]);
                api.pump();
            }
            150 => api.resume(voices[31]),
            160 => {
                for &v in &voices[40..44] {
                    api.set_params(v, VoiceParams { left: 0.0, right: 0.0, rate: 1.0, own_rate: 48000.0 });
                }
            }
            165 => api.release(voices[40]),
            180 => {
                for &v in voices.iter().chain(&late) {
                    api.release(v);
                }
            }
            _ => {}
        }
        let block = if c % 17 == 16 { 333 } else { 512 };
        let (mut l, mut rr) = (vec![0.0f32; block], vec![0.0f32; block]);
        let heard = r.render(&mut l, &mut rr);
        out.u64(u64::from(heard));
        out.f32s(&l);
        out.f32s(&rr);
        nonzero += l.iter().chain(&rr).filter(|&&x| x != 0.0).count();
        for v in (0..VOICES).filter_map(VoiceId::new) {
            let s = api.read(v);
            modes[mode_number(s.mode) as usize] = true;
            for x in [s.play, mode_number(s.mode), s.at.entry, s.at.frame] {
                said.u64(x);
            }
        }
        while let Some(e) = api.event() {
            kinds[kind_number(e.kind) as usize - 1] += 1;
            for x in [u64::from(u32::from(e.voice)), e.play, kind_number(e.kind), e.entry] {
                said.u64(x);
            }
        }
    }
    api.collect();
    for x in [api.held() as u64, api.pending(), api.frames()] {
        said.u64(x);
    }
    // The scenario does what it says: every kind of event and every mode, sound most of the time, and
    // the tap's eighty renders.
    assert!(kinds.iter().all(|&k| k > 0), "events {kinds:?}");
    assert_eq!(modes, [true; 4]);
    assert!(nonzero > 150_000, "{nonzero} samples not zero");
    assert_eq!(tapped, 80 * 512 - 5 * (512 - 333));
    assert_eq!((out.0, said.0), (0xe1e8_0fad_d6ce_779f, 0x3347_61de_981f_8646), "the output, and what was said");
}
